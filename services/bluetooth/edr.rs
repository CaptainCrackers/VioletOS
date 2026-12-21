//! A single outgoing BR/EDR audio link. HCI does Secure Simple Pairing,
//! Display owns confirmation (including Just Works), and the existing
//! service seals Classic link keys beside, never in place of, LE bonds.
//! Core Vol 4 Part E §§7.1 and 7.7. All BD_ADDRs are in controller order.
use super::super::classic::source::Source;
use super::*;
use alloc::boxed::Box;

const READ_BUFFER: u16 = 0x1005;
const WRITE_SSP: u16 = 0x0c56;
const INQUIRY_MODE: u16 = 0x0c45;
const CANCEL_INQUIRY: u16 = 0x0402;
const CREATE: u16 = 0x0405;
const CANCEL: u16 = 0x0408;
const KEY: u16 = 0x040b;
const NO_KEY: u16 = 0x040c;
const NO_PIN: u16 = 0x040e;
const AUTH: u16 = 0x0411;
const ENCRYPT: u16 = 0x0413;
const IO: u16 = 0x042b;
const CONFIRM: u16 = 0x042c;
const REFUSE: u16 = 0x042d;
const NO_IO: u16 = 0x0434;

const MASK: u64 = 1 << 2 | 1 << 5 | 7 << 21 | 1 << 46 | 0x3f << 48;
const RETRY_MS: [u64; 3] = [2_000, 5_000, 15_000];

struct Headset {
    addr: Addr,
    name: String,
    key: [u8; 16],
}

struct Connection {
    addr: Addr,
    name: String,
    handle: Option<u16>,
    deadline: u64,
    // Bonded reconnects must authenticate with the saved key. Never
    // silently replace one, even if the other side lost its bond.
    bonded: bool,
    io: Option<u8>,
    confirmed: bool,
    new_key: Option<[u8; 16]>,
    authenticated: bool,
    source: Option<Box<Source>>,
    selected: bool,
    resume_play: bool,
    rx: Vec<u8>,
    need: usize,
}

#[derive(Default)]
pub(super) struct Audio {
    unsupported: Option<&'static str>,
    acl_len: usize,
    scan: Option<u8>,
    scanning: bool,
    scan_until: u64,
    nearby: Vec<(Addr, String)>,
    bonds: Vec<Headset>,
    link: Option<Connection>,
    preferred: Option<Addr>,
    retry: Option<u64>,
    attempts: usize,
}

impl Audio {
    pub(super) fn needed(&self) -> bool {
        self.link.is_some() || self.retry.is_some()
    }
    pub(super) fn bond_count(&self) -> usize {
        self.bonds.len()
    }
    fn bond(&self, addr: Addr) -> Option<&Headset> {
        self.bonds.iter().find(|b| b.addr == addr)
    }
    pub(super) fn handle(&self) -> Option<u16> {
        self.link.as_ref()?.handle
    }
    fn source(&mut self) -> Option<&mut Source> {
        self.link.as_mut()?.source.as_deref_mut()
    }
    pub(super) fn save(&self, s: &mut String) {
        for b in &self.bonds {
            s.push_str("audio ");
            b.addr.text_into(s);
            s.push(' ');
            text::hex_into(s, &b.key);
            s.push_str(if self.preferred == Some(b.addr) { " 1 " } else { " 0 " });
            text::hex_into(s, b.name.as_bytes());
            s.push('\n');
        }
    }
    pub(super) fn load(&mut self, addr: &str, key: Option<[u8; 16]>, preferred: bool, name: &str) {
        let (Some(addr), Some(key)) = (Addr::parse(addr), key) else { return };
        if addr.kind != 0 || self.bonds.len() >= BONDS || self.bond(addr).is_some() {
            return;
        }
        let name = text::unhex(name).and_then(|n| String::from_utf8(n).ok()).unwrap_or_else(|| addr.text());
        self.bonds.push(Headset { addr, name, key });
        if preferred {
            self.preferred = Some(addr);
            self.retry = Some(0);
        }
    }
}

fn named(kind: &str, addr: Addr, name: &str) -> String {
    String::from("audio ") + kind + " " + &addr.text() + " " + &text::hex(name.as_bytes())
}

