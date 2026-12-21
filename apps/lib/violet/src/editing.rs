//! Direct manipulation of a shared clipboard::Editor. A layout uses exactly
//! the lines painted by the control. Coordinates are Faceplate points.
use crate::{
    clipboard::{Editor, Policy},
    device::{TOUCH_DOWN, TOUCH_MOVE, TOUCH_UP},
    faceplate::{self as fp, studio, Style, Typography},
    keyboard::Pad,
    Canvas,
};
use std::borrow::Cow;
use std::time::{Duration, Instant};
use unicode_segmentation::UnicodeSegmentation;

const PRESS: Duration = Duration::from_millis(470);
const MULTI: Duration = Duration::from_millis(310);
const EDGE: f32 = 24.;

pub struct Layout<'a> {
    pub fonts: &'a Typography,
    pub style: Style,
    pub left: f32,
    pub width: f32,
    pub top: f32,
    pub bottom: f32,
    pub lines: &'a [(usize, usize)],
    pub policy: Policy,
}

impl<'a> Layout<'a> {
    pub fn search(fonts: &'a Typography, y: f32) -> Self {
        use fp::tokens::{layout, size, space};
        if studio::on() {
            return Self::studio_search(fonts, y);
        }
        let style = fp::t().label;
        let top = y + (size::CONTROL_MD - style.line) / 2.;
        Self {
            fonts,
            style,
            left: layout::MARGIN + space::S16,
            width: fp::parts::FULL - space::S16 - size::CONTROL_MD,
            top,
            bottom: top + style.line,
            lines: &[],
            policy: Policy::Editable,
        }
    }
    fn studio_search(fonts: &'a Typography, y: f32) -> Self {
        Self {
            fonts,
            style: studio::text_style(),
            left: 58.,
            width: 244.,
            top: y + 17.,
            bottom: y + 37.,
            lines: &[],
            policy: Policy::Editable,
        }
    }
    fn count(&self) -> usize {
        self.lines.len().max(1)
    }
    fn line(&self, text: &str, n: usize) -> (usize, usize) {
        let (a, b) = self.lines.get(n).copied().unwrap_or((0, text.len()));
        (text.floor_char_boundary(a), text.floor_char_boundary(b))
    }
    fn row(&self, byte: usize) -> usize {
        self.lines
            .partition_point(|&(a, _)| a <= byte)
            .saturating_sub(1)
    }
    fn display<'t>(&self, s: &'t str) -> Cow<'t, str> {
        if self.policy == Policy::Password {
            Cow::Owned("•".repeat(s.graphemes(true).count()))
        } else if self.lines.is_empty() && s.contains(['\r', '\n']) {
            Cow::Owned(s.replace(['\r', '\n'], " "))
        } else {
            Cow::Borrowed(s)
        }
    }
    fn measure(&self, s: &str) -> f32 {
        if self.policy == Policy::Password {
            self.fonts.width(self.style, "•") * s.graphemes(true).count() as f32
        } else {
            self.fonts.width(self.style, &self.display(s))
        }
    }
    fn x(&self, text: &str, n: usize, b: usize) -> f32 {
        let (a, z) = self.line(text, n);
        self.measure(&text[a..b.clamp(a, z)])
    }
    fn nearest(&self, text: &str, n: usize, x: f32) -> usize {
        let (a, z) = self.line(text, n);
        let s = &text[a..z];
        // Binary search visual stops rather than dividing by an average width.
        let mut lo = 0;
        let mut hi = s.len();
        while lo < hi {
            let mid = s.floor_char_boundary((lo + hi) / 2);
            let end = s.ceil_char_boundary(mid + 1);
            if x < (self.measure(&s[..mid]) + self.measure(&s[..end])) * 0.5 {
                hi = mid
            } else {
                lo = end
            }
        }
        let b = boundary(s, lo);
        if b == lo {
            return a + b;
        }
        let end = b + s[b..].graphemes(true).next().unwrap().len();
        a + if x < (self.measure(&s[..b]) + self.measure(&s[..end])) * 0.5 {
            b
        } else {
            end
        }
    }
    fn origin(&self, text: &str, b: usize) -> f32 {
        if self.lines.is_empty() {
            self.left - (self.x(text, 0, b) + 2. - self.width).max(0.)
        } else {
            self.left
        }
    }
    fn hit(&self, text: &str, caret: usize, scroll: f32, x: f32, y: f32) -> usize {
        let n =
            (((y - self.top + scroll) / self.style.line).floor() as usize).min(self.count() - 1);
        self.nearest(text, n, x - self.origin(text, caret))
    }
    fn point(&self, text: &str, caret: usize, scroll: f32, b: usize) -> (f32, f32) {
        let n = self.row(b);
        (
            (self.origin(text, caret) + self.x(text, n, b))
                .clamp(self.left, self.left + self.width - 1.5),
            self.top + n as f32 * self.style.line - scroll,
        )
    }
    fn max_scroll(&self) -> f32 {
        (self.count() as f32 * self.style.line - (self.bottom - self.top)).max(0.)
    }
    pub fn reveal(&self, caret: usize, scroll: &mut f32) {
        let y = self.row(caret) as f32 * self.style.line;
        *scroll = scroll
            .min(y)
            .max(y + self.style.line - (self.bottom - self.top))
            .clamp(0., self.max_scroll());
    }
    pub fn contains(&self, x: f32, y: f32) -> bool {
        x >= self.left - 18.
            && x <= self.left + self.width + 15.
            && y >= self.top - 15.
            && y < self.bottom + 15.
    }
}

