//! (9 Dec) Messages in Studio: bitchat's one public conversation as the design draws it (faceplate
//! 93a3fda os/apps/messages.js, os/looks.css `.mg-*`, interactions.messages; the reference picture
//! handoff/screens/owner-messages). One page: the head as every first page has it (the name, how
//! many phones are near as the figure, what that counts), then the conversation: theirs on the left
//! in the tiles' grey with the sender's name over the first of a run, yours on the right in black;
//! a time between runs more than five minutes apart; at the foot one field with the black send key
//! inside its end. With nothing said and nobody near, one quiet line where the conversation would be.
//!
//! Every length is a logical point (360 × 800) measured on the reference; the canvas is in device
//! pixels (× SCALE). The page scrolls as one (`.mg-scroll`) and stands at its end.
use violet::clipboard::{Editor, Field};
use violet::faceplate::{self as fp, interactions::messages as im, studio as st, Style, Typography};
use violet::{Canvas, Color, Rect};

// ---------------------------------------------------------------- interactions.messages

/// A new time line between runs more than this apart (seconds; `timeGap` 5 minutes).
pub const TIME_GAP: i64 = im::TIME_GAP as i64 * 60;
/// Bubbles: corner 19, 12 over and under their words, 16 at their sides, at most 76 % of the
/// conversation's width, 4 apart in a run and 16 between runs.
pub const CORNER: f32 = im::bubble::CORNER;
pub const PAD_Y: f32 = im::bubble::PAD_Y;
pub const PAD_X: f32 = im::bubble::PAD_X;
pub const WIDEST: f32 = im::bubble::WIDEST;
pub const RUN: f32 = im::bubble::RUN;
pub const BETWEEN: f32 = im::bubble::BETWEEN;
/// The field 52 high (corner 26) with the send key 44 inside its end (4 from it).
pub const FIELD: f32 = im::FIELD;
pub const SEND: f32 = im::SEND;

// ---------------------------------------------------------------- the page (`.mg-scroll`, `.mg-head`)

/// The name's line top (interactions.studioTitle: every first page's name 60 under the top).
pub const TOP: f32 = violet::faceplate::interactions::studio_title::TOP;
/// The page and the foot stand 12 in from the screen's sides (fp::studio::FOOT_SIDE).
pub const SIDE: f32 = st::FOOT_SIDE;
/// What scrolls ends 24 under the last bubble.
pub const END: f32 = 24.0;
/// The conversation's width: 336.
pub const WIDE: f32 = 360.0 - 2.0 * SIDE;
const NAME_H: f32 = 22.0;
/// The figure 48 under the name, 64 high; what it counts 6 under it.
pub const FIGURE_TOP: f32 = TOP + NAME_H + 48.0;
const FIGURE_H: f32 = 64.0;
pub const COUNTS_TOP: f32 = FIGURE_TOP + FIGURE_H + 6.0;
/// The conversation begins 16 + 8 under the counts' line.
pub const THREAD_TOP: f32 = COUNTS_TOP + 20.0 + 16.0 + 8.0;
/// A time line: 16 over it, 8 under it.
const TIME_OVER: f32 = 16.0;
const TIME_UNDER: f32 = 8.0;
/// A sender's name: 16 in from the bubble's side (its words' side), 4 over the bubble.
const WHO_IN: f32 = 16.0;
const WHO_UNDER: f32 = 4.0;
/// The quiet line (`.mg-none`): 40 over and under it, 32 in from each side, centred.
const QUIET_OVER: f32 = 40.0;
const QUIET_IN: f32 = 32.0;
/// The words in the field: 20 in from its start and the input's own 2 (the browser's padding of
/// an input: the placeholder's ink at 35 in the reference); the caret 1.5 wide.
const FIELD_IN: f32 = 22.0;

