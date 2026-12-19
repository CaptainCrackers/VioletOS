//! Personal "From your Mac" card on Home and its confirmation sheet for personal OS builds.
//!
//! Visually distinct from Official VioletOS updates (`update_card.rs`):
//! - White `#FFFFFF` surface with a 1.5 pt dashed border
//! - Laptop / Mac icon (never the official boiling squiggle)
//! - `"FROM YOUR MAC"` eyebrow provenance
//! - Right-edge `40x40 pt` `×` dismiss target, or Keep while the system is only being tried
//!
//! Cooperates with `update_card.rs` and `build.rs` in `bento.rs`'s top stack so the Official
//! `update_card` is never hidden.
use std::cell::Cell;

use violet::faceplate::{self as fp, parts, studio as st, tokens::layout, Style, Typography};
use violet::{Canvas, Color, Rect, H, W};

/// Compact card height (logical pt) when ready/failed vs while showing the 3 pt progress bar.
pub const HEIGHT: f32 = 76.0;
pub const HEIGHT_PROGRESS: f32 = 86.0;
/// What a second line of words under the title adds to the card.
const SECOND_LINE: f32 = 18.0;
const RADIUS: f32 = st::ROW_RADIUS;
const BORDER_W: f32 = 1.5;
const ICON_X: f32 = 18.0;
const ICON_SIZE: f32 = 28.0;
const WORDS_X: f32 = 58.0;
const DISMISS_SIZE: f32 = 40.0;
const DISMISS_RIGHT_PAD: f32 = 8.0;
/// The Keep key of a system that is being tried, where the × is else.
const KEEP_W: f32 = 64.0;
const KEEP_RIGHT_PAD: f32 = 12.0;
const LINE_IN: f32 = 18.0;
const LINE_UP: f32 = 10.0;
const LINE_H: f32 = 3.0;

const FILL: Color = 0xFFFF_FFFF;
const FILL_PRESSED: Color = 0xFFF2_F2F2;
const BORDER_INK: Color = 0xFF22_2222;
const TRACK: Color = 0xFFE2_E2E2;
const DISMISS_PRESSED: Color = 0xFFE8_E8E8;
const SCRIM: Color = 0x8C00_0000;
const SHEET_KEY_H: f32 = 56.0;

