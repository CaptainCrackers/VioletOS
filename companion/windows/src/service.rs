pub use crate::app_build::BuildArtifact;
use crate::{
    app_model::{AppModel, Backend as AppBackend},
    chat::{self, Outcome},
    client::{Client, Event},
    profile::{ArchiveSummary, ArchivedConversation, Profile, Store},
    secure,
    voice::{Update as VoiceUpdate, Voice, VoiceChoice, VoiceStatus},
    Result,
};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Command, Stdio};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};
use std::time::{Duration, Instant};

#[derive(Clone)]
pub enum Provider {
    OpenAi { model: String },
    EchoTest,
    Ollama { model: String },
}

impl Provider {
    fn selected(&self) -> &'static str {
        match self {
            Self::OpenAi { .. } => "codex",
            Self::EchoTest | Self::Ollama { .. } => "local",
        }
    }
    fn reply(
        &self,
        prompt: &str,
        stopped: Arc<AtomicBool>,
        progress: impl FnMut(&str),
    ) -> Result<String> {
        match self {
            Self::EchoTest => Ok(format!("Windows companion test: {prompt}")),
            Self::OpenAi { model } => openai_reply(model, prompt, stopped),
            Self::Ollama { model } => ollama_reply(model, prompt, stopped, progress),
        }
    }
}

// The cloud provider is only direct inference. It never starts a coding agent or
// grants a model any host tools, workspace, files, or network capabilities.
pub fn openai_provider() -> Result<Provider> {
    let key = openai_key()?;
    drop(key);
    let model = std::env::var("OPENAI_MODEL")
        .map_err(|_| "Set OPENAI_MODEL to an available OpenAI API model.")?;
    if model.trim().is_empty() {
        return Err("Set OPENAI_MODEL to an available OpenAI API model.".into());
    }
    Ok(Provider::OpenAi { model })
}

fn openai_key() -> Result<zeroize::Zeroizing<String>> {
    let key = zeroize::Zeroizing::new(
        std::env::var("OPENAI_API_KEY")
            .map_err(|_| "Set OPENAI_API_KEY to enable the OpenAI API provider.")?,
    );
    if key.is_empty()
        || !key
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
    {
        return Err("OPENAI_API_KEY is invalid.".into());
    }
    Ok(key)
}

fn curl_command() -> Command {
    let mut command = Command::new(if cfg!(windows) { "curl.exe" } else { "curl" });
    // Ignore the user's curlrc: this request must only use the fixed options below.
    command.arg("--disable").env_remove("OPENAI_API_KEY");
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
    }
    command
}

const CHAT_INSTRUCTIONS: &str = "You are Violet, a helpful conversational assistant. Answer conversationally and concisely. Use only the supplied phone conversation; do not use tools, inspect files, or access the network.";

pub(crate) fn run_process(
    mut command: Command,
    input: &[u8],
    stopped: Arc<AtomicBool>,
    timeout: Duration,
) -> Result<String> {
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdin = child.stdin.take().ok_or("Provider stdin unavailable")?;
    let mut stdout = child.stdout.take().ok_or("Provider stdout unavailable")?;
    // A request may contain image bytes larger than the OS pipe buffer. Keep
    // writing off the cancellation loop and close both pipes on every outcome.
    let input = zeroize::Zeroizing::new(input.to_vec());
    let writer = std::thread::spawn(move || stdin.write_all(&input));
    let output = std::thread::spawn(move || {
        let mut data = String::new();
        stdout.read_to_string(&mut data).map(|_| data)
    });
    let deadline = Instant::now() + timeout;
    let status: Result<_> = loop {
        if stopped.load(Ordering::Relaxed) || Instant::now() >= deadline {
            break Err("Request stopped or timed out.".into());
        }
        match child.try_wait() {
            Ok(Some(status)) => break Ok(status),
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(error) => break Err(error.into()),
        }
    };
    if status.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    let written = writer.join().map_err(|_| "Provider input writer stopped");
    let raw = output.join().map_err(|_| "Provider output reader stopped");
    let status = status?;
    if !status.success() {
        return Err(format!("Provider exited with {status}").into());
    }
    written??;
    Ok(raw??)
}

fn openai_payload(model: &str, prompt: &str) -> Value {
    json!({
        "model": model,
        "instructions": CHAT_INSTRUCTIONS,
        "input": prompt,
        "tools": [],
        "tool_choice": "none",
        "store": false,
        "max_output_tokens": 1024,
    })
}

fn openai_config(key: &str, payload: &Value) -> Result<zeroize::Zeroizing<String>> {
    // curl's config file syntax accepts quoted strings with escaped quotation
    // marks and backslashes. JSON serialization quotes both values, preventing
    // handset-supplied text from injecting another curl option or URL.
    let header = zeroize::Zeroizing::new(serde_json::to_string(&format!(
        "Authorization: Bearer {key}"
    ))?);
    let body = zeroize::Zeroizing::new(serde_json::to_string(&payload.to_string())?);
    Ok(zeroize::Zeroizing::new(format!(
        "header = {}\ndata-binary = {}\n",
        header.as_str(),
        body.as_str()
    )))
}

fn openai_output(raw: &str) -> Result<String> {
    let value: Value = serde_json::from_str(raw)?;
    if value["status"] != "completed" {
        return Err("OpenAI returned an incomplete response.".into());
    }
    let mut answer = String::new();
    for item in value["output"]
        .as_array()
        .ok_or("Invalid OpenAI response")?
    {
        match item["type"].as_str() {
            Some("reasoning") => continue,
            Some("message") if item["role"] == "assistant" => {
                for content in item["content"].as_array().ok_or("Invalid OpenAI message")? {
                    if content["type"] == "output_text" {
                        answer.push_str(
                            content["text"]
                                .as_str()
                                .ok_or("Missing OpenAI answer text")?,
                        );
                    }
                }
            }
            _ => return Err("Unexpected OpenAI output item; tools are disabled.".into()),
        }
    }
    if answer.trim().is_empty() {
        return Err("OpenAI returned no answer text.".into());
    }
    Ok(trimmed(answer))
}

fn openai_reply(model: &str, prompt: &str, stopped: Arc<AtomicBool>) -> Result<String> {
    let key = openai_key()?;
    let config = openai_config(key.as_str(), &openai_payload(model, prompt))?;
    let mut command = curl_command();
    command
        .args([
            "--fail",
            "--silent",
            "--show-error",
            "--proto",
            "=https",
            "--noproxy",
            "*",
            "--max-time",
            "150",
            "--header",
            "Content-Type: application/json",
            "--config",
            "-",
            "https://api.openai.com/v1/responses",
        ])
        .env_remove("OPENAI_API_KEY");
    // Neither the key nor the phone's prompt is put on the process command line or disk.
    let raw = run_process(
        command,
        config.as_bytes(),
        stopped,
        Duration::from_secs(155),
    )
    .map_err(|_| "OpenAI request failed or was stopped. Check API configuration and billing.")?;
    openai_output(&raw)
}

fn ollama_command(path: &str, seconds: &str) -> Command {
    let mut command = curl_command();
    command.args([
        "--fail",
        "--silent",
        "--show-error",
        "--noproxy",
        "*",
        "--max-time",
        seconds,
    ]);
    command.arg(format!("http://127.0.0.1:11434{path}"));
    command
}

pub fn local_models() -> Result<Vec<String>> {
    let command = ollama_command("/api/tags", "10");
    let output = run_process(
        command,
        b"",
        Arc::new(AtomicBool::new(false)),
        Duration::from_secs(12),
    )
    .map_err(|_| "Ollama is not responding at 127.0.0.1:11434. Start Ollama first.")?;
    let value: Value = serde_json::from_str(&output)?;
    let models = value["models"]
        .as_array()
        .ok_or("Invalid Ollama model list")?;
    Ok(models
        .iter()
        .filter_map(|item| item["name"].as_str().map(str::to_owned))
        .filter(|model| {
            validate_local_model(
                model,
                Arc::new(AtomicBool::new(false)),
                Duration::from_secs(10),
            )
            .is_ok()
        })
        .collect())
}

fn is_local_ollama_model(metadata: &Value) -> bool {
    ["remote_host", "remote_model"]
        .iter()
        .all(|field| metadata[field].is_null() || metadata[field].as_str() == Some(""))
        && metadata["model_info"]
            .as_object()
            .is_some_and(|info| !info.is_empty())
}

