//! (9 Dec) The agent's key at the foot of Home (Faceplate os/agentkey.js, `interactions.agentKey`;
//! references owner-akey-{capsule,thumb,bar}-{rest,listen,done}), in the form the look
//! chooses (`agentKey`; off by default, and then nothing of it is drawn):
//!
//! - capsule: black, 52 high, in the middle 28 over the foot: the ring 28, 12 in, and what the
//!   agent does 10 beside it (15/20 white); as wide as its words, 22 after them.
//! - thumb: a round black key 64, 24 from the right edge, the ring 40 in it; what the agent does
//!   in a grey label 40 high beside it (none at rest).
//! - bar: black, 56 high, Home's margin from each side: the ring 30, the words (soft at rest),
//!   a white microphone key 40 at the right.
//!
//! All stand over a fade 120 high, from nothing to the ground in its first 62 %. Home keeps 96
//! more free under its last tile while the look has a key. A tap opens the agent out of the
//! key (the runtime grows its app from the key's box); a hold talks at once, as the bar's
//! microphone does.
//!
//! (9 Dec, refined from iOS 27's Dynamic Island: `interactions.agentKey.motion`, os/agentkey.js)
//! It moves as the browser's key does, frame for frame, every number a function of the clock
//! (`Motion`, `Seg`, `pulse_at`): the capsule's width (the thumb's label) on ONE spring, from
//! where it is with the speed it has; the words crossing inside the moving shape (the old
//! leaving quickly and squishing toward the ring, the new coming a moment later); pressed, it
//! grows as the island does under a finger and settles back; a build landing on Home gets the
//! island's pulse once. What the agent does comes from the runtime's shared settings the
//! agent writes (agent.ui: its voice; agent.isle: thinking; agent.build: that an app was installed),
//! see `doing`.
//!
//! (13 Dec, the owner's word) While the Mac builds, the key stays as it is: the build and how far it
//! is are the tile's first on Home (build.rs), and stand on Home once. The design's key says them
//! too (its owner-akey-*-build, a line in the key or an arc round the thumb's): left out here.
use std::time::{Duration, Instant};

use violet::faceplate::{self as fp, building::{Build, Stage}, interactions::{agent_key as K, agent_key::motion as MV, building}, ring, Typography};
use violet::{mix, Canvas, Color, Rect};

use crate::ui::{AgentPhase, State};

/// The key (black; pressed it grows, os/agentkey.js `pulseAt`, it no longer darkens), and what
/// is printed on it.
const BLACK: Color = 0xFF00_0000;
const WHITE: Color = 0xFFFF_FFFF;
/// White at 56 % on black (the bar's words at rest).
const SOFT: Color = 0xFF8F_8F8F;
/// The thumb's label (#f0f0f0, black print).
const LABEL: Color = 0xFFF0_F0F0;
/// How long the key says that a built app is on Home (the design shows each stage of a build
/// `stepSeconds`; it gives no time of its own for this one).
pub const DONE_FOR: Duration = Duration::from_secs(building::STEP_SECONDS as u64);
/// The ring's frames: as the other rings in keys are drawn (missions, My Violet).
pub const RING_EVERY: f64 = 33.0;
/// While the key itself moves (its width, its words, its pulse): every frame of the screen.
pub const FRAME_EVERY: f64 = 1000.0 / 60.0;
pub const SCREEN_W: f32 = SCREEN.0;

const SCREEN: (f32, f32) = (fp::tokens::device::HANDSET.width, fp::tokens::device::HANDSET.height);
/// Top of the bottom fade zone above the agent's key (logical pt).
pub const AREA_TOP: f32 = 660.0;
/// Logical y where the fade reaches 100% solid `ground` — cleanly above every pill top
/// (`Thumb` at 708.0, `Bar` at 716.0, `Capsule` at 720.0).
pub const SOLID_Y: f32 = 700.0;
pub const FADE_H: f32 = SCREEN.1 - AREA_TOP;
/// Extra bottom scroll clearance reserved below the last row when the agent's key is shown
/// (`800 - foot(28) - 124 = 648`, leaving 12 pt crisp gap above `AREA_TOP = 660`).
pub const ROOM: f32 = 124.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Form {
    Capsule,
    Thumb,
    Bar,
}

/// The form the look chooses; None while it is off.
pub fn form() -> Option<Form> {
    match fp::look().settings.get("agentKey") {
        "capsule" => Some(Form::Capsule),
        "thumb" => Some(Form::Thumb),
        "bar" => Some(Form::Bar),
        _ => None,
    }
}

/// What the agent is doing, as the key says it (os/agentkey.js `DOING`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Doing {
    Rest,
    Listen,
    Think,
    /// `title` was built and is on Home now
    Done { title: String },
}

impl Doing {
    pub fn ring(&self) -> ring::Mode {
        match self {
            Doing::Rest | Doing::Done { .. } => ring::Mode::Idle,
            Doing::Listen => ring::Mode::Listen,
            Doing::Think => ring::Mode::Think,
        }
    }

    pub fn says(&self) -> String {
        match self {
            Doing::Rest => "Ask Violet".into(),
            Doing::Listen => "Listening".into(),
            Doing::Think => "Thinking".into(),
            Doing::Done { title } => format!("{title} is on Home"),
        }
    }
}

/// What the agent is doing for the key, from what Home last heard: thinking (agent.isle) first,
/// then its voice (agent.ui: listening, coming to listen or speaking, a conversation going on),
/// then an app built a moment ago (`State::built`, `DONE_FOR`), else at rest. A build going on is
/// not the key's to say: the tile first on Home does (build.rs).
pub fn doing(s: &State, now: Instant) -> Doing {
    if s.agent.thinking {
        return Doing::Think;
    }
    if matches!(s.agent.phase, AgentPhase::Listening | AgentPhase::Connecting | AgentPhase::Speaking) {
        return Doing::Listen;
    }
    if let Some((title, _)) = s.built.as_ref().filter(|(_, at)| now.saturating_duration_since(*at) < DONE_FOR) {
        return Doing::Done { title: title.clone() };
    }
    Doing::Rest
}

/// The build that stood on Home is installed: the agent says so in so many words, and the key
/// repeats it for a moment. A build that is only gone was not (it failed, or the phone was
/// unpaired).
pub fn installed(was: Option<&Build>, now: Option<&Build>) -> Option<String> {
    let now = now.filter(|b| b.stage == Stage::Installed)?;
    was.map(|_| now.title.clone())
}

/// The room Home keeps under its last tile while the look has a key (`--os-akey-room`).
pub fn room() -> f32 {
    if form().is_some() { ROOM } else { 0.0 }
}

/// The fade zone the key stands over: from `AREA_TOP` (660 pt) to the bottom of the screen.
pub fn area() -> Rect {
    fp::bounds(0.0, AREA_TOP, SCREEN.0, FADE_H)
}