/// The field's grey while it is typed in (`.mg-field:focus-within`).
const FIELD_TYPING: Color = st::PRESSED;
/// The send key while nothing can be sent: the black key at 18 % over the field (`.mg-send:disabled`).
const SEND_DIM: f32 = 0.18;

/// What is said in the field when it is empty.
pub const PLACEHOLDER: &str = "Message everyone nearby";
/// The quiet line (faceplate's words).
pub const NOBODY: &str = "No one nearby yet. Phones running bitchat within reach show here.";

// ---------------------------------------------------------------- type

/// The page's one size: 14/20 (the reference sets -0.112 px; its widths are met here at -0.008 em
/// within half a point on average: "Closing in twenty minutes." 171.5 for its 171.59).
pub fn body() -> Style {
    Style { mono: false, size: 14.0, line: 20.0, weight: 400, tracking_em: -0.008, uppercase: false }
}
/// The page's name: 17/22 (the reference's -0.112 px on its variable Inter, whose optical size
/// draws 17 tighter: "Browser" 64.6 wide there and here at -0.019 em).
pub fn name_style() -> Style {
    Style { size: 17.0, line: 22.0, tracking_em: -0.019, ..body() }
}
/// The figure: thin, 64 on 64, -0.01 em.
pub fn figure_style() -> Style {
    Style { size: 64.0, line: 64.0, weight: 300, tracking_em: -0.01, ..body() }
}
/// The field's words: 15/20.
pub fn field_style() -> Style {
    Style { size: 15.0, line: 20.0, tracking_em: -0.0075, ..body() }
}

// ---------------------------------------------------------------- the conversation laid out

/// One message as the page shows it: who said it (empty for yours), the words, and when
/// (seconds since 1970).
#[derive(Clone, Debug)]
pub struct Said<'a> {
    pub who: &'a str,
    pub text: &'a str,
    pub mine: bool,
    pub at: i64,
}

/// What stands on the page under the head, in page coordinates (0 at the top of what scrolls).
#[derive(Clone, Debug, PartialEq)]
pub enum Part {
    Time { top: f32, label: String },
    Who { top: f32, name: String },
    Bubble { x: f32, y: f32, w: f32, h: f32, lines: Vec<String>, mine: bool },
    Quiet { top: f32, lines: Vec<String> },
}

#[derive(Clone, Debug, Default)]
pub struct Laid {
    pub parts: Vec<Part>,
    /// How tall what scrolls is, its end included.
    pub height: f32,
}

/// Words wrapped to `w` as the browser wraps them (`overflow-wrap: anywhere`): at spaces, and a
/// word wider than the line is broken where it must be.
pub fn wrap(f: &Typography, style: Style, text: &str, w: f32) -> Vec<String> {
    let mut out = Vec::new();
    for paragraph in text.split('\n') {
        let mut line = String::new();
        for word in paragraph.split_whitespace() {
            let trial = if line.is_empty() { word.to_string() } else { format!("{line} {word}") };
            if f.width(style, &trial) <= w {
                line = trial;
                continue;
            }
            if !line.is_empty() {
                out.push(std::mem::take(&mut line));
            }
            // the word alone; broken by characters while it is wider than the line
            for c in word.chars() {
                let trial = format!("{line}{c}");
                if !line.is_empty() && f.width(style, &trial) > w {
                    out.push(std::mem::replace(&mut line, c.to_string()));
                } else {
                    line = trial;
                }
            }
        }
        out.push(line);
    }
    out
}

