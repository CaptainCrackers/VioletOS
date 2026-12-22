use crate::{
    bundle,
    client::{Client, Event},
    runtime_package, secure, Result,
};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

#[derive(Clone, Copy)]
struct Requirements {
    python: bool,
    https: bool,
}

fn manifest_needs_network(manifest: &str) -> bool {
    manifest
        .lines()
        .filter_map(|line| line.split_once(':'))
        .any(|(key, values)| key == "caps" && values.split_whitespace().any(|cap| cap == "net"))
}

fn program_requirements(data: &[u8], hello: &Value) -> Result<Requirements> {
    let (program, https) = if bundle::is_bundle(data) {
        let meta = bundle::parse_metadata(data)?;
        let mut names = std::collections::HashSet::new();
        if meta.files.iter().any(|file| !names.insert(&file.path)) {
            return Err("Violet app bundle contains duplicate paths".into());
        }
        if meta.header.total_size as usize != data.len() {
            return Err("Violet app bundle length mismatch".into());
        }
        if meta.header.chunked() {
            let start = meta
                .header
                .payload_start()
                .ok_or("Invalid bundle payload")? as usize;
            for (index, chunk) in data[start..].chunks(1 << bundle::CHUNK_SHIFT).enumerate() {
                if !bundle::check_chunk(&meta.header, data, index as u32, chunk) {
                    return Err("Violet app bundle failed a payload checksum".into());
                }
            }
        }
        let entry = meta
            .files
            .iter()
            .find(|file| file.path == meta.entrypoint)
            .ok_or("Bundle entrypoint missing")?;
        if entry.flags == bundle::FLAG_SYMLINK || entry.mode & 0o111 == 0 || entry.len == 0 {
            return Err("Violet bundle entrypoint must be an executable file".into());
        }
        let program = data
            .get(entry.offset as usize..(entry.offset as usize + entry.len as usize))
            .ok_or("Bundle entrypoint outside archive")?;
        (program, manifest_needs_network(&meta.manifest))
    } else {
        (data, needs_network(data))
    };
    if program.starts_with(b"#!/bin/python3\n") {
        return Ok(Requirements {
            python: true,
            https,
        });
    }
    if program.len() < 20 || !program.starts_with(b"\x7fELF") || program[5] != 1 {
        return Err(
            "Expected a little-endian ARM ELF, Violet Python script or VBDL1 app bundle".into(),
        );
    }
    let machine = u16::from_le_bytes([program[18], program[19]]);
    match (hello["arch"].as_str(), program[4], machine) {
        (Some("aarch64"), 2, 183) | (Some("aarch32"), 1, 40) => {}
        _ => {
            return Err(
                "ELF architecture does not match the handset's reported architecture".into(),
            )
        }
    }
    Ok(Requirements {
        python: false,
        https: false,
    })
}

fn inspect_app(name: &str, title: &str, data: &[u8], hello: &Value) -> Result<Requirements> {
    if !(1..=12).contains(&name.len())
        || !name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"_-".contains(&b))
        || ["agent", "python"].contains(&name)
    {
        return Err("App name must be 1–12 lowercase letters, digits, underscores or hyphens; agent and python are reserved.".into());
    }
    if title.trim().is_empty() || title.len() > 80 || title.chars().any(char::is_control) {
        return Err("Invalid app title.".into());
    }
    if data.is_empty() || data.len() > 8 << 20 {
        return Err("App must be between 1 byte and 8 MiB.".into());
    }
    program_requirements(data, hello)
}

pub fn validate_app(name: &str, title: &str, data: &[u8], hello: &Value) -> Result<()> {
    let requirements = inspect_app(name, title, data, hello)?;
    if requirements.python && hello["python"] != true {
        return Err(
            "The phone does not report Python support. Install the official Python package first."
                .into(),
        );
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
    let requirements = inspect_app(name, title, data, hello)?;
    let runtime = if requirements.python
        && (hello["python"] != true || (requirements.https && hello["python_https"] != true))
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
    manifest_needs_network(manifest)
}

pub fn install_python(client: &mut Client, hello: &Value, cancel: &AtomicBool) -> Result<Value> {
    let arch = hello["arch"]
        .as_str()
        .ok_or("Phone did not report its architecture")?;
    let data = runtime_package::load(arch)?;
    transfer(client, "python", "Python", &data, cancel)
}

const TRANSFER_TIMEOUT: Duration = Duration::from_secs(600);
const CHUNK: usize = 14 * 1024;

struct Transfer<'a> {
    name: String,
    request: String,
    data: std::borrow::Cow<'a, [u8]>,
    offset: usize,
    started: Instant,
    next_relay_chunk: Instant,
    sent_end: bool,
}
impl<'a> Transfer<'a> {
    fn start(
        client: &mut Client,
        name: &str,
        title: &str,
        data: std::borrow::Cow<'a, [u8]>,
    ) -> Result<Self> {
        let request = secure::hex(&secure::random::<16>());
        client.send(&json!({"t":"install","name":name,"title":title,"request":request,"size":data.len(),"bytes":data.len(),"sha256":secure::hex(&secure::sha256(&[&data])),"encoding":"none"}))?;
        let started = Instant::now();
        Ok(Self {
            name: name.into(),
            request,
            data,
            offset: 0,
            started,
            next_relay_chunk: started,
            sent_end: false,
        })
    }