/// Where everything of the key stands, logical (os/agentkey.js CSS).
#[derive(Clone, Debug, PartialEq)]
pub struct Layout {
    pub form: Form,
    /// the black key: x, y, width, height (round by half its height)
    pub key: (f32, f32, f32, f32),
    /// the ring: centre and size
    pub ring: (f32, f32, f32),
    /// what it says: x, top of the line, the words (cut to their room), their style's size
    pub words: Option<(f32, f32, String, f32)>,
    /// the thumb's label: x, y, width, height
    pub label: Option<(f32, f32, f32, f32)>,
    /// the bar's microphone key: centre and size
    pub mic: Option<(f32, f32, f32)>,
}

/// 15/20 on the black keys, 14/20 in the thumb's label (Inter's tracking as the reference sets
/// it, -0.112 px).
fn words_style(size: f32) -> fp::Style {
    fp::Style { size, line: 20.0, tracking_em: -0.112 / size, ..fp::t().body }
}

pub fn layout(form: Form, doing: &Doing, f: &Typography) -> Layout {
    let (w, h) = SCREEN;
    let says = doing.says();
    match form {
        Form::Capsule => {
            let (height, ring) = (K::capsule::HEIGHT, K::capsule::RING);
            let style = words_style(15.0);
            // padding 0 22 0 12, the ring, a gap of 10; never wider than the screen less 48
            let most = w - 48.0;
            let room = (most - 12.0 - ring - 10.0 - 22.0).max(0.0);
            let words = f.fit(style, &says, room);
            let width = 12.0 + ring + 10.0 + f.width(style, &words) + 22.0;
            let (x, y) = ((w - width) / 2.0, h - K::BOTTOM - height);
            let mid = y + height / 2.0;
            let wx = x + 12.0 + ring + 10.0;
            Layout {
                form,
                key: (x, y, width, height),
                ring: (x + 12.0 + ring / 2.0, mid, ring),
                words: Some((wx, mid - 10.0, words, 15.0)),
                label: None,
                mic: None,
            }
        }
        Form::Thumb => {
            let size = K::thumb::SIZE;
            let (x, y) = (w - K::thumb::SIDE - size, h - K::BOTTOM - size);
            let (cx, cy) = (x + size / 2.0, y + size / 2.0);
            // the label: 40 high, its right 10 from the key, padding 0 16, a gap of 8; none at rest
            let label = (*doing != Doing::Rest).then(|| {
                let (width, words) = thumb_label(doing, f);
                let right = x - 10.0;
                ((right - width, cy - 20.0, width, 40.0), words)
            });
            Layout {
                form,
                key: (x, y, size, size),
                ring: (cx, cy, K::thumb::RING),
                words: label.as_ref().map(|((lx, ly, _, _), words)| (lx + 16.0, ly + 10.0, words.clone(), 14.0)),
                label: label.map(|(r, _)| r),
                mic: None,
            }
        }
        Form::Bar => {
            let (height, ring) = (K::bar::HEIGHT, K::bar::RING);
            let (x, y, width) = (K::bar::SIDE, h - K::BOTTOM - height, w - 2.0 * K::bar::SIDE);
            let mid = y + height / 2.0;
            let style = words_style(15.0);
            // padding 0 8 0 14, gaps of 12; the microphone 40 at the right
            let mic_x = x + width - 8.0 - 40.0;
            let wx = x + 14.0 + ring + 12.0;
            let words = f.fit(style, &says, (mic_x - 12.0 - wx).max(0.0));
            Layout {
                form,
                key: (x, y, width, height),
                ring: (x + 14.0 + ring / 2.0, mid, ring),
                words: Some((wx, mid - 10.0, words, 15.0)),
                label: None,
                mic: Some((mic_x + 20.0, mid, 40.0)),
            }
        }
    }
}

/// The thumb's label for what the agent does: its width and its words (cut to the room beside
/// the key), as it stands when it is out (at rest too: it grows out of the key to that width).
fn thumb_label(doing: &Doing, f: &Typography) -> (f32, String) {
    let style = words_style(14.0);
    let most = SCREEN.0 - (K::thumb::SIDE + K::thumb::SIZE + 34.0);
    let words = f.fit(style, &doing.says(), (most - 32.0).max(0.0));
    (16.0 + f.width(style, &words) + 16.0, words)
}

/// The width the moving shape comes to rest at for `doing`: the capsule's, or the thumb's
/// label's (os/agentkey.js `target`); the bar does not change its width.
pub fn shape_width(form: Form, doing: &Doing, f: &Typography) -> f32 {
    match form {
        Form::Capsule => layout(form, doing, f).key.2,
        Form::Thumb => thumb_label(doing, f).0,
        Form::Bar => layout(form, doing, f).key.2,
    }
}

// ---------- motion: every number a function of the clock (os/agentkey.js)

/// The closed-form damped spring (src/motion/spring.js `springAt`): where it is and how fast it
/// goes `t` s after it set off from `x0` with speed `v0` toward `to`. The design's springs here
/// are never over-damped; a ratio of 1 or more is taken as critical.
pub fn spring_at(response: f32, zeta: f32, x0: f32, to: f32, v0: f32, t: f32) -> (f32, f32) {
    let w0 = std::f32::consts::TAU / response;
    let d = x0 - to;
    if zeta < 1.0 {
        let wd = w0 * (1.0 - zeta * zeta).sqrt();
        let a = zeta * w0;
        let c2 = (v0 + a * d) / wd;
        let e = (-a * t).exp();
        let (s, c) = (wd * t).sin_cos();
        (to + e * (d * c + c2 * s), e * ((c2 * wd - a * d) * c - (a * c2 + d * wd) * s))
    } else {
        let c2 = v0 + w0 * d;
        let e = (-w0 * t).exp();
        (to + e * (d + c2 * t), e * (c2 - w0 * (d + c2 * t)))
    }
}

/// One value on a spring, as a function of the clock alone: the browser's SpringValue, which
/// starts each movement from where the value is with the speed it has. A movement may wait
/// (`go_after`); waiting, it stands where it was.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Seg {
    pub x0: f32,
    pub v0: f32,
    pub to: f32,
    pub at: Option<Instant>,
    pub spring: [f32; 2],
}

