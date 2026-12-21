use crate::{
    chat::{self, Outcome},
    client::{Client, Event},
    profile::{Profile, Store},
    secure, Result,
};
use serde_json::{json, Value};
use std::io::{Read, Write};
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
}

impl Provider {
    fn selected(&self) -> &'static str {
        match self {
            Self::Codex { .. } => "codex",
            Self::EchoTest => "local",
        }
    }
    fn reply(&self, prompt: &str, stopped: Arc<AtomicBool>) -> Result<String> {
        match self {
            Self::EchoTest => Ok(format!("Windows companion test: {prompt}")),
            Self::Codex { workspace } => codex_reply(workspace, prompt, stopped),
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

fn codex_reply(workspace: &PathBuf, prompt: &str, stopped: Arc<AtomicBool>) -> Result<String> {
    // The caller opts into the ChatGPT provider explicitly. Only conversation
    // text is provided on stdin, never passed through a shell argument.
    let mut command = codex_command();
    let mut child = command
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
        .current_dir(workspace)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut input = child.stdin.take().unwrap();
    input.write_all(b"You are Violet, a helpful conversational assistant. Answer conversationally and concisely. Use only the supplied phone conversation; do not use tools, inspect files, or access the network.\n\n")?;
    input.write_all(prompt.as_bytes())?;
    drop(input);
    let mut stdout = child.stdout.take().unwrap();
    let output = std::thread::spawn(move || {
        let mut data = String::new();
        stdout.read_to_string(&mut data).map(|_| data)
    });
    let deadline = Instant::now() + Duration::from_secs(180);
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
    let raw = output.join().map_err(|_| "Codex output reader stopped")??;
    if !status.success() {
        return Err("Codex could not answer. Check Codex installation and ChatGPT sign-in.".into());
    }
    let reply = raw
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter(|event| {
            event["type"] == "item.completed" && event["item"]["type"] == "agent_message"
        })
        .filter_map(|event| event["item"]["text"].as_str().map(str::to_owned))
        .last()
        .ok_or("Codex finished without an answer")?;
    Ok(reply)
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
}

#[derive(Clone, Debug)]
pub enum ServiceUpdate {
    Status { text: String, online: bool },
    History(Vec<crate::chat::Turn>),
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
    mut client: Client,
    profile: &mut Profile,
    store: &Store,
    provider: Provider,
    cancel: &AtomicBool,
    commands: Option<&mpsc::Receiver<ServiceCommand>>,
    mut notify: impl FnMut(ServiceUpdate),
) -> Result<()> {
    if profile.chat.recover() {
        store.save(profile)?;
    }
    let (done_tx, done_rx) = mpsc::channel::<(String, String, Outcome)>();
    let mut worker: Option<Arc<AtomicBool>> = None;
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
            Event::Disconnected => notify(ServiceUpdate::Status {
                text: "Phone disconnected; waiting for reconnect.".into(),
                online: false,
            }),
            Event::Idle => {}
            Event::Json(packet) => match packet["t"].as_str().unwrap_or("") {
                "hello" => {
                    let phone_scope = packet["conversation_id"].as_str().unwrap_or("");
                    if profile.chat.scope.is_empty() || packet["reset_pending"] == true {
                        let previous = profile.chat.scope.clone();
                        if profile.chat.reset(phone_scope).is_ok() {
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
                    let scope = packet["conversation_id"].as_str().unwrap_or("");
                    let previous = profile.chat.scope.clone();
                    match profile.chat.reset(scope) {
                        Ok(()) => {
                            if previous != scope {
                                if let Some(active) = worker.as_ref() {
                                    active.store(true, Ordering::Relaxed);
                                }
                            }
                            store.save(profile)?;
                            notify(ServiceUpdate::History(recent_history(profile)));
                            client.send(&chat::reset_receipt(scope, None))?;
                        }
                        Err(error) => client.send(&chat::reset_receipt(scope, Some(error)))?,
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
                    if let Some(active) = worker.as_ref() {
                        active.store(true, Ordering::Relaxed);
                    }
                }
                "unpair" => {
                    if let Some(active) = worker.as_ref() {
                        active.store(true, Ordering::Relaxed);
                    }
                    profile.peer = None;
                    profile.chat = Default::default();
                    store.save(profile)?;
                    notify(ServiceUpdate::Status {
                        text: "Phone unpaired.".into(),
                        online: false,
                    });
                    notify(ServiceUpdate::History(Vec::new()));
                    return Ok(());
                }
                _ => {}
            },
        }
        if let Some(commands) = commands {
            while let Ok(command) = commands.try_recv() {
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
                        let scope = secure::hex(&secure::random::<16>());
                        profile
                            .chat
                            .reset(&scope)
                            .map_err(|error| error.to_string())?;
                        if let Some(active) = worker.as_ref() {
                            active.store(true, Ordering::Relaxed);
                        }
                        store.save(profile)?;
                        client.send(&json!({"t":"new_conversation","conversation_id":scope}))?;
                        notify(ServiceUpdate::History(recent_history(profile)));
                    }
                }
            }
        }
        while let Ok((scope, id, outcome)) = done_rx.try_recv() {
            worker = None;
            if profile.chat.finish(&scope, &id, outcome) {
                store.save(profile)?;
                notify(ServiceUpdate::History(recent_history(profile)));
                send_if_ready(&mut client, profile.chat.responses(&id))?;
                send_if_ready(&mut client, [chat::state(&scope, "listening")])?;
            }
        }
        if client.ready() && worker.is_none() {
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
                    let outcome = match provider.reply(&prompt, stop.clone()) {
                        Ok(text) if !stop.load(Ordering::Relaxed) => Outcome::Done(trimmed(text)),
                        Ok(_) => Outcome::Failed("Request stopped.".into()),
                        Err(error) => Outcome::Failed(error.to_string()),
                    };
                    let _ = tx.send((scope, id, outcome));
                });
            }
        }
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
