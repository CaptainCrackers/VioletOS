//! One-time "What's new" screen shown in Home on first start after an OTA update.
//! (Home also opens it when the setting `ui.whatsnew` is "open", see `consume_reopen_request`;
//! nothing on the phone sets that yet, so today it is seen once.)
//!
//! Layout (Studio, 360 × 800 logical points):
//! - Plain white page (`GROUND`), black ink (`INK`), second lines at 56% (`SOFT`).
//! - "What's new": left 32, top 60, Inter Light 34/40, tracking -0.02em.
//! - Boiling squiggly update mark at right of title: 36 × 36, right 30, top 62
//!   (reuses `update_card::draw_squiggly_icon`).
//! - "VioletOS {version} · {date}": left 32, top 106, `SOFT`.
//! - Up to 6 features starting at top 168, 32 in from both sides:
//!   title 17/22 in ink, 4 under it one sentence 14/20 in `SOFT` (Studio's sizes whatever look
//!   is worn, `TITLE_STYLE` and `TEXT_STYLE`: the rows are set for them),
//!   48 × 48 Studio marker picture on the right (`pixels-96.bin`), 20 from text.
//!   Up to 4 features: 34 apart, the sentence in up to 3 lines (as when 3 was the most), so
//!   a row is 86 high at most (22 + 4 + 3 × 20) and four end at 168 + 4 × 86 + 3 × 34 = 614.
//!   5 and 6: the sentence in up to 2 lines, a row 66 high at most; 5 stay 34 apart and end
//!   at 634, 6 are 26 apart and end at 168 + 6 × 66 + 5 × 26 = 694, 31 over the foot key's
//!   top at 725 (34 apart they would end at 734, under it). A longer sentence is cut with an
//!   ellipsis. No scrolling: a seventh feature is not shown.
//! - Foot: one black key 336 × 63, 12 from sides and bottom, "Go to Home".
//! - Motion: arrives in 380 ms, dismisses downward in 320 ms, cubic-bezier(.16, 1, .3, 1).
//!   Swipe up from the foot also dismisses. Respects `reduce` motion.
use std::path::Path;
use std::time::Instant;

use serde::{Deserialize, Serialize};
use violet::faceplate::{self as fp, look::STUDIO_TYPE, marks, parts, studio as st, Style, Typography};
use violet::{Canvas, Rect};

pub const NOTES_PATH: &str = "/etc/whats-new.json";
pub const SEEN_PATH: &str = "/data/home.whatsnew";

const W: f32 = 360.0;
const H: f32 = 800.0;
const PAD_X: f32 = 32.0;
const TITLE_Y: f32 = 60.0;
const SUB_Y: f32 = 106.0;
const MARK_TOP_SIZE: f32 = 36.0;
const MARK_TOP_X: f32 = W - 30.0 - MARK_TOP_SIZE;
const MARK_TOP_Y: f32 = 62.0;

const LIST_TOP: f32 = 168.0;
const ITEM_GAP: f32 = 34.0;
/// Between six features, which would not fit over the foot key 34 apart.
const ITEM_GAP_SIX: f32 = 26.0;
const ITEM_TITLE_H: f32 = 22.0;
const ITEM_LINE_TOP: f32 = 26.0;
const ITEM_LINE_H: f32 = 20.0;
const ITEM_MARK_SIDE: f32 = 48.0;
const ITEM_MARK_GAP: f32 = 20.0;
const ITEM_MARK_X: f32 = W - PAD_X - ITEM_MARK_SIDE;
const ITEM_TEXT_W: f32 = ITEM_MARK_X - ITEM_MARK_GAP - PAD_X;
const MAX_ITEMS: usize = 6;
/// Up to this many features have room for a sentence in three lines; more have two.
const ROOMY_ITEMS: usize = 4;
/// A feature's title (17/22) and its sentence (14/20). These are Studio's sizes and not the worn
/// look's: the rows below are measured for them, so with another look's larger type (20/24 and
/// 15/20, or 24/28 and 17/24) two lines would hold less and a title would stand on its sentence.
const TITLE_STYLE: Style = STUDIO_TYPE.title;
const TEXT_STYLE: Style = STUDIO_TYPE.body;

