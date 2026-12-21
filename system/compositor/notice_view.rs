//! Studio alert geometry, hit regions and paint. The hand and the timer never
//! reason about pixels here. A single presentation frame drives paint and hit testing.
use super::motion::Target;
use super::{ui, Hardware, Pen, Rect, BAND_H, W};
#[cfg(any(band_over_app, target_pointer_width = "64"))]
use ui::prompt_type;

const TILE: u32 = 0xfff0f0f0;
const DOWN: u32 = 0xffe0e0e0;
const INK: u32 = 0xff000000;
const SOFT: u32 = 0xff575757;
const SAFE: u32 = BAND_H + 12;
const LEFT: u32 = 40;
const RIGHT: u32 = W - LEFT;
const TEXT: u32 = LEFT + 112;
const KEY: u32 = 120;
const GAP: u32 = 16;

#[derive(Clone, Copy, Default, PartialEq)]
struct Line {
    bytes: [u8; 32],
    len: usize,
}
impl Line {
    fn fit(text: &[u8], max: u32, big: bool, last: bool) -> Self {
        let mut line = Self::default();
        let mut n = 0;
        while n < text.len().min(32) && width(&text[..=n], big) <= max {
            n += 1;
        }
        if n < text.len() && !last {
            if let Some(space) = text[..n].iter().rposition(|b| *b == b' ') {
                n = space.max(1);
            }
        }
        line.bytes[..n].copy_from_slice(&text[..n]);
        if n < text.len() && last {
            while n > 0 && (n > 29 || width(&text[..n], big) + width(b"...", big) > max) {
                n -= 1;
            }
            line.bytes[n..n + 3].copy_from_slice(b"...");
            n += 3;
        }
        line.len = n;
        line
    }
    fn text(&self) -> &[u8] {
        &self.bytes[..self.len]
    }
}

#[cfg(any(band_over_app, target_pointer_width = "64"))]
fn face(big: bool) -> prompt_type::Face {
    prompt_type::face(if big { 0 } else { 1 })
}

fn width(text: &[u8], big: bool) -> u32 {
    #[cfg(any(band_over_app, target_pointer_width = "64"))]
    {
        face(big).width(text).div_ceil(16)
    }
    #[cfg(not(any(band_over_app, target_pointer_width = "64")))]
    {
        text.len() as u32 * if big { 30 } else { 24 }
    }
}

fn label<B: Hardware>(p: &mut Pen<B>, x: u32, top: i32, text: &[u8], big: bool, ink: u32) {
    if top >= p.clip.y1 as i32 || top + 46 <= p.clip.y0 as i32 {
        return;
    }
    #[cfg(any(band_over_app, target_pointer_width = "64"))]
    face(big).print(p, x as i32 * 16, top.max(0) as u32, text, ink, 256);
    #[cfg(not(any(band_over_app, target_pointer_width = "64")))]
    p.text(x, (top + 6).max(0) as u32, text, if big { 5 } else { 4 }, ink);
}

fn string(bytes: &[u8]) -> &[u8] {
    bytes.split(|b| *b == 0).next().unwrap_or_default()
}

#[derive(Clone, Copy, Default, PartialEq)]
pub struct Layout {
    title: Line,
    count: Line,
    short: Line,
    lines: [Line; 8],
    n: u32,
    icon: Option<&'static [u16; 9]>,
    large: bool,
}

#[allow(dead_code)]
#[path = "../../apps/lib/violet/src/faceplate/art.rs"]
mod art;

impl Layout {
    pub(super) fn new(note: &super::Note) -> Self {
        let large = note.large;
        let mut out = Self { large, ..Self::default() };
        let mut name = [0; 30];
        let prefix: &[u8] = if note.installed { b"Installed " } else { b"" };
        name[..prefix.len()].copy_from_slice(prefix);
        name[prefix.len()..prefix.len() + 20].copy_from_slice(&note.title);
        let mut mark = string(&note.mark);
        mark = match mark {
            b"bitchat" => b"messages",
            b"ladybird" => b"browser",
            _ => mark,
        };
        if !note.installed {
            out.icon = art::small(core::str::from_utf8(mark).unwrap_or(""));
        }
        let mut digits = [0; 20];
        let trailing: &[u8] = if note.count > 1 {
            super::trusted::dec(note.count as u64, &mut digits)
        } else {
            b"now"
        };
        out.count = Line::fit(trailing, 100, large, true);
        out.title = Line::fit(string(&name), RIGHT - TEXT - 60 - width(trailing, large), true, true);
        let mut body = string(&note.text);
        out.short = Line::fit(body, RIGHT - TEXT - 44, large, true);
        for i in 0..out.lines.len() {
            if body.is_empty() {
                break;
            }
            let line = Line::fit(body, RIGHT - TEXT - 36, large, i == out.lines.len() - 1);
            out.lines[i] = line;
            out.n += 1;
            body = &body[line.len.min(body.len())..];
            while body.first() == Some(&b' ') {
                body = &body[1..];
            }
        }
        out
    }
    fn leading(&self) -> u32 {
        if self.large {
            46
        } else {
            40
        }
    }
    pub fn compact(&self) -> u32 {
        if self.large {
            154
        } else {
            136
        }
    }
    fn buttons(&self) -> u32 {
        72 + self.leading() * self.n.max(1) + 20
    }
    pub fn extra(&self) -> u32 {
        self.buttons() + if self.large { KEY * 2 + GAP } else { KEY } + 20 - self.compact()
    }
}

