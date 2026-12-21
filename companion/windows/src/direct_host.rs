//! Desktop side of the authenticated UDP path. The fiber-free polling loop is
//! driven by Client alongside the relay; framing/retransmission are shared with
//! the handset's Direct transport. DNS lookup is the only asynchronous setup.
use crate::{direct, secure, Result};
use direct::{Transport, ACK, DATA, PING, PROBE, PROBE_ACK};
use ring::hmac;
use std::collections::VecDeque;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, ToSocketAddrs, UdpSocket};
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant};

const GATHER: Duration = Duration::from_millis(1500);
const PUNCH: Duration = Duration::from_secs(12);
const PROBE_EVERY: Duration = Duration::from_millis(200);
const PING_EVERY: Duration = Duration::from_millis(1500);
const SILENT: Duration = Duration::from_secs(8);
const MAX_CANDIDATES: usize = 8;
// The encrypted session accepts at most 64 preceding counters. Keep enough
// room for relay traffic as a path opens or falls back.
const MAX_RECORDS: usize = 48;
const MAX_RECORD_BYTES: usize = 1 << 20;

#[derive(Default)]
pub(crate) struct Update {
    pub candidates: Option<Vec<String>>,
    pub records: Vec<Vec<u8>>,
}

struct StunProbe {
    address: SocketAddrV4,
    id: [u8; 12],
    answered: bool,
}

pub(crate) struct DirectHost {
    key: [u8; 32],
    auth: hmac::Key,
    socket: UdpSocket,
    transport: Transport,
    peers: Vec<SocketAddrV4>,
    candidates: Vec<SocketAddrV4>,
    discovery: Option<Receiver<Vec<SocketAddrV4>>>,
    stun: Vec<StunProbe>,
    gather_until: Instant,
    punch_until: Option<Instant>,
    probes: VecDeque<(u32, Instant)>,
    last_probe: Instant,
    last_heard: Instant,
    last_send: Instant,
    path: Option<SocketAddrV4>,
    allow_loopback: bool,
}

fn acceptable(address: SocketAddrV4, allow_loopback: bool) -> bool {
    let ip = address.ip();
    address.port() != 0
        && !ip.is_unspecified()
        && !ip.is_multicast()
        && !ip.is_broadcast()
        && (!ip.is_loopback() || allow_loopback)
}

pub(crate) fn peer_candidates(
    values: &serde_json::Value,
    allow_loopback: bool,
) -> Vec<SocketAddrV4> {
    let mut candidates = Vec::new();
    if let Some(values) = values.as_array() {
        for value in values.iter().take(MAX_CANDIDATES) {
            if let Some(address) = value
                .as_str()
                .filter(|value| value.len() <= 32)
                .and_then(|value| value.parse::<SocketAddrV4>().ok())
            {
                if acceptable(address, allow_loopback) && !candidates.contains(&address) {
                    candidates.push(address);
                }
            }
        }
    }
    candidates
}

fn local_route(destination: SocketAddrV4) -> Option<Ipv4Addr> {
    // UDP connect determines the outgoing interface without sending a packet.
    let route = UdpSocket::bind("0.0.0.0:0").ok()?;
    route.connect(destination).ok()?;
    match route.local_addr().ok()? {
        SocketAddr::V4(address) => Some(*address.ip()),
        _ => None,
    }
}

impl DirectHost {
    pub fn new(
        key: [u8; 32],
        peers: Vec<SocketAddrV4>,
        allow_loopback: bool,
        stun_servers: Vec<String>,
    ) -> Result<Self> {
        if peers.is_empty() {
            return Err("No usable direct candidates".into());
        }
        let socket = UdpSocket::bind("0.0.0.0:0")?;
        socket.set_nonblocking(true)?;
        let port = socket.local_addr()?.port();
        let mut candidates = Vec::new();
        for ip in peers.iter().filter_map(|peer| local_route(*peer)) {
            let candidate = SocketAddrV4::new(ip, port);
            if acceptable(candidate, allow_loopback) && !candidates.contains(&candidate) {
                candidates.push(candidate);
            }
        }
        let discovery =
            if stun_servers.is_empty() || peers.iter().all(|peer| peer.ip().is_loopback()) {
                None
            } else {
                let (tx, rx) = mpsc::channel();
                std::thread::spawn(move || {
                    let addresses = stun_servers
                        .iter()
                        .filter_map(|server| server.to_socket_addrs().ok())
                        .flatten()
                        .filter_map(|address| match address {
                            SocketAddr::V4(address) => Some(address),
                            _ => None,
                        })
                        .take(MAX_CANDIDATES)
                        .collect();
                    let _ = tx.send(addresses);
                });
                Some(rx)
            };
        let now = Instant::now();
        Ok(Self {
            key,
            auth: hmac::Key::new(hmac::HMAC_SHA256, &key),
            socket,
            transport: Transport::new(&key),
            peers,
            candidates,
            discovery,
            stun: Vec::new(),
            gather_until: now + GATHER,
            punch_until: None,
            probes: VecDeque::new(),
            last_probe: now - PROBE_EVERY,
            last_heard: now,
            last_send: now,
            path: None,
            allow_loopback,
        })
    }

