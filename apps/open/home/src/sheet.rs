//! Home's power sheet, which the held power key brings up (runtime/open/power.rs sends
//! KEY_POWER to Home): the design's hold to power off (Faceplate round 23, `os.system.power()`;
//! `interactions.power`, `hold`). One row over the scrim: a key in the full red, its words at
//! its left and the power icon at its right, and beside it a square key with a cross, which is
//! Cancel (no word Cancel). Held, a bar in a deeper red grows over the key from its left edge,
//! a straight line because it shows time: `press` when it is taken, `tick` at one and at two
//! seconds; at three `success`, "Powering off", the full bar stands 0.35 s, the sheet leaves
//! and the phone powers off. Let go before (or slid off the key): `tick`, the bar is gone in
//! 0.2 s on the design's ease-out, nothing else happens. (The old card with "Power off" and
//! "Cancel" words is gone; the owner, rounds 21 to 23: "hold it for 3 seconds and it becomes
//! more red ... then it shuts down", "just put the X there".)
use std::time::Instant;
use violet::faceplate::{
    self as fp,
    interactions::{hold, power},
    spring::{ease, Glide},
    Typography,
};
use violet::{Canvas, Rect, H, W};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum SheetHit {
    /// The red key (held).
    Off,
    Light,
    Cancel,
}

/// What a frame of the hold asks for.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Held {
    /// Nothing to tell.
    On,
    /// A whole second passed while held (1 or 2): `tick`.
    Tick,
    /// Held to the end: `success`, "Powering off".
    Done,
    /// The full bar has stood its while: the sheet leaves and the phone powers off.
    PowerOff,
}

/// The sheet the held power key brings up. It rises from below the glass over its scrim and
/// goes down again on the one movement of what opens and closes (`spring::Glide`, 0.35 s
/// opening, 0.32 s closing, no bounce); the scrim comes and goes with where the row is, not
/// on a clock of its own (fp-sheet: "the scrim fades with the position").
#[derive(Clone, Default)]
pub struct Sheet {
    light: u32,
    light_poll: Option<Instant>,
    depth: fp::spring::Motion,
    start: Option<(i32, i32, u32)>,
    adjusting: bool,
    press_time: Option<Instant>,
    meter: fp::spring::Motion,
    pub light_dirty: bool,
    pub pressed: Option<SheetHit>,
    /// Held to the end: the phone is going down.
    pub going: bool,
    /// Where the row is: 0 standing, 1 gone below the glass.
    pub y: Glide,
    /// On its way down: once there, the sheet is gone.
    pub closing: bool,
    /// When the red key was taken (it is held).
    pub held_at: Option<Instant>,
    /// The whole seconds told so far while held.
    told: u32,
    /// Let go before the end: the bar goes from this share at this time.
    back: Option<(Instant, f32)>,
    /// Held to the end at this time.
    done_at: Option<Instant>,
}

impl Sheet {
    fn read_light(&mut self, command: &str, now: Instant) {
        self.light = violet::sys(command).trim().parse().unwrap_or(10);
        self.light_poll = Some(now);
    }

    pub fn refresh(&mut self, now: Instant) -> bool {
        if self.closing || self.light_poll.is_some_and(|t| now.saturating_duration_since(t).as_millis() < 250) {
            return false;
        }
        let old = self.light;
        self.read_light("torch", now);
        if old != self.light && self.start.is_some() { self.release_light(); }
        old != self.light
    }

    pub fn light_down(&mut self, x: i32, y: i32) {
        if self.light == 0 { return; }
        self.start = Some((x, y, self.light));
        self.press_time = matches!(self.light, 1..=5).then(Instant::now);
        self.pressed = Some(SheetHit::Light);
        if !fp::look().settings.is("reduce", "on") {
            self.depth.aim(1.0);
        }
    }

    fn adjust(&mut self) {
        self.adjusting = true;
        self.press_time = None;
        if fp::look().settings.is("reduce", "on") {
            self.meter.set(1.0);
        } else {
            self.meter.aim(1.0);
        }
    }

