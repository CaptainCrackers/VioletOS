use crate::{
    client::{Client, Event},
    runtime_package, secure, Result,
};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

pub fn validate_app(name: &str, title: &str, data: &[u8], hello: &Value) -> Result<()> {
    if !(1..=12).contains(&name.len())
        || !name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"_-".contains(&b))
        || ["agent", "python"].contains(&name)
    {
        return Err("App name must be 1â€“12 lowercase letters, digits, underscores or hyphens; agent and python are reserved.".into());
    }
    if title.trim().is_empty() || title.len() > 80 || title.chars().any(char::is_control) {
        return Err("Invalid app title.".into());
    }
    if data.is_empty() || data.len() > 8 << 20 {
        return Err("App must be between 1 byte and 8 MiB.".into());
    }
    if data.starts_with(b"#!/bin/python3\n") {
        if hello["python"] != true {
            return Err("The phone does not report Python support. Install the official Python package first.".into());
        }
    } else {
        if data.len() < 20 || !data.starts_with(b"\x7fELF") || data[5] != 1 {
            return Err("Expected a little-endian ARM ELF or a Violet Python script.".into());
        }
        let machine = u16::from_le_bytes([data[18], data[19]]);
        match (hello["arch"].as_str(), data[4], machine) {
            (Some("aarch64"), 2, 183) | (Some("aarch32"), 1, 40) => {}
            _ => {
                return Err(
                    "ELF architecture does not match the handset's reported architecture.".into(),
                )
            }
        }
    }
    Ok(())
}

pub fn install(
    client: &mut Client,
    hello: &Value,
    name: &str,
    title: &str,
    data: &[u8],
) -> Result<Value> {
    install_controlled(client, hello, name, title, data, &AtomicBool::new(false))
}

pub fn install_controlled(
    client: &mut Client,
    hello: &Value,
    name: &str,
    title: &str,
    data: &[u8],
    cancel: &AtomicBool,
) -> Result<Value> {
    // Validate the app before making any changes to the handset. A Python app
    // can be staged once the runtime has been installed, even if it needs a reboot.
    let python = data.starts_with(b"#!/bin/python3\n");
    let mut validated = hello.clone();
    if python {
        validated["python"] = json!(true);
    }
    validate_app(name, title, data, &validated)?;
    let runtime = if python
        && (hello["python"] != true || (needs_network(data) && hello["python_https"] != true))
    {
        Some(install_python(client, hello, cancel)?)
    } else {
        None
    };
    let mut receipt = transfer(client, name, title, data, cancel)?;
    if runtime.as_ref().is_some_and(|r| r["restart"] == true) {
        receipt["restart"] = json!(true);
    }
    Ok(receipt)
}

fn needs_network(data: &[u8]) -> bool {
    if data.len() < 6 || !data.ends_with(b"VMF1") {
        return false;
    }
    let end = data.len() - 6;
    let len = u16::from_le_bytes([data[end], data[end + 1]]) as usize;
    let Some(start) = end.checked_sub(len) else {
        return false;
    };
    let Ok(manifest) = std::str::from_utf8(&data[start..end]) else {
        return false;
    };
    manifest
        .lines()
        .filter_map(|line| line.split_once(':'))
        .any(|(key, values)| key == "caps" && values.split_whitespace().any(|cap| cap == "net"))
}

pub fn install_python(client: &mut Client, hello: &Value, cancel: &AtomicBool) -> Result<Value> {
    let arch = hello["arch"]
        .as_str()
        .ok_or("Phone did not report its architecture")?;
    let data = runtime_package::load(arch)?;
    transfer(client, "python", "Python", &data, cancel)
}

fn transfer(
    client: &mut Client,
    name: &str,
    title: &str,
    data: &[u8],
    cancel: &AtomicBool,
) -> Result<Value> {
    let request = secure::hex(&secure::random::<16>());
    client.send(&json!({"t":"install","name":name,"title":title,"request":request,"size":data.len(),"bytes":data.len(),"sha256":secure::hex(&secure::sha256(&[data])),"encoding":"none"}))?;
    let started = Instant::now();
    let mut next_relay_chunk = started;
    for (index, chunk) in data.chunks(14 * 1024).enumerate() {
        // A relay can accept TCP bytes far faster than a guest can drain its
        // small socket ring. Pace the unacknowledged relay path; authenticated
        // direct UDP already has its own bounded window and acknowledgements.
        while !client.direct_ready() && Instant::now() < next_relay_chunk {
            let wait = next_relay_chunk
                .saturating_duration_since(Instant::now())
                .min(Duration::from_millis(100));
            if let Some(receipt) = poll_install(client, started, cancel, name, &request, wait)? {
                return Ok(receipt);
            }
        }
        while client.queued() >= 8 {
            if let Some(receipt) = poll_install(
                client,
                started,
                cancel,
                name,
                &request,
                Duration::from_millis(100),
            )? {
                return Ok(receipt);
            }
        }
        if let Some(receipt) =
            poll_install(client, started, cancel, name, &request, Duration::ZERO)?
        {
            return Ok(receipt);
        }
        let mut record = vec![0x30];
        record.extend_from_slice(&((index * 14 * 1024) as u32).to_le_bytes());
        record.extend_from_slice(chunk);
        client.send_record(&record)?;
        if !client.direct_ready() {
            next_relay_chunk =
                Instant::now() + Duration::from_secs_f64(chunk.len() as f64 / (256.0 * 1024.0));
        }
    }
    client.send(&json!({"t":"install_end"}))?;
    loop {
        if let Some(receipt) = poll_install(
            client,
            started,
            cancel,
            name,
            &request,
            Duration::from_millis(200),
        )? {
            return Ok(receipt);
        }
    }
}

