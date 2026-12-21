//! The destination sheet uses the same catchable glide as the system's
//! dialogs. The checkmark moves only after a reply from the audio host.
use super::*;
use fp::spring::Tracker;
use violet::device::{TOUCH_DOWN, TOUCH_MOVE, TOUCH_UP};
const BASE_HEIGHT: f32 = 284.0;
const FIRST: f32 = 76.0;

#[derive(Clone, Copy, PartialEq)]
enum Choice {
    Dismiss,
    Local,
    Headphones(usize),
    Details,
}

pub(super) struct Picker {
    pub rise: Glide,
    pressed: Option<Choice>,
    origin: Option<(f32, f32)>,
    trail: Tracker,
    dragging: bool,
    peers: Vec<String>,
    pub scan: bool,
}

impl Picker {
    pub fn new() -> Self {
        Self {
            rise: Glide::at(0.),
            pressed: None,
            origin: None,
            trail: Tracker::default(),
            dragging: false,
            peers: Vec::new(),
            scan: false,
        }
    }
    pub fn visible(&self) -> bool {
        self.rise.moving() || self.rise.value > 0. || self.origin.is_some()
    }
    fn height(&self) -> f32 {
        let extra = self.peers.len().min(6).max(1) - 1;
        BASE_HEIGHT + extra as f32 * (studio::ROW + studio::seam())
    }
    pub fn refresh(&mut self, m: &Model) {
        if self.origin.is_none() {
            self.peers = Self::peers(m);
        }
    }
    pub fn aim(&mut self, show: bool, velocity: f32) {
        let target = if show { 1. } else { 0. };
        if reduced() {
            self.rise.set(target);
        } else {
            self.rise.release(target, show, -velocity / self.height(), Instant::now());
        }
        self.origin = None;
        self.pressed = None;
    }
    fn top(&self) -> f32 {
        H - fp::snap(self.height() * self.rise.value.clamp(0., 1.))
    }
    // Only one headset can own this controller. When connected, offer it
    // alongside the local output. Disconnected bonds remain in My devices.
    fn peers(m: &Model) -> Vec<String> {
        if let Some(a) = m.connected.as_ref().or(m.connecting.as_ref()) {
            return vec![a.clone()];
        }
        m.bonds.iter().filter(|b| b.audio).map(|b| b.addr.clone()).collect()
    }

    fn hit(&self, x: f32, y: f32) -> Option<Choice> {
        let y = y - self.top();
        if y < 0. {
            return Some(Choice::Dismiss);
        }
        if !(studio::X..studio::X + studio::W).contains(&x) {
            return None;
        }
        let bottom = FIRST + studio::ROW;
        let second = bottom + studio::seam();
        if (FIRST..bottom).contains(&y) {
            Some(Choice::Local)
        } else if y >= second {
            let stride = studio::ROW + studio::seam();
            let i = ((y - second) / stride) as usize;
            if (y - second) % stride >= studio::ROW || i >= self.peers.len().clamp(1, 6) {
                return None;
            }
            if self.peers.is_empty() || (i == 5 && self.peers.len() > 6) {
                Some(Choice::Details)
            } else {
                Some(Choice::Headphones(i))
            }
        } else {
            None
        }
    }

    pub fn touch(&mut self, kind: u16, x: f32, y: f32, time: u64, m: &Model) -> Option<String> {
        match kind {
            TOUCH_DOWN => {
                self.trail.start(time, x, y);
                self.rise.set(self.rise.value);
                self.origin = Some((y, self.rise.value));
                self.dragging = false;
                self.pressed = self.hit(x, y);
            }
            TOUCH_MOVE => {
                let (start, from) = self.origin?;
                self.trail.add(time, x, y);
                if self.dragging || (y - start).abs() > fp::tokens::gesture::SLOP {
                    self.dragging = true;
                    self.pressed = None;
                    if !reduced() {
                        self.rise.set((from - (y - start) / self.height()).clamp(0., 1.));
                    }
                }
            }
            TOUCH_UP => {
                let (start, _) = self.origin.take()?;
                self.trail.add(time, x, y);
                if self.dragging {
                    let speed = self.trail.velocity().1;
                    let dismiss = if reduced() {
                        y - start > 40.
                    } else if speed.abs() >= 300. {
                        speed > 0.
                    } else {
                        self.rise.value < 0.5
                    };
                    self.aim(!dismiss, speed);
                    return None;
                }
                let hit = self.pressed.take().filter(|h| Some(*h) == self.hit(x, y));
                if hit.is_none() || self.peers != Self::peers(m) {
                    self.aim(true, 0.);
                    return None;
                }
                self.aim(false, 0.);
                let command = match hit? {
                    Choice::Local if m.active => "audio select speaker".into(),
                    Choice::Headphones(_) if m.connected.is_some() && !m.active => "audio select headphones".into(),
                    Choice::Headphones(i) if m.connected.is_none() && m.connecting.is_none() => {
                        format!("audio connect {}", self.peers.get(i)?)
                    }
                    Choice::Details => {
                        self.scan = self.peers.is_empty();
                        return None;
                    }
                    _ => return None,
                };
                feel::haptic("commit");
                return Some(command);
            }
            _ => {}
        }
        None
    }

