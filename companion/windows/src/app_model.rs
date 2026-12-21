//! App requests are isolated from conversation history and only use the opted-in
//! local inference backend. Untrusted requests cannot invoke tools or read files.
use crate::{client::Client, service, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use image::{codecs::png::PngEncoder, ExtendedColorType, ImageEncoder, ImageFormat, ImageReader};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::Cursor;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const MAX_HEADER: usize = 64 << 10;
const MAX_UPLOAD: usize = 1536 << 10;
const CHUNK: usize = 12 << 10;
const MAX_QUESTIONS: usize = 4;
const MAX_PER_APP: usize = 2;
const REQUEST_LIMIT: Duration = Duration::from_secs(170);
const INSTRUCTIONS: &str = "Answer the app's question directly. This is an isolated request with no tools or access to conversation history. If a schema is supplied, return one JSON value matching it.";

#[derive(Clone)]
pub(crate) enum Backend {
    Ollama(String),
    EchoTest,
}

#[derive(Debug)]
struct AppError {
    code: &'static str,
    message: &'static str,
}

type AppResult<T> = std::result::Result<T, AppError>;

fn invalid(message: &'static str) -> AppError {
    AppError {
        code: "invalid",
        message,
    }
}

fn failed(id: u32, error: AppError) -> Value {
    json!({"t":"llm_result", "id":id, "ok":false, "code":error.code, "error":error.message})
}

fn request_id(packet: &Value) -> Option<u32> {
    packet["id"]
        .as_u64()
        .and_then(|id| u32::try_from(id).ok())
        .filter(|id| *id != 0)
}

struct IncomingImage {
    kind: String,
    width: u32,
    height: u32,
    bytes: Vec<u8>,
    received: Vec<bool>,
}

impl IncomingImage {
    fn new(metadata: &Value) -> AppResult<Self> {
        let kind = metadata["type"]
            .as_str()
            .ok_or(invalid("Missing image type."))?;
        let len = metadata["bytes"]
            .as_u64()
            .and_then(|n| usize::try_from(n).ok())
            .filter(|n| (1..=MAX_UPLOAD).contains(n))
            .ok_or(invalid("Invalid image size."))?;
        let width = metadata["width"]
            .as_u64()
            .and_then(|n| u32::try_from(n).ok())
            .unwrap_or(0);
        let height = metadata["height"]
            .as_u64()
            .and_then(|n| u32::try_from(n).ok())
            .unwrap_or(0);
        match kind {
            "png" | "jpeg" => {}
            "rgb"
                if (1..=768).contains(&width)
                    && (1..=768).contains(&height)
                    && u64::from(width) * u64::from(height) * 3 == len as u64 => {}
            _ => return Err(invalid("Expected JPEG, PNG, or bounded raw RGB image.")),
        }
        Ok(Self {
            kind: kind.into(),
            width,
            height,
            bytes: vec![0; len],
            received: vec![false; len.div_ceil(CHUNK)],
        })
    }

    /// The handset sends fixed-size chunks except for the tail. Accept them in
    /// any order, reject conflicting duplicates, and never count gaps as data.
    fn part(&mut self, offset: usize, data: &[u8]) -> AppResult<()> {
        if offset >= self.bytes.len()
            || offset % CHUNK != 0
            || data.len() != CHUNK.min(self.bytes.len() - offset)
        {
            return Err(invalid("Invalid image fragment."));
        }
        let index = offset / CHUNK;
        let destination = &mut self.bytes[offset..offset + data.len()];
        if self.received[index] && destination != data {
            return Err(invalid("Conflicting image fragment."));
        }
        destination.copy_from_slice(data);
        self.received[index] = true;
        Ok(())
    }

    fn ready(&self) -> bool {
        self.received.iter().all(|received| *received)
    }

    fn encoded(&self) -> AppResult<String> {
        if !self.ready() {
            return Err(invalid("Incomplete image."));
        }
        if self.kind == "rgb" {
            let mut png = Vec::new();
            PngEncoder::new(&mut png)
                .write_image(
                    &self.bytes,
                    self.width,
                    self.height,
                    ExtendedColorType::Rgb8,
                )
                .map_err(|_| invalid("Could not encode raw image."))?;
            return Ok(STANDARD.encode(png));
        }
        let format = if self.kind == "png" {
            ImageFormat::Png
        } else {
            ImageFormat::Jpeg
        };
        let (width, height) = ImageReader::with_format(Cursor::new(&self.bytes), format)
            .into_dimensions()
            .map_err(|_| invalid("Unreadable image header."))?;
        if width == 0
            || height == 0
            || width > 8192
            || height > 8192
            || u64::from(width) * u64::from(height) > 32_000_000
        {
            return Err(AppError {
                code: "too_large",
                message: "Image dimensions exceed the supported limit.",
            });
        }
        Ok(STANDARD.encode(&self.bytes))
    }
}

struct Question {
    id: u32,
    app: String,
    prompt: String,
    system: String,
    schema: Option<Value>,
    max_tokens: u64,
    images: Vec<IncomingImage>,
    received_at: Instant,
}

/// Never resolve schema resources outside the request. JSON Schema's normal
/// internal references remain useful for generated schemas and nested objects.
fn schema_is_local(schema: &Value, depth: usize) -> bool {
    if depth > 32 {
        return false;
    }
    match schema {
        Value::Object(fields) => fields.iter().all(|(key, value)| {
            if matches!(key.as_str(), "$ref" | "$dynamicRef" | "$recursiveRef") {
                if let Some(reference) = value.as_str() {
                    return reference.starts_with('#');
                }
            }
            schema_is_local(value, depth + 1)
        }),
        Value::Array(items) => items.iter().all(|value| schema_is_local(value, depth + 1)),
        _ => true,
    }
}

struct NoExternalSchema;

impl jsonschema::Retrieve for NoExternalSchema {
    fn retrieve(&self, _: &jsonschema::Uri<String>) -> Result<Value> {
        Err("External schema retrieval is disabled".into())
    }
}

fn text_field<'a>(packet: &'a Value, key: &str, limit: usize) -> AppResult<&'a str> {
    match &packet[key] {
        Value::Null => Ok(""),
        Value::String(text) if text.len() <= limit => Ok(text),
        _ => Err(invalid("Invalid or oversized request text.")),
    }
}