    pub fn matches(&self, key: &[u8; 32]) -> bool {
        &self.key == key
    }
    pub fn ready(&self) -> bool {
        self.path.is_some()
    }
    pub fn queued(&self) -> usize {
        self.transport.pending_records()
    }
    pub fn accepts(&self, bytes: usize) -> bool {
        self.ready() && self.queued() < MAX_RECORDS && bytes <= MAX_RECORD_BYTES
    }
    pub fn queue(&mut self, record: Vec<u8>) {
        self.transport.queue(record);
    }
    pub fn unsent(&mut self) -> Vec<Vec<u8>> {
        self.transport.unsent()
    }

    pub fn poll(&mut self) -> Result<Update> {
        let mut update = Update::default();
        let now = Instant::now();
        if let Some(discovery) = &self.discovery {
            match discovery.try_recv() {
                Ok(addresses) => {
                    self.discovery = None;
                    for address in addresses {
                        let id = secure::random::<12>();
                        if self
                            .socket
                            .send_to(&direct::stun_request(&id), address)
                            .is_ok()
                        {
                            self.stun.push(StunProbe {
                                address,
                                id,
                                answered: false,
                            });
                        }
                    }
                }
                Err(mpsc::TryRecvError::Disconnected) => self.discovery = None,
                Err(mpsc::TryRecvError::Empty) => {}
            }
        }
        // The receive budget stops a burst of datagrams monopolising the UI/relay loop.
        let mut buffer = [0; 2048];
        for _ in 0..128 {
            let (len, from) = match self.socket.recv_from(&mut buffer) {
                Ok((len, SocketAddr::V4(address))) => (len, address),
                Ok(_) => continue,
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::ConnectionReset
                    ) =>
                {
                    break
                }
                Err(error) => return Err(error.into()),
            };
            let bytes = &buffer[..len];
            if now < self.gather_until && self.punch_until.is_none() {
                if let Some(probe) = self
                    .stun
                    .iter_mut()
                    .find(|probe| probe.address == from && !probe.answered)
                {
                    if let Some(mapped) = direct::stun_mapped(bytes, &probe.id) {
                        probe.answered = true;
                        if acceptable(mapped, self.allow_loopback)
                            && !self.candidates.contains(&mapped)
                        {
                            self.candidates.push(mapped);
                        }
                        continue;
                    }
                }
            }
            let Some(packet) = direct::parse(&self.auth, bytes) else {
                continue;
            };
            if !acceptable(from, self.allow_loopback) {
                continue;
            }
            match packet.kind {
                PROBE if packet.payload.is_empty() => {
                    let _ = self.socket.send_to(
                        &direct::packet(&self.auth, PROBE_ACK, packet.seq, 0, 0, &[]),
                        from,
                    );
                }
                PROBE_ACK if !self.ready() && packet.payload.is_empty() => {
                    if let Some((_, sent)) = self.probes.iter().find(|(id, _)| *id == packet.seq) {
                        self.transport.rtt = sent.elapsed();
                        self.transport.rto = (self.transport.rtt * 3)
                            .clamp(Duration::from_millis(50), Duration::from_secs(1));
                        self.path = Some(from);
                        self.last_heard = now;
                    }
                }
                DATA | ACK | PING => {
                    if packet.kind == DATA {
                        if self.transport.oversized_fragment(&packet) || packet.flags & !1 != 0 {
                            return Err("Invalid direct fragment".into());
                        }
                        if !self.ready() {
                            self.path = Some(from);
                        }
                    } else if !packet.payload.is_empty() || packet.flags != 0 {
                        continue;
                    }
                    if self.ready() {
                        self.path = Some(from);
                        self.last_heard = now;
                        update.records.extend(self.transport.receive(&packet));
                    }
                }
                _ => {}
            }
        }
        if self.punch_until.is_none()
            && (now >= self.gather_until
                || self.discovery.is_none() && self.stun.iter().all(|probe| probe.answered))
        {
            self.discovery = None;
            if self.candidates.is_empty() {
                return Err("No local or mapped UDP candidate".into());
            }
            update.candidates = Some(
                self.candidates
                    .iter()
                    .take(MAX_CANDIDATES)
                    .map(ToString::to_string)
                    .collect(),
            );
            self.punch_until = Some(now + PUNCH);
        }
        if let Some(to) = self.path {
            if now.duration_since(self.last_heard) >= SILENT {
                return Err("Direct path went silent".into());
            }
            for datagram in self.transport.outgoing(now) {
                if self.socket.send_to(&datagram, to).is_ok() {
                    self.last_send = now;
                }
            }
            if now.duration_since(self.last_send) >= PING_EVERY {
                let _ = self.socket.send_to(&self.transport.ping(), to);
                self.last_send = now;
            }
        } else if let Some(until) = self.punch_until {
            if now >= until {
                return Err("Direct UDP probes were not answered".into());
            }
            if now.duration_since(self.last_probe) >= PROBE_EVERY {
                let nonce = u32::from_be_bytes(secure::random::<4>());
                self.probes.push_back((nonce, now));
                if self.probes.len() > 64 {
                    self.probes.pop_front();
                }
                let packet = direct::packet(&self.auth, PROBE, nonce, 0, 0, &[]);
                for peer in &self.peers {
                    let _ = self.socket.send_to(&packet, peer);
                }
                self.last_probe = now;
            }
        }
        Ok(update)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unroutable_and_duplicate_candidates() {
        let values = serde_json::json!([
            "0.0.0.0:123",
            "127.0.0.1:123",
            "224.0.0.1:123",
            "192.168.1.2:0",
            "192.168.1.2:123",
            "192.168.1.2:123"
        ]);
        assert_eq!(
            peer_candidates(&values, false),
            vec!["192.168.1.2:123".parse().unwrap()]
        );
        assert_eq!(peer_candidates(&values, true).len(), 2);
    }