    pub fn draw(&self, c: &mut Canvas, f: &Typography, m: &Model) {
        if !self.visible() {
            return;
        }
        let top = self.top();
        let g = fp::g();
        let alpha = (g.scrim >> 24) as f32 / 255.;
        c.round_rect_alpha(c.bounds(), 0., g.scrim, alpha * self.rise.value.clamp(0., 1.));
        fp::studio::tile(c, 0., top, 360., self.height() + 30., g.chassis);
        c.round_rect(fp::studio::rect(162., top + 10., 36., 4.), 2. * fp::SCALE, g.ink_3);
        f.label_mid(c, fp::t().title, "Audio output", 0., 360., top + 32., g.ink_1);
        let local = Row::new("This phone").icon("speaker").trail(Trail::Check(!m.active));
        let y = top + FIRST;
        studio::row(c, f, y, &local, if self.pressed == Some(Choice::Local) { 1. } else { 0. });
        for i in 0..self.peers.len().clamp(1, 6) {
            let (other, key) = if self.peers.is_empty() || (i == 5 && self.peers.len() > 6) {
                let label = if self.peers.is_empty() { "Find headphones" } else { "All devices" };
                (Row::new(label).icon("bluetooth").trail(Trail::Chevron), Choice::Details)
            } else {
                let addr = &self.peers[i];
                let mut row =
                    Row::new(m.name(addr)).icon("bluetooth").trail(Trail::Check(m.active && m.connected.as_ref() == Some(addr)));
                if m.connecting.as_ref() == Some(addr) {
                    row = row.value("Connecting…");
                }
                (row, Choice::Headphones(i))
            };
            studio::row(
                c,
                f,
                y + (i + 1) as f32 * (studio::ROW + studio::seam()),
                &other,
                if self.pressed == Some(key) { 1. } else { 0. },
            );
        }
    }
}

/// A confirmed connection expands in place. The response and damping
/// approximate the leading edge in Apple's 30 fps AirPods demonstration.
/// The exit follows Studio. No battery ring without real battery telemetry.
#[derive(Default)]
pub(super) struct Feedback {
    pub width: fp::spring::Motion,
    since: Option<Instant>,
}

impl Feedback {
    pub fn show(&mut self) {
        self.since = Some(violet::frame::time());
        if reduced() {
            self.width.set(1.);
        } else {
            self.width.aim(1.);
        }
    }

    pub fn step(&mut self, now: Instant, connected: bool) -> bool {
        let Some(start) = self.since else { return false };
        if !connected || now.saturating_duration_since(start).as_millis() > 1800 {
            if reduced() {
                self.width.set(0.);
            } else if self.width.target != 0. {
                self.width.aim(0.);
            }
        }
        let opening = self.width.target == 1.;
        let preset = if opening { fp::spring::spring(0.526, 0.708) } else { fp::spring::spring(0.32, 1.) };
        let moving = self.width.moving();
        self.width.advance(now, &preset, 0.002);
        if !opening && !self.width.moving() {
            self.since = None;
            return true;
        }
        moving
    }

    pub fn draw(&self, c: &mut Canvas, f: &Typography) {
        let t = self.width.value;
        if t <= 0. {
            return;
        }
        let w = fp::snap(116. + 68. * t);
        let x = 180. - w / 2.;
        let y = 40.;
        let ink = fp::g().ink_1;
        let paper = fp::g().chassis;
        let a = (t * 2.).min(1.);
        c.round_rect_alpha(fp::bounds(x, y, w, 40.), 20. * fp::SCALE, ink, a);
        if t > 0.22 {
            let color = violet::mix(ink, paper, ((t - 0.22) / 0.76).min(1.));
            fp::icon(c, "bluetooth", x + 14., y + 10., 20., color);
            fp::icon(c, "check", x + w - 34., y + 10., 20., color);
            f.label_mid(c, fp::t().label, "Connected", 0., 360., y + 10., color);
        }
    }
}