impl Question {
    fn parse(id: u32, packet: &Value) -> AppResult<Self> {
        if packet.to_string().len() > MAX_HEADER {
            return Err(AppError {
                code: "too_large",
                message: "App request header is too large.",
            });
        }
        let app = text_field(packet, "app", 64)?;
        if app.is_empty() || app.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return Err(invalid("Invalid app name."));
        }
        let prompt = text_field(packet, "prompt", 32_000)?;
        let system = text_field(packet, "system", 8_000)?;
        let images = match &packet["images"] {
            Value::Null => Vec::new(),
            Value::Array(items) if items.len() <= 4 => items
                .iter()
                .map(IncomingImage::new)
                .collect::<AppResult<Vec<_>>>()?,
            _ => return Err(invalid("At most four images are allowed.")),
        };
        if images.iter().map(|image| image.bytes.len()).sum::<usize>() > MAX_UPLOAD {
            return Err(AppError {
                code: "too_large",
                message: "Combined image upload exceeds 1.5 MiB.",
            });
        }
        if prompt.trim().is_empty() && images.is_empty() {
            return Err(invalid("The request has no prompt or images."));
        }
        let schema = match &packet["schema"] {
            Value::Null => None,
            value
                if value.is_object()
                    && value.to_string().len() <= 16_384
                    && schema_is_local(value, 0) =>
            {
                Some(value.clone())
            }
            _ => {
                return Err(invalid(
                    "Expected a bounded JSON schema with internal references only.",
                ))
            }
        };
        let max_tokens = match &packet["max_tokens"] {
            Value::Null => 1200,
            value => value
                .as_u64()
                .filter(|n| *n > 0)
                .ok_or(invalid("Invalid token limit."))?
                .min(4000),
        };
        Ok(Self {
            id,
            app: app.into(),
            prompt: prompt.into(),
            system: system.into(),
            schema,
            max_tokens,
            images,
            received_at: Instant::now(),
        })
    }

    fn ready(&self) -> bool {
        self.images.iter().all(IncomingImage::ready)
    }

    fn payload(&self, model: &str, retry: bool) -> AppResult<Value> {
        let mut instructions = format!("{INSTRUCTIONS}\nApp: {}", self.app);
        if !self.system.is_empty() {
            instructions.push_str(&format!("\nApp instructions: {}", self.system));
        }
        if retry {
            instructions.push_str("\nThe previous answer did not match the schema. Return valid JSON that exactly matches it.");
        }
        let images = self
            .images
            .iter()
            .map(IncomingImage::encoded)
            .collect::<AppResult<Vec<_>>>()?;
        let mut user = json!({"role":"user", "content":if self.prompt.is_empty() { "Describe the image." } else { &self.prompt }});
        if !images.is_empty() {
            user["images"] = json!(images);
        }
        let mut body = json!({"model":model,"stream":false,"think":false,"messages":[{"role":"system","content":instructions},user],"options":{"num_predict":self.max_tokens,"num_ctx":8192,"temperature":0},"keep_alive":"10m"});
        if let Some(schema) = &self.schema {
            body["format"] = schema.clone();
        }
        Ok(body)
    }

    fn answer(self, backend: Backend, stop: Arc<AtomicBool>) -> Value {
        let id = self.id;
        let result = self.infer(&backend, &stop);
        match result {
            Ok(reply) => reply,
            Err(error) => failed(id, error),
        }
    }

    fn infer(&self, backend: &Backend, stop: &Arc<AtomicBool>) -> AppResult<Value> {
        // The dependency is compiled without its filesystem and HTTP retrieval
        // features. Explicitly reject requests that cannot compile locally.
        let validator = self
            .schema
            .as_ref()
            .map(|schema| {
                jsonschema::options()
                    .with_retriever(NoExternalSchema)
                    .with_pattern_options(
                        jsonschema::PatternOptions::regex()
                            .size_limit(1 << 20)
                            .dfa_size_limit(1 << 20),
                    )
                    .build(schema)
                    .map_err(|_| invalid("Invalid or unsupported JSON schema."))
            })
            .transpose()?;
        let model = match backend {
            Backend::Ollama(model) => model.as_str(),
            Backend::EchoTest => "echo-test",
        };
        for retry in [false, true] {
            if stop.load(Ordering::Relaxed) {
                return Err(AppError {
                    code: "busy",
                    message: "App request was stopped.",
                });
            }
            let remaining = REQUEST_LIMIT
                .checked_sub(self.received_at.elapsed())
                .ok_or(AppError {
                    code: "timeout",
                    message: "App request timed out.",
                })?;
            if let Backend::Ollama(model) = backend {
                service::validate_local_app_model(model, stop.clone(), remaining.min(Duration::from_secs(10)))
                    .map_err(|_| AppError { code: "unavailable", message: "App requests require an available local model. Remote Ollama models are disabled." })?;
            }
            let payload = self.payload(model, retry)?;
            let remaining = REQUEST_LIMIT
                .checked_sub(self.received_at.elapsed())
                .ok_or(AppError {
                    code: "timeout",
                    message: "App request timed out.",
                })?;
            let response = match backend {
                Backend::EchoTest => self.prompt.clone(),
                Backend::Ollama(_) => service::ollama_app_reply(
                    &payload,
                    stop.clone(),
                    remaining.min(Duration::from_secs(150)),
                )
                .map_err(|_| AppError {
                    code: "failed",
                    message: "The local model could not answer this app request.",
                })?,
            };
            let mut reply =
                json!({"t":"llm_result","id":self.id,"ok":true,"text":response,"model":model});
            if let Some(validator) = &validator {
                if let Ok(value) = serde_json::from_str::<Value>(&response) {
                    if validator.is_valid(&value) {
                        reply["json"] = value;
                        return Ok(reply);
                    }
                }
            } else {
                return Ok(reply);
            }
        }
        Err(invalid(
            "The local model did not return JSON matching the schema.",
        ))
    }
}

