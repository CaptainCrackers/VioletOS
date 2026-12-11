//! Edit mode's one movement (Round 24, os/shell.js › glide; interactions.resize): when a tile
//! is given another size, or one goes into the bin, every tile goes from where it was to where
//! it now stands on one curve, x(t) = 1 − e^(−t / 0.085 s) cut off at 0.6 s. A tile whose
//! size changes is not stretched: its box goes from its old width and height to the new ones,
//! its inside laid out for that box each frame, its name and picture in their corners; it lies
//! over the others and holds still. The others go on trembling while they glide.
//!
//! What it costs (Home is drawn by the processor): a tile that only moves is drawn once, at
//! the start, or taken from edit mode's still picture where it stood in it; each frame its
//! pixels are set at its place of the moment and the tremble turns them (tremble.rs), as it
//! does every frame of edit mode. Only a tile that changes its size is drawn anew each frame.
use std::collections::HashMap;
use std::time::Instant;

use crate::bento::Home;
use crate::ui::State;
use violet::{Canvas, Rect};

/// Edit mode's still picture (Home drawn once without the tremble) and where each tile stands
/// in it, by name: the tiles of a glide are taken from it.
pub struct Still {
    pub canvas: Canvas,
    pub rects: HashMap<String, Rect>,
}

/// The canvases a glide draws into, kept from one glide to the next (two of the screen's
/// size: allocating them at the start of a glide would cost its first frame); and the tiles'
/// canvases of glides that are over, for the next one's tiles (a tile's canvas new at every
/// exchange, the whole screen's worth of them, cost the frame of the exchange on the phone:
/// fresh memory is found page by page as it is first written).
///
/// Every canvas edit mode needs is made ahead, one a frame while Home is at rest (`prepare`):
/// the base, a still picture's, and one for every tile and one grown tile of each size. Made
/// as a tile was first picked up or exchanged, edit mode's first carry took 4 MB of fresh
/// memory in a frame or two.
#[derive(Default)]
pub struct Stage {
    base: Option<Canvas>,
    flat: Option<Canvas>,
    spare: Vec<Canvas>,
    /// canvases of the screen's size: for edit mode's still picture, and for Home under the
    /// key at the foot as it goes down
    screens: Vec<Canvas>,
    /// the base is the ground alone over this area, in this tone (laid again only if not)
    plain: Option<(Rect, u32)>,
}

/// The most kept for the next glide: tiles' canvases worth two screens.
const SPARE: usize = 2 * violet::W * violet::H;
/// The canvases of the screen's size kept.
const SCREENS: usize = 2;

impl Stage {
    /// A canvas of the screen's size: one kept, or a new one (what it holds is not cleared).
    pub fn screen(&mut self) -> Canvas {
        let mut c = self.screens.pop().unwrap_or_else(|| Canvas::new(violet::W, violet::H));
        c.reset_clip();
        c
    }

    /// A canvas of the screen's size no longer needed: kept for the next.
    pub fn keep_screen(&mut self, c: Canvas) {
        if (c.w, c.h) == (violet::W, violet::H) && self.screens.len() < SCREENS {
            self.screens.push(c);
        } else if (c.w, c.h) != (violet::W, violet::H) {
            self.keep(c);
        }
    }

    /// Make the next canvas edit mode will want, for tiles of the sizes `sizes` (each tile's
    /// width and height): the base, a still picture's, a canvas for every tile and a grown one
    /// of each size. One a call (a canvas made is all its memory written, page by page: on
    /// the phone up to a few ms for the screen's size); true once all are there.
    pub fn prepare(&mut self, sizes: &[(usize, usize)]) -> bool {
        if self.base.is_none() {
            self.base = Some(Canvas::new(violet::W, violet::H));
            self.plain = None;
            return false;
        }
        // (the still picture's: kept in `screens`, or under way as a glide's)
        if self.screens.is_empty() && self.flat.is_none() {
            self.screens.push(Canvas::new(violet::W, violet::H));
            return false;
        }
        let held: usize = self.spare.iter().map(|c| c.w * c.h).sum();
        let mut want: Vec<(usize, usize)> = Vec::new();
        for &(w, h) in sizes {
            if w > 0 && h > 0 {
                // (a tile of a size more than once: as many, and one more for the one carried)
                if !want.contains(&(w, h)) {
                    want.push((w, h));
                    want.push(crate::carry::lifted_size(w, h));
                }
                want.push((w, h));
            }
        }
        for (k, &(w, h)) in want.iter().enumerate() {
            let need = want[..=k].iter().filter(|&&d| d == (w, h)).count();
            if self.spare.iter().filter(|c| (c.w, c.h) == (w, h)).count() < need {
                if held + w * h > SPARE {
                    return true;
                }
                self.spare.push(Canvas::new(w, h));
                return false;
            }
        }
        true
    }

    /// A canvas of `w` × `h` for a tile: one kept, or a new one (what it holds is not cleared).
    pub fn canvas(&mut self, w: usize, h: usize) -> Canvas {
        match self.spare.iter().rposition(|c| (c.w, c.h) == (w, h)) {
            Some(k) => self.spare.swap_remove(k),
            None => Canvas::new(w, h),
        }
    }

    /// A tile's canvas no longer needed: kept for the next.
    pub fn keep(&mut self, mut c: Canvas) {
        if self.spare.iter().map(|c| c.w * c.h).sum::<usize>() + c.w * c.h <= SPARE {
            c.reset_clip();
            self.spare.push(c);
        }
    }
}

