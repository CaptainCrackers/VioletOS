use crate::{
    client::{Client, Event},
    secure, Result,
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
    validate_app(name, title, data, hello)?;
    let request = secure::hex(&secure::random::<16>());
    client.send(&json!({"t":"install","name":name,"title":title,"request":request,"size":data.len(),"bytes":data.len(),"sha256":secure::hex(&secure::sha256(&[data])),"encoding":"none"}))?;
    let started = Instant::now();
    for (index, chunk) in data.chunks(14 * 1024).enumerate() {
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