const OFFER_TMP_PATH: &str = "/tmp/.agent-offer.json";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OfferKind {
    App,
    Os,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OfferState {
    Building(u8),
    Ready,
    Installing(u8),
    Failed,
    // Of a whole system only (the Agent's os_install.rs):
    /// Display asks for the owner's yes, or will once the phone is unlocked.
    Approving,
    Verifying(u8),
    /// It is the next start: a tap restarts.
    Restart,
    /// It runs until the next restart, unless the owner keeps it: known to run well, so that it can be.
    Trying(bool),
    /// It did not start, and the system from before is back.
    RolledBack,
    /// It was only tried, and the system from before is back as planned.
    WentBack,
    /// It runs, but has not reached the Mac since it started.
    Unreachable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Offer {
    pub offer_id: String,
    pub kind: OfferKind,
    pub title: String,
    pub summary: String,
    pub mac_name: String,
    pub state: OfferState,
    pub base_version: Option<u32>,
    pub local_seq: Option<u64>,
    pub requires_restart: bool,
    /// A whole system, not apps over this one: the Mac builds it once the owner asks for it.
    pub whole: bool,
    /// The owner asked for it already.
    pub accepted: bool,
    /// The sheet offers to try it first: the Agent says the build and this phone can.
    pub can_try: bool,
    /// The owner asked for that.
    pub as_try: bool,
    /// An app or overlay the phone pulls from the Mac's list (the Agent's pull.rs): while it
    /// installs, its summary is only what it waits for ("Waiting for the connection…", "Unlock to
    /// approve your Mac"), not what the item is.
    pub pulled: bool,
    /// One a Mac pushed that the owner asked for while no Mac heard it (the Agent's pull.rs
    /// `accept_later`): its summary is what it waits for too.
    pub waits: bool,
}

/// What a tap on the card does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tap {
    Accept,
    Sheet,
    Restart,
    Nothing,
}

impl Offer {
    pub fn height(&self) -> f32 {
        match self.state {
            OfferState::Building(_) | OfferState::Installing(_) | OfferState::Verifying(_) => HEIGHT_PROGRESS,
            _ => HEIGHT,
        }
    }

    pub fn is_building(&self) -> bool {
        matches!(self.state, OfferState::Building(_))
    }

    /// An app goes on Home with one tap; a system never without the sheet first.
    pub fn tap(&self) -> Tap {
        match (self.state, self.kind) {
            (OfferState::Building(_), OfferKind::Os) if self.accepted => Tap::Nothing,
            (OfferState::Building(_) | OfferState::Ready | OfferState::Failed, OfferKind::App) => Tap::Accept,
            (OfferState::Building(_) | OfferState::Ready | OfferState::Failed | OfferState::Unreachable | OfferState::Trying(true), _) => Tap::Sheet,
            (OfferState::Restart, _) => Tap::Restart,
            _ => Tap::Nothing,
        }
    }

    /// The card has no × once the system is the next start, nor while it runs on trial or is tried:
    /// the Agent keeps all of them.
    pub fn dismissible(&self) -> bool {
        !matches!(self.state, OfferState::Restart | OfferState::Trying(_)) && !self.on_trial()
    }

    /// The card has Keep in place of its ×.
    pub fn keeps(&self) -> bool {
        self.state == OfferState::Trying(true)
    }

    /// It runs, but is not kept yet. The Agent has words for this check and none for the read-back
    /// before the restart (its os_install.rs `look_os` and `stand`).
    fn on_trial(&self) -> bool {
        self.whole && matches!(self.state, OfferState::Verifying(_)) && !self.summary.is_empty()
    }

    /// The other boot slot is this system's now: an official update has to wait.
    pub fn holds_the_slot(&self) -> bool {
        matches!(self.state, OfferState::Approving | OfferState::Verifying(_) | OfferState::Restart | OfferState::Trying(_)) || self.whole && matches!(self.state, OfferState::Installing(_))
    }

    /// What the official update's card says meanwhile, in place of "Tap to install".
    pub fn update_waits(&self) -> Option<&'static str> {
        self.holds_the_slot().then_some(match self.state {
            OfferState::Trying(_) => "Keep your build or restart first",
            OfferState::Restart => "Restart into your build first",
            _ => "Your Mac\u{2019}s build goes first",
        })
    }

    /// The owner said yes, to installing it or only to trying it: what the card shows until the
    /// Agent has heard it.
    pub fn accept(mut self, as_try: bool) -> Self {
        self.accepted = true;
        self.as_try = as_try;
        if self.whole {
            self.state = OfferState::Building(0);
            self.summary = "Your Mac is building it".into();
        } else if self.is_building() {
            self.summary = "Installing when ready\u{2026}".into();
        } else {
            self.state = OfferState::Installing(0);
        }
        self
    }

    /// Parse the compact `agent.offer` ephemeral setting (`KIND|STATE|PCT|TITLE`).
    pub fn parse_setting(raw: &str) -> Option<Self> {
        let s = raw.trim();
        if s.is_empty() || s == "-" || s.starts_with("error") {
            return None;
        }
        let mut parts = s.splitn(4, '|');
        let kind = match parts.next()? {
            "os" | "os_overlay" | "os_full" => OfferKind::Os,
            "app" => OfferKind::App,
            _ => return None,
        };
        let state_str = parts.next()?;
        let pct = parts.next()?.parse::<u8>().ok()?.min(100);
        let title = parts.next()?.trim().replace('~', " ");
        if title.is_empty() || title == "-" {
            return None;
        }
        let state = match state_str {
            "building" => OfferState::Building(pct),
            "ready" => OfferState::Ready,
            "installing" => OfferState::Installing(pct),
            "failed" => OfferState::Failed,
            "approving" => OfferState::Approving,
            "verifying" => OfferState::Verifying(pct),
            "restart_ready" => OfferState::Restart,
            // (100 once it is known to run well: the Agent's os_install.rs `Record::stand`)
            "trying" => OfferState::Trying(pct == 100),
            "rolled_back" => OfferState::RolledBack,
            "went_back" => OfferState::WentBack,
            "unreachable" => OfferState::Unreachable,
            _ => return None,
        };
        Some(Self {
            offer_id: String::new(),
            kind,
            title,
            summary: String::new(),
            mac_name: String::new(),
            state,
            base_version: None,
            local_seq: None,
            requires_restart: false,
            whole: false,
            accepted: false,
            can_try: false,
            as_try: false,
            pulled: false,
            waits: false,
        })
    }

    /// Enrich a compact `agent.offer` record with rich metadata from `/tmp/.agent-offer.json` if available.
    pub fn merge_tmp_json(mut self, raw_json: &str) -> Self {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(raw_json) else {
            return self;
        };
        if let Some(id) = v["offer_id"].as_str() {
            self.offer_id = id.to_string();
        }
        if let Some(sum) = v["summary"].as_str() {
            self.summary = sum.trim().to_string();
        }
        if let Some(mac) = v["mac_name"].as_str() {
            self.mac_name = mac.trim().to_string();
        }
        if let Some(title) = v["title"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
            self.title = title.to_string();
        }
        if let Some(bv) = v["base_version"].as_u64().and_then(|n| u32::try_from(n).ok()) {
            self.base_version = Some(bv);
        }
        if let Some(seq) = v["local_seq"].as_u64() {
            self.local_seq = Some(seq);
        }
        if let Some(rr) = v["requires_restart"].as_bool() {
            self.requires_restart = rr;
        }
        self.whole = v["raw_kind"] == "os_full";
        self.accepted = v["accepted"] == true;
        self.can_try = self.whole && v["can_try"] == true;
        self.as_try = v["try"] == true;
        self.pulled = v["pull"].is_object();
        self.waits = v["waits"] == true;
        self
    }

    /// Read the active offer from `agent.offer` + `/tmp/.agent-offer.json`.
    pub fn read() -> Option<Self> {
        Self::joined(&violet::sys("get agent.offer"), std::fs::read_to_string(OFFER_TMP_PATH))
    }

    /// The offer the Agent's two records tell together. It writes the file before it names an offer
    /// in the setting and takes the setting down before the file (its `clear_staged_offer`), so a
    /// setting that still names an offer whose file is gone is one the Agent has ended: no card.
    /// (17 Dec: such a card stood at "Installing… 89%" with no Mac's name for over 80 s after its
    /// app was on Home.) A file that cannot be read for another reason leaves the setting's card.
    fn joined(setting: &str, file: std::io::Result<String>) -> Option<Self> {
        let parsed = Self::parse_setting(setting)?;
        match file {
            Ok(json) => Some(parsed.merge_tmp_json(&json)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(_) => Some(parsed),
        }
    }

    pub fn eyebrow(&self) -> String {
        if self.mac_name.is_empty() || self.mac_name.eq_ignore_ascii_case("Your Mac") {
            "FROM YOUR MAC".into()
        } else {
            format!("FROM YOUR MAC \u{00B7} {}", self.mac_name.to_uppercase())
        }
    }

    pub fn subtitle(&self) -> String {
        match self.state {
            OfferState::Approving => {
                if !self.summary.is_empty() {
                    self.summary.clone()
                } else {
                    "Waiting for you to allow it".into()
                }
            }
            OfferState::Verifying(_) if self.on_trial() => self.summary.clone(),
            OfferState::Verifying(pct) => format!("Checking\u{2026} {pct}%"),
            OfferState::Restart if self.as_try => "Ready to try \u{00B7} Tap to restart".into(),
            OfferState::Restart => "Installed \u{00B7} Tap to restart".into(),
            OfferState::Trying(false) => "Making sure it runs well".into(),
            OfferState::Trying(true) => "Trying it. Restart to go back".into(),
            OfferState::WentBack => "Back on the system from before".into(),
            OfferState::RolledBack if self.as_try => "It stopped early and went back".into(),
            OfferState::RolledBack => "It didn\u{2019}t start, so nothing changed".into(),
            OfferState::Unreachable => "Your build can\u{2019}t reach your Mac".into(),
            OfferState::Building(pct) => {
                if !self.summary.is_empty() && (self.whole || self.summary.contains("when ready")) {
                    if pct > 0 {
                        format!("{} \u{00B7} {pct}%", self.summary)
                    } else {
                        self.summary.clone()
                    }
                } else if pct > 0 {
                    format!("Building\u{2026} {pct}%")
                } else {
                    "Building\u{2026}".into()
                }
            }
            OfferState::Installing(pct) => {
                if (self.whole || self.pulled || self.waits) && !self.summary.is_empty() {
                    self.summary.clone()
                } else if pct > 0 {
                    format!("Installing\u{2026} {pct}%")
                } else {
                    "Installing\u{2026}".into()
                }
            }
            OfferState::Failed => {
                if !self.summary.is_empty() {
                    format!("Failed \u{00B7} {}", self.summary)
                } else {
                    "Couldn\u{2019}t install \u{00B7} Tap to retry".into()
                }
            }
            OfferState::Ready => match self.kind {
                OfferKind::App => {
                    if !self.summary.is_empty() {
                        self.summary.clone()
                    } else {
                        "Ready to install \u{00B7} Tap to add".into()
                    }
                }
                OfferKind::Os => {
                    if !self.summary.is_empty() {
                        self.summary.clone()
                    } else {
                        "Ready \u{00B7} Tap to install".into()
                    }
                }
            },
        }
    }

    /// The words under the title as the card sets them: one line, or two for a failure whose reason one
    /// line cannot hold ("Failed · The connection was lost" / "before it finished"). Nothing is cut.
    fn lines(&self, f: &Typography, w: f32) -> Vec<String> {
        let fits = |s: &str| f.width(sub_style(), s) <= w;
        // (an app's card has no sheet to say the rest: all of it on two lines before its first sentence alone on one)
        let whole_first = self.tap() != Tap::Sheet && !fits(&self.subtitle()) && !fits(&self.summary);
        if self.state == OfferState::Failed && !self.summary.is_empty() && (whole_first || self.reason_line(fits).is_none()) {
            let two = parts::wrap(f, sub_style(), &self.subtitle(), w);
            if two.len() == 2 && two.iter().all(|l| fits(l)) {
                return two;
            }
        }
        vec![self.line(fits)]
    }

    /// The card's height with its words set: a failure's reason on two lines makes it that much taller.
    fn height_set(&self, f: &Typography, w: f32) -> f32 {
        self.height() + if self.lines(f, w).len() > 1 { SECOND_LINE } else { 0.0 }
    }

    /// A failure's reason on one line: with "Failed" before it, alone, or its first sentence. None when
    /// none of them fits.
    fn reason_line(&self, fits: impl Fn(&str) -> bool) -> Option<String> {
        let first = self.summary.split(". ").next().unwrap_or_default();
        [self.subtitle(), self.summary.clone(), format!("Failed \u{00B7} {first}"), first.into()].into_iter().find(|s| fits(s))
    }

    /// The subtitle as one line has room for it. A failure's reason is not cut: it stands alone, or
    /// its first sentence does, and the sheet says more of it; a card with no sheet says what a tap does.
    fn line(&self, fits: impl Fn(&str) -> bool) -> String {
        let all = self.subtitle();
        if self.state == OfferState::Ready && !self.summary.is_empty() {
            // What the Mac says of it must not hide that the card wants a tap.
            let tap = match self.kind {
                OfferKind::App => "Tap to add",
                OfferKind::Os if self.can_try => "Tap to try or install",
                OfferKind::Os => "Tap to install",
            };
            return Some(format!("{all} \u{00B7} {tap}")).filter(|s| fits(s)).unwrap_or_else(|| format!("Ready \u{00B7} {tap}"));
        }
        if self.state != OfferState::Failed || self.summary.is_empty() || fits(&all) {
            return all;
        }
        self.reason_line(&fits).unwrap_or_else(|| if self.tap() == Tap::Sheet { "Failed \u{00B7} Tap to see why".into() } else { "Failed \u{00B7} Tap to try again".into() })
    }
}

thread_local! {
    /// Height currently reserved by the personal Mac offer card above Home's tiles (`0.0` when hidden).
    static RESERVED: Cell<f32> = const { Cell::new(0.0) };
    /// That card has Keep at its end, not a ×.
    static KEEPS: Cell<bool> = const { Cell::new(false) };
}

pub fn shown() -> bool {
    RESERVED.with(Cell::get) > 0.0
}

pub fn show(offer: Option<&Offer>) -> bool {
    KEEPS.with(|k| k.set(offer.is_some_and(Offer::keeps)));
    let next = offer.map_or(0.0, Offer::height);
    let prev = RESERVED.with(|r| r.replace(next));
    (prev - next).abs() > 0.5
}

/// `show` with the card's words set in `f`: the room held is the room its lines take.
pub fn show_set(offer: Option<&Offer>, f: &Typography) -> bool {
    KEEPS.with(|k| k.set(offer.is_some_and(Offer::keeps)));
    let next = offer.map_or(0.0, |o| o.height_set(f, words_w(rest(0.0))));
    let prev = RESERVED.with(|r| r.replace(next));
    (prev - next).abs() > 0.5
}

pub fn room() -> f32 {
    let h = RESERVED.with(Cell::get);
    if h > 0.0 {
        h + layout::SEAM
    } else {
        0.0
    }
}

pub fn rest(top: f32) -> Rect {
    let h = RESERVED.with(Cell::get).max(HEIGHT);
    fp::bounds(
        layout::MARGIN,
        top,
        fp::tokens::device::HANDSET.width - 2.0 * layout::MARGIN,
        h,
    )
}

/// Right-edge `40x40 pt` dismiss (`×`) target inside the card `r`, or its Keep.
pub fn dismiss_rect(r: Rect) -> Rect {
    let s = fp::SCALE;
    let (w, pad) = if KEEPS.with(Cell::get) { (KEEP_W, KEEP_RIGHT_PAD) } else { (DISMISS_SIZE, DISMISS_RIGHT_PAD) };
    let side = (DISMISS_SIZE * s).round() as i32;
    let x1 = (r.x1 - (pad * s).round() as i32).max(r.x0);
    let x0 = (x1 - (w * s).round() as i32).max(r.x0);
    let body_h = (HEIGHT * s).round() as i32;
    let y0 = r.y0 + ((body_h - side) / 2).max(0);
    Rect::new(x0, y0, x1, y0 + side)
}

/// Draw a crisp monochrome Mac / laptop icon inside `(x, y, size, size)` logical pt.
fn draw_mac_icon(cv: &mut Canvas, x: f32, y: f32, size: f32, ink: Color) {
    let s = fp::SCALE;
    let stroke = (1.8 * s).max(1.5);
    // Screen bezel (upper 65% of box)
    let sx0 = (x + size * 0.14) * s;
    let sx1 = (x + size * 0.86) * s;
    let sy0 = (y + size * 0.18) * s;
    let sy1 = (y + size * 0.68) * s;
    cv.line(sx0, sy0, sx1, sy0, stroke, ink);
    cv.line(sx1, sy0, sx1, sy1, stroke, ink);
    cv.line(sx1, sy1, sx0, sy1, stroke, ink);
    cv.line(sx0, sy1, sx0, sy0, stroke, ink);
    // Laptop base deck
    let bx0 = (x + size * 0.04) * s;
    let bx1 = (x + size * 0.96) * s;
    let by = (y + size * 0.80) * s;
    cv.line(bx0, by, bx1, by, (2.2 * s).max(2.0), ink);
}

fn draw_cross(cv: &mut Canvas, cx: f32, cy: f32, half: f32, ink: Color) {
    let s = fp::SCALE;
    let w = (1.8 * s).max(1.5);
    cv.line((cx - half) * s, (cy - half) * s, (cx + half) * s, (cy + half) * s, w, ink);
    cv.line((cx + half) * s, (cy - half) * s, (cx - half) * s, (cy + half) * s, w, ink);
}

/// Draw a dashed polyline along a straight segment in device pixels.
fn draw_dashed_segment(cv: &mut Canvas, x0: f32, y0: f32, x1: f32, y1: f32, dash: f32, gap: f32, stroke: f32, ink: Color) {
    let dx = x1 - x0;
    let dy = y1 - y0;
    let len = (dx * dx + dy * dy).sqrt();
    if len < 0.5 {
        return;
    }
    let ux = dx / len;
    let uy = dy / len;
    let step = dash + gap;
    let mut t = 0.0;
    while t < len {
        let end = (t + dash).min(len);
        cv.line(x0 + ux * t, y0 + uy * t, x0 + ux * end, y0 + uy * end, stroke, ink);
        t += step;
    }
}

/// Draw a 1.5 pt dashed rounded rectangle border around `r`.
fn draw_dashed_round_rect(cv: &mut Canvas, r: Rect, radius_pt: f32, ink: Color) {
    let s = fp::SCALE;
    let stroke = (BORDER_W * s).max(1.5);
    let inset = stroke * 0.5 + 0.5;
    let x0 = r.x0 as f32 + inset;
    let y0 = r.y0 as f32 + inset;
    let x1 = r.x1 as f32 - inset;
    let y1 = r.y1 as f32 - inset;
    let rad = (radius_pt * s).min((x1 - x0) * 0.5).min((y1 - y0) * 0.5);
    let dash = 5.0 * s;
    let gap = 4.0 * s;

    // Straight edges
    draw_dashed_segment(cv, x0 + rad, y0, x1 - rad, y0, dash, gap, stroke, ink);
    draw_dashed_segment(cv, x1, y0 + rad, x1, y1 - rad, dash, gap, stroke, ink);
    draw_dashed_segment(cv, x1 - rad, y1, x0 + rad, y1, dash, gap, stroke, ink);
    draw_dashed_segment(cv, x0, y1 - rad, x0, y0 + rad, dash, gap, stroke, ink);

    // 4 rounded corners (each split into 3 subtle dashed arcs)
    let corners = [
        (x1 - rad, y0 + rad, -std::f32::consts::FRAC_PI_2, 0.0),
        (x1 - rad, y1 - rad, 0.0, std::f32::consts::FRAC_PI_2),
        (x0 + rad, y1 - rad, std::f32::consts::FRAC_PI_2, std::f32::consts::PI),
        (x0 + rad, y0 + rad, std::f32::consts::PI, 3.0 * std::f32::consts::FRAC_PI_2),
    ];
    for (cx, cy, a0, a1) in corners {
        // Draw two small arc dashes per corner for clean visual continuity.
        for &(f0, f1) in &[(0.08f32, 0.44f32), (0.58f32, 0.92f32)] {
            let t0 = a0 + (a1 - a0) * f0;
            let tm = a0 + (a1 - a0) * ((f0 + f1) * 0.5);
            let t1 = a0 + (a1 - a0) * f1;
            let p0 = (cx + rad * t0.cos(), cy + rad * t0.sin());
            let pm = (cx + rad * tm.cos(), cy + rad * tm.sin());
            let p1 = (cx + rad * t1.cos(), cy + rad * t1.sin());
            cv.line(p0.0, p0.1, pm.0, pm.1, stroke, ink);
            cv.line(pm.0, pm.1, p1.0, p1.1, stroke, ink);
        }
    }
}

fn title_style() -> Style {
    Style { size: 14.0, line: 19.0, ..st::text_style() }
}

fn sub_style() -> Style {
    Style { size: 13.0, line: 18.0, ..st::text_style() }
}

/// How wide the card's words may be: up to its × or its Keep.
fn words_w(r: Rect) -> f32 {
    let end = if KEEPS.with(Cell::get) { KEEP_W + KEEP_RIGHT_PAD + 8.0 } else { DISMISS_SIZE + DISMISS_RIGHT_PAD + 4.0 };
    ((r.x1 - r.x0) as f32 / fp::SCALE - WORDS_X - end).max(40.0)
}

pub fn draw(
    cv: &mut Canvas,
    f: &Typography,
    offer: &Offer,
    r: Rect,
    visible: Rect,
    pressed: bool,
    dismiss_pressed: bool,
) {
    let s = fp::SCALE;
    let clip = cv.clip();
    let area = clip.intersect(visible);
    if area.is_empty() {
        return;
    }
    cv.set_clip(area);

    // White surface + 1.5 pt dashed border (unmistakably distinct from Official grey update_card)
    cv.round_rect(r, RADIUS * s, if pressed { FILL_PRESSED } else { FILL });
    draw_dashed_round_rect(cv, r, RADIUS, BORDER_INK);

    let x0 = r.x0 as f32 / s;
    let y0 = r.y0 as f32 / s;
    let w = (r.x1 - r.x0) as f32 / s;

    let icon_y = y0 + (HEIGHT - ICON_SIZE) * 0.5;
    draw_mac_icon(cv, x0 + ICON_X, icon_y, ICON_SIZE, st::INK);

    let text_w = words_w(r);
    let eyebrow_style = Style { size: 10.5, line: 14.0, tracking_em: 0.06, ..st::text_style() };
    let title_style = title_style();
    // two lines only on a card that was given the room for them (`show_set`)
    let tall = (r.y1 - r.y0) as f32 / s >= offer.height() + SECOND_LINE - 0.5;
    let lines = if tall { offer.lines(f, text_w) } else { vec![offer.line(|s| f.width(sub_style(), s) <= text_w)] };
    let hand = crate::hand::words(crate::hand::Card::Mac).filter(|_| matches!(offer.tap(), Tap::Accept | Tap::Sheet));
    let (title, line) = hand.unwrap_or((offer.title.as_str(), lines[0].as_str()));

    parts::clip(cv, f, eyebrow_style, &offer.eyebrow(), x0 + WORDS_X, y0 + 11.0, text_w, st::SOFT);
    parts::clip(cv, f, title_style, title, x0 + WORDS_X, y0 + 26.0, text_w, st::INK);
    parts::clip(cv, f, sub_style(), line, x0 + WORDS_X, y0 + 46.0, text_w, st::SOFT);
    if let (None, Some(second)) = (hand, lines.get(1)) {
        parts::clip(cv, f, sub_style(), second, x0 + WORDS_X, y0 + 46.0 + SECOND_LINE, text_w, st::SOFT);
    }

    // Right-edge 40x40 pt dismiss target, or Keep
    if offer.keeps() {
        let k = dismiss_rect(r);
        cv.round_rect(k, 14.0 * s, if dismiss_pressed { st::KEY_PRESSED } else { st::KEY });
        let x = (k.x0 + k.x1) as f32 * 0.5 / s - f.width(title_style, "Keep") * 0.5;
        let y = (k.y0 + k.y1) as f32 * 0.5 / s - title_style.line * 0.5;
        f.label(cv, title_style, "Keep", x, y, st::ON_KEY);
    } else if offer.dismissible() {
        let dr = dismiss_rect(r);
        if dismiss_pressed {
            cv.round_rect(dr, 12.0 * s, DISMISS_PRESSED);
        }
        let dcx = (dr.x0 + dr.x1) as f32 * 0.5 / s;
        let dcy = (dr.y0 + dr.y1) as f32 * 0.5 / s;
        draw_cross(cv, dcx, dcy, 5.5, st::SOFT);
    }

    if let OfferState::Building(pct) | OfferState::Installing(pct) | OfferState::Verifying(pct) = offer.state {
        let bar_x = x0 + LINE_IN;
        let bar_w = (w - 2.0 * LINE_IN).max(20.0);
        let bar_y = y0 + HEIGHT_PROGRESS - LINE_UP - LINE_H;
        let track = fp::bounds(bar_x, bar_y, bar_w, LINE_H);
        cv.round_rect(track, (LINE_H * 0.5) * s, TRACK);
        let fill_w = (bar_w * (pct as f32 / 100.0)).max(LINE_H * 2.0);
        let done = fp::bounds(bar_x, bar_y, fill_w.min(bar_w), LINE_H);
        cv.round_rect(done, (LINE_H * 0.5) * s, st::INK);
    }

    cv.set_clip(clip);
}

/// Faceplate confirmation sheet for Personal OS builds (`kind=os`), for one that is being tried, and
/// for one that runs but does not reach the Mac.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SheetHit {
    /// The wide dark key.
    Primary,
    /// The other key with a word, where there is one (`second`).
    Second,
    Dismiss,
}