impl Seg {
    pub fn still(x: f32) -> Self {
        Seg { x0: x, v0: 0.0, to: x, at: None, spring: [1.0, 1.0] }
    }
    /// Where it is and its speed at `now`.
    pub fn value(&self, now: Instant) -> (f32, f32) {
        match self.at {
            None => (self.to, 0.0),
            Some(at) if now < at => (self.x0, self.v0),
            Some(at) => spring_at(self.spring[0], self.spring[1], self.x0, self.to, self.v0, now.duration_since(at).as_secs_f32()),
        }
    }
    pub fn x(&self, now: Instant) -> f32 {
        self.value(now).0
    }
    pub fn go(&mut self, to: f32, spring: [f32; 2], now: Instant) {
        self.go_after(to, spring, 0.0, now);
    }
    pub fn go_after(&mut self, to: f32, spring: [f32; 2], delay: f32, now: Instant) {
        let (x, v) = self.value(now);
        *self = Seg { x0: x, v0: v, to, at: Some(now + Duration::from_secs_f32(delay.max(0.0))), spring };
    }
    /// Within `eps` of its place and all but still.
    pub fn settled(&self, now: Instant, eps: f32) -> bool {
        let (x, v) = self.value(now);
        self.at.is_none() || (self.at.is_some_and(|at| now >= at) && (x - self.to).abs() < eps && v.abs() < eps * 20.0)
    }
}

/// The island's pulse (os/agentkey.js `pulseAt`): its scale `t` s after the finger came down,
/// the finger up after `up` s (f32::INFINITY while it is down): toward `toward` on the press's
/// `out` spring for as long as the finger is down but at most out[2] s, then back to 1 on its
/// `back` spring from where it is, with the speed it has.
pub fn pulse_at(t: f32, up: f32, toward: f32) -> f32 {
    let (o, b) = (MV::press::OUT, MV::press::BACK);
    let out = up.min(o[2]).max(0.0);
    if t <= out {
        return spring_at(o[0], o[1], 1.0, toward, 0.0, t.max(0.0)).0;
    }
    let (x, v) = spring_at(o[0], o[1], 1.0, toward, 0.0, out);
    spring_at(b[0], b[1], x, 1.0, v, t - out).0
}

/// What a part `width` px wide is pulled toward when pressed: the island's own pull, or for a
/// wider part the island's pixels (os/agentkey.js `pressScale`).
pub fn press_toward(width: f32) -> f32 {
    1.0 + (MV::press::TOWARD - 1.0) * (MV::press::ISLAND / width.max(1.0)).min(1.0)
}

/// A press of the key (or the bar's microphone) and its pulse.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Pulse {
    pub at: Instant,
    /// how long the finger was down (s); None while it is
    pub up: Option<f32>,
    pub toward: f32,
    pub part: Press,
}

impl Pulse {
    pub fn scale(&self, now: Instant) -> f32 {
        pulse_at(now.saturating_duration_since(self.at).as_secs_f32(), self.up.unwrap_or(f32::INFINITY), self.toward)
    }
    pub fn over(&self, now: Instant) -> bool {
        self.up.is_some_and(|up| now.saturating_duration_since(self.at).as_secs_f32() > up + MV::press::SETTLE)
    }
}

/// How the key moves: kept by Home, told each new thing the agent does (`go`) and each press;
/// what is drawn is read from it at the frame's time (`draw`).
#[derive(Clone, Debug, Default)]
pub struct Motion {
    pub form: Option<Form>,
    pub doing: Option<Doing>,
    /// the capsule's width, or the thumb's label's
    pub width: Option<Seg>,
    /// the thumb's label: 1 out, 0 gone into the key
    pub shown: Option<Seg>,
    /// the light of the words now, and the words leaving with theirs
    pub words: Option<Seg>,
    pub old: Option<(Doing, Seg)>,
    pub pulse: Option<Pulse>,
}

impl Motion {
    /// Stand at `doing` at once (Home appearing, another form): nothing moves.
    pub fn set(&mut self, form: Form, doing: &Doing, f: &Typography) {
        *self = Motion {
            form: Some(form),
            doing: Some(doing.clone()),
            width: Some(Seg::still(shape_width(form, doing, f))),
            shown: Some(Seg::still(if *doing == Doing::Rest { 0.0 } else { 1.0 })),
            words: Some(Seg::still(1.0)),
            old: None,
            pulse: self.pulse,
        };
    }

    /// Go to `doing` from where everything stands at `now` (os/agentkey.js `move`): the shape
    /// on the island's spring, the old words out on the quick spring, the new ones in after a
    /// moment; a build that landed while the key was at rest gets the island's pulse.
    pub fn go(&mut self, form: Form, doing: &Doing, f: &Typography, now: Instant) {
        let Some(was) = self.doing.clone().filter(|_| self.form == Some(form)) else {
            self.set(form, doing, f);
            return;
        };
        if was == *doing {
            return;
        }
        let mut old = self.words.unwrap_or(Seg::still(1.0));
        old.go(0.0, MV::words::OUT, now);
        self.old = Some((was.clone(), old));
        let mut words = Seg::still(0.0);
        words.go_after(1.0, MV::words::IN, MV::words::DELAY, now);
        self.words = Some(words);
        let seg = |s: &mut Option<Seg>, x: f32, to: f32, spring: [f32; 2]| s.get_or_insert(Seg::still(x)).go(to, spring, now);
        seg(&mut self.width, shape_width(form, &was, f), shape_width(form, doing, f), MV::MORPH);
        if form == Form::Thumb {
            seg(&mut self.shown, if was == Doing::Rest { 0.0 } else { 1.0 }, if *doing == Doing::Rest { 0.0 } else { 1.0 }, MV::MORPH);
        }
        if matches!(doing, Doing::Done { .. }) && was == Doing::Rest {
            self.ack(shape_width(form, doing, f).max(if form == Form::Thumb { K::thumb::SIZE } else { 0.0 }), now);
        }
        self.doing = Some(doing.clone());
    }

    /// The finger came down on the key (or the microphone) `width` px wide.
    pub fn press(&mut self, part: Press, width: f32, now: Instant) {
        self.pulse = Some(Pulse { at: now, up: None, toward: press_toward(width), part });
    }

    /// The finger went up.
    pub fn lift(&mut self, now: Instant) {
        if let Some(p) = self.pulse.as_mut().filter(|p| p.up.is_none()) {
            p.up = Some(now.saturating_duration_since(p.at).as_secs_f32());
        }
    }

    /// The island's acknowledging pulse: a tap's (`press.tap`).
    pub fn ack(&mut self, width: f32, now: Instant) {
        self.pulse = Some(Pulse { at: now, up: Some(MV::press::TAP), toward: press_toward(width), part: Press::Key });
    }

    /// How long the finger has been down on the key (s), while it is.
    pub fn held(&self, now: Instant) -> Option<f32> {
        self.pulse.filter(|p| p.up.is_none() && p.part == Press::Key).map(|p| now.saturating_duration_since(p.at).as_secs_f32())
    }