pub struct Glide {
    began: Instant,
    /// where each tile was (on the glass, device pixels), by name
    from: HashMap<String, Rect>,
    /// tiles whose size changes, drawn anew every frame over the others
    sized: Vec<String>,
    /// tiles that only move: their pixels
    sprites: HashMap<String, Canvas>,
    /// the tile whose key was touched: its key starts `pulse` times its size
    pulse: Option<String>,
    /// frames, and the time spent drawing them
    pub frames: u32,
    pub drawing: std::time::Duration,
    pub longest: std::time::Duration,
}

/// `a` on its way to `b`, `k` of the way: its top left corner and its width and height.
pub fn between(a: Rect, b: Rect, k: f32) -> Rect {
    let at = |p: i32, q: i32| (p as f32 + (q - p) as f32 * k).round() as i32;
    let (x0, y0) = (at(a.x0, b.x0), at(a.y0, b.y0));
    Rect::new(x0, y0, x0 + at(a.width(), b.width()), y0 + at(a.height(), b.height()))
}

/// Copy `sprite` with its top left at (`x`, `y`) into `out`, within `area`.
pub fn blit(out: &mut Canvas, sprite: &Canvas, x: i32, y: i32, area: Rect) {
    let dst = Rect::new(x, y, x + sprite.w as i32, y + sprite.h as i32).intersect(area);
    if dst.is_empty() {
        return;
    }
    let (sx0, len) = ((dst.x0 - x) as usize, (dst.x1 - dst.x0) as usize);
    for yy in dst.y0..dst.y1 {
        let s = (yy - y) as usize * sprite.w + sx0;
        let d = yy as usize * out.w + dst.x0 as usize;
        out.px[d..d + len].copy_from_slice(&sprite.px[s..s + len]);
    }
}

/// A tile drawn on its own, its box filling a canvas of its size.
pub fn draw_alone(home: &Home, s: &State, i: usize, w: i32, h: i32) -> Option<Canvas> {
    draw_alone_in(home, s, i, Canvas::new(w.max(1) as usize, h.max(1) as usize))
}

/// A tile drawn on its own into `sprite` (a canvas of its size, whatever it held).
pub fn draw_alone_in(home: &Home, s: &State, i: usize, mut sprite: Canvas) -> Option<Canvas> {
    let cell = home.cell(i)?;
    sprite.reset_clip();
    let all = sprite.bounds();
    sprite.fill(all, violet::faceplate::g().chassis);
    home.draw_tile(&mut sprite, s, i, all, cell, all, 1.0);
    Some(sprite)
}

/// The pixels of `r` in `from` (wholly inside it) into a canvas of `stage`'s.
pub fn cut(stage: &mut Stage, from: &Canvas, r: Rect) -> Canvas {
    let (w, h) = (r.width() as usize, r.height() as usize);
    let mut c = stage.canvas(w, h);
    for y in 0..h {
        let at = (r.y0 as usize + y) * from.w + r.x0 as usize;
        c.px[y * w..(y + 1) * w].copy_from_slice(&from.px[at..at + w]);
    }
    c
}

/// Non-tile chrome above the tile grid that lies inside `area`: the always-visible search field,
/// official update card, personal "From your Mac" offer card, and active build card.
fn top_chrome_rects(home: &Home, s: &State, area: Rect) -> [Option<Rect>; 4] {
    if home.searching {
        return [None, None, None, None];
    }
    let field = if crate::bento::bar_always() {
        let r = crate::bento::field()
            .union(crate::bento::mic())
            .offset(0, -violet::faceplate::px(home.scroll))
            .intersect(area);
        (!r.is_empty()).then_some(r)
    } else {
        None
    };
    let update = s
        .update
        .is_some()
        .then(|| home.update_rect().map(|r| r.intersect(area)).filter(|r| !r.is_empty()))
        .flatten();
    let mac_offer = s
        .mac_offer
        .is_some()
        .then(|| home.mac_offer_rect().map(|r| r.intersect(area)).filter(|r| !r.is_empty()))
        .flatten();
    let build = s
        .build
        .is_some()
        .then(|| home.build_rect().map(|r| r.intersect(area)).filter(|r| !r.is_empty()))
        .flatten();
    [field, update, mac_offer, build]
}

fn paint_base(base: &mut Canvas, home: &Home, s: &State, fonts: &violet::Fonts, area: Rect, ground: u32, chrome: [Option<Rect>; 4]) {
    base.set_clip(area);
    base.fill(area, ground);
    for r in chrome.into_iter().flatten() {
        home.draw(base, fonts, s, r);
    }
    base.reset_clip();
}