/// What a key of the sheet does.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Act {
    Install,
    /// The same, for one start of it.
    Try,
    /// Leave a system that does not reach the Mac.
    GoBack,
    /// The same where no system is left to go back to.
    Settings,
    /// Stay on it, and say no more of it.
    Stay,
    /// Keep the system that is being tried.
    Keep,
    /// Leave that one: the next start is the system from before.
    Restart,
    Close,
}

#[derive(Clone, Debug)]
pub struct ConfirmSheet {
    pub offer: Offer,
    pub pressed: Option<SheetHit>,
    /// The system from before is still there (`violet::previous`).
    pub can_back: bool,
}

impl ConfirmSheet {
    pub fn new(offer: Offer, can_back: bool) -> Self {
        Self { offer, pressed: None, can_back }
    }

    /// Whether the sheet is still about what the card shows now.
    pub fn stands(&self, offer: Option<&Offer>) -> bool {
        let about = |o: &Offer| (o.offer_id.clone(), o.whole, o.can_try, o.state == OfferState::Unreachable, o.keeps());
        offer.is_some_and(|o| o.tap() == Tap::Sheet && about(o) == about(&self.offer))
    }

    /// The dark key: its word, and what it does.
    fn primary(&self) -> (&'static str, Act) {
        match self.offer.state {
            OfferState::Unreachable if self.can_back => ("Go back", Act::GoBack),
            OfferState::Unreachable => ("Open Settings", Act::Settings),
            OfferState::Trying(_) => ("Keep", Act::Keep),
            _ if self.offer.can_try => ("Install", Act::Install),
            OfferState::Failed => ("Try again", Act::Install),
            _ if self.offer.whole => ("Continue", Act::Install),
            _ if self.offer.requires_restart => ("Install & Restart", Act::Install),
            _ => ("Install", Act::Install),
        }
    }