/// The conversation laid out under the head. `quiet` is the line shown when nothing is said.
pub fn lay(f: &Typography, said: &[Said], quiet: Option<&str>, clock: &dyn Fn(i64) -> String) -> Laid {
    let style = body();
    let widest = WIDE * WIDEST;
    let room = widest - 2.0 * PAD_X;
    let mut parts = Vec::new();
    let mut y = THREAD_TOP;
    if said.is_empty() {
        if let Some(q) = quiet {
            let lines = wrap(f, style, q, 360.0 - 2.0 * SIDE - 2.0 * QUIET_IN);
            let top = y + QUIET_OVER;
            y = top + 20.0 * lines.len() as f32 + QUIET_OVER;
            parts.push(Part::Quiet { top, lines });
        }
        return Laid { parts, height: y + END };
    }
    for (i, m) in said.iter().enumerate() {
        let prev = i.checked_sub(1).map(|j| &said[j]);
        let gap = prev.is_none_or(|p| m.at - p.at > TIME_GAP);
        let run = !gap && prev.is_some_and(|p| p.mine == m.mine && p.who == m.who);
        if gap {
            y += TIME_OVER;
            parts.push(Part::Time { top: y, label: clock(m.at) });
            y += 20.0 + TIME_UNDER;
        } else {
            y += if run { RUN } else { BETWEEN };
        }
        if !m.mine && !run {
            parts.push(Part::Who { top: y, name: m.who.to_string() });
            y += 20.0 + WHO_UNDER;
        }
        let lines = wrap(f, style, m.text, room);
        let w = if lines.len() > 1 { widest } else { (f.width(style, &lines[0]) + 2.0 * PAD_X).min(widest) };
        let h = 2.0 * PAD_Y + 20.0 * lines.len() as f32;
        let x = if m.mine { 360.0 - SIDE - w } else { SIDE };
        parts.push(Part::Bubble { x, y, w, h, lines, mine: m.mine });
        y += h;
    }
    Laid { parts, height: y + END }
}

// ---------------------------------------------------------------- the foot

/// The field's top when the room ends at `floor` (the bottom edge, or the keyboard's top).
pub fn field_top(floor: f32) -> f32 {
    floor - st::FOOT_BOTTOM - FIELD
}

/// The send key's frame (x, y, side) in the field that stands at `top`.
pub fn send_frame(top: f32) -> (f32, f32, f32) {
    (360.0 - SIDE - 4.0 - SEND, top + (FIELD - SEND) / 2.0, SEND)
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Hit {
    Field,
    Send,
    Page,
}

/// What a touch at (x, y) (logical) is on, with the room ending at `floor`.
pub fn hit(x: f32, y: f32, floor: f32) -> Hit {
    let top = field_top(floor);
    let (sx, sy, s) = send_frame(top);
    if y >= top && y < top + FIELD + st::FOOT_BOTTOM {
        // the key takes a touch of its own size and the field's end round it
        if x >= sx - 4.0 && y >= sy - 4.0 && y < sy + s + 4.0 {
            return Hit::Send;
        }
        if x >= SIDE && x < 360.0 - SIDE {
            return Hit::Field;
        }
    }
    Hit::Page
}

/// How much scrolls and how much is seen: (view, most).
pub fn room(laid: &Laid, floor: f32) -> (f32, f32) {
    let view = field_top(floor);
    (view, (laid.height - view).max(0.0))
}

// ---------------------------------------------------------------- drawing

pub struct Page<'a> {
    /// The phones near: the figure.
    pub near: usize,
    pub laid: &'a Laid,
    /// How far the page is scrolled (logical; 0 at its top).
    pub scroll: f32,
    /// Where the room ends: the bottom edge, or the keyboard's top.
    pub floor: f32,
    pub text: &'a str,
    pub editor: &'a Editor,
    pub draft: &'a Draft,
    pub selected: Option<Rect>,
    pub typing: bool,
    pub can_send: bool,
    pub send_down: bool,
}

/// Device pixels of a logical rect.
fn r(x: f32, y: f32, w: f32, h: f32) -> Rect {
    st::rect(x, y, w, h)
}

