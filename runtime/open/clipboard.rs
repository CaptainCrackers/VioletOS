//! The only clipboard. Descriptors never hold pending replies. A real
//! button release or keyboard chord grants one transfer to the current pid.
use super::abi::{EVENT_KEY_DOWN, EVENT_KEY_UP};
use alloc::vec::Vec;

pub const MAX: usize = 16384;
const SELECT: u16 = 1;
const COPY: u16 = 2;
const ALL: u16 = 3;
const CUT: u16 = 4;
const PASTE: u16 = 5;
const UNDO: u16 = 6;
const MORE: u16 = 7;
const HEIGHT: i32 = 120;
// Keep the Studio masks within Open's fixed package window. Decode only
// visible scanlines, once per cell, with no heap allocation during drawing.
fn scanline(action: u16, row: i32, dst: &mut [u8; 144]) {
    const INK: &[u8] = include_bytes!("edit-art.bin");
    let i = ((action as usize - 1) * 84 + row as usize) * 2;
    let mut src = 7 * 84 * 2 + u16::from_le_bytes([INK[i], INK[i + 1]]) as usize;
    let mut x = 0;
    while x < dst.len() {
        let end = x + INK[src] as usize;
        dst[x..end].fill(INK[src + 1]);
        x = end;
        src += 2;
    }
}

#[derive(Default)]
pub struct Clipboard {
    text: Vec<u8>,
    grant: Option<(u32, u16, u64)>,
    mods: u8,
    menu: Option<Menu>,
    dirty: Option<[u32; 4]>,
}

