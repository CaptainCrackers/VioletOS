use crate::{voice::VoiceTransport, Result};
use serde_json::Value;
use std::{
    io::{Read, Write},
    path::PathBuf,
    process::{Child, ChildStdin, Command, Stdio},
    sync::mpsc::{self, Receiver},
    thread::JoinHandle,
};

pub(crate) enum AudioEvent {
    Ready,
    Mic(Vec<u8>),
    Receipt(Value),
    Error(String),
}

pub(crate) struct LocalAudio {
    child: Child,
    input: ChildStdin,
    events: Receiver<AudioEvent>,
    reader: Option<JoinHandle<()>>,
}

impl LocalAudio {
    pub(crate) fn start() -> Result<Self> {
        use std::os::windows::process::CommandExt;
        let root = std::env::current_exe()?
            .ancestors()
            .map(PathBuf::from)
            .find(|path| path.join("pc_audio.py").is_file())
            .ok_or("PC audio script missing")?;
        let python = root.join("target/voice-runtime/Scripts/python.exe");
        if !python.is_file() {
            return Err("Prepare local speech before starting PC voice chat".into());
        }
        let mut child = Command::new(python)
            .arg("-B")
            .arg(root.join("pc_audio.py"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .creation_flags(0x08000000)
            .spawn()?;
        let input = child.stdin.take().ok_or("PC audio input missing")?;
        let mut output = child.stdout.take().ok_or("PC audio output missing")?;
        let (send, events) = mpsc::sync_channel(64);
        let reader = std::thread::spawn(move || loop {
            let mut header = [0; 5];
            if output.read_exact(&mut header).is_err() {
                break;
            }
            let size = u32::from_le_bytes(header[1..].try_into().unwrap()) as usize;
            if size > 96000 {
                break;
            }
            let mut body = vec![0; size];
            if output.read_exact(&mut body).is_err() {
                break;
            }
            let event = match header[0] {
                0 => AudioEvent::Ready,
                1 => AudioEvent::Mic(body),
                2 => match serde_json::from_slice(&body) {
                    Ok(value) => AudioEvent::Receipt(value),
                    Err(_) => break,
                },
                3 => AudioEvent::Error(String::from_utf8_lossy(&body).into_owned()),
                _ => break,
            };
            match send.try_send(event) {
                Ok(()) | Err(mpsc::TrySendError::Full(AudioEvent::Mic(_))) => (),
                Err(_) => break,
            }
        });
        Ok(Self {
            child,
            input,
            events,
            reader: Some(reader),
        })
    }
    pub(crate) fn event(&self) -> Result<Option<AudioEvent>> {
        match self.events.try_recv() {
            Ok(event) => Ok(Some(event)),
            Err(mpsc::TryRecvError::Empty) => Ok(None),
            Err(mpsc::TryRecvError::Disconnected) => Err("Local audio device stopped".into()),
        }
    }
    fn frame(&mut self, kind: u8, bytes: &[u8]) -> Result<()> {
        self.input.write_all(&[kind])?;
        self.input.write_all(&(bytes.len() as u32).to_le_bytes())?;
        self.input.write_all(bytes)?;
        self.input.flush()?;
        Ok(())
    }
}

impl VoiceTransport for LocalAudio {
    fn send(&mut self, message: &Value) -> Result<()> {
        if let Some(control) = message["ctl"]["type"].as_str() {
            self.frame(2, control.as_bytes())?;
        }
        Ok(())
    }
    fn send_record(&mut self, record: &[u8]) -> Result<()> {
        self.frame(1, record)
    }
}

impl Drop for LocalAudio {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}