    pub fn light_move(&mut self, x: i32, y: i32) {
        let Some((a,b,initial)) = self.start else { return };
        if x.abs_diff(a) > 56 {
            self.release_light();
            return;
        }
        if y.abs_diff(b) < 36 && !self.adjusting { return; }
        if !matches!(initial, 1..=5) || !matches!(self.light, 1..=5) {
            self.release_light();
            return;
        }
        if !self.adjusting { self.adjust(); }
        self.light_dirty = true;
        let base = (initial as i32 - 1).clamp(0,4);
        let current = (self.light as i32 - 1).clamp(0,4);
        let pos = base * 72 + b - y;
        // A small dead band around each midpoint stops jitter between notches.
        let target = if pos > current * 72 + 41 || pos < current * 72 - 41 {
            ((pos + 36) / 72).clamp(0,4)
        } else { current };
        if target != current {
            self.read_light(["torch off", "torch 1", "torch 2", "torch 3", "torch 4"][target as usize], Instant::now());
        }
    }

    fn release_light(&mut self) {
        self.start = None;
        self.pressed = None;
        self.press_time = None;
        self.adjusting = false;
        if fp::look().settings.is("reduce", "on") {
            self.meter.set(0.0);
        } else {
            self.meter.aim(0.0);
        }
        self.light_dirty = true;
        self.depth.aim(0.0);
    }

    pub fn light_up(&mut self, x: i32, y: i32, now: Instant) {
        if let Some((_,_,initial)) = self.start {
            if !self.adjusting && studio::LIGHT.contains(x, y)
                && self.press_time.is_none_or(|t| now.saturating_duration_since(t).as_millis() < 380)
            {
                self.read_light(if matches!(initial,1|9) { "torch on" } else { "torch off" }, now);
            }
            self.release_light();
        }
    }

    /// Brought up now, from below the glass.
    pub fn rising(now: Instant) -> Sheet {
        let mut y = Glide::at(1.0);
        y.to(0.0, true, 0.0, now);
        Sheet { y, ..Default::default() }
    }

    /// Sent down from where it is.
    pub fn close(&mut self, now: Instant) {
        self.closing = true;
        self.start = None;
        self.depth.set(0.0);
        self.meter.set(0.0);
        self.press_time = None;
        self.adjusting = false;
        self.pressed = None;
        self.held_at = None;
        self.back = None;
        self.y.to(1.0, false, 0.0, now);
    }

    /// Brought up again on its way down.
    pub fn reopen(&mut self, now: Instant) {
        self.closing = false;
        self.y.to(0.0, true, 0.0, now);
    }

    pub fn moving(&self) -> bool {
        self.y.moving()
    }

    /// The red key taken by a finger: the bar begins to grow (`press`).
    pub fn take(&mut self, now: Instant) {
        if self.done_at.is_some() {
            return;
        }
        self.held_at = Some(now);
        self.told = 0;
        self.back = None;
        self.pressed = Some(SheetHit::Off);
    }

    /// The finger let go of the red key, or slid off it, before the end: the bar goes back
    /// (`tick`). True if it was held.
    pub fn let_go(&mut self, now: Instant) -> bool {
        let Some(at) = self.held_at.take() else { return false };
        if self.done_at.is_some() {
            return false;
        }
        self.pressed = None;
        self.back = Some((now, Self::share_since(at, now)));
        true
    }

    fn share_since(at: Instant, now: Instant) -> f32 {
        (now.saturating_duration_since(at).as_secs_f32() / hold::SECONDS).clamp(0.0, 1.0)
    }

    /// How much of the key the bar covers now (0 to 1).
    pub fn bar(&self, now: Instant) -> f32 {
        if self.done_at.is_some() {
            return 1.0;
        }
        if let Some(at) = self.held_at {
            return Self::share_since(at, now);
        }
        match self.back {
            Some((at, from)) => {
                let t = now.saturating_duration_since(at).as_secs_f32() / hold::BACK;
                from * (1.0 - ease(t))
            }
            None => 0.0,
        }
    }

