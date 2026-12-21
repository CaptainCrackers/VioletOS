//! Local half-duplex voice transport. The speech subprocess owns its model and
//! communicates through bounded binary frames; the relay loop never waits on it.
use crate::{
    client::Client,
    voice_codec::{mulaw, unmulaw},
    Result,
};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const SAMPLE_RATE: usize = 16_000;
const MAX_MIC_BYTES: usize = SAMPLE_RATE * 20 * 2;
const MAX_FRAME: usize = 8 * 1024 * 1024;
const END_SILENCE: usize = SAMPLE_RATE * 8 / 10;
const SEGMENT_BYTES: usize = 24_000 * 2 / 2;

#[derive(Default)]
struct Capture {
    pcm: Vec<u8>,
    silence: usize,
    voiced: usize,
}

impl Capture {
    fn push(&mut self, record: &[u8]) -> Option<Vec<u8>> {
        let (&kind, body) = record.split_first()?;
        match kind {
            0x20 | 0x22 => {
                if body.len() > 32_000 || (kind == 0x20 && body.len() % 2 != 0) {
                    return None;
                }
                let decoded;
                let samples = if kind == 0x22 {
                    decoded = unmulaw(body);
                    &decoded
                } else {
                    body
                };
                let voiced = samples
                    .chunks_exact(2)
                    .any(|b| i16::from_le_bytes([b[0], b[1]]).unsigned_abs() > 500);
                if voiced {
                    self.voiced += samples.len() / 2;
                    self.silence = 0;
                } else {
                    self.silence += samples.len() / 2;
                }
                if self.voiced > 0 {
                    let available = MAX_MIC_BYTES - self.pcm.len();
                    self.pcm
                        .extend_from_slice(&samples[..samples.len().min(available)]);
                }
            }
            0x23 if body.len() == 4 => {
                let count = u32::from_le_bytes(body.try_into().ok()?) as usize;
                self.silence = self.silence.saturating_add(count);
                if self.voiced > 0 {
                    let bytes = count.saturating_mul(2).min(MAX_MIC_BYTES - self.pcm.len());
                    self.pcm.resize(self.pcm.len() + bytes, 0);
                }
            }
            _ => return None,
        }
        if self.silence >= END_SILENCE || self.pcm.len() >= MAX_MIC_BYTES {
            self.finish()
        } else {
            None
        }
    }

    fn finish(&mut self) -> Option<Vec<u8>> {
        let voiced = self.voiced;
        let pcm = std::mem::take(&mut self.pcm);
        self.silence = 0;
        self.voiced = 0;
        (voiced >= SAMPLE_RATE / 10).then_some(pcm)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Operation {
    Recognize = 1,
    Synthesize = 2,
}
struct Request {
    generation: u64,
    operation: Operation,
    body: Vec<u8>,
}
struct Response {
    generation: u64,
    operation: Operation,
    result: Result<Vec<u8>>,
}

fn read_response(reader: &mut impl Read) -> Result<Vec<u8>> {
    let mut header = [0; 5];
    reader.read_exact(&mut header)?;
    let size = u32::from_le_bytes(header[1..].try_into()?) as usize;
    if size > MAX_FRAME {
        return Err("Oversized speech response".into());
    }
    let mut body = vec![0; size];
    reader.read_exact(&mut body)?;
    match header[0] {
        0 => Ok(body),
        1 => Err(format!("Local speech engine: {}", String::from_utf8_lossy(&body)).into()),
        _ => Err("Invalid speech response".into()),
    }
}

struct Engine {
    child: Child,
    requests: Option<SyncSender<Request>>,
    responses: Receiver<Response>,
    thread: Option<JoinHandle<()>>,
}

impl Engine {
    fn start() -> Result<Self> {
        use std::os::windows::process::CommandExt;
        let root = std::env::current_exe()?
            .ancestors()
            .map(PathBuf::from)
            .find(|root| root.join("voice_worker.py").is_file())
            .ok_or("Run the Windows companion from the source checkout to use local speech")?;
        let python = root.join("target/voice-runtime/Scripts/python.exe");
        if !python.is_file() || !root.join("target/voice-model/model.bin").is_file() {
            return Err("Run python -B companion/windows/prepare_voice.py first".into());
        }
        let mut child = Command::new(python)
            .arg("-B")
            .arg(root.join("voice_worker.py"))
            .arg("--serve")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .creation_flags(0x08000000)
            .spawn()?;
        let mut input = child.stdin.take().ok_or("Missing speech stdin")?;
        let mut output = child.stdout.take().ok_or("Missing speech stdout")?;
        let (send, requests) = mpsc::sync_channel::<Request>(1);
        let (responses, receive) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            if read_response(&mut output).is_err() {
                return;
            }
            while let Ok(request) = requests.recv() {
                let result = (|| -> Result<Vec<u8>> {
                    let mut header = [0; 5];
                    header[0] = request.operation as u8;
                    header[1..].copy_from_slice(&(request.body.len() as u32).to_le_bytes());
                    input.write_all(&header)?;
                    input.write_all(&request.body)?;
                    input.flush()?;
                    read_response(&mut output)
                })();
                if responses
                    .send(Response {
                        generation: request.generation,
                        operation: request.operation,
                        result,
                    })
                    .is_err()
                {
                    break;
                }
            }
        });
        Ok(Self {
            child,
            requests: Some(send),
            responses: receive,
            thread: Some(thread),
        })
    }

