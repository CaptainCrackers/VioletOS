use crate::{
    chat::{self, Outcome},
    client::{Client, Event},
    profile::{ArchiveSummary, ArchivedConversation, Profile, Store},
    secure,
    voice::{Update as VoiceUpdate, Voice, VoiceChoice},
    Result,
};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};
use std::time::{Duration, Instant};

#[derive(Clone)]
pub enum Provider {
    Codex { workspace: PathBuf },
    EchoTest,
    Ollama { model: String },
}

impl Provider {
    fn selected(&self) -> &'static str {
        match self {
            Self::Codex { .. } => "codex",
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
            Self::Codex { workspace } => codex_reply(workspace, prompt, stopped),
            Self::Ollama { model } => ollama_reply(model, prompt, stopped, progress),
        }
    }
}

fn codex_command() -> Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let architecture = if cfg!(target_arch = "aarch64") {
            ("arm64", "aarch64")
        } else {
            ("x64", "x86_64")
        };
        let native = std::env::var_os("PATH")
            .into_iter()
            .flat_map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
            .find_map(|directory| {
                let standalone = directory.join("codex.exe");
                if standalone.is_file() {
                    return Some(standalone);
                }
                let npm = directory
                    .join("node_modules/@openai/codex/node_modules/@openai")
                    .join(format!("codex-win32-{}", architecture.0))
                    .join(format!(
                        "vendor/{}-pc-windows-msvc/bin/codex.exe",
                        architecture.1
                    ));
                npm.is_file().then_some(npm)
            });
        let mut command = Command::new(native.unwrap_or_else(|| PathBuf::from("codex.cmd")));
        // The graphical companion must not open a console for every answer.
        command.creation_flags(0x08000000);
        command
    }
    #[cfg(not(windows))]
    {
        Command::new("codex")
    }
}

const CHAT_INSTRUCTIONS: &str = "You are Violet, a helpful conversational assistant. Answer conversationally and concisely. Use only the supplied phone conversation; do not use tools, inspect files, or access the network.";

fn run_process(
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
    if let Err(error) = stdin.write_all(input) {
        let _ = child.kill();
        let _ = child.wait();
        return Err(error.into());
    }
    drop(stdin);
    let mut stdout = child.stdout.take().ok_or("Provider stdout unavailable")?;
    let output = std::thread::spawn(move || {
        let mut data = String::new();
        stdout.read_to_string(&mut data).map(|_| data)
    });
    let deadline = Instant::now() + timeout;
    let status = loop {
        if stopped.load(Ordering::Relaxed) || Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err("Request stopped or timed out.".into());
        }
        if let Some(status) = child.try_wait()? {
            break status;
        }
        std::thread::sleep(Duration::from_millis(100));
    };
    let raw = output
        .join()
        .map_err(|_| "Provider output reader stopped")??;
    if !status.success() {
        return Err(format!("Provider exited with {status}").into());
    }
    Ok(raw)
}

fn codex_reply(workspace: &PathBuf, prompt: &str, stopped: Arc<AtomicBool>) -> Result<String> {
    // The caller opts into ChatGPT explicitly. Conversation text travels on
    // stdin rather than through shell arguments.
    let mut command = codex_command();
    command
        .args([
            "exec",
            "--sandbox",
            "read-only",
            "--ephemeral",
            "--ignore-user-config",
            "--skip-git-repo-check",
            "--json",
            "-",
        ])
        .current_dir(workspace);
    let input = format!("{CHAT_INSTRUCTIONS}\n\n{prompt}");
    let raw = run_process(command, input.as_bytes(), stopped, Duration::from_secs(180))
        .map_err(|error| format!("Codex: {error}. Check installation and ChatGPT sign-in."))?;
    raw.lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter(|event| {
            event["type"] == "item.completed" && event["item"]["type"] == "agent_message"
        })
        .filter_map(|event| event["item"]["text"].as_str().map(str::to_owned))
        .last()
        .ok_or_else(|| "Codex finished without an answer".into())
}

fn ollama_command(path: &str, seconds: &str) -> Command {
    let mut command = Command::new(if cfg!(windows) { "curl.exe" } else { "curl" });
    command.args([
        "--fail",
        "--silent",
        "--show-error",
        "--noproxy",
        "*",
        "--max-time",
        seconds,
    ]);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
    }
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
        .collect())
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

#[derive(Debug)]
enum ProviderUpdate {
    Warmed,
    Partial(String, String, String),
    Finished(String, String, Outcome),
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
    ListArchives,
    ReadArchive(String),
}

#[derive(Clone, Debug)]
pub enum ServiceUpdate {
    Status { text: String, online: bool },
    History(Vec<crate::chat::Turn>),
    Partial { id: String, text: String },
    Archives(Vec<ArchiveSummary>),
    Archived(ArchivedConversation),
    ArchiveError(String),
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
        client, profile, store, provider, cancel, commands, notify, None,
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
) -> Result<()> {
    let mut voice = voice_choice.map(Voice::start).transpose()?;
    if profile.chat.recover() {
        store.save(profile)?;
    }
    let (done_tx, done_rx) = mpsc::channel::<ProviderUpdate>();
    let _warmup = ModelWarmup::start(&provider, done_tx.clone());
    let mut worker: Option<Arc<AtomicBool>> = None;
    let mut microphone_seen = false;
    let revision = secure::hex(&secure::random::<16>());
    let mut sequence = 0u64;
    notify(ServiceUpdate::Status {
        text: "Waiting for the paired Violet phone.".into(),
        online: false,
    });
    notify(ServiceUpdate::History(recent_history(profile)));
    loop {
        if cancel.load(Ordering::Relaxed) {
            if let Some(active) = worker.as_ref() {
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
        match client.poll(Duration::from_millis(100))? {
            Event::Disconnected => {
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
            Event::Idle => {}
            Event::Json(packet) => match packet["t"].as_str().unwrap_or("") {
                "hello" => {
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
                    client.announce(true)?;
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
                "mic" => {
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
                ProviderUpdate::Finished(scope, id, outcome) => (scope, id, outcome),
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
        if client.ready() && worker.is_none() && !voice.as_ref().is_some_and(Voice::blocks_dispatch)
        {
            if let Some(turn) = profile.chat.dispatch() {
                store.save(profile)?;
                notify(ServiceUpdate::History(recent_history(profile)));
                let scope = profile.chat.scope.clone();
                let id = turn.id.clone();
                let prompt = profile.chat.context(&turn);
                client.send(&chat::state(&scope, "thinking"))?;
                let stop = Arc::new(AtomicBool::new(false));
                worker = Some(stop.clone());
                let tx = done_tx.clone();
                let provider = provider.clone();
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
    let watchdog = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(225);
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
    #[ignore = "uses the signed-in ChatGPT account to answer a synthetic test message"]
    fn codex_smoke() {
        let root = std::env::temp_dir().join(format!(
            "violet-codex-test-{}",
            secure::hex(&secure::random::<8>())
        ));
        std::fs::create_dir_all(&root).unwrap();
        let answer = codex_reply(
            &root,
            "User: Reply with just the word VIOLET_OK.",
            Arc::new(AtomicBool::new(false)),
        )
        .unwrap();
        assert!(
            answer.contains("VIOLET_OK"),
            "unexpected synthetic test reply"
        );
        std::fs::remove_dir_all(root).unwrap();
    }
}
