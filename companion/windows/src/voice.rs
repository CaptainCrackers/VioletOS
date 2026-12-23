//! Local conversational voice transport. The speech subprocess owns its model and
//! communicates through bounded binary frames; the relay loop never waits on it.
use crate::{
    client::Client,
    voice_codec::{mulaw, unmulaw},
    Result,
};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

pub trait VoiceTransport {
    fn send(&mut self, message: &Value) -> Result<()>;
    fn send_record(&mut self, record: &[u8]) -> Result<()>;
}
impl VoiceTransport for Client {
    fn send(&mut self, message: &Value) -> Result<()> {
        Client::send(self, message)
    }
    fn send_record(&mut self, record: &[u8]) -> Result<()> {
        Client::send_record(self, record)
    }
}
const SAMPLE_RATE: usize = 16_000;
const MAX_MIC_BYTES: usize = SAMPLE_RATE * 20 * 2;
const MAX_FRAME: usize = 8 * 1024 * 1024;
const END_SILENCE: usize = SAMPLE_RATE * 8 / 10;
const SEGMENT_BYTES: usize = 24_000 * 2;
const BARGE_SAMPLES: usize = SAMPLE_RATE / 5;
const PRE_ROLL_BYTES: usize = SAMPLE_RATE * 2 * 320 / 1000;
const ECHO_TAIL: Duration = Duration::from_millis(800);

// Queue phrases as soon as a sentence or useful clause is available. Avoid
// splitting UTF-8 or speaking an unfinished word from a model token stream.
fn speech_boundary(text: &str, final_chunk: bool) -> Option<usize> {
    let mut whitespace = None;
    for (index, ch) in text.char_indices() {
        let end = index + ch.len_utf8();
        if ch.is_whitespace() {
            whitespace = Some(index);
        }
        if end >= 24
            && matches!(ch, '.' | '!' | '?' | '\n' | ';' | ':')
            && (text
                .get(end..)
                .and_then(|rest| rest.chars().next())
                .is_some_and(char::is_whitespace)
                || final_chunk)
        {
            return Some(end);
        }
        if end >= 160 {
            if let Some(boundary) = whitespace.filter(|boundary| *boundary >= 24) {
                return Some(boundary);
            }
            // Bound even unusually long unbroken strings.
            if end >= 320 {
                return Some(end);
            }
        }
    }
    final_chunk.then_some(text.len()).filter(|n| *n > 0)
}

