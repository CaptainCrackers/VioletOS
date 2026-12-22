use serde_json::json;
use std::path::PathBuf;
use std::time::{Duration, Instant};
use violet_windows_companion::{
    client::{Client, Event},
    install,
    pairing::{self, Invitation},
    profile::{Profile, Store},
    service::{self, Provider},
    Result,
};

fn help() {
    println!("Violet Agent for Windows — development CLI\n\n  pair [--relay URL]         Show a QR for the phone to scan\n  pair-code                  Read the phone's invitation from standard input\n  status                     Show the saved phone\n  serve --openai             Enable tool-free OpenAI API chat (cloud)\n  serve --echo-test          Test typed chat locally\n  serve --ollama MODEL       Use an installed local Ollama model\n  models                     List installed Ollama models\n  apps                       List installed phone apps\n  open NAME                  Launch an app on the phone\n  uninstall NAME             Remove an installed app from the phone\n  chat-once --echo-test TEXT   Send one local test conversation turn\n  install NAME TITLE FILE    Install a compatible packaged Violet app\n  install-python             Provision the prepared Python runtime\n  unpair                     Send unpair to the connected phone\n  history [CONVERSATION_ID]   List or view local archived conversations\n  forget                     Remove local pairing (unpair the phone separately)\n\nOptional: --profile DIRECTORY before the command. Add --voice after a serve provider to enable experimental local speech. Add --app-model to opt into local model access for phone apps.");
}

fn connect(profile: &mut Profile, store: &Store) -> Result<(Client, serde_json::Value)> {
    let peer = profile
        .peer
        .as_ref()
        .ok_or("No phone is paired. Run pair first.")?;
    let mut client = Client::connect(profile.identity(), peer);
    println!("Connecting to the paired Violet phone…");
    let hello = client.wait_hello(Duration::from_secs(45))?;
    if let Some(peer) = profile.peer.as_mut() {
        peer.confirmed = true;
        if let Some(name) = hello["name"].as_str() {
            peer.name = name.chars().take(64).collect();
        }
    }
    store.save(profile)?;
    client.announce(false)?;
    Ok((client, hello))
}