    /// Make bounded progress without consuming any inbound events. Direct
    /// transport already controls its window; pace the unacknowledged relay.
    fn advance(&mut self, client: &mut Client) -> Result<()> {
        if !client.ready() {
            return Err(
                "Phone disconnected during installation; recheck installed apps before retrying."
                    .into(),
            );
        }
        if self.started.elapsed() >= TRANSFER_TIMEOUT {
            return Err("Install timed out. Recheck installed apps before retrying.".into());
        }
        if self.sent_end {
            return Ok(());
        }
        for _ in 0..4 {
            if client.queued() >= 8
                || (!client.direct_ready() && Instant::now() < self.next_relay_chunk)
            {
                break;
            }
            if self.offset == self.data.len() {
                client.send(&json!({"t":"install_end"}))?;
                self.sent_end = true;
                break;
            }
            let end = (self.offset + CHUNK).min(self.data.len());
            let chunk = &self.data[self.offset..end];
            let mut record = Vec::with_capacity(chunk.len() + 5);
            record.push(0x30);
            record.extend_from_slice(&(self.offset as u32).to_le_bytes());
            record.extend_from_slice(chunk);
            client.send_record(&record)?;
            self.offset = end;
            if !client.direct_ready() {
                self.next_relay_chunk =
                    Instant::now() + Duration::from_secs_f64(chunk.len() as f64 / (256.0 * 1024.0));
                break;
            }
        }
        Ok(())
    }

    fn receipt(&self, packet: &Value) -> Option<Result<Value>> {
        if packet["t"] != "installed"
            || packet["request"] != self.request
            || packet["name"] != self.name
        {
            return None;
        }
        Some(if packet["ok"] == true {
            Ok(packet.clone())
        } else {
            Err(format!(
                "Phone refused installation: {}",
                packet["error"].as_str().unwrap_or("unknown error")
            )
            .into())
        })
    }
}

/// A conversation-driven installation remains in the service event loop.
/// Runtime provisioning and app installation use separate correlated receipts.
pub(crate) struct LiveInstall {
    transfer: Transfer<'static>,
    app: Option<(String, String, Vec<u8>)>,
    restart: bool,
}
impl LiveInstall {
    pub(crate) fn start(
        client: &mut Client,
        hello: &Value,
        name: String,
        title: String,
        data: Vec<u8>,
    ) -> Result<Self> {
        let requirements = inspect_app(&name, &title, &data, hello)?;
        if requirements.python
            && (hello["python"] != true || (requirements.https && hello["python_https"] != true))
        {
            let arch = hello["arch"]
                .as_str()
                .ok_or("Phone did not report its architecture")?;
            let runtime = runtime_package::load(arch)?;
            let transfer = Transfer::start(client, "python", "Python", runtime.into())?;
            Ok(Self {
                transfer,
                app: Some((name, title, data)),
                restart: false,
            })
        } else {
            let transfer = Transfer::start(client, &name, &title, data.into())?;
            Ok(Self {
                transfer,
                app: None,
                restart: false,
            })
        }
    }
    pub(crate) fn advance(&mut self, client: &mut Client) -> Result<()> {
        self.transfer.advance(client)
    }
    pub(crate) fn receipt(&mut self, client: &mut Client, packet: &Value) -> Option<Result<Value>> {
        let mut receipt = match self.transfer.receipt(packet)? {
            Ok(value) => value,
            Err(error) => return Some(Err(error)),
        };
        if let Some((name, title, package)) = self.app.take() {
            self.restart = receipt["restart"] == true;
            match Transfer::start(client, &name, &title, package.into()) {
                Ok(transfer) => {
                    self.transfer = transfer;
                    None
                }
                Err(error) => Some(Err(error)),
            }
        } else {
            if self.restart {
                receipt["restart"] = json!(true);
            }
            Some(Ok(receipt))
        }
    }
}

fn transfer(
    client: &mut Client,
    name: &str,
    title: &str,
    data: &[u8],
    cancel: &AtomicBool,
) -> Result<Value> {
    let mut transfer = Transfer::start(client, name, title, data.into())?;
    loop {
        if cancel.load(Ordering::Relaxed) {
            return Err("Install cancelled. Recheck installed apps before retrying.".into());
        }
        transfer.advance(client)?;
        match client.poll(Duration::from_millis(if transfer.sent_end { 100 } else { 15 }))? {
            Event::Disconnected => return Err("Phone disconnected during installation; outcome is uncertain. Recheck installed apps before retrying.".into()),
            Event::Json(packet) => { if let Some(receipt) = transfer.receipt(&packet) { return receipt; } }
            _ => {}
        }
    }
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
    fn bundle_validation_checks_entry_architecture_permissions_and_hashes() {
        let code = b"#!/bin/python3\nimport helper\n";
        let mut bundle = bundle::encode_with(
            "main.py",
            "caps: net\n",
            &[("main.py", 0o755, code), ("helper.py", 0o644, b"value = 1")],
            true,
        )
        .unwrap();
        let hello = json!({"arch":"aarch64","python":true});
        let req = inspect_app("sample", "Sample", &bundle, &hello).unwrap();
        assert!(req.python && req.https);
        assert!(validate_app("sample", "Sample", &bundle, &json!({"python":false})).is_err());
        let last = bundle.len() - 1;
        bundle[last] ^= 1;
        assert!(inspect_app("sample", "Sample", &bundle, &hello).is_err());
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
