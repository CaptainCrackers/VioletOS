//! Personal "From your Mac" card on Home and its confirmation sheet for personal OS builds.
//!
//! Visually distinct from Official VioletOS updates (`update_card.rs`):
//! - White `#FFFFFF` surface with a 1.5 pt dashed border
//! - Laptop / Mac icon (never the official boiling squiggle)
//! - `"FROM YOUR MAC"` eyebrow provenance
//! - Right-edge `40x40 pt` `×` dismiss target
//!
//! Cooperates with `update_card.rs` and `build.rs` in `bento.rs`'s top stack so the Official
//! `update_card` is never hidden.
use std::cell::Cell;

use violet::faceplate::{self as fp, parts, studio as st, tokens::layout, Style, Typography};
use violet::{Canvas, Color, Rect, H, W};

/// Compact card height (logical pt) when ready/failed vs while showing the 3 pt progress bar.
pub const HEIGHT: f32 = 76.0;
pub const HEIGHT_PROGRESS: f32 = 86.0;
const RADIUS: f32 = st::ROW_RADIUS;
const BORDER_W: f32 = 1.5;
const ICON_X: f32 = 18.0;
const ICON_SIZE: f32 = 28.0;
const WORDS_X: f32 = 58.0;
const DISMISS_SIZE: f32 = 40.0;
const DISMISS_RIGHT_PAD: f32 = 8.0;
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
}

impl Offer {
    pub fn height(&self) -> f32 {
        match self.state {
            OfferState::Building(_) | OfferState::Installing(_) => HEIGHT_PROGRESS,
            OfferState::Ready | OfferState::Failed => HEIGHT,
        }
    }

    pub fn is_installing(&self) -> bool {
        matches!(self.state, OfferState::Installing(_))
    }

    pub fn is_building(&self) -> bool {
        matches!(self.state, OfferState::Building(_))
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
        self
    }