pub(crate) fn validate_local_model(
    model: &str,
    stopped: Arc<AtomicBool>,
    timeout: Duration,
) -> Result<()> {
    // A loopback Ollama server can proxy cloud models. Check its current model
    // metadata before sending any app content, including after a model retag.
    let seconds = timeout.as_secs().max(1).to_string();
    let mut command = ollama_command("/api/show", &seconds);
    command.args([
        "-H",
        "Content-Type: application/json",
        "--data-binary",
        "@-",
    ]);
    let output = run_process(
        command,
        &serde_json::to_vec(&json!({"model":model}))?,
        stopped,
        timeout,
    )?;
    if !is_local_ollama_model(&serde_json::from_str(&output)?) {
        return Err("Ollama requires local model weights; remote inference is disabled.".into());
    }
    Ok(())
}

pub(crate) fn ollama_app_reply(
    payload: &Value,
    stopped: Arc<AtomicBool>,
    timeout: Duration,
) -> Result<String> {
    if timeout.is_zero() {
        return Err("App request timed out.".into());
    }
    let seconds = timeout.as_secs().max(1).to_string();
    let mut command = ollama_command("/api/chat", &seconds);
    command.args([
        "-H",
        "Content-Type: application/json",
        "--data-binary",
        "@-",
    ]);
    let raw = run_process(command, &serde_json::to_vec(payload)?, stopped, timeout)?;
    let data: Value = serde_json::from_str(&raw)?;
    let no_tools = data["message"]["tool_calls"].is_null()
        || data["message"]["tool_calls"]
            .as_array()
            .is_some_and(Vec::is_empty);
    if data["done"] != true || !no_tools {
        return Err("Local model did not return completed inference text.".into());
    }
    let response = data["message"]["content"]
        .as_str()
        .ok_or("Missing local model answer")?;
    if response.trim().is_empty() || response.len() > 65536 {
        return Err("Invalid local model answer length.".into());
    }
    Ok(response.into())
}

/// Accumulate complete NDJSON records. Reasoning is never spoken or displayed; only answer content.
fn accept_ollama_chunk(line: &str, answer: &mut String) -> Result<bool> {
    let value: Value = serde_json::from_str(line)?;
    if let Some(error) = value["error"].as_str() {
        return Err(format!("Ollama: {error}").into());
    }
    if let Some(delta) = value["message"]["content"].as_str() {
        let remaining = 16384usize.saturating_sub(answer.len());
        let mut n = remaining.min(delta.len());
        while !delta.is_char_boundary(n) {
            n -= 1;
        }
        answer.push_str(&delta[..n]);
    }
    Ok(value["done"] == true)
}