const ARRIVE_MS: f64 = 380.0;
const DISMISS_MS: f64 = 320.0;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Feature {
    pub title: String,
    pub line: String,
    pub mark: String,
    #[serde(default)]
    pub phones: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReleaseNotes {
    pub version: String,
    pub date: String,
    pub features: Vec<Feature>,
}

impl ReleaseNotes {
    pub fn version_num(&self) -> Option<u32> {
        self.version.trim().parse::<u32>().ok()
    }

    /// Filter features for `board` (`"fogona"` / `"play"`, `"moto"` / `"pure"`,
    /// or `"qemu"` treated as matching `"both"` / `"play"`), capped at 6 items: the first six
    /// that are for this phone, in the file's order.
    pub fn for_board(&self, board: &str) -> Vec<Feature> {
        self.all_for_board(board).take(MAX_ITEMS).cloned().collect()
    }

    /// Every feature for `board`, however many.
    fn all_for_board<'a>(&'a self, board: &str) -> impl Iterator<Item = &'a Feature> {
        let want = match board.trim().to_ascii_lowercase().as_str() {
            "moto" | "pure" | "moto-g-pure" => "pure",
            _ => "play",
        };
        self.features.iter().filter(move |f| match f.phones.as_deref().map(str::trim) {
            None | Some("") | Some("both") | Some("all") => true,
            Some("play") | Some("fogona") => want == "play",
            Some("pure") | Some("moto") => want == "pure",
            Some(_) => false,
        })
    }
}

pub fn load_notes_from(path: &Path, board: &str) -> Option<ReleaseNotes> {
    let raw = std::fs::read_to_string(path).ok()?;
    let mut notes: ReleaseNotes = serde_json::from_str(&raw).ok()?;
    let filtered = notes.for_board(board);
    if filtered.is_empty() {
        return None;
    }
    notes.features = filtered;
    Some(notes)
}

/// The board to filter the notes for, from the system's answer to `device`. The runtime says
/// "Violet phone" on both handsets (and "QEMU"), so on a phone this is always "play": a handset's
/// image carries the notes already filtered for its board and without `phones`
/// (tools/whats_new_shared.py `pack_for_board`, from the board's build), and every feature in
/// them is shown. Only a file packed whole (QEMU) is filtered here.
pub fn board_of(device: &str) -> &'static str {
    if device.to_ascii_lowercase().contains("pure") {
        "pure"
    } else {
        "play"
    }
}

pub fn detect_board() -> &'static str {
    board_of(&violet::sys("device"))
}

pub fn load_notes() -> Option<ReleaseNotes> {
    load_notes_from(Path::new(NOTES_PATH), detect_board())
}

pub fn read_seen_from(path: &Path) -> Option<u32> {
    std::fs::read_to_string(path).ok()?.trim().parse::<u32>().ok()
}

pub fn write_seen_to(path: &Path, version: u32) -> bool {
    std::fs::write(path, format!("{version}\n")).is_ok()
}

