// Ink & Water, a standalone native study for VioletOS.
// Brief: choose pigment and pour ink while keeping the whole study in view.
// Drawing apps keep the current color near the canvas and group colors by hue.
// Keep the five opening pigments in the existing rail. Swipe for related shades
// and tap to pin a pigment. The ring and center mark identify the active choice.
// The pigment rail scrolls in place, above the existing sliders and tools.
mod fluid;
use fluid::{Water, PALETTE};
use std::sync::mpsc::RecvTimeoutError;
use std::time::{Duration, Instant};
use violet::{device::*, Canvas, Event, Rect, Screen};

const INK: u32 = 0xff26221d;
const SHEET: u32 = 0xfffbf7f0;
const RULE: u32 = 0xffdcd6cf;
const X: i32 = 628;
const DOT: i32 = 426;
const SWATCH_STEP: i64 = 54;
const PALETTE_TOP: i32 = 399;
const PALETTE_BOTTOM: i32 = 674;
const TAP_SLOP: i32 = 10;
const TRACK: i32 = 738;
const TOOL: i32 = 996;

fn pigment(index: usize) -> u32 {
    if let Some(&color) = PALETTE.get(index) {
        return color;
    }

    // Hue advances around the wheel while saturation and lightness vary
    // on independent cycles. Generate only the colors currently in view.
    let step = index - PALETTE.len();
    let hue = ((step % 360 * 11 + 42) % 360) as f32 / 60.;
    let saturation = 0.60 + 0.21 * ((step % 29) as f32 * std::f32::consts::TAU / 29.).sin();
    let lightness = 0.51 + 0.20 * ((step % 47) as f32 * std::f32::consts::TAU / 47.).sin();
    let chroma = (1. - (2. * lightness - 1.).abs()) * saturation;
    let mid = chroma * (1. - (hue % 2. - 1.).abs());
    let base = lightness - chroma / 2.;
    let channels = match hue as i32 {
        0 => [chroma, mid, 0.],
        1 => [mid, chroma, 0.],
        2 => [0., chroma, mid],
        3 => [0., mid, chroma],
        4 => [mid, 0., chroma],
        _ => [chroma, 0., mid],
    };
    let [r, g, b] = channels.map(|value| ((value + base) * 255.).round() as u32);
    violet::rgb(r as u8, g as u8, b as u8)
}

fn swatch(c: &mut Canvas, y: i32, color: u32, active: bool, pinned: bool, pressed: bool) {
    let radius = if active || pressed { 26 } else { 19 };
    for py in (y - radius).max(PALETTE_TOP)..(y + radius + 1).min(PALETTE_BOTTOM) {
        for px in X - radius..=X + radius {
            let distance = (((px - X).pow(2) + (py - y).pow(2)) as f32).sqrt();
            let edge = |r: f32| (r + 0.5 - distance).clamp(0., 1.);
            let ring = if active || pressed { edge(25.) - edge(23.) } else { 0. };
            let coverage = edge(if pressed { 16. } else { 18. }).max(ring);
            if coverage > 0. {
                c.blend8(px, py, color, (coverage * 255.) as u8);
            }
            if pinned && distance < 4.5 {
                c.blend8(px, py, SHEET, (edge(4.) * 255.) as u8);
            }
        }
    }
}

