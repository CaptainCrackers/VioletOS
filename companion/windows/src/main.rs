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
    println!("Violet Agent for Windows — development CLI\n\n  pair [--relay URL]         Show a QR for the phone to scan\n  pair-code                  Read the phone's invitation from standard input\n  status                     Show the saved phone\n  serve --codex              Enable typed chat via signed-in Codex (cloud)\n  serve --echo-test          Test typed chat locally\n  apps                       List installed phone apps\n  install NAME TITLE FILE    Install a compatible packaged Violet app\n  unpair                     Send unpair to the connected phone\n  forget                     Remove local pairing (unpair the phone separately)\n\nOptional: --profile DIRECTORY before the command.");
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
    let root = if args.first().map(String::as_str) == Some("--profile") {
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
            println!("Paired successfully. Run serve --codex for typed chat.");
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
            let provider = match &args[1..] {
                [flag] if flag == "--codex" => {
                    let workspace = store.root().join("assistant-workspace");
                    std::fs::create_dir_all(&workspace)?;
                    Provider::Codex { workspace }
                }
                [flag] if flag == "--echo-test" => Provider::EchoTest,
                _ => return Err("Choose serve --codex or serve --echo-test.".into()),
            };
            let phone = profile.peer.as_ref().ok_or("Pair a phone first")?;
            let client = Client::connect(profile.identity(), phone);
            return service::serve(client, &mut profile, &store, provider);
        }
        "apps" => {
            let (mut client, _) = connect(&mut profile, &store)?;
            client.send(&json!({"t":"apps"}))?;
            let deadline = Instant::now() + Duration::from_secs(30);
            while Instant::now() < deadline {
                if let Event::Json(packet) = client.poll(Duration::from_millis(200))? {
                    if packet["t"] == "apps" {
                        println!("{}", serde_json::to_string_pretty(&packet)?);
                        return Ok(());
                    }
                }
            }
            return Err("No app inventory received".into());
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
                    profile.peer = None;
                    profile.chat = Default::default();
                    store.save(&profile)?;
                    println!("Disconnected after unpair request. Local pairing removed. Check the phone shows no pairing.");
                    return Ok(());
                }
            }
            return Err("The phone did not disconnect after the unpair request. Check the phone and use forget if it has unpaired.".into());
        }
        "forget" => {
            profile.peer = None;
            profile.chat = Default::default();
            store.save(&profile)?;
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