impl Glide {
    /// The tiles have just taken their new places (`home.cells`); `from` is where each stood
    /// on the glass a moment ago. `still`: edit mode's still picture of that moment, if there
    /// is one; `before`: a glide that is still under way (its tiles are taken over); `now`:
    /// when it begins.
    #[allow(clippy::too_many_arguments)]
    pub fn start(home: &Home, s: &State, fonts: &violet::Fonts, stage: &mut Stage, area: Rect, from: HashMap<String, Rect>, pulse: Option<String>, still: Option<Still>, before: Option<Glide>, now: Instant) -> Glide {
        let mut before = before.map(|g| g.sprites).unwrap_or_default();
        let mut sprites = HashMap::new();
        let mut sized = Vec::new();
        for (i, app) in s.apps.iter().enumerate() {
            // (a tile carried, or coming down where it belongs, is drawn apart over the glide:
            // os/shell.js glide() leaves `.os-lift` out)
            if home.gone.as_deref() == Some(app.name.as_str()) || home.is_apart(&app.name) {
                continue;
            }
            let Some(to) = home.tile_rect(i) else { continue };
            let was = from.get(&app.name).copied().unwrap_or(to);
            if (was.width(), was.height()) != (to.width(), to.height()) {
                sized.push(app.name.clone());
                continue;
            }
            // a tile that is below the glass, or above it, all the way is not seen
            if (was.y0 >= area.y1 && to.y0 >= area.y1) || (was.y1 <= area.y0 && to.y1 <= area.y0) {
                continue;
            }
            let (w, h) = (to.width(), to.height());
            let sprite = match before.remove(&app.name).filter(|c| (c.w as i32, c.h as i32) == (w, h)) {
                Some(c) => Some(c),
                None => match still.as_ref().filter(|st| st.rects.get(&app.name) == Some(&was) && area.intersect(was) == was) {
                    Some(st) => Some(cut(stage, &st.canvas, was)),
                    None => {
                        let c = stage.canvas(w.max(1) as usize, h.max(1) as usize);
                        draw_alone_in(home, s, i, c)
                    }
                },
            };
            if let Some(c) = sprite {
                sprites.insert(app.name.clone(), c);
            }
        }
        // (the last glide's tiles not taken over: their canvases for the next)
        for (_, c) in before.drain() {
            stage.keep(c);
        }
        // the one the finger changed lies over every other
        if let Some(p) = pulse.as_ref() {
            if let Some(k) = sized.iter().position(|n| n == p) {
                let n = sized.remove(k);
                sized.push(n);
            }
        }
        // the ground the tiles move over, plus the always-visible field and any top banner cards
        let (w, h) = (violet::W, violet::H);
        let base = stage.base.get_or_insert_with(|| Canvas::new(w, h));
        let ground = violet::faceplate::g().chassis;
        let chrome = top_chrome_rects(home, s, area);
        let plain = chrome.iter().all(Option::is_none);
        // (the ground alone, as it was laid for the last glide: as it stands)
        if !(plain && stage.plain == Some((area, ground))) {
            paint_base(base, home, s, fonts, area, ground, chrome);
            stage.plain = plain.then_some((area, ground));
        }
        // (the still picture's canvas is drawn into from here on: it is not allocated anew; one
        // not needed, the glide under way having its own, is kept)
        match (stage.flat.is_none(), still.map(|st| st.canvas)) {
            (true, Some(c)) if (c.w, c.h) == (w, h) => stage.flat = Some(c),
            (true, other) => {
                stage.flat = Some(stage.screen());
                if let Some(c) = other {
                    stage.keep_screen(c);
                }
            }
            (false, Some(c)) => stage.keep_screen(c),
            (false, None) => {}
        }
        Glide { began: now, from, sized, sprites, pulse, frames: 0, drawing: Default::default(), longest: Default::default() }
    }

    /// A tile drawn apart until now (carry.rs) has come down in its place: from here on it is
    /// the glide's, where it stands, with its pixels.
    pub fn adopt(&mut self, name: &str, sprite: Canvas) {
        self.from.remove(name);
        self.sized.retain(|n| n != name);
        self.sprites.insert(name.to_string(), sprite);
    }

    /// The tile `name` is picked up while the glide goes on: its pixels, if the glide has them
    /// at the size of `cell` (from here on it is drawn apart, not by the glide).
    pub fn take_sprite(&mut self, name: &str, cell: Rect) -> Option<Canvas> {
        let fits = self.sprites.get(name).is_some_and(|c| (c.w as i32, c.h as i32) == (cell.width(), cell.height()));
        if fits { self.sprites.remove(name) } else { None }
    }

    /// Where the pixels of tile `name` are, if the glide has them (for tests).
    #[cfg(test)]
    pub fn sprite_at(&self, name: &str) -> Option<*const u32> {
        self.sprites.get(name).map(|c| c.px[..].as_ptr())
    }

    /// Home scrolled by `dy` device px while the glide goes on (a carried tile at the edge):
    /// where the tiles set off from moves with it. A tile that was out of sight all the way
    /// when the glide began had no pixels taken: one that comes into view now is drawn on its
    /// own (it was missing from every frame, and from the still picture the glide hands back
    /// at its end, so it stayed missing). The ground under the tiles is laid again for where
    /// Home now stands (the field, when it is always there, scrolls with the tiles).
    #[allow(clippy::too_many_arguments)]
    pub fn shift(&mut self, dy: i32, home: &Home, s: &State, fonts: &violet::Fonts, stage: &mut Stage, area: Rect, now: Instant) {
        if dy == 0 {
            return;
        }
        for r in self.from.values_mut() {
            *r = r.offset(0, dy);
        }
        let k = self.progress(now);
        for (i, app) in s.apps.iter().enumerate() {
            if home.gone.as_deref() == Some(app.name.as_str()) || home.is_apart(&app.name) {
                continue;
            }
            if self.sprites.contains_key(&app.name) || self.sized.contains(&app.name) {
                continue;
            }
            let Some(to) = home.tile_rect(i) else { continue };
            let r = self.from.get(&app.name).map_or(to, |was| between(*was, to, k));
            // (in sight now, or on its way into sight before the glide ends)
            if !r.touches(area) && !to.touches(area) {
                continue;
            }
            let c = stage.canvas(to.width().max(1) as usize, to.height().max(1) as usize);
            if let Some(c) = draw_alone_in(home, s, i, c) {
                self.sprites.insert(app.name.clone(), c);
            }
        }
        let chrome = top_chrome_rects(home, s, area);
        let plain = chrome.iter().all(Option::is_none);
        if !plain || stage.plain.is_none() {
            let ground = violet::faceplate::g().chassis;
            if let Some(base) = stage.base.as_mut() {
                paint_base(base, home, s, fonts, area, ground, chrome);
            }
            stage.plain = plain.then_some((area, ground));
        }
    }

    /// How far along the curve it is.
    pub fn progress(&self, now: Instant) -> f32 {
        crate::foot::expo(now.saturating_duration_since(self.began).as_secs_f32())
    }