pub fn draw(cv: &mut Canvas, f: &Typography, p: &Page) {
    st::page(cv);
    let foot = field_top(p.floor) - p.draft.extra();
    let s = fp::snap(p.scroll);
    let full = cv.bounds();
    // (9 Dec, evening, the scroll edge: faceplate 3b48da0) what is said runs on under the field to
    // the screen's bottom edge, or to the keyboard's top; the field floats over it
    let low = p.floor;
    cv.set_clip(Rect::new(0, 0, full.x1, fp::px(low)).intersect(full));
    let was = cv.shift_by(-fp::px(s));
    let style = body();
    // the head: the name, how many are near, what that counts
    f.label_mid(cv, name_style(), "Messages", 0.0, 360.0, TOP - s, st::INK);
    f.label_mid(cv, figure_style(), &p.near.to_string(), 0.0, 360.0, FIGURE_TOP - s, st::INK);
    let counts = format!("{} nearby · over Bluetooth", if p.near == 1 { "phone" } else { "phones" });
    f.label_mid(cv, style, &counts, 0.0, 360.0, COUNTS_TOP - s, st::SOFT);
    // what is said: only what can be seen is drawn
    let seen = |top: f32, h: f32| top - s < low && top - s + h > 0.0;
    for part in &p.laid.parts {
        match part {
            Part::Time { top, label } if seen(*top, 20.0) => f.label_mid(cv, style, label, 0.0, 360.0, top - s, st::FAINT),
            Part::Who { top, name } if seen(*top, 20.0) => {
                fp::parts::one_line(cv, f, style, name, SIDE + WHO_IN, top - s, WIDE * WIDEST - WHO_IN, st::SOFT);
            }
            Part::Bubble { x, y, w, h, lines, mine } if seen(*y, *h) => {
                let (fill, ink) = if *mine { (st::KEY, st::ON_KEY) } else { (st::TILE, st::INK) };
                cv.round_rect(r(*x, y - s, *w, *h), CORNER * fp::SCALE, fill);
                for (i, line) in lines.iter().enumerate() {
                    f.label(cv, style, line, x + PAD_X, y - s + PAD_Y + 20.0 * i as f32, ink);
                }
            }
            Part::Quiet { top, lines } => {
                for (i, line) in lines.iter().enumerate() {
                    f.label_mid(cv, style, line, SIDE + QUIET_IN, 360.0 - SIDE - QUIET_IN, top - s + 20.0 * i as f32, st::SOFT);
                }
            }
            _ => {}
        }
    }
    if let Some(rect) = p.selected {
        cv.round_rect_alpha(rect, CORNER * fp::SCALE, 0xFF808080, 0.32);
    }
    cv.set_shift_y(was);
    // the ground over the last of what runs under the field, while words pass under it (at the
    // page's end, where the design's picture has the last bubble whole and crisp 24 over the
    // field, it has gone), and under the status band once the page is scrolled
    let (_, most) = room(p.laid, p.floor - p.draft.extra());
    let (head, low) = st::edges(p.scroll, most);
    cv.set_clip(Rect::new(0, 0, full.x1, fp::px(p.floor)).intersect(full));
    st::head_edge(cv, 0.0, st::HEAD_EDGE, head);
    st::foot_edge(cv, foot, low);
    cv.set_clip(full);
    draw_foot(cv, f, foot, p);
}

/// `fp::studio::foot_edge` over the foot whose top is `top`, by `amount` (0: none, 1: all of it),
/// within the canvas's clip.
pub fn soft_edge(cv: &mut Canvas, top: f32, amount: f32) {
    st::foot_edge(cv, top, amount);
}

pub fn field(top: f32) -> Field {
    let (sx, _, _) = send_frame(top);
    Field::new(field_style(), SIDE + FIELD_IN, top + (FIELD - 20.0) / 2.0, sx - (SIDE + FIELD_IN) - 4.0)
}

/// Visible UTF-8 ranges, shared by paint, hit testing and the menu. Keep
/// the existing 52 point field for one line and grow upwards for up to four.
/// Hard breaks are invisible and remain in the underlying draft.
pub struct Draft {
    rows: Vec<std::ops::Range<usize>>,
    caret_row: usize,
}

