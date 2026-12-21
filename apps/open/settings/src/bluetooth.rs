//! A bond, an encrypted link and a playing destination are different facts.
//! Open Settings to discover, tap a name to pair or reconnect, and use its
//! info key to disconnect or forget. Only Display owns the pairing question.
//! The output sheet follows the host's acknowledgements, including when it
//! opens directly from Music. A disappearing route never resumes playback.
use std::time::Instant;
use violet::faceplate::{feel, scroll::{self, Scroller}, spring::Glide};
use super::studio;
mod output;
use std::fs::File;
use std::io::{Read, Write};

use super::faceplate::{self as fpage, Dialog, Lamp, Notice};
use violet::faceplate::{
    self as fp,
    parts::{self, Row, Tone, Trail, FULL, H},
    tokens::layout,
    Typography,
};
use violet::{Canvas, Fonts};

const DEVICE: &str = "/dev/violet/bluetooth";

#[derive(Clone, Debug, PartialEq)]
pub struct Bonded {
    pub addr: String,
    pub name: String,
    pub hid: bool,
    pub audio: bool,
}
#[derive(Clone, Debug, PartialEq)]
pub struct Nearby {
    pub addr: String,
    pub name: String,
    pub rssi: i32,
    pub audio: bool,
}

/// What the page knows, from the host's lines.
#[derive(Default, Debug)]
pub struct Model {
    pub ready: bool,
    pub down: bool,
    le_scan: bool,
    inquiry: bool,
    unavailable: bool,
    connecting: Option<String>,
    connected: Option<String>,
    active: bool,
    wired: bool,
    pub bonds: Vec<Bonded>,
    pub nearby: Vec<Nearby>,
    /// The address being paired.
    pub pairing: Option<String>,
    pub note: String,
    pub note_bad: bool,
    /// A bonded device opened (its index).
    pub open: Option<usize>,
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok()).collect()
}
/// The complete or short local name in advertising data.
pub fn adv_name(data: &[u8]) -> Option<String> {
    let mut i = 0;
    while i + 1 < data.len() {
        let l = data[i] as usize;
        if l == 0 || i + 1 + l > data.len() {
            break;
        }
        if matches!(data[i + 1], 0x08 | 0x09) {
            return String::from_utf8(data[i + 2..i + 1 + l].to_vec()).ok().filter(|n| !n.trim().is_empty());
        }
        i += 1 + l;
    }
    None
}
/// What a Pairing Failed reason (or our own refusal) means to a person.
pub fn failure(code: &str) -> String {
    match code {
        "0c" => "The codes did not match, or you said no.".into(),
        "01" => "Pairing was cancelled.".into(),
        "03" => "It only offers older pairing, which VioletOS does not use.".into(),
        "05" => "It does not take pairing.".into(),
        "06" => "It wants shorter keys than VioletOS allows.".into(),
        "08" => "Pairing stopped. Try again.".into(),
        "0b" => "The keys did not check out. Try again.".into(),
        "0e" => "It is paired already. Forget it here first, then pair again.".into(),
        _ => format!("Pairing failed ({code})."),
    }
}