pub(crate) fn boundary(s: &str, b: usize) -> usize {
    if b >= s.len() {
        return s.len();
    }
    let at = s.floor_char_boundary(b);
    if at == 0 {
        return 0;
    }
    // Include the next scalar: the prefix alone may cut a cluster in half.
    s[..s.ceil_char_boundary(at + 1)]
        .grapheme_indices(true)
        .next_back()
        .unwrap()
        .0
}

#[derive(Clone, Copy)]
struct Contact {
    start: Instant,
    x: f32,
    y: f32,
    anchor: Option<usize>,
    dragging: bool,
    offset: (f32, f32),
}

#[derive(Default)]
pub struct Gestures {
    contact: Option<Contact>,
    taps: Option<(Instant, f32, f32, u8)>,
    pad: Option<(f32, f32)>,
    anchor: Option<usize>,
    focus: Option<usize>,
    lens: fp::spring::Motion,
    edge_time: Option<Instant>,
}

impl Gestures {
    pub fn cancel(&mut self) {
        *self = Self::default();
    }
    pub fn caret(&self, e: &Editor) -> usize {
        let r = e.selection();
        self.focus
            .filter(|&at| at == r.start || at == r.end)
            .unwrap_or(r.end)
    }
    pub fn waiting(&self) -> Option<Duration> {
        if self.lens.moving() || self.edge_time.is_some() {
            return Some(Duration::ZERO);
        }
        self.contact
            .filter(|c| !c.dragging)
            .map(|c| PRESS.saturating_sub(c.start.elapsed()))
    }
    pub fn dragging(&self) -> bool {
        self.contact.is_some_and(|c| c.dragging)
    }
    pub fn tracking(&self) -> bool {
        self.contact.is_some()
    }
    fn magnify(&mut self, on: bool) {
        let to = if on { 1. } else { 0. };
        if fp::look().settings.is("reduce", "on") {
            self.lens.set(to)
        } else {
            self.lens.aim(to)
        }
    }
    fn select(&mut self, e: &mut Editor, text: &str, anchor: Option<usize>, at: usize) {
        let origin = anchor.unwrap_or(at);
        e.select(text, origin.min(at)..origin.max(at));
        self.focus = Some(at);
    }
    pub fn menu(&self, l: &Layout, e: &Editor, text: &str, scroll: f32) {
        let r = e.selection();
        let (x, y) = l.point(text, self.caret(e), scroll, r.start);
        let (end, z) = l.point(text, self.caret(e), scroll, r.end);
        let (left, right) = if y == z {
            (x, end + 2.)
        } else {
            (l.left, l.left + l.width)
        };
        let t = y.max(l.top);
        // For a selection filling the viewport, hang the pill below the
        // first visible line instead of covering the keyboard or bottom bar.
        let mut b = (z + l.style.line).min(l.bottom);
        if t < 93. && b + 69. > l.bottom && z > y {
            b = (t + l.style.line).min(l.bottom);
        }
        if b > t {
            e.menu(text, l.policy, fp::bounds(left, t, right - left, b - t));
        }
    }
    pub fn pad(&mut self, l: &Layout, e: &mut Editor, text: &str, scroll: &mut f32, event: Pad) {
        if l.policy == Policy::ReadOnly {
            return;
        }
        match event {
            Pad::Begin => {
                self.taps = None;
                self.anchor = None;
                let pos = self.caret(e);
                let row = l.row(pos);
                self.pad = Some((l.x(text, row, pos), row as f32));
                self.select(e, text, None, pos);
            }
            Pad::Anchor if self.pad.is_some() => {
                self.anchor.get_or_insert(self.caret(e));
            }
            Pad::Move(dx, dy) => {
                let Some((x, y)) = self.pad else { return };
                let line = (y + dy / l.style.line).clamp(0., (l.count() - 1) as f32);
                let n = line.round() as usize;
                let x = (x + dx).max(0.);
                let pos = l.nearest(text, n, x);
                // Preserve the desired column across shorter rows.
                self.pad = Some((
                    if dx == 0. {
                        x
                    } else {
                        x.min(l.x(text, n, usize::MAX))
                    },
                    line,
                ));
                self.select(e, text, self.anchor, pos);
                l.reveal(pos, scroll);
            }
            Pad::End => {
                self.pad = None;
                self.anchor = None;
                if !e.selection().is_empty() {
                    self.menu(l, e, text, *scroll)
                }
            }
            _ => {}
        }
    }