    #[test]
    fn authenticates_fragments_and_preserves_unacknowledged_records() {
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        socket.set_nonblocking(true).unwrap();
        let SocketAddr::V4(address) = socket.local_addr().unwrap() else {
            panic!()
        };
        let key = [11; 32];
        let mut host = DirectHost::new(key, vec![address], true, Vec::new()).unwrap();
        let candidates = host.poll().unwrap().candidates.unwrap();
        let host_addr: SocketAddrV4 = candidates[0].parse().unwrap();
        let auth = hmac::Key::new(hmac::HMAC_SHA256, &key);
        let wrong = hmac::Key::new(hmac::HMAC_SHA256, &[7; 32]);
        socket
            .send_to(&direct::packet(&wrong, DATA, 1, 1, 1, b"wrong"), host_addr)
            .unwrap();
        assert!(host.poll().unwrap().records.is_empty());
        assert!(!host.ready());
        let mut phone = Transport::new(&key);
        let large = vec![0x42; 7000];
        let response = vec![0x18; 3500];
        let mut received = Vec::new();
        let mut answered = Vec::new();
        let start = Instant::now();
        let mut transmitted = false;
        let mut buffer = [0u8; 2048];
        while start.elapsed() < Duration::from_secs(4) {
            if host.ready() && !transmitted {
                transmitted = true;
                host.queue(large.clone());
                phone.queue(response.clone());
            }
            let update = host.poll().unwrap();
            answered.extend(update.records);
            while let Ok((len, from)) = socket.recv_from(&mut buffer) {
                let packet = direct::parse(&auth, &buffer[..len]).unwrap();
                if packet.kind == PROBE {
                    socket
                        .send_to(
                            &direct::packet(&auth, PROBE_ACK, packet.seq, 0, 0, &[]),
                            from,
                        )
                        .unwrap();
                } else {
                    received.extend(phone.receive(&packet));
                }
            }
            for datagram in phone.outgoing(Instant::now()) {
                socket.send_to(&datagram, host_addr).unwrap();
            }
            if received.len() == 1 && answered.len() == 1 && host.queued() == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(host.ready());
        assert_eq!(received, vec![large]);
        assert_eq!(answered, vec![response]);
        assert_eq!(host.queued(), 0);
        host.queue(vec![0xAB; 2048]);
        assert_eq!(host.unsent(), vec![vec![0xAB; 2048]]);
    }
}