// Bitmap glyphs keep the app small and the plate's serif face consistent.
fn label(
    c: &mut Canvas,
    text: &str,
    size: u8,
    spacing: i32,
    mut x: i32,
    y: i32,
    center: bool,
    color: u32,
) {
    let glyph = |letter: u8| {
        let mut a = &include_bytes!("type.bin")[..];
        while !a.is_empty() {
            if a[0] == letter && a[1] == size {
                return Some(a);
            }
            a = &a[7 + a[5] as usize * a[6] as usize..];
        }
        None
    };
    let width = |ch| glyph(ch).map_or(size as i32 / 3, |g| g[2] as i32) + spacing;
    if center {
        x -= (text.bytes().map(width).sum::<i32>() - spacing) / 2;
    }
    for ch in text.bytes() {
        if let Some(g) = glyph(ch) {
            for j in 0..g[6] as i32 {
                for i in 0..g[5] as i32 {
                    let a = g[7 + (j * g[5] as i32 + i) as usize];
                    if a != 0 {
                        c.blend8(x + i + g[3] as i32 - 64, y + j + g[4] as i32 - 64, color, a);
                    }
                }
            }
        }
        x += width(ch);
    }
}
#[derive(Clone, Copy)]
enum Touch {
    None,
    Slide(usize),
    Palette { x: i32, y: i32, offset: i64, moved: bool },
    Pour(i32, i32, usize),
}
struct Study {
    water: Water,
    number: u32,
    lock: Option<usize>,
    next: usize,
    palette_offset: i64,
    stir: bool,
    still: bool,
    hint: bool,
    values: [f32; 3],
    touch: Touch,
    released: Option<(u64, Touch)>,
    intro: bool,
    age: u32,
}
impl Study {
    fn new() -> Self {
        let mut water = Water::new();
        water.opening(0);
        Self {
            water,
            number: 1,
            lock: None,
            next: 2,
            palette_offset: 0,
            stir: false,
            still: false,
            hint: true,
            values: [0.12, 0.55, 0.08],
            touch: Touch::None,
            released: None,
            intro: true,
            age: 0,
        }
    }
    fn hud(&self, c: &mut Canvas) {
        let panel = Rect::new(561, 388, 695, 1191);
        c.round_rect_alpha(panel.offset(0, 3), 13., INK, 0.035);
        c.round_rect(panel, 12., RULE);
        c.round_rect(panel.inset(2), 10., SHEET);
        let first = (self.palette_offset / SWATCH_STEP).saturating_sub(1).max(0);
        let pressed = match self.touch {
            Touch::Palette { y, moved: false, .. } => Some(self.swatch_at(y)),
            _ => None,
        };
        for i in first..first + 8 {
            let y = DOT + (i * SWATCH_STEP - self.palette_offset) as i32;
            let i = i as usize;
            swatch(c, y, pigment(i), self.lock.unwrap_or(self.next) == i && !self.stir,
                self.lock == Some(i), pressed == Some(i));
        }
        for y in [677, 948] {
            c.fill(Rect::new(X - 27, y, X + 27, y + 2), RULE);
        }
        for (i, name) in ["BODY", "SWIRL", "FADE"].iter().enumerate() {
            let y = TRACK + i as i32 * 83;
            label(c, name, 17, 3, X, y - 29, true, 0xff8f8984);
            c.fill(Rect::new(X - 50, y - 2, X + 50, y + 2), 0xffbcb6af);
            c.circle((X - 43) as f32 + self.values[i] * 86., y as f32, 10., INK);
        }
        // Breath, aperture and a fresh sheet.
        if self.stir {
            c.circle(X as f32, TOOL as f32, 30., INK);
        }
        let color = if self.stir { SHEET } else { INK };
        let t = TOOL as f32;
        let x = X as f32;
        for (dx, dy, dir, left) in [
            (0., -6., -1., -13.),
            (10., 0., 1., -14.),
            (-1., 6., 1., -9.),
        ] {
            c.line(x + left, t + dy, x + dx, t + dy, 2.2, color);
            let mut last = (x + dx, t + dy);
            for k in 1..=17 {
                let a = k as f32 * 0.284;
                let p = (x + dx + 4. * a.sin(), t + dy + dir * 4. * (1. - a.cos()));
                c.line(last.0, last.1, p.0, p.1, 2., color);
                last = p;
            }
        }
        let y = t + 77.;
        c.ring(x, y, 13., 2., INK);
        for i in 0..6 {
            let a = i as f32 * std::f32::consts::PI / 3.;
            let b = a + std::f32::consts::PI / 3.;
            c.line(
                x + 13. * a.cos(),
                y + 13. * a.sin(),
                x + 6. * b.cos(),
                y + 6. * b.sin(),
                1.9,
                INK,
            );
            c.line(
                x + 6. * a.cos(),
                y + 6. * a.sin(),
                x + 6. * b.cos(),
                y + 6. * b.sin(),
                1.9,
                INK,
            );
        }
        let y = t + 154.;
        for (l, u, r, v) in [
            (-10., -12., 10., -12.),
            (10., -12., 10., 12.),
            (10., 12., -10., 12.),
            (-10., 12., -10., -12.),
            (-10., -6., 10., -10.),
        ] {
            c.line(x + l, y + u, x + r, y + v, 2., INK);
        }
        if self.hint {
            label(c, "DRAG TO POUR INK", 17, 4, 360, 1390, true, 0xff8b857c);
            label(
                c,
                "FLICK FOR JETS   LINGER FOR BLOOMS",
                17,
                3,
                360,
                1416,
                true,
                0xff8b857c,
            );
        }
        label(
            c,
            &format!("Study No. {}", self.number),
            30,
            3,
            29,
            1524,
            false,
            0xff665e55,
        );
        label(c, "INK & WATER", 19, 3, 30, 1558, false, 0xff837b71);
        c.round_rect(Rect::new(312, 1584, 408, 1589), 2.5, 0xffb3aea7);
    }
    fn slide(&mut self, i: usize, x: i32) {
        self.values[i] = ((x - X + 43) as f32 / 86.).clamp(0., 1.);
        if !self.hint {
            self.age = 0;
        }
    }
    fn swatch_at(&self, y: i32) -> usize {
        ((i64::from(y - DOT) + SWATCH_STEP / 2 + self.palette_offset).max(0) / SWATCH_STEP) as usize
    }
    fn down(&mut self, x: i32, y: i32) {
        self.touch = Touch::None;
        if self.still {
            self.still = false;
            return;
        }
        if x >= 550 && (380..1202).contains(&y) {
            if y < 678 {
                self.touch = Touch::Palette { x, y, offset: self.palette_offset, moved: false };
            } else if y < 949 {
                let i = ((y - 677) / 83).clamp(0, 2) as usize;
                self.slide(i, x);
                self.touch = Touch::Slide(i);
            } else if y < 1035 {
                self.stir = !self.stir;
            } else if y < 1112 {
                self.still = true;
            } else {
                self.number += 1;
                self.water.clear();
                self.intro = false;
                self.age = LIMIT;
                self.hint = false;
            }
            return;
        }
        if y >= 1488 {
            return;
        }
        self.intro = false;
        self.hint = false;
        self.age = 0;
        let i = self.lock.unwrap_or(self.next);
        if !self.stir {
            self.water.pour(
                x as f32 / 720.,
                y as f32 / 1600.,
                if i % 2 == 0 { 15. } else { -15. },
                -36.,
                0.055,
                Some(pigment(i)),
                0.9,
            );
            if self.lock.is_none() {
                self.next = (self.next + 1) % PALETTE.len();
            }
        }
        self.touch = Touch::Pour(x, y, i);
    }
    fn drag(&mut self, x: i32, y: i32) {
        match self.touch {
            Touch::Slide(i) => self.slide(i, x),
            Touch::Palette { x: start_x, y: start_y, offset, moved } => {
                let delta = start_y - y;
                let moved = moved || delta.abs() >= TAP_SLOP || (start_x - x).abs() >= TAP_SLOP;
                if moved {
                    self.palette_offset = (offset + i64::from(delta)).max(0);
                    self.touch = Touch::Palette { x: start_x, y: start_y, offset, moved };
                }
            }
            Touch::Pour(a, b, i) => {
                let (dx, dy) = ((x - a) as f32, (y - b) as f32);
                let dist = (dx * dx + dy * dy).sqrt();
                if dist < 1. {
                    return;
                }
                let n = (dist / 34.).ceil().clamp(1., 12.) as i32;
                let f = (if self.stir { 6. } else { 3. }) / n as f32;
                for k in 1..=n {
                    let t = k as f32 / n as f32;
                    self.water.pour(
                        (a as f32 + t * dx) / 720.,
                        (b as f32 + t * dy) / 1600.,
                        dx * f,
                        dy * f,
                        if self.stir { 0.078 } else { 0.047 },
                        (!self.stir).then_some(pigment(i)),
                        0.38 * (dist / 24.).min(1.),
                    );
                }
                self.touch = Touch::Pour(x, y, i);
                self.age = 0;
            }
            Touch::None => {}
        }
    }
    fn event(&mut self, e: Event, focused: &mut bool) -> bool {
        match e.kind {
            LIFECYCLE => match e.value {
                FOCUS_LOST => {
                    *focused = false;
                    self.touch = Touch::None;
                    self.released = None;
                }
                FOCUS_GAINED => *focused = true,
                QUIT => return false,
                _ => {}
            },
            TOUCH_DOWN if matches!(self.touch, Touch::None) => {
                // A sampled stroke may momentarily lose contact. Keep the
                // same pigment across a short gap, never bridge distant taps.
                if let Some((at, stroke @ Touch::Pour(a, b, _))) = self.released.take() {
                    if e.t_us.saturating_sub(at) < 75_000
                        && (a - e.x).abs() < 110
                        && (b - e.y).abs() < 110
                        && e.x < 550
                    {
                        self.touch = stroke;
                        self.drag(e.x, e.y);
                        return true;
                    }
                }
                self.down(e.x, e.y)
            }
            TOUCH_DOWN | TOUCH_MOVE => self.drag(e.x, e.y),
            TOUCH_UP => {
                if matches!(self.touch, Touch::Palette { .. }) {
                    self.drag(e.x, e.y);
                    if let Touch::Palette { y, moved: false, .. } = self.touch {
                        if (550..695).contains(&e.x) && (PALETTE_TOP..PALETTE_BOTTOM).contains(&e.y)
                            && self.swatch_at(e.y) == self.swatch_at(y)
                        {
                            self.lock = Some(self.swatch_at(y));
                            self.stir = false;
                        }
                    }
                }
                self.released = Some((e.t_us, self.touch));
                self.touch = Touch::None;
            }
            _ => {}
        }
        true
    }
    fn step(&mut self) {
        if self.intro && self.age == 26 {
            self.water.opening(1);
            self.intro = false;
        }
        if let Touch::Pour(x, y, i) = self.touch {
            if !self.stir {
                self.water.pour(
                    x as f32 / 720.,
                    y as f32 / 1600.,
                    0.,
                    0.,
                    0.036,
                    Some(pigment(i)),
                    0.034,
                );
            }
            self.age = 0;
        }
        // Let the opening wash come to rest before it fills the margins.
        let speed = if self.hint {
            (1. - self.age.saturating_sub(41) as f32 / 20.)
                .max(0.)
                .powi(2)
        } else if self.age < 90 {
            1.
        } else {
            ((LIMIT - self.age) as f32 / (LIMIT - 90) as f32).powi(2)
        };
        if speed < 0.001 {
            self.age = LIMIT;
            return;
        }
        self.water.step(speed / 30., self.values);
        self.age += 1;
    }
}
const LIMIT: u32 = 215;
fn main() {
    let mut screen = Screen::open().expect("screen");
    let mut canvas = screen.canvas();
    let events = violet::events().expect("touch");
    let mut study = Study::new();
    let mut focused = true;
    let mut frame = Instant::now();
    let mut dirty = true;
    loop {
        let running = focused && !study.still && study.age < LIMIT;
        let wait = if running || (dirty && focused) {
            frame.saturating_duration_since(Instant::now())
        } else {
            Duration::from_secs(3600)
        };
        match events.recv_timeout(wait) {
            Ok(e) => {
                if !study.event(e, &mut focused) {
                    break;
                }
                for e in events.try_iter().take(64) {
                    if !study.event(e, &mut focused) {
                        return;
                    }
                }
                dirty = true;
                if !focused || Instant::now() < frame {
                    continue;
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => {}
        }
        if !focused {
            continue;
        }
        frame = Instant::now() + Duration::from_millis(33);
        if !study.still && study.age < LIMIT {
            study.step();
        }
        study.water.paint(&mut canvas.px);
        if !study.still {
            study.hud(&mut canvas);
        }
        screen.show_all(&canvas);
        dirty = false;
    }
}