/// EIR has the same length/type/value fields as LE advertising.
fn eir_name(mut p: &[u8]) -> Option<String> {
    while let Some(&n) = p.first() {
        let n = n as usize;
        if n == 0 || n >= p.len() {
            break;
        }
        if matches!(p[1], 8 | 9) {
            let name: String = core::str::from_utf8(&p[2..=n]).ok()?.chars()
                .filter(|c| !c.is_control()).take(40).collect();
            return (!name.trim().is_empty()).then_some(name);
        }
        p = &p[1 + n..];
    }
    None
}

impl Host {
    pub(super) fn audio_setup(&mut self) {
        self.audio.unsupported = match self.features {
            Some(f) if f[4] & 0x20 == 0 && f[6] & 8 != 0 => None,
            Some(f) if f[4] & 0x20 == 0 => Some("ssp"),
            _ => Some("controller"),
        };
        if self.audio.unsupported.is_none() {
            // The LE-only mask has already been accepted. Extend it only
            // for a controller that actually advertises BR/EDR and SSP.
            self.command(SET_EVENT_MASK, &(EVENT_MASK | MASK).to_le_bytes(), NOBODY);
            self.command(READ_BUFFER, &[], NOBODY);
            self.command(WRITE_SSP, &[1], NOBODY);
            self.command(INQUIRY_MODE, &[2], NOBODY); // Extended Inquiry Result
        } else {
            self.audio.retry = None;
        }
    }
    fn announce(&mut self, what: &str, addr: Addr) {
        let line = String::from("audio ") + what + " " + &addr.text();
        self.notify_audio(line);
    }
    fn notify_audio(&mut self, line: String) {
        for c in 0..CLIENTS {
            if self.system(c) {
                self.line(c, line.clone());
            }
        }
    }
    fn audio_prefer(&mut self, addr: Option<Addr>) {
        self.audio.retry = None;
        self.audio.attempts = 0;
        if self.audio.preferred != addr {
            self.audio.preferred = addr;
            self.dirty = true;
        }
    }
    fn stop_audio_scan(&mut self, cancel: bool) {
        if let Some(c) = self.audio.scan.take() {
            if cancel {
                self.command(CANCEL_INQUIRY, &[], NOBODY);
            }
            self.line(c, String::from("audio scanning off"));
        }
        self.audio.scanning = false;
    }
    pub(super) fn audio_closed(&mut self, c: u8) {
        if self.audio.scan == Some(c) {
            self.stop_audio_scan(true);
        }
    }
    pub(super) fn audio_line(&mut self, c: u8, args: &[&str]) {
        let peer = || args.get(1).and_then(|a| Addr::parse(a)).filter(|a| a.kind == 0);
        match args {
            ["status"] => {
                for i in 0..self.audio.bonds.len() {
                    let b = &self.audio.bonds[i];
                    self.line(c, named("bond", b.addr, &b.name));
                }
                if let Some(link) = &self.audio.link {
                    let state = if self.audio_active() {
                        "active"
                    } else if self.audio_local() {
                        "speaker"
                    } else if link.deadline == u64::MAX {
                        "connected" // remote suspension
                    } else {
                        "connecting"
                    };
                    self.line(c, String::from("audio ") + state + " " + &link.addr.text());
                }
                if self.audio.scanning {
                    self.line(c, String::from("audio scanning on"));
                }
                if let Some(reason) = self.audio.unsupported {
                    self.line(c, String::from("audio unavailable ") + reason);
                }
            }
            ["forget", _] if peer().is_some() => {
                let addr = peer().unwrap();
                if self.audio.preferred == Some(addr) {
                    self.audio_prefer(None);
                }
                if self.audio.link.as_ref().is_some_and(|l| l.addr == addr) {
                    self.end_audio(None, true, false);
                }
                if self.audio.bond(addr).is_some() {
                    self.audio.bonds.retain(|b| b.addr != addr);
                    self.dirty = true;
                    self.announce("forgot", addr);
                } else {
                    self.line(c, String::from("audio failed ") + &addr.text() + " unknown");
                }
            }
            ["disconnect"] => {
                self.audio_prefer(None);
                self.end_audio(None, true, false);
            }
            ["stop"] => self.audio_closed(c),
            _ if self.state != State::Ready => self.line(c, String::from("audio unavailable down")),
            _ if self.audio.unsupported.is_some() => self.line(c, String::from("audio unavailable ") + self.audio.unsupported.unwrap()),
            ["scan"] => {
                if self.inquiry.is_some() || self.audio.scan.is_some_and(|owner| owner != c) {
                    self.line(c, String::from("error busy"));
                } else if self.audio.scan.is_none() {
                    self.audio.nearby.clear();
                    self.audio.scan = Some(c);
                    self.audio.scan_until = self.now + 10_000;
                    self.command(INQUIRY, &[0x33, 0x8b, 0x9e, 4, 0], NOBODY);
                }
            }
            ["connect", _] if peer().is_some() => {
                let addr = peer().unwrap();
                if self.audio.link.is_some() {
                    self.line(c, String::from("audio failed ") + &addr.text() + " busy");
                    return;
                }
                self.audio.retry = None;
                self.audio.attempts = 0;
                self.start_audio(addr);
            }
            ["select", choice @ ("speaker" | "headphones")] if self.audio.link.as_ref().is_some_and(|l| l.deadline == u64::MAX) => {
                let link = self.audio.link.as_mut().unwrap();
                let addr = link.addr;
                link.selected = *choice == "headphones";
                let src = link.source.as_mut().unwrap();
                if !link.selected {
                    src.deselect();
                    self.audio_prefer(None);
                    self.announce("speaker", addr);
                } else if src.ready {
                    self.audio_prefer(Some(addr));
                    self.announce("active", addr);
                } else {
                    link.deadline = self.now + CONNECT_MS;
                    src.resume();
                    self.announce("connecting", addr);
                    self.audio_flush();
                }
            }
            _ => self.line(c, String::from("error audio")),
        }
    }