    /// A pending press can be taken back by a scroll. Only handles and
    /// recognized holds capture motion. Return true while the control owns it.
    pub fn touch(
        &mut self,
        l: &Layout,
        e: &mut Editor,
        text: &str,
        scroll: &mut f32,
        kind: u16,
        x: f32,
        y: f32,
        now: Instant,
    ) -> bool {
        if kind == TOUCH_DOWN {
            let range = e.selection();
            let mut c = Contact {
                start: now,
                x,
                y,
                anchor: None,
                dragging: false,
                offset: (0., 0.),
            };
            // A third tap inside a short word can also hit one of its handles.
            let third = self.taps.is_some_and(|(t, a, b, n)| {
                n == 2 && now.saturating_duration_since(t) <= MULTI && (a - x).hypot(b - y) < 24.
            });
            if !range.is_empty() && !third {
                let mut best = 19.;
                for (b, other, side) in [
                    (range.start, range.end, 0.),
                    (range.end, range.start, l.style.line),
                ] {
                    let (cx, cy) = l.point(text, self.caret(e), *scroll, b);
                    let d = (x - cx).hypot(y - cy - side);
                    if d < best && cy + l.style.line >= l.top && cy <= l.bottom {
                        best = d;
                        c.anchor = Some(other);
                        c.offset = (cx - x, cy + l.style.line * 0.5 - y);
                        c.dragging = true;
                        self.focus = Some(b);
                    }
                }
            }
            if !c.dragging && !l.contains(x, y) {
                self.contact = None;
                self.taps = None;
                return false;
            }
            self.contact = Some(c);
            if c.dragging {
                self.magnify(true)
            }
            return c.dragging;
        }
        let Some(mut c) = self.contact else {
            return false;
        };
        if !c.dragging && (x - c.x).hypot(y - c.y) > 9. {
            self.contact = None;
            self.taps = None;
            return false;
        }
        if kind == TOUCH_MOVE {
            if c.dragging {
                c.x = x;
                c.y = y;
                self.contact = Some(c);
                self.drag(l, e, text, scroll, now);
            }
            return c.dragging;
        }
        if kind != TOUCH_UP {
            return false;
        }
        self.contact = None;
        self.edge_time = None;
        if c.dragging {
            self.magnify(false);
            self.taps = None;
            self.menu(l, e, text, *scroll);
        } else {
            let n = self
                .taps
                .filter(|&(t, a, b, _)| {
                    now.saturating_duration_since(t) <= MULTI && (a - x).hypot(b - y) < 24.
                })
                .map_or(1, |v| v.3 % 3 + 1);
            self.taps = Some((now, x, y, n));
            let pos = l.hit(text, self.caret(e), *scroll, x, y);
            let again = pos == self.caret(e) && e.selection().is_empty();
            self.focus = None;
            match n {
                2 => e.word(text, pos),
                3 => {
                    let a = text[..pos].rfind(['\n', '\r']).map_or(0, |v| v + 1);
                    let b = text[pos..]
                        .find(['\r', '\n'])
                        .map_or(text.len(), |v| v + pos);
                    e.select(text, a..b);
                }
                _ => e.select(text, pos..pos),
            }
            if n > 1 || (again && l.policy != Policy::ReadOnly) {
                self.menu(l, e, text, *scroll)
            }
        }
        true
    }
    fn drag(&mut self, l: &Layout, e: &mut Editor, text: &str, scroll: &mut f32, now: Instant) {
        let c = self.contact.unwrap();
        let (x, y) = (c.x + c.offset.0, c.y + c.offset.1);
        let speed = ((y - l.bottom + EDGE).max(0.) - (l.top + EDGE - y).max(0.)).clamp(-EDGE, EDGE);
        let dt = self.edge_time.take().map_or(0., |t| {
            now.saturating_duration_since(t).as_secs_f32().min(0.05)
        });
        if (speed < 0. && *scroll > 0.) || (speed > 0. && *scroll < l.max_scroll()) {
            *scroll = (*scroll + speed * 14. * dt).clamp(0., l.max_scroll());
            self.edge_time = Some(now);
        }
        let at = l.hit(
            text,
            self.caret(e),
            *scroll,
            x,
            y.clamp(l.top, l.bottom - 1.),
        );
        self.select(e, text, c.anchor, at);
    }
    pub fn tick(
        &mut self,
        l: &Layout,
        e: &mut Editor,
        text: &str,
        scroll: &mut f32,
        now: Instant,
    ) -> bool {
        let mut dirty = self.lens.moving();
        if dirty {
            self.lens
                .advance(now, &fp::spring::spring(0.19, 0.87), 0.005)
        }
        if let Some(mut c) = self.contact {
            if !c.dragging && now.saturating_duration_since(c.start) >= PRESS {
                c.dragging = true;
                let at = l.hit(text, self.caret(e), *scroll, c.x, c.y);
                if l.policy == Policy::ReadOnly {
                    e.word(text, at);
                    self.focus = None;
                    c.anchor = Some(e.selection().start);
                } else {
                    self.select(e, text, None, at)
                }
                self.contact = Some(c);
                self.magnify(true);
                fp::feel::haptic("tick");
                dirty = true;
            }
            if self.edge_time.is_some() {
                self.drag(l, e, text, scroll, now);
                dirty = true
            }
        }
        dirty
    }