// The phone already gates acoustic echo. Compare the remaining transcription
// with the current reply to catch residual speaker audio, including its tail.
fn words(text: &str) -> Vec<String> {
    text.split(|ch: char| !ch.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(str::to_lowercase)
        .collect()
}

fn likely_echo(transcript: &str, reply: &str, tail: bool) -> bool {
    let heard = words(transcript);
    let said = words(reply);
    let minimum = if tail { 3 } else { 2 };
    if heard.len() < minimum || said.len() < minimum {
        return false;
    }
    // A novel interruption word must always get through even if the rest of
    // the utterance contains the speaker's echo.
    if heard
        .iter()
        .any(|word| matches!(word.as_str(), "stop" | "wait" | "pause") && !said.contains(word))
    {
        return false;
    }
    let allowance = usize::from(heard.len() >= 5);
    (heard.len()..=heard.len() + allowance).any(|size| {
        size <= said.len()
            && said.windows(size).any(|window| {
                if window.len() == heard.len() {
                    return heard
                        .iter()
                        .zip(window)
                        .filter(|(a, b)| a != b)
                        .take(allowance + 1)
                        .count()
                        <= allowance;
                }
                // The recognizer can omit a word. Do not ignore an extra word
                // from the microphone: it might be the user's interruption.
                let mismatch = heard
                    .iter()
                    .zip(window)
                    .position(|(a, b)| a != b)
                    .unwrap_or(heard.len());
                heard[mismatch..] == window[mismatch + 1..]
            })
    })
}

#[derive(Default)]
struct Capture {
    pcm: Vec<u8>,
    pre_roll: Vec<u8>,
    silence: usize,
    voiced: usize,
    last_audio: Option<Instant>,
    level: u8,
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
                let peak = samples
                    .chunks_exact(2)
                    .map(|b| i16::from_le_bytes([b[0], b[1]]).unsigned_abs())
                    .max()
                    .unwrap_or(0);
                let voiced = peak > 250;
                self.level = if voiced {
                    ((u32::from(peak) * 10 / 12000).clamp(1, 10)) as u8
                } else {
                    0
                };
                if voiced {
                    if self.voiced == 0 {
                        self.pcm.append(&mut self.pre_roll);
                    }
                    self.last_audio = Some(Instant::now());
                    self.voiced += samples.len() / 2;
                    self.silence = 0;
                } else {
                    self.silence += samples.len() / 2;
                }
                if self.voiced > 0 {
                    let available = MAX_MIC_BYTES - self.pcm.len();
                    self.pcm
                        .extend_from_slice(&samples[..samples.len().min(available)]);
                } else {
                    // The handset supplies its own short pre-roll. Preserve its
                    // quiet consonants without accumulating arbitrary silence.
                    let keep = samples.len().min(PRE_ROLL_BYTES);
                    let discard = (self.pre_roll.len() + keep).saturating_sub(PRE_ROLL_BYTES);
                    self.pre_roll.drain(..discard);
                    self.pre_roll
                        .extend_from_slice(&samples[samples.len() - keep..]);
                }
            }
            0x23 if body.len() == 4 => {
                let count = u32::from_le_bytes(body.try_into().ok()?) as usize;
                self.silence = self.silence.saturating_add(count);
                self.level = 0;
                if count >= PRE_ROLL_BYTES / 2 {
                    self.pre_roll.clear();
                }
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
        self.last_audio = None;
        self.pre_roll.clear();
        self.level = 0;
        (voiced >= SAMPLE_RATE / 10).then_some(pcm)
    }
}

const DICTATION_CHUNK: usize = SAMPLE_RATE * 18 * 2;
const DICTATION_LIMIT: usize = SAMPLE_RATE * 90 * 2;
const DICTATION_TEXT_LIMIT: usize = 1024;

#[derive(Default)]
struct Dictation {
    id: u32,
    captured: usize,
    pcm: Vec<u8>,
    chunks: VecDeque<Vec<u8>>,
    text: String,
    finishing: bool,
}

impl Dictation {
    fn audio(&mut self, pcm: &[u8]) {
        if self.finishing || pcm.is_empty() || pcm.len() % 2 != 0 || pcm.len() > 32_000 {
            return;
        }
        let size = pcm.len().min(DICTATION_LIMIT - self.captured);
        self.captured += size;
        self.pcm.extend_from_slice(&pcm[..size]);
        if self.pcm.len() >= DICTATION_CHUNK {
            let rest = self.pcm.split_off(DICTATION_CHUNK);
            self.chunks
                .push_back(std::mem::replace(&mut self.pcm, rest));
        }
        if self.captured == DICTATION_LIMIT {
            self.finish();
        }
    }

    fn finish(&mut self) {
        self.finishing = true;
        if !self.pcm.is_empty() {
            self.chunks.push_back(std::mem::take(&mut self.pcm));
        }
    }