    /// Whether anything of it still moves at `now` (Home draws it every frame until it rests).
    pub fn moving(&self, now: Instant) -> bool {
        let segs = [(self.width, 0.05), (self.shown, 0.002), (self.words, 0.002)];
        segs.iter().any(|(s, eps)| s.is_some_and(|s| !s.settled(now, *eps)))
            || self.old.as_ref().is_some_and(|(_, s)| !s.settled(now, 0.002))
            || self.pulse.is_some_and(|p| !p.over(now))
    }

    fn val(s: Option<Seg>, now: Instant, or: f32) -> f32 {
        s.map_or(or, |s| s.x(now))
    }
}

impl Layout {
    /// The key's box on the glass (what opens the agent; for the bar, all of it but the
    /// microphone, `mic_rect`).
    pub fn key_rect(&self) -> Rect {
        let (x, y, w, h) = self.key;
        fp::bounds(x, y, w, h)
    }

    pub fn mic_rect(&self) -> Option<Rect> {
        self.mic.map(|(cx, cy, s)| fp::bounds(cx - s / 2.0, cy - s / 2.0, s, s))
    }

    /// Where the ring is drawn (its dust is cut to its box).
    pub fn ring_rect(&self) -> Rect {
        let (cx, cy, s) = self.ring;
        fp::bounds(cx - s / 2.0, cy - s / 2.0, s, s).inset(-2)
    }
}

/// The ring at `t` seconds centred at (cx, cy), `size` across; with reduced motion it stands,
/// settled in its mode. (It keeps its size while the key is pressed: ring.rs knows a ring again
/// by its size, and a ring at a new size each frame would start afresh and lose its blend.)
fn draw_ring(canvas: &mut Canvas, (cx, cy, size): (f32, f32, f32), mode: ring::Mode, t: f64) {
    let previous = canvas.clip();
    canvas.set_clip(previous.intersect(fp::bounds(cx - size / 2.0, cy - size / 2.0, size, size)));
    if fp::look().settings.is("reduce", "on") {
        ring::Ring::settled(ring::POINTS, mode, 0.0).draw(canvas, cx, cy, size, WHITE);
    } else {
        ring::draw(canvas, cx, cy, size, mode, t, WHITE);
    }
    canvas.set_clip(previous);
}

/// Smoothly dissolve tiles over `AREA_TOP..SOLID_Y` (`660..700` pt) into solid `ground` on a
/// 40 pt smoothstep S-curve, then fill solid `ground` from `SOLID_Y` to the bottom edge so cards
/// never butt against or bleed around the `Ask Violet` bar (`716..772` pt).
fn fade(canvas: &mut Canvas, ground: Color) {
    let r = area().intersect(canvas.clip());
    if r.is_empty() {
        return;
    }
    let top = fp::px(AREA_TOP) as f32;
    let solid_px = fp::px(SOLID_Y);
    let span = (solid_px as f32 - top).max(1.0);
    let fade_end = r.y1.min(solid_px);
    for y in r.y0..fade_end {
        let t = ((y as f32 + 0.5 - top) / span).clamp(0.0, 1.0);
        let a = t * t * (3.0 - 2.0 * t);
        let w = (a * 256.0).round() as u32;
        if w >= 256 {
            canvas.fill(Rect::new(r.x0, y, r.x1, y + 1), ground);
        } else if w > 0 {
            canvas.blend_span_weight(y, r.x0, r.x1, ground, w);
        }
    }
    if r.y1 > solid_px {
        canvas.fill(Rect::new(r.x0, r.y0.max(solid_px), r.x1, r.y1), ground);
    }
}

/// The microphone (os/agentkey.js MIC, 18 on its 18 grid, a line of 1.6) centred at (cx, cy).
fn mic_mark(canvas: &mut Canvas, cx: f32, cy: f32, c: Color) {
    use std::f32::consts::PI;
    let s = fp::SCALE;
    let (ox, oy) = ((cx - 9.0) * s, (cy - 9.0) * s);
    let p = |x: f32, y: f32| (ox + x * s, oy + y * s);
    let w = 1.6 * s;
    // the capsule: x 6.5 to 11.5, y 2 to 11, round by 2.5
    for x in [6.5, 11.5] {
        let (a, b) = (p(x, 4.5), p(x, 8.5));
        canvas.line(a.0, a.1, b.0, b.1, w, c);
    }
    let (tx, ty) = p(9.0, 4.5);
    canvas.arc(tx, ty, 2.5 * s, w, 0.0, PI, c);
    let (bx, by) = p(9.0, 8.5);
    canvas.arc(bx, by, 2.5 * s, w, -PI, 0.0, c);
    // the stand: half a circle of 5.5 under it, and the stem
    canvas.arc(bx, by, 5.5 * s, w, -PI, 0.0, c);
    for x in [3.5, 14.5] {
        let (a, _) = p(x, 8.5);
        canvas.circle(a, by, w / 2.0, c);
    }
    let (a, b) = (p(9.0, 14.0), p(9.0, 16.5));
    canvas.line(a.0, a.1, b.0, b.1, w, c);
}

/// Held this long (s) the key talks at once.
pub const HOLD: f32 = MV::HOLD;

/// The key's box on the glass as it stands at `now` (its width and its pulse): what the agent's
/// app grows out of when the key is tapped.
pub fn grown(l: &Layout, m: &Motion, now: Instant) -> Rect {
    let (x, y, w, h) = l.key;
    let ours = m.form == Some(l.form);
    let k = m.pulse.filter(|p| ours && p.part == Press::Key).map_or(1.0, |p| p.scale(now));
    let width = if ours && l.form == Form::Capsule { Motion::val(m.width, now, w) } else { w };
    let (cx, cy) = (x + w / 2.0, y + h / 2.0);
    fp::bounds(cx - width * k / 2.0, cy - h * k / 2.0, width * k, h * k)
}

/// What is pressed of the key.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Press {
    Key,
    Mic,
}

/// Text at a size the glyph cache keeps (by the quarter point: parts.rs does the same for a key
/// going down).
fn quarter(size: f32) -> f32 {
    (size * 4.0).round() / 4.0
}

/// One layer of words: what `doing` says from `left`, its line's middle at
/// `mid`, cut to `room`, at `alpha` of its light over `ground` and squished toward its left as it
/// fades (os/agentkey.js `fade`); `k` the key's own pulse.
#[allow(clippy::too_many_arguments)]
fn words_layer(canvas: &mut Canvas, f: &Typography, doing: &Doing, size: f32, (left, mid, room): (f32, f32, f32), alpha: f32, k: f32, (ink, ground): (Color, Color)) {
    if alpha <= 0.004 {
        return;
    }
    let squish = MV::words::SQUISH + (1.0 - MV::words::SQUISH) * alpha.clamp(0.0, 1.0);
    let base = words_style(size);
    // (half a pixel to spare: the room was measured from these very words, and a rounding must
    // not cut them)
    let says = f.fit(base, &doing.says(), room.max(0.0) + 0.5);
    let z = quarter(size * squish * k);
    let style = fp::Style { line: 20.0 * z / size, ..words_style(z) };
    let a = alpha.clamp(0.0, 1.0);
    f.label(canvas, style, &says, left, mid - style.line / 2.0, mix(ground, ink, a));
}