    /// Painting and hit testing share the same line ranges and metrics.
    pub fn draw(
        &self,
        cv: &mut Canvas,
        l: &Layout,
        e: &Editor,
        text: &str,
        scroll: f32,
        ink: u32,
        focused: bool,
    ) {
        let range = e.selection();
        let caret = text.floor_char_boundary(self.caret(e));
        let h = l.style.line;
        let first = (scroll / h).floor() as usize;
        let clip = cv.clip();
        let origin = l.origin(text, caret);
        cv.set_clip(clip.intersect(fp::bounds(l.left, l.top, l.width, l.bottom - l.top)));
        for n in first..l.count() {
            let y = l.top + h * n as f32 - scroll;
            if y >= l.bottom {
                break;
            }
            let (a, b) = l.line(text, n);
            if range.end > a
                && (range.start < b || (range.start == b && text[b..].starts_with('\n')))
                && !range.is_empty()
            {
                let x = origin + l.x(text, n, range.start);
                let right = if range.end > b {
                    l.left + l.width
                } else {
                    origin + l.x(text, n, range.end)
                };
                cv.round_rect_alpha(fp::bounds(x, y, (right - x).max(2.), h), 2., ink, 0.17);
            }
            l.fonts
                .label(cv, l.style, &l.display(&text[a..b]), origin, y, ink);
        }
        cv.set_clip(clip);
        let (x, y) = l.point(text, caret, scroll, caret);
        if focused
            && range.is_empty()
            && l.policy != Policy::ReadOnly
            && y + h > l.top
            && y < l.bottom
        {
            cv.fill(
                fp::bounds(x, y.max(l.top), 1.5, (y + h).min(l.bottom) - y.max(l.top)),
                ink,
            );
        }
        if !range.is_empty() && self.pad.is_none() {
            for (b, side) in [(range.start, 0.), (range.end, h)] {
                let (cx, cy) = l.point(text, caret, scroll, b);
                if cy < l.top - 1. || cy + h > l.bottom + 1. {
                    continue;
                }
                cv.fill(fp::bounds(cx, cy, 1.5, h), ink);
                cv.circle(
                    (cx + 0.75) * fp::SCALE,
                    (cy + side) * fp::SCALE,
                    4.5 * fp::SCALE,
                    ink,
                );
            }
        }
        if self.lens.value > 0.01 && l.policy != Policy::Password {
            let n = l.row(caret);
            let (a, b) = l.line(text, n);
            let k = self.lens.value.min(1.);
            // Recompose the lines in the lens so the magnified type is sharp.
            // The focus stays on the insertion point even when the lens is
            // constrained against a screen edge.
            let w = 124. * (0.82 + 0.18 * k);
            let cx = x.clamp(w / 2. + 8., 352. - w / 2.);
            let cy = (y - 61.).max(76.);
            let r = fp::bounds(cx - w / 2., cy - 37., w, 74.);
            let radius = studio::KEY_RADIUS * fp::SCALE;
            cv.round_rect_alpha(
                fp::bounds(cx - w / 2. - 1., cy - 37., w + 2., 76.),
                radius + 2.,
                studio::INK,
                0.12 * k,
            );
            cv.round_rect_alpha(r, radius, studio::TILE, k);
            cv.set_clip(clip.intersect(fp::bounds(cx - w / 2. + 8., cy - 30., w - 16., 60.)));
            let big = Style {
                size: l.style.size * 1.24,
                line: l.style.line * 1.24,
                ..l.style
            };
            let dx = l.fonts.width(big, &l.display(&text[a..caret.clamp(a, b)]));
            let color = crate::mix(studio::TILE, studio::INK, k);
            for row in n.saturating_sub(1)..=(n + 1).min(l.count() - 1) {
                let (a, b) = l.line(text, row);
                let y = cy + (row as f32 - n as f32 - 0.5) * big.line;
                let width = |end: usize| l.fonts.width(big, &l.display(&text[a..end.clamp(a, b)]));
                if !range.is_empty() && range.start < b && range.end > a {
                    let left = width(range.start);
                    cv.round_rect_alpha(
                        fp::bounds(cx - dx + left, y, width(range.end) - left, big.line),
                        0.,
                        color,
                        0.17,
                    );
                }
                l.fonts
                    .label(cv, big, &l.display(&text[a..b]), cx - dx, y, color);
            }
            cv.fill(fp::bounds(cx, cy - big.line / 2., 1.8, big.line), color);
            cv.set_clip(clip);
        }
    }
}