    /// The bar is moving (held, or going back): a frame every frame of the panel.
    pub fn animating(&self, now: Instant) -> bool {
        self.depth.moving() || self.meter.moving() || self.press_time.is_some() ||
        self.held_at.is_some()
            || self.done_at.is_some_and(|d| !self.going || now.saturating_duration_since(d).as_secs_f32() < power::HOLD_AT_END)
            || self.back.is_some_and(|(at, _)| now.saturating_duration_since(at).as_secs_f32() < hold::BACK)
    }

    /// A frame on: a whole second (`Tick`), the end (`Done`), or the full bar has stood its
    /// while (`PowerOff`).
    pub fn step(&mut self, now: Instant) -> Held {
        if self.press_time.is_some_and(|t| now.saturating_duration_since(t).as_millis() >= 380) {
            self.adjust();
        }
        self.meter.advance(now, &fp::spring::spring(0.25, 0.86), 0.002);
        self.depth.advance(now, &fp::spring::spring(0.20, 0.77), 0.002);
        if let Some(d) = self.done_at {
            if !self.going && now.saturating_duration_since(d).as_secs_f32() >= power::HOLD_AT_END {
                self.going = true;
                return Held::PowerOff;
            }
            return Held::On;
        }
        if self.back.is_some_and(|(at, _)| now.saturating_duration_since(at).as_secs_f32() >= hold::BACK) {
            self.back = None;
        }
        let Some(at) = self.held_at else { return Held::On };
        let p = Self::share_since(at, now);
        if p >= 1.0 {
            self.done_at = Some(now);
            self.held_at = None;
            return Held::Done;
        }
        let s = (p * hold::SECONDS) as u32;
        if s > self.told {
            self.told = s;
            if hold::TICKS.contains(&(s as f32)) {
                return Held::Tick;
            }
        }
        Held::On
    }

    /// The words on the key now.
    pub fn word(&self) -> &'static str {
        if self.done_at.is_some() {
            hold::WORDS[2]
        } else if self.held_at.is_some() {
            hold::WORDS[1]
        } else {
            hold::WORDS[0]
        }
    }

    /// How far below its place the row is drawn (device px).
    pub fn drop_px(&self) -> i32 {
        (self.y.value.clamp(0.0, 1.0) * (H as i32 - grab().y0.min(if self.light != 0 { studio::GRAB.y0 } else { H as i32 })) as f32).round() as i32
    }

    /// How much of the scrim is laid, 0 to 1.
    pub fn scrim(&self) -> f32 {
        1.0 - self.y.value.clamp(0.0, 1.0)
    }
}

/// The row as the reference lays it out (logical px, `power-sheet`): the key 12 from the left,
/// 251 wide, 81 high (`power.height`), its foot 12 over the glass's; the square Cancel key of
/// the same height 4 beside it; the sheet's grab 10 over them.
const ROW_Y: f32 = 707.0;
const KEY_FACEPLATE: Rect = Rect::new(24, 1414, 24 + 502, 1414 + 162);
const CANCEL_FACEPLATE: Rect = Rect::new(534, 1414, 534 + 162, 1414 + 162);
const GRAB_FACEPLATE: Rect = Rect::new(328, 1394, 328 + 64, 1394 + 8);
/// What a frame of the sheet at rest redraws: the grab, the key and Cancel.
const CARD_FACEPLATE: Rect = Rect::new(0, 1116, W as i32, H as i32);

/// (9 Dec) Studio's power sheet (faceplate os/looks.css `.sy-power`, owner-power): a white card
/// 12 in from the sides, radius 27, padding 8, its foot 12 over the glass's; in it the black
/// "Hold to power off" (63 high, radius 19, the power icon at its right) whose fill turns the one
/// red while it is held, and under it, 4 apart, a grey Cancel of the same size; the grab 8 over
/// the card; the page under it dimmed 18 %.
mod studio {
    use violet::Rect;
    const fn r(x: i32, y: i32, w: i32, h: i32) -> Rect {
        Rect::new(x * 2, y * 2, (x + w) * 2, (y + h) * 2)
    }
    pub const CARD: Rect = r(12, 575, 336, 213);
    pub const LIGHT: Rect = r(20, 583, 320, 63);
    pub const KEY: Rect = r(20, 650, 320, 63);
    pub const CANCEL: Rect = r(20, 717, 320, 63);
    pub const GRAB: Rect = r(164, 563, 32, 4);
    /// what a frame of the sheet at rest redraws
    pub const AREA: Rect = Rect::new(0, 1116, violet::W as i32, violet::H as i32);
    pub const RED: u32 = 0xFFB04A3C;
    pub const SCRIM: f32 = 0.18;
}