/// The key over what Home drew, within the canvas's clip: the fade, then the form as it stands
/// at `now` (`m`: its width, its words, its pulse); `t` the ring's time (s). `l` is where the
/// key comes to rest for what the agent does now.
pub fn draw(canvas: &mut Canvas, f: &Typography, l: &Layout, doing: &Doing, m: &Motion, now: Instant, t: f64) {
    let ground = fp::g().chassis;
    fade(canvas, ground);
    let clip = canvas.clip();
    let (x, y, w, h) = l.key;
    if l.key_rect().inset(-fp::px(12.0)).intersect(clip).is_empty() && l.label.is_none_or(|(lx, ly, lw, lh)| fp::bounds(lx, ly, lw, lh).intersect(clip).is_empty()) && m.form != Some(Form::Thumb) {
        return;
    }
    let ours = m.form == Some(l.form);
    let pulse = m.pulse.filter(|_| ours && !fp::look().settings.is("reduce", "on"));
    let k_of = |part: Press| pulse.filter(|p| p.part == part).map_or(1.0, |p| p.scale(now));
    let (kk, km) = (k_of(Press::Key), k_of(Press::Mic));
    let words = if ours { Motion::val(m.words, now, 1.0) } else { 1.0 };
    let old = m.old.as_ref().filter(|_| ours).map(|(d, s)| (d, s.x(now)));
    match l.form {
        Form::Capsule => {
            // its width on the island's spring, round its middle; pressed, all of it grows
            let width = if ours { Motion::val(m.width, now, w) } else { w };
            let (cx, cy) = (SCREEN.0 / 2.0, y + h / 2.0);
            let (kw, kh) = (width * kk, h * kk);
            let (kx, ky) = (cx - kw / 2.0, cy - kh / 2.0);
            canvas.round_rect(fp::bounds(kx, ky, kw, kh), kh / 2.0 * fp::SCALE, BLACK);
            let ring = K::capsule::RING;
            let wx = kx + (12.0 + ring + 10.0) * kk;
            // the words are laid out at the size they rest at, and the moving shape cuts them
            let previous = canvas.clip();
            canvas.set_clip(previous.intersect(fp::bounds(kx + 12.0 * kk, ky, (kw - 22.0 * kk).max(0.0), kh)));
            if let Some((d, a)) = old {
                let room = shape_width(Form::Capsule, d, f) - (12.0 + ring + 10.0 + 22.0);
                words_layer(canvas, f, d, 15.0, (wx, cy, room), a, kk, (WHITE, BLACK));
            }
            let room = shape_width(Form::Capsule, doing, f) - (12.0 + ring + 10.0 + 22.0);
            words_layer(canvas, f, doing, 15.0, (wx, cy, room), words, kk, (WHITE, BLACK));
            canvas.set_clip(previous);
            if !l.ring_rect().inset(-fp::px(width.max(w))).intersect(clip).is_empty() {
                draw_ring(canvas, (kx + (12.0 + ring / 2.0) * kk, cy, ring), doing.ring(), t);
            }
        }
        Form::Thumb => {
            let (cx, cy) = (x + w / 2.0, y + h / 2.0);
            canvas.circle(cx * fp::SCALE, cy * fp::SCALE, w / 2.0 * kk * fp::SCALE, BLACK);
            // the label grows out of the key to the left, its light with it
            let shown = if ours { Motion::val(m.shown, now, if l.label.is_some() { 1.0 } else { 0.0 }) } else if l.label.is_some() { 1.0 } else { 0.0 };
            let full = if ours { Motion::val(m.width, now, thumb_label(doing, f).0) } else { thumb_label(doing, f).0 };
            let lw = (full * shown.max(0.0)).max(0.0);
            let light = (shown * 1.6).clamp(0.0, 1.0);
            if lw > 0.5 && light > 0.004 {
                let right = x - 10.0;
                let label = fp::bounds(right - lw, cy - 20.0, lw, 40.0);
                let fill = mix(ground, LABEL, light);
                canvas.round_rect(label, 20.0 * fp::SCALE, fill);
                let previous = canvas.clip();
                canvas.set_clip(previous.intersect(label));
                let wx = right - lw + 16.0;
                // (the words of rest are never in the label: it is out only while the agent does something)
                if let Some((d, a)) = old.filter(|(d, _)| **d != Doing::Rest) {
                    words_layer(canvas, f, d, 14.0, (wx, cy, thumb_label(d, f).0 - 32.0), a * light, 1.0, (BLACK, fill));
                }
                words_layer(canvas, f, doing, 14.0, (wx, cy, thumb_label(doing, f).0 - 32.0), words * light, 1.0, (BLACK, fill));
                canvas.set_clip(previous);
            }
            if !l.ring_rect().intersect(clip).is_empty() {
                // (inside the round key, its box is all black)
                let (rx, ry, size) = l.ring;
                canvas.fill(fp::bounds(rx - size / 2.0, ry - size / 2.0, size, size).intersect(clip).intersect(fp::bounds(cx - w / 2.0, cy - h / 2.0, w, h)), BLACK);
                draw_ring(canvas, l.ring, doing.ring(), t);
            }
        }
        Form::Bar => {
            let (cx, cy) = (x + w / 2.0, y + h / 2.0);
            let (kw, kh) = (w * kk, h * kk);
            let (kx, ky) = (cx - kw / 2.0, cy - kh / 2.0);
            canvas.round_rect(fp::bounds(kx, ky, kw, kh), kh / 2.0 * fp::SCALE, BLACK);
            let at = |px: f32| cx + (px - cx) * kk;
            let (mx, my, ms) = l.mic.unwrap_or((x + w - 28.0, cy, 40.0));
            let wx = at(x + 14.0 + K::bar::RING + 12.0);
            let previous = canvas.clip();
            let room = (mx - ms / 2.0 - 12.0) - (x + 14.0 + K::bar::RING + 12.0);
            let ink = |d: &Doing| if *d == Doing::Rest { SOFT } else { WHITE };
            canvas.set_clip(previous.intersect(fp::bounds(kx, ky, kw, kh)));
            if let Some((d, a)) = old {
                words_layer(canvas, f, d, 15.0, (wx, cy, room), a, kk, (ink(d), BLACK));
            }
            words_layer(canvas, f, doing, 15.0, (wx, cy, room), words, kk, (ink(doing), BLACK));
            canvas.set_clip(previous);
            // the microphone: its own pulse when it is what was pressed
            let (mcx, mcy) = (at(mx), my);
            canvas.circle(mcx * fp::SCALE, mcy * fp::SCALE, ms / 2.0 * kk * km * fp::SCALE, WHITE);
            mic_mark(canvas, mcx, mcy, BLACK);
            if !l.ring_rect().intersect(clip).is_empty() {
                draw_ring(canvas, (at(l.ring.0), l.ring.1, l.ring.2), doing.ring(), t);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fonts() -> Typography {
        Typography::load()
    }

    #[test]
    fn it_says_what_the_agent_does() {
        assert_eq!((Doing::Rest.says(), Doing::Rest.ring()), ("Ask Violet".into(), ring::Mode::Idle));
        assert_eq!((Doing::Listen.says(), Doing::Listen.ring()), ("Listening".into(), ring::Mode::Listen));
        assert_eq!((Doing::Think.says(), Doing::Think.ring()), ("Thinking".into(), ring::Mode::Think));
        let done = Doing::Done { title: "Rounds".into() };
        assert_eq!((done.says(), done.ring()), ("Rounds is on Home".into(), ring::Mode::Idle));
    }

    #[test]
    fn what_it_does_comes_from_what_the_agent_tells_home() {
        let now = Instant::now();
        let mut s = crate::preview::state(0);
        assert_eq!(doing(&s, now), Doing::Rest);
        // a build is the tile's to say, whatever its stage: the key stays at rest, and still says
        // what the agent itself does
        for stage in [Stage::Queued, Stage::Building, Stage::Installing, Stage::Waiting] {
            s.build = Some(Build { title: "Rounds".into(), stage });
            assert_eq!(doing(&s, now), Doing::Rest);
        }
        s.agent.phase = AgentPhase::Listening;
        assert_eq!(doing(&s, now), Doing::Listen);
        s.agent.thinking = true;
        assert_eq!(doing(&s, now), Doing::Think);
        s.agent = Default::default();
        // installed: the agent says it; for a moment the key does too
        let was = Build { title: "Rounds".into(), stage: Stage::Installing };
        let done = Build { title: "Rounds".into(), stage: Stage::Installed };
        assert_eq!(installed(Some(&was), Some(&done)), Some("Rounds".into()));
        assert_eq!(installed(Some(&was), None), None, "gone is not installed");
        assert_eq!(installed(None, Some(&done)), None, "said before, or before Home started");
        assert_eq!(installed(Some(&was), Some(&was)), None);
        s.build = None;
        s.built = Some(("Rounds".into(), now));
        assert_eq!(doing(&s, now), Doing::Done { title: "Rounds".into() });
        assert_eq!(doing(&s, now + DONE_FOR), Doing::Rest);
    }

    /// owner-akey-capsule-rest.json: the capsule 109.23, 720, 141.55 × 52 with "Ask Violet" at
    /// 159.23. The ring 28 at 121.23, 732.
    #[test]
    fn the_capsule_is_as_wide_as_its_words() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let near = |a: f32, b: f32| (a - b).abs() < 1.5;
        let l = layout(Form::Capsule, &Doing::Rest, &f);
        let (x, y, w, h) = l.key;
        assert!(near(x, 109.23) && y == 720.0 && near(w, 141.55) && h == 52.0, "{:?}", l.key);
        assert_eq!((l.ring.0 - 14.0, l.ring.1 - 14.0, l.ring.2), (x + 12.0, 732.0, 28.0));
        assert!(near(l.words.as_ref().unwrap().0, 159.23));
        // a long name is cut, never wider than the screen less 48
        let l = layout(Form::Capsule, &Doing::Done { title: "A very long name for an app somebody asked for".into() }, &f);
        assert!(l.key.2 <= 312.0 + 0.01 && l.words.unwrap().2.ends_with('…'));
    }

    /// owner-akey-thumb-*.json: the key 272, 708, 64 round, the ring 40 at 284, 720; at rest no
    /// label; saying something, one 40 high that ends 10 before the key, its words 16 in.
    #[test]
    fn the_thumb_stands_under_the_right_thumb() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let near = |a: f32, b: f32| (a - b).abs() < 1.5;
        let l = layout(Form::Thumb, &Doing::Rest, &f);
        assert_eq!(l.key, (272.0, 708.0, 64.0, 64.0));
        assert_eq!(l.ring, (304.0, 740.0, 40.0));
        assert!(l.label.is_none() && l.words.is_none());
        let l = layout(Form::Thumb, &Doing::Done { title: "Rounds".into() }, &f);
        let (lx, ly, lw, lh) = l.label.unwrap();
        assert!(near(lx + lw, 262.0) && ly == 720.0 && lh == 40.0, "{:?}", l.label);
        assert!(near(l.words.as_ref().unwrap().0, lx + 16.0));
        assert!(layout(Form::Thumb, &Doing::Listen, &f).label.is_some());
    }

    /// owner-akey-bar-*.json: the bar 12, 716, 336 × 56, the ring 30 at 26, 729, the words at 68,
    /// the microphone 300, 724, 40.
    #[test]
    fn the_bar_is_the_width_of_home() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let l = layout(Form::Bar, &Doing::Rest, &f);
        assert_eq!(l.key, (12.0, 716.0, 336.0, 56.0));
        assert_eq!(l.ring, (41.0, 744.0, 30.0));
        assert_eq!(l.words.as_ref().unwrap().0, 68.0);
        assert_eq!(l.mic, Some((320.0, 744.0, 40.0)));
    }

    #[test]
    fn home_keeps_room_only_while_the_look_has_a_key() {
        let _look = fp::look::hold_worn();
        fp::look::wear(fp::look::Settings::default());
        assert_eq!((form(), room()), (None, 0.0));
        for (v, f) in [("capsule", Form::Capsule), ("thumb", Form::Thumb), ("bar", Form::Bar)] {
            fp::look::wear(fp::look::settings_from(&[("agentKey", v)]));
            assert_eq!((form(), room()), (Some(f), ROOM));
        }
        fp::look::wear(fp::look::Settings::default());
        assert_eq!(area(), fp::bounds(0.0, AREA_TOP, 360.0, FADE_H));
    }

    // ---------- the motion (os/agentkey.js; interactions.agentKey.motion; tools/akey-rig.mjs in
    // Faceplate measures the browser's key the same way)

    fn at(t0: Instant, s: f32) -> Instant {
        t0 + Duration::from_secs_f32(s)
    }

    /// The island's spring (0.512 / 0.816): it passes its place by e^(−πζ/√(1−ζ²)) = 1.2 % of
    /// the way, once, and rests within a pixel of a capsule's change by 0.6 s; critically damped,
    /// it never passes.
    #[test]
    fn the_springs_are_the_islands() {
        let [r, z] = MV::MORPH;
        let peak = (0..2000).map(|i| spring_at(r, z, 0.0, 1.0, 0.0, i as f32 / 1000.0).0).fold(0.0f32, f32::max);
        assert!((peak - 1.012).abs() < 0.001, "{peak}");
        assert!((spring_at(r, z, 132.0, 235.0, 0.0, 0.6).0 - 235.0).abs() < 1.0);
        let [r, z] = MV::words::IN;
        assert!((0..2000).all(|i| spring_at(r, z, 0.0, 1.0, 0.0, i as f32 / 1000.0).0 <= 1.0));
        // a speed it already has is kept: the first instant it moves the way it was going
        let (x, v) = spring_at(r, z, 0.0, 1.0, -3.0, 0.001);
        assert!(x < 0.0 && v < 0.0);
    }

    /// The pulse as measured on the island (iPhone 17 simulator, 9 Dec): held, ×1.122 wide at
    /// 222 ms; a tap of 100 ms, ×1.069 at 142 ms. Here for the island's own width (toward 1.157),
    /// within the fit's 0.7 pt on 125.3.
    #[test]
    fn a_press_grows_as_the_island_does() {
        let peak = |up: f32| (0..1500).map(|i| (i as f32 / 1000.0, pulse_at(i as f32 / 1000.0, up, press_toward(125.3)))).fold((0.0, 0.0f32), |a, b| if b.1 > a.1 { b } else { a });
        let (t, k) = peak(f32::INFINITY);
        assert!((k - 1.122).abs() < 0.008 && (0.19..0.26).contains(&t), "held: {k} at {t}");
        let (t, k) = peak(0.1);
        assert!((k - 1.069).abs() < 0.012 && (0.1..0.2).contains(&t), "tap: {k} at {t}");
        // and it settles back to the key's own size
        assert!((pulse_at(1.2, 0.1, press_toward(125.3)) - 1.0).abs() < 0.001);
        assert!((pulse_at(0.0, f32::INFINITY, 1.157) - 1.0).abs() < 1e-6);
        // a wider part grows by the island's pixels, not its share; a smaller one as the island
        assert!((press_toward(125.3) - 1.157).abs() < 1e-5 && press_toward(64.0) == press_toward(125.3));
        assert!((press_toward(336.0) - (1.0 + 0.157 * 125.3 / 336.0)).abs() < 1e-5);
    }

    /// Time-based, not frame-based: what is drawn is a function of the clock alone, however many
    /// frames were drawn on the way (a slow frame, or none at all, changes nothing).
    #[test]
    fn the_key_moves_by_the_clock_not_the_frames() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let t0 = Instant::now();
        let done = Doing::Done { title: "Rounds".into() };
        let mut a = Motion::default();
        a.set(Form::Capsule, &Doing::Rest, &f);
        let mut b = a.clone();
        a.go(Form::Capsule, &done, &f, t0);
        b.go(Form::Capsule, &done, &f, t0);
        // `a` is looked at every frame, `b` once
        let mut seen = 0.0;
        for i in 0..20 {
            seen = Motion::val(a.width, at(t0, i as f32 / 60.0), 0.0);
        }
        let _ = seen;
        let t = at(t0, 19.0 / 60.0);
        assert_eq!(Motion::val(a.width, t, 0.0), Motion::val(b.width, t, 0.0));
        assert_eq!(a.words.unwrap().x(t), b.words.unwrap().x(t));
    }

    /// Rest → done on the capsule: from 141.55 to the wider words on the island's spring, never a jump
    /// (no frame of 60 moves it more than the spring's fastest), past its place by about 1.2 %
    /// once, at rest by 0.7 s; the words cross: the old gone quickly, the new after 0.1 s.
    #[test]
    fn the_capsule_widens_on_one_spring_and_its_words_cross() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let t0 = Instant::now();
        let done = Doing::Done { title: "Rounds".into() };
        let mut m = Motion::default();
        m.set(Form::Capsule, &Doing::Rest, &f);
        let (from, to) = (layout(Form::Capsule, &Doing::Rest, &f).key.2, layout(Form::Capsule, &done, &f).key.2);
        m.go(Form::Capsule, &done, &f, t0);
        let w = |s: f32| Motion::val(m.width, at(t0, s), 0.0);
        assert!((w(0.0) - from).abs() < 1e-3);
        let frames: Vec<f32> = (0..60).map(|i| w(i as f32 / 60.0)).collect();
        let most = frames.windows(2).map(|p| (p[1] - p[0]).abs()).fold(0.0f32, f32::max);
        assert!(most < 0.2 * (to - from), "a frame moved {most}");
        let over = frames.iter().fold(0.0f32, |a, &x| a.max(x - to));
        assert!((over / (to - from) - 0.012).abs() < 0.003, "past its place {over}");
        assert!((w(0.7) - to).abs() < 0.5);
        assert!(m.moving(at(t0, 0.3)) && !m.moving(at(t0, 2.0)));
        // the words: the old at full light, all but gone (5 %) by 0.15 s; the new dark until 0.1 s
        let old = m.old.as_ref().unwrap().1;
        assert!((old.x(t0) - 1.0).abs() < 1e-4 && old.x(at(t0, 0.15)) < 0.06 && old.x(at(t0, 0.3)) < 0.002);
        let new = m.words.unwrap();
        assert!(new.x(at(t0, 0.099)) == 0.0 && new.x(at(t0, 0.3)) > 0.5 && new.x(at(t0, 0.9)) > 0.97);
    }

    /// Sent elsewhere mid-way, it goes on from where it is with the speed it has: no jump in
    /// where it is, none in how fast it goes.
    #[test]
    fn caught_mid_way_it_turns_without_a_jump() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let t0 = Instant::now();
        let mut m = Motion::default();
        m.set(Form::Capsule, &Doing::Rest, &f);
        m.go(Form::Capsule, &Doing::Done { title: "Rounds".into() }, &f, t0);
        let mid = at(t0, 0.12);
        let before = m.width.unwrap().value(mid);
        m.go(Form::Capsule, &Doing::Listen, &f, mid);
        let after = m.width.unwrap().value(mid);
        assert!((before.0 - after.0).abs() < 1e-3 && (before.1 - after.1).abs() < 1e-2, "{before:?} {after:?}");
        // the words that were coming leave from the light they had
        let (_, old) = m.old.as_ref().unwrap();
        assert!((old.x(mid) - before_words(t0, mid)).abs() < 1e-4);
    }

    fn before_words(t0: Instant, t: Instant) -> f32 {
        let mut s = Seg::still(0.0);
        s.go_after(1.0, MV::words::IN, MV::words::DELAY, t0);
        s.x(t)
    }

    /// The thumb's label grows out of the key and goes back into it at rest; a build that lands
    /// on Home gets the island's pulse once, a tap's.
    #[test]
    fn the_thumbs_label_grows_out_of_the_key_and_a_landed_build_pulses() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let t0 = Instant::now();
        let mut m = Motion::default();
        m.set(Form::Thumb, &Doing::Rest, &f);
        assert_eq!(m.shown.unwrap().x(t0), 0.0);
        m.go(Form::Thumb, &Doing::Listen, &f, t0);
        let shown = |s: f32| m.shown.unwrap().x(at(t0, s));
        assert!(shown(0.0) == 0.0 && shown(0.1) > 0.2 && (shown(0.8) - 1.0).abs() < 0.01);
        m.go(Form::Thumb, &Doing::Rest, &f, at(t0, 1.0));
        let t2 = at(t0, 2.0);
        m.go(Form::Thumb, &Doing::Done { title: "Rounds".into() }, &f, t2);
        let p = m.pulse.expect("a landed build pulses");
        let most = (0..60).map(|i| p.scale(at(t2, i as f32 / 60.0))).fold(0.0f32, f32::max);
        assert!(most > 1.05 && most < 1.09, "{most}");
        assert!(!m.moving(at(t2, 2.0)));
        m.go(Form::Thumb, &Doing::Rest, &f, at(t2, 2.0));
        assert!(m.shown.unwrap().x(at(t2, 3.0)) < 0.01);
    }

    /// Held, the key says how long; let go, its pulse settles; the box the agent's app grows out
    /// of is the key as it stands, pulse and all.
    #[test]
    fn a_hold_is_timed_and_a_tap_opens_out_of_the_key() {
        let _look = fp::look::hold_worn();
        let f = fonts();
        let t0 = Instant::now();
        let mut m = Motion::default();
        m.set(Form::Capsule, &Doing::Rest, &f);
        let l = layout(Form::Capsule, &Doing::Rest, &f);
        m.press(Press::Key, l.key.2, t0);
        assert!((m.held(at(t0, 0.5)).unwrap() - 0.5).abs() < 1e-4);
        assert!(HOLD > 0.3 && HOLD < 0.6);
        let r = grown(&l, &m, at(t0, 0.2));
        assert!(r.width() > fp::px(l.key.2) && r.height() > fp::px(l.key.3));
        m.lift(at(t0, 0.07));
        assert!(m.held(at(t0, 0.5)).is_none());
        assert!(m.moving(at(t0, 0.5)) && !m.moving(at(t0, 2.0)));
        assert_eq!(grown(&l, &m, at(t0, 3.0)), l.key_rect());
    }

    /// Stills of the key moving, for the eye (PPM, the foot of the screen only):
    /// `FILM_DIR=/abs/path cargo test -p home --release -- --ignored --nocapture key_film`.
    /// rest → done (its pulse) on both, and a press held 0.3 s on the capsule.
    #[test]
    #[ignore]
    fn key_film() {
        let Ok(dir) = std::env::var("FILM_DIR") else { return };
        let _look = fp::look::hold_worn();
        let f = fonts();
        let done = Doing::Done { title: "Rounds".into() };
        let save = |name: &str, i: usize, c: &Canvas| {
            let top = fp::px(SCREEN.1 - 140.0);
            let mut out = format!("P6\n{} {}\n255\n", violet::W, violet::H as i32 - top).into_bytes();
            for y in top..violet::H as i32 {
                for x in 0..violet::W as i32 {
                    let p = c.get(x, y);
                    out.extend_from_slice(&[(p >> 16) as u8, (p >> 8) as u8, p as u8]);
                }
            }
            std::fs::write(format!("{dir}/{name}-{i:02}.ppm"), out).unwrap();
        };
        for (form, name) in [(Form::Capsule, "capsule"), (Form::Thumb, "thumb")] {
            fp::look::wear(fp::look::settings_from(&[("form", "studio"), ("theme", "studio"), ("agentKey", if form == Form::Thumb { "thumb" } else { "capsule" })]));
            let t0 = Instant::now();
            for (scene, from, to, press) in [("done", Doing::Rest, done.clone(), false), ("press", Doing::Rest, Doing::Rest, true)] {
                if form == Form::Thumb && scene != "done" {
                    continue;
                }
                let mut m = Motion::default();
                m.set(form, &from, &f);
                if press {
                    m.press(Press::Key, layout(form, &from, &f).key.2, t0);
                    m.lift(at(t0, 0.3));
                } else {
                    m.go(form, &to, &f, t0);
                }
                let l = layout(form, &to, &f);
                for i in 0..14 {
                    let now = at(t0, i as f32 * 0.04);
                    let mut c = Canvas::new(violet::W, violet::H);
                    c.fill(c.bounds(), fp::g().chassis);
                    draw(&mut c, &f, &l, &to, &m, now, 10.0 + i as f64 * 0.04);
                    save(&format!("{name}-{scene}"), i, &c);
                }
            }
        }
    }

    /// Smoothstep fade clears tiles strictly above every `Ask Violet` pill top and respects theme ground.
    #[test]
    fn the_fade_goes_to_the_ground() {
        let _look = fp::look::hold_worn();
        for settings in [
            fp::look::Settings::default(),
            fp::look::settings_from(fp::look::PHONE_BASE),
            fp::look::settings_from(&[("form", "studio"), ("theme", "studio"), ("appearance", "dark")]),
        ] {
            fp::look::wear(settings);
            let ground = fp::g().chassis;
            let fill_other = if ground == 0xFF00_0000 { 0xFFFF_FFFF } else { 0xFF00_0000 };
            let mut c = Canvas::new(violet::W, violet::H);
            c.fill(c.bounds(), fill_other);
            fade(&mut c, ground);
            // Strictly untouched above AREA_TOP (660 pt)
            assert_eq!(c.get(10, fp::px(AREA_TOP) - 1), fill_other);
            // Transitioning around midpoint (680 pt) on smoothstep curve
            let mid = c.get(10, fp::px(680.0));
            assert_ne!(mid, fill_other);
            assert_ne!(mid, ground);
            // 100% solid ground from SOLID_Y (700 pt) down through Thumb (708), Bar (716), Capsule (720), and bottom (800)
            for y in [SOLID_Y, 708.0, 716.0, 720.0, 772.0] {
                assert_eq!(c.get(10, fp::px(y)), ground, "expected solid ground at {y} pt");
            }
            assert_eq!(c.get(10, violet::H as i32 - 1), ground);
        }
    }

    #[test]
    fn agent_key_room_clears_fade_top() {
        let _look = fp::look::hold_worn();
        fp::look::wear(fp::look::settings_from(&[("agentKey", "bar")]));
        assert_eq!(room(), 124.0);
        assert_eq!(area(), fp::bounds(0.0, 660.0, 360.0, 140.0));
        fp::look::wear(fp::look::settings_from(&[("agentKey", "off")]));
        assert_eq!(room(), 0.0);
    }
}