    pub fn done(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.began).as_secs_f32() >= violet::faceplate::interactions::resize::DURATION
    }

    /// Where every tile is at `now`, by name (a glide begun now starts from here).
    pub fn rects(&self, home: &Home, s: &State, now: Instant) -> HashMap<String, Rect> {
        let k = self.progress(now);
        let mut out = home.rects(&s.apps);
        for (name, r) in out.iter_mut() {
            if let Some(was) = self.from.get(name) {
                *r = between(*was, *r, k);
            }
        }
        out
    }

    /// One frame into `out` within `area` (the tiles' part of the glass): the tiles at their
    /// places of the moment, trembling (`phases`: each tile's place in the tremble), and the
    /// tiles that change their size over them. When the glide is over, its last frame (the
    /// tiles where they now stand, still) is handed back as edit mode's still picture.
    #[allow(clippy::too_many_arguments)]
    pub fn frame(&mut self, out: &mut Canvas, stage: &mut Stage, home: &Home, s: &State, area: Rect, phases: &[usize], t_ms: f64, now: Instant) -> Option<Still> {
        let drawing = Instant::now();
        let k = self.progress(now);
        let last = self.done(now);
        let (turned, over, rects) = self.lay(stage, home, s, area, phases, k, last)?;
        let flat = stage.flat.as_mut()?;
        crate::tremble::compose(out, flat, &turned, area, t_ms, violet::faceplate::g().chassis);
        if !last {
            let pulse = violet::faceplate::interactions::resize::PULSE;
            for &(_, i, r) in &over {
                if let Some(cell) = home.cell(i) {
                    let key = if self.pulse.as_deref() == Some(s.apps[i].name.as_str()) { pulse + (1.0 - pulse) * k } else { 1.0 };
                    home.draw_tile(out, s, i, r, cell, area, key);
                }
            }
            out.reset_clip();
        }
        let took = drawing.elapsed();
        self.frames += 1;
        self.drawing += took;
        self.longest = self.longest.max(took);
        if last {
            return self.hand_back(stage, rects);
        }
        None
    }

    /// The glide ended at once (edit mode left while it was under way): edit mode's still
    /// picture with every tile where it now stands, as its last frame would have handed it
    /// back, and its tiles' canvases kept.
    pub fn finish(mut self, stage: &mut Stage, home: &Home, s: &State, area: Rect) -> Option<Still> {
        let (_, _, rects) = self.lay(stage, home, s, area, &[], 1.0, true)?;
        self.hand_back(stage, rects)
    }

    /// The tiles' canvases kept, and the still picture handed back with where each tile stands
    /// in it.
    fn hand_back(&mut self, stage: &mut Stage, rects: HashMap<String, Rect>) -> Option<Still> {
        for (_, c) in self.sprites.drain() {
            stage.keep(c);
        }
        let canvas = stage.flat.take()?;
        Some(Still { canvas, rects })
    }

    /// The picture under the tremble, `k` of the way, into the stage's still canvas: the
    /// ground, and the tiles that only move at their places of the moment; `last`, the tiles
    /// whose size changes too, at their new size. Each tile's box in the tremble's order, the
    /// tiles whose size changes (drawn over the tremble while it goes on), and, `last`, where
    /// every tile stands.
    #[allow(clippy::type_complexity, clippy::too_many_arguments)]
    fn lay(&mut self, stage: &mut Stage, home: &Home, s: &State, area: Rect, phases: &[usize], k: f32, last: bool) -> Option<(Vec<Rect>, Vec<(usize, usize, Rect)>, HashMap<String, Rect>)> {
        let (Some(base), Some(flat)) = (stage.base.as_ref(), stage.flat.as_mut()) else { return None };
        // the ground, but where a tile's pixels are set below (the whole of each)
        let mut covered = Vec::with_capacity(self.sprites.len());
        for (i, app) in s.apps.iter().enumerate() {
            if home.gone.as_deref() == Some(app.name.as_str()) || home.is_apart(&app.name) || self.sized.contains(&app.name) {
                continue;
            }
            if let (Some(sprite), Some(to)) = (self.sprites.get(&app.name), home.tile_rect(i)) {
                let r = self.from.get(&app.name).map_or(to, |was| between(*was, to, k));
                covered.push(Rect::new(r.x0, r.y0, r.x0 + sprite.w as i32, r.y0 + sprite.h as i32).intersect(area));
            }
        }
        crate::tremble::copy_around(flat, base, area, &covered);
        let mut turned = vec![Rect::new(0, 0, 0, 0); phases.iter().map(|p| p + 1).max().unwrap_or(0)];
        let mut over = Vec::new();
        let mut rects = HashMap::new();
        for (i, app) in s.apps.iter().enumerate() {
            if home.gone.as_deref() == Some(app.name.as_str()) || home.is_apart(&app.name) {
                continue;
            }
            let Some(to) = home.tile_rect(i) else { continue };
            let r = self.from.get(&app.name).map_or(to, |was| between(*was, to, k));
            // (where each stands, for the still picture the last frame hands back)
            if last {
                rects.insert(app.name.clone(), r);
            }
            if let Some(at) = self.sized.iter().position(|n| *n == app.name) {
                over.push((at, i, r));
            } else if let Some(sprite) = self.sprites.get(&app.name) {
                blit(flat, sprite, r.x0, r.y0, area);
                if let Some(&p) = phases.get(i) {
                    turned[p] = r;
                }
            }
        }
        over.sort_by_key(|o| o.0);
        if last {
            // the still picture of edit mode from here on: every tile in its place
            for &(_, i, r) in &over {
                if let Some(cell) = home.cell(i) {
                    home.draw_tile(flat, s, i, r, cell, area, 1.0);
                    if let Some(&p) = phases.get(i) {
                        turned[p] = r;
                    }
                }
            }
            flat.reset_clip();
        }
        Some((turned, over, rects))
    }
}