    fn start_audio(&mut self, addr: Addr) {
        self.stop_audio_scan(true);
        let bond = self.audio.bond(addr);
        let name = bond.map(|b| b.name.clone()).or_else(|| {
            self.audio.nearby.iter().find(|n| n.0 == addr).map(|n| n.1.clone())
        }).unwrap_or_else(|| addr.text());
        self.audio.link = Some(Connection {
            addr, name, handle: None, deadline: self.now + CONNECT_MS, bonded: bond.is_some(),
            io: None, confirmed: false, new_key: None, authenticated: false,
            source: None, selected: true, resume_play: false, rx: Vec::new(), need: 0,
        });
        self.announce("connecting", addr);
        let mut params = addr.b.to_vec();
        // All ACL packet types, R1 page scan, unknown clock offset, role switch allowed.
        params.extend_from_slice(&[0x18, 0xcc, 1, 0, 0, 0, 1]);
        self.command(CREATE, &params, NOBODY);
    }

    /// Invalidate the route before any more PCM can be taken. A deliberate
    /// disconnect, a refusal, or an authentication failure never retries.
    fn end_audio(&mut self, error: Option<&str>, disconnect: bool, retry: bool) {
        let Some(link) = self.audio.link.take() else { return };
        if let Some(h) = link.handle {
            if self.ask.as_ref().is_some_and(|a| a.link == h) {
                self.ask = None;
            }
            self.out.retain(|p| p[0] != 2 || le16(p, 1) & 0xfff != h);
            if disconnect {
                self.disconnect(h);
            }
        } else if disconnect {
            self.command(CANCEL, &link.addr.b, NOBODY);
        }
        if let Some(reason) = error {
            self.notify_audio(String::from("audio failed ") + &link.addr.text() + " " + reason);
        } else {
            self.announce("disconnected", link.addr);
        }
        if retry && self.audio.preferred == Some(link.addr) {
            if let Some(delay) = RETRY_MS.get(self.audio.attempts) {
                self.audio.retry = Some(self.now + delay);
                self.audio.attempts += 1;
            }
        }
    }
    pub(super) fn audio_down(&mut self) {
        self.stop_audio_scan(false);
        self.audio.nearby.clear();
        self.end_audio(None, false, true);
        self.audio.acl_len = 0;
    }
    pub(super) fn audio_tick(&mut self) {
        if self.state != State::Ready || self.audio.unsupported.is_some() {
            return;
        }
        if self.audio.scan.is_some() && self.now >= self.audio.scan_until {
            self.stop_audio_scan(true);
        }
        if self.audio.link.as_ref().is_some_and(|l| self.now >= l.deadline) {
            self.end_audio(Some("timeout"), true, true);
        }
        if self.audio.link.is_none() && self.audio.retry.is_some_and(|t| t <= self.now) && self.audio.acl_len > 0 {
            self.audio.retry = None;
            if let Some(addr) = self.audio.preferred {
                self.start_audio(addr);
            }
        }
    }

