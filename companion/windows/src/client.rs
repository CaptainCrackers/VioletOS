use crate::direct_host::{peer_candidates, DirectHost};
use crate::profile::Peer;
use crate::{answer_phone, link, secure, Result};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, TryRecvError};
use std::time::{Duration, Instant};

fn record_counter(record: &[u8]) -> Option<u64> {
    if record.first() != Some(&secure::RECORD) || record.len() < 25 {
        return None;
    }
    Some(u64::from_be_bytes(record[1..9].try_into().ok()?))
}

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
    direct: Option<DirectHost>,
    direct_incoming: VecDeque<Vec<u8>>,
    pending_relay: Option<link::Net>,
    loopback_relay: bool,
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
            direct: None,
            direct_incoming: VecDeque::new(),
            pending_relay: None,
            loopback_relay: url::Url::parse(&peer.relay)
                .ok()
                .and_then(|url| url.host_str().map(str::to_owned))
                .is_some_and(|host| matches!(host.as_str(), "127.0.0.1" | "localhost" | "[::1]")),
        }
    }

    pub fn ready(&self) -> bool {
        self.ready
    }

    pub fn queued(&self) -> usize {
        self.room.outgoing.queued() + self.direct.as_ref().map_or(0, DirectHost::queued)
    }

    pub fn direct_ready(&self) -> bool {
        self.direct.as_ref().is_some_and(DirectHost::ready)
    }

    pub fn send(&mut self, packet: &Value) -> Result<()> {
        let mut data = vec![0x10];
        data.extend(serde_json::to_vec(packet)?);
        self.send_record(&data)
    }

    pub fn send_record(&mut self, data: &[u8]) -> Result<()> {
        // During path negotiation or while relay records remain queued, keep
        // ordering on the relay. Bound outstanding direct records for replay-safe fallback.
        if self.direct_ready()
            && (self.room.outgoing.queued() == 0
                || self.direct.as_ref().is_some_and(|path| path.queued() > 0))
        {
            let accepts = self
                .direct
                .as_ref()
                .is_some_and(|path| path.accepts(data.len().saturating_add(25)));
            if accepts {
                let sealed = self
                    .session
                    .as_mut()
                    .ok_or("No authenticated handset session")?
                    .seal(data);
                self.direct.as_mut().unwrap().queue(sealed);
                return Ok(());
            }
            self.fallback_direct(Some("Direct send backlog exceeded the limit"))?;
        }
        self.send_relay_record(data)
    }

    fn send_relay_record(&mut self, data: &[u8]) -> Result<()> {
        let session = self
            .session
            .as_mut()
            .ok_or("No authenticated handset session")?;
        let sealed = session.seal(data);
        self.send_sealed_relay(sealed)
    }

    fn send_relay_json(&mut self, packet: &Value) -> Result<()> {
        let mut data = vec![0x10];
        data.extend(serde_json::to_vec(packet)?);
        self.send_relay_record(&data)
    }

    fn send_sealed_relay(&self, record: Vec<u8>) -> Result<()> {
        self.room
            .outgoing
            .send(record)
            .map_err(|_| "Relay connection closed".into())
    }

    fn fallback_direct(&mut self, reason: Option<&str>) -> Result<()> {
        if let Some(mut path) = self.direct.take() {
            for record in path.unsent() {
                self.send_sealed_relay(record)?;
            }
        }
        if let Some(reason) = reason {
            self.send_relay_json(&json!({"t":"direct","down":reason}))?;
        }
        Ok(())
    }

    fn direct_offer(&mut self, packet: &Value) -> Result<()> {
        if packet["down"].is_string() {
            return self.fallback_direct(None);
        }
        let key = packet["key"]
            .as_str()
            .and_then(secure::unhex)
            .and_then(|bytes| <[u8; 32]>::try_from(bytes).ok());
        let Some(key) = key else {
            return Ok(());
        };
        if self.direct.as_ref().is_some_and(|path| path.matches(&key)) {
            return Ok(());
        }
        self.fallback_direct(None)?;
        let setting = std::env::var("VIOLET_AGENT_STUN").unwrap_or_default();
        if setting.eq_ignore_ascii_case("off") {
            return self.send_relay_json(&json!({"t":"direct","down":"Direct UDP is disabled"}));
        }
        let servers = if setting.is_empty() {
            vec![
                "stun.l.google.com:19302".into(),
                "stun.cloudflare.com:3478".into(),
            ]
        } else {
            setting
                .split(',')
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .take(4)
                .map(str::to_owned)
                .collect()
        };
        match DirectHost::new(
            key,
            peer_candidates(&packet["cands"], self.loopback_relay),
            self.loopback_relay,
            servers,
        ) {
            Ok(path) => self.direct = Some(path),
            Err(_) => {
                self.send_relay_json(&json!({"t":"direct","down":"No usable direct UDP path"}))?
            }
        }
        Ok(())
    }

    fn pump_direct(&mut self) -> Result<()> {
        if self.direct_incoming.len() >= 64 {
            return Ok(());
        }
        let Some(path) = self.direct.as_mut() else {
            return Ok(());
        };
        match path.poll() {
            Ok(update) => {
                if let Some(candidates) = update.candidates {
                    self.send_relay_json(&json!({"t":"direct","cands":candidates}))?;
                }
                self.direct_incoming.extend(update.records);
            }
            Err(_) => self.fallback_direct(Some("Direct UDP failed; using the relay"))?,
        }
        Ok(())
    }

    fn reset_direct(&mut self) {
        self.direct = None;
        self.direct_incoming.clear();
        self.pending_relay = None;
    }

    pub fn poll(&mut self, timeout: Duration) -> Result<Event> {
        if self
            .hello_at
            .is_some_and(|at| at.elapsed() >= Duration::from_secs(5))
            && !self.ready
        {
            self.send_relay_json(&json!({"t":"hello_again"}))?;
            self.hello_at = Some(Instant::now());
        }
        self.pump_direct()?;
        // Keep peer changes and handshakes immediate, and consume completed
        // records in counter order when both paths have received a burst.
        let relay = match self.pending_relay.take() {
            Some(event) => Some(event),
            None => match self.room.incoming.try_recv() {
                Ok(event) => Some(event),
                Err(TryRecvError::Disconnected) => return Err("Relay thread stopped".into()),
                Err(TryRecvError::Empty) => None,
            },
        };
        if let Some(event) = relay {
            if let (link::Net::Message(relay_record), Some(direct_record)) =
                (&event, self.direct_incoming.front())
            {
                if let (Some(relay_counter), Some(direct_counter)) =
                    (record_counter(relay_record), record_counter(direct_record))
                {
                    if direct_counter <= relay_counter {
                        self.pending_relay = Some(event);
                        let record = self.direct_incoming.pop_front().unwrap();
                        return self.handle_message(record);
                    }
                }
            }
            return self.handle_link(event);
        }
        if let Some(record) = self.direct_incoming.pop_front() {
            return self.handle_message(record);
        }
        let wait = if self.direct.is_some() {
            timeout.min(Duration::from_millis(15))
        } else {
            timeout
        };
        match self.room.incoming.recv_timeout(wait) {
            Ok(event) => self.handle_link(event),
            Err(RecvTimeoutError::Timeout) => {
                self.pump_direct()?;
                if let Some(record) = self.direct_incoming.pop_front() {
                    self.handle_message(record)
                } else {
                    Ok(Event::Idle)
                }
            }
            Err(RecvTimeoutError::Disconnected) => Err("Relay thread stopped".into()),
        }
    }

    fn handle_link(&mut self, event: link::Net) -> Result<Event> {
        match event {
            link::Net::PeerDown | link::Net::Lost(_) | link::Net::PeerUp => {
                let was_ready = self.ready;
                self.reset_direct();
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
            link::Net::Message(bytes) => self.handle_message(bytes),
        }
    }

    fn handle_message(&mut self, bytes: Vec<u8>) -> Result<Event> {
        if bytes.first() == Some(&secure::HELLO) {
            if let Some((reply, session)) =
                answer_phone(&self.identity, &self.phone, &self.room_id, None, &bytes)
            {
                self.send_sealed_relay(reply)?;
                let was_ready = self.ready;
                self.reset_direct();
                self.session = Some(session);
                self.ready = false;
                self.hello_at = Some(Instant::now());
                if was_ready {
                    return Ok(Event::Disconnected);
                }
            }
            return Ok(Event::Idle);
        }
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
        if self.ready && packet["t"] == "direct" {
            self.direct_offer(&packet)?;
            return Ok(Event::Idle);
        }
        Ok(if self.ready {
            Event::Json(packet)
        } else {
            Event::Idle
        })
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