/// The size a tile goes into the bin from: the size it was carried at (os.css `.os-lift`).
pub const SWALLOW_FROM: f32 = crate::carry::LIFT;

/// A tile taken off Home with its remove key (faceplate e5e53c9, os/shell.js `[data-rm]`,
/// `interactions.editRemove`): where it stands it shrinks to `to` of its size and fades, its key
/// with it, in `seconds` on cubic-bezier(0.32, 0.72, 0, 1); then the others close up. (Before,
/// a tile let go over the key at the foot went small toward it, into a bin: withdrawn.)
pub struct Swallow {
    pub id: String,
    /// the tile at rest, on its own (its size key on it)
    pub sprite: Canvas,
    /// its middle (device pixels)
    pub from: (f32, f32),
    /// the glide that closes the gap has begun
    pub closed: bool,
}

impl Swallow {
    /// Draw it at `t` seconds after its key was pressed, within `area`; false once it is gone.
    pub fn draw(&self, out: &mut Canvas, t: f32, area: Rect) -> bool {
        use violet::faceplate::interactions::edit_remove;
        let span = edit_remove::SECONDS;
        if t >= span {
            return false;
        }
        let k = crate::remove::curve(t / span);
        let (cx, cy) = self.from;
        let scale = 1.0 + (edit_remove::TO - 1.0) * k;
        let alpha = ((1.0 - k) * 256.0) as u32;
        let (w, h) = (self.sprite.w as f32 * scale, self.sprite.h as f32 * scale);
        let dst = Rect::new((cx - w / 2.0).round() as i32, (cy - h / 2.0).round() as i32, (cx + w / 2.0).round() as i32, (cy + h / 2.0).round() as i32).intersect(area);
        if alpha == 0 {
            return true;
        }
        if !dst.is_empty() {
            let ground = violet::faceplate::g().chassis;
            let (x0, y0) = (cx - w / 2.0, cy - h / 2.0);
            // (the column of the tile each pixel of a row takes, found once for all the rows)
            let sw = self.sprite.w;
            let cols: Vec<usize> = (dst.x0..dst.x1).map(|x| (((x as f32 + 0.5 - x0) / scale) as usize).min(sw - 1)).collect();
            for y in dst.y0..dst.y1 {
                let sy = (((y as f32 + 0.5 - y0) / scale) as usize).min(self.sprite.h - 1);
                let src = &self.sprite.px[sy * sw..(sy + 1) * sw];
                let row = y as usize * out.w + dst.x0 as usize;
                let dst_row = &mut out.px[row..row + cols.len()];
                for (d, &sx) in dst_row.iter_mut().zip(&cols) {
                    let p = src[sx];
                    // (the ground in the tile's corners is not part of it)
                    if p != ground {
                        *d = violet::canvas::mix_w(*d, p, alpha);
                    }
                }
            }
        }
        self.key(out, scale, 1.0 - k, area);
        true
    }