impl Clipboard {
    pub fn issue(&mut self, pid: u32, code: u16, now: u64) {
        self.grant = matches!(code, COPY | ALL | CUT | PASTE).then_some((pid, code, now));
        self.close(now);
    }
    fn consume(&mut self, front: Option<u32>, paste: bool, now: u64) -> bool {
        let Some((pid, code, at)) = self.grant else {
            return false;
        };
        if front != Some(pid) {
            return false;
        }
        self.grant = None;
        (code == PASTE) == paste && now.wrapping_sub(at) < 1_000_000_000
    }
    pub fn write(&mut self, front: Option<u32>, data: &[u8], now: u64) -> bool {
        if !self.consume(front, false, now)
            || data.is_empty()
            || data.len() > MAX
            || core::str::from_utf8(data).is_err()
        {
            return false;
        }
        self.text.fill(0);
        self.text.clear();
        self.text.extend_from_slice(data);
        true
    }
    pub fn read(&mut self, front: Option<u32>, len: usize, now: u64) -> Option<&[u8]> {
        if !self.consume(front, true, now) || len < self.text.len() {
            return None;
        }
        Some(&self.text)
    }
    /// Focus, lock, modal coverage, exec and exit revoke the destination,
    /// never the text. Held modifiers cannot migrate to another app.
    pub fn blur(&mut self) {
        *self = Self {
            text: core::mem::take(&mut self.text),
            ..Self::default()
        };
    }
    pub fn key(&mut self, kind: u16, code: u16) -> Option<u16> {
        if !matches!(kind, EVENT_KEY_DOWN | EVENT_KEY_UP) || code & 0xff00 != 0x100 {
            return None;
        }
        let usage = code & 255;
        if (0xe0..=0xe7).contains(&usage) {
            let bit = 1 << (usage - 0xe0);
            if kind == EVENT_KEY_DOWN {
                self.mods |= bit;
            } else {
                self.mods &= !bit;
            }
            return None;
        }
        if kind != EVENT_KEY_DOWN {
            return None;
        }
        self.grant = None;
        if self.mods & 0x99 == 0 || self.mods & 0x44 != 0 {
            return None;
        }
        match (usage, self.mods & 0x22 != 0) {
            (4, false) => Some(SELECT),
            (6, false) => Some(COPY),
            (6, true) => Some(ALL),
            (27, false) => Some(CUT),
            (25, false) => Some(PASTE),
            (29, false) => Some(UNDO),
            _ => None,
        }
    }
    pub fn open(&mut self, mask: u16, anchor: [i32; 4], reduced: bool, now: u64) -> bool {
        if self.menu.as_ref().is_some_and(|m| m.held.is_some()) {
            return false;
        }
        let Some(mut next) = Menu::new(mask, anchor, reduced, now) else {
            return false;
        };
        if let Some(last) = self.menu.take() {
            self.damage(last.bounds());
            if !reduced {
                next.start = last.sample(now);
            }
        }
        self.grant = None;
        self.damage(next.bounds());
        self.menu = Some(next);
        true
    }
    pub fn close(&mut self, now: u64) {
        if let Some(m) = self.menu.as_mut().filter(|m| !m.closing) {
            m.start = m.sample(now);
            m.since = now;
            m.next = Some(now);
            m.closing = true;
            m.held = None;
            let b = m.bounds();
            self.damage(b);
        }
    }
    pub fn cancel_contact(&mut self) {
        let Some(m) = &mut self.menu else { return };
        if m.held.take().is_some() {
            let b = m.bounds();
            self.damage(b);
        }
    }
    /// Only Display's reports. A gesture, app event, lost lift or benchmark
    /// injection must never substitute for a tap. Some(0) consumes a press.
    pub fn touch(&mut self, x: i32, y: i32, down: bool, held_by_app: bool, now: u64) -> Option<u16> {
        if held_by_app {
            return None;
        } // lift of the initial long press
        if down {
            self.grant = None;
        }
        let m = self.menu.as_mut().filter(|m| !m.closing)?;
        let b = m.bounds();
        let hit = m.hit(x, y);
        if let Some((code, inside)) = m.held {
            if !down {
                let release = if (x, y) == (0, 0) { inside } else { hit == Some(code) };
                m.held = None;
                self.damage(b);
                return Some(if release { code } else { 0 });
            }
            if inside != (hit == Some(code)) {
                m.held = Some((code, !inside));
                self.damage(b);
            }
            return Some(0);
        }
        if !down {
            return None;
        }
        if let Some(code) = hit {
            // A repositioned button cannot claim a tap before its label appears.
            let ready = m.visible_at.is_some_and(|at| now.saturating_sub(at) >= 65_000_000);
            m.held = Some((if ready { code } else { 0 }, ready));
            self.damage(b);
            return Some(0);
        }
        self.close(now);
        None
    }
    fn damage(&mut self, b: [u32; 4]) {
        self.dirty = Some(
            self.dirty
                .map_or(b, |a| [a[0].min(b[0]), a[1].min(b[1]), a[2].max(b[2]), a[3].max(b[3])]),
        );
    }
    pub fn deadline(&self) -> Option<u64> {
        self.menu.as_ref().and_then(|m| m.next)
    }
    pub fn tick(&mut self, now: u64) -> Option<[u32; 4]> {
        if let Some(m) = self.menu.as_mut().filter(|m| m.next.is_some_and(|t| t <= now)) {
            let b = m.bounds();
            let done = m.reduced || now.saturating_sub(m.since) >= if m.closing { 160_000_000 } else { 370_000_000 };
            m.next = (!done).then_some(now + 8_333_333);
            m.progress = if done { 1. } else { m.sample(now).0 };
            if done && m.closing {
                self.menu = None;
            }
            self.damage(b);
        }
        self.dirty.take()
    }
    /// Composite the system-owned menu after copying app pixels. Never trust
    /// a drawing or a hit-test supplied by an app for the Paste button.
    pub fn draw(&mut self, clip: [u32; 4], now: u64, mut pixel: impl FnMut(usize, usize, u32, u32)) {
        let Some(m) = &mut self.menu else { return };
        let p = m.progress.clamp(0., 1.);
        if p <= 0. {
            return;
        }
        // iOS 27 UITextView recording: 52 of 320 points on the first
        // visible frame. Keep a 120 px hit target around the compact pill.
        let scale = 0.16 + 0.84 * m.progress.clamp(0., 1.01);
        let w = (m.width as f32 * scale + 0.5) as i32;
        let h = (100. * (0.62 + 0.38 * p) + 0.5) as i32;
        let x = m.left + ((m.origin - m.left) as f32 * (1. - scale)) as i32;
        let gap = (10. * p + 0.5) as i32;
        let y = if m.above { m.top + HEIGHT - h - gap } else { m.top + gap };
        let [x0, y0, x1, y1] = clip.map(|a| a as i32);
        if x0 <= x && x1 >= x + w && y0 <= y && y1 >= y + h && p >= 0.8 && m.visible_at.is_none() {
            m.visible_at = Some(now);
        }
        let r = h.min(w) / 2;
        for j in y.max(y0)..(y + h).min(y1) {
            let row = (j - y) * 100 / h;
            let dy = (j - y).max(h - 1 - (j - y)) - (h - 1 - r);
            let mut col = 0;
            let mut decoded = 0;
            let mut mask = [0u8; 144];
            for i in x.max(x0)..(x + w).min(x1) {
                let dx = (i - x).max(w - 1 - (i - x)) - (w - 1 - r);
                let edge = if dx > 0 && dy > 0 {
                    ((r * r + r - dx * dx - dy * dy) * 128 / r).clamp(0, 256)
                } else {
                    256
                };
                if edge == 0 {
                    continue;
                }
                let u = (i - x) * m.width / w;
                while col + 1 < m.count && u >= m.cells[col].1 {
                    col += 1;
                }
                let (action, right) = m.cells[col];
                let left = if col == 0 { 0 } else { m.cells[col - 1].1 };
                let bg = if m.held == Some((action, true)) { 224 } else { 240 };
                let (a, b) = (u - (left + right) / 2 + 72, row - 8);
                let ink = if (0..144).contains(&a) && (0..84).contains(&b) {
                    if action != decoded {
                        scanline(action, b, &mut mask);
                        decoded = action;
                    }
                    mask[a as usize] as u32
                } else {
                    0
                };
                let tone = if col > 0 && u - left < 2 && (26..74).contains(&row) {
                    216
                } else {
                    bg * (255 - ink) / 255
                };
                pixel(i as usize, j as usize, tone, (edge as f32 * p) as u32);
            }
        }
    }
}
struct Menu {
    cells: [(u16, i32); 7],
    count: usize,
    left: i32,
    top: i32,
    width: i32,
    origin: i32,
    above: bool,
    held: Option<(u16, bool)>,
    visible_at: Option<u64>,
    since: u64,
    next: Option<u64>,
    start: (f32, f32),
    progress: f32,
    reduced: bool,
    closing: bool,
}
impl Menu {
    fn new(mask: u16, [l, t, r, b]: [i32; 4], reduced: bool, now: u64) -> Option<Self> {
        if l < 0 || l > r || r > 720 || t < 0 || t > b || b > 1600 || mask & !0xfe != 0 {
            return None;
        }
        // Leave the Studio title and back button clear on first-line
        // selections. Prefer the top edge for long, screen-filling ranges.
        let room_below = b + 18 + HEIGHT <= 1488;
        let above = t >= 160 + 18 + HEIGHT || (!room_below && t >= 48 + 18 + HEIGHT);
        let top = if above { t - 18 - HEIGHT } else { b + 18 };
        if top + HEIGHT > 1488 {
            return None;
        }
        let mut cells = [(0, 0); 7];
        let mut width = 0;
        let mut count = 0;
        let mut ordered = [CUT, COPY, PASTE, SELECT, ALL, UNDO, MORE];
        if mask & (1 << COPY) == 0 {
            ordered = [SELECT, ALL, PASTE, UNDO, MORE, CUT, COPY];
        }
        for code in ordered {
            if mask & (1 << code) == 0 {
                continue;
            }
            width += match code {
                SELECT => 148,
                ALL => 144,
                CUT if mask.count_ones() >= 6 => 84,
                _ if mask.count_ones() >= 6 => 104,
                _ => 120,
            };
            if width > 688 {
                return None;
            }
            cells[count] = (code, width);
            count += 1;
        }
        if count == 0 {
            return None;
        }
        let origin = (l + r) / 2;
        let left = (origin - width / 2).clamp(16, 704 - width);
        Some(Self {
            cells,
            count,
            left,
            top,
            width,
            origin: origin.clamp(left, left + width),
            above,
            held: None,
            visible_at: None,
            since: now,
            next: Some(now),
            start: (0., 6.),
            progress: 0.,
            reduced,
            closing: false,
        })
    }
    fn bounds(&self) -> [u32; 4] {
        [self.left - 8, self.top, self.left + self.width + 8, self.top + HEIGHT].map(|a| a as u32)
    }
    fn hit(&self, x: i32, y: i32) -> Option<u16> {
        if x < self.left || !(self.top..self.top + HEIGHT).contains(&y) {
            return None;
        }
        // The rectangular corners of a floating pill belong to the
        // underlying app. An invisible corner must never grant a Paste.
        let edge_x = (x - self.left).min(self.left + self.width - 1 - x);
        let edge_y = (y - self.top).min(self.top + HEIGHT - 1 - y);
        if edge_x < 0 || (50 - edge_x).max(0).pow(2) + (60 - edge_y).pow(2) > 60 * 60 {
            return None;
        }
        self.cells[..self.count]
            .iter()
            .find(|c| x - self.left < c.1)
            .map(|c| c.0)
    }
    fn sample(&self, now: u64) -> (f32, f32) {
        let target = if self.closing { 0. } else { 1. };
        if self.reduced || self.next.is_none() {
            return (target, 0.);
        }
        let dt = now.saturating_sub(self.since) as f32 * 1e-9;
        let (x, v) = super::app_motion::edit_spring(self.start.0 - target, self.start.1, dt, self.closing);
        (x + target, v)
    }
}