fn studio_on() -> bool {
    fp::studio::on()
}

/// The red key (in Studio the black one), where it stands at rest.
pub fn key() -> Rect {
    if studio_on() { studio::KEY } else { KEY_FACEPLATE }
}

fn cancel() -> Rect {
    if studio_on() { studio::CANCEL } else { CANCEL_FACEPLATE }
}

fn grab() -> Rect {
    if studio_on() { studio::GRAB } else { GRAB_FACEPLATE }
}

/// What a frame of the sheet at rest redraws.
pub fn card() -> Rect {
    if studio_on() { studio::AREA } else { CARD_FACEPLATE }
}

pub fn sheet_hit(x: i32, y: i32) -> Option<SheetHit> {
    if key().contains(x, y) {
        Some(SheetHit::Off)
    } else if studio::LIGHT.contains(x,y) {
        Some(SheetHit::Light)
    } else if cancel().contains(x, y) {
        Some(SheetHit::Cancel)
    } else {
        None
    }
}

/// The sheet over the scrim, with the bar at `bar` of the key.
pub fn draw_sheet(c: &mut Canvas, f: &Typography, s: &Sheet, bar: f32) {
    if studio_on() {
        draw_studio(c, f, s, bar);
        draw_meter(c, s);
        return;
    }
    let look = fp::look();
    let (g, b) = (&look.ground, &look.boxes);
    c.round_rect_alpha(Rect::new(0, 0, W as i32, H as i32), 0.0, g.scrim | 0xff00_0000, (g.scrim >> 24) as f32 / 255.0 * s.scrim());
    let dy = s.drop_px();
    let (key, cancel, grab) = (KEY_FACEPLATE.offset(0, dy), CANCEL_FACEPLATE.offset(0, dy), GRAB_FACEPLATE.offset(0, dy));
    if studio::LIGHT.y0 + dy >= H as i32 && grab.y0 >= H as i32 {
        return;
    }
    if s.light != 0 { draw_light(c, f, s, dy); }
    let corner = 8.0 * fp::SCALE;
    c.round_rect(grab, 3.0 * fp::SCALE, b.key);
    // the key in the full red, and over it from its left edge the deeper red bar, the key's
    // corners cutting it (its right edge straight: it shows time)
    c.round_rect(key, corner, b.fault);
    let reach = (bar.clamp(0.0, 1.0) * key.width() as f32).round() as i32;
    if reach > 0 {
        let was = c.clip();
        c.set_clip(Rect::new(key.x0, key.y0, key.x0 + reach, key.y1).intersect(was));
        c.round_rect(key, corner, b.fault_level);
        c.set_clip(was);
    }
    let top = ROW_Y + dy as f32 / fp::SCALE;
    let style = fp::t().title;
    let line = style.line;
    f.label(c, style, s.word(), 28.0, top + (power::HEIGHT - line) / 2.0, b.on_fault);
    let icon = 32.0;
    fp::icon(c, "power", 263.0 - 16.0 - icon, top + (power::HEIGHT - icon) / 2.0, icon, b.on_fault);
    // Cancel: a square key in the boxes' tone with the cross
    let pressed = s.pressed == Some(SheetHit::Cancel);
    c.round_rect(cancel, corner, if pressed { b.key_pressed } else { b.key });
    fp::icon(c, "close", 267.0 + (power::HEIGHT - icon) / 2.0, top + (power::HEIGHT - icon) / 2.0, icon, b.ink_1);
    draw_meter(c, s);
}