    /// Its remove key, `scale` of its size about the tile's middle and `alpha` of it.
    fn key(&self, out: &mut Canvas, scale: f32, alpha: f32, area: Rect) {
        let (cx, cy) = self.from;
        let tile = Rect::new((cx - self.sprite.w as f32 / 2.0).round() as i32, (cy - self.sprite.h as f32 / 2.0).round() as i32, 0, 0);
        let (mx, my) = crate::remove::middle(tile);
        crate::remove::draw(out, cx + (mx - cx) * scale, cy + (my - cy) * scale, scale, alpha, area);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_box_on_its_way_keeps_its_top_left_and_changes_its_real_size() {
        let _look = violet::faceplate::look::hold_worn();
        let a = Rect::new(48, 760, 710, 1080);
        let b = Rect::new(48, 760, 710, 1420);
        for k in [0.0, 0.3, 0.63, 1.0] {
            let r = between(a, b, k);
            assert_eq!((r.x0, r.y0), (48, 760), "its top and left edges do not move");
            assert_eq!(r.width(), 662);
        }
        assert_eq!(between(a, b, 0.5).height(), 490);
        assert_eq!(between(a, b, 1.0), b);
    }

    /// The tiles' canvases of a glide that is over are the next glide's: an exchange takes no
    /// fresh memory for its tiles (found page by page on the phone as it is first written).
    #[test]
    fn a_glide_takes_its_tiles_canvases_from_the_last_one() {
        let _look = violet::faceplate::look::hold_worn();
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));
        let s = crate::pull::tests::state();
        let mut home = Home::new();
        home.editing = true;
        home.arrange(&s.apps);
        let fonts = violet::Fonts::faceplate();
        let area = Rect::new(0, violet::faceplate::px(crate::bento::FIELD_Y), violet::W as i32, violet::H as i32);
        let mut stage = Stage::default();
        let t0 = Instant::now();
        let mut out = Canvas::new(violet::W, violet::H);
        let mut g = Glide::start(&home, &s, &fonts, &mut stage, area, home.rects(&s.apps), None, None, None, t0);
        let n = g.sprites.len();
        assert!(n > 2, "{n}");
        let theirs: Vec<*const u32> = g.sprites.values().map(|c| c.px[..].as_ptr()).collect();
        let still = g.frame(&mut out, &mut stage, &home, &s, area, &[], 0.0, t0 + std::time::Duration::from_secs(2)).expect("over");
        assert_eq!(stage.spare.len(), n, "its tiles' canvases are kept");
        // the next glide, from the still picture: every tile's canvas is one of those
        let g = Glide::start(&home, &s, &fonts, &mut stage, area, still.rects.clone(), None, Some(still), None, t0);
        assert!(g.sprites.values().all(|c| theirs.contains(&c.px[..].as_ptr())), "a tile's canvas was new");
        assert!(stage.spare.is_empty());
        // a size kept is given again; another is new
        let c = Canvas::new(30, 20);
        let p = c.px[..].as_ptr();
        stage.keep(c);
        assert_eq!(stage.canvas(30, 20).px[..].as_ptr(), p);
        stage.keep(Canvas::new(30, 20));
        assert_eq!((stage.canvas(31, 20).w, stage.spare.len()), (31, 1));
    }

    /// Every canvas edit mode takes as it begins, as a tile is picked up and grows, and as the
    /// others glide at the first exchange is one made ahead (`prepare`, one a call while Home
    /// is at rest): none is fresh memory then (written page by page on the phone, 4 MB of it
    /// at the first exchange).
    #[test]
    fn edit_modes_canvases_are_made_ahead_one_a_call() {
        let _look = violet::faceplate::look::hold_worn();
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));
        let mut s = crate::pull::tests::state();
        s.apps = crate::carrysim::apps();
        let mut home = Home::new();
        home.layout = Default::default();
        home.arrange(&s.apps);
        let fonts = violet::Fonts::faceplate();
        let area = Rect::new(0, violet::faceplate::px(crate::bento::FIELD_Y), violet::W as i32, violet::H as i32);
        let sizes: Vec<(usize, usize)> = (0..s.apps.len()).map(|i| home.tile_rect(i).unwrap()).map(|r| (r.width() as usize, r.height() as usize)).collect();
        let mut stage = Stage::default();
        let mut calls = 1;
        while !stage.prepare(&sizes) {
            calls += 1;
            assert!(calls < 200);
        }
        assert!(calls > sizes.len(), "one canvas a call: {calls}");
        assert!(stage.prepare(&sizes), "all made: nothing more");
        assert!(stage.spare.iter().map(|c| c.w * c.h).sum::<usize>() <= SPARE);
        let made: Vec<*const u32> = stage.spare.iter().chain(&stage.screens).chain(&stage.base).map(|c| c.px[..].as_ptr()).collect();
        let base = stage.base.as_ref().unwrap().px[..].as_ptr();
        let is_made = |c: &Canvas| made.contains(&c.px[..].as_ptr());
        // edit mode begins: its still picture
        home.editing = true;
        let mut canvas = stage.screen();
        assert!(is_made(&canvas));
        home.still = true;
        home.draw(&mut canvas, &fonts, &s, area);
        home.still = false;
        let still = Still { canvas, rects: home.rects(&s.apps) };
        // tile 2 picked up: its pixels, and a canvas to draw it grown in
        let (name, cell) = (s.apps[2].name.clone(), home.tile_rect(2).unwrap());
        let sprite = cut(&mut stage, &still.canvas, cell);
        let (lw, lh) = crate::carry::lifted_size(sprite.w, sprite.h);
        let room = stage.canvas(lw, lh);
        assert!(is_made(&sprite) && is_made(&room), "the carried tile's canvases");
        home.apart.push(name);
        // the first exchange: the others glide
        let g = Glide::start(&home, &s, &fonts, &mut stage, area, home.rects(&s.apps), None, Some(still), None, Instant::now());
        assert!(g.sprites.len() > 5);
        assert!(g.sprites.values().all(is_made), "a gliding tile's canvas was new");
        assert!(stage.flat.as_ref().is_some_and(is_made), "the glide's still picture was new");
        assert_eq!(stage.base.as_ref().unwrap().px[..].as_ptr(), base);
    }

    /// The tile taken off as it would be drawn a pixel at a time: what it draws has to be
    /// this, pixel for pixel.
    fn swallowed_a_pixel_at_a_time(sw: &Swallow, out: &mut Canvas, t: f32, area: Rect) {
        use violet::faceplate::interactions::edit_remove;
        let span = edit_remove::SECONDS;
        if t >= span {
            return;
        }
        let k = crate::remove::curve(t / span);
        let (cx, cy) = sw.from;
        let scale = 1.0 + (edit_remove::TO - 1.0) * k;
        let alpha = ((1.0 - k) * 256.0) as u32;
        if alpha == 0 {
            return;
        }
        let (w, h) = (sw.sprite.w as f32 * scale, sw.sprite.h as f32 * scale);
        let dst = Rect::new((cx - w / 2.0).round() as i32, (cy - h / 2.0).round() as i32, (cx + w / 2.0).round() as i32, (cy + h / 2.0).round() as i32).intersect(area);
        let ground = violet::faceplate::g().chassis;
        let (x0, y0) = (cx - w / 2.0, cy - h / 2.0);
        for y in dst.y0..dst.y1 {
            let sy = (((y as f32 + 0.5 - y0) / scale) as usize).min(sw.sprite.h - 1);
            for x in dst.x0..dst.x1 {
                let sx = (((x as f32 + 0.5 - x0) / scale) as usize).min(sw.sprite.w - 1);
                let p = sw.sprite.px[sy * sw.sprite.w + sx];
                if p == ground {
                    continue;
                }
                let at = y as usize * out.w + x as usize;
                out.px[at] = violet::canvas::mix_w(out.px[at], p, alpha);
            }
        }
        sw.key(out, scale, 1.0 - k, area);
    }

    fn a_tile_to_swallow() -> (Swallow, Canvas) {
        let ground = violet::faceplate::g().chassis;
        let mut sprite = Canvas::new(662, 320);
        sprite.fill(sprite.bounds(), ground);
        sprite.round_rect(Rect::new(0, 0, 662, 320), 24.0, 0xffe8_e4dc);
        for i in 0..3000u32 {
            let (x, y) = ((i * 37 % 662) as usize, (i * 91 % 320) as usize);
            sprite.px[y * 662 + x] = 0xff00_0000 | i.wrapping_mul(2_654_435_761);
        }
        let mut under = Canvas::new(violet::W, violet::H);
        for (i, p) in under.px.iter_mut().enumerate() {
            *p = 0xff00_0000 | (i as u32).wrapping_mul(40503);
        }
        (Swallow { id: "notes".into(), sprite, from: (360.0, 700.0), closed: false }, under)
    }

    /// The tile taken off is drawn, at every moment of its way, as it would be a pixel at a
    /// time, its ground left out and cut off by the area's edges.
    #[test]
    fn a_tile_taken_off_is_the_pixels_it_was() {
        let _look = violet::faceplate::look::hold_worn();
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));
        let (sw, under) = a_tile_to_swallow();
        let span = violet::faceplate::interactions::edit_remove::SECONDS;
        for area in [under.bounds(), Rect::new(0, violet::faceplate::px(crate::bento::FIELD_Y), violet::W as i32, 1300)] {
            for k in 0..=40 {
                let t = span * k as f32 / 40.0;
                let (mut a, mut b) = (Canvas::new(violet::W, violet::H), Canvas::new(violet::W, violet::H));
                a.px.copy_from_slice(&under.px);
                b.px.copy_from_slice(&under.px);
                sw.draw(&mut a, t, area);
                swallowed_a_pixel_at_a_time(&sw, &mut b, t, area);
                assert!(a.px[..] == b.px[..], "at {t} s");
            }
        }
    }

    /// What a frame of the tile going into the bin costs on the Mac (over the tremble), now
    /// and as it was: `cargo test -p home --release -- --ignored --nocapture swallow_frame_time`.
    #[test]
    #[ignore]
    fn swallow_frame_time() {
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));
        let (sw, mut out) = a_tile_to_swallow();
        let span = violet::faceplate::interactions::edit_remove::SECONDS;
        let area = out.bounds();
        for (name, old) in [("now", false), ("as it was", true)] {
            let began = Instant::now();
            let mut n = 0;
            for _ in 0..20 {
                for k in 0..20 {
                    let t = span * k as f32 / 20.0;
                    if old { swallowed_a_pixel_at_a_time(&sw, &mut out, t, area) } else { sw.draw(&mut out, t, area); }
                    n += 1;
                }
            }
            println!("a frame of a full tile taken off, {name}: {:.3} ms", began.elapsed().as_secs_f64() * 1000.0 / n as f64);
        }
    }

    /// Home scrolls under a carried tile while the others glide (home-20 with home-3): a tile
    /// that was below the glass when the glide began, and so had no pixels taken, is drawn
    /// when it comes into view, and it is in the still picture the glide hands back.
    #[test]
    fn a_tile_that_comes_into_view_under_a_glide_is_there() {
        let _look = violet::faceplate::look::hold_worn();
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));
        let mut s = crate::pull::tests::state();
        // (enough tiles to go past the foot of the glass)
        let more: Vec<crate::ui::App> = (0..4).flat_map(|k| s.apps.iter().map(move |a| crate::ui::App { name: format!("{}{k}", a.name), title: a.title.clone() })).collect();
        s.apps.extend(more);
        let mut home = Home::new();
        home.editing = true;
        home.arrange(&s.apps);
        let fonts = violet::Fonts::faceplate();
        let area = Rect::new(0, violet::faceplate::px(crate::bento::FIELD_Y), violet::W as i32, violet::H as i32);
        let Some(hidden) = (0..s.apps.len()).rev().find(|&i| home.tile_rect(i).unwrap().y0 >= area.y1) else {
            panic!("a tile below the glass: max scroll {}", home.max_scroll());
        };
        let name = s.apps[hidden].name.clone();
        let mut stage = Stage::default();
        let mut g = Glide::start(&home, &s, &fonts, &mut stage, area, home.rects(&s.apps), None, None, None, Instant::now());
        assert!(!g.sprites.contains_key(&name));
        let was = violet::faceplate::px(home.scroll);
        home.scroll = home.max_scroll();
        let shift = violet::faceplate::px(home.scroll) - was;
        let to = home.tile_rect(hidden).unwrap();
        assert!(to.touches(area), "{to:?}");
        g.shift(-shift, &home, &s, &fonts, &mut stage, area, Instant::now());
        assert!(g.sprites.contains_key(&name));
        let mut out = Canvas::new(violet::W, violet::H);
        let still = g.frame(&mut out, &mut stage, &home, &s, area, &[], 0.0, Instant::now() + std::time::Duration::from_secs(2)).expect("over");
        let (cx, cy) = ((to.x0 + to.x1) / 2, ((to.y0 + to.y1) / 2).min(area.y1 - 1));
        assert_ne!(still.canvas.get(cx, cy), violet::faceplate::g().chassis, "the tile is in the still picture");
    }

    /// Regression test: deleting an app in edit mode while a "From your Mac" install card sits at
    /// the top of Home must never erase the top card during the closing glide or in the still
    /// picture handed back at the end of the glide.
    #[test]
    fn top_install_card_survives_app_delete_glide_and_still() {
        struct BannerReset;
        impl Drop for BannerReset {
            fn drop(&mut self) {
                let _ = crate::update_card::show(None);
                let _ = crate::mac_offer::show(None);
                let _ = crate::build::show(None);
            }
        }
        let _reset = BannerReset;
        let _look = violet::faceplate::look::hold_worn();
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));

        let mut s = crate::pull::tests::state();
        s.apps = crate::carrysim::apps();
        s.mac_offer = crate::mac_offer::Offer::parse_setting("app|ready|0|Pomodoro");
        let _ = crate::mac_offer::show(s.mac_offer.as_ref());

        let mut home = Home::new();
        home.layout = Default::default();
        home.editing = true;
        home.arrange(&s.apps);
        let fonts = violet::Fonts::faceplate();
        let area = Rect::new(0, violet::faceplate::px(crate::bento::FIELD_Y), violet::W as i32, violet::H as i32);

        let card_rect = home.mac_offer_rect().expect("mac_offer card rect").intersect(area);
        assert!(!card_rect.is_empty());

        // Initial edit-mode still picture (before app delete)
        let mut stage = Stage::default();
        let mut initial = stage.screen();
        home.still = true;
        home.draw(&mut initial, &fonts, &s, area);
        home.still = false;
        let still = Still { canvas: initial, rects: home.rects(&s.apps) };

        // Delete the first non-protected app and start the closing glide, just like main.rs.
        let from = home.rects(&s.apps);
        let removed_idx = s.apps.iter().position(|a| !crate::edit::protected(&a.name)).expect("removable app");
        let removed_id = s.apps[removed_idx].name.clone();
        home.layout.take_off(&removed_id);
        s.apps.remove(removed_idx);
        home.arrange(&s.apps);

        // Reference pixels of the top install card on Home after the delete.
        let mut reference = Canvas::new(violet::W, violet::H);
        home.still = true;
        home.draw(&mut reference, &fonts, &s, area);
        home.still = false;
        let ground = violet::faceplate::g().chassis;
        let mut non_ground = 0usize;
        for y in card_rect.y0..card_rect.y1 {
            for x in card_rect.x0..card_rect.x1 {
                if reference.get(x, y) != ground {
                    non_ground += 1;
                }
            }
        }
        assert!(non_ground > 500, "reference install card must be visibly rendered ({non_ground} non-ground px)");

        let t0 = Instant::now();
        let mut g = Glide::start(&home, &s, &fonts, &mut stage, area, from, None, Some(still), None, t0);
        let phases = home.phases_of(&s.apps);
        let mut out = Canvas::new(violet::W, violet::H);

        let assert_card_intact = |canvas: &Canvas, label: &str| {
            for y in card_rect.y0..card_rect.y1 {
                for x in card_rect.x0..card_rect.x1 {
                    assert_eq!(
                        canvas.get(x, y),
                        reference.get(x, y),
                        "top install card pixel ({x}, {y}) disappeared during {label}"
                    );
                }
            }
        };

        // Check mid-glide frames: the install card must stay painted on every single frame.
        for ms in [30u64, 120, 260] {
            let done = g.frame(&mut out, &mut stage, &home, &s, area, &phases, ms as f64, t0 + std::time::Duration::from_millis(ms));
            assert!(done.is_none(), "glide should still be running at {ms}ms");
            assert_card_intact(&out, &format!("mid-glide {ms}ms"));
        }

        // Check final frame and the Still handed back for the rest of edit mode / leave_edit.
        let post_still = g
            .frame(&mut out, &mut stage, &home, &s, area, &phases, 2000.0, t0 + std::time::Duration::from_secs(2))
            .expect("glide finishes");
        assert_card_intact(&out, "final glide frame");
        assert_card_intact(&post_still.canvas, "post-glide still picture");
    }

    /// Regression test: official update and active build top banners also survive edit-mode glides
    /// and scroll shifts during a glide without flickering out.
    #[test]
    fn top_update_and_build_cards_survive_glide_and_shift() {
        struct BannerReset;
        impl Drop for BannerReset {
            fn drop(&mut self) {
                let _ = crate::update_card::show(None);
                let _ = crate::mac_offer::show(None);
                let _ = crate::build::show(None);
            }
        }
        let _reset = BannerReset;
        let _look = violet::faceplate::look::hold_worn();
        violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[]));

        let mut s = crate::pull::tests::state();
        s.apps = crate::carrysim::apps();
        s.update = Some(crate::update_card::Banner::Available(17));
        let _ = crate::update_card::show(s.update.as_ref());
        s.mac_offer = crate::mac_offer::Offer::parse_setting("app|ready|0|Timer");
        let _ = crate::mac_offer::show(s.mac_offer.as_ref());

        let mut home = Home::new();
        home.layout = Default::default();
        home.editing = true;
        home.arrange(&s.apps);
        let fonts = violet::Fonts::faceplate();
        let area = Rect::new(0, violet::faceplate::px(crate::bento::FIELD_Y), violet::W as i32, violet::H as i32);

        let mut stage = Stage::default();
        let t0 = Instant::now();
        let mut g = Glide::start(&home, &s, &fonts, &mut stage, area, home.rects(&s.apps), None, None, None, t0);

        // Scroll slightly while gliding and verify both top cards shift cleanly in `base` and `out`.
        let scroll_pt = 20.0f32;
        let shift_px = violet::faceplate::px(scroll_pt);
        home.scroll = scroll_pt;
        g.shift(-shift_px, &home, &s, &fonts, &mut stage, area, t0 + std::time::Duration::from_millis(40));

        let mut reference = Canvas::new(violet::W, violet::H);
        home.still = true;
        home.draw(&mut reference, &fonts, &s, area);
        home.still = false;

        let mut out = Canvas::new(violet::W, violet::H);
        let phases = home.phases_of(&s.apps);
        let post_still = g
            .frame(&mut out, &mut stage, &home, &s, area, &phases, 2000.0, t0 + std::time::Duration::from_secs(2))
            .expect("glide finishes");

        for (label, rect) in [
            ("update_card", home.update_rect().expect("update_rect").intersect(area)),
            ("mac_offer", home.mac_offer_rect().expect("mac_offer_rect").intersect(area)),
        ] {
            assert!(!rect.is_empty());
            for y in rect.y0..rect.y1 {
                for x in rect.x0..rect.x1 {
                    assert_eq!(post_still.canvas.get(x, y), reference.get(x, y), "{label} pixel ({x}, {y}) mismatch after glide+shift");
                }
            }
        }
    }
}
