//! Compact system volume control. Time is monotonic nanoseconds. The only input to
//! the meter is a level confirmed by Audio. A spring can move ink past an end,
//! but cannot send an out-of-range level to the speaker.
use crate::protocol::{volume_repeat_ms, VOLUME_DELAY_MS, VOLUME_MAX};
use super::app_motion::{math, spring_at, tokens};
use tokens::spring::{PRESS, SNAP};

// The generated Studio constants also refer to the app library's spring
// constructor. Supply its no_std equivalent here, without std::time::Instant.
mod spring {
    use super::tokens::Spring;
    pub const fn spring(response: f32, damping_ratio: f32) -> Spring {
        Spring { response, damping_ratio, stiffness: 0., damping: 0. }
    }
}
#[path = "../../apps/lib/violet/src/faceplate/interactions.rs"]
mod interactions;
use interactions::studio_slider as studio;
use spring::spring as preset;

const MS: u64 = 1_000_000;
const MAX: f32 = VOLUME_MAX as f32;
const DWELL: u64 = 1450 * MS;
const PULL: f32 = 34.;
const THIN: f32 = 4.5;
const LOADING: tokens::Spring = preset(0.40, 0.87);
const RELEASE: tokens::Spring = preset(0.36, 0.70);
const HIDE: tokens::Spring = preset(0.25, 0.93);
const SWEEP: tokens::Spring = preset(0.225, 0.95);
const MID: f32 = 499.;
const BAR_HEIGHT: f32 = 246.;
const TOP: f32 = MID - BAR_HEIGHT * 0.5;
const BOTTOM: f32 = MID + BAR_HEIGHT * 0.5;
const CENTER: f32 = 15.;
const BAR_WIDTH: f32 = 14.;
const SHADOW_REACH: f32 = 10.;
const SHADOW_DROP: f32 = 1.5;
const SHADOW_ALPHA: f32 = 0.065;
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
    // Evaluate the same analytic solution as the system's gestures. The
    // current speed survives re-grabs, key reversals and uneven frame times.
    fn advance(&mut self, target: f32, dt: u64, spring: &tokens::Spring) {
        if self.x == target && self.v == 0. { return; }
        if dt < 500 * MS {
            let (d, v) = spring_at(spring, self.x - target, self.v, dt as f32 * 1e-9);
            if d.abs() > 0.0003 || v.abs() > 0.01 {
                self.x = target + d;
                self.v = v;
                return;
            }
        }
        *self = Spring { x: target, v: 0. };
    }
}

#[derive(Clone, Copy, Default, PartialEq)]
pub struct Frame {
    reveal: f32,
    fill: f32,
    pull: [f32; 2],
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
    Grab(i32, u64),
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
    repeats: u8,
    hide_at: u64,
    pulse_until: [u64; 2],
    last: u64,
    pub next_poll: u64,
    pub next_frame: u64,
    pub reduce: bool,
    reveal: Spring,
    fill: Spring,
    pull: [Spring; 2],
    edges: [Spring; 3],
    pub frame: Frame,
}

impl Hud {
    pub fn captured(&self) -> bool { self.contact.is_some() }
    pub fn level(&self) -> Option<u32> { self.level }