    /// The key beside it when it has a word; else a × closes the sheet.
    fn second(&self) -> Option<(&'static str, Act)> {
        match self.offer.state {
            OfferState::Unreachable => Some(("Keep", Act::Stay)),
            OfferState::Trying(_) => Some(("Go back now", Act::Restart)),
            _ if self.offer.can_try => Some(("Try it first", Act::Try)),
            _ => None,
        }
    }

    pub fn act(&self, hit: SheetHit) -> Act {
        match hit {
            SheetHit::Primary => self.primary().1,
            SheetHit::Second => self.second().map_or(Act::Close, |k| k.1),
            SheetHit::Dismiss => Act::Close,
        }
    }

    /// The line in ink, and the one under it.
    fn words(&self) -> (&'static str, String) {
        match self.offer.state {
            OfferState::Unreachable => {
                let back = if self.can_back { "Go back to the system from before, or keep this one. Your files stay." } else { "Settings can bring back official VioletOS. Your files stay." };
                return ("This build can\u{2019}t reach your Mac", back.into());
            }
            OfferState::Trying(_) => return ("You are trying this system", "The next restart goes back to the one from before. Files you change stay.".into()),
            _ => {}
        }
        let under = if self.offer.whole && self.offer.state == OfferState::Failed && !self.offer.summary.is_empty() {
            self.offer.summary.clone()
        } else if self.offer.can_try {
            "Your Mac builds it, you allow it here. A try ends when you restart again. Your files stay.".into()
        } else if self.offer.whole {
            "Your Mac builds it and sends it here. Then you allow it on this phone. Your files stay.".into()
        } else if !self.offer.summary.is_empty() {
            self.offer.summary.clone()
        } else if let Some(bv) = self.offer.base_version {
            format!("Built on VioletOS v{bv}. You can return to official VioletOS anytime in Settings.")
        } else {
            "You can return to official VioletOS anytime in Settings.".into()
        };
        ("Personal build \u{2014} not an official VioletOS release", under)
    }