    pub(super) fn classic_inquiry(&self) -> bool {
        self.audio.scan.is_some()
    }
    pub(super) fn audio_complete(&mut self, op: u16, status: u8, ret: &[u8]) {
        match op {
            READ_BUFFER if status == 0 && ret.len() >= 7 && le16(ret, 0) >= 27 && le16(ret, 3) != 0 => {
                // STP and the H4 transport carry at most 1028 bytes, header included.
                self.audio.acl_len = (le16(ret, 0) as usize).min(1023);
            }
            SET_EVENT_MASK | READ_BUFFER | WRITE_SSP if self.state == State::Ready && (op == READ_BUFFER || status != 0) => {
                let reason = match op { READ_BUFFER => "buffers", WRITE_SSP => "ssp", _ => "controller" };
                self.cmds.retain(|(p, _)| !matches!(le16(p, 1), READ_BUFFER | WRITE_SSP | INQUIRY_MODE | CREATE | INQUIRY));
                self.audio.unsupported = Some(reason);
                self.audio.retry = None;
                self.stop_audio_scan(false);
                self.end_audio(Some(reason), false, false);
                self.notify_audio(String::from("audio unavailable ") + reason);
            }
            INQUIRY if self.audio.scan.is_some() => {
                if status == 0 {
                    self.audio.scanning = true;
                    self.line(self.audio.scan.unwrap(), String::from("audio scanning on"));
                } else {
                    self.line(self.audio.scan.unwrap(), String::from("error inquiry ") + &text::hex(&[status]));
                    self.stop_audio_scan(false);
                }
            }
            CREATE if status != 0 => self.end_audio(Some("unreachable"), false, true),
            AUTH | ENCRYPT | IO | CONFIRM | KEY | NO_KEY if status != 0 => self.end_audio(Some("authentication"), true, false),
            _ => {}
        }
    }

    // Legacy inquiry responses contain 14 bytes per result, with or
    // without RSSI. Extended results add the 240-byte EIR after RSSI.
    fn found_audio(&mut self, code: u8, e: &[u8]) {
        let Some(c) = self.audio.scan else { return };
        let Some((&n, reports)) = e.split_first() else { return };
        for r in reports.chunks_exact(14).take(n as usize) {
            let class = if code == 2 { &r[9..12] } else { &r[8..11] };
            // Major class Audio/Video or the Rendering service class.
            if class[1] & 0x1f != 4 && class[2] & 4 == 0 {
                continue;
            }
            let addr = Addr { kind: 0, b: r[..6].try_into().unwrap() };
            let name = if code == 0x2f { eir_name(&reports[14..]) } else { None };
            let name = name.unwrap_or_else(|| addr.text());
            if let Some(item) = self.audio.nearby.iter_mut().find(|n| n.0 == addr) {
                if item.1 == name { continue; }
                item.1 = name.clone();
            } else if self.audio.nearby.len() < 24 {
                self.audio.nearby.push((addr, name.clone()));
            } else {
                continue;
            }
            self.line(c, named("found", addr, &name));
        }
    }