#[derive(Clone, Copy, PartialEq)]
pub struct Frame {
    pub rect: Rect,
    top: i32,
    height: u32,
    pub layout: Layout,
    pressed: Target,
}

impl Default for Frame {
    fn default() -> Self {
        Self {
            rect: Rect::default(),
            top: 0,
            height: 0,
            layout: Layout::default(),
            pressed: Target::Outside,
        }
    }
}

impl Frame {
    pub fn new(layout: Layout, motion: &super::motion::Motion) -> Self {
        let top = SAFE as i32 + 8 + motion.offset();
        let height = layout.compact() + motion.extra();
        let rect = Rect::new(
            LEFT,
            top.max(SAFE as i32) as u32,
            RIGHT,
            (top + height as i32).max(SAFE as i32) as u32,
        );
        Self {
            rect,
            top,
            height,
            layout,
            pressed: motion.pressed(),
        }
    }
    fn button(&self, target: Target) -> Rect {
        let first = target == Target::Open;
        let vertical = self.layout.large;
        let y = self.top + self.layout.buttons() as i32 + if !first && vertical { (KEY + GAP) as i32 } else { 0 };
        if y < 0 {
            return Rect::default();
        }
        let left = if vertical || first { LEFT + 20 } else { W / 2 + GAP / 2 };
        let right = if vertical || !first { RIGHT - 20 } else { W / 2 - GAP / 2 };
        Rect::new(left, y as u32, right, y as u32 + KEY)
    }
    pub fn hit(&self, x: i32, y: i32) -> Target {
        if !self.rect.contains(x, y) {
            return Target::Outside;
        }
        for t in [Target::Open, Target::Dismiss] {
            let r = self.button(t);
            if r.y0 >= SAFE && r.y1 + 8 <= self.rect.y1 && r.contains(x, y) {
                return t;
            }
        }
        if self.height > self.layout.compact() && y >= self.top + self.layout.buttons() as i32 - 8 {
            Target::Outside
        } else {
            Target::Body
        }
    }

    pub fn row<B: Hardware>(&self, p: &mut Pen<B>, y: u32) {
        if y < self.rect.y0 || y >= self.rect.y1 {
            return;
        }
        let l = &self.layout;
        let added = self.height - l.compact();
        let radius = (l.compact() / 2).saturating_sub(added / 3).max(54);
        let dy = (y as i32 - self.top) as u32;
        let tile = if self.pressed == Target::Body { DOWN } else { TILE };
        round_row(p, y, LEFT, RIGHT, dy, self.height, radius, tile);
        let top = self.top + ((l.compact() - 84) / 2).saturating_sub(added / 4).max(20) as i32;
        let iy = y as i32 - top - 10;
        if let Some(rows) = l.icon {
            // Studio's nine-dot picture at 2x, first column in the low bit.
            if (0..63).contains(&iy) {
                let bits = rows[iy as usize / 7];
                let r = (iy % 7) as u32;
                for col in 0..9 {
                    if bits & (1 << col) != 0 && r < 6 {
                        let x = LEFT + 31 + col * 7;
                        round_row(p, y, x, x + 6, r, 6, 3, INK);
                    }
                }
            }
        } else if (0..64).contains(&iy) {
            round_row(p, y, LEFT + 30, LEFT + 94, iy as u32, 64, 32, INK);
            let initial = &l.title.text()[..l.title.len.min(1)];
            label(p, LEFT + 62 - width(initial, true) / 2, top + 20, initial, true, TILE);
        }
        label(p, TEXT, top, l.title.text(), true, INK);
        label(
            p,
            RIGHT - 42 - width(l.count.text(), l.large),
            top + 2,
            l.count.text(),
            l.large,
            SOFT,
        );
        let body = top + 44;
        if added < 12 {
            label(p, TEXT, body, l.short.text(), l.large, SOFT);
        } else {
            for i in 0..l.n {
                let at = body + (l.leading() * i) as i32;
                if y + 14 < self.rect.y1 {
                    label(p, TEXT, at, l.lines[i as usize].text(), l.large, SOFT);
                }
            }
        }
        for t in [Target::Open, Target::Dismiss] {
            let r = self.button(t);
            if y < r.y0 || y >= r.y1 || y + 20 >= self.rect.y1 {
                continue;
            }
            let open = t == Target::Open;
            let ink = if open { TILE } else { INK };
            let fill = match (open, self.pressed == t) {
                (true, true) => SOFT,
                (true, false) => INK,
                (false, true) => DOWN,
                _ => 0xffffffff,
            };
            round_row(p, y, r.x0, r.x1, y - r.y0, KEY, KEY / 2, fill);
            let text: &[u8] = if open { b"Open" } else { b"Dismiss" };
            label(p, (r.x0 + r.x1 - width(text, true)) / 2, (r.y0 + 38) as i32, text, true, ink);
        }
    }
}

fn round_row<B: Hardware>(p: &mut Pen<B>, y: u32, left: u32, right: u32, dy: u32, height: u32, radius: u32, colour: u32) {
    let d = (radius as f32 - dy.min(height - 1 - dy) as f32 - 0.5).max(0.);
    let inset = radius as f32 - ui::sqrtf((radius * radius) as f32 - d * d);
    let dx = inset as u32;
    if let Some((_, row)) = p.span(y, left + dx + 1, right - dx - 1) {
        row.fill(colour);
    }
    for x in [left + dx, right - dx - 1] {
        if let Some(pixel) = p.px(x as i32, y as i32) {
            *pixel = ui::mix(*pixel, colour, 1.0 - (inset - dx as f32));
        }
    }
}