impl Draft {
    pub fn new(f: &Typography, text: &str, caret: usize) -> Self {
        let width = send_frame(0.0).0 - SIDE - FIELD_IN - 6.0;
        let mut rows = Vec::new();
        let mut start = 0;
        for (i, c) in text.char_indices() {
            if c == '\n' || c == '\r' {
                if c != '\n' || !text[..i].ends_with('\r') {
                    rows.push(start..i);
                }
                start = i + 1;
            } else if i > start && f.width(field_style(), &text[start..i+c.len_utf8()]) > width {
                rows.push(start..i);
                start = i;
            }
        }
        rows.push(start..text.len());
        let current = rows.partition_point(|r| r.start <= caret).saturating_sub(1);
        let first = current.saturating_sub(3);
        let end = (first + 4).min(rows.len());
        Self { rows: rows[first..end].to_vec(), caret_row: current - first }
    }

    pub fn extra(&self) -> f32 {
        (self.rows.len() - 1) as f32 * 20.0
    }

    pub fn hit(&self, f: &Typography, text: &str, x: f32, y: f32, bottom_row: f32) -> usize {
        let top = bottom_row - self.extra() + (FIELD - 20.0) / 2.0;
        let line = (((y - top) / 20.0) as usize).min(self.rows.len() - 1);
        let r = &self.rows[line];
        r.start + field(top).nearest(f, &text[r.clone()], x - SIDE - FIELD_IN)
    }

    /// Select only the portion on this row. A soft wrap has a single
    /// insertion point on the following line.
    fn selection(&self, row: usize, editor: &Editor, line: &str) -> Option<Editor> {
        let r = &self.rows[row];
        let sel = editor.selection();
        let a = sel.start.clamp(r.start, r.end) - r.start;
        let b = sel.end.clamp(r.start, r.end) - r.start;
        if a == b && (!sel.is_empty() || row != self.caret_row) {
            return None;
        }
        let mut local = Editor::default();
        local.select(line, a..b);
        Some(local)
    }

    pub fn anchor(&self, f: &Typography, text: &str, editor: &Editor, bottom_row: f32) -> Rect {
        let top = bottom_row - self.extra();
        self.rows.iter().enumerate().filter_map(|(i, row)| {
            let line = &text[row.clone()];
            let local = self.selection(i, editor, line)?;
            Some(field(top + i as f32 * 20.0).anchor(f, &local, line))
        }).reduce(|a,b| a.union(b)).unwrap_or_else(|| r(SIDE + FIELD_IN, top, 1.5, FIELD + self.extra()))
    }
}

fn draw_foot(cv: &mut Canvas, f: &Typography, top: f32, p: &Page) {
    let (text, typing) = (p.text, p.typing);
    if text.len() > super::MAX_TEXT {
        let limit = format!("Shorten to {} bytes to send", super::MAX_TEXT);
        cv.round_rect(r(SIDE, top - 28.0, WIDE, 24.0), 12.0 * fp::SCALE, st::GROUND);
        f.label_mid(cv, body(), &limit, SIDE, 360.0 - SIDE, top - 26.0, st::TILE_INK);
    }
    let extra = p.draft.extra();
    cv.round_rect(r(SIDE, top, WIDE, FIELD + extra), FIELD / 2.0 * fp::SCALE, if typing { FIELD_TYPING } else { st::TILE });
    let (sx, sy, side) = send_frame(top + extra);
    let style = field_style();
    let room = sx - (SIDE + FIELD_IN) - 4.0;
    let line_top = top + (FIELD - 20.0) / 2.0;
    if text.is_empty() {
        fp::parts::one_line(cv, f, style, PLACEHOLDER, SIDE + FIELD_IN, line_top, room, st::SOFT);
    }
    for (i, row) in p.draft.rows.iter().enumerate() {
        let line = &text[row.clone()];
        let offset = i as f32 * 20.0;
        if let Some(local) = p.draft.selection(i, p.editor, line).filter(|_| typing) {
            field(top + offset).draw(cv, f, &local, line, st::INK);
        } else {
            f.label(cv, style, line, SIDE + FIELD_IN, line_top + offset, st::INK);
        }
    }
    send_key(cv, sx, sy, side, p.can_send, p.send_down);
}