    /// A controller event. The mux limits key and confirmation events to
    /// this host; also check the address/handle and pairing stage here.
    pub(super) fn audio_event(&mut self, code: u8, e: &[u8]) {
        match code {
            1 => self.stop_audio_scan(false),
            2 | 0x22 | 0x2f => self.found_audio(code, e),
            3 if e.len() == 11 => {
                let h = le16(e, 1) & 0xfff;
                let Some(link) = self.audio.link.as_mut().filter(|l| l.handle.is_none() && e[3..9] == l.addr.b) else {
                    if e[0] == 0 { self.disconnect(h); }
                    return;
                };
                if e[0] != 0 {
                    self.end_audio(Some("unreachable"), false, true);
                } else {
                    link.handle = Some(h);
                    link.deadline = self.now + 35_000;
                    self.command(AUTH, &h.to_le_bytes(), NOBODY);
                }
            }
            5 | 6 | 8 | 0x30 if e.len() >= 3 && self.audio.handle() == Some(le16(e, 1) & 0xfff) => {
                match code {
                    5 if e[0] == 0 => self.end_audio(None, false, true),
                    5 => {}
                    _ if e[0] != 0 => self.end_audio(Some("authentication"), true, false),
                    6 => {
                        let link = self.audio.link.as_mut().unwrap();
                        if !link.bonded && (!link.confirmed || link.new_key.is_none()) {
                            self.end_audio(Some("authentication"), true, false);
                            return;
                        }
                        link.authenticated = true;
                        self.command(ENCRYPT, &[e[1], e[2], 1], NOBODY);
                    }
                    8 if matches!(e.get(3), Some(1 | 2)) => self.audio_encrypted(),
                    8 => self.end_audio(Some("encryption"), true, false),
                    _ => {}
                }
            }
            0x16..=0x18 | 0x31..=0x36 => self.audio_pair(code, e),
            _ => {}
        }
    }
    fn audio_pair(&mut self, code: u8, e: &[u8]) {
        let Some(link) = self.audio.link.as_mut() else { return };
        let Some(h) = link.handle else { return };
        let addr = link.addr;
        let off = usize::from(code == 0x36);
        if e.get(off..off + 6) != Some(&addr.b) { return; }
        match code {
            0x16 => { // legacy PIN
                self.command(NO_PIN, &addr.b, NOBODY);
                self.end_audio(Some("legacy"), true, false);
            }
            0x17 => {
                if let Some(b) = self.audio.bond(addr) {
                    let mut p = addr.b.to_vec();
                    p.extend_from_slice(&b.key);
                    self.command(KEY, &p, NOBODY);
                } else {
                    self.command(NO_KEY, &addr.b, NOBODY);
                }
            }
            0x18 if e.len() == 23 => {
                // SSP combination keys only (P-192 or P-256). Never accept
                // unit, debug or legacy keys, or an unconfirmed replacement.
                if link.confirmed && !link.bonded && matches!(e[22], 4 | 5 | 7 | 8) {
                    link.new_key = Some(e[6..22].try_into().unwrap());
                } else {
                    self.end_audio(Some("key"), true, false);
                }
            }
            0x31 => {
                let mut p = addr.b.to_vec();
                if link.bonded || link.authenticated {
                    p.push(5); // pairing not allowed; forget before re-pairing
                    self.command(NO_IO, &p, NOBODY);
                    self.end_audio(Some("key"), true, false);
                } else {
                    p.extend_from_slice(&[1, 0, 5]); // DisplayYesNo, no OOB, general bonding + MITM where possible
                    self.command(IO, &p, NOBODY);
                }
            }
            0x32 if e.len() == 9 => link.io = Some(e[6]),
            0x33 if e.len() == 10 => {
                let digits = u32::from_le_bytes(e[6..10].try_into().unwrap());
                if link.bonded || link.confirmed || self.ask.is_some() || digits > 999_999 || link.io.is_none() {
                    self.command(REFUSE, &addr.b, NOBODY);
                    self.end_audio(Some("confirmation"), true, false);
                    return;
                }
                let numeric = matches!(link.io, Some(1 | 4));
                self.ask = Some(Ask {
                    link: h,
                    method: if numeric { smp::Method::Numeric } else { smp::Method::JustWorks },
                    digits: numeric.then_some(digits),
                    name: link.name.clone(),
                    client: None,
                });
                link.deadline = self.now + 30_000;
            }
            0x34 | 0x35 => self.end_audio(Some("unsupported"), true, false),
            0x36 if e[0] != 0 => self.end_audio(Some("pairing"), true, false),
            _ => {}
        }
    }
    pub(super) fn audio_answer(&mut self, h: u16, yes: bool) {
        if !self.ask.as_ref().is_some_and(|a| a.link == h) { return; }
        self.ask = None;
        let link = self.audio.link.as_mut().unwrap();
        link.confirmed = yes;
        link.deadline = self.now + CONNECT_MS;
        let addr = link.addr;
        self.command(if yes { CONFIRM } else { REFUSE }, &addr.b, NOBODY);
        if !yes {
            self.end_audio(Some("cancelled"), true, false);
        }
    }
    fn audio_encrypted(&mut self) {
        let link = self.audio.link.as_mut().unwrap();
        if !link.authenticated || link.source.is_some() { return; }
        let addr = link.addr;
        let paired = link.new_key.take();
        if let Some(key) = paired {
            if self.audio.bonds.len() >= BONDS {
                self.end_audio(Some("full"), true, false);
                return;
            }
            self.audio.bonds.push(Headset { addr, key, name: link.name.clone() });
            self.dirty = true;
            link.bonded = true;
        }
        link.deadline = self.now + CONNECT_MS;
        link.source = Some(Box::new(Source::new()));
        if paired.is_some() {
            self.announce("paired", addr);
            self.notify_audio(named("bond", addr, &self.audio.bond(addr).unwrap().name));
        }
        self.audio_flush();
    }