struct Active {
    id: u32,
    app: String,
    received_at: Instant,
    stop: Arc<AtomicBool>,
    worker: JoinHandle<Value>,
    respond: bool,
}

pub(crate) struct AppModel {
    backend: Option<Backend>,
    queue: VecDeque<Question>,
    active: Option<Active>,
}

impl AppModel {
    pub fn new(backend: Option<Backend>) -> Self {
        Self {
            backend,
            queue: VecDeque::new(),
            active: None,
        }
    }
    pub fn enabled(&self) -> bool {
        self.backend.is_some()
    }
    pub fn busy(&self) -> bool {
        self.active.is_some()
    }

    pub fn receive(&mut self, client: &mut Client, packet: &Value) -> Result<()> {
        let Some(id) = request_id(packet) else {
            return Ok(());
        };
        if !self.enabled() {
            return client.send(&failed(
                id,
                AppError {
                    code: "unavailable",
                    message: "Phone-app model access is disabled.",
                },
            ));
        }
        if self.queue.iter().any(|question| question.id == id)
            || self
                .active
                .as_ref()
                .is_some_and(|active| active.respond && active.id == id)
        {
            return Ok(());
        }
        let question = match Question::parse(id, packet) {
            Ok(question) => question,
            Err(error) => return client.send(&failed(id, error)),
        };
        let active = self.active.as_ref().filter(|active| active.respond);
        let app_count = self
            .queue
            .iter()
            .filter(|pending| pending.app == question.app)
            .count()
            + usize::from(active.is_some_and(|active| active.app == question.app));
        if self.queue.len() + usize::from(active.is_some()) >= MAX_QUESTIONS
            || app_count >= MAX_PER_APP
        {
            return client.send(&failed(
                id,
                AppError {
                    code: "busy",
                    message: "Too many waiting app requests.",
                },
            ));
        }
        self.queue.push_back(question);
        client.send(&json!({"t":"llm_status", "id":id, "message":"Waiting for the local model…"}))
    }