    fn append_text(&mut self, text: &str) {
        let text = text.trim();
        if text.is_empty() || self.text.len() >= DICTATION_TEXT_LIMIT {
            return;
        }
        if !self.text.is_empty() {
            self.text.push(' ');
        }
        let mut size = text.len().min(DICTATION_TEXT_LIMIT - self.text.len());
        while !text.is_char_boundary(size) {
            size -= 1;
        }
        self.text.push_str(&text[..size]);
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceChoice {
    Automatic,
    Windows,
    Heart,
    Sarah,
    Emma,
    Michael,
}

impl VoiceChoice {
    pub const ALL: [Self; 6] = [
        Self::Automatic,
        Self::Heart,
        Self::Sarah,
        Self::Emma,
        Self::Michael,
        Self::Windows,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Self::Automatic => "Automatic (neural if prepared)",
            Self::Windows => "Windows speech",
            Self::Heart => "Heart · American English",
            Self::Sarah => "Sarah · American English",
            Self::Emma => "Emma · British English",
            Self::Michael => "Michael · American English",
        }
    }

    fn kokoro_voice(self) -> Option<&'static str> {
        match self {
            Self::Heart => Some("af_heart"),
            Self::Sarah => Some("af_sarah"),
            Self::Emma => Some("bf_emma"),
            Self::Michael => Some("am_michael"),
            _ => None,
        }
    }
}

struct Engine {
    child: Child,
    requests: Option<SyncSender<Request>>,
    responses: Receiver<Response>,
    thread: Option<JoinHandle<()>>,
}