    pub fn poll_interval(&self) -> u64 {
        if self.physical != 0 { 6 * MS } else { 16 * MS }
    }
    fn held(&self) -> bool { self.physical != 0 || self.virtual_dir != 0 || self.captured() }
    pub fn power(&mut self, down: bool) {
        if self.power != down {
            self.power = down;
            self.next_frame = 0;
        }
    }
    fn pulse(&mut self, dir: i8, now: u64) {
        self.pulse_until[usize::from(dir < 0)] = now + 92 * MS;
        if !self.frame.visible() { self.next_frame = 0; }
    }
    fn release(&mut self, now: u64) {
        self.virtual_dir = 0;
        self.drag = None;
        self.pressure = 0.;
        self.hide_at = now + DWELL;
    }
    pub fn key(&mut self, dir: i8, action: u32, now: u64) -> Option<Action> {
        match action {
            0 if self.virtual_dir == dir => self.release(now),
            1 | 2 => {
                if action == 1 && self.virtual_dir == dir { return None; }
                self.held_since = now;
                self.repeats = 0;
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
        if let Some(Contact::Grab(y, began)) = self.contact {
            if now < began + 170 * MS { return None; }
            self.contact = Some(Contact::Button(y));
            return self.key(if y < MID as i32 { 1 } else { -1 }, 1, began);
        }
        if self.virtual_dir != 0 && !self.captured() && now >= self.watchdog {
            self.release(now);
        }
        if self.virtual_dir == 0 || now < self.repeat { return None; }
        let interval = volume_repeat_ms(self.repeats) as u64 * MS;
        self.repeats = self.repeats.saturating_add(1);
        self.repeat = now + interval - (now - self.repeat).min(4 * MS);
        let dir = self.virtual_dir;
        if self.level == Some(if dir > 0 { VOLUME_MAX } else { 0 }) { return None; }
        Some(Action::Step(dir))
    }

    /// The bezel simulates hardware on QEMU. Once visible, a stationary
    /// press on the bar itself also repeats. A vertical pull takes over
    /// that same contact without another button press.
    pub fn touch(&mut self, x: i32, y: i32, down: bool, emulated: bool, now: u64) -> (bool, Option<Action>) {
        if !down {
            let Some(contact) = self.contact.take() else { return (false, None); };
            self.release(now);
            if let Contact::Grab(y, _) = contact {
                return (true, self.key(if y < MID as i32 { 1 } else { -1 }, 2, now));
            }
            return (true, None);
        }
        let x = (WIDTH as i32 - 1).saturating_sub(x);
        let seam = BOTTOM - BAR_HEIGHT * self.frame.fill;
        match self.contact {
            // A grab on the fill boundary may become a drag. Wait for
            // intent so picking up a quiet slider never briefly mutes it.
            None if self.frame.reveal > 0.15 && (12..34).contains(&x)
                && (seam - y as f32).abs() <= 20. && (y - MID as i32).abs() > 25 => {
                self.contact = Some(Contact::Grab(y, now));
                return (true, None);
            }
            None if (emulated && (0..20).contains(&x) && (360..630).contains(&y))
                || (self.frame.reveal > 0.15 && (0..34).contains(&x)
                    && (360..630).contains(&y) && (y - MID as i32).abs() > 25) => {
                self.contact = Some(Contact::Button(y));
                return (true, self.key(if y < MID as i32 { 1 } else { -1 }, 1, now));
            }
            None if self.frame.reveal > 0.15 && (0..78).contains(&x)
                && (TOP as i32 - 24..BOTTOM as i32 + 24).contains(&y) => {}
            None => return (false, None),
            Some(Contact::Button(start) | Contact::Grab(start, _)) if y.abs_diff(start) < 12 => return (true, None),
            _ => {}
        }
        self.virtual_dir = 0;
        self.contact = Some(Contact::Slider);
        let raw = (BOTTOM - y as f32) / BAR_HEIGHT;
        let value = raw.clamp(0., 1.);
        let excess = raw - value;
        let over = excess * BAR_HEIGHT;
        self.pressure = over.signum() * PULL
            * (1. - math::expf(-over.abs() / studio::stretch::REACH));
        self.drag = Some(value);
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
            self.held_since = now;
            if held == 0 { self.hide_at = now + DWELL; }
            if !self.frame.visible() { self.next_frame = 0; }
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
        // Every confirmed step gets a cue, including consecutive repeats.
        // Continued pressure on an end stop changes the shape, never the motor.
        if !changed && step && !first && held != 0 { return None; }
        if dir == 0 && !matches!(local, Some(Action::Set(_))) { return None; }
        Some(if level == 0 || level == VOLUME_MAX { "commit" } else { "tick" })
    }

    pub fn deadline(&self, now: u64) -> Option<u64> {
        if !self.frame.visible() && !self.starting(now) { return None; }
        let mut date = self.next_frame;
        if self.virtual_dir != 0 { date = date.min(self.repeat); }
        if self.physical != 0 { date = date.min(self.next_poll); }
        Some(date)
    }

    pub fn starting(&self, now: u64) -> bool {
        self.power || self.held() || now < self.hide_at
    }

    #[cfg(test)]
    pub fn advance(&mut self, now: u64) -> Frame {
        self.advance_panel(now, 16_666_667)
    }

    pub fn advance_panel(&mut self, now: u64, period: u64) -> Frame {
        let dt = now.saturating_sub(self.last);
        self.last = now;
        // Keep a regular frame clock across audio acknowledgements. Never
        // manufacture multiple catch-up frames when a scanout was missed.
        self.next_frame = if self.next_frame != 0 && now >= self.next_frame && now - self.next_frame < period / 2 {
            self.next_frame + period
        } else {
            now + period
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
            self.pull = [Spring::default(); 2];
        } else {
            self.reveal.advance(target, dt, if show { &SNAP } else { &HIDE });
            let long = now.saturating_sub(self.held_since) >= VOLUME_DELAY_MS as u64 * MS;
            if self.drag.is_some() {
                self.fill = Spring { x: fill, v: 0. };
            } else {
                self.fill.advance(fill, dt, if long && self.held() { &SWEEP } else { &PRESS });
            }
            // The two caps have independent displacement and velocity. A
            // rebound through zero compresses the same cap, never the other.
            for (end, s) in self.pull.iter_mut().enumerate() {
                let held = if end == 0 { self.physical == 1 || self.virtual_dir > 0 }
                           else { self.physical == 2 || self.virtual_dir < 0 };
                let at_limit = level == if end == 0 { 1. } else { 0. };
                let goal = if self.drag.is_some() {
                    (if end == 0 { self.pressure } else { -self.pressure }).max(0.)
                } else if held && long && at_limit {
                    PULL
                } else if buttons[end] && at_limit {
                    5.
                } else {
                    0.
                };
                let response = if goal == 0. { &RELEASE }
                    else if self.drag.is_some() || goal < PULL { &PRESS }
                    else { &LOADING };
                s.advance(goal, dt, response);
            }
        }
        for (s, active) in self.edges.iter_mut().zip(buttons) {
            if self.reduce { *s = Spring::default(); }
            else { s.advance(if active { 1. } else { 0. }, dt, if active { &PRESS } else { &SNAP }); }
        }
        let reveal = self.reveal.x.max(0.);
        self.frame = Frame {
            reveal: if reveal < 0.003 { 0. } else { reveal },
            fill: self.fill.x.clamp(0., 1.),
            pull: self.pull.map(|s| s.x.clamp(-5., PULL + 2.)),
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
        let cx = WIDTH as f32 - CENTER - nudge * 8.5 + (1. - p) * (CENTER + BAR_WIDTH * 0.5 + 2.);
        let tension = ((self.pull[0] + self.pull[1]) / PULL).clamp(-0.10, 1.);
        let width = BAR_WIDTH - THIN * tension;
        // Studio's 23/56 slider radius, scaled with the narrowing cross
        // section. The face has a short flat cap even at full extension.
        let r = width * studio::CORNER / studio::HEIGHT;
        let flat = width * 0.5 - r;
        // Stretch only the active end. The opposite end stays planted.
        let top = TOP + cy + (1. - p) * 48. - self.pull[0];
        let bottom = BOTTOM + cy - (1. - p) * 48. + self.pull[1];
        let cap_distance = |v: f32| (top + r - v).max(v - bottom + r).max(0.);
        let dy = cap_distance(y);
        let shadow_dy = cap_distance(y - SHADOW_DROP);
        let outer = r + SHADOW_REACH;
        if shadow_dy >= outer { return; }
        // Measure falloff from the moving rim so the shadow doesn't get
        // darker as the bar narrows. Keep the face and its fill unshifted.
        let span_inv = 1. / (outer * outer - r * r);
        let fraction = (y - (bottom - (bottom - top) * self.fill) + 0.5).clamp(0., 1.);
        for x in x0.max(METER[0])..x1.min(WIDTH) {
            let dx = ((x as f32 + 0.5 - cx).abs() - flat).max(0.);
            let shadow_d2 = dx * dx + shadow_dy * shadow_dy;
            if shadow_d2 >= outer * outer { continue; }
            let px = &mut row[(x - x0) as usize];
            let fade = 1. - (shadow_d2 - r * r).max(0.) * span_inv;
            *px = over(*px, 0, opacity * SHADOW_ALPHA * fade * fade * fade);
            // Squared distance normalized to a one-pixel antialiased rim.
            let d2 = dx * dx + dy * dy;
            let coverage = (0.5 + (r * r - d2) / (2. * r)).clamp(0., 1.);
            if coverage > 0. {
                let glass = over(*px, 0x444448, 0.73);
                let meter = over(glass, 0xffffff, fraction);
                *px = over(*px, meter, coverage * opacity);
            }
        }
    }
}