    fn send(&self, request: Request) -> Result<()> {
        self.requests
            .as_ref()
            .ok_or("Speech engine stopped")?
            .try_send(request)
            .map_err(|_| "Speech engine stopped".into())
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.requests.take();
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

pub enum Update {
    Transcript(String),
    NoSpeech,
    PlaybackComplete,
    Error(String),
}

pub struct Voice {
    engine: Engine,
    capture: Capture,
    listening: bool,
    speech_mulaw: bool,
    generation: u64,
    pending: Option<Operation>,
    requested_at: Instant,
    voice_id: Option<String>,
    speech: Vec<u8>,
    offset: usize,
    segment: u32,
    waiting: Option<Instant>,
    cooldown: Instant,
}

impl Voice {
    pub fn start() -> Result<Self> {
        Ok(Self {
            engine: Engine::start()?,
            capture: Capture::default(),
            listening: false,
            speech_mulaw: false,
            generation: 0,
            pending: None,
            requested_at: Instant::now(),
            voice_id: None,
            speech: Vec::new(),
            offset: 0,
            segment: 0,
            waiting: None,
            cooldown: Instant::now(),
        })
    }

    pub fn reset(&mut self) {
        self.generation += 1;
        self.capture = Capture::default();
        self.pending = None;
        self.voice_id = None;
        self.speech.clear();
        self.waiting = None;
        self.cooldown = Instant::now() + Duration::from_millis(800);
    }

    pub fn hello(&mut self, listening: bool, speech_mulaw: bool) {
        self.reset();
        self.listening = listening;
        self.speech_mulaw = speech_mulaw;
    }
    pub fn busy(&self) -> bool {
        self.pending.is_some()
            || self.voice_id.is_some()
            || self.waiting.is_some()
            || !self.speech.is_empty()
    }
    pub fn blocks_dispatch(&self) -> bool {
        self.pending.is_some() || !self.speech.is_empty()
    }
    fn request(&mut self, operation: Operation, body: Vec<u8>) -> Result<()> {
        self.engine.send(Request {
            generation: self.generation,
            operation,
            body,
        })?;
        self.pending = Some(operation);
        self.requested_at = Instant::now();
        Ok(())
    }
    pub fn microphone(&mut self, record: &[u8], model_busy: bool) -> Result<()> {
        if !self.listening || self.busy() || model_busy || Instant::now() < self.cooldown {
            self.capture = Capture::default();
            return Ok(());
        }
        if let Some(pcm) = self.capture.push(record) {
            self.request(Operation::Recognize, pcm)?;
        }
        Ok(())
    }
    pub fn mic_gate(&mut self, packet: &Value, model_busy: bool) -> Result<()> {
        self.listening = packet["listening"] == true;
        if !self.listening {
            if packet["end"] != true && self.pending == Some(Operation::Recognize) {
                self.reset();
            }
            if let Some(pcm) = self.capture.finish() {
                if packet["end"] == true && !self.busy() && !model_busy {
                    self.request(Operation::Recognize, pcm)?;
                }
            }
        }
        Ok(())
    }
    pub fn set_turn(&mut self, id: String) {
        self.voice_id = Some(id);
    }
    pub fn complete_turn(&mut self, id: &str, reply: Option<&str>) -> Result<bool> {
        if self.voice_id.as_deref() != Some(id) {
            return Ok(false);
        }
        self.voice_id = None;
        if let Some(text) = reply {
            let text: String = text.chars().take(4096).collect();
            self.request(Operation::Synthesize, text.into_bytes())?;
            Ok(true)
        } else {
            Ok(false)
        }
    }
    pub fn report(&mut self, packet: &Value) {
        let msg = &packet["msg"];
        if self.waiting.is_some() && msg["seg"].as_u64() == Some(self.segment as u64) {
            if msg["type"] == "played" && msg["done"] == true {
                self.waiting = None;
            } else if msg["type"] == "stopped" {
                self.reset();
            }
        }
    }
    pub fn tick(&mut self, client: &mut Client) -> Result<Option<Update>> {
        if self.pending.is_some() && self.requested_at.elapsed() > Duration::from_secs(120) {
            return Err("Local speech request timed out".into());
        }
        loop {
            match self.engine.responses.try_recv() {
                Ok(response) if response.generation != self.generation => continue,
                Ok(response) => {
                    self.pending = None;
                    match response.result {
                        Ok(body) if response.operation == Operation::Recognize => {
                            let text = String::from_utf8(body)?;
                            return Ok(Some(if text.trim().is_empty() {
                                Update::NoSpeech
                            } else {
                                Update::Transcript(text)
                            }));
                        }
                        Ok(body) if !body.is_empty() && body.len() % 2 == 0 => {
                            self.speech = body;
                            self.offset = 0;
                        }
                        Ok(_) => {
                            return Ok(Some(Update::Error("Invalid synthesized speech".into())))
                        }
                        Err(error) => return Ok(Some(Update::Error(error.to_string()))),
                    }
                }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    return Err("Local speech engine stopped".into())
                }
            }
        }
        if let Some(at) = self.waiting {
            if at.elapsed() > Duration::from_secs(6) {
                self.reset();
                client.send(&json!({"t":"audio","ctl":{"type":"stop"}}))?;
                return Ok(Some(Update::Error(
                    "Phone speech playback timed out".into(),
                )));
            }
        } else if !self.speech.is_empty() {
            if self.offset == self.speech.len() {
                self.speech.clear();
                self.cooldown = Instant::now() + Duration::from_millis(800);
                return Ok(Some(Update::PlaybackComplete));
            }
            let end = (self.offset + SEGMENT_BYTES).min(self.speech.len());
            self.segment = self.segment.wrapping_add(1);
            let samples = &self.speech[self.offset..end];
            let mut record = vec![if self.speech_mulaw { 0x24 } else { 0x21 }];
            record.extend_from_slice(&self.segment.to_le_bytes());
            if self.speech_mulaw {
                record.extend(mulaw(samples));
            } else {
                record.extend_from_slice(samples);
            }
            client.send_record(&record)?;
            self.offset = end;
            self.waiting = Some(Instant::now());
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn endpoint_and_silence_are_bounded() {
        let mut capture = Capture::default();
        let mut voice = vec![0x22];
        voice.extend(vec![0x80; 2000]);
        assert!(capture.push(&voice).is_none());
        let mut silence = vec![0x23];
        silence.extend(u32::MAX.to_le_bytes());
        let pcm = capture.push(&silence).unwrap();
        assert_eq!(pcm.len(), MAX_MIC_BYTES);
        assert!(capture.push(&silence).is_none());
        assert_eq!(
            unmulaw(&[0xff, 0x7f, 0x80, 0x00]),
            [0, 0, 0, 0, 124, 125, 132, 130]
        );
    }
}