impl Engine {
    fn start(choice: VoiceChoice) -> Result<Self> {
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
        let mut command = Command::new(python);
        if choice == VoiceChoice::Windows {
            command.env("VIOLET_WINDOWS_TTS", "sapi");
        } else if let Some(voice) = choice.kokoro_voice() {
            if !root
                .join("target/voice-model/kokoro/kokoro-v1.0.int8.onnx")
                .is_file()
            {
                return Err("Run prepare_voice.py to install the neural voice model".into());
            }
            command
                .env("VIOLET_WINDOWS_TTS", "kokoro")
                .env("VIOLET_WINDOWS_TTS_VOICE", voice);
        }
        let mut child = command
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoicePhase {
    Disabled,
    Ready,
    Listening,
    Capturing,
    Recognizing,
    Thinking,
    Speaking,
    Interrupted,
    Dictating,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VoiceStatus {
    pub phase: VoicePhase,
    pub level: u8,
}
impl VoiceStatus {
    pub const DISABLED: Self = Self {
        phase: VoicePhase::Disabled,
        level: 0,
    };
}
pub enum Update {
    Transcript { text: String, interrupted: bool },
    Resumed,
    NoSpeech,
    PlaybackStarted,
    PlaybackComplete,
    DictationComplete,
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
    reply_text: String,
    echo_tail_until: Instant,
    candidate_echo: Option<bool>,
    paused: bool,
    queued_capture: Option<Vec<u8>>,
    speech_queue: VecDeque<String>,
    streamed_bytes: usize,
    playback_started: bool,
    dictation: Option<Dictation>,
}

impl Voice {
    pub fn start(choice: VoiceChoice) -> Result<Self> {
        Ok(Self {
            engine: Engine::start(choice)?,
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
            reply_text: String::new(),
            echo_tail_until: Instant::now(),
            candidate_echo: None,
            paused: false,
            queued_capture: None,
            speech_queue: VecDeque::new(),
            streamed_bytes: 0,
            playback_started: false,
            dictation: None,
        })
    }

    pub fn reset(&mut self) {
        self.generation += 1;
        self.capture = Capture::default();
        self.pending = None;
        self.voice_id = None;
        self.speech.clear();
        self.offset = 0;
        self.waiting = None;
        self.reply_text.clear();
        self.echo_tail_until = Instant::now();
        self.candidate_echo = None;
        self.paused = false;
        self.queued_capture = None;
        self.speech_queue.clear();
        self.streamed_bytes = 0;
        self.playback_started = false;
        self.dictation = None;
    }

    pub fn hello(&mut self, listening: bool, speech_mulaw: bool) {
        self.reset();
        self.listening = listening;
        self.speech_mulaw = speech_mulaw;
    }
    pub fn status(&self) -> VoiceStatus {
        let phase = if self.dictation.is_some() {
            VoicePhase::Dictating
        } else if self.paused {
            VoicePhase::Interrupted
        } else if self.capture_pending() {
            VoicePhase::Recognizing
        } else if self.capture.voiced > 0 {
            VoicePhase::Capturing
        } else if self.playback_started
            || !self.speech.is_empty()
            || self.waiting.is_some()
            || self.pending == Some(Operation::Synthesize)
        {
            VoicePhase::Speaking
        } else if self.voice_id.is_some() {
            VoicePhase::Thinking
        } else if self.listening {
            VoicePhase::Listening
        } else {
            VoicePhase::Ready
        };
        let level = if self
            .capture
            .last_audio
            .is_some_and(|at| at.elapsed() < Duration::from_millis(180))
        {
            self.capture.level
        } else {
            0
        };
        VoiceStatus { phase, level }
    }
    pub fn blocks_dispatch(&self) -> bool {
        self.dictation.is_some()
            || self.pending.is_some()
            || !self.speech.is_empty()
            || self.capture.voiced > 0
            || self.queued_capture.is_some()
            || !self.speech_queue.is_empty()
            || self.waiting.is_some()
            || self.playback_started
    }

    fn capture_pending(&self) -> bool {
        self.pending == Some(Operation::Recognize) || self.queued_capture.is_some()
    }

    fn begin_recognition(&mut self, pcm: Vec<u8>) -> Result<()> {
        if self.pending == Some(Operation::Synthesize) {
            self.queued_capture = Some(pcm);
            Ok(())
        } else {
            self.request(Operation::Recognize, pcm)
        }
    }

    fn pause(&mut self, client: &mut impl VoiceTransport) -> Result<()> {
        if !self.paused && (self.waiting.is_some() || !self.speech.is_empty()) {
            client.send(&json!({"t":"audio","ctl":{"type":"pause"}}))?;
            self.paused = true;
        }
        Ok(())
    }

    fn resume(&mut self, client: &mut impl VoiceTransport) -> Result<bool> {
        let resumed = self.paused;
        if resumed {
            client.send(&json!({"t":"audio","ctl":{"type":"resume"}}))?;
            self.paused = false;
            if self.waiting.is_some() {
                self.waiting = Some(Instant::now());
            }
        }
        Ok(resumed
            || !self.speech.is_empty()
            || !self.speech_queue.is_empty()
            || self.voice_id.is_some())
    }

    fn interrupt(&mut self, client: &mut impl VoiceTransport) -> Result<bool> {
        let active = self.voice_id.is_some()
            || !self.speech.is_empty()
            || !self.speech_queue.is_empty()
            || self.playback_started
            || self.pending == Some(Operation::Synthesize);
        if !self.speech.is_empty() || self.paused || self.waiting.is_some() {
            client.send(&json!({"t":"audio","ctl":{"type":"stop"}}))?;
        }
        let heard_reply = if !self.speech.is_empty() || self.paused || self.waiting.is_some() {
            Some(self.reply_text.clone())
        } else {
            None
        };
        self.reset();
        if let Some(reply) = heard_reply {
            self.reply_text = reply;
            self.echo_tail_until = Instant::now() + ECHO_TAIL;
        }
        Ok(active)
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
    pub fn microphone(&mut self, record: &[u8], client: &mut impl VoiceTransport) -> Result<bool> {
        if self.dictation.is_some() || !self.listening || self.capture_pending() {
            return Ok(false);
        }
        let was_paused = self.paused;
        let before = self.capture.voiced;
        let completed = self.capture.push(record);
        if before == 0 && self.capture.voiced > 0 {
            self.candidate_echo = if !self.speech.is_empty() {
                Some(false)
            } else if Instant::now() < self.echo_tail_until {
                Some(true)
            } else {
                None
            };
        }
        if self.capture.voiced >= BARGE_SAMPLES || completed.is_some() {
            self.pause(client)?;
        }
        if let Some(pcm) = completed {
            self.begin_recognition(pcm)?;
        }
        Ok(!was_paused && self.paused)
    }

    pub fn mic_gate(&mut self, packet: &Value, client: &mut impl VoiceTransport) -> Result<bool> {
        self.listening = packet["listening"] == true;
        if packet["barge"] == true {
            self.interrupt(client)?;
            return Ok(true);
        }
        if !self.listening {
            let pcm = self.capture.finish();
            if packet["end"] == true {
                if let Some(pcm) = pcm.filter(|_| !self.capture_pending()) {
                    self.begin_recognition(pcm)?;
                }
            } else {
                if self.capture_pending() || self.paused {
                    self.interrupt(client)?;
                }
            }
        }
        Ok(false)
    }
    pub fn set_turn(&mut self, id: String) {
        self.voice_id = Some(id);
        self.streamed_bytes = 0;
        self.playback_started = false;
    }

    fn queue_reply(&mut self, text: &str, final_chunk: bool) {
        let mut limit = text.len().min(16384);
        while !text.is_char_boundary(limit) {
            limit -= 1;
        }
        while let Some(remaining) = text.get(self.streamed_bytes..limit) {
            let Some(boundary) = speech_boundary(remaining, final_chunk) else {
                break;
            };
            self.streamed_bytes += boundary;
            let phrase = remaining[..boundary].trim();
            if !phrase.is_empty() {
                self.speech_queue.push_back(phrase.to_owned());
            }
        }
    }

    pub fn stream_turn(&mut self, id: &str, text: &str) {
        if self.voice_id.as_deref() == Some(id) {
            self.queue_reply(text, false);
        }
    }

    pub fn complete_turn(
        &mut self,
        id: &str,
        reply: Option<&str>,
        client: &mut impl VoiceTransport,
    ) -> Result<bool> {
        if self.voice_id.as_deref() != Some(id) {
            return Ok(false);
        }
        if let Some(text) = reply {
            self.queue_reply(text, true);
            self.voice_id = None;
            Ok(self.playback_started
                || !self.speech_queue.is_empty()
                || !self.speech.is_empty()
                || self.pending == Some(Operation::Synthesize))
        } else {
            self.interrupt(client)?;
            Ok(false)
        }
    }

    pub fn report(&mut self, packet: &Value) {
        let msg = &packet["msg"];
        if self.waiting.is_some() && msg["seg"].as_u64() == Some(self.segment as u64) {
            if msg["type"] == "played" && msg["done"] == true {
                self.waiting = None;
            } else if msg["type"] == "stopped" {
                // A stop acknowledgement for this segment may follow a
                // user interruption; preserve any newly captured utterance.
                self.waiting = None;
            }
        }
    }
    /// Start, finish or cancel the phone's separate composer dictation stream.
    /// The id binds every PCM record and result to the active dictation session.
    pub fn dictation_control(
        &mut self,
        packet: &Value,
        client: &mut impl VoiceTransport,
    ) -> Result<bool> {
        let Some(id) = packet["id"].as_u64().and_then(|id| u32::try_from(id).ok()) else {
            return Ok(false);
        };
        match packet["action"].as_str() {
            Some("start") => {
                self.interrupt(client)?;
                self.listening = false;
                self.dictation = Some(Dictation {
                    id,
                    ..Default::default()
                });
                client.send(&json!({"t":"dictation","id":id,"ready":true}))?;
                return Ok(true);
            }
            Some("finish") if self.dictation.as_ref().is_some_and(|d| d.id == id) => {
                self.dictation.as_mut().unwrap().finish();
            }
            Some("cancel") if self.dictation.as_ref().is_some_and(|d| d.id == id) => self.reset(),
            _ => {}
        }
        Ok(false)
    }

    pub fn dictation_audio(&mut self, record: &[u8]) {
        if record.len() < 5 {
            return;
        }
        let id = u32::from_le_bytes(record[1..5].try_into().unwrap());
        if let Some(dictation) = self.dictation.as_mut().filter(|d| d.id == id) {
            dictation.audio(&record[5..]);
        }
    }

    fn tick_dictation(&mut self, client: &mut impl VoiceTransport) -> Result<Option<Update>> {
        loop {
            let response = match self.engine.responses.try_recv() {
                Ok(response) => response,
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    if let Some(dictation) = self.dictation.as_ref() {
                        client.send(&json!({"t":"dictation","id":dictation.id,"text":dictation.text,"final":true,"error":"Local speech engine stopped"}))?;
                    }
                    self.reset();
                    return Ok(Some(Update::Error("Local speech engine stopped".into())));
                }
            };
            if response.generation != self.generation {
                continue;
            }
            self.pending = None;
            let Some(dictation) = self.dictation.as_mut() else {
                return Ok(None);
            };
            match response.result {
                Ok(body) if response.operation == Operation::Recognize => {
                    dictation.append_text(&String::from_utf8(body)?);
                    client.send(&json!({"t":"dictation","id":dictation.id,"text":dictation.text,"final":false}))?;
                }
                _ => {
                    client.send(&json!({"t":"dictation","id":dictation.id,"text":dictation.text,"final":true,"error":"Local dictation failed"}))?;
                    self.reset();
                    return Ok(Some(Update::Error("Local dictation failed".into())));
                }
            }
        }
        if self.pending.is_none() {
            let Some(dictation) = self.dictation.as_mut() else {
                return Ok(None);
            };
            if let Some(chunk) = dictation.chunks.pop_front() {
                self.request(Operation::Recognize, chunk)?;
            } else if dictation.finishing {
                client.send(
                    &json!({"t":"dictation","id":dictation.id,"text":dictation.text,"final":true}),
                )?;
                self.dictation = None;
                return Ok(Some(Update::DictationComplete));
            }
        }
        Ok(None)
    }

    pub fn tick(&mut self, client: &mut impl VoiceTransport) -> Result<Option<Update>> {
        if self.pending.is_some() && self.requested_at.elapsed() > Duration::from_secs(120) {
            return Err("Local speech request timed out".into());
        }
        if self.dictation.is_some() {
            return self.tick_dictation(client);
        }
        // A lost final silence record must not leave the player paused forever.
        if !self.capture_pending()
            && self
                .capture
                .last_audio
                .is_some_and(|at| at.elapsed() >= Duration::from_millis(1200))
        {
            if let Some(pcm) = self.capture.finish() {
                self.begin_recognition(pcm)?;
            }
        }
        loop {
            match self.engine.responses.try_recv() {
                Ok(response) if response.generation != self.generation => continue,
                Ok(response) => {
                    self.pending = None;
                    match response.result {
                        Ok(body) if response.operation == Operation::Recognize => {
                            let text = String::from_utf8(body)?;
                            let echo = self
                                .candidate_echo
                                .take()
                                .is_some_and(|tail| likely_echo(&text, &self.reply_text, tail));
                            if text.trim().is_empty() || echo {
                                return Ok(Some(if self.resume(client)? {
                                    Update::Resumed
                                } else {
                                    Update::NoSpeech
                                }));
                            }
                            let interrupted = self.interrupt(client)?;
                            return Ok(Some(Update::Transcript { text, interrupted }));
                        }
                        Ok(body) if !body.is_empty() && body.len() % 2 == 0 => {
                            // PCM already handed to the guest can be discarded.
                            // Append the next phrase while the previous one plays.
                            self.speech.drain(..self.offset);
                            self.offset = 0;
                            self.speech.extend(body);
                            if let Some(pcm) = self.queued_capture.take() {
                                self.begin_recognition(pcm)?;
                            }
                        }
                        Ok(_) => {
                            if let Some(pcm) = self.queued_capture.take() {
                                self.begin_recognition(pcm)?;
                            }
                            return Ok(Some(Update::Error("Invalid synthesized speech".into())));
                        }
                        Err(error) => {
                            if response.operation == Operation::Recognize {
                                self.resume(client)?;
                            }
                            if let Some(pcm) = self.queued_capture.take() {
                                self.begin_recognition(pcm)?;
                            }
                            return Ok(Some(Update::Error(error.to_string())));
                        }
                    }
                }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    return Err("Local speech engine stopped".into())
                }
            }
        }
        if self.paused || self.capture_pending() || self.capture.voiced > 0 {
            return Ok(None);
        }
        if self.pending.is_none() && self.speech.len().saturating_sub(self.offset) < 24_000 * 2 * 6
        {
            if let Some(phrase) = self.speech_queue.pop_front() {
                if !self.reply_text.is_empty() {
                    self.reply_text.push(' ');
                }
                self.reply_text.push_str(&phrase);
                self.request(Operation::Synthesize, phrase.into_bytes())?;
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
        } else {
            if self.offset == self.speech.len() {
                if !self.speech.is_empty() {
                    self.echo_tail_until = Instant::now() + ECHO_TAIL;
                }
                self.speech.clear();
                self.offset = 0;
                if self.playback_started
                    && self.voice_id.is_none()
                    && self.pending.is_none()
                    && self.speech_queue.is_empty()
                {
                    self.playback_started = false;
                    self.echo_tail_until = Instant::now() + ECHO_TAIL;
                    return Ok(Some(Update::PlaybackComplete));
                }
                return Ok(None);
            }
            let first = !self.playback_started;
            self.playback_started = true;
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
            if first {
                return Ok(Some(Update::PlaybackStarted));
            }
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "uses the prepared local speech engine and synthetic PC microphone audio"]
    fn desktop_voice_acceptance() {
        #[derive(Default)]
        struct Audio {
            segment: Option<u32>,
            paused: bool,
            stopped: bool,
        }
        impl VoiceTransport for Audio {
            fn send(&mut self, message: &Value) -> Result<()> {
                match message["ctl"]["type"].as_str() {
                    Some("pause") => self.paused = true,
                    Some("stop") => {
                        self.stopped = true;
                        self.segment = None;
                    }
                    _ => (),
                }
                Ok(())
            }
            fn send_record(&mut self, record: &[u8]) -> Result<()> {
                assert_eq!(record[0], 0x21);
                self.segment = Some(u32::from_le_bytes(record[1..5].try_into().unwrap()));
                Ok(())
            }
        }
        let root = std::env::current_exe()
            .unwrap()
            .ancestors()
            .map(PathBuf::from)
            .find(|root| root.join("voice_worker.py").is_file())
            .unwrap();
        let waveform = |phrase: &str| {
            let output = Command::new(root.join("target/voice-runtime/Scripts/python.exe"))
                .current_dir(&root).args(["-B", "-c", "import sys, numpy as np; from voice_worker import sapi_synthesize; x=np.frombuffer(sapi_synthesize(sys.argv[1]),dtype='<i2'); sys.stdout.buffer.write(np.interp(np.arange(0,len(x),1.5),np.arange(len(x)),x).astype('<i2').tobytes())", phrase]).output().unwrap();
            assert!(output.status.success());
            output.stdout
        };
        let first = waveform("Hello Violet this is a desktop voice test");
        let second = waveform("Wait I have a different question");
        let mut audio = Audio::default();
        let mut voice = Voice::start(VoiceChoice::Windows).unwrap();
        voice.hello(true, false);
        let feed = |voice: &mut Voice, audio: &mut Audio, samples: &[u8]| {
            let mut pcm = vec![0; 6400];
            pcm.extend_from_slice(samples);
            pcm.resize(pcm.len() + 32000, 0);
            for chunk in pcm.chunks(640) {
                let mut record = vec![0x20];
                record.extend_from_slice(chunk);
                voice.microphone(&record, audio).unwrap();
            }
        };
        let transcript = |voice: &mut Voice, audio: &mut Audio| {
            let deadline = Instant::now() + Duration::from_secs(120);
            loop {
                assert!(Instant::now() < deadline, "Speech recognition timed out");
                if let Some(Update::Transcript { text, interrupted }) = voice.tick(audio).unwrap() {
                    break (text, interrupted);
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        };
        feed(&mut voice, &mut audio, &first);
        let (text, _) = transcript(&mut voice, &mut audio);
        assert!(text.to_lowercase().contains("desktop voice test"), "{text}");
        voice.set_turn("one".into());
        voice
            .complete_turn(
                "one",
                Some("Hello, this is a longer reply to test natural interruption."),
                &mut audio,
            )
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(120);
        while audio.segment.is_none() {
            assert!(Instant::now() < deadline, "Speech synthesis timed out");
            voice.tick(&mut audio).unwrap();
            std::thread::sleep(Duration::from_millis(10));
        }
        feed(&mut voice, &mut audio, &second);
        let (text, interrupted) = transcript(&mut voice, &mut audio);
        assert!(text.to_lowercase().contains("different question"), "{text}");
        assert!(interrupted && audio.paused && audio.stopped);
        voice.set_turn("two".into());
        voice
            .complete_turn("two", Some("Of course. What is your question?"), &mut audio)
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(120);
        loop {
            assert!(Instant::now() < deadline, "Follow-up playback timed out");
            if let Some(segment) = audio.segment.take() {
                voice.report(&json!({"msg":{"type":"played","seg":segment,"done":true}}));
            }
            if matches!(
                voice.tick(&mut audio).unwrap(),
                Some(Update::PlaybackComplete)
            ) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    #[test]
    fn dictation_chunks_and_text_have_hard_limits() {
        let mut state = Dictation::default();
        for _ in 0..100 {
            state.audio(&vec![1; 32000]);
        }
        assert_eq!(state.captured, DICTATION_LIMIT);
        assert!(state.finishing);
        assert_eq!(
            state.chunks.iter().map(Vec::len).sum::<usize>(),
            DICTATION_LIMIT
        );
        assert!(state.chunks.iter().all(|p| p.len() <= DICTATION_CHUNK));
        state.append_text("First sentence.");
        state.append_text("Second sentence.");
        assert_eq!(state.text, "First sentence. Second sentence.");
        state.append_text(&"é".repeat(1024));
        assert!(state.text.len() <= DICTATION_TEXT_LIMIT);
    }
    #[test]
    fn streamed_phrase_boundaries_are_utf8_safe() {
        let text = "Hello, this is a first sentence. A partial";
        let boundary = speech_boundary(text, false).unwrap();
        assert_eq!(&text[..boundary], "Hello, this is a first sentence.");
        assert_eq!(speech_boundary(&text[boundary..], false), None);
        assert_eq!(speech_boundary("éclair", true), Some("éclair".len()));
        assert!(speech_boundary(&"é".repeat(500), false).is_some_and(|n| n % 2 == 0));
    }
    #[test]
    fn echo_filter_preserves_short_and_novel_replies() {
        let reply = "The weather today is fine and sunny. Would you like to go outside?";
        assert!(likely_echo("weather today is fine and sunny", reply, false));
        assert!(likely_echo("today is fine", reply, true));
        assert!(likely_echo(
            "weather tonight is fine and sunny",
            reply,
            false
        ));
        assert!(likely_echo("weather today fine and sunny", reply, false));
        assert!(!likely_echo("weather today is fine and stop", reply, false));
        assert!(!likely_echo("go outside", reply, true));
        assert!(!likely_echo("stop", reply, false));
        assert!(!likely_echo("the weather tomorrow is rainy", reply, false));
    }
    #[test]
    fn quiet_preroll_is_bounded_and_preserved() {
        let mut capture = Capture::default();
        let mut quiet = vec![0x22];
        quiet.extend(vec![0xff; 640]);
        for _ in 0..12 {
            assert!(capture.push(&quiet).is_none());
        }
        assert!(capture.pre_roll.len() <= PRE_ROLL_BYTES);
        let mut speech = vec![0x22];
        speech.extend(vec![0x80; 2000]);
        capture.push(&speech);
        let pcm = capture.finish().unwrap();
        assert!(pcm.len() > 4000);
        assert_eq!(pcm[0..2], [0, 0]);
    }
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
