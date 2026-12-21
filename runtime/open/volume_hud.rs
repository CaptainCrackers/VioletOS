//! Compact system volume control. Time is monotonic nanoseconds. The only input to
//! the meter is a level confirmed by Audio. A spring can move ink past an end,
//! but cannot send an out-of-range level to the speaker.
use crate::protocol::{VOLUME_DELAY_MS, VOLUME_MAX, VOLUME_REPEAT_MS};

const MS: u64 = 1_000_000;
const MAX: f32 = VOLUME_MAX as f32;
const DWELL: u64 = 1450 * MS;
const FRAME: u64 = 16 * MS;
const TOP: f32 = 384.;
const BOTTOM: f32 = 614.;
const MID: f32 = (TOP + BOTTOM) / 2.;
const CENTER: f32 = 15.;
const RADIUS: f32 = 7.;
// Moto G Play (2024) has a right-hand rocker with power below it.
// Use the same geometry on the emulator, in 720-wide display coordinates.
const WIDTH: u32 = 720;
pub const METER: [u32; 4] = [WIDTH - 52, 290, WIDTH, 680];
pub const POWER: [u32; 4] = [WIDTH - 14, 680, WIDTH, 900];

#[derive(Default, Copy, Clone, Debug, PartialEq)]
struct Spring {
    x: f32,
    v: f32,
}
impl Spring {
    // Retarget without resetting velocity. Bounded substeps keep the response
    // the same through a late frame or a burst of input between frames.
    fn advance(&mut self, target: f32, dt: u64, omega: f32, damping: f32) {
        if self.x == target && self.v == 0. { return; }
        if dt < 500 * MS {
            let mut remaining = dt;
            while remaining != 0 {
                let step = remaining.min(2 * MS);
                let s = step as f32 * 1e-9;
                self.v += s * (omega * omega * (target - self.x) - 2. * damping * omega * self.v);
                self.x += s * self.v;
                remaining -= step;
            }
            if (self.x - target).abs() > 0.0003 || self.v.abs() > 0.01 { return; }
        }
        *self = Spring { x: target, v: 0. };
    }
}

#[derive(Clone, Copy, Default, PartialEq)]
pub struct Frame {
    reveal: f32,
    fill: f32,
    stretch: f32,
    up: f32,
    down: f32,
    power: f32,
}
impl Frame {
    pub fn meter(&self) -> bool { self.reveal > 0. || self.up > 0. || self.down > 0. }
    pub fn power(&self) -> bool { self.power > 0. }
    pub fn visible(&self) -> bool { self.meter() || self.power() }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Action {
    Step(i8),
    Set(u32),
}
#[derive(Clone, Copy)]
enum Contact {
    Button(i32),
    Slider,
}

#[derive(Default)]
pub struct Hud {
    level: Option<u32>,
    serial: u32,
    physical: u8,
    virtual_dir: i8,
    repeat: u64,
    watchdog: u64,
    power: bool,
    contact: Option<Contact>,
    drag: Option<f32>,
    pressure: f32,
    held_since: u64,
    held_limit: bool,
    last_tick: Option<u64>,
    hide_at: u64,
    pulse_until: [u64; 2],
    last: u64,
    pub next_poll: u64,
    pub next_frame: u64,
    pub reduce: bool,
    reveal: Spring,
    fill: Spring,
    stretch: Spring,
    edges: [Spring; 3],
    pub frame: Frame,
}

impl Hud {
    pub fn captured(&self) -> bool { self.contact.is_some() }
    pub fn level(&self) -> Option<u32> { self.level }
    fn held(&self) -> bool { self.physical != 0 || self.virtual_dir != 0 || self.captured() }
    pub fn power(&mut self, down: bool) {
        if self.power != down {
            self.power = down;
            self.next_frame = 0;
        }
    }
    fn pulse(&mut self, dir: i8, now: u64) {
        self.pulse_until[usize::from(dir < 0)] = now + 92 * MS;
        self.next_frame = 0;
    }
    fn release(&mut self, now: u64) {
        self.virtual_dir = 0;
        self.drag = None;
        self.pressure = 0.;
        self.hide_at = now + DWELL;
        self.next_frame = 0;
    }
    pub fn key(&mut self, dir: i8, action: u32, now: u64) -> Option<Action> {
        match action {
            0 if self.virtual_dir == dir => self.release(now),
            1 | 2 => {
                if action == 1 && self.virtual_dir == dir { return None; }
                self.held_since = now;
                self.held_limit = false;
                self.virtual_dir = if action == 1 { dir } else { 0 };
                self.repeat = now + VOLUME_DELAY_MS as u64 * MS;
                self.watchdog = now + 10_000 * MS;
                self.pulse(dir, now);
                return Some(Action::Step(dir));
            }
            _ => {}
        }
        None
    }
    pub fn repeating(&mut self, now: u64) -> Option<Action> {
        if self.virtual_dir != 0 && now >= self.watchdog {
            self.release(now);
        }
        if self.virtual_dir == 0 || now < self.repeat { return None; }
        self.repeat = now + VOLUME_REPEAT_MS as u64 * MS;
        let dir = self.virtual_dir;
        if self.level == Some(if dir > 0 { VOLUME_MAX } else { 0 }) { return None; }
        Some(Action::Step(dir))
    }