impl Model {
    fn local(&self) -> &'static str {
        if self.wired { "Wired headphones" } else { "This phone" }
    }

    fn name(&self, addr: &str) -> String {
        self.bonds.iter().find(|b| b.audio && b.addr == addr).map(|b| b.name.clone())
            .or_else(|| self.nearby.iter().find(|d| d.audio && d.addr == addr).map(|d| d.name.clone()))
            .unwrap_or_else(|| addr.to_string())
    }

    fn clear_link(&mut self) {
        self.connecting = None;
        self.connected = None;
        self.active = false;
    }

    fn audio(&mut self, fields: &[&str]) {
        match fields {
            ["scanning", state] => self.inquiry = *state == "on",
            ["unavailable", ..] => {
                self.inquiry = false;
                self.unavailable = true;
                self.clear_link();
            }
            [kind @ ("found" | "bond"), addr, hex] => {
                let name = unhex(hex).and_then(|n| String::from_utf8(n).ok())
                    .map(|s| s.chars().filter(|c| !c.is_control()).collect::<String>())
                    .filter(|n| !n.trim().is_empty()).unwrap_or_else(|| addr.to_string());
                self.nearby.retain(|n| n.addr != *addr || !n.audio);
                if *kind == "bond" {
                    let b = Bonded { addr: addr.to_string(), name, hid: false, audio: true };
                    if let Some(old) = self.bonds.iter_mut().find(|b| b.audio && b.addr == *addr) {
                        *old = b;
                    } else { self.bonds.push(b); }
                } else if !self.bonds.iter().any(|b| b.audio && b.addr == *addr) && self.nearby.len() < 32 {
                    self.nearby.push(Nearby { addr: addr.to_string(), name, rssi: 0, audio: true });
                }
            }
            ["connecting" | "paired", addr] => self.connecting = Some(addr.to_string()),
            [state @ ("connected" | "active" | "speaker"), addr] => {
                let requested = self.connecting.take().is_some();
                let was_active = self.active;
                let switching = self.connected.as_deref() == Some(*addr);
                self.connected = Some(addr.to_string());
                self.active = *state == "active";
                if requested || (switching && self.active != was_active) {
                    self.note = if *state == "speaker" { self.local().into() }
                        else { format!("{} connected", self.name(addr)) };
                    self.note_bad = false;
                }
            }
            [kind @ ("failed" | "disconnected" | "forgot"), addr, reason @ ..] => {
                let name = self.name(addr);
                let ours = self.connected.as_deref() == Some(*addr);
                if ours { self.clear_link(); }
                if self.connecting.as_deref() == Some(*addr) { self.connecting = None; }
                self.note_bad = *kind == "failed";
                self.note = match *kind {
                    "forgot" => {
                        self.bonds.retain(|b| !b.audio || b.addr != *addr);
                        self.open = None;
                        format!("Forgot {name}")
                    }
                    "disconnected" => format!("{name} disconnected"),
                    _ => match reason.first().copied() {
                        Some("cancelled") => "Pairing cancelled",
                        Some("profile") => "Stereo audio unavailable",
                        Some("busy") => "Disconnect the other device first",
                        Some("timeout" | "unreachable") => "Couldn’t reach the headphones",
                        Some("key") => "Forget this device and pair again",
                        Some("full") => "Forget a device to make room",
                        _ => "Couldn’t connect. Try again.",
                    }.into()
                };
            }
            _ => {}
        }
    }

    /// One line from the host.
    pub fn line(&mut self, l: &str) {
        let w: Vec<&str> = l.split(' ').collect();
        match w.as_slice() {
            ["audio", fields @ ..] => self.audio(fields),
            ["scanning", state] => self.le_scan = *state == "on",
            ["ready", ..] | ["status", "ready", ..] => {
                self.unavailable = cfg!(target_pointer_width = "32");
                self.ready = true;
                self.down = false;
            }
            ["down"] | ["status", "down", ..] => {
                self.le_scan = false;
                self.inquiry = false;
                self.clear_link();
                self.pairing = None;
                self.ready = false;
                self.down = true;
                self.nearby.clear();
            }
            ["adv", addr, rssi, _kind, data] => {
                let Some(name) = unhex(data).and_then(|d| adv_name(&d)) else { return };
                let rssi = rssi.parse().unwrap_or(-127);
                if self.bonds.iter().any(|b| !b.audio && b.addr == *addr) {
                    return;
                }
                let full = self.nearby.len() >= 20;
                match self.nearby.iter_mut().find(|n| !n.audio && n.addr == *addr) {
                    Some(n) => {
                        n.rssi = rssi;
                        n.name = name;
                    }
                    None if !full => self.nearby.push(Nearby { addr: addr.to_string(), name, rssi, audio: false }),
                    None => {}
                }
                self.nearby.sort_by(|a, b| b.rssi.cmp(&a.rssi));
            }
            ["bond", addr, kind, _auth, name] => {
                let name = unhex(name).and_then(|n| String::from_utf8(n).ok()).filter(|n| !n.is_empty()).unwrap_or_else(|| addr.to_string());
                let b = Bonded { addr: addr.to_string(), name, hid: *kind == "hid", audio: false };
                match self.bonds.iter_mut().find(|x| !x.audio && x.addr == b.addr) {
                    Some(x) => *x = b,
                    None => self.bonds.push(b),
                }
                self.nearby.retain(|n| n.audio || n.addr != *addr);
            }
            ["paired", addr] => {
                self.pairing = None;
                // a device paired
                violet::faceplate::feel::haptic("success");
                let name = self.nearby.iter().find(|n| !n.audio && n.addr == *addr).map_or_else(|| addr.to_string(), |n| n.name.clone());
                self.note = format!("Paired with {name}");
                self.note_bad = false;
            }
            ["pair-failed", _addr, code] => {
                self.pairing = None;
                self.note = failure(code);
                self.note_bad = true;
            }
            ["forgot", addr] => {
                self.bonds.retain(|b| b.audio || b.addr != *addr);
                self.open = None;
            }
            ["error", "connect", ..] => {
                self.pairing = None;
                self.note = "Couldn't reach it. Is it nearby and ready to pair?".into();
                self.note_bad = true;
            }
            ["error", "busy"] => {
                self.pairing = None;
                self.note = "Bluetooth is busy. Try again in a moment.".into();
                self.note_bad = true;
            }
            _ => {}
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Hit {
    Back,
    Bond(usize),
    Reconnect(usize),
    Disconnect,
    Output,
    Near(usize),
    Forget,
    Scan,
}

pub struct App {
    pub model: Model,
    dev: Option<File>,
    pub pressed: Option<Hit>,
    /// How far the back key has gone down: on the spring `press`, not in one frame.
    presses: parts::Presses,
    pub exit: bool,
    scan_until: Option<std::time::Instant>,
    checked_jack: Option<Instant>,
    fonts: Typography,
    scroll: Scroller,
    down_y: Option<f32>,
    pressed_addr: Option<(String, bool)>,
    output: output::Picker,
    feedback: output::Feedback,
    /// "Forget {name}?", asked before the keys are deleted.
    dialog: Option<Dialog>,
    /// The dialog answered or cancelled, falling away (round 27: on the glide).
    closing: Option<Dialog>,
    /// What the host last said that the user should hear (paired, failed).
    notice: Option<Notice>,
}

/// One thing on the page: a label over a list, a list, or a line for an empty list.
enum Block {
    Label(&'static str, f32),
    List { y: f32, rows: Vec<Row>, hits: Vec<Option<Hit>>, lamps: Vec<Lamp>, spin: Vec<bool> },
    Empty(&'static str, f32),
}

/// Where the page's parts begin: under the name of the page (as every Settings page).
fn reduced() -> bool { fp::look().settings.is("reduce", "on") }

fn window_top() -> f32 {
    if super::studio::on() {
        return super::studio::PAGE_TOP;
    }
    parts::title_top(true) + fp::t().readout_md.line + layout::STACK_MD
}

impl App {
    pub fn new() -> App {
        App { model: Model::default(), dev: None, pressed: None, presses: parts::Presses::default(), exit: false, scan_until: None, checked_jack: None, fonts: Typography::load(), scroll: Scroller::new(H, 0.0), down_y: None, pressed_addr: None, output: output::Picker::new(), feedback: output::Feedback::default(), dialog: None, closing: None, notice: None }
    }
    fn say(&mut self, line: &str) {
        println!("settings: bluetooth {line}");
        if let Some(d) = self.dev.as_mut() {
            if d.write_all(format!("{line}\n").as_bytes()).is_err() {
                self.model.note = "Bluetooth is busy. Try again.".into();
                self.model.note_bad = true;
                self.model.pairing = None;
            }
        }
    }
    /// The page opens: the device, the bonds, a scan.
    pub fn enter(&mut self) {
        use std::os::unix::fs::OpenOptionsExt;
        self.exit = false;
        self.scroll.set(0.0);
        self.down_y = None;
        self.pressed = None;
        self.output = output::Picker::new();
        self.feedback = output::Feedback::default();
        self.scan_until = None;
        self.dialog = None;
        self.closing = None;
        self.notice = None;
        // (the page is seen anew: the back key, held as it went, is at rest)
        self.presses.clear();
        self.model = Model::default();
        self.checked_jack = None;
        self.dev = std::fs::OpenOptions::new().read(true).write(true).custom_flags(0o4000).open(DEVICE).ok();
        if self.dev.is_none() {
            self.model.note = "Bluetooth is not available".into();
            self.model.note_bad = true;
            return;
        }
        self.say("status");
        self.say("bonds");
        if cfg!(target_pointer_width = "64") { self.say("audio status"); }
    }
    fn scan(&mut self) {
        self.model.nearby.clear();
        self.say("scan on");
        if cfg!(target_pointer_width = "64") && !self.model.unavailable { self.say("audio scan"); }
        self.scan_until = Some(std::time::Instant::now() + std::time::Duration::from_secs(12));
    }
    /// The page closes: the device goes (and with it the scan).
    pub fn leave(&mut self) {
        self.dev = None;
    }
    pub fn scanning(&self) -> bool {
        self.model.ready && (self.model.le_scan || self.model.inquiry)
    }
    /// A dialog rising or falling away, a notice coming or going, the back key going down or
    /// coming back: it needs every frame.
    pub fn moving(&self) -> bool {
        self.feedback.width.moving() || self.output.rise.moving() || self.scroll.moving() || self.presses.moving() | self.dialog.as_ref().is_some_and(Dialog::moving) || self.closing.is_some() || self.notice.as_ref().is_some_and(Notice::moving)
    }
    /// Reads what the host said. True when something changed.
    pub fn tick(&mut self) -> bool {
        let now = violet::frame::time();
        let mut changed = self.scroll.step(now);
        if self.checked_jack.is_none_or(|t| now.saturating_duration_since(t).as_millis() >= 750) {
            self.checked_jack = Some(now);
            let wired = violet::sys("status").split_whitespace().any(|s| s == "headphones=1");
            changed |= wired != self.model.wired;
            self.model.wired = wired;
        }
        if self.output.rise.moving() { self.output.rise.advance(now); changed = true; }
        let mut buf = [0u8; 1024];
        let said = self.model.note.clone();
        while let Some(d) = self.dev.as_mut() {
            match d.read(&mut buf) {
                Ok(n) if n > 0 => {
                    for l in String::from_utf8_lossy(&buf[..n]).lines() {
                        let was_ready = self.model.ready;
                        self.model.line(l.trim());
                        // The host came up after the page asked: ask again.
                        if self.model.ready && !was_ready {
                            self.say("bonds");
                            if cfg!(target_pointer_width = "64") { self.say("audio status"); }
                            self.scan();
                        }
                        if l.starts_with("paired") {
                            self.say("bonds");
                        }
                    }
                    changed = true;
                }
                Ok(0) => {
                    self.dev = None;
                    self.model.line("down");
                    changed = true;
                    break;
                }
                _ => break,
            }
        }
        // a result of pairing is a notice from the top edge (handset.js: "Paired with {name}")
        if self.model.note != said && !self.model.note.is_empty() && self.model.pairing.is_none() {
            if self.model.note_bad { feel::haptic("error"); }
            if self.model.active && self.model.note.ends_with(" connected") {
                feel::haptic("success");
                self.notice = None;
                self.feedback.show();
            } else {
                let mut notice = Notice::new(self.model.note.clone(), "", self.notice.take());
                if reduced() { notice.still(); }
                self.notice = Some(notice);
            }
        }
        changed |= self.feedback.step(now, self.model.active);
        // it comes out of the island and goes back on the glide (round 27)
        changed |= self.notice.as_mut().is_some_and(|n| n.step(violet::frame::time()));
        if self.notice.as_ref().is_some_and(Notice::gone) {
            self.notice = None;
            changed = true;
        }
        if self.closing.as_ref().is_some_and(Dialog::gone) {
            self.closing = None;
            changed = true;
        }
        if self.scan_until.is_some_and(|t| std::time::Instant::now() > t) && self.model.pairing.is_none() {
            self.scan_until = None;
            self.say("scan off");
            if self.model.inquiry { self.say("audio stop"); }
            changed = true;
        }
        if changed {
            self.output.refresh(&self.model);
            self.resize();
        }
        changed || (!reduced() && (self.scanning() || self.model.connecting.is_some() || self.model.pairing.is_some()))
    }

    fn resize(&mut self) {
        let view = H - 56.0 - window_top();
        let end = self.plan().last().map_or(0.0, |b| match b {
            Block::List { y, rows, .. } => *y + studio::list_height_any(&self.fonts, rows),
            Block::Empty(_, y) | Block::Label(_, y) => y + studio::LINE,
        });
        self.scroll.resize(view, end - window_top() - view);
    }

    pub fn show_output(&mut self) {
        self.output.refresh(&self.model);
        self.output.aim(true, 0.0);
    }

    /// The page as blocks, top to bottom, in logical pixels.
    fn plan(&self) -> Vec<Block> {
        let f = &self.fonts;
        let m = &self.model;
        let gap = layout::STACK_LG;
        let label_gap = layout::STACK_SM;
        let mut out = Vec::new();
        let mut y = window_top();
        let list = |out: &mut Vec<Block>, y: &mut f32, rows: Vec<(Row, Option<Hit>, Lamp, bool)>| {
            let h = super::studio::list_height_any(f, &rows.iter().map(|r| r.0.clone()).collect::<Vec<_>>());
            let (rows, rest): (Vec<Row>, Vec<_>) = rows.into_iter().map(|(r, hit, lamp, spin)| (r, (hit, lamp, spin))).unzip();
            let hits = rest.iter().map(|r| r.0).collect();
            let lamps = rest.iter().map(|r| r.1).collect();
            let spin = rest.iter().map(|r| r.2).collect();
            out.push(Block::List { y: *y, rows, hits, lamps, spin });
            *y += h;
        };
        if let Some(b) = m.open.and_then(|i| m.bonds.get(i)) {
            let connected = m.connected.as_ref() == Some(&b.addr);
            let action = if b.audio {
                if connected {
                    (Row::new("Disconnect").icon("bluetooth"), Some(Hit::Disconnect), Lamp::None, false)
                } else {
                    let busy = m.connecting.as_ref() == Some(&b.addr);
                    (Row::new(if busy { "Connecting…" } else { "Connect" }).icon("bluetooth"),
                        (!busy).then_some(Hit::Reconnect(m.open.unwrap())), Lamp::None, busy)
                }
            } else {
                let kind = if b.hid { Row::new("Keyboard or mouse").caption("Reconnects automatically") } else { Row::new("Paired") };
                (kind, None, Lamp::Link, false)
            };
            list(&mut out, &mut y, vec![action, (Row::new("Address").value(b.addr.split('/').next().unwrap_or(&b.addr)), None, Lamp::None, false)]);
            y += gap;
            list(&mut out, &mut y, vec![(Row::new("Forget this device").icon("trash"), Some(Hit::Forget), Lamp::None, false)]);
            return out;
        }
        let mut head = Vec::new();
        if !m.ready {
            let state = if self.dev.is_none() || m.down { "Controller unavailable" } else { "Starting…" };
            head.push((Row::new("Bluetooth").icon("bluetooth").caption(state), None, Lamp::None, !m.down && self.dev.is_some()));
        } else if m.unavailable {
            head.push((Row::new("Bluetooth LE").icon("bluetooth").caption("Stereo audio unavailable"), None, Lamp::None, false));
        } else {
            let name = m.connected.as_deref().filter(|_| m.active).map_or_else(|| m.local().into(), |addr| m.name(addr));
            head.push((Row::new("Audio output").icon(if m.active { "bluetooth" } else { "volume" })
                .caption(name).trail(Trail::Chevron), Some(Hit::Output), Lamp::None, false));
        }
        list(&mut out, &mut y, head);
        y += gap + studio::label_top();
        out.push(Block::Label("My devices", y));
        y += parts::caption_style().line + label_gap;
        if m.bonds.is_empty() {
            out.push(Block::Empty("No paired devices", y));
            y += if studio::on() { studio::LINE } else { fp::t().readout_sm.line };
        } else {
            let rows = m.bonds.iter().enumerate().map(|(i, b)| {
                let busy = b.audio && m.connecting.as_ref() == Some(&b.addr);
                let connected = b.audio && m.connected.as_ref() == Some(&b.addr);
                let status = if busy { "Connecting…" } else if connected && m.active { "Active audio" }
                    else if connected { "Connected" } else if b.hid { "Keyboard or mouse" } else { "Paired" };
                let row = Row::new(b.name.clone()).value(status).trail(if b.audio { Trail::Check(false) } else { Trail::Chevron });
                (row, Some(Hit::Bond(i)), Lamp::None, busy)
            }).collect();
            list(&mut out, &mut y, rows);
        }
        if !m.ready { return out; }
        y += gap + studio::label_top();
        let scanning = self.scanning();
        out.push(Block::Label("Nearby", y));
        y += parts::caption_style().line + label_gap;
        if m.nearby.is_empty() {
            out.push(Block::Empty(if scanning { "Looking for devices…" } else { "No devices found" }, y));
            y += if studio::on() { studio::LINE } else { fp::t().readout_sm.line };
        } else {
            let rows = m.nearby.iter().enumerate().map(|(i, n)| {
                let here = if n.audio { m.connecting.as_ref() } else { m.pairing.as_ref() } == Some(&n.addr);
                let mut row = Row::new(n.name.clone());
                if n.audio { row = row.icon("bluetooth"); }
                if here {
                    row = row.value(if n.audio { "Connecting…" } else { "Pairing…" }).trail(Trail::Check(false));
                }
                (row, Some(Hit::Near(i)), Lamp::None, here)
            }).collect();
            list(&mut out, &mut y, rows);
        }
        y += gap;
        let scan = if scanning { "Stop scanning" } else { "Scan again" };
        list(&mut out, &mut y, vec![(Row::new(scan).icon(if scanning { "stop" } else { "refresh" }), Some(Hit::Scan), Lamp::None, false)]);
        out
    }

    /// What is under a point, in logical pixels.
    pub fn hit(&self, x: f32, y: f32) -> Option<Hit> {
        if super::studio::back_hit_any(x, y) {
            return Some(Hit::Back);
        }
        let inset = if studio::on() { studio::X } else { layout::MARGIN };
        if y < window_top() || y > H - 56.0 || !(inset..360.0 - inset).contains(&x) {
            return None;
        }
        let y = y + self.scroll.shown();
        for block in self.plan() {
            if let Block::List { y: top, rows, hits, .. } = block {
                let mut edge = top;
                for (row, hit) in rows.iter().zip(hits) {
                    let h = super::studio::row_height_any(&self.fonts, row);
                    // (in Studio a touch in the seam under a row is that row's)
                    if y >= edge && y < edge + super::studio::pitch(h) {
                        if let Some(Hit::Bond(i)) = hit {
                            let b = &self.model.bonds[i];
                            if b.audio && x < 288.0 && self.model.connected.as_ref() != Some(&b.addr) {
                                return Some(Hit::Reconnect(i));
                            }
                        }
                        return hit;
                    }
                    edge += super::studio::pitch(h);
                }
            }
        }
        None
    }

    fn identity(&self, hit: Hit) -> Option<(String, bool)> {
        match hit {
            Hit::Near(i) => self.model.nearby.get(i).map(|n| (n.addr.clone(), n.audio)),
            Hit::Bond(i) | Hit::Reconnect(i) => self.model.bonds.get(i).map(|b| (b.addr.clone(), b.audio)),
            _ => None,
        }
    }

    fn stop_scan(&mut self) {
        self.scan_until = None;
        self.say("scan off");
        if cfg!(target_pointer_width = "64") { self.say("audio stop"); }
    }

    fn connect(&mut self, addr: &str) {
        if self.model.connecting.is_none() && self.model.pairing.is_none() {
            self.stop_scan();
            self.say(&format!("audio connect {addr}"));
        }
    }

    pub fn touch(&mut self, kind: u16, x: i32, y: i32, time_us: u64) {
        use violet::device::{TOUCH_DOWN, TOUCH_UP};
        let (x, y) = (x as f32 / fp::SCALE, y as f32 / fp::SCALE);
        let now = Instant::now();
        let stamp = scroll::stamp(time_us, now);
        if self.output.visible() {
            if let Some(cmd) = self.output.touch(kind, x, y, stamp, &self.model) {
                if cmd.starts_with("audio connect") { self.stop_scan(); }
                self.say(&cmd);
            }
            if std::mem::take(&mut self.output.scan) && !self.scanning() && self.model.ready { self.scan(); }
            return;
        }
        if self.closing.is_some() && self.dialog.is_none() {
            // it is still falling away over its scrim: nothing under it is touched
            return;
        }
        if let Some(dialog) = self.dialog.as_mut() {
            let Some(yes) = dialog.touch(&self.fonts, kind, x, y) else { return };
            if let Some(dialog) = self.dialog.take() {
                dialog.close();
                self.closing = Some(dialog);
            }
            if yes {
                if let Some(b) = self.model.open.and_then(|i| self.model.bonds.get(i)).cloned() {
                    self.say(&format!("{}forget {}", if b.audio { "audio " } else { "" }, b.addr));
                }
            }
            return;
        }
        match kind {
            TOUCH_DOWN => {
                self.resize();
                self.down_y = (y >= window_top()).then_some(y);
                let caught = self.down_y.is_some() && self.scroll.down(y, stamp, now);
                self.pressed = if caught { None } else { self.hit(x, y) };
                self.pressed_addr = self.pressed.and_then(|h| self.identity(h));
                // the back key is square: felt as it goes down
                if self.pressed == Some(Hit::Back) {
                    violet::faceplate::feel::haptic("press");
                }
            }
            violet::device::TOUCH_MOVE => {
                if let Some(from) = self.down_y {
                    if self.scroll.tracking() || (y - from).abs() > fp::tokens::gesture::SLOP {
                        self.pressed = None;
                        self.scroll.moved(y, stamp);
                    } else { self.scroll.sample(y, stamp); }
                }
            }
            TOUCH_UP => {
                if self.down_y.take().is_some() {
                    self.scroll.up(stamp, now);
                    if reduced() { self.scroll.set(self.scroll.offset()); self.resize(); }
                }
                let Some(h) = self.pressed.take() else { return };
                if self.hit(x, y) != Some(h) || self.identity(h) != self.pressed_addr {
                    return;
                }
                match h {
                    Hit::Back if self.model.open.is_some() => self.model.open = None,
                    Hit::Back => {
                        self.leave();
                        self.exit = true;
                    }
                    Hit::Bond(i) => {
                        self.scroll.set(0.0);
                        self.model.open = Some(i);
                    }
                    Hit::Reconnect(i) => self.connect(&self.model.bonds[i].addr.clone()),
                    Hit::Disconnect => {
                        self.say("audio disconnect");
                        self.model.open = None;
                    }
                    Hit::Output => self.show_output(),
                    Hit::Forget => {
                        if let Some(b) = self.model.open.and_then(|i| self.model.bonds.get(i)) {
                            self.dialog = Some(Dialog::new(format!("Forget {}?", b.name), "It has to be paired again before it can be used.", "Forget", Tone::Fault));
                        }
                    }
                    Hit::Near(i) if self.model.pairing.is_none() => {
                        if let Some(n) = self.model.nearby.get(i).cloned() {
                            if n.audio { self.connect(&n.addr); return; }
                            if self.model.connecting.is_some() { return; }
                            self.model.pairing = Some(n.addr.clone());
                            self.model.note = format!("Pairing with {}\u{2026}", n.name);
                            self.model.note_bad = false;
                            self.say(&format!("pair {}", n.addr));
                        }
                    }
                    Hit::Scan => if self.scanning() { self.stop_scan(); } else { self.scan(); },
                    _ => {}
                }
            }
            _ => {}
        }
    }

    /// At its first page (no device opened, nothing asked), where the left edge draws it
    /// back to the menu.
    pub fn at_top(&self) -> bool {
        self.model.open.is_none() && self.dialog.is_none() && !self.output.visible()
    }

    pub fn draw(&self, c: &mut Canvas, _old: &Fonts) {
        let f = &self.fonts;
        let m = &self.model;
        parts::ground(c);
        let back = self.pressed == Some(Hit::Back);
        let title = m.open.and_then(|i| m.bonds.get(i)).map_or("Bluetooth".to_string(), |b| b.name.clone());
        super::studio::head(c, f, &title, back, self.presses.travel(0, back));
        let x = layout::MARGIN;
        let clip = c.clip();
        let dy = self.scroll.shown();
        c.set_clip(clip.intersect(fp::studio::rect(0., window_top(), 360., H - 56. - window_top())));
        for block in self.plan() {
            match block {
                Block::Label(text, y) => {
                    studio::label_any(c, f, text, x, y - dy);
                    if text == "Nearby" && self.scanning() && !reduced() {
                        let left = if studio::on() { studio::X + studio::LABEL_IN } else { x + layout::PAD };
                        fpage::spinner(c, left + f.width(fp::t().label, text) + 16., y - dy + 10., 16., fp::g().ink_2, fp::g().chassis);
                    }
                },
                // (9 Dec) in Studio a group with nothing in it says so in one soft line, 28 in (as Wi-Fi's)
                Block::Empty(text, y) if super::studio::on() => {
                    super::studio::note(c, f, text, y - dy);
                }
                Block::Empty(text, y) => f.label(c, fp::t().readout_sm, text, x + layout::PAD, y - dy, fp::g().ink_1),
                Block::List { y, rows, hits, lamps, spin } => {
                    let pressed = self.pressed.and_then(|p| hits.iter().position(|h| *h == Some(p)
                        || matches!((*h, p), (Some(Hit::Bond(i)), Hit::Reconnect(j)) if i == j)));
                    let tops = super::studio::list_any(c, f, x, y - dy, &rows, pressed);
                    for i in 0..rows.len() {
                        let h = super::studio::row_span(&tops, i);
                        fpage::row_lamp(c, x, FULL, tops[i], h, lamps[i]);
                        if let Some(Hit::Bond(j)) = hits[i] {
                            if m.bonds[j].audio && !spin[i] {
                                fp::icon(c, "info", 302., tops[i] + (h - 20.) / 2., 20., fp::b().ink_2);
                            }
                        }
                        if spin[i] && !reduced() {
                            fpage::row_spinner(c, x, FULL, tops[i], h);
                        }
                    }
                }
            }
        }
        c.set_clip(clip);
        self.output.draw(c, f, m);
        fp::home_indicator(c);
        if let Some(d) = self.dialog.as_ref().or(self.closing.as_ref()) {
            d.draw(c, f);
        }
        self.feedback.draw(c, f);
        if let Some(n) = &self.notice {
            n.draw(c, f);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_become_the_page() {
        let mut m = Model::default();
        m.line("ready 00:00:46:76:63:01/p");
        assert!(m.ready);
        // A name in the scan response; an unnamed advertiser is not listed.
        m.line("adv d0:01:02:03:04:05/p -60 4 0409 4d6163");
        m.line("adv d0:01:02:03:04:05/p -60 4 04094d6163");
        m.line("adv c4:00:00:00:00:01/r -40 0 020106");
        m.line("adv e1:00:00:00:00:0b/p -45 4 09094b6579626f617264");
        assert_eq!(m.nearby.iter().map(|n| n.name.as_str()).collect::<Vec<_>>(), ["Keyboard", "Mac"]);
        m.line(&format!("bond e1:00:00:00:00:0b/p hid authenticated {}", "4b6579626f617264"));
        assert_eq!(m.bonds, [Bonded { addr: "e1:00:00:00:00:0b/p".into(), name: "Keyboard".into(), hid: true, audio: false }]);
        assert_eq!(m.nearby.len(), 1, "a bonded device is not offered again");
        m.pairing = Some("d0:01:02:03:04:05/p".into());
        m.line("pair-failed d0:01:02:03:04:05/p 0c");
        assert_eq!((m.pairing.clone(), m.note.as_str(), m.note_bad), (None, "The codes did not match, or you said no.", true));
        m.line("paired d0:01:02:03:04:05/p");
        assert_eq!(m.note, "Paired with Mac");
        m.line("forgot e1:00:00:00:00:0b/p");
        assert!(m.bonds.is_empty());
        m.line("down");
        assert!(!m.ready && m.down && m.nearby.is_empty());
    }

    #[test]
    fn connection_needs_a_negotiated_route_and_is_distinct_from_le() {
        let mut m = Model::default();
        m.line("ready 00:00:46:76:63:01/p");
        m.line("audio scanning on");
        m.line("scanning on");
        m.line("audio found a/p 42756473");
        m.line("audio connecting a/p");
        m.line("audio scanning off");
        assert!(m.le_scan && !m.inquiry && !m.active);
        m.line("audio paired a/p");
        m.line("audio bond a/p 42756473");
        m.line("bond a/p hid authenticated 4b657973");
        assert!(m.nearby.is_empty() && !m.active && m.bonds.len() == 2);
        m.line("audio connected a/p");
        assert!(m.connecting.is_none() && !m.active);
        m.line("audio active a/p");
        assert!(m.active);
        m.line("audio speaker a/p");
        assert!(!m.active && m.connected.is_some());
        m.line("audio disconnected a/p");
        assert!(m.connected.is_none() && m.bonds.len() == 2);
        m.line("audio connecting a/p");
        m.line("audio failed a/p timeout");
        assert!(m.connecting.is_none() && !m.active && m.note_bad);
        m.line("audio forgot a/p");
        assert_eq!(m.bonds.len(), 1);
        assert!(m.bonds[0].hid);
        m.line("down");
        assert!(!m.ready && !m.le_scan);
    }

    #[test]
    fn reduced_motion_commits_the_sheet_feedback_and_forget_dialog_without_travel() {
        let _guard = fp::look::hold_worn();
        fp::look::wear(fp::look::settings_from(&[("form", "studio"), ("reduce", "on"), ("haptics", "off")]));
        let mut m = Model::default();
        assert_eq!(m.local(), "This phone");
        m.wired = true;
        assert_eq!(m.local(), "Wired headphones");
        let mut sheet = output::Picker::new();
        sheet.aim(true, 0.);
        assert!(sheet.visible() && !sheet.rise.moving());
        sheet.aim(false, 0.);
        assert!(!sheet.visible());
        let mut feedback = output::Feedback::default();
        feedback.show();
        assert_eq!(feedback.width.value, 1.);
        feedback.step(violet::frame::time(), false);
        assert_eq!(feedback.width.value, 0.);
        let dialog = Dialog::new("Forget?", "", "Forget", Tone::Fault);
        assert!(!dialog.moving());
        dialog.close();
        assert!(dialog.gone());
    }

    /// SETTINGS_PREVIEW=dir also draws this page (bluetooth-*.rgba).
    #[test]
    fn preview() {
        let Ok(dir) = std::env::var("SETTINGS_PREVIEW") else { return };
        let fonts = Fonts::load();
        let mut app = App::new();
        for l in ["ready 00:00:46:76:63:01/p", "bond e1:00:00:00:00:0b/p hid authenticated 4b6579626f617264",
                  "adv d0:01:02:03:04:05/p -60 4 04094d6163", "adv c0:01:02:03:04:06/r -70 4 0609536570656b"] {
            app.model.line(l);
        }
        let mut c = Canvas::new(violet::W, violet::H);
        for (name, open) in [("bluetooth-list", None), ("bluetooth-device", Some(0))] {
            app.model.open = open;
            app.draw(&mut c, &fonts);
            let bytes: Vec<u8> = c.px.iter().flat_map(|p| [(p >> 16) as u8, (p >> 8) as u8, *p as u8, 255]).collect();
            std::fs::write(format!("{dir}/{name}.rgba"), bytes).unwrap();
        }
    }
}