    pub fn part(&mut self, client: &mut Client, record: &[u8]) -> Result<()> {
        let Some(body) = record.strip_prefix(&[0x40]) else {
            return Ok(());
        };
        if body.len() <= 9 {
            return Ok(());
        }
        let id = u32::from_le_bytes(body[0..4].try_into().unwrap());
        let Some(index) = self.queue.iter().position(|question| question.id == id) else {
            return Ok(());
        };
        let image = usize::from(body[4]);
        let offset = u32::from_le_bytes(body[5..9].try_into().unwrap()) as usize;
        let result = self.queue[index]
            .images
            .get_mut(image)
            .ok_or(invalid("Invalid image index."))
            .and_then(|image| image.part(offset, &body[9..]));
        if let Err(error) = result {
            self.queue.remove(index);
            client.send(&failed(id, error))?;
        }
        Ok(())
    }

    pub fn cancel(&mut self, packet: &Value) {
        let Some(id) = request_id(packet) else {
            return;
        };
        self.queue.retain(|question| question.id != id);
        if let Some(active) = &mut self.active {
            if active.id == id {
                active.respond = false;
                active.stop.store(true, Ordering::Relaxed);
            }
        }
    }

    pub fn disconnect(&mut self) {
        self.queue.clear();
        if let Some(active) = &mut self.active {
            active.respond = false;
            active.stop.store(true, Ordering::Relaxed);
        }
    }

    /// Pump one isolated app request at a time. Conversation requests take
    /// priority, including stopping an app inference when the user speaks.
    pub fn tick(&mut self, client: &mut Client, may_start: bool, chat_waiting: bool) -> Result<()> {
        if self
            .active
            .as_ref()
            .is_some_and(|active| active.worker.is_finished())
        {
            let active = self.active.take().unwrap();
            let result = active.worker.join().unwrap_or_else(|_| {
                failed(
                    active.id,
                    AppError {
                        code: "failed",
                        message: "App model worker stopped.",
                    },
                )
            });
            if active.respond && client.ready() {
                client.send(&result)?;
            }
        }
        if !client.ready() {
            return Ok(());
        }
        if let Some(active) = &mut self.active {
            if active.respond && (chat_waiting || active.received_at.elapsed() >= REQUEST_LIMIT) {
                active.respond = false;
                active.stop.store(true, Ordering::Relaxed);
                let error = if chat_waiting {
                    AppError {
                        code: "busy",
                        message: "The user started a conversation. Please try again.",
                    }
                } else {
                    AppError {
                        code: "timeout",
                        message: "App request timed out.",
                    }
                };
                client.send(&failed(active.id, error))?;
            }
        }
        let mut index = 0;
        while index < self.queue.len() {
            if self.queue[index].received_at.elapsed() >= REQUEST_LIMIT {
                let question = self.queue.remove(index).unwrap();
                client.send(&failed(
                    question.id,
                    AppError {
                        code: "timeout",
                        message: "App request timed out.",
                    },
                ))?;
            } else {
                index += 1;
            }
        }
        if self.active.is_none() && may_start && !chat_waiting {
            if let (Some(backend), Some(index)) = (
                self.backend.clone(),
                self.queue.iter().position(Question::ready),
            ) {
                let question = self.queue.remove(index).unwrap();
                client.send(
                    &json!({"t":"llm_status","id":question.id,"message":"Asking the local model…"}),
                )?;
                let stop = Arc::new(AtomicBool::new(false));
                let worker_stop = stop.clone();
                let (id, app, received_at) =
                    (question.id, question.app.clone(), question.received_at);
                let worker = std::thread::spawn(move || question.answer(backend, worker_stop));
                self.active = Some(Active {
                    id,
                    app,
                    received_at,
                    stop,
                    worker,
                    respond: true,
                });
            }
        }
        Ok(())
    }
}