    /// The line under it as set, in two at most. An error of the Mac's may be longer, or have a path
    /// wider than the sheet: it ends in "…" and the Mac's list has all of it.
    fn under(&self, f: &Typography, w: f32) -> Vec<String> {
        let mut lines = parts::wrap(f, sub_style(), &self.words().1, w);
        if lines.len() > 2 {
            lines.truncate(2);
            lines[1].push('\u{2026}');
        }
        lines.iter().map(|l| parts::one_line_text(f, sub_style(), l, w)).collect()
    }

    fn card_rect(&self) -> Rect {
        let w = fp::tokens::device::HANDSET.width - 2.0 * layout::MARGIN;
        let h = 236.0;
        let y = fp::tokens::device::HANDSET.height - h - 22.0;
        fp::bounds(layout::MARGIN, y, w, h)
    }

    pub fn install_rect(&self) -> Rect {
        let card = self.card_rect();
        let s = fp::SCALE;
        let pad = (18.0 * s).round() as i32;
        let gap = (10.0 * s).round() as i32;
        let kh = (SHEET_KEY_H * s).round() as i32;
        let y1 = card.y1 - pad;
        let y0 = y1 - kh;
        let x0 = card.x0 + pad;
        let x1 = (self.dismiss_rect().x0 - gap).max(x0 + 40);
        Rect::new(x0, y0, x1, y1)
    }

    pub fn dismiss_rect(&self) -> Rect {
        let card = self.card_rect();
        let s = fp::SCALE;
        let pad = (18.0 * s).round() as i32;
        let kh = (SHEET_KEY_H * s).round() as i32;
        let y1 = card.y1 - pad;
        let y0 = y1 - kh;
        let x1 = card.x1 - pad;
        // (a square with a ×, or half the row with a word)
        let x0 = if self.second().is_some() { (card.x0 + card.x1) / 2 + (5.0 * s).round() as i32 } else { x1 - kh };
        Rect::new(x0, y0, x1, y1)
    }

    pub fn hit(&self, x: i32, y: i32) -> Option<SheetHit> {
        if self.install_rect().contains(x, y) {
            return Some(SheetHit::Primary);
        }
        if self.dismiss_rect().contains(x, y) {
            return Some(if self.second().is_some() { SheetHit::Second } else { SheetHit::Dismiss });
        }
        if !self.card_rect().contains(x, y) {
            return Some(SheetHit::Dismiss);
        }
        None
    }