fn run() -> Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() || ["help", "--help", "-h"].contains(&args[0].as_str()) {
        help();
        return Ok(());
    }
    let explicit_profile = args.first().map(String::as_str) == Some("--profile");
    let root = if explicit_profile {
        if args.len() < 3 {
            return Err("--profile needs a directory and command".into());
        }
        let path = PathBuf::from(args.remove(1));
        args.remove(0);
        path
    } else {
        Store::default_path()?
    };
    let store = Store::open(root)?;
    let mut profile = store.load()?;
    match args[0].as_str() {
        "emulator-profile" => {
            // The Windows emulator owns a separate, marked profile. Accept
            // only a loopback relay and the same guest key on later launches.
            if !explicit_profile
                || store.root().file_name().and_then(|s| s.to_str()) != Some("companion-profile")
                || !store
                    .root()
                    .parent()
                    .is_some_and(|p| p.join(".violet-emulator").is_file())
            {
                return Err(
                    "Emulator provisioning requires a dedicated marked emulator profile.".into(),
                );
            }
            let [phone_key, relay] = &args[1..] else {
                return Err("Usage: emulator-profile PHONE_PUBLIC_KEY RELAY".into());
            };
            let url = url::Url::parse(relay)?;
            if url.scheme() != "http"
                || url.host_str() != Some("127.0.0.1")
                || url.port().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
                || url.path() != "/"
                || url.query().is_some()
                || url.fragment().is_some()
            {
                return Err("Emulator relay must be a local loopback HTTP endpoint.".into());
            }
            let bytes = violet_windows_companion::secure::unhex(phone_key)
                .ok_or("Invalid emulator public key")?;
            let key: [u8; 32] = bytes
                .try_into()
                .map_err(|_| "Invalid emulator public key length")?;
            if profile.peer.as_ref().is_some_and(|p| p.key != key) {
                return Err("This emulator profile already belongs to another guest.".into());
            }
            let confirmed = profile.peer.as_ref().is_some_and(|p| p.confirmed);
            profile.peer = Some(violet_windows_companion::profile::Peer {
                key,
                relay: relay.clone(),
                name: "Violet emulator".into(),
                confirmed,
            });
            store.save(&profile)?;
            println!(
                "{}",
                violet_windows_companion::secure::hex(&profile.identity().public())
            );
        }
        "pair" | "pair-code" => {
            if profile.peer.as_ref().is_some_and(|p| p.confirmed) {
                return Err("A phone is already paired. Unpair it first.".into());
            }
            let invitation = if args[0] == "pair" {
                let relay = match &args[1..] {
                    [] => pairing::DEFAULT_RELAY,
                    [flag, url] if flag == "--relay" => url,
                    _ => return Err("Usage: pair [--relay URL]".into()),
                };
                let invitation = Invitation::desktop(relay)?;
                println!("On the Violet phone, open Agent and choose Scan the Mac's code. Scan this invitation within two minutes.");
                pairing::print_qr(&invitation.code(&profile.identity()).unwrap())?;
                invitation
            } else {
                if args.len() != 1 {
                    return Err("Usage: pair-code (paste the code into stdin)".into());
                }
                println!("Paste the phone's violet-agent invitation and press Enter:");
                let mut line = String::new();
                std::io::stdin().read_line(&mut line)?;
                Invitation::phone(&line)?
            };
            let (mut client, _) = pairing::pair(
                &mut profile,
                &invitation,
                Duration::from_secs(120),
                |profile| store.save(profile),
            )?;
            client.announce(false)?;
            println!("Paired successfully. Run serve --ollama MODEL for local typed chat.");
        }
        "status" => {
            if let Some(peer) = profile.peer.as_ref() {
                println!(
                    "Phone: {} ({})",
                    peer.name,
                    if peer.confirmed {
                        "paired"
                    } else {
                        "pending confirmation"
                    }
                );
            } else {
                println!("No phone paired.");
            }
        }
        "serve" => {
            let mut enable_voice = false;
            let mut stop_on_eof = false;
            let mut allow_app_model = false;
            while let Some(flag) = args.last().map(String::as_str) {
                match flag {
                    "--voice" if !enable_voice => enable_voice = true,
                    "--stop-on-eof" if !stop_on_eof => stop_on_eof = true,
                    "--app-model" if !allow_app_model => allow_app_model = true,
                    _ => break,
                }
                args.pop();
            }
            let provider = match &args[1..] {
                [flag] if flag == "--openai" => service::openai_provider()?,
                [flag] if flag == "--codex" => return Err("Codex CLI chat has been removed for host isolation. Configure --openai or --ollama MODEL.".into()),
                [flag] if flag == "--echo-test" => Provider::EchoTest,
                [flag, model] if flag == "--ollama" => {
                    if !service::local_models()?.contains(model) {
                        return Err("Choose an installed Ollama model using models".into());
                    }
                    Provider::Ollama {
                        model: model.clone(),
                    }
                }
                _ => {
                    return Err(
                        "Choose serve --openai, serve --ollama MODEL or serve --echo-test.".into(),
                    )
                }
            };
            let phone = profile.peer.as_ref().ok_or("Pair a phone first")?;
            let client = Client::connect(profile.identity(), phone);
            let cancel = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            if stop_on_eof {
                let signal = cancel.clone();
                std::thread::spawn(move || {
                    let mut discarded = std::io::sink();
                    let _ = std::io::copy(&mut std::io::stdin().lock(), &mut discarded);
                    signal.store(true, std::sync::atomic::Ordering::Relaxed);
                });
            }
            return service::serve_with_voice(
                client,
                &mut profile,
                &store,
                provider,
                &cancel,
                None,
                |event| {
                    if let service::ServiceUpdate::Status { text, .. } = event {
                        println!("{text}");
                    }
                },
                enable_voice.then_some(violet_windows_companion::voice::VoiceChoice::Automatic),
                allow_app_model,
            );
        }
        "apps" => {
            let (mut client, _) = connect(&mut profile, &store)?;
            let inventory =
                install::inventory(&mut client, &std::sync::atomic::AtomicBool::new(false))?;
            println!("{}", serde_json::to_string_pretty(&inventory)?);
        }
        "open" | "uninstall" => {
            let [name] = &args[1..] else {
                return Err(format!("Usage: {} NAME", args[0]).into());
            };
            let action = if args[0] == "open" {
                install::AppAction::Open
            } else {
                install::AppAction::Uninstall
            };
            let (mut client, _) = connect(&mut profile, &store)?;
            install::app_action(
                &mut client,
                action,
                name,
                &std::sync::atomic::AtomicBool::new(false),
            )?;
            let verb = if args[0] == "open" {
                "opened"
            } else {
                "uninstalled"
            };
            println!("Phone {verb} {name}");
        }
        "models" => {
            for model in service::local_models()? {
                println!("{model}");
            }
        }
        "chat-once" => {
            let (mode, model, text) =
                match &args[1..] {
                    [mode, text] => (mode, None, text),
                    [mode, model, text] if mode == "--ollama" => (mode, Some(model), text),
                    _ => return Err(
                        "Usage: chat-once --echo-test TEXT, --openai TEXT, or --ollama MODEL TEXT"
                            .into(),
                    ),
                };
            let provider = if mode == "--echo-test" {
                Provider::EchoTest
            } else if mode == "--openai" {
                service::openai_provider()?
            } else if let Some(model) = model {
                if !service::local_models()?.contains(model) {
                    return Err("Choose an installed Ollama model using models".into());
                }
                Provider::Ollama {
                    model: model.clone(),
                }
            } else {
                return Err("Choose --echo-test, --openai or --ollama MODEL".into());
            };
            let client = Client::connect(
                profile.identity(),
                profile.peer.as_ref().ok_or("Pair a phone first")?,
            );
            let reply =
                service::chat_once(client, &mut profile, &store, provider, text.to_owned())?;
            println!("{reply}");
        }
        "install-python" => {
            if args.len() != 1 {
                return Err("Usage: install-python".into());
            }
            let (mut client, hello) = connect(&mut profile, &store)?;
            let reply = install::install_python(
                &mut client,
                &hello,
                &std::sync::atomic::AtomicBool::new(false),
            )?;
            println!(
                "Python runtime installed{}",
                if reply["restart"] == true {
                    "; restart the phone before running Python apps"
                } else {
                    ""
                }
            );
        }
        "install" => {
            let [name, title, path] = &args[1..] else {
                return Err("Usage: install NAME TITLE FILE".into());
            };
            let path = PathBuf::from(path);
            if std::fs::metadata(&path)?.len() > 8 << 20 {
                return Err("App is too large".into());
            }
            let data = std::fs::read(path)?;
            let (mut client, hello) = connect(&mut profile, &store)?;
            let reply = install::install(&mut client, &hello, name, title, &data)?;
            println!(
                "Phone confirmed installation: {}",
                reply["name"].as_str().unwrap_or(name)
            );
            if reply["restart"] == true {
                println!("Restart the phone before opening the app: the Python runtime was staged for the next boot.");
            }
        }
        "unpair" => {
            let (mut client, _) = connect(&mut profile, &store)?;
            client.send(&json!({"t":"unpair"}))?;
            let deadline = Instant::now() + Duration::from_secs(15);
            while Instant::now() < deadline {
                if matches!(
                    client.poll(Duration::from_millis(100))?,
                    Event::Disconnected
                ) {
                    store.forget_peer(&mut profile)?;
                    println!("Disconnected after unpair request. Local pairing removed. Check the phone shows no pairing.");
                    return Ok(());
                }
            }
            return Err("The phone did not disconnect after the unpair request. Check the phone and use forget if it has unpaired.".into());
        }
        "history" => match args.get(1).map(String::as_str) {
            Some(scope) if args.len() == 2 => println!(
                "{}",
                serde_json::to_string_pretty(&store.read_archive(&profile, scope)?)?
            ),
            None => println!(
                "{}",
                serde_json::to_string_pretty(&store.list_archives(&profile)?)?
            ),
            _ => return Err("Use history or history CONVERSATION_ID".into()),
        },
        "forget" => {
            store.forget_peer(&mut profile)?;
            println!("Local pairing removed. Unpair on the phone as well.");
        }
        _ => {
            help();
            return Err("Unknown command".into());
        }
    }
    Ok(())
}

fn main() {
    if let Err(error) = run() {
        eprintln!("Violet: {error}");
        std::process::exit(1);
    }
}