/// Preserve spaces and never split an extended grapheme at a soft break.
pub fn wrap(f: &Typography, style: Style, text: &str, width: f32) -> Vec<(usize, usize)> {
    let mut lines = vec![];
    let mut start = 0;
    let mut space = None;
    for (i, g) in text.grapheme_indices(true) {
        if matches!(g, "\n" | "\r" | "\r\n") {
            lines.push((start, i));
            start = i + g.len();
            space = None;
        } else {
            if i > start && f.width(style, &text[start..i + g.len()]) > width {
                let end = space.take().unwrap_or(i);
                lines.push((start, end));
                start = end;
                if i > start && f.width(style, &text[start..i + g.len()]) > width {
                    lines.push((start, i));
                    start = i;
                }
            }
            if g == " " {
                space = Some(i + 1)
            }
        }
    }
    lines.push((start, text.len()));
    lines
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keyboard::{Key, Keyboard};
    #[test]
    fn clusters_survive_wrap_delete_and_selection() {
        let s = "a👩🏾‍💻e\u{301}🇨🇦";
        let mut e = Editor::default();
        let mut k = Keyboard::default();
        let mut t = s.to_string();
        e.reset(&t);
        for expected in ["a👩🏾‍💻e\u{301}", "a👩🏾‍💻", "a", ""] {
            assert!(e.press(&mut k, Key::Back, &mut t, 512));
            assert_eq!(t, expected);
        }
        let f = Typography::load();
        let rows = wrap(&f, studio::text_style(), s, 2.);
        assert_eq!(
            rows.iter().map(|&(a, b)| &s[a..b]).collect::<Vec<_>>(),
            s.graphemes(true).collect::<Vec<_>>()
        );
        for b in 1..16 {
            assert_eq!(boundary(s, b), 1)
        }
        e.select(s, 4..16);
        assert_eq!(&s[e.selection()], "👩🏾‍💻");
        e.word("café, prêt", 2);
        assert_eq!(e.selection(), 0..5);
    }
    #[test]
    fn read_only_hold_selects_without_a_caret_and_password_display_is_masked() {
        let f = Typography::load();
        let mut l = Layout::studio_search(&f, 150.);
        let mut g = Gestures::default();
        let mut e = Editor::default();
        let mut scroll = 0.;
        let text = "first café";
        l.policy = Policy::ReadOnly;
        let t = Instant::now();
        g.touch(&l, &mut e, text, &mut scroll, TOUCH_DOWN, 70., 177., t);
        g.tick(&l, &mut e, text, &mut scroll, t + PRESS);
        assert_eq!(&text[e.selection()], "first");
        g.pad(&l, &mut e, text, &mut scroll, Pad::Begin);
        assert_eq!(&text[e.selection()], "first");
        assert_eq!(l.display("a\nb"), "a b");
        l.policy = Policy::Password;
        assert_eq!(l.display("e\u{301}👩🏾‍💻"), "••");
    }

    #[test]
    fn pad_reverses_across_lines_and_does_not_coast() {
        let f = Typography::load();
        let mut g = Gestures::default();
        let mut e = Editor::default();
        let text = "first\nsecond\nthird";
        let l = Layout {
            lines: &[(0, 5), (6, 12), (13, 18)],
            ..Layout::studio_search(&f, 150.)
        };
        e.select(text, 6..6);
        let mut scroll = 0.;
        for p in [Pad::Begin, Pad::Anchor, Pad::Move(0., -20.)] {
            g.pad(&l, &mut e, text, &mut scroll, p)
        }
        assert_eq!(e.selection(), 0..6);
        assert_eq!(g.caret(&e), 0);
        g.pad(&l, &mut e, text, &mut scroll, Pad::Move(0., 40.));
        assert_eq!(e.selection(), 6..13);
        assert_eq!(g.caret(&e), 13);
        assert_eq!(scroll, 40.);
        g.pad(&l, &mut e, text, &mut scroll, Pad::End);
        assert_eq!(g.waiting(), None);
    }
    #[test]
    fn taps_hold_handles_and_stationary_edge_scroll() {
        let f = Typography::load();
        let text = "first word\nsecond\nthird\nfourth";
        let mut g = Gestures::default();
        let mut e = Editor::default();
        let l = Layout {
            lines: &[(0, 10), (11, 17), (18, 23), (24, 30)],
            bottom: 207.,
            ..Layout::studio_search(&f, 150.)
        };
        let mut scroll = 0.;
        let t = Instant::now();
        for n in 0..3 {
            for k in [TOUCH_DOWN, TOUCH_UP] {
                g.touch(
                    &l,
                    &mut e,
                    text,
                    &mut scroll,
                    k,
                    78.,
                    177.,
                    t + Duration::from_millis(n * 100),
                );
            }
            if n == 1 {
                assert_eq!(e.selection(), 0..5);
            }
        }
        assert_eq!(e.selection(), 0..10);
        assert!(g.touch(&l, &mut e, text, &mut scroll, TOUCH_DOWN, 58., 167., t));
        assert!(g.touch(&l, &mut e, text, &mut scroll, TOUCH_MOVE, 104., 228., t));
        g.tick(&l, &mut e, text, &mut scroll, t + Duration::from_millis(50));
        assert!(scroll > 0.);
        assert!(e.selection().end > 10);
        assert_eq!(e.selection().start, 10);
        g.cancel();
        e.reset(text);
        g.touch(&l, &mut e, text, &mut scroll, TOUCH_DOWN, 70., 180., t);
        assert!(!g.tick(
            &l,
            &mut e,
            text,
            &mut scroll,
            t + PRESS - Duration::from_millis(1)
        ));
        assert!(g.tick(&l, &mut e, text, &mut scroll, t + PRESS));
        assert!(g.dragging());
        g.cancel();
        assert!(g.waiting().is_none());
    }
}
