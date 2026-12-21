use crate::profile::Peer;
use crate::{answer_phone, link, secure, Result};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

pub struct Room {
    pub outgoing: link::Outbox,
    pub incoming: Receiver<link::Net>,
}

impl Room {
    pub fn open(relay: &str, room: [u8; 16], role: &'static str) -> Self {
        let (tx, incoming) = mpsc::channel();
        Self {
            outgoing: link::spawn(relay.into(), room, role, tx),
            incoming,
        }
    }
}

#[derive(Debug)]
pub enum Event {
    Disconnected,
    Json(Value),
    Audio(Vec<u8>),
    AppImage(Vec<u8>),
    Idle,
}

pub struct Client {
    room: Room,
    room_id: [u8; 16],
    identity: secure::Identity,
    phone: [u8; 32],
    session: Option<secure::Session>,
    hello_at: Option<Instant>,
    ready: bool,
}

impl Client {
    pub fn connect(identity: secure::Identity, peer: &Peer) -> Self {
        let room_id = secure::session_room(&peer.key, &identity.public());
        Self {
            room: Room::open(&peer.relay, room_id, "mac"),
            room_id,
            identity,
            phone: peer.key,
            session: None,
            hello_at: None,
            ready: false,
        }
    }

    pub fn ready(&self) -> bool {
        self.ready
    }

    pub fn queued(&self) -> usize {
        self.room.outgoing.queued()
    }

    pub fn send(&mut self, packet: &Value) -> Result<()> {
        let mut data = vec![0x10];
        data.extend(serde_json::to_vec(packet)?);
        self.send_record(&data)
    }

    pub fn send_record(&mut self, data: &[u8]) -> Result<()> {
        let session = self
            .session
            .as_mut()
            .ok_or("No authenticated handset session")?;
        self.room
            .outgoing
            .send(session.seal(data))
            .map_err(|_| "Relay connection closed".into())
    }

    pub fn poll(&mut self, timeout: Duration) -> Result<Event> {
        if self
            .hello_at
            .is_some_and(|at| at.elapsed() >= Duration::from_secs(5))
            && !self.ready
        {
            self.send(&json!({"t":"hello_again"}))?;
            self.hello_at = Some(Instant::now());
        }
        let event = match self.room.incoming.recv_timeout(timeout) {
            Ok(event) => event,
            Err(RecvTimeoutError::Timeout) => return Ok(Event::Idle),
            Err(RecvTimeoutError::Disconnected) => return Err("Relay thread stopped".into()),
        };
        match event {
            link::Net::PeerDown | link::Net::Lost(_) | link::Net::PeerUp => {
                let was_ready = self.ready;
                self.session = None;
                self.ready = false;
                self.hello_at = None;
                Ok(if was_ready {
                    Event::Disconnected
                } else {
                    Event::Idle
                })
            }
            link::Net::Connected => Ok(Event::Idle),
            link::Net::Message(bytes) if bytes.first() == Some(&secure::HELLO) => {
                if let Some((reply, session)) =
                    answer_phone(&self.identity, &self.phone, &self.room_id, None, &bytes)
                {
                    self.room
                        .outgoing
                        .send(reply)
                        .map_err(|_| "Relay connection closed")?;
                    let was_ready = self.ready;
                    self.session = Some(session);
                    self.ready = false;
                    self.hello_at = Some(Instant::now());
                    if was_ready {
                        return Ok(Event::Disconnected);
                    }
                }
                Ok(Event::Idle)
            }
            link::Net::Message(bytes) => {
                let Some(plain) = self.session.as_mut().and_then(|s| s.open(&bytes)) else {
                    return Ok(Event::Idle);
                };
                if self.ready && matches!(plain.first(), Some(0x20 | 0x22 | 0x23 | 0x25)) {
                    return Ok(Event::Audio(plain));
                }
                if self.ready && plain.first() == Some(&0x40) {
                    return Ok(Event::AppImage(plain));
                }
                let Some(body) = plain.strip_prefix(&[0x10]) else {
                    return Ok(Event::Idle);
                };
                let Ok(packet) = serde_json::from_slice::<Value>(body) else {
                    return Ok(Event::Idle);
                };
                if packet["t"] == "hello" {
                    self.ready = true;
                    self.hello_at = None;
                }
                if self.ready {
                    Ok(Event::Json(packet))
                } else {
                    Ok(Event::Idle)
                }
            }
        }
    }

    pub fn wait_hello(&mut self, timeout: Duration) -> Result<Value> {
        self.wait_hello_controlled(timeout, &AtomicBool::new(false))
    }

    pub fn wait_hello_controlled(
        &mut self,
        timeout: Duration,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if cancel.load(Ordering::Relaxed) {
                return Err("Connection cancelled.".into());
            }
            if let Event::Json(packet) = self.poll(Duration::from_millis(100))? {
                if packet["t"] == "hello" {
                    return Ok(packet);
                }
            }
        }
        Err("Timed out waiting for an authenticated phone hello".into())
    }

    pub fn announce(&mut self, typed_status: bool) -> Result<()> {
        self.announce_with_app_model(typed_status, false)
    }

    pub fn announce_with_app_model(&mut self, typed_status: bool, llm: bool) -> Result<()> {
        self.send(&json!({"t":"hello", "name":"Violet for Windows", "agent_name":"Violet", "typed_status":typed_status, "llm":llm, "shield":false, "locomo":false}))
    }
}