fn draw_light(c: &mut Canvas, f: &Typography, s: &Sheet, dy: i32) {
    use fp::studio as st;
    let corner = st::KEY_RADIUS * fp::SCALE;
    let tile = studio::LIGHT.offset(0,dy);
    let on = (2..=5).contains(&s.light);
    let held = s.pressed == Some(SheetHit::Light);
    let (bg,ink) = match (on,held) {
        (true,true) => (st::KEY_PRESSED,st::ON_KEY),
        (true,false) => (st::KEY,st::ON_KEY),
        (false,true) => (st::CHOSEN,st::INK),
        _ => (st::TILE,st::INK),
    };
    c.round_rect(tile, corner, bg);
    let label = match s.light {
        1 => "Flashlight", 2..=5 => "Flashlight on", 6 => "Battery too low",
        7 => "Cooling down", 8 => "Camera in use", 9 => "Try flashlight again",
        10 => "Retry turning off", _ => "Flashlight unavailable",
    };
    let t = tile.y0 as f32 / fp::SCALE;
    let text = fp::Style { size: 15., line: 20., tracking_em: 0., ..fp::t().body };
    f.label(c, text, label, 48., t + 21.5, ink);
    let side = 32. - 3.5*s.depth.value;
    fp::icon(c, "flashlight", 300.-side/2., t+(63.-side)/2., side, ink);
    if on {
        for n in 0..4 {
            let tone = if n < s.light - 1 { st::ON_KEY } else { 0xff606060 };
            c.round_rect(st::rect(233. + n as f32*9., t+25., 5., 13.), 5., tone);
        }
    }
}

fn draw_meter(c: &mut Canvas, s: &Sheet) {
    use fp::studio as st;
    let amount = s.meter.value.clamp(0., 1.);
    if amount > 0. {
        // Four live levels above the dark stop. Clip one continuous pill so
        // the dividers stay straight and the outer corners stay concentric.
        c.round_rect_alpha(c.bounds(), 0., st::KEY, 0.65 * amount);
        let top = 217. + 30. * (1. - amount);
        let body = st::rect(116., top, 128., 320.);
        let old = c.clip();
        c.round_rect_alpha(body, st::ROW_RADIUS * fp::SCALE, st::KEY, amount * 0.85);
        let middle = body.y0 + 4 * 128;
        for i in 0..4 {
            let y = middle - i * 128;
            c.set_clip(old.intersect(Rect::new(body.x0, y - 128, body.x1, y - 2)));
            let lit = i as u32 + 1 < s.light && s.light <= 5;
            let tone = if lit { st::ON_KEY } else { 0xff222222 };
            c.round_rect_alpha(body, st::ROW_RADIUS * fp::SCALE, tone, amount);
        }
        c.set_clip(old);
        let side = 52. * amount;
        fp::icon(c, "flashlight", 180. - side / 2., top - 78. - side / 2., side, st::ON_KEY);
    }
}

/// Studio's sheet over its scrim (`studio`), with the red fill at `bar` of the black key.
fn draw_studio(c: &mut Canvas, f: &Typography, s: &Sheet, bar: f32) {
    use fp::studio as st;
    c.round_rect_alpha(Rect::new(0, 0, W as i32, H as i32), 0.0, 0xFF00_0000, studio::SCRIM * s.scrim());
    let dy = s.drop_px();
    let (card, key, cancel, grab) = (studio::CARD.offset(0, dy), studio::KEY.offset(0, dy), studio::CANCEL.offset(0, dy), studio::GRAB.offset(0, dy));
    if grab.y0 >= H as i32 {
        return;
    }
    c.round_rect(grab, 2.0 * fp::SCALE, st::TILE);
    c.round_rect(card, 27.0 * fp::SCALE, st::GROUND);
    let corner = st::KEY_RADIUS * fp::SCALE;
    draw_light(c, f, s, dy);
    c.round_rect(key, corner, st::KEY);
    // the one red over it from its left edge as it is held (its right edge straight: it shows time)
    let reach = (bar.clamp(0.0, 1.0) * key.width() as f32).round() as i32;
    if reach > 0 {
        let was = c.clip();
        c.set_clip(Rect::new(key.x0, key.y0, key.x0 + reach, key.y1).intersect(was));
        c.round_rect(key, corner, studio::RED);
        c.set_clip(was);
    }
    let top = key.y0 as f32 / fp::SCALE;
    let style = fp::Style { size: 15.0, line: 20.0, tracking_em: 0.0, ..fp::t().body };
    f.label(c, style, s.word(), key.x0 as f32 / fp::SCALE + 28.0, top + 21.5, st::ON_KEY);
    let icon = 32.0;
    fp::icon(c, "power", key.x1 as f32 / fp::SCALE - 24.0 - icon, top + (63.0 - icon) / 2.0, icon, st::ON_KEY);
    let pressed = s.pressed == Some(SheetHit::Cancel);
    c.round_rect(cancel, corner, if pressed { st::PRESSED } else { st::TILE });
    let words = fp::Style { size: 15.0, line: 20.0, tracking_em: -0.0075, ..fp::t().body };
    let (l, r) = (cancel.x0 as f32 / fp::SCALE, cancel.x1 as f32 / fp::SCALE);
    f.label_mid(c, words, "Cancel", l, r, cancel.y0 as f32 / fp::SCALE + 21.5, st::INK);
}