/// True when `update info` reports the running slot is still an unconfirmed trial (`trial=1`).
pub fn is_trial() -> bool {
    violet::fields(&violet::sys("update info"))
        .get("trial")
        .is_some_and(|v| v == "1")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartDecision {
    /// Never-updated phone: record current version silently (when not trial) and show nothing.
    SilentSeed(u32),
    /// Running version is newer than last seen and notes exist: show the screen.
    Show,
    /// Already seen, no version bump, or no notes: show nothing.
    Skip,
}

/// Decide what to do on Home startup.
pub fn decide_on_start(running: Option<u32>, seen: Option<u32>, has_notes: bool) -> StartDecision {
    let Some(cur) = running else {
        return StartDecision::Skip;
    };
    match seen {
        None => StartDecision::SilentSeed(cur),
        Some(prev) if cur > prev && has_notes => StartDecision::Show,
        Some(_) => StartDecision::Skip,
    }
}

/// Evaluate `cubic-bezier(0.16, 1.0, 0.3, 1.0)` for `t` in `[0, 1]`.
pub fn ease_out_expo_bezier(t: f64) -> f64 {
    let t = t.clamp(0.0, 1.0);
    // Solve B_x(u) = t via 6 Newton/bisection steps (monotonic on [0, 1]).
    let bx = |u: f64| {
        let inv = 1.0 - u;
        3.0 * inv * inv * u * 0.16 + 3.0 * inv * u * u * 0.30 + u * u * u
    };
    let by = |u: f64| {
        let inv = 1.0 - u;
        3.0 * inv * inv * u * 1.0 + 3.0 * inv * u * u * 1.0 + u * u * u
    };
    let (mut lo, mut hi) = (0.0, 1.0);
    for _ in 0..12 {
        let mid = 0.5 * (lo + hi);
        if bx(mid) < t {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    by(0.5 * (lo + hi))
}

/// How many lines a feature's sentence may take, and how far apart features are, for `count`
/// of them (see the layout at the top of this file).
fn list_metrics(count: usize) -> (usize, f32) {
    match count {
        0..=ROOMY_ITEMS => (3, ITEM_GAP),
        5 => (2, ITEM_GAP),
        _ => (2, ITEM_GAP_SIX),
    }
}

/// One feature as set on the page: its top and height in logical points (at rest), and its
/// sentence in lines, the last cut with an ellipsis where it was longer.
struct ItemRow {
    top: f32,
    height: f32,
    lines: Vec<String>,
}

/// Where each feature stands (at most `MAX_ITEMS` of them), from `LIST_TOP` down.
fn item_rows(f: &Typography, features: &[Feature]) -> Vec<ItemRow> {
    let body_style = TEXT_STYLE;
    let shown = &features[..features.len().min(MAX_ITEMS)];
    let (max_lines, gap) = list_metrics(shown.len());
    let mut y = LIST_TOP;
    shown
        .iter()
        .map(|item| {
            let mut lines = parts::wrap(f, body_style, &item.line, ITEM_TEXT_W);
            if lines.len() > max_lines {
                lines.truncate(max_lines);
                if let Some(last) = lines.last_mut() {
                    let trimmed = last.trim_end_matches(|c: char| c.is_whitespace() || matches!(c, '.' | ',' | ';' | ':'));
                    *last = parts::one_line_text(f, body_style, &format!("{trimmed}\u{2026}"), ITEM_TEXT_W);
                }
            }
            let text_h = ITEM_TITLE_H + 4.0 + (lines.len().max(1) as f32) * ITEM_LINE_H;
            let height = text_h.max(ITEM_MARK_SIDE);
            let row = ItemRow { top: y, height, lines };
            y += height + gap;
            row
        })
        .collect()
}

/// The "Go to Home" black key rect at the foot (in device pixels, at rest).
pub fn key_rect() -> Rect {
    let x = st::FOOT_SIDE;
    let w = W - 2.0 * st::FOOT_SIDE;
    let y = H - st::FOOT_BOTTOM - st::KEY_H;
    fp::bounds(x, y, w, st::KEY_H)
}

/// Live UI state for the full-screen What's new overlay in Home.
pub struct Screen {
    pub notes: ReleaseNotes,
    pub opened_at: Instant,
    pub closing_at: Option<Instant>,
    pub pressed_key: bool,
    pub swipe_start_y: Option<i32>,
    /// Version to persist once dismissed and `trial=0` (`None` when reopened from Settings).
    pub mark_version: Option<u32>,
}

impl Screen {
    pub fn open(notes: ReleaseNotes, mark_version: Option<u32>, now: Instant) -> Self {
        Self {
            notes,
            opened_at: now,
            closing_at: None,
            pressed_key: false,
            swipe_start_y: None,
            mark_version,
        }
    }

    pub fn dismiss(&mut self, now: Instant) {
        if self.closing_at.is_none() {
            self.closing_at = Some(now);
            self.pressed_key = false;
        }
    }

    /// Vertical slide offset in logical points (`0.0` at rest, `H` off-screen below).
    pub fn offset_y(&self, now: Instant) -> f32 {
        if fp::look().settings.is("reduce", "on") {
            return if self.closing_at.is_some() { H } else { 0.0 };
        }
        if let Some(at) = self.closing_at {
            let t = (now.saturating_duration_since(at).as_secs_f64() * 1000.0 / DISMISS_MS).clamp(0.0, 1.0);
            return (ease_out_expo_bezier(t) as f32) * H;
        }
        let t = (now.saturating_duration_since(self.opened_at).as_secs_f64() * 1000.0 / ARRIVE_MS).clamp(0.0, 1.0);
        ((1.0 - ease_out_expo_bezier(t)) as f32) * H
    }

    pub fn finished_closing(&self, now: Instant) -> bool {
        let Some(at) = self.closing_at else { return false };
        if fp::look().settings.is("reduce", "on") {
            return true;
        }
        now.saturating_duration_since(at).as_secs_f64() * 1000.0 >= DISMISS_MS
    }

    pub fn animating(&self, now: Instant) -> bool {
        if fp::look().settings.is("reduce", "on") {
            return false;
        }
        if self.closing_at.is_some() {
            return !self.finished_closing(now);
        }
        now.saturating_duration_since(self.opened_at).as_secs_f64() * 1000.0 < ARRIVE_MS
    }

    pub fn draw(&self, cv: &mut Canvas, f: &Typography, now: Instant) {
        let dy = fp::snap(self.offset_y(now));
        let dy_px = fp::px(dy);
        let ms = now.saturating_duration_since(self.opened_at).as_secs_f64() * 1000.0;
        let reduce = fp::look().settings.is("reduce", "on");

        let page_rect = Rect::new(0, dy_px, violet::W as i32, violet::H as i32 + dy_px);
        let clip = cv.clip();
        cv.set_clip(clip.intersect(Rect::new(0, dy_px.max(0), violet::W as i32, violet::H as i32)));
        cv.fill(page_rect, st::GROUND);

        // Big "What's new" (Inter Light 34/40, tracking -0.02em)
        let hero_style = Style {
            size: 34.0,
            line: 40.0,
            tracking_em: -0.02,
            ..STUDIO_TYPE.readout_xl
        };
        f.label(cv, hero_style, "What\u{2019}s new", PAD_X, TITLE_Y + dy, st::INK);

        // Boiling squiggly update mark at right of title (36 x 36, right 30, top 62)
        let boil = if reduce { 0 } else { crate::update_card::frame(ms) };
        crate::update_card::draw_squiggly_icon(cv, MARK_TOP_X, MARK_TOP_Y + dy, MARK_TOP_SIZE, st::INK, boil);

        // "VioletOS {version} · {date}"
        let sub = format!("VioletOS {} \u{00B7} {}", self.notes.version, self.notes.date);
        f.label(cv, TEXT_STYLE, &sub, PAD_X, SUB_Y + dy, st::SOFT);

        // The features (`item_rows` has where each stands and its sentence in lines).
        let title_style = TITLE_STYLE;
        let body_style = TEXT_STYLE;
        for (item, row) in self.notes.features.iter().zip(item_rows(f, &self.notes.features)) {
            let y = row.top + dy;
            parts::one_line(cv, f, title_style, &item.title, PAD_X, y, ITEM_TEXT_W, st::INK);
            for (li, line) in row.lines.iter().enumerate() {
                f.label(cv, body_style, line, PAD_X, y + ITEM_LINE_TOP + li as f32 * ITEM_LINE_H, st::SOFT);
            }

            let mark_y = y + (row.height - ITEM_MARK_SIDE) * 0.5;
            let frame = if reduce {
                0
            } else {
                marks::at(&item.mark, 6.0, 6, 0, false, ms, false).0
            };
            let s = fp::SCALE;
            let _ = marks::draw(cv, &item.mark, frame, ITEM_MARK_X * s, mark_y * s, ITEM_MARK_SIDE * s, st::INK);
        }

        // Foot black key: "Go to Home"
        let kx = st::FOOT_SIDE;
        let kw = W - 2.0 * st::FOOT_SIDE;
        let ky = H - st::FOOT_BOTTOM - st::KEY_H + dy;
        let p = if self.pressed_key { 1.0f32 } else { 0.0f32 };
        st::key(cv, f, kx, ky, kw, st::KEY_H, "Go to Home", true, p, 0.0, |_, _, _, _, _| {});

        cv.set_clip(clip);
    }
}

/// Whether Home was asked to open the What's new screen again (the setting `ui.whatsnew` is
/// "open"). Nothing on the phone sets it yet: Settings › Updates has no row for it.
pub fn consume_reopen_request() -> bool {
    let asked = violet::sys("get ui.whatsnew");
    if asked.trim() == "open" {
        let _ = violet::sys("set ui.whatsnew -");
        true
    } else {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use violet::faceplate::look;

    /// The look the phones ship with (Studio), held for the test: on the Mac nothing reads it
    /// from the system, and without this a test would run in the library's default look.
    fn studio() -> std::sync::MutexGuard<'static, ()> {
        let held = look::hold_worn();
        look::wear(look::settings_from(look::PHONE_BASE));
        assert!(st::on());
        held
    }

    /// Studio, the look before it (QEMU's), and that one with large type.
    fn looks() -> [(&'static str, look::Settings); 3] {
        let large: Vec<(&str, &str)> = look::CLASSIC_PHONE_BASE.iter().copied().chain([("typeScale", "large")]).collect();
        let large = look::settings_from(&large);
        assert!(large.is("typeScale", "large"));
        [("Studio", look::settings_from(look::PHONE_BASE)), ("classic", look::settings_from(look::CLASSIC_PHONE_BASE)), ("classic, large type", large)]
    }

    fn sample_json() -> &'static str {
        r#"{
          "version": "9",
          "date": "10 December",
          "features": [
            { "title": "A new look", "line": "Home, Settings and your apps now share one plain white design.", "phones": "both", "mark": "settings" },
            { "title": "Updates on Home", "line": "Home shows Update available when one is ready. Tap it to install.", "phones": "play", "mark": "store" },
            { "title": "Live browser", "line": "Ladybird opens sites live through your paired Mac automatically.", "phones": "both", "mark": "browser" },
            { "title": "Privacy", "line": "Settings › Privacy lists what each app may use. Switch any of it off.", "phones": "both", "mark": "camera" }
          ]
        }"#
    }

    #[test]
    fn board_filtering_and_six_item_cap() {
        let notes: ReleaseNotes = serde_json::from_str(sample_json()).unwrap();
        let titles = |board: &str, notes: &ReleaseNotes| notes.for_board(board).into_iter().map(|f| f.title).collect::<Vec<_>>();
        assert_eq!(titles("fogona", &notes), ["A new look", "Updates on Home", "Live browser", "Privacy"]);
        assert_eq!(titles("moto", &notes), ["A new look", "Live browser", "Privacy"]);

        // Eight for one phone: the first six, in the file's order.
        let mut many = notes.clone();
        many.features = (1..=8).map(|i| feature(&format!("Item {i}"), "One.", if i == 2 { "pure" } else { "both" })).collect();
        assert_eq!(titles("play", &many), ["Item 1", "Item 3", "Item 4", "Item 5", "Item 6", "Item 7"]);
        assert_eq!(titles("pure", &many), ["Item 1", "Item 2", "Item 3", "Item 4", "Item 5", "Item 6"]);
    }

    fn feature(title: &str, line: &str, phones: &str) -> Feature {
        Feature { title: title.into(), line: line.into(), mark: "settings".into(), phones: Some(phones.into()) }
    }

    /// The notes this checkout ships (image/whats-new/v<N>.json), by version.
    fn shipped() -> Vec<(u32, ReleaseNotes)> {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../image/whats-new");
        let mut all: Vec<(u32, ReleaseNotes)> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| {
                let path = e.ok()?.path();
                let n = path.file_name()?.to_str()?.strip_prefix('v')?.strip_suffix(".json")?.parse().ok()?;
                Some((n, serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap_or_else(|e| panic!("{}: {e}", path.display()))))
            })
            .collect();
        all.sort_by_key(|(n, _)| *n);
        all
    }

    /// No shipped notes have more for one phone than the page shows, so the cap hides nothing,
    /// and version 20 fills the page on the Moto G Play 2024. Only counts: the wording and the
    /// order are the notes' own (image/whats-new), free to change without this test.
    #[test]
    fn shipped_notes_have_no_more_than_the_page_shows() {
        for (n, notes) in shipped() {
            for board in ["play", "pure"] {
                let uncapped = notes.all_for_board(board).count();
                assert!(uncapped <= MAX_ITEMS, "v{n} has {uncapped} for {board}, the page shows {MAX_ITEMS}");
                if n == 20 && board == "play" {
                    assert_eq!(uncapped, 6, "version 20 on the Moto G Play 2024");
                }
            }
        }
    }

    /// What the runtime answers to `device` (runtime/open/device.rs `device_label`): "Violet
    /// phone" on both handsets. So Home cannot tell a Moto G Pure, and its image carries the
    /// notes as the board's build packed them: its own features only, without `phones`.
    #[test]
    fn a_phone_shows_the_notes_its_image_was_packed_with() {
        assert_eq!(board_of("Violet phone"), "play");
        assert_eq!(board_of("Violet phone\n"), "play");
        assert_eq!(board_of("QEMU"), "play");
        assert_eq!(board_of(""), "play");
        // As packed for a Moto G Pure: no `phones`, and all of it is shown.
        let packed: ReleaseNotes = serde_json::from_str(
            r#"{"version": "20", "date": "13 December", "features": [
                {"title": "USB access", "line": "One.", "mark": "settings"},
                {"title": "Back to your mission", "line": "Two.", "mark": "messages"}]}"#,
        )
        .unwrap();
        let titles: Vec<String> = packed.for_board(board_of("Violet phone")).into_iter().map(|f| f.title).collect();
        assert_eq!(titles, ["USB access", "Back to your mission"]);
        // Packed whole (QEMU), a feature for the Moto G Pure only is not shown.
        let mut whole: ReleaseNotes = serde_json::from_str(sample_json()).unwrap();
        whole.features[0].phones = Some("pure".into());
        assert!(!whole.for_board(board_of("QEMU")).iter().any(|f| f.title == "A new look"));
    }

    /// No shipped sentence is cut on either phone, and no title: with more than four features
    /// a sentence has two lines only.
    #[test]
    fn shipped_notes_are_shown_whole() {
        let _held = look::hold_worn();
        let f = Typography::load();
        // In every look: the page has Studio's sizes whatever is worn.
        for (name, settings) in looks() {
            look::wear(settings);
            for (n, notes) in shipped() {
                for board in ["play", "pure"] {
                    let features = notes.for_board(board);
                    for (item, row) in features.iter().zip(item_rows(&f, &features)) {
                        assert_eq!(row.lines.join(" "), item.line, "v{n} on {board} in {name}: \"{}\" is cut", item.title);
                        assert_eq!(parts::one_line_text(&f, TITLE_STYLE, &item.title, ITEM_TEXT_W), item.title, "v{n} on {board} in {name}: title cut");
                    }
                }
            }
        }
    }

    /// The type is Studio's 17/22 and 14/20, the sizes the rows are measured for, and the same
    /// rows in every look (the library's own default too, which no phone wears).
    #[test]
    fn the_rows_have_studio_s_type_in_every_look() {
        let _held = studio();
        let f = Typography::load();
        assert_eq!((TITLE_STYLE.size, TITLE_STYLE.line), (17.0, ITEM_TITLE_H));
        assert_eq!((TEXT_STYLE.size, TEXT_STYLE.line), (14.0, ITEM_LINE_H));
        assert_eq!((fp::t().title, st::text_style()), (TITLE_STYLE, TEXT_STYLE), "Studio's own, as worn on the phone");
        let six: Vec<Feature> = (0..6).map(|i| feature("Feature", if i % 2 == 0 { LONG } else { TWO }, "both")).collect();
        let set = |f: &Typography| item_rows(f, &six).into_iter().map(|r| (r.top, r.height, r.lines)).collect::<Vec<_>>();
        let in_studio = set(&f);
        for (name, settings) in looks().into_iter().chain([("the default", look::Settings::default())]) {
            look::wear(settings);
            assert_eq!(set(&f), in_studio, "{name}");
        }
    }

    const LONG: &str = "A sentence long enough that it takes more lines than there is any room for, however many of them a feature may have on this page.";
    const TWO: &str = "Just long enough that it takes two lines here.";

    /// One to six features, each with a sentence of the most lines it may have: none overlaps
    /// the next, and the last ends over the foot key with room to spare.
    #[test]
    fn up_to_six_features_fit_over_the_foot_key() {
        let _held = studio();
        let f = Typography::load();
        let key_top = H - st::FOOT_BOTTOM - st::KEY_H;
        assert_eq!(key_top, 725.0);
        assert_eq!(fp::px(key_top), key_rect().y0);
        for count in 1..=MAX_ITEMS + 2 {
            let features: Vec<Feature> = (0..count).map(|i| feature(&format!("Feature {i}"), LONG, "both")).collect();
            let rows = item_rows(&f, &features);
            assert_eq!(rows.len(), count.min(MAX_ITEMS));
            assert_eq!(rows[0].top, LIST_TOP);
            let lines = if count <= ROOMY_ITEMS { 3 } else { 2 };
            for (i, row) in rows.iter().enumerate() {
                assert_eq!(row.lines.len(), lines, "{count} features");
                assert!(row.lines[lines - 1].ends_with('\u{2026}'));
                assert!(row.lines.iter().all(|l| f.width(TEXT_STYLE, l) <= ITEM_TEXT_W));
                assert!(row.height >= ITEM_MARK_SIDE, "the picture is inside its row");
                if let Some(next) = rows.get(i + 1) {
                    assert!(row.top + row.height + 24.0 <= next.top, "{count} features: {i} and the next are too close");
                }
            }
            let last = rows.last().unwrap();
            assert!(last.top + last.height + 24.0 <= key_top, "{count} features end at {}, the key is at {key_top}", last.top + last.height);
        }
        // Six of two lines: 168 + 6 x 66 + 5 x 26.
        let six: Vec<Feature> = (0..6).map(|_| feature("Feature", TWO, "both")).collect();
        let rows = item_rows(&f, &six);
        assert_eq!(rows.iter().map(|r| r.top).collect::<Vec<_>>(), [168.0, 260.0, 352.0, 444.0, 536.0, 628.0]);
        assert_eq!(rows[5].top + rows[5].height, 694.0);
    }

    /// Up to three features stand where they did when three was the most: 34 apart, a sentence
    /// in up to three lines. Four are set the same.
    #[test]
    fn up_to_three_features_stand_where_they_did() {
        let _held = studio();
        let f = Typography::load();
        let tops = |lines: &[&str]| {
            let features: Vec<Feature> = lines.iter().map(|l| feature("Feature", l, "both")).collect();
            item_rows(&f, &features).iter().map(|r| (r.top, r.height, r.lines.len())).collect::<Vec<_>>()
        };
        // One line: the row is the picture's 48. Two: 22 + 4 + 40. Three (and more, cut): 22 + 4 + 60.
        assert_eq!(tops(&["Short."]), [(168.0, 48.0, 1)]);
        assert_eq!(tops(&["Short.", "Short.", "Short."]), [(168.0, 48.0, 1), (250.0, 48.0, 1), (332.0, 48.0, 1)]);
        assert_eq!(tops(&[TWO, TWO, TWO]), [(168.0, 66.0, 2), (268.0, 66.0, 2), (368.0, 66.0, 2)]);
        assert_eq!(tops(&[LONG, "Short.", LONG]), [(168.0, 86.0, 3), (288.0, 48.0, 1), (370.0, 86.0, 3)]);
        assert_eq!(tops(&[LONG, LONG, LONG, LONG]), [(168.0, 86.0, 3), (288.0, 86.0, 3), (408.0, 86.0, 3), (528.0, 86.0, 3)]);
        // Five keep the 34, with two lines at most.
        assert_eq!(tops(&[LONG, LONG, LONG, LONG, LONG]), [(168.0, 66.0, 2), (268.0, 66.0, 2), (368.0, 66.0, 2), (468.0, 66.0, 2), (568.0, 66.0, 2)]);
    }

    /// Every shipped page, drawn in each look, and as a picture to look at:
    /// `WHATS_NEW_PPM_DIR=/abs/path` writes `whats-new-v<N>-<board>.ppm` there for every shipped
    /// version as the phones show it (Studio). Without it, this only draws them.
    #[test]
    fn shipped_notes_draw() {
        let _held = look::hold_worn();
        let f = Typography::load();
        let dir = std::env::var("WHATS_NEW_PPM_DIR").ok();
        for (name, settings) in looks() {
            look::wear(settings);
            for (n, notes) in shipped() {
                for board in ["play", "pure"] {
                    let mut notes = notes.clone();
                    notes.features = notes.for_board(board);
                    if notes.features.is_empty() {
                        continue;
                    }
                    let t0 = Instant::now();
                    let scr = Screen::open(notes, None, t0);
                    let mut cv = Canvas::new(violet::W, violet::H);
                    scr.draw(&mut cv, &f, t0 + std::time::Duration::from_millis(400));
                    // Nothing of the list is under the key: the row over it is the page's white.
                    let kr = key_rect();
                    assert!((0..violet::W as i32).all(|x| cv.get(x, kr.y0 - 2) & 0xFFFFFF == 0xFFFFFF), "v{n} on {board} in {name}");
                    if let (Some(dir), "Studio") = (&dir, name) {
                        let mut out = format!("P6\n{} {}\n255\n", violet::W, violet::H).into_bytes();
                        for y in 0..violet::H as i32 {
                            for x in 0..violet::W as i32 {
                                let p = cv.get(x, y);
                                out.extend_from_slice(&[(p >> 16) as u8, (p >> 8) as u8, p as u8]);
                            }
                        }
                        std::fs::write(format!("{dir}/whats-new-v{n}-{board}.ppm"), out).unwrap();
                    }
                }
            }
        }
    }

    #[test]
    fn start_decision_handles_fresh_upgrade_and_seen() {
        // Fresh phone (no seen file) -> seed silently, show nothing
        assert_eq!(decide_on_start(Some(9), None, true), StartDecision::SilentSeed(9));
        // Upgraded 8 -> 9 with notes -> show once
        assert_eq!(decide_on_start(Some(9), Some(8), true), StartDecision::Show);
        // Upgraded 8 -> 9 without notes -> skip gracefully
        assert_eq!(decide_on_start(Some(9), Some(8), false), StartDecision::Skip);
        // Already seen 9 -> skip
        assert_eq!(decide_on_start(Some(9), Some(9), true), StartDecision::Skip);
        // Rolled back 9 -> 8 after seeing 8 -> skip
        assert_eq!(decide_on_start(Some(8), Some(8), true), StartDecision::Skip);
    }

    #[test]
    fn screen_renders_and_dismisses_cleanly() {
        let _held = studio();
        let mut notes: ReleaseNotes = serde_json::from_str(sample_json()).unwrap();
        notes.features = notes.for_board("fogona");
        let t0 = Instant::now();
        let mut scr = Screen::open(notes, Some(9), t0);
        let mut cv = Canvas::new(violet::W, violet::H);
        let f = Typography::load();
        scr.draw(&mut cv, &f, t0 + std::time::Duration::from_millis(400));
        // White page background at top-left
        assert_eq!(cv.get(10, 10) & 0xFFFFFF, 0xFFFFFF);
        // Black foot key "Go to Home"
        let kr = key_rect();
        assert_eq!(cv.get((kr.x0 + kr.x1) / 2, kr.y0 + 10) & 0xFFFFFF, 0x000000);
        // Dismiss finishes after 320ms
        scr.dismiss(t0 + std::time::Duration::from_millis(500));
        assert!(!scr.finished_closing(t0 + std::time::Duration::from_millis(600)));
        assert!(scr.finished_closing(t0 + std::time::Duration::from_millis(850)));
    }

    #[test]
    fn seen_file_roundtrip_and_trial_rollback_safety() {
        let dir = std::env::temp_dir().join(format!("violet-wn-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let seen = dir.join("home.whatsnew");
        let _ = std::fs::remove_file(&seen);

        // Fresh phone -> SilentSeed(8), then persisted once trial=0
        assert_eq!(read_seen_from(&seen), None);
        assert_eq!(decide_on_start(Some(8), read_seen_from(&seen), true), StartDecision::SilentSeed(8));
        assert!(write_seen_to(&seen, 8));
        assert_eq!(read_seen_from(&seen), Some(8));

        // Update to v9 -> Show; if trial rolls back before trial=0, seen stays 8 so retrying v9 shows again
        assert_eq!(decide_on_start(Some(9), read_seen_from(&seen), true), StartDecision::Show);
        assert_eq!(read_seen_from(&seen), Some(8));
        // Once trial=0 & dismissed -> seen becomes 9 and never shows again for v9
        assert!(write_seen_to(&seen, 9));
        assert_eq!(decide_on_start(Some(9), read_seen_from(&seen), true), StartDecision::Skip);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