/// The black round send key with its arrow up (20 across, 1.8 on 24); at 18 % while nothing can be sent.
pub fn send_key(cv: &mut Canvas, x: f32, y: f32, side: f32, can_send: bool, down: bool) {
    let (key, arrow) = match (can_send, down) {
        (false, _) => (violet::mix(st::TILE, st::KEY, SEND_DIM), violet::mix(st::TILE, st::ON_KEY, SEND_DIM)),
        (true, false) => (st::KEY, st::ON_KEY),
        (true, true) => (st::KEY_PRESSED, st::ON_KEY),
    };
    let sc = fp::SCALE;
    let (cx, cy) = (x + side / 2.0, y + side / 2.0);
    cv.circle(cx * sc, cy * sc, side / 2.0 * sc, key);
    // the arrow: the 24 box of its drawing set at 20, centred on the key
    let u = 20.0 / 24.0;
    let at = |px: f32, py: f32| ((cx + (px - 12.0) * u) * sc, (cy + (py - 12.0) * u) * sc);
    let w = 1.8 * u * sc;
    let (a, b) = (at(12.0, 19.0), at(12.0, 5.0));
    cv.line(a.0, a.1, b.0, b.1, w, arrow);
    let (l, t, rr) = (at(6.0, 11.0), at(12.0, 5.0), at(18.0, 11.0));
    cv.line(l.0, l.1, t.0, t.1, w, arrow);
    cv.line(t.0, t.1, rr.0, rr.1, w, arrow);
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The reference's conversation (faceplate os/apps/messages.js), its times as the picture
    /// shows them: 8:09 and 8:39 (Kemal 42 and 41 minutes before 8:51, you 40, then 12, 9, 8, 7).
    fn reference(f: &Typography) -> Laid {
        let m = |who: &'static str, text: &'static str, ago: i64| Said { who: if who == "me" { "" } else { who }, text, mine: who == "me", at: 1_000_000 - ago * 60 };
        let said = [
            m("Kemal", "Anyone at the market? The bakery stand has bread left.", 42),
            m("Kemal", "Closing in twenty minutes.", 41),
            m("me", "On my way, thanks!", 40),
            m("Ada", "Water point at the station works again.", 12),
            m("Juno", "Can confirm, just filled two bottles.", 9),
            m("me", "Good to know. Is the north exit open?", 8),
            m("Ada", "Yes, both exits.", 7),
        ];
        lay(f, &said, Some(NOBODY), &|at| if at < 1_000_000 - 30 * 60 { "8:09".into() } else { "8:39".into() })
    }

    /// The boxes of owner-messages.json, scrolled to the page's end (the picture's own scroll): every
    /// bubble, name and time where the reference has it, to a pixel.
    #[test]
    fn the_conversation_stands_where_owner_messages_has_it() {
        let f = Typography::load();
        let laid = reference(&f);
        let (view, most) = room(&laid, 800.0);
        assert_eq!(view, 736.0, "the field's top: 12 over the bottom edge, 52 high");
        // the page stands at its end: 172 scrolled (the figure's line 42 over the top)
        assert_eq!(most, 172.0);
        let shown = |y: f32| y - most;
        let bubbles: Vec<(f32, f32, f32, f32, bool)> = laid.parts.iter().filter_map(|p| match p {
            Part::Bubble { x, y, w, h, mine, .. } => Some((*x, shown(*y), *w, *h, *mine)),
            _ => None,
        }).collect();
        // (x, y, h) of every bubble in the reference: theirs at 12, yours ending at 348
        let want = [(12.0, 140.0, 64.0), (12.0, 208.0, 44.0), (188.8, 268.0, 44.0), (12.0, 380.0, 64.0), (12.0, 484.0, 64.0), (92.64, 564.0, 64.0), (12.0, 668.0, 44.0)];
        assert_eq!(bubbles.len(), want.len());
        for ((x, y, w, h, mine), (wx, wy, wh)) in bubbles.iter().zip(want) {
            assert_eq!((*y, *h), (wy, wh), "a bubble's top and height");
            if *mine {
                assert!((x + w - 348.0).abs() < 0.01, "yours end 12 from the side");
            } else {
                assert_eq!(*x, wx);
            }
        }
        // wrapped bubbles are 76 % of 336 wide; one-line ones their words and 16 a side
        assert!((bubbles[0].2 - 255.36).abs() < 0.01 && (bubbles[3].2 - 255.36).abs() < 0.01 && (bubbles[5].2 - 255.36).abs() < 0.01);
        for (i, ref_w) in [(1, 203.59), (2, 159.2), (6, 130.67)] {
            // (the phone's static Inter and the reference's variable one differ by up to a point and a half on a line)
            assert!((bubbles[i].2 - ref_w).abs() < 2.0, "bubble {i}: {} for the reference's {ref_w}", bubbles[i].2);
        }
        // the names over the first of a run (lines 116, 356, 460, 644) and the times (88, 328)
        let lines: Vec<(String, f32)> = laid.parts.iter().filter_map(|p| match p {
            Part::Who { top, name } => Some((name.clone(), shown(*top))),
            Part::Time { top, label } => Some((label.clone(), shown(*top))),
            _ => None,
        }).collect();
        let want = [("8:09", 88.0), ("Kemal", 116.0), ("8:39", 328.0), ("Ada", 356.0), ("Juno", 460.0), ("Ada", 644.0)];
        assert_eq!(lines.iter().map(|(n, y)| (n.as_str(), *y)).collect::<Vec<_>>(), want);
        // the head scrolled with it: what the figure counts at 28 (the reference's text box 29)
        assert_eq!(shown(COUNTS_TOP), 28.0);
    }

    /// The words wrap where the reference wraps them (two lines in four bubbles, one in three).
    #[test]
    fn the_words_wrap_as_the_reference_wraps_them() {
        let f = Typography::load();
        let laid = reference(&f);
        let lines: Vec<Vec<String>> = laid.parts.iter().filter_map(|p| match p { Part::Bubble { lines, .. } => Some(lines.clone()), _ => None }).collect();
        assert_eq!(lines[0], ["Anyone at the market? The", "bakery stand has bread left."]);
        assert_eq!(lines[3], ["Water point at the station works", "again."]);
        assert_eq!(lines[4], ["Can confirm, just filled two", "bottles."]);
        assert_eq!(lines[5], ["Good to know. Is the north exit", "open?"]);
        assert!(lines[1].len() == 1 && lines[2].len() == 1 && lines[6].len() == 1);
    }

    #[test]
    fn a_draft_keeps_line_breaks_and_places_the_caret_after_multibyte_text() {
        let f = Typography::load();
        let top = field_top(500.0);
        let mut editor = Editor::default();
        let mut text = String::from("ab");
        editor.select(&text, 1..1);
        let insert = "é\n🌱";
        assert!(editor.replace(&mut text, insert, super::super::LIMIT));
        assert_eq!(text, "aé\n🌱b");
        assert_eq!(editor.caret(), 1 + insert.len());
        let draft = Draft::new(&f, &text, editor.caret());
        assert_eq!(draft.extra(), 20.0);
        let rect = draft.anchor(&f, &text, &editor, top);
        assert_eq!(rect.x0, fp::px(SIDE + FIELD_IN + f.width(field_style(), "🌱")));
        assert_eq!(draft.hit(&f, &text, SIDE + FIELD_IN, top, top), 0);
        assert_eq!(draft.hit(&f, &text, SIDE + FIELD_IN, top + 26.0, top), "aé\n".len());
        assert!(editor.undo(&mut text));
        assert_eq!(text, "ab");
        assert_eq!(editor.caret(), 1);
    }

    #[test]
    fn clipped_draft_tracks_a_trailing_newline_and_spans_the_selected_rows() {
        let f = Typography::load();
        let text = "🍃\r\n1\n2\n3\n4\n";
        let mut editor = Editor::default();
        editor.reset(text);
        let d = Draft::new(&f, text, editor.caret());
        assert_eq!(d.rows.len(), 4);
        assert_eq!(d.rows[3], text.len()..text.len());
        assert_eq!(d.extra(), 60.0);
        editor.select(text, 0..text.len());
        let r = d.anchor(&f, text, &editor, 500.0);
        assert_eq!(r.height(), fp::px(60.0));
        let long = "é".repeat(150);
        let d = Draft::new(&f, &long, 0);
        assert!(d.rows.len() > 1);
        assert!(d.rows.iter().all(|row| long.get(row.clone()).is_some()));
    }

    /// The foot: the field 12 from the sides and the bottom, 52 high; the send key 44 inside its end
    /// (owner-messages: the field at 12, 736, 336 × 52; the key at 300, 740).
    #[test]
    fn the_foot_stands_where_owner_messages_has_it() {
        let top = field_top(800.0);
        assert_eq!((SIDE, top, WIDE, FIELD), (12.0, 736.0, 336.0, 52.0));
        assert_eq!(send_frame(top), (300.0, 740.0, 44.0));
        assert_eq!(hit(320.0, 760.0, 800.0), Hit::Send);
        assert_eq!(hit(100.0, 760.0, 800.0), Hit::Field);
        assert_eq!(hit(100.0, 700.0, 800.0), Hit::Page);
        // with the keyboard up the foot rides 12 over it
        assert_eq!(field_top(800.0 - 300.0), 436.0);
    }

    /// Nobody near and nothing said: one quiet line, 40 under the head, centred in 32 a side.
    #[test]
    fn nobody_near_is_one_quiet_line() {
        let f = Typography::load();
        let laid = lay(&f, &[], Some(NOBODY), &|_| String::new());
        let Some(Part::Quiet { top, lines }) = laid.parts.first() else { panic!("no quiet line") };
        assert_eq!(*top, THREAD_TOP + 40.0);
        assert_eq!(lines.join(" "), NOBODY);
        assert!(lines.iter().all(|l| f.width(body(), l) <= 360.0 - 24.0 - 64.0));
    }

    /// A word longer than a bubble is broken where it must be (`overflow-wrap: anywhere`), and a
    /// run of one sender has one name over it, a new run after five minutes a time over it.
    #[test]
    fn long_words_break_and_runs_share_a_name() {
        let f = Typography::load();
        let long = "a".repeat(80);
        let said = [
            Said { who: "Ada", text: &long, mine: false, at: 0 },
            Said { who: "Ada", text: "and again", mine: false, at: 60 },
            Said { who: "Ada", text: "later", mine: false, at: 60 + TIME_GAP + 1 },
        ];
        let laid = lay(&f, &said, None, &|_| "t".into());
        let names = laid.parts.iter().filter(|p| matches!(p, Part::Who { .. })).count();
        let times = laid.parts.iter().filter(|p| matches!(p, Part::Time { .. })).count();
        assert_eq!((names, times), (2, 2));
        let Some(Part::Bubble { lines, w, .. }) = laid.parts.iter().find(|p| matches!(p, Part::Bubble { .. })) else { panic!() };
        assert!(lines.len() > 1 && (w - WIDE * WIDEST).abs() < 0.01);
        assert!(lines.iter().all(|l| f.width(body(), l) <= WIDE * WIDEST - 2.0 * PAD_X));
    }
}