    pub fn draw(&self, cv: &mut Canvas, f: &Typography) {
        let s = fp::SCALE;
        let full = Rect::new(0, 0, W as i32, H as i32);
        // (`fill` writes the colour as it is, opaque on the screen)
        cv.round_rect_alpha(full, 0.0, SCRIM | 0xff00_0000, (SCRIM >> 24) as f32 / 255.0);

        let card = self.card_rect();
        cv.round_rect(card, 24.0 * s, FILL);
        draw_dashed_round_rect(cv, card, 24.0, BORDER_INK);

        let x0 = card.x0 as f32 / s;
        let y0 = card.y0 as f32 / s;
        let w = (card.x1 - card.x0) as f32 / s;
        let pad = 20.0;
        let content_w = (w - 2.0 * pad).max(60.0);

        draw_mac_icon(cv, x0 + pad, y0 + 18.0, 24.0, st::INK);
        let eyebrow_style = Style { size: 11.0, line: 16.0, tracking_em: 0.06, ..st::text_style() };
        parts::clip(cv, f, eyebrow_style, &self.offer.eyebrow(), x0 + pad + 32.0, y0 + 22.0, content_w - 32.0, st::SOFT);

        let title_style = Style { size: 17.0, line: 22.0, ..st::text_style() };
        parts::clip(cv, f, title_style, &self.offer.title, x0 + pad, y0 + 52.0, content_w, st::INK);

        let warn_style = Style { size: 13.0, line: 18.0, ..st::text_style() };
        let warn_lines = parts::wrap(f, warn_style, self.words().0, content_w);
        for (idx, line) in warn_lines.iter().take(2).enumerate() {
            f.label(cv, warn_style, line, x0 + pad, y0 + 80.0 + idx as f32 * warn_style.line, st::INK);
        }

        let sub_style = sub_style();
        let sub_y = y0 + 84.0 + (warn_lines.len().min(2) as f32) * warn_style.line + 4.0;
        for (idx, line) in self.under(f, content_w).iter().enumerate() {
            f.label(cv, sub_style, line, x0 + pad, sub_y + idx as f32 * sub_style.line, st::SOFT);
        }

        // Primary key
        let ir = self.install_rect();
        let install_down = self.pressed == Some(SheetHit::Primary);
        cv.round_rect(ir, 18.0 * s, if install_down { st::KEY_PRESSED } else { st::KEY });
        let label = self.primary().0;
        let btn_style = Style { size: 15.0, line: 20.0, ..st::text_style() };
        let lw = f.width(btn_style, label);
        let lx = (ir.x0 as f32 / s) + (((ir.x1 - ir.x0) as f32 / s) - lw) * 0.5;
        let ly = (ir.y0 as f32 / s) + (SHEET_KEY_H - btn_style.line) * 0.5;
        f.label(cv, btn_style, label, lx, ly, st::ON_KEY);

        // Right square × dismiss key, or the other key
        let dr = self.dismiss_rect();
        let dismiss_down = matches!(self.pressed, Some(SheetHit::Dismiss | SheetHit::Second));
        cv.round_rect(dr, 18.0 * s, if dismiss_down { st::PRESSED } else { st::TILE });
        if let Some((word, _)) = self.second() {
            let x = (dr.x0 + dr.x1) as f32 * 0.5 / s - f.width(btn_style, word) * 0.5;
            f.label(cv, btn_style, word, x, ly, st::INK);
            return;
        }
        let dcx = (dr.x0 + dr.x1) as f32 * 0.5 / s;
        let dcy = (dr.y0 + dr.y1) as f32 * 0.5 / s;
        draw_cross(cv, dcx, dcy, 7.0, st::INK);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_compact_setting_and_merges_json() {
        assert_eq!(Offer::parse_setting(""), None);
        assert_eq!(Offer::parse_setting("-"), None);
        let o = Offer::parse_setting("app|ready|0|Habit~Tracker").unwrap();
        assert_eq!(o.kind, OfferKind::App);
        assert_eq!(o.state, OfferState::Ready);
        assert_eq!(o.title, "Habit Tracker");
        assert_eq!(o.height(), HEIGHT);

        let merged = o.merge_tmp_json(r#"{"offer_id":"off-1","summary":"Built in Preview","mac_name":"Studio Mac"}"#);
        assert_eq!(merged.offer_id, "off-1");
        assert_eq!(merged.summary, "Built in Preview");
        assert_eq!(merged.eyebrow(), "FROM YOUR MAC \u{00B7} STUDIO MAC");

        let os = Offer::parse_setting("os|installing|45|Yellow~Music~Card").unwrap();
        assert_eq!(os.kind, OfferKind::Os);
        assert_eq!(os.state, OfferState::Installing(45));
        assert_eq!(os.height(), HEIGHT_PROGRESS);
    }

    #[test]
    fn homes_manifest_names_the_offers_file() {
        let tmp = include_str!("../manifest.txt").lines().find_map(|l| l.strip_prefix("tmp:")).unwrap();
        assert!(tmp.split_whitespace().any(|n| OFFER_TMP_PATH == format!("/tmp/{n}")));
    }

    #[test]
    fn room_and_dismiss_target_geometry() {
        let _ = show(None);
        assert_eq!(room(), 0.0);
        let o = Offer::parse_setting("app|ready|0|Timer").unwrap();
        assert!(show(Some(&o)));
        assert_eq!(room(), HEIGHT + layout::SEAM);
        let card = rest(40.0);
        let dr = dismiss_rect(card);
        assert!((dr.width() as f32 / fp::SCALE - DISMISS_SIZE).abs() <= 1.0);
        assert!((dr.height() as f32 / fp::SCALE - DISMISS_SIZE).abs() <= 1.0);
        let _ = show(None);
        assert_eq!(room(), 0.0);
    }

    fn offer(setting: &str, whole: bool, accepted: bool) -> Offer {
        let raw_kind = if whole { "os_full" } else { "os_overlay" };
        Offer::parse_setting(setting).unwrap().merge_tmp_json(&serde_json::json!({"offer_id": "o1", "mac_name": "Studio Mac", "raw_kind": raw_kind, "accepted": accepted}).to_string())
    }
    /// The same, of a build that can be tried, or is.
    fn tried(setting: &str) -> Offer {
        Offer { can_try: true, as_try: true, ..offer(setting, true, true) }
    }

    #[test]
    fn a_system_is_never_taken_with_one_tap() {
        assert_eq!(offer("app|ready|0|Timer", false, false).tap(), Tap::Accept);
        for state in ["building", "ready", "failed"] {
            for whole in [false, true] {
                assert_eq!(offer(&format!("os|{state}|0|My~system"), whole, false).tap(), Tap::Sheet, "{state}");
            }
        }
        assert_eq!(offer("os|building|40|My~system", true, true).tap(), Tap::Nothing);
        for state in ["approving", "installing", "verifying", "rolled_back"] {
            assert_eq!(offer(&format!("os|{state}|40|My~system"), true, true).tap(), Tap::Nothing, "{state}");
        }
        assert_eq!(offer("os|restart_ready|100|My~system", true, true).tap(), Tap::Restart);
        assert_eq!(offer("os|unreachable|0|My~system", true, true).tap(), Tap::Sheet);
    }

    #[test]
    fn the_card_says_where_a_whole_system_is() {
        let asked = offer("os|ready|0|My~system", true, false).accept(false);
        assert_eq!((asked.state, asked.subtitle().as_str()), (OfferState::Building(0), "Your Mac is building it"));
        assert_eq!(offer("os|ready|0|My~system", false, false).accept(false).state, OfferState::Installing(0));
        for (setting, words, height, slot, dismissible) in [
            ("os|approving|0|My~system", "Waiting for you to allow it", HEIGHT, true, true),
            ("os|installing|40|My~system", "Installing\u{2026} 40%", HEIGHT_PROGRESS, true, true),
            ("os|verifying|90|My~system", "Checking\u{2026} 90%", HEIGHT_PROGRESS, true, true),
            ("os|restart_ready|100|My~system", "Installed \u{00B7} Tap to restart", HEIGHT, true, false),
            ("os|rolled_back|0|My~system", "It didn\u{2019}t start, so nothing changed", HEIGHT, false, true),
            ("os|unreachable|0|My~system", "Your build can\u{2019}t reach your Mac", HEIGHT, false, true),
        ] {
            let o = offer(setting, true, true);
            assert_eq!((o.subtitle().as_str(), o.height(), o.holds_the_slot(), o.dismissible()), (words, height, slot, dismissible));
        }
        assert!(!offer("os|installing|40|My~system", false, true).holds_the_slot(), "apps over this system use no slot");
        let mut tried = offer("os|verifying|99|My~system", true, true);
        tried.summary = "Making sure it runs well".into();
        assert_eq!((tried.subtitle().as_str(), tried.dismissible()), ("Making sure it runs well", false));
    }

    #[test]
    fn a_card_that_waits_says_to_tap_it() {
        let f = Typography::load();
        let fits = |s: &str| f.width(sub_style(), s) <= words_w(rest(0.0));
        let system = || offer("os|ready|0|My~system", true, false);
        for (mut o, tap) in [
            (Offer { can_try: true, ..system() }, "Tap to try or install"),
            (system(), "Tap to install"),
            (offer("os|ready|0|My~system", false, false), "Tap to install"),
            (offer("app|ready|0|Timer", false, false), "Tap to add"),
        ] {
            for (said, line) in [
                ("", None),
                ("Blue", Some(format!("Blue \u{00B7} {tap}"))),
                ("Settings with another search text and a longer story", Some(format!("Ready \u{00B7} {tap}"))),
            ] {
                o.summary = said.into();
                let shown = o.line(fits);
                assert!(fits(&shown) && shown.contains("Tap to "), "{shown}");
                assert!(line.is_none_or(|l| l == shown), "{shown}");
            }
        }
    }

    /// An install the link dropped under (the Agent's `LINK_LOST`): the card says why in full, on two
    /// lines, and is that much taller. An app's card has no sheet to say more.
    #[test]
    fn a_lost_connection_is_read_whole_on_the_card() {
        struct Reset;
        impl Drop for Reset {
            fn drop(&mut self) {
                let _ = show(None);
            }
        }
        let _reset = Reset;
        let f = Typography::load();
        let agent = include_str!("../../agent/src/main.rs");
        let why = agent.split("const LINK_LOST: &str = \"").nth(1).and_then(|s| s.split('"').next()).unwrap();
        assert_eq!(why, "The connection was lost before it finished");
        assert_eq!(agent.matches("stop_transfers(LINK_LOST)").count(), 2, "both ways the link drops say it");
        assert!(!agent.contains("Your Mac went away"), "the phone's own Wi-Fi may be what dropped");

        let w = words_w(rest(0.0));
        let fits = |s: &str| f.width(sub_style(), s) <= w;
        for setting in ["app|failed|0|Timer", "os|failed|0|My~system"] {
            let mut o = offer(setting, false, false);
            o.summary = why.into();
            assert!(!fits(&o.subtitle()) && !fits(why), "one line cannot hold it");
            let lines = o.lines(&f, w);
            assert_eq!(lines, ["Failed \u{00B7} The connection was lost", "before it finished"], "{setting}");
            assert!(lines.iter().all(|l| fits(l) && parts::one_line_text(&f, sub_style(), l, w) == *l), "no line is cut");
            assert_eq!(o.height_set(&f, w), HEIGHT + SECOND_LINE);
            // Home holds the room for both lines, and gives it back when the card goes
            assert!(show_set(Some(&o), &f));
            assert_eq!((room(), rest(0.0).height() as f32 / fp::SCALE), (HEIGHT + SECOND_LINE + layout::SEAM, HEIGHT + SECOND_LINE));
            assert!(show_set(None, &f) && room() == 0.0);
            // on one line (a card not given the room) nothing is cut either: it says what a tap does
            let one = o.line(fits);
            assert!(fits(&one) && one.starts_with("Failed \u{00B7} Tap to "), "{one}");
        }
        // what fits one line stays on one, and the card stays its usual height
        let mut short = offer("app|failed|0|Timer", false, false);
        for (why, line) in [("The build was not allowed", "Failed \u{00B7} The build was not allowed"), ("", "Couldn\u{2019}t install \u{00B7} Tap to retry")] {
            short.summary = why.into();
            assert_eq!((short.lines(&f, w), short.height_set(&f, w)), (vec![line.to_string()], HEIGHT));
        }
        // a reason that two lines cannot hold either: an app's card says what a tap does, and is not taller
        short.summary = "The system is too big for your phone: 99.0 MB, and there is room for 95.0 MB, so nothing was installed here".into();
        assert_eq!((short.lines(&f, w), short.height_set(&f, w)), (vec!["Failed \u{00B7} Tap to try again".to_string()], HEIGHT));
        // only a failure wraps
        let mut ready = offer("app|ready|0|Timer", false, false);
        ready.summary = "Settings with another search text and a longer story".into();
        assert_eq!(ready.height_set(&f, w), HEIGHT);
    }

    #[test]
    fn every_failure_fits_the_card_and_the_sheet() {
        let f = Typography::load();
        let fits = |s: &str| f.width(sub_style(), s) <= words_w(rest(0.0));
        let mut o = offer("os|failed|0|My~system", true, true);
        let sheet = ConfirmSheet::new(o.clone(), false);
        let room = sheet.card_rect().width() as f32 / fp::SCALE - 40.0;
        let set = |o: &Offer| ConfirmSheet::new(o.clone(), false).under(&f, room);
        // every sentence of the Agent's os_install.rs but the one only the Mac is told
        let agent = include_str!("../../agent/src/os_install.rs").split("mod tests").next().unwrap();
        let code = agent.lines().filter(|l| !l.trim_start().starts_with("//") && !l.contains("rolled_back"));
        let said: Vec<&str> = code.flat_map(|l| l.split('"').skip(1).step_by(2)).filter(|s| s.starts_with(char::is_uppercase) && s.contains(' ')).collect();
        assert!(said.len() > 20 && said.contains(&"The build was not allowed"));
        for s in said {
            o.summary = s.replace("{e}", "No space left on device");
            let line = o.line(fits);
            assert!(fits(&line) && !line.contains("Tap to see why"), "{s}: {line}");
            assert_eq!(set(&o).join(" "), o.summary, "the sheet has all of it");
        }
        for (why, line) in [
            ("The build was not allowed", "Failed \u{00B7} The build was not allowed"),
            ("It is not the build your Mac signed", "It is not the build your Mac signed"),
            ("Restart the phone first. Another build waits to start", "Failed \u{00B7} Restart the phone first"),
            ("The system is too big for your phone: 99.0 MB, and there is room for 95.0 MB.", "Failed \u{00B7} Tap to see why"),
        ] {
            o.summary = why.into();
            assert_eq!(o.line(fits), line);
        }
        // the Mac's may be longer (tools/owner_os.py)
        let path = "/Volumes/Someone/Library/Developer/VioletOS/build/moto-fogona/touch/firmware.bin";
        for why in [
            format!("The build failed. {} (All of it: {path})", "error: linking with ld.lld failed: exit status: 1 ".repeat(18)),
            format!("{path} is missing: the phone would not feel touches. See targets/moto-g-play-2024/README.md"),
        ] {
            o.summary = why;
            let lines = set(&o);
            assert!(lines.len() == 2 && lines.iter().all(|l| f.width(sub_style(), l) <= room) && lines[1].ends_with('\u{2026}'), "{lines:?}");
        }
    }

    #[test]
    fn the_sheet_has_its_keys_and_goes_with_its_card() {
        let middle = |r: Rect| ((r.x0 + r.x1) / 2, (r.y0 + r.y1) / 2);
        let ready = offer("os|ready|0|My~system", true, false);
        let sheet = ConfirmSheet::new(ready.clone(), false);
        let hit = |s: &ConfirmSheet, r: Rect| s.hit(middle(r).0, middle(r).1);
        let does = |s: &ConfirmSheet, r: Rect| s.act(hit(s, r).unwrap());
        assert_eq!((sheet.primary().0, does(&sheet, sheet.install_rect()), does(&sheet, sheet.dismiss_rect())), ("Continue", Act::Install, Act::Close));
        assert!(sheet.stands(Some(&ready)) && sheet.stands(Some(&offer("os|building|3|My~system", true, false))));
        assert!(!sheet.stands(None) && !sheet.stands(Some(&offer("os|approving|0|My~system", true, true))));
        let lost = offer("os|unreachable|0|My~system", true, true);
        let sheet = ConfirmSheet::new(lost.clone(), true);
        assert_eq!((sheet.primary().0, does(&sheet, sheet.dismiss_rect()), sheet.hit(5, 5)), ("Go back", Act::Stay, Some(SheetHit::Dismiss)));
        assert!(sheet.install_rect().x1 < sheet.dismiss_rect().x0 && sheet.stands(Some(&lost)) && !sheet.stands(Some(&ready)));
        assert_eq!(ConfirmSheet::new(lost, false).primary().0, "Open Settings");

        // one that can be tried: installing for good is the dark key, and closing is a touch beside it
        let mut choice = tried("os|ready|0|My~system");
        for state in [OfferState::Ready, OfferState::Failed, OfferState::Building(3)] {
            (choice.state, choice.accepted) = (state, false);
            let sheet = ConfirmSheet::new(choice.clone(), false);
            assert_eq!((sheet.primary(), sheet.second(), sheet.hit(5, 5)), (("Install", Act::Install), Some(("Try it first", Act::Try)), Some(SheetHit::Dismiss)));
            assert_eq!((does(&sheet, sheet.install_rect()), does(&sheet, sheet.dismiss_rect())), (Act::Install, Act::Try));
            assert!(!sheet.stands(Some(&ready)), "this one cannot be tried");
        }
        let runs = tried("os|trying|100|My~system");
        let sheet = ConfirmSheet::new(runs.clone(), false);
        assert_eq!((sheet.primary(), sheet.second()), (("Keep", Act::Keep), Some(("Go back now", Act::Restart))));
        assert!(sheet.stands(Some(&runs)) && !sheet.stands(Some(&tried("os|trying|0|My~system"))) && !sheet.stands(Some(&choice)));
    }

    #[test]
    fn a_system_being_tried_has_its_keep_on_the_card() {
        let f = Typography::load();
        let card = |setting: &str| {
            let o = tried(setting);
            show(Some(&o));
            let r = rest(40.0);
            let line = o.line(|s| f.width(sub_style(), s) <= words_w(r));
            assert!(f.width(sub_style(), &line) <= words_w(r), "{line}");
            assert_eq!(line, o.subtitle(), "whole");
            // and so does what it says when a computer tapped it (hand.rs)
            let (title, under) = violet::A_HAND_LINES;
            assert!(f.width(title_style(), title) <= words_w(r) && f.width(sub_style(), under) <= words_w(r), "{setting}");
            (line, o.tap(), o.dismissible(), o.keeps(), o.holds_the_slot(), dismiss_rect(r).width() as f32 / fp::SCALE)
        };
        assert_eq!(card("os|restart_ready|100|My~system"), ("Ready to try \u{00B7} Tap to restart".into(), Tap::Restart, false, false, true, DISMISS_SIZE));
        assert_eq!(card("os|trying|0|My~system"), ("Making sure it runs well".into(), Tap::Nothing, false, false, true, DISMISS_SIZE));
        assert_eq!(card("os|trying|100|My~system"), ("Trying it. Restart to go back".into(), Tap::Sheet, false, true, true, KEEP_W));
        assert_eq!(card("os|went_back|0|My~system"), ("Back on the system from before".into(), Tap::Nothing, true, false, false, DISMISS_SIZE));
        assert_eq!(card("os|rolled_back|0|My~system"), ("It stopped early and went back".into(), Tap::Nothing, true, false, false, DISMISS_SIZE));
        let _ = show(None);
        // and the sheets say all of it, in the lines they have
        for setting in ["os|ready|0|My~system", "os|trying|100|My~system"] {
            let sheet = ConfirmSheet::new(tried(setting), false);
            let room = sheet.card_rect().width() as f32 / fp::SCALE - 40.0;
            assert_eq!(sheet.under(&f, room).join(" "), sheet.words().1);
        }
        assert!(!offer("os|ready|0|My~system", true, false).merge_tmp_json(r#"{"raw_kind":"os_overlay","can_try":true}"#).can_try, "only a whole system");
    }

    /// An app or overlay the phone pulls says what it waits for while it installs; one a Mac
    /// pushed keeps its percent, as its summary is what the item is.
    #[test]
    fn a_pulled_item_that_waits_says_what_for() {
        let f = Typography::load();
        let card = |pull: bool, summary: &str| {
            let mut v = serde_json::json!({"offer_id": "o1", "mac_name": "Studio Mac", "raw_kind": "os_overlay", "accepted": true, "summary": summary});
            if pull {
                v["pull"] = serde_json::json!({"phase": "accepted"});
            }
            let o = Offer::parse_setting("os|installing|40|Miniatures").unwrap().merge_tmp_json(&v.to_string());
            show(Some(&o));
            let r = rest(40.0);
            let line = o.subtitle();
            assert!(f.width(sub_style(), &line) <= words_w(r), "{line}");
            line
        };
        // (the Agent's pull.rs `WAITING` and `UNLOCK`)
        for waits in ["Waiting for the connection\u{2026}", "Unlock to approve your Mac"] {
            assert_eq!(card(true, waits), waits);
        }
        assert_eq!(card(true, ""), "Installing\u{2026} 40%");
        assert_eq!(card(false, "Little figures on the lock screen"), "Installing\u{2026} 40%");
        let _ = show(None);
    }

    /// (17 Dec, a Moto G Play 2024 on 21: "pd" was on Home, and its card stood at "Installing… 89%"
    /// under "FROM YOUR MAC" with no Mac's name for over 80 s.) That card is the setting read without
    /// its file: the Agent had ended the offer and removed the file, and the setting still named it.
    #[test]
    fn a_card_whose_file_the_agent_removed_is_gone() {
        let file = serde_json::json!({"offer_id": "o1", "mac_name": "Big\u{2019}s Mac Studio", "raw_kind": "app", "accepted": true, "pull": {"phase": "downloading"}}).to_string();
        let gone = || Err(std::io::Error::from(std::io::ErrorKind::NotFound));
        let on = Offer::joined("app|installing|89|pd", Ok(file.clone())).unwrap();
        assert_eq!((on.eyebrow(), on.subtitle()), ("FROM YOUR MAC \u{00B7} BIG\u{2019}S MAC STUDIO".into(), "Installing\u{2026} 89%".into()));
        assert_eq!(Offer::joined("app|installing|89|pd", gone()), None, "ended: no card with half of what it says");
        for setting in ["app|ready|0|pd", "app|failed|0|pd", "os|installing|40|My~system", "os|restart_ready|100|My~system"] {
            assert_eq!(Offer::joined(setting, gone()), None, "{setting}");
        }
        // no offer is none, whatever is left of a file
        assert_eq!((Offer::joined("-", Ok(file.clone())), Offer::joined("", gone())), (None, None));
        // a file that is there and cannot be read (the Agent is writing it) leaves the card: it does not blink
        let busy = Offer::joined("app|installing|89|pd", Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied)));
        assert_eq!(busy.map(|o| o.subtitle()), Some("Installing\u{2026} 89%".into()));
        assert_eq!(Offer::joined("app|installing|89|pd", Ok(String::new())).map(|o| o.title), Some("pd".into()));
        // the Agent takes the setting down before the file, so that this is the only order Home can see
        let agent = include_str!("../../agent/src/main.rs");
        let clear = agent.split("fn clear_staged_offer").nth(1).unwrap();
        let (set, files) = (clear.find("set {OFFER_KEY} -").unwrap(), clear.find("StagedOffer::clear_files()").unwrap());
        assert!(set < files, "the setting first");
    }

    /// (17 Dec: with the Mac closed, a tap on a failed card showed "Installing…" and an empty bar
    /// for over two minutes.) A pushed item the owner asked for while no Mac heard it says what it
    /// waits for, in the words of a pulled one.
    #[test]
    fn a_pushed_item_nobody_heard_the_yes_for_says_it_waits() {
        let f = Typography::load();
        let pull = include_str!("../../agent/src/pull.rs");
        let waiting = pull.split("pub const WAITING: &str = \"").nth(1).and_then(|s| s.split('"').next()).unwrap();
        // (true whichever side is away: the phone's own Wi-Fi may be what is off)
        assert_eq!(waiting, "Waiting for the connection\u{2026}");
        assert!(!pull.split("mod tests").next().unwrap().contains("Waiting for your Mac"));
        let card = |waits: bool, state: &str| {
            let v = serde_json::json!({"offer_id": "o1", "mac_name": "Studio Mac", "raw_kind": "app", "accepted": true, "summary": waiting, "waits": waits});
            Offer::parse_setting(&format!("app|{state}|0|Timer")).unwrap().merge_tmp_json(&v.to_string())
        };
        let o = card(true, "installing");
        assert_eq!((o.subtitle(), o.height(), o.tap(), o.dismissible()), (waiting.to_string(), HEIGHT_PROGRESS, Tap::Nothing, true));
        show(Some(&o));
        assert!(f.width(sub_style(), &o.subtitle()) <= words_w(rest(0.0)), "it fits the card");
        let _ = show(None);
        // one the Mac has heard is installing, as before
        assert_eq!(card(false, "installing").subtitle(), "Installing\u{2026}");
    }

    /// (17 Dec: the card said "No space left on device (os error 28)".) The Agent's words for a
    /// phone out of room are read whole on an app's card, which has no sheet, and have no number.
    #[test]
    fn out_of_room_is_said_in_plain_words_and_read_whole() {
        let f = Typography::load();
        let pull = include_str!("../../agent/src/pull.rs");
        let why = pull.split("pub const OUT_OF_ROOM: &str = \"").nth(1).and_then(|s| s.split('"').next()).unwrap();
        assert_eq!(why, "Your phone is out of room. Remove an app, then try again.");
        let w = words_w(rest(0.0));
        let fits = |s: &str| f.width(sub_style(), s) <= w;
        let mut o = offer("app|failed|0|Timer", false, false);
        o.summary = why.into();
        let lines = o.lines(&f, w);
        assert_eq!(lines, ["Failed \u{00B7} Your phone is out of room.", "Remove an app, then try again."]);
        assert!(lines.iter().all(|l| fits(l)) && !lines.concat().contains("os error"));
        assert_eq!(o.height_set(&f, w), HEIGHT + SECOND_LINE);
        assert_eq!(o.tap(), Tap::Accept, "a tap tries again");
        // a system's card has a sheet for the rest: its first sentence on one line, as before
        let mut os = offer("os|failed|0|My~system", true, true);
        os.summary = "Restart the phone first. Another build waits to start".into();
        assert_eq!((os.lines(&f, w), os.height_set(&f, w)), (vec!["Failed \u{00B7} Restart the phone first".to_string()], HEIGHT));
    }

    #[test]
    fn the_official_update_says_what_it_waits_for() {
        let f = Typography::load();
        let says = |setting: &str| {
            let waits = tried(setting).update_waits();
            assert!(crate::update_card::waiting_fits(&f, waits.unwrap_or_default()), "{setting}");
            waits
        };
        assert_eq!(says("os|trying|0|My~system"), Some("Keep your build or restart first"));
        assert_eq!(says("os|trying|100|My~system"), Some("Keep your build or restart first"));
        assert_eq!(says("os|restart_ready|100|My~system"), Some("Restart into your build first"));
        assert_eq!(says("os|installing|40|My~system"), Some("Your Mac\u{2019}s build goes first"));
        assert_eq!((says("os|ready|0|My~system"), says("os|went_back|0|My~system")), (None, None));
    }

    /// `HOME_OFFER_PREVIEW=dir`: every card and sheet, as dir/offer-N.rgba.
    #[test]
    #[ignore]
    fn preview() {
        let Ok(dir) = std::env::var("HOME_OFFER_PREVIEW") else { return };
        let f = Typography::load();
        for (i, (setting, why)) in [("ready|0", ""), ("building|45", "Compiling the kernel"), ("approving|0", "Unlock your phone to allow it"), ("installing|40", ""), ("verifying|99", "Making sure it runs well"), ("restart_ready|100", ""), ("failed|0", "The build was not allowed"), ("failed|0", "The build failed. error: linking with ld.lld failed: exit status: 1, and the rest of a long report (All of it: /Volumes/Someone/Library/build.log)"), ("rolled_back|0", ""), ("unreachable|0", ""), ("ready|0", ""), ("restart_ready|100", ""), ("trying|0", ""), ("trying|100", ""), ("trying|100", ""), ("went_back|0", ""), ("rolled_back|0", "")].into_iter().enumerate() {
            let mut o = offer(&format!("os|{setting}|My~blue~VioletOS"), true, true);
            o.summary = why.into();
            (o.can_try, o.as_try) = (i >= 10, i >= 10);
            let mut cv = Canvas::new(W, H);
            let all = cv.bounds();
            cv.fill(all, 0xFFEF_EFEF);
            let _ = show(Some(&o));
            let r = rest(80.0);
            draw(&mut cv, &f, &o, r, all, false, false);
            if matches!(i, 0 | 6 | 7 | 9 | 10 | 14) {
                ConfirmSheet::new(o, true).draw(&mut cv, &f);
            }
            let raw: Vec<u8> = cv.px.iter().flat_map(|p| [(p >> 16) as u8, (p >> 8) as u8, *p as u8, 255]).collect();
            std::fs::write(format!("{dir}/offer-{i}.rgba"), raw).unwrap();
        }
        let _ = show(None);
    }
}