    fn audio_flush(&mut self) {
        let Some(h) = self.audio.handle() else { return };
        let Some(src) = self.audio.source() else { return };
        if src.failed {
            self.end_audio(Some("profile"), true, false);
            return;
        }
        for (cid, p) in core::mem::take(&mut src.out) {
            self.fragment(h, cid, &p, self.audio.acl_len.max(27), 0x2000);
        }
    }
    pub(super) fn audio_acl(&mut self, pb: u16, data: &[u8]) {
        let link = self.audio.link.as_mut().unwrap();
        let Some(src) = link.source.as_mut() else { return };
        let Some(pdu) = reassemble(&mut link.rx, &mut link.need, pb, data) else { return };
        let ready = src.ready;
        src.receive(le16(&pdu, 2), &pdu[4..]);
        let addr = link.addr;
        // A sink can suspend the media transport separately from AVRCP.
        // Hold a new Play until Start is accepted. Never send that Play
        // to the speaker, or restart on a reconnect without a new press.
        if !ready && !src.ready && !src.failed && link.selected {
            for key in &src.controls {
                match *key {
                    0x44 => link.resume_play = true,
                    0x46 => link.resume_play = false,
                    _ => {}
                }
            }
            if link.resume_play && link.deadline == u64::MAX {
                link.deadline = self.now + CONNECT_MS;
                src.resume();
            }
        }
        if !link.selected || !src.ready {
            src.controls.clear();
            src.remote_volume = None;
        }
        if src.ready && !ready {
            link.deadline = u64::MAX;
            if core::mem::take(&mut link.resume_play) && link.selected {
                src.controls.push(0x44);
            }
            let selected = link.selected;
            self.announce("connected", addr);
            if selected {
                self.audio_prefer(Some(addr));
                self.announce("active", addr);
            } else {
                self.announce("speaker", addr);
            }
        } else if ready && !src.ready && !src.failed && link.selected {
            src.deselect();
            self.announce("connected", addr);
        }
        self.audio_flush();
    }
    pub fn audio_active(&self) -> bool {
        self.audio.link.as_ref().is_some_and(|l| l.selected && l.source.as_ref().is_some_and(|s| s.ready))
    }
    pub fn audio_local(&self) -> bool {
        self.audio.link.as_ref().is_some_and(|l| !l.selected && l.source.is_some())
    }
    pub fn audio_absolute(&self) -> bool {
        self.audio_active() && self.audio.link.as_ref().and_then(|l| l.source.as_ref()).is_some_and(|s| s.absolute)
    }
    pub fn audio_level(&mut self, level: u8) {
        if self.audio_active() {
            self.audio.source().unwrap().volume(level);
            self.audio_flush();
        }
    }
    /// Keep a bounded window ahead of HCI. The audio service owns any
    /// unaccepted frames and will offer them again when credits return.
    pub fn audio_pcm(&mut self, stereo: &[i16]) -> usize {
        if !self.audio_active() || self.out.len() >= 8 { return 0; }
        let frames = (stereo.len() / 2).min(960);
        self.audio.source().unwrap().pcm(&stereo[..frames * 2]);
        self.audio_flush();
        frames
    }
    pub fn audio_key(&mut self) -> Option<u8> {
        if !self.audio_active() { return None; }
        let s = self.audio.source()?;
        if let Some(level) = s.remote_volume.take() { return Some(128 | level); }
        (!s.controls.is_empty()).then(|| s.controls.remove(0))
    }
}