fn poll_install(
    client: &mut Client,
    started: Instant,
    cancel: &AtomicBool,
    name: &str,
    request: &str,
    timeout: Duration,
) -> Result<Option<Value>> {
    if cancel.load(Ordering::Relaxed) || started.elapsed() >= Duration::from_secs(600) {
        return Err(
            "Install cancelled or timed out. Recheck installed apps before retrying.".into(),
        );
    }
    let event = client.poll(timeout)?;
    if !client.ready() || matches!(event, Event::Disconnected) {
        return Err("Phone disconnected during installation; outcome is uncertain. Recheck installed apps before retrying.".into());
    }
    if let Event::Json(packet) = event {
        if packet["t"] == "installed" && packet["request"] == request && packet["name"] == name {
            if packet["ok"] == true {
                return Ok(Some(packet));
            }
            return Err(format!(
                "Phone refused installation: {}",
                packet["error"].as_str().unwrap_or("unknown error")
            )
            .into());
        }
    }
    Ok(None)
}

/// Retrieve the inventory through the same authenticated session used for app transfers.
pub fn inventory(client: &mut Client, cancel: &AtomicBool) -> Result<Value> {
    client.send(&json!({"t":"apps"}))?;
    wait_app_reply(client, cancel, Duration::from_secs(30), |packet| {
        packet["t"] == "apps"
    })
}

#[derive(Clone, Copy)]
pub enum AppAction {
    Open,
    Uninstall,
}

pub fn app_action(
    client: &mut Client,
    action: AppAction,
    name: &str,
    cancel: &AtomicBool,
) -> Result<()> {
    if !(1..=23).contains(&name.len())
        || !name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"_-".contains(&b))
    {
        return Err("Invalid app name".into());
    }
    if matches!(action, AppAction::Uninstall) && name == "agent" {
        return Err("The built-in Agent cannot be uninstalled".into());
    }
    if matches!(action, AppAction::Open) && name == "agent" {
        let request = u32::from_le_bytes(secure::random::<4>());
        client.send(&json!({"t":"phone","id":request,"action":"open_app","args":{"app":name}}))?;
        let packet = wait_app_reply(client, cancel, Duration::from_secs(20), |packet| {
            packet["t"] == "phone_result" && packet["id"] == request
        })?;
        if packet["result"]["status"] != "opened" {
            return Err(format!(
                "Phone could not open Agent: {}",
                packet["result"]["reason"]
                    .as_str()
                    .unwrap_or("unknown error")
            )
            .into());
        }
        return Ok(());
    }
    let (command, receipt) = match action {
        AppAction::Open => ("open", "opened"),
        AppAction::Uninstall => ("uninstall", "uninstalled"),
    };
    client.send(&json!({"t":command,"name":name}))?;
    let packet = wait_app_reply(client, cancel, Duration::from_secs(30), |packet| {
        packet["t"] == receipt && packet["name"] == name
    })?;
    if packet["ok"] != true {
        return Err(format!(
            "Phone could not {command} {name}: {}",
            packet["error"].as_str().unwrap_or("unknown error")
        )
        .into());
    }
    Ok(())
}

fn wait_app_reply(
    client: &mut Client,
    cancel: &AtomicBool,
    timeout: Duration,
    matches_reply: impl Fn(&Value) -> bool,
) -> Result<Value> {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline && !cancel.load(Ordering::Relaxed) {
        let event = client.poll(Duration::from_millis(100))?;
        if !client.ready() || matches!(event, Event::Disconnected) {
            return Err("Phone disconnected before confirming the app operation. Refresh installed apps before retrying.".into());
        }
        if let Event::Json(packet) = event {
            if matches_reply(&packet) {
                return Ok(packet);
            }
        }
    }
    Err("App operation timed out or was cancelled. Refresh installed apps before retrying.".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn network_manifest_requires_https_runtime() {
        let source = b"#!/bin/python3\nprint('hello')\n";
        assert!(!needs_network(source));
        let manifest = b"caps: net audio-out\n";
        let mut program = source.to_vec();
        program.extend_from_slice(manifest);
        program.extend_from_slice(&(manifest.len() as u16).to_le_bytes());
        program.extend_from_slice(b"VMF1");
        assert!(needs_network(&program));
        let length_field = program.len() - 6;
        program[length_field] = 0xff;
        assert!(!needs_network(&program));
    }

    #[test]
    fn validates_program_against_handset() {
        let hello = json!({"arch":"aarch64","python":true});
        assert!(validate_app("hello", "Hello", b"#!/bin/python3\nprint('hello')", &hello).is_ok());
        assert!(validate_app(
            "../hello",
            "Hello",
            b"#!/bin/python3\nprint('hello')",
            &hello
        )
        .is_err());
        assert!(validate_app(
            "hello",
            "Hello",
            b"#!/bin/python3\nprint('hello')",
            &json!({"python":false})
        )
        .is_err());
        let mut elf = vec![0; 64];
        elf[..4].copy_from_slice(b"\x7fELF");
        elf[4] = 2;
        elf[5] = 1;
        elf[18] = 183;
        assert!(validate_app("hello", "Hello", &elf, &hello).is_ok());
        assert!(validate_app("hello", "Hello", &elf, &json!({"arch":"aarch32"})).is_err());
    }
}