    /// Read the active offer from `agent.offer` + `/tmp/.agent-offer.json`.
    pub fn read() -> Option<Self> {
        let raw = violet::sys("get agent.offer");
        let parsed = Self::parse_setting(&raw)?;
        if let Ok(json) = std::fs::read_to_string(OFFER_TMP_PATH) {
            Some(parsed.merge_tmp_json(&json))
        } else {
            Some(parsed)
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
            OfferState::Building(pct) => {
                if !self.summary.is_empty() && self.summary.contains("when ready") {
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
                if pct > 0 {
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
}

thread_local! {
    /// Height currently reserved by the personal Mac offer card above Home's tiles (`0.0` when hidden).
    static RESERVED: Cell<f32> = const { Cell::new(0.0) };
}

pub fn shown() -> bool {
    RESERVED.with(Cell::get) > 0.0
}

pub fn show(offer: Option<&Offer>) -> bool {
    let next = offer.map_or(0.0, Offer::height);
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

/// Right-edge `40x40 pt` dismiss (`×`) target inside the card `r`.
pub fn dismiss_rect(r: Rect) -> Rect {
    let s = fp::SCALE;
    let side = (DISMISS_SIZE * s).round() as i32;
    let right_pad = (DISMISS_RIGHT_PAD * s).round() as i32;
    let x1 = (r.x1 - right_pad).max(r.x0);
    let x0 = (x1 - side).max(r.x0);
    let body_h = (HEIGHT * s).round() as i32;
    let y0 = r.y0 + ((body_h - side) / 2).max(0);
    Rect::new(x0, y0, x0 + side, y0 + side)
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

    let right_reserve = DISMISS_SIZE + DISMISS_RIGHT_PAD + 4.0;
    let text_w = (w - WORDS_X - right_reserve).max(40.0);
    let eyebrow_style = Style { size: 10.5, line: 14.0, tracking_em: 0.06, ..st::text_style() };
    let title_style = Style { size: 14.0, line: 19.0, ..st::text_style() };
    let sub_style = Style { size: 13.0, line: 18.0, ..st::text_style() };

    parts::clip(cv, f, eyebrow_style, &offer.eyebrow(), x0 + WORDS_X, y0 + 11.0, text_w, st::SOFT);
    parts::clip(cv, f, title_style, &offer.title, x0 + WORDS_X, y0 + 26.0, text_w, st::INK);
    parts::clip(cv, f, sub_style, &offer.subtitle(), x0 + WORDS_X, y0 + 46.0, text_w, st::SOFT);

    // Right-edge 40x40 pt dismiss target
    let dr = dismiss_rect(r);
    if dismiss_pressed {
        cv.round_rect(dr, 12.0 * s, DISMISS_PRESSED);
    }
    let dcx = (dr.x0 + dr.x1) as f32 * 0.5 / s;
    let dcy = (dr.y0 + dr.y1) as f32 * 0.5 / s;
    draw_cross(cv, dcx, dcy, 5.5, st::SOFT);

    if let OfferState::Building(pct) | OfferState::Installing(pct) = offer.state {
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

/// Faceplate confirmation sheet for Personal OS builds (`kind=os`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SheetHit {
    Install,
    Dismiss,
}

#[derive(Clone, Debug)]
pub struct ConfirmSheet {
    pub offer: Offer,
    pub pressed: Option<SheetHit>,
}

impl ConfirmSheet {
    pub fn new(offer: Offer) -> Self {
        Self { offer, pressed: None }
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
        let dismiss_w = kh;
        let x0 = card.x0 + pad;
        let x1 = (card.x1 - pad - dismiss_w - gap).max(x0 + 40);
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
        let x0 = x1 - kh;
        Rect::new(x0, y0, x1, y1)
    }

    pub fn hit(&self, x: i32, y: i32) -> Option<SheetHit> {
        if self.install_rect().contains(x, y) {
            return Some(SheetHit::Install);
        }
        if self.dismiss_rect().contains(x, y) {
            return Some(SheetHit::Dismiss);
        }
        if !self.card_rect().contains(x, y) {
            return Some(SheetHit::Dismiss);
        }
        None
    }

    pub fn draw(&self, cv: &mut Canvas, f: &Typography) {
        let s = fp::SCALE;
        let full = Rect::new(0, 0, W as i32, H as i32);
        cv.fill(full, SCRIM);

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
        let warn = "Personal build \u{2014} not an official VioletOS release";
        let warn_lines = parts::wrap(f, warn_style, warn, content_w);
        for (idx, line) in warn_lines.iter().take(2).enumerate() {
            f.label(cv, warn_style, line, x0 + pad, y0 + 80.0 + idx as f32 * warn_style.line, st::INK);
        }

        let summary = if !self.offer.summary.is_empty() {
            self.offer.summary.clone()
        } else if let Some(bv) = self.offer.base_version {
            format!("Built on VioletOS v{bv}. You can return to official VioletOS anytime in Settings.")
        } else {
            "You can return to official VioletOS anytime in Settings.".into()
        };
        let sub_style = Style { size: 13.0, line: 18.0, ..st::text_style() };
        let sub_lines = parts::wrap(f, sub_style, &summary, content_w);
        let sub_y = y0 + 84.0 + (warn_lines.len().min(2) as f32) * warn_style.line + 4.0;
        for (idx, line) in sub_lines.iter().take(2).enumerate() {
            f.label(cv, sub_style, line, x0 + pad, sub_y + idx as f32 * sub_style.line, st::SOFT);
        }

        // Primary Install / Install & Restart key
        let ir = self.install_rect();
        let install_down = self.pressed == Some(SheetHit::Install);
        cv.round_rect(ir, 18.0 * s, if install_down { st::KEY_PRESSED } else { st::KEY });
        let label = if self.offer.requires_restart { "Install & Restart" } else { "Install" };
        let btn_style = Style { size: 15.0, line: 20.0, ..st::text_style() };
        let lw = f.width(btn_style, label);
        let lx = (ir.x0 as f32 / s) + (((ir.x1 - ir.x0) as f32 / s) - lw) * 0.5;
        let ly = (ir.y0 as f32 / s) + (SHEET_KEY_H - btn_style.line) * 0.5;
        f.label(cv, btn_style, label, lx, ly, st::ON_KEY);

        // Right square × dismiss key
        let dr = self.dismiss_rect();
        let dismiss_down = self.pressed == Some(SheetHit::Dismiss);
        cv.round_rect(dr, 18.0 * s, if dismiss_down { st::PRESSED } else { st::TILE });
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
}