    /// Only the emulator gets virtual rockers, in the outermost strip.
    /// A contact begun elsewhere is never stolen. A held key can slide into
    /// the meter. The grab target is wider than the ink at every scale.
    pub fn touch(&mut self, x: i32, y: i32, down: bool, emulated: bool, now: u64) -> (bool, Option<Action>) {
        if !down {
            if self.contact.take().is_none() { return (false, None); }
            self.release(now);
            return (true, None);
        }
        let x = (WIDTH as i32 - 1).saturating_sub(x);
        match self.contact {
            None if emulated && (0..14).contains(&x) && (360..630).contains(&y) => {
                self.contact = Some(Contact::Button(y));
                return (true, self.key(if y < MID as i32 { 1 } else { -1 }, 1, now));
            }
            None if self.frame.reveal > 0.15 && (0..78).contains(&x)
                && (TOP as i32 - 24..BOTTOM as i32 + 24).contains(&y) => {}
            None => return (false, None),
            Some(Contact::Button(start)) if (y - start).abs() < 15 => return (true, None),
            _ => {}
        }
        self.virtual_dir = 0;
        self.contact = Some(Contact::Slider);
        let raw = (BOTTOM - y as f32) / (BOTTOM - TOP);
        let value = raw.clamp(0., 1.);
        let excess = raw - value;
        self.pressure = excess * 44. / (0.27 + excess.abs());
        self.drag = Some(value);
        self.next_frame = 0;
        let level = (value * MAX + 0.5) as u32;
        (true, (self.level != Some(level)).then_some(Action::Set(level)))
    }
    /// Observe an Audio snapshot or an acknowledged write. The first sample
    /// seeds the meter silently. A physical press still registers at 0 or 15.
    pub fn observe(&mut self, level: u32, tail: [u8; 8], local: Option<Action>, now: u64) -> Option<&'static str> {
        let level = level.min(VOLUME_MAX);
        let serial = u32::from_le_bytes(tail[..4].try_into().unwrap());
        let old = self.level.replace(level);
        let step = self.serial != serial;
        self.serial = serial;
        let held = tail[4] & 3;
        let first = self.physical != held;
        if first {
            self.physical = held;
            self.held_limit = false;
            self.held_since = now;
            if held == 0 { self.hide_at = now + DWELL; }
            self.next_frame = 0;
        }
        if old.is_none() && local.is_none() && held == 0 {
            self.fill.x = level as f32 / MAX;
            return None;
        }
        let changed = old != Some(level);
        if !changed && !step && local.is_none() { return None; }
        let dir = match local {
            Some(Action::Step(d)) => d,
            _ if step => if tail[5] == 1 { 1 } else { -1 },
            _ => 0,
        };
        if step && (first || held == 0) { self.pulse(dir, now); }
        if self.reveal.x <= 0. && self.hide_at <= now {
            self.fill.x = old.unwrap_or(level) as f32 / MAX;
            self.fill.v = 0.;
        }
        self.hide_at = now + DWELL;
        self.next_frame = 0;
        let limit = level == 0 || level == VOLUME_MAX;
        if step && !changed && !first && held != 0 { return None; }
        if limit && dir != 0 && !self.reduce {
            self.held_limit = self.held() && now.saturating_sub(self.held_since) >= VOLUME_DELAY_MS as u64 * MS;
            self.stretch.v = dir as f32 * if self.held_limit { 1630. } else { 860. };
        }
        if dir == 0 && !matches!(local, Some(Action::Set(_))) { return None; }
        let boundary = limit || matches!(old, Some(0 | VOLUME_MAX));
        // An ERM needs time to coast between signals during a fast sweep.
        // Keep the boundary signal even if a previous tick is still ringing.
        if !boundary && self.last_tick.is_some_and(|at| now.saturating_sub(at) < 80 * MS) {
            return None;
        }
        self.last_tick = Some(now);
        Some(if boundary { "commit" } else { "tick" })
    }

    pub fn starting(&self, now: u64) -> bool {
        self.power || self.held() || now < self.hide_at
    }