/// A frame of the sheet over `under` (Home as it stood when the sheet came, sharp), within
/// `clip`: nothing of Home is drawn anew (a whole drawing for every touch on the sheet held
/// its keys' press 70 to 85 ms).
pub fn frame(c: &mut Canvas, under: &Canvas, f: &Typography, s: &Sheet, clip: Rect, now: Instant) {
    let clip = clip.intersect(c.bounds()).intersect(under.bounds());
    if clip.is_empty() || under.w != c.w {
        return;
    }
    c.set_clip(clip);
    // (only what is inside `clip`: whole rows would leave Home without its scrim beside it)
    let (x0, x1) = (clip.x0 as usize, clip.x1 as usize);
    for y in clip.y0 as usize..clip.y1 as usize {
        let row = y * c.w;
        c.px[row + x0..row + x1].copy_from_slice(&under.px[row + x0..row + x1]);
    }
    draw_sheet(c, f, s, s.bar(now));
    c.reset_clip();
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    /// It rises from below the glass on the glide with its scrim coming as it comes, and goes
    /// down again the same way (home-17).
    #[test]
    fn the_sheet_rises_with_its_scrim_and_goes_down_again() {
        let t0 = Instant::now();
        let mut s = Sheet::rising(t0);
        assert!(s.moving());
        assert_eq!((s.drop_px(), s.scrim()), (H as i32 - GRAB_FACEPLATE.y0, 0.0));
        let mut last = s.drop_px();
        for ms in (16..1000).step_by(16) {
            s.y.advance(t0 + Duration::from_millis(ms));
            assert!(s.drop_px() <= last, "it only rises");
            assert!((s.scrim() - (1.0 - s.y.value)).abs() < 1e-6);
            last = s.drop_px();
        }
        assert!(!s.moving() && s.drop_px() == 0 && s.scrim() == 1.0);
        let t1 = Instant::now();
        s.close(t1);
        assert!(s.closing && s.moving());
        s.y.advance(t1 + Duration::from_millis(100));
        assert!(s.drop_px() > 0 && s.scrim() < 1.0);
        s.y.advance(t1 + Duration::from_secs(2));
        assert!(!s.moving() && s.scrim() == 0.0);
    }

    /// Held three seconds: a tick at one and at two, the bar growing straight with time, then
    /// "Powering off" with the full bar standing 0.35 s before the phone powers off.
    #[test]
    fn held_three_seconds_it_powers_off() {
        let t0 = Instant::now();
        let mut s = Sheet::default();
        assert_eq!(s.word(), "Hold to power off");
        s.take(t0);
        assert_eq!(s.word(), "Keep holding");
        let mut ticks = Vec::new();
        let mut done = None;
        for ms in (0..=3400).step_by(16) {
            let now = t0 + Duration::from_millis(ms);
            if ms <= 2990 {
                assert!((s.bar(now) - ms as f32 / 3000.0).abs() < 1e-3, "straight with time at {ms}");
            }
            match s.step(now) {
                Held::Tick => ticks.push(ms),
                Held::Done => done = Some(ms),
                Held::PowerOff => {
                    let d = done.expect("the end first");
                    assert!((ms - d) as f32 >= power::HOLD_AT_END * 1000.0 - 1.0 && (ms - d) <= 370, "{ms} after {d}");
                    assert_eq!(s.word(), "Powering off");
                    assert_eq!(s.bar(now), 1.0);
                    assert_eq!(ticks.len(), 2);
                    assert!((1000..1016).contains(&ticks[0]) && (2000..2016).contains(&ticks[1]), "{ticks:?}");
                    return;
                }
                Held::On => {}
            }
        }
        panic!("never powered off: {ticks:?} {done:?}");
    }

    /// Let go before the end: nothing happens, the bar is gone in 0.2 s, and the words return.
    #[test]
    fn let_go_before_the_end_nothing_happens() {
        let t0 = Instant::now();
        let mut s = Sheet::default();
        s.take(t0);
        let t1 = t0 + Duration::from_millis(1500);
        assert_eq!(s.step(t1), Held::Tick);
        assert!(s.let_go(t1));
        assert_eq!(s.word(), "Hold to power off");
        assert!((s.bar(t1) - 0.5).abs() < 1e-3);
        let mid = s.bar(t1 + Duration::from_millis(60));
        assert!(mid < 0.5 && mid > 0.0);
        assert_eq!(s.bar(t1 + Duration::from_millis(200)), 0.0);
        for ms in (0..2000).step_by(16) {
            assert_ne!(s.step(t1 + Duration::from_millis(ms)), Held::PowerOff);
        }
        assert!(!s.going && !s.animating(t1 + Duration::from_millis(300)));
    }

    /// A key pressed on the sheet at rest redraws the row alone over Home as it was, and
    /// nothing beside it: the rows above keep their scrim.
    #[test]
    fn a_frame_of_the_row_leaves_what_is_above_it() {
        let _look = violet::faceplate::look::hold_worn();
        let fonts = Typography::load();
        let mut c = Canvas::new(W, H);
        c.fill(c.bounds(), 0xff11_2233);
        let mut under = Canvas::new(W, H);
        under.fill(under.bounds(), 0xffaa_bbcc);
        let mut s = Sheet::default();
        s.pressed = Some(SheetHit::Cancel);
        frame(&mut c, &under, &fonts, &s, CARD_FACEPLATE, Instant::now());
        assert_eq!(c.get(W as i32 / 2, CARD_FACEPLATE.y0 - 10), 0xff11_2233, "above it");
        // (in the key's padding, left of its words)
        assert_ne!(c.get(KEY_FACEPLATE.x0 + 12, (KEY_FACEPLATE.y0 + KEY_FACEPLATE.y1) / 2), 0xff11_2233, "the key");
        assert_eq!(c.get(KEY_FACEPLATE.x0 + 12, (KEY_FACEPLATE.y0 + KEY_FACEPLATE.y1) / 2), fp::look().boxes.fault, "in the full red");
    }

    /// The bar covers the key from its left as far as it has come, in the deeper red.
    #[test]
    fn the_bar_grows_from_the_keys_left_edge() {
        let _look = violet::faceplate::look::hold_worn();
        let fonts = Typography::load();
        let mut c = Canvas::new(W, H);
        let s = Sheet { y: Glide::at(0.0), ..Default::default() };
        draw_sheet(&mut c, &fonts, &s, 0.5);
        let (mid_y, b) = ((KEY_FACEPLATE.y0 + KEY_FACEPLATE.y1) / 2 + 30, &fp::look().boxes);
        assert_eq!(c.get(KEY_FACEPLATE.x0 + 12, mid_y), b.fault_level);
        assert_eq!(c.get(KEY_FACEPLATE.x0 + KEY_FACEPLATE.width() / 2 + 20, mid_y), b.fault);
    }

    #[test]
    fn sheet_buttons() {
        assert_eq!(sheet_hit(200, 1490), Some(SheetHit::Off));
        assert_eq!(sheet_hit(600, 1490), Some(SheetHit::Cancel));
        assert_eq!(sheet_hit(360, 300), None);
        assert!(KEY_FACEPLATE.x1 < CANCEL_FACEPLATE.x0 && CANCEL_FACEPLATE.x1 <= W as i32 - 24);
    }
}