fn ollama_reply(
    model: &str,
    prompt: &str,
    stopped: Arc<AtomicBool>,
    mut progress: impl FnMut(&str),
) -> Result<String> {
    if model.trim().is_empty() {
        return Err("Choose an installed Ollama model".into());
    }
    validate_local_model(model, stopped.clone(), Duration::from_secs(10))?;
    let mut command = ollama_command("/api/chat", "180");
    command.args([
        "--no-buffer",
        "-H",
        "Content-Type: application/json",
        "--data-binary",
        "@-",
    ]);
    let input = serde_json::to_vec(
        &json!({"model":model,"stream":true,"messages":[{"role":"system","content":CHAT_INSTRUCTIONS},{"role":"user","content":prompt}],"options":{"num_predict":512,"num_ctx":8192},"keep_alive":"10m"}),
    )?;
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdin = child.stdin.take().ok_or("Provider stdin unavailable")?;
    if let Err(error) = stdin.write_all(&input) {
        let _ = child.kill();
        let _ = child.wait();
        return Err(error.into());
    }
    drop(stdin);
    let stdout = child.stdout.take().ok_or("Provider stdout unavailable")?;
    let (send, receive) = mpsc::sync_channel(16);
    let reader = std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            if send.send(line).is_err() {
                break;
            }
        }
    });
    let deadline = Instant::now() + Duration::from_secs(185);
    let result = (|| -> Result<String> {
        let mut answer = String::new();
        let mut done = false;
        let mut emitted = 0;
        let mut updated = Instant::now();
        loop {
            if stopped.load(Ordering::Relaxed) || Instant::now() >= deadline {
                return Err("Request stopped or timed out.".into());
            }
            match receive.recv_timeout(Duration::from_millis(40)) {
                Ok(line) => {
                    if done {
                        return Err("Unexpected response after Ollama completed".into());
                    }
                    done = accept_ollama_chunk(&line?, &mut answer)?;
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
            if answer.len() != emitted
                && (emitted == 0 || updated.elapsed() >= Duration::from_millis(70) || done)
            {
                progress(&answer);
                emitted = answer.len();
                updated = Instant::now();
            }
        }
        if !done || answer.trim().is_empty() {
            return Err("Ollama returned an incomplete or empty answer".into());
        }
        loop {
            if stopped.load(Ordering::Relaxed) || Instant::now() >= deadline {
                return Err("Request stopped or timed out.".into());
            }
            if let Some(status) = child.try_wait()? {
                if !status.success() {
                    return Err(format!("Ollama exited with {status}").into());
                }
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        Ok(answer)
    })();
    if result.is_err() {
        let _ = child.kill();
    }
    let _ = child.wait();
    drop(receive);
    let _ = reader.join();
    result
}

/// Load the selected local model while the handset connects. A cancelled
/// session also cancels this native request and joins the helper thread.
struct ModelWarmup {
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl ModelWarmup {
    fn start(provider: &Provider, updates: mpsc::Sender<ProviderUpdate>) -> Option<Self> {
        let Provider::Ollama { model } = provider else {
            return None;
        };
        let model = model.clone();
        let stop = Arc::new(AtomicBool::new(false));
        let cancel = stop.clone();
        let thread = std::thread::spawn(move || {
            if validate_local_model(&model, cancel.clone(), Duration::from_secs(10)).is_err() {
                return;
            }
            let mut command = ollama_command("/api/generate", "120");
            command.args([
                "-H",
                "Content-Type: application/json",
                "--data-binary",
                "@-",
            ]);
            let input =
                json!({"model":model,"prompt":"","stream":false,"keep_alive":"10m"}).to_string();
            if run_process(
                command,
                input.as_bytes(),
                cancel.clone(),
                Duration::from_secs(125),
            )
            .is_ok()
                && !cancel.load(Ordering::Relaxed)
            {
                let _ = updates.send(ProviderUpdate::Warmed);
            }
        });
        Some(Self {
            stop,
            thread: Some(thread),
        })
    }
}

impl Drop for ModelWarmup {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

struct ConversationInstall {
    conversation: Option<(String, String)>,
    title: String,
    transfer: crate::install::LiveInstall,
}
impl ConversationInstall {
    fn finish(self, result: Result<Value>) -> ProviderUpdate {
        let message = match result {
            Ok(receipt) => Ok(format!(
                "Installed {}.{}",
                self.title,
                if receipt["restart"] == true {
                    " Restart your phone to finish Python runtime setup."
                } else {
                    " You can open it from your apps."
                }
            )),
            Err(error) => Err(format!("Installation did not complete: {error}")),
        };
        if let Some((scope, id)) = self.conversation {
            let outcome = match message {
                Ok(text) => Outcome::Done(format!(
                    "Built and {}",
                    text.replacen("Installed", "installed", 1)
                )),
                Err(error) => Outcome::Failed(error),
            };
            ProviderUpdate::Finished(scope, id, outcome)
        } else {
            ProviderUpdate::PackageInstalled(message)
        }
    }
}
enum ProviderUpdate {
    Warmed,
    Partial(String, String, String),
    Finished(String, String, Outcome),
    Built(String, String, Result<crate::app_build::BuiltApp>),
    PackageInstalled(std::result::Result<String, String>),
}

fn send_if_ready(client: &mut Client, messages: impl IntoIterator<Item = Value>) -> Result<()> {
    if client.ready() {
        for message in messages {
            client.send(&message)?;
        }
    }
    Ok(())
}

fn model_snapshot(
    provider: &Provider,
    revision: &str,
    sequence: u64,
    request: Option<&str>,
) -> Value {
    let selected = provider.selected();
    let options: Vec<Value> = [("local","Violet"),("codex","ChatGPT"),("bro","Bro")].iter().map(|(id,label)| json!({"id":id,"label":label,"available":*id==selected,"reason":if *id==selected {""}else{"Select a configured provider on Windows."}})).collect();
    let mut packet = json!({"t":"chat_models","selected":selected,"options":options,"revision":revision,"sequence":sequence});
    if let Some(id) = request {
        packet["request_id"] = json!(id);
    }
    packet
}

fn trimmed(mut text: String) -> String {
    if text.len() > 16384 {
        let mut end = 16384;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text
}

#[derive(Clone, Debug)]
pub enum ServiceCommand {
    Text(String),
    NewConversation,
    StartVoice(VoiceChoice),
    EndVoice,
    InterruptVoice,
    ListApps,
    InstallPackage {
        name: String,
        title: String,
        path: std::path::PathBuf,
    },
    ListArchives,
    ReadArchive(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuildStage {
    Generating,
    Installing,
}

pub fn is_app_build_request(text: &str) -> bool {
    crate::app_build::request(text).is_some()
}

#[derive(Clone, Debug)]
pub enum ServiceUpdate {
    Status { text: String, online: bool },
    Voice(VoiceStatus),
    Inventory(Value),
    PackageProgress(bool),
    BuildProgress { id: String, stage: BuildStage },
    BuildArtifact(BuildArtifact),
    History(Vec<crate::chat::Turn>),
    Partial { id: String, text: String },
    Archives(Vec<ArchiveSummary>),
    Archived(ArchivedConversation),
    ArchiveError(String),
}

fn saved_build_artifacts(store: &Store, profile: &Profile, notify: &mut impl FnMut(ServiceUpdate)) {
    for turn in profile.chat.turns.iter().rev().take(48) {
        if let Outcome::Done(_) | Outcome::Failed(_) = turn.outcome {
            if let Some(description) = crate::app_build::request(&turn.text) {
                if let Ok(artifact) = crate::app_build::artifact(
                    store.root(),
                    &profile.chat.scope,
                    &turn.id,
                    description,
                ) {
                    notify(ServiceUpdate::BuildArtifact(artifact));
                }
            }
        }
    }
}

/// Local desktop conversations have their own encrypted profile and never
/// create a handset connection or relay session.
pub fn serve_desktop(
    store: &Store,
    profile: &mut Profile,
    provider: Provider,
    cancel: &AtomicBool,
    commands: &mpsc::Receiver<ServiceCommand>,
    mut notify: impl FnMut(ServiceUpdate),
    voice_choice: Option<VoiceChoice>,
) -> Result<()> {
    use crate::local_audio::{AudioEvent, LocalAudio};
    use crate::voice::VoiceTransport;
    let new_id = || secure::hex(&secure::random::<16>());
    if profile.chat.scope.is_empty() {
        store.reset_conversation(profile, &new_id())?;
    }
    if profile.chat.recover() {
        store.save(profile)?;
    }
    let status = |text: String| ServiceUpdate::Status { text, online: true };
    notify(status("PC chat ready · no phone required".into()));
    notify(ServiceUpdate::History(recent_history(profile)));
    notify(ServiceUpdate::Archives(store.list_archives(profile)?));
    saved_build_artifacts(store, profile, &mut notify);
    let (done, responses) = mpsc::channel();
    let _warmup = ModelWarmup::start(&provider, done.clone());
    let mut worker: Option<Arc<AtomicBool>> = None;
    let mut audio: Option<(Voice, LocalAudio)> = None;
    let mut last_voice = VoiceStatus::DISABLED;
    let mut start_voice = voice_choice;
    let accept = |profile: &mut Profile, text: &str| -> Result<()> {
        profile
            .chat
            .accept(&profile.chat.scope.clone(), &new_id(), text)
            .map_err(crate::Error::from)?;
        store.save(profile)
    };
    while !cancel.load(Ordering::Relaxed) {
        if let Some(choice) = start_voice.take() {
            if audio.is_none() {
                match Voice::start(choice).and_then(|voice| Ok((voice, LocalAudio::start()?))) {
                    Ok(session) => {
                        audio = Some(session);
                        notify(status("Starting PC microphone and speaker…".into()));
                    }
                    Err(error) => notify(status(format!("Voice unavailable: {error}"))),
                }
            }
        }
        for _ in 0..32 {
            let command = match commands.try_recv() {
                Ok(command) => command,
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    if let Some(active) = &worker {
                        active.store(true, Ordering::Relaxed);
                    }
                    return Ok(());
                }
            };
            match command {
                ServiceCommand::Text(text) => match accept(profile, &text) {
                    Ok(()) => notify(ServiceUpdate::History(recent_history(profile))),
                    Err(error) => notify(status(error.to_string())),
                },
                ServiceCommand::StartVoice(choice) => start_voice = Some(choice),
                ServiceCommand::EndVoice => {
                    audio = None;
                    notify(status("PC voice ended".into()));
                }
                ServiceCommand::InterruptVoice | ServiceCommand::NewConversation => {
                    if let Some(active) = &worker {
                        active.store(true, Ordering::Relaxed);
                    }
                    if let Some((voice, transport)) = audio.as_mut() {
                        voice.reset();
                        transport.send(&json!({"ctl":{"type":"stop"}}))?;
                    }
                    if matches!(command, ServiceCommand::NewConversation) {
                        store.reset_conversation(profile, &new_id())?;
                        notify(ServiceUpdate::History(recent_history(profile)));
                        notify(ServiceUpdate::Archives(store.list_archives(profile)?));
                    }
                }
                ServiceCommand::ListArchives => {
                    notify(ServiceUpdate::Archives(store.list_archives(profile)?))
                }
                ServiceCommand::ReadArchive(scope) => match store.read_archive(profile, &scope) {
                    Ok(archive) => notify(ServiceUpdate::Archived(archive)),
                    Err(error) => notify(ServiceUpdate::ArchiveError(error.to_string())),
                },
                ServiceCommand::ListApps | ServiceCommand::InstallPackage { .. } => {
                    notify(status("Connect a Violet phone to manage its apps.".into()));
                    notify(ServiceUpdate::PackageProgress(false));
                }
            }
        }
        let audio_result = (|| -> Result<()> {
            if let Some((voice, transport)) = audio.as_mut() {
                for _ in 0..64 {
                    match transport.event()? {
                        Some(AudioEvent::Ready) => voice.hello(true, false),
                        Some(AudioEvent::Mic(record)) => {
                            voice.microphone(&record, transport)?;
                        }
                        Some(AudioEvent::Receipt(packet)) => voice.report(&packet),
                        Some(AudioEvent::Error(error)) => return Err(error.into()),
                        None => break,
                    }
                }
                if let Some(update) = voice.tick(transport)? {
                    match update {
                        VoiceUpdate::Transcript { text, interrupted } => {
                            if interrupted {
                                if let Some(active) = &worker {
                                    active.store(true, Ordering::Relaxed);
                                }
                            }
                            match accept(profile, &text) {
                                Ok(()) => notify(ServiceUpdate::History(recent_history(profile))),
                                Err(error) => notify(status(error.to_string())),
                            }
                        }
                        VoiceUpdate::Error(error) => notify(status(error)),
                        _ => (),
                    }
                }
            }
            Ok(())
        })();
        if let Err(error) = audio_result {
            audio = None;
            notify(status(format!("Voice stopped: {error}")));
        }
        let current = audio
            .as_ref()
            .map_or(VoiceStatus::DISABLED, |(voice, _)| voice.status());
        if current != last_voice {
            last_voice = current;
            notify(ServiceUpdate::Voice(current));
        }
        while let Ok(update) = responses.try_recv() {
            let update = match update {
                ProviderUpdate::Built(scope, id, result) => {
                    let outcome = match result {
                        Ok(app)
                            if scope == profile.chat.scope
                                && worker
                                    .as_ref()
                                    .is_some_and(|stop| !stop.load(Ordering::Relaxed)) =>
                        {
                            let artifact = profile
                                .chat
                                .turns
                                .iter()
                                .find(|turn| turn.id == id)
                                .and_then(|turn| crate::app_build::request(&turn.text))
                                .ok_or("App build turn unavailable")
                                .and_then(|description| {
                                    crate::app_build::artifact(
                                        store.root(),
                                        &scope,
                                        &id,
                                        description,
                                    )
                                    .map_err(|_| "The generated package could not be reviewed")
                                });
                            match artifact {
                                Ok(artifact) => {
                                    notify(ServiceUpdate::BuildArtifact(artifact));
                                    Outcome::Done(format!("{} is built and ready to review. Connect a phone or emulator to install the package.", app.title))
                                }
                                Err(error) => Outcome::Failed(error.into()),
                            }
                        }
                        Ok(_) => Outcome::Failed("App build stopped.".into()),
                        Err(error) => Outcome::Failed(format!("App build failed: {error}")),
                    };
                    ProviderUpdate::Finished(scope, id, outcome)
                }
                other => other,
            };
            match update {
                ProviderUpdate::Partial(scope, id, text) => {
                    if scope == profile.chat.scope
                        && worker
                            .as_ref()
                            .is_some_and(|active| !active.load(Ordering::Relaxed))
                    {
                        if let Some((voice, _)) = audio.as_mut() {
                            voice.stream_turn(&id, &text);
                        }
                        notify(ServiceUpdate::Partial { id, text });
                    }
                }
                ProviderUpdate::Finished(scope, id, outcome) => {
                    let stopped = worker
                        .take()
                        .is_some_and(|active| active.load(Ordering::Relaxed));
                    let outcome = if stopped {
                        Outcome::Failed("Interrupted".into())
                    } else {
                        outcome
                    };
                    if profile.chat.finish(&scope, &id, outcome.clone()) {
                        store.save(profile)?;
                        if let Some((voice, transport)) = audio.as_mut() {
                            voice.complete_turn(
                                &id,
                                if let Outcome::Done(text) = &outcome {
                                    Some(text)
                                } else {
                                    None
                                },
                                transport,
                            )?;
                        }
                        notify(ServiceUpdate::History(recent_history(profile)));
                    }
                }
                ProviderUpdate::Warmed => notify(status("Local model ready".into())),
                _ => (),
            }
        }
        if worker.is_none()
            && !audio
                .as_ref()
                .is_some_and(|(voice, _)| voice.blocks_dispatch())
        {
            if let Some(turn) = profile.chat.dispatch() {
                store.save(profile)?;
                notify(ServiceUpdate::History(recent_history(profile)));
                let scope = profile.chat.scope.clone();
                let id = turn.id.clone();
                let prompt = if matches!(provider, Provider::EchoTest) {
                    format!("User: {}", turn.text)
                } else {
                    profile.chat.context(&turn)
                };
                if let Some((voice, _)) = audio.as_mut() {
                    voice.set_turn(id.clone());
                }
                let stop = Arc::new(AtomicBool::new(false));
                worker = Some(stop.clone());
                let tx = done.clone();
                let provider = provider.clone();
                if let Some(description) = crate::app_build::request(&turn.text) {
                    let description = description.to_owned();
                    let root = store.root().to_owned();
                    notify(ServiceUpdate::BuildProgress {
                        id: id.clone(),
                        stage: BuildStage::Generating,
                    });
                    std::thread::spawn(move || {
                        let result = match provider {
                            Provider::Ollama { model } => crate::app_build::build(
                                &model,
                                &description,
                                &root,
                                &scope,
                                &id,
                                stop,
                            ),
                            _ => Err("Select a local Ollama model to build an app.".into()),
                        };
                        let _ = tx.send(ProviderUpdate::Built(scope, id, result));
                    });
                    continue;
                }
                std::thread::spawn(move || {
                    let outcome = match provider.reply(&prompt, stop, |text| {
                        let _ = tx.send(ProviderUpdate::Partial(
                            scope.clone(),
                            id.clone(),
                            text.to_owned(),
                        ));
                    }) {
                        Ok(text) => Outcome::Done(text),
                        Err(error) => Outcome::Failed(error.to_string()),
                    };
                    let _ = tx.send(ProviderUpdate::Finished(scope, id, outcome));
                });
            }
        }
        std::thread::sleep(Duration::from_millis(if audio.is_some() { 10 } else { 30 }));
    }
    if let Some(active) = worker {
        active.store(true, Ordering::Relaxed);
    }
    if profile.chat.recover() {
        store.save(profile)?;
    }
    Ok(())
}

#[cfg(test)]
mod standalone_tests {
    use super::*;

    fn chat_round_trip(provider: Provider, prompt: &str, expected: &str) {
        let root = std::env::temp_dir().join(format!(
            "violet-pc-test-{}",
            secure::hex(&secure::random::<8>())
        ));
        let (commands, incoming) = mpsc::channel();
        let (notify, updates) = mpsc::channel();
        let cancel = Arc::new(AtomicBool::new(false));
        let stopped = cancel.clone();
        let location = root.clone();
        let thread = std::thread::spawn(move || -> Result<()> {
            let store = Store::open(location)?;
            let mut profile = store.load()?;
            serve_desktop(
                &store,
                &mut profile,
                provider,
                &stopped,
                &incoming,
                |event| {
                    let _ = notify.send(event);
                },
                None,
            )
        });
        let result = (|| -> Result<()> {
            commands.send(ServiceCommand::Text(prompt.into()))?;
            let deadline = Instant::now() + Duration::from_secs(240);
            let done = loop {
                let event =
                    updates.recv_timeout(deadline.saturating_duration_since(Instant::now()))?;
                if let ServiceUpdate::History(turns) = event {
                    if let Some(turn) = turns.last() {
                        match &turn.outcome {
                            Outcome::Done(text) => break text.clone(),
                            Outcome::Failed(error) => return Err(error.clone().into()),
                            _ => (),
                        }
                    }
                }
            };
            assert!(done.contains(expected), "Unexpected local reply: {done}");
            commands.send(ServiceCommand::NewConversation)?;
            loop {
                if let ServiceUpdate::Archives(archives) =
                    updates.recv_timeout(Duration::from_secs(10))?
                {
                    if let Some(archive) = archives.first() {
                        commands.send(ServiceCommand::ReadArchive(archive.scope.clone()))?;
                        break;
                    }
                }
            }
            loop {
                if let ServiceUpdate::Archived(archive) =
                    updates.recv_timeout(Duration::from_secs(10))?
                {
                    assert_eq!(archive.turns[0].text, prompt);
                    break;
                }
            }
            Ok(())
        })();
        cancel.store(true, Ordering::Relaxed);
        thread.join().unwrap().unwrap();
        assert!(Store::open(root.clone())
            .unwrap()
            .load()
            .unwrap()
            .peer
            .is_none());
        std::fs::remove_dir_all(root).unwrap();
        result.unwrap();
    }

    #[test]
    fn standalone_chat_and_archive_without_handset() {
        chat_round_trip(Provider::EchoTest, "Desktop only", "Desktop only");
    }

    #[test]
    #[ignore = "requires a locally installed Ollama model"]
    fn standalone_ollama_acceptance() {
        let model = std::env::var("VIOLET_PC_TEST_MODEL").unwrap();
        chat_round_trip(
            Provider::Ollama { model },
            "Reply with exactly VIOLET_PC_OK",
            "VIOLET_PC_OK",
        );
    }

    #[test]
    #[ignore = "requires a locally installed Ollama model and Python builder"]
    fn standalone_build_acceptance() {
        let root = std::env::temp_dir().join(format!(
            "violet-pc-build-{}",
            secure::hex(&secure::random::<8>())
        ));
        let model = std::env::var("VIOLET_PC_TEST_MODEL").unwrap();
        let (commands, incoming) = mpsc::channel();
        let (notify, updates) = mpsc::channel();
        let cancel = Arc::new(AtomicBool::new(false));
        let stopped = cancel.clone();
        let location = root.clone();
        let thread = std::thread::spawn(move || -> Result<()> {
            let store = Store::open(location)?;
            let mut profile = store.load()?;
            serve_desktop(
                &store,
                &mut profile,
                Provider::Ollama { model },
                &stopped,
                &incoming,
                |event| {
                    let _ = notify.send(event);
                },
                None,
            )
        });
        let result = (|| -> Result<()> {
            commands.send(ServiceCommand::Text(
                "Build me an app: a simple counter showing the number of screen taps.".into(),
            ))?;
            let deadline = Instant::now() + Duration::from_secs(330);
            let mut artifact = None;
            loop {
                match updates.recv_timeout(deadline.saturating_duration_since(Instant::now()))? {
                    ServiceUpdate::BuildArtifact(value) => artifact = Some(value),
                    ServiceUpdate::History(turns) => {
                        if let Some(turn) = turns.last() {
                            match &turn.outcome {
                                Outcome::Failed(error) => return Err(error.clone().into()),
                                Outcome::Done(text) => {
                                    if !text.contains("ready to review") {
                                        return Err("Standalone build did not complete".into());
                                    }
                                    break;
                                }
                                _ => (),
                            }
                        }
                    }
                    _ => (),
                }
            }
            let artifact = artifact.ok_or("No review artifact")?;
            if !artifact.path.is_file() || !artifact.source.contains("violet") {
                return Err("Missing generated app package or source".into());
            }
            Ok(())
        })();
        cancel.store(true, Ordering::Relaxed);
        thread.join().unwrap().unwrap();
        if result.is_ok() {
            let store = Store::open(root.clone()).unwrap();
            let profile = store.load().unwrap();
            assert!(profile.peer.is_none());
            let mut artifacts = Vec::new();
            saved_build_artifacts(&store, &profile, &mut |event| {
                if let ServiceUpdate::BuildArtifact(artifact) = event {
                    artifacts.push(artifact);
                }
            });
            assert_eq!(artifacts.len(), 1);
            drop(store);
        }
        std::fs::remove_dir_all(root).unwrap();
        result.unwrap();
    }
}

pub fn serve(
    client: Client,
    profile: &mut Profile,
    store: &Store,
    provider: Provider,
) -> Result<()> {
    serve_controlled(
        client,
        profile,
        store,
        provider,
        &AtomicBool::new(false),
        None,
        |event| {
            if let ServiceUpdate::Status { text, .. } = event {
                println!("{text}");
            }
        },
    )
}

pub fn serve_controlled(
    client: Client,
    profile: &mut Profile,
    store: &Store,
    provider: Provider,
    cancel: &AtomicBool,
    commands: Option<&mpsc::Receiver<ServiceCommand>>,
    notify: impl FnMut(ServiceUpdate),
) -> Result<()> {
    serve_with_voice(
        client, profile, store, provider, cancel, commands, notify, None, false,
    )
}

pub fn serve_with_voice(
    mut client: Client,
    profile: &mut Profile,
    store: &Store,
    provider: Provider,
    cancel: &AtomicBool,
    commands: Option<&mpsc::Receiver<ServiceCommand>>,
    mut notify: impl FnMut(ServiceUpdate),
    voice_choice: Option<VoiceChoice>,
    allow_app_model: bool,
) -> Result<()> {
    let app_backend = if allow_app_model {
        Some(match &provider {
            Provider::Ollama { model } => AppBackend::Ollama(model.clone()),
            Provider::EchoTest => AppBackend::EchoTest,
            Provider::OpenAi { .. } => {
                return Err("Phone apps may only use the opted-in local Ollama provider.".into())
            }
        })
    } else {
        None
    };
    let mut app_model = AppModel::new(app_backend);
    let mut voice = voice_choice.map(Voice::start).transpose()?;
    let mut last_voice_status = VoiceStatus::DISABLED;
    let mut phone_listening = false;
    if profile.chat.recover() {
        store.save(profile)?;
    }
    let (done_tx, done_rx) = mpsc::channel::<ProviderUpdate>();
    let _warmup = ModelWarmup::start(&provider, done_tx.clone());
    let mut worker: Option<Arc<AtomicBool>> = None;
    let mut phone_hello: Option<Value> = None;
    let mut live_install: Option<ConversationInstall> = None;
    let mut microphone_seen = false;
    let mut direct_seen = false;
    let revision = secure::hex(&secure::random::<16>());
    let mut sequence = 0u64;
    notify(ServiceUpdate::Status {
        text: "Waiting for the paired Violet phone.".into(),
        online: false,
    });
    notify(ServiceUpdate::History(recent_history(profile)));
    saved_build_artifacts(store, profile, &mut notify);
    loop {
        if cancel.load(Ordering::Relaxed) {
            if let Some(active) = worker.as_ref().filter(|_| live_install.is_none()) {
                active.store(true, Ordering::Relaxed);
                let deadline = Instant::now() + Duration::from_secs(3);
                while let Some(remaining) = deadline.checked_duration_since(Instant::now()) {
                    match done_rx.recv_timeout(remaining) {
                        Ok(ProviderUpdate::Partial(..) | ProviderUpdate::Warmed) => continue,
                        _ => break,
                    }
                }
            }
            if voice.is_some() && client.ready() {
                let _ = client.send(&json!({"t":"audio","ctl":{"type":"stop"}}));
            }
            if profile.chat.recover() {
                store.save(profile)?;
            }
            notify(ServiceUpdate::Status {
                text: "Companion stopped.".into(),
                online: false,
            });
            return Ok(());
        }
        if let Some(active) = live_install.as_mut() {
            let result = if active.conversation.as_ref().is_some_and(|(scope, _)| {
                scope != &profile.chat.scope
                    || worker
                        .as_ref()
                        .is_none_or(|stop| stop.load(Ordering::Relaxed))
            }) {
                Err("Installation interrupted. Check installed apps before retrying.".into())
            } else {
                active.transfer.advance(&mut client)
            };
            if let Err(error) = result {
                if let Some(active) = live_install.take() {
                    let _ = done_tx.send(active.finish(Err(error)));
                }
            }
        }
        match client.poll(Duration::from_millis(
            if live_install.is_some() || voice.is_some() {
                20
            } else {
                100
            },
        ))? {
            Event::Disconnected => {
                app_model.disconnect();
                phone_hello = None;
                phone_listening = false;
                if let Some(active) = live_install.take() {
                    let _ = done_tx.send(active.finish(Err(
                        "Phone disconnected; check installed apps before retrying.".into(),
                    )));
                }
                microphone_seen = false;
                if let Some(voice) = voice.as_mut() {
                    voice.hello(false, false);
                }
                notify(ServiceUpdate::Status {
                    text: "Phone disconnected; waiting for reconnect.".into(),
                    online: false,
                });
            }
            Event::Audio(record) => {
                if let Some(voice) = voice.as_mut() {
                    if record.first() == Some(&0x25) {
                        voice.dictation_audio(&record);
                    } else {
                        if !microphone_seen {
                            microphone_seen = true;
                            notify(ServiceUpdate::Status {
                                text: "Phone microphone stream received.".into(),
                                online: true,
                            });
                        }
                        if voice.microphone(&record, &mut client)? {
                            notify(ServiceUpdate::Status {
                                text: "Voice reply paused for speech.".into(),
                                online: true,
                            });
                        }
                    }
                }
            }
            Event::AppImage(record) => app_model.part(&mut client, &record)?,
            Event::Idle => {}
            Event::Json(packet) => match packet["t"].as_str().unwrap_or("") {
                "hello" => {
                    phone_hello = Some(packet.clone());
                    phone_listening = packet["listening"] == true;
                    if let Some(voice) = voice.as_mut() {
                        voice.hello(packet["listening"] == true, packet["speech_mulaw"] == true);
                    }
                    let phone_scope = packet["conversation_id"].as_str().unwrap_or("");
                    if profile.chat.scope.is_empty() || packet["reset_pending"] == true {
                        let previous = profile.chat.scope.clone();
                        if profile.chat.validate_reset(phone_scope).is_ok() {
                            store.reset_conversation(profile, phone_scope)?;
                            if previous != phone_scope {
                                if let Some(active) = worker.as_ref() {
                                    active.store(true, Ordering::Relaxed);
                                }
                            }
                            store.save(profile)?;
                        }
                    }
                    if let Some(peer) = profile.peer.as_mut() {
                        peer.confirmed = true;
                        if let Some(name) = packet["name"].as_str() {
                            peer.name = name.chars().take(64).collect();
                        }
                    }
                    store.save(profile)?;
                    client.announce_with_app_model(true, app_model.enabled())?;
                    sequence += 1;
                    client.send(&model_snapshot(&provider, &revision, sequence, None))?;
                    if phone_scope == profile.chat.scope {
                        if packet["reset_pending"] == true {
                            client.send(&chat::reset_receipt(phone_scope, None))?;
                        }
                        if let Some(ids) = packet["message_ids"].as_array() {
                            for id in ids.iter().take(64).filter_map(Value::as_str) {
                                send_if_ready(&mut client, profile.chat.responses(id))?;
                            }
                        }
                    } else if chat::valid_id(&profile.chat.scope) {
                        client.send(
                            &json!({"t":"new_conversation","conversation_id":profile.chat.scope}),
                        )?;
                    }
                    notify(ServiceUpdate::Status {
                        text: "Authenticated phone connected.".into(),
                        online: true,
                    });
                    notify(ServiceUpdate::History(recent_history(profile)));
                }
                "dictation" => {
                    if let Some(voice) = voice.as_mut() {
                        if voice.dictation_control(&packet, &mut client)? {
                            notify(ServiceUpdate::Status {
                                text: "Dictation started.".into(),
                                online: true,
                            });
                            if let Some(active) = worker.as_ref() {
                                active.store(true, Ordering::Relaxed);
                            }
                        }
                    } else if packet["action"] == "start" {
                        client.send(&json!({"t":"dictation","id":packet["id"],"final":true,"error":"Enable local speech on Windows to dictate"}))?;
                    }
                }
                "apps" => {
                    notify(ServiceUpdate::Inventory(packet));
                }
                "installed" => {
                    let receipt = live_install
                        .as_mut()
                        .and_then(|active| active.transfer.receipt(&mut client, &packet));
                    if let Some(result) = receipt {
                        if let Some(active) = live_install.take() {
                            let _ = done_tx.send(active.finish(result));
                        }
                    }
                }
                "mic" => {
                    phone_listening = packet["listening"] == true;
                    if let Some(voice) = voice.as_mut() {
                        if voice.mic_gate(&packet, &mut client)? {
                            if let Some(active) = worker.as_ref() {
                                active.store(true, Ordering::Relaxed);
                            }
                        }
                    }
                }
                "audio_report" => {
                    if let Some(voice) = voice.as_mut() {
                        voice.report(&packet);
                    }
                }
                "direct" => {
                    if packet["down"].is_null() {
                        client.send(&json!({"t":"direct","down":"Windows uses the relay path"}))?;
                    }
                }
                "typed" => {
                    let scope = packet["conversation_id"].as_str().unwrap_or("");
                    let id = packet["message_id"].as_str().unwrap_or("");
                    let text = packet["text"].as_str().unwrap_or("");
                    if !chat::valid_id(scope) || !chat::valid_id(id) {
                        client.send(&json!({"t":"transcript","who":"agent","text":"Please update VioletOS to use acknowledged typed messages.","final":true}))?;
                        continue;
                    }
                    match profile.chat.accept(scope, id, text) {
                        Ok(()) => {
                            store.save(profile)?;
                            notify(ServiceUpdate::History(recent_history(profile)));
                            send_if_ready(&mut client, profile.chat.responses(id))?;
                        }
                        Err(error) => client.send(&chat::receipt(scope, id, Some(error)))?,
                    }
                }
                "new_conversation" => {
                    if let Some(voice) = voice.as_mut() {
                        voice.reset();
                        client.send(&json!({"t":"audio","ctl":{"type":"stop"}}))?;
                    }
                    let scope = packet["conversation_id"].as_str().unwrap_or("");
                    let previous = profile.chat.scope.clone();
                    match store.reset_conversation(profile, scope) {
                        Ok(()) => {
                            if previous != scope {
                                if let Some(active) = worker.as_ref() {
                                    active.store(true, Ordering::Relaxed);
                                }
                            }
                            notify(ServiceUpdate::History(recent_history(profile)));
                            client.send(&chat::reset_receipt(scope, None))?;
                        }
                        Err(error) => {
                            client.send(&chat::reset_receipt(scope, Some(&error.to_string())))?
                        }
                    }
                }
                "chat_models" => {
                    sequence += 1;
                    client.send(&model_snapshot(&provider, &revision, sequence, None))?;
                }
                "select_chat_model" => {
                    sequence += 1;
                    let mut reply = model_snapshot(
                        &provider,
                        &revision,
                        sequence,
                        packet["request_id"].as_str(),
                    );
                    if packet["id"] != provider.selected() || packet["revision"] != revision {
                        reply["error"] = json!("Choose a configured model on Windows.");
                    }
                    client.send(&reply)?;
                }
                "stop" => {
                    if let Some(voice) = voice.as_mut() {
                        voice.reset();
                        client.send(&json!({"t":"audio","ctl":{"type":"stop"}}))?;
                        client.send(&chat::state(&profile.chat.scope, "listening"))?;
                    }
                    if let Some(active) = worker.as_ref() {
                        active.store(true, Ordering::Relaxed);
                    }
                }
                "llm" => app_model.receive(&mut client, &packet)?,
                "llm_cancel" => app_model.cancel(&packet),
                "unpair" => {
                    if let Some(active) = worker.as_ref() {
                        active.store(true, Ordering::Relaxed);
                    }
                    store.forget_peer(profile)?;
                    notify(ServiceUpdate::Status {
                        text: "Phone unpaired.".into(),
                        online: false,
                    });
                    notify(ServiceUpdate::History(Vec::new()));
                    notify(ServiceUpdate::Archives(Vec::new()));
                    return Ok(());
                }
                _ => {}
            },
        }
        let direct_now = client.direct_ready();
        if direct_now != direct_seen {
            direct_seen = direct_now;
            if client.ready() {
                notify(ServiceUpdate::Status {
                    text: if direct_now {
                        "Connected over direct UDP."
                    } else {
                        "Direct UDP unavailable; using encrypted relay."
                    }
                    .into(),
                    online: true,
                });
            }
        }
        if let Some(commands) = commands {
            while let Ok(command) = commands.try_recv() {
                let command = match command {
                    ServiceCommand::ListArchives => {
                        match store.list_archives(profile) {
                            Ok(archives) => notify(ServiceUpdate::Archives(archives)),
                            Err(error) => notify(ServiceUpdate::ArchiveError(error.to_string())),
                        }
                        continue;
                    }
                    ServiceCommand::ReadArchive(scope) => {
                        match store.read_archive(profile, &scope) {
                            Ok(archive) => notify(ServiceUpdate::Archived(archive)),
                            Err(error) => notify(ServiceUpdate::ArchiveError(error.to_string())),
                        }
                        continue;
                    }
                    command => command,
                };
                if !client.ready() || !chat::valid_id(&profile.chat.scope) {
                    if matches!(command, ServiceCommand::InstallPackage { .. }) {
                        notify(ServiceUpdate::PackageProgress(false));
                    }
                    notify(ServiceUpdate::Status {
                        text: "Wait for the phone's conversation to connect.".into(),
                        online: client.ready(),
                    });
                    continue;
                }
                match command {
                    ServiceCommand::Text(text) => {
                        let scope = profile.chat.scope.clone();
                        let id = secure::hex(&secure::random::<16>());
                        match profile.chat.accept(&scope, &id, &text) {
                            Ok(()) => {
                                store.save(profile)?;
                                client.send(&json!({"t":"transcript", "conversation_id":scope,"message_id":id,"who":"user","text":text,"final":true}))?;
                                notify(ServiceUpdate::History(recent_history(profile)));
                            }
                            Err(error) => notify(ServiceUpdate::Status {
                                text: error.into(),
                                online: true,
                            }),
                        }
                    }
                    ServiceCommand::ListApps => {
                        client.send(&json!({"t":"apps"}))?;
                    }
                    ServiceCommand::InstallPackage { name, title, path } => {
                        if live_install.is_some() || worker.is_some() {
                            notify(ServiceUpdate::Status {
                                text: "Wait for the current response or installation to finish."
                                    .into(),
                                online: true,
                            });
                            notify(ServiceUpdate::PackageProgress(false));
                        } else {
                            let result = (|| -> Result<_> {
                                if std::fs::metadata(&path)?.len() > 8 << 20 {
                                    return Err("App exceeds 8 MiB".into());
                                }
                                let package = std::fs::read(path)?;
                                let hello =
                                    phone_hello.as_ref().ok_or("Wait for phone information")?;
                                crate::install::LiveInstall::start(
                                    &mut client,
                                    hello,
                                    name,
                                    title.clone(),
                                    package,
                                )
                            })();
                            match result {
                                Ok(transfer) => {
                                    notify(ServiceUpdate::Status {
                                        text: format!("Installing {title}…"),
                                        online: true,
                                    });
                                    live_install = Some(ConversationInstall {
                                        conversation: None,
                                        title,
                                        transfer,
                                    });
                                    notify(ServiceUpdate::PackageProgress(true));
                                }
                                Err(error) => {
                                    notify(ServiceUpdate::Status {
                                        text: error.to_string(),
                                        online: true,
                                    });
                                    notify(ServiceUpdate::PackageProgress(false));
                                }
                            }
                        }
                    }
                    ServiceCommand::StartVoice(choice) => {
                        if voice.is_none() {
                            match Voice::start(choice) {
                                Ok(mut engine) => {
                                    engine.hello(
                                        phone_listening,
                                        phone_hello
                                            .as_ref()
                                            .is_some_and(|hello| hello["speech_mulaw"] == true),
                                    );
                                    voice = Some(engine);
                                }
                                Err(error) => notify(ServiceUpdate::Status {
                                    text: format!("Voice unavailable: {error}"),
                                    online: client.ready(),
                                }),
                            }
                        }
                    }
                    ServiceCommand::EndVoice | ServiceCommand::InterruptVoice => {
                        if let Some(engine) = voice.as_mut() {
                            engine.reset();
                            client.send(&json!({"t":"audio","ctl":{"type":"stop"}}))?;
                            client.send(&chat::state(&profile.chat.scope, "listening"))?;
                        }
                        if matches!(command, ServiceCommand::EndVoice) {
                            voice = None;
                        } else if let Some(active) = worker.as_ref() {
                            active.store(true, Ordering::Relaxed);
                        }
                    }
                    ServiceCommand::NewConversation => {
                        if let Some(voice) = voice.as_mut() {
                            voice.reset();
                            client.send(&json!({"t":"audio","ctl":{"type":"stop"}}))?;
                        }
                        let scope = secure::hex(&secure::random::<16>());
                        store.reset_conversation(profile, &scope)?;
                        if let Some(active) = worker.as_ref() {
                            active.store(true, Ordering::Relaxed);
                        }
                        client.send(&json!({"t":"new_conversation","conversation_id":scope}))?;
                        notify(ServiceUpdate::History(recent_history(profile)));
                    }
                    ServiceCommand::ListArchives | ServiceCommand::ReadArchive(_) => unreachable!(),
                }
            }
        }
        while let Ok(update) = done_rx.try_recv() {
            let (scope, id, outcome) = match update {
                ProviderUpdate::Warmed => {
                    if worker.is_none() {
                        notify(ServiceUpdate::Status {
                            text: "Local model ready.".into(),
                            online: client.ready(),
                        });
                    }
                    continue;
                }
                ProviderUpdate::Partial(scope, id, text) => {
                    if scope == profile.chat.scope
                        && worker
                            .as_ref()
                            .is_some_and(|active| !active.load(Ordering::Relaxed))
                        && client.ready()
                    {
                        client.send(&json!({"t":"transcript","conversation_id":scope,"message_id":id,"who":"agent","text":text,"final":false}))?;
                        if let Some(voice) = voice.as_mut() {
                            voice.stream_turn(&id, &text);
                        }
                        notify(ServiceUpdate::Partial { id, text });
                    }
                    continue;
                }
                ProviderUpdate::PackageInstalled(result) => {
                    notify(ServiceUpdate::PackageProgress(false));
                    let text = match result {
                        Ok(text) => {
                            if client.ready() {
                                client.send(&json!({"t":"apps"}))?;
                            }
                            text
                        }
                        Err(error) => error,
                    };
                    notify(ServiceUpdate::Status {
                        text,
                        online: client.ready(),
                    });
                    continue;
                }
                ProviderUpdate::Finished(scope, id, outcome) => (scope, id, outcome),
                ProviderUpdate::Built(scope, id, build) => {
                    let outcome = if scope != profile.chat.scope
                        || worker
                            .as_ref()
                            .is_none_or(|stop| stop.load(Ordering::Relaxed))
                    {
                        Outcome::Failed("App build stopped.".into())
                    } else {
                        match build {
                            Ok(app) => {
                                if let Some(description) = profile
                                    .chat
                                    .turns
                                    .iter()
                                    .find(|turn| turn.id == id)
                                    .and_then(|turn| crate::app_build::request(&turn.text))
                                {
                                    if let Ok(artifact) = crate::app_build::artifact(
                                        store.root(),
                                        &scope,
                                        &id,
                                        description,
                                    ) {
                                        notify(ServiceUpdate::BuildArtifact(artifact));
                                    }
                                }
                                notify(ServiceUpdate::BuildProgress {
                                    id: id.clone(),
                                    stage: BuildStage::Installing,
                                });
                                notify(ServiceUpdate::Status {
                                    text: format!("Installing {}…", app.title),
                                    online: client.ready(),
                                });
                                match phone_hello.as_ref().filter(|_| client.ready()) {
                                    Some(hello) => {
                                        let title = app.title.clone();
                                        match crate::install::LiveInstall::start(&mut client, hello, app.name, app.title, app.package) {
                                            Ok(transfer) => {
                                                live_install = Some(ConversationInstall { conversation: Some((scope, id)), title, transfer });
                                                continue;
                                            }
                                            Err(error) => Outcome::Failed(format!("App was built but installation failed: {error}")),
                                        }
                                    }
                                    None => Outcome::Failed("App was built, but the phone disconnected before installation.".into()),
                                }
                            }
                            Err(error) => Outcome::Failed(format!("App build failed: {error}")),
                        }
                    };
                    (scope, id, outcome)
                }
            };
            worker = None;
            let reply = match &outcome {
                Outcome::Done(text) => Some(text.clone()),
                _ => None,
            };
            if profile.chat.finish(&scope, &id, outcome) {
                store.save(profile)?;
                notify(ServiceUpdate::History(recent_history(profile)));
                send_if_ready(&mut client, profile.chat.responses(&id))?;
                if reply.is_none() && client.ready() {
                    client.send(&json!({"t":"transcript","conversation_id":scope,"message_id":id,"who":"agent","text":"","final":false}))?;
                }
                let speaking = if let Some(voice) = voice.as_mut() {
                    voice.complete_turn(&id, reply.as_deref(), &mut client)?
                } else {
                    false
                };
                send_if_ready(
                    &mut client,
                    [chat::state(
                        &scope,
                        if speaking { "speaking" } else { "listening" },
                    )],
                )?;
            }
        }
        if client.ready() {
            if let Some(voice) = voice.as_mut() {
                match voice.tick(&mut client)? {
                    Some(VoiceUpdate::Transcript { text, interrupted }) => {
                        if let Some(active) = worker.as_ref() {
                            active.store(true, Ordering::Relaxed);
                        }
                        if interrupted {
                            notify(ServiceUpdate::Status {
                                text: "Voice reply interrupted.".into(),
                                online: true,
                            });
                        }
                        let scope = profile.chat.scope.clone();
                        let id = secure::hex(&secure::random::<16>());
                        match profile.chat.accept(&scope, &id, &text) {
                            Ok(()) => {
                                store.save(profile)?;
                                voice.set_turn(id.clone());
                                client.send(&json!({"t":"transcript","conversation_id":scope,"message_id":id,"who":"user","text":text,"final":true}))?;
                                notify(ServiceUpdate::History(recent_history(profile)));
                            }
                            Err(error) => notify(ServiceUpdate::Status {
                                text: error.into(),
                                online: true,
                            }),
                        }
                    }
                    Some(VoiceUpdate::Resumed) => {
                        notify(ServiceUpdate::Status {
                            text: "Voice conversation continued.".into(),
                            online: true,
                        });
                    }
                    Some(VoiceUpdate::PlaybackStarted) => {
                        client.send(&chat::state(&profile.chat.scope, "speaking"))?;
                        notify(ServiceUpdate::Status {
                            text: "Voice reply started.".into(),
                            online: true,
                        });
                    }
                    Some(VoiceUpdate::DictationComplete) => {
                        notify(ServiceUpdate::Status {
                            text: "Dictation transcribed.".into(),
                            online: true,
                        });
                    }
                    Some(VoiceUpdate::NoSpeech) => {
                        client.send(&chat::state(&profile.chat.scope, "listening"))?
                    }
                    Some(VoiceUpdate::PlaybackComplete) => {
                        client.send(&chat::state(&profile.chat.scope, "listening"))?;
                        notify(ServiceUpdate::Status {
                            text: "Voice reply played.".into(),
                            online: true,
                        });
                    }
                    Some(VoiceUpdate::Error(error)) => {
                        notify(ServiceUpdate::Status {
                            text: error,
                            online: true,
                        });
                        client.send(&chat::state(&profile.chat.scope, "listening"))?;
                    }
                    None => {}
                }
            }
        }
        let current_voice_status = voice.as_ref().map_or(VoiceStatus::DISABLED, Voice::status);
        if current_voice_status != last_voice_status {
            last_voice_status = current_voice_status;
            notify(ServiceUpdate::Voice(current_voice_status));
        }
        let can_dispatch = client.ready()
            && worker.is_none()
            && live_install.is_none()
            && !voice.as_ref().is_some_and(Voice::blocks_dispatch);
        let chat_waiting = profile
            .chat
            .turns
            .iter()
            .any(|turn| turn.outcome == Outcome::Queued);
        app_model.tick(&mut client, can_dispatch, chat_waiting)?;
        if can_dispatch && !app_model.busy() {
            if let Some(turn) = profile.chat.dispatch() {
                store.save(profile)?;
                notify(ServiceUpdate::History(recent_history(profile)));
                let scope = profile.chat.scope.clone();
                let id = turn.id.clone();
                // Echo mode is a deterministic transport fixture. Echoing the
                // entire journal would recursively expand every subsequent reply.
                let prompt = if matches!(provider, Provider::EchoTest) {
                    format!("User: {}", turn.text)
                } else {
                    profile.chat.context(&turn)
                };
                client.send(&chat::state(&scope, "thinking"))?;
                let stop = Arc::new(AtomicBool::new(false));
                worker = Some(stop.clone());
                let tx = done_tx.clone();
                let provider = provider.clone();
                if let Some(description) = crate::app_build::request(&turn.text) {
                    let description = description.to_owned();
                    notify(ServiceUpdate::BuildProgress {
                        id: id.clone(),
                        stage: BuildStage::Generating,
                    });
                    client.send(&json!({"t":"transcript","conversation_id":scope,"message_id":id,"who":"agent","text":"Building your app on Windows…","final":false}))?;
                    let root = store.root().to_owned();
                    notify(ServiceUpdate::Status {
                        text: "Building a Violet app with local AI…".into(),
                        online: true,
                    });
                    std::thread::spawn(move || {
                        let result = match provider {
                            Provider::Ollama { model } => crate::app_build::build(
                                &model,
                                &description,
                                &root,
                                &scope,
                                &id,
                                stop,
                            ),
                            _ => Err("Select a local Ollama model to build an app.".into()),
                        };
                        let _ = tx.send(ProviderUpdate::Built(scope, id, result));
                    });
                    continue;
                }
                std::thread::spawn(move || {
                    let outcome = match provider.reply(&prompt, stop.clone(), |text| {
                        let _ = tx.send(ProviderUpdate::Partial(
                            scope.clone(),
                            id.clone(),
                            text.to_owned(),
                        ));
                    }) {
                        Ok(text) if !stop.load(Ordering::Relaxed) => Outcome::Done(trimmed(text)),
                        Ok(_) => Outcome::Failed("Request stopped.".into()),
                        Err(error) => Outcome::Failed(error.to_string()),
                    };
                    let _ = tx.send(ProviderUpdate::Finished(scope, id, outcome));
                });
            }
        }
    }
}

/// Single-turn command for development and scripted acceptance. It uses the
/// same durable desktop message queue as the graphical companion rather than
/// opening a parallel conversation implementation.
pub fn chat_once(
    client: Client,
    profile: &mut Profile,
    store: &Store,
    provider: Provider,
    text: String,
) -> Result<String> {
    if text.is_empty() || text.len() > 4096 {
        return Err("Message is empty or too long".into());
    }
    let existing: std::collections::HashSet<_> = profile
        .chat
        .turns
        .iter()
        .map(|turn| turn.id.clone())
        .collect();
    let (tx, rx) = mpsc::channel();
    let cancel = Arc::new(AtomicBool::new(false));
    let deadline_cancel = cancel.clone();
    let timeout = if crate::app_build::request(&text).is_some() {
        400
    } else {
        225
    };
    let watchdog = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(timeout);
        while !deadline_cancel.load(Ordering::Relaxed) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(100));
        }
        deadline_cancel.store(true, Ordering::Relaxed);
    });
    let mut submitted = false;
    let mut outcome = None;
    let result = serve_controlled(
        client,
        profile,
        store,
        provider,
        &cancel,
        Some(&rx),
        |update| {
            match update {
                ServiceUpdate::Status { online: true, .. } if !submitted => {
                    submitted = tx.send(ServiceCommand::Text(text.clone())).is_ok();
                }
                ServiceUpdate::History(turns) if submitted && outcome.is_none() => {
                    if let Some(turn) = turns.iter().find(|turn| {
                        !existing.contains(&turn.id)
                            && turn.text == text
                            && matches!(turn.outcome, Outcome::Done(_) | Outcome::Failed(_))
                    }) {
                        outcome = Some(turn.outcome.clone());
                        // Give the normal service loop time to send the persisted terminal reply.
                        let cancel = cancel.clone();
                        std::thread::spawn(move || {
                            std::thread::sleep(Duration::from_secs(1));
                            cancel.store(true, Ordering::Relaxed);
                        });
                    }
                }
                _ => {}
            }
        },
    );
    cancel.store(true, Ordering::Relaxed);
    let _ = watchdog.join();
    result?;
    match outcome {
        Some(Outcome::Done(reply)) => Ok(reply),
        Some(Outcome::Failed(error)) => Err(error.into()),
        _ => Err("No completed reply received from the companion".into()),
    }
}

fn recent_history(profile: &Profile) -> Vec<crate::chat::Turn> {
    profile
        .chat
        .turns
        .iter()
        .rev()
        .take(48)
        .cloned()
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect()
}

#[cfg(test)]
mod provider_tests {
    use super::*;
    #[test]
    fn ollama_stream_excludes_reasoning_and_requires_done() {
        let mut answer = String::new();
        assert!(!accept_ollama_chunk(
            r#"{"message":{"thinking":"private","content":"Hello "},"done":false}"#,
            &mut answer
        )
        .unwrap());
        assert!(accept_ollama_chunk(
            r#"{"message":{"content":"Violet!"},"done":true}"#,
            &mut answer
        )
        .unwrap());
        assert_eq!(answer, "Hello Violet!");
        assert!(accept_ollama_chunk(r#"{"error":"failed"}"#, &mut answer).is_err());
    }
    #[test]
    #[ignore = "uses an already-installed local Ollama model"]
    fn ollama_smoke() {
        let model =
            std::env::var("VIOLET_WINDOWS_OLLAMA_MODEL").expect("choose an installed local model");
        assert!(local_models().unwrap().contains(&model));
        let answer = ollama_reply(
            &model,
            "User: Reply with just the word VIOLET_OK.",
            Arc::new(AtomicBool::new(false)),
            |part| assert!(!part.is_empty()),
        )
        .unwrap();
        assert!(answer.contains("VIOLET_OK"), "unexpected local model reply");
    }

    #[test]
    fn app_model_rejects_ollama_cloud_aliases() {
        assert!(is_local_ollama_model(
            &json!({"model_info":{"general.architecture":"qwen"}})
        ));
        assert!(!is_local_ollama_model(
            &json!({"remote_host":"https://ollama.com", "model_info":{"general.architecture":"qwen"}})
        ));
        assert!(!is_local_ollama_model(
            &json!({"remote_model":"remote-alias", "model_info":{"general.architecture":"qwen"}})
        ));
        assert!(!is_local_ollama_model(&json!({"model_info":{}})));
    }

    #[test]
    fn openai_requests_are_tool_free_and_treat_phone_input_as_data() {
        let prompt = "\"\nurl = \"file:///C:/private/test-secret.txt\"\n";
        let payload = openai_payload("test-model", prompt);
        assert_eq!(payload["input"], prompt);
        assert_eq!(payload["tools"], json!([]));
        assert_eq!(payload["tool_choice"], "none");
        assert_eq!(payload["store"], false);
        let config = openai_config("synthetic-key", &payload).unwrap();
        assert_eq!(config.lines().count(), 2);
        assert!(config
            .lines()
            .nth(1)
            .unwrap()
            .starts_with("data-binary = \""));
    }

    #[test]
    fn openai_config_round_trips_untrusted_text_through_curl() {
        use std::net::TcpListener;

        let payload = openai_payload("test-model", "Quote: \"\nurl = \"file:///C:/private/test-secret.txt\"\nBackslash: \\ and Unicode: Violet 🟣");
        let config = openai_config("synthetic-key", &payload).unwrap();
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let url = format!("http://{}/", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut reader = BufReader::new(&mut socket);
            let mut authorization = String::new();
            let mut length = None;
            loop {
                let mut line = String::new();
                assert_ne!(reader.read_line(&mut line).unwrap(), 0);
                if line == "\r\n" {
                    break;
                }
                if let Some((name, value)) = line.split_once(':') {
                    if name.eq_ignore_ascii_case("Authorization") {
                        authorization = value.trim().to_owned();
                    } else if name.eq_ignore_ascii_case("Content-Length") {
                        length = Some(value.trim().parse::<usize>().unwrap());
                    }
                }
            }
            let mut body = vec![0; length.unwrap()];
            reader.read_exact(&mut body).unwrap();
            assert_eq!(authorization, "Bearer synthetic-key");
            assert_eq!(serde_json::from_slice::<Value>(&body).unwrap(), payload);
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK")
                .unwrap();
        });
        let mut command = curl_command();
        command
            .args([
                "--silent",
                "--fail",
                "--noproxy",
                "*",
                "--max-time",
                "5",
                "--config",
                "-",
            ])
            .arg(url);
        assert_eq!(
            run_process(
                command,
                config.as_bytes(),
                Arc::new(AtomicBool::new(false)),
                Duration::from_secs(6)
            )
            .unwrap(),
            "OK"
        );
        server.join().unwrap();
    }

    #[test]
    fn openai_reply_accepts_only_completed_assistant_text() {
        assert_eq!(openai_output(r#"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Violet OK"}]}]}"#).unwrap(), "Violet OK");
        assert!(openai_output(
            r#"{"status":"completed","output":[{"type":"function_call","name":"read_file"}]}"#
        )
        .is_err());
        assert!(openai_output(r#"{"status":"incomplete","output":[]}"#).is_err());
    }
}