    pub fn advance(&mut self, now: u64) -> Frame {
        let dt = now.saturating_sub(self.last);
        self.last = now;
        self.next_frame = if now.saturating_sub(self.next_frame) < FRAME {
            self.next_frame + FRAME
        } else {
            now + FRAME
        };
        let show = self.held() || now < self.hide_at;
        let target = if show { 1. } else { 0. };
        let level = self.level.unwrap_or(0) as f32 / MAX;
        let fill = self.drag.unwrap_or(level);
        let buttons = [
            self.physical == 1 || self.virtual_dir > 0 || now < self.pulse_until[0],
            self.physical == 2 || self.virtual_dir < 0 || now < self.pulse_until[1],
            self.power,
        ];
        if self.reduce {
            self.reveal = Spring { x: target, v: 0. };
            self.fill = Spring { x: fill, v: 0. };
            self.stretch = Spring::default();
        } else {
            self.reveal.advance(target, dt, if show { 32. } else { 26. }, if show { 0.69 } else { 0.93 });
            if self.drag.is_some() {
                self.fill = Spring { x: fill, v: 0. };
            } else {
                self.fill.advance(fill, dt, 43., 0.74);
            }
            // A hold begun at the limit has no further level deltas. Give
            // it one stronger rebound at key-repeat onset, never a loop.
            if !self.held_limit && self.held() && self.drag.is_none()
                && now.saturating_sub(self.held_since) >= VOLUME_DELAY_MS as u64 * MS
            {
                let pressing_up = self.physical == 1 || self.virtual_dir > 0;
                let pressing_down = self.physical == 2 || self.virtual_dir < 0;
                if (pressing_up && level == 1.) || (pressing_down && level == 0.) {
                    self.held_limit = true;
                    self.stretch.v = if pressing_up { 1630. } else { -1630. };
                }
            }
            self.stretch.advance(self.pressure, dt, 32., 0.58);
        }
        for (s, active) in self.edges.iter_mut().zip(buttons) {
            if self.reduce { *s = Spring::default(); }
            else { s.advance(if active { 1. } else { 0. }, dt, if active { 47. } else { 33. }, 0.72); }
        }
        let reveal = self.reveal.x.max(0.);
        self.frame = Frame {
            reveal: if reveal < 0.003 { 0. } else { reveal },
            fill: self.fill.x.clamp(0., 1.),
            stretch: self.stretch.x.clamp(-46., 46.),
            up: self.edges[0].x.max(0.),
            down: self.edges[1].x.max(0.),
            power: self.edges[2].x.max(0.),
        };
        self.frame
    }
}

// Alpha over opaque BGRA. The backing pixels are always freshly copied
// from the app, never last frame's volume control.
#[inline]
fn over(dst: u32, src: u32, coverage: f32) -> u32 {
    let a = (coverage.clamp(0., 1.) * 256. + 0.5) as u32;
    let mix = |mask: u32| ((src & mask) * a + (dst & mask) * (256 - a)) >> 8 & mask;
    0xff000000u32 | mix(0xff00ff) | mix(0xff00)
}

fn bulge(y: f32, center: f32, flat: f32) -> f32 {
    let u = (1. - ((y - center).abs() - flat) / 40.).clamp(0., 1.);
    8.5 * u * u * (3. - 2. * u)
}

impl Frame {
    /// Clip to just the freshly presented columns. No scratch surface or
    /// allocation, and no read outside the damage rectangle.
    pub fn paint(&self, row: &mut [u32], x0: u32, y: u32) {
        let y = y as f32 + 0.5;
        let x1 = x0 + row.len() as u32;
        if self.reveal > 0. && x1 > METER[0] {
            self.paint_meter(row, x0, x1, y);
        }
        // The compressed bezel occludes the meter as it slides into view.
        // This keeps the outer contour continuous even on a fast reversal.
        let extent = (bulge(y, 427., 40.) * self.up)
            .max(bulge(y, 572., 40.) * self.down)
            .max(bulge(y, 790., 70.) * self.power);
        if extent > 0. {
            for x in x0.max(WIDTH - 14)..x1.min(WIDTH) {
                let px = &mut row[(x - x0) as usize];
                *px = over(*px, 0, extent - (WIDTH - 1 - x) as f32);
            }
        }
    }

    fn paint_meter(&self, row: &mut [u32], x0: u32, x1: u32, y: f32) {
        let p = self.reveal;
        let opacity = (p * 1.7).min(1.);
        let nudge = self.up.max(self.down);
        let cy = (self.down - self.up) * 7.;
        let cx = WIDTH as f32 - CENTER - nudge * 8.5 + (1. - p) * (CENTER + RADIUS + 2.);
        let r = RADIUS - self.stretch.abs() * 0.036;
        // Stretch only the active end. The opposite end stays planted.
        let top = TOP + cy + (1. - p) * 48. - self.stretch.max(0.);
        let bottom = BOTTOM + cy - (1. - p) * 48. - self.stretch.min(0.);
        let dy = (top + r - y).max(y - bottom + r).max(0.);
        if dy > r + 12. { return; }
        let fraction = (y - (bottom - (bottom - top) * self.fill) + 0.5).clamp(0., 1.);
        for x in x0.max(METER[0])..x1.min(WIDTH) {
            let dx = x as f32 + 0.5 - cx;
            let d2 = dx * dx + dy * dy;
            if d2 > (r + 12.) * (r + 12.) { continue; }
            let px = &mut row[(x - x0) as usize];
            let shadow = (1. - d2 / ((r + 12.) * (r + 12.))).max(0.);
            *px = over(*px, 0, opacity * 0.135 * shadow * shadow);
            // Squared distance normalized to a one-pixel antialiased rim.
            let coverage = (0.5 + (r * r - d2) / (2. * r)).clamp(0., 1.);
            if coverage > 0. {
                let glass = over(*px, 0x444448, 0.73);
                let meter = over(glass, 0xffffff, fraction);
                *px = over(*px, meter, coverage * opacity);
            }
        }
    }
}