impl Drop for AppModel {
    fn drop(&mut self) {
        self.disconnect();
        if let Some(active) = self.active.take() {
            let _ = active.worker.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn app_schema_and_images_are_bounded() {
        let mut question = Question::parse(1, &json!({"app":"meals","prompt":"{\"kcal\":2}","schema":{"type":"object","required":["kcal"],"properties":{"kcal":{"type":"integer","minimum":1}},"additionalProperties":false},"images":[{"type":"rgb","width":2,"height":1,"bytes":6}]})).unwrap();
        assert!(!question.ready());
        question.images[0].part(0, &[255, 0, 0, 0, 255, 0]).unwrap();
        assert!(question.ready());
        assert!(question.images[0].part(0, &[0; 6]).is_err());
        let payload = question.payload("test-model", false).unwrap();
        assert_eq!(payload["messages"].as_array().unwrap().len(), 2);
        let data = STANDARD
            .decode(payload["messages"][1]["images"][0].as_str().unwrap())
            .unwrap();
        assert_eq!(&data[..8], b"\x89PNG\r\n\x1a\n");
        assert_eq!(
            question.answer(Backend::EchoTest, Arc::new(AtomicBool::new(false)))["json"]["kcal"],
            2
        );
        assert!(Question::parse(
            2,
            &json!({"app":"meals","prompt":"x","schema":{"$ref":"file:///private.json"}})
        )
        .is_err());
        assert!(Question::parse(
            2,
            &json!({"app":"meals","prompt":"x","images":[{"type":"png","bytes":MAX_UPLOAD+1}]})
        )
        .is_err());
    }
    #[test]
    fn chunks_can_arrive_out_of_order_and_cannot_overwrite() {
        let length = CHUNK + 1;
        let mut image = IncomingImage::new(&json!({"type":"png","bytes":length})).unwrap();
        image.part(CHUNK, &[7]).unwrap();
        assert!(!image.ready());
        assert!(image.part(CHUNK, &[8]).is_err());
        image.part(0, &vec![1; CHUNK]).unwrap();
        assert!(image.ready());
        assert!(image.part(1, &[1]).is_err());
    }
    #[test]
    #[ignore = "uses an already-installed local vision-capable Ollama model"]
    fn local_ollama_app_schema_vision_smoke() {
        let model =
            std::env::var("VIOLET_WINDOWS_OLLAMA_MODEL").expect("choose an installed vision model");
        let pixels = [255, 0, 0].repeat(96 * 96);
        let mut question = Question::parse(5, &json!({"app":"vision-test","prompt":"What is the dominant color of the supplied image?","schema":{"type":"object","required":["color"],"properties":{"color":{"enum":["red","green","blue"]}},"additionalProperties":false},"max_tokens":128,"images":[{"type":"rgb","width":96,"height":96,"bytes":pixels.len()}]})).unwrap();
        for (index, part) in pixels.chunks(CHUNK).enumerate() {
            question.images[0].part(index * CHUNK, part).unwrap();
        }
        let result = question.answer(Backend::Ollama(model), Arc::new(AtomicBool::new(false)));
        assert_eq!(
            result["ok"], true,
            "synthetic model request failed: {result}"
        );
        assert_eq!(result["json"]["color"], "red");
    }

    #[test]
    fn invalid_model_json_returns_an_error() {
        let question=Question::parse(3,&json!({"app":"meals","prompt":"{\"kcal\":\"wrong\"}","schema":{"type":"object","properties":{"kcal":{"type":"integer"}}}})).unwrap();
        assert_eq!(
            question.answer(Backend::EchoTest, Arc::new(AtomicBool::new(false)))["code"],
            "invalid"
        );
    }
}
