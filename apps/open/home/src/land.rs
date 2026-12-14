//! An application closing lands in its tile (runtime/open/app_motion.rs, device.rs
//! `motion_tick`), as an app on the iPhone settles into its icon: the tile gives way under it
//! by a few percent and comes back, and the phone's motor answers the landing (the runtime
//! plays it on that frame).
//!
//! The runtime knows where the tile is from Home's own list (`publish`): every tile and where
//! it stands, written whenever something comes in front of Home, so the app goes back to the
//! tile as Home shows it now (scrolled, resized in edit mode, a row or a tile), whichever way
//! the app was opened. The moment the app is let go toward its tile, the runtime tells Home
//! (a lifecycle event, `LANDED`) when it will arrive (the event's stamp, ahead) and how hard:
//! x and y the tile's middle, `code` how far it gives way in ten-thousandths (low nine bits)
//! and how fast, its spring in 1/s (above them; `unpack`). Home has the tile ready and gives
//! way from the frame the app arrives, at the speed it came in with. Caught again, the landing
//! is taken back (`code` 0). (A close Home could not be told of ahead is told on its frame.)
//!
//! What it costs: the tile is drawn once on its own (glide.rs `draw_alone`); each frame its
//! pixels are set smaller about its middle within its own box, nothing else of Home is drawn.
use std::time::Instant;

use crate::bento::Home;
use crate::ui::State;
use violet::{Canvas, Rect};

/// The lifecycle value of the landing (runtime/open/device.rs `LIFECYCLE_LANDED`).
pub const LANDED: i32 = 6;
/// Where the runtime reads Home's tiles (runtime/open/device.rs `HOME_TILES`; Home's manifest
/// lets it write there).
pub const TILES: &str = "/tmp/.home-tiles";
/// How fast the tile gives way and comes back (1/s) when the runtime does not say, its
/// `LAND_OMEGA`: a critically damped spring struck by the landing, at its deepest after 1/ω
/// (45 ms here; the runtime's are 25 ms to 12.5 ms, the harder the throw the sooner), no swing
/// past its size.
const OMEGA: f32 = 22.0;
/// When it is over, in 1/ω: a quarter of a pixel from its size on a tile 330 high, a few
/// percent deep (then it is drawn whole). 0.30 s at OMEGA.
const SETTLE: f32 = 6.6;
const INSTALL_ARRIVAL: f32 = 0.20;
/// The most it may give way, whatever the runtime says.
const MOST: f32 = 0.05;
/// One frame of the panel (s): a frame drawn now is on the glass this much later, so it is
/// drawn for then.
const LEAD: f32 = 1.0 / 60.0;
/// The landing's own time is believed this far back at most (s): a frame and a half, and the
/// time the event took to come.
const LATE_MOST: f32 = 0.05;
/// And this far ahead (s): a slow window let go far from its tile.
const AHEAD_MOST: f32 = 1.5;

/// The depth (a part of the tile's size) and the spring (1/s) of a landing's `code`
/// (runtime/open/app_motion.rs `landing_code`). An older runtime's code is the depth alone.
pub fn unpack(code: u16) -> (f32, f32) {
    let omega = (code >> 9) as f32;
    let depth = if omega > 0.0 { code & 511 } else { code } as f32 / 10_000.0;
    (depth, if omega > 0.0 { omega } else { OMEGA })
}

/// The phone's CLOCK_MONOTONIC in µs: the clock the runtime stamps its events with
/// (runtime/open/sys.rs `now_ns`, which the applications' own clock reads too). None where
/// it is not that clock (the Mac).
fn monotonic_us() -> Option<u64> {
    #[cfg(target_os = "linux")]
    {
        #[repr(C)]
        struct Timespec {
            sec: i64,
            nsec: i64,
        }
        extern "C" {
            fn clock_gettime(clock: i32, at: *mut Timespec) -> i32;
        }
        let mut at = Timespec { sec: 0, nsec: 0 };
        // (CLOCK_MONOTONIC is 1 on Linux)
        if unsafe { clock_gettime(1, &mut at) } == 0 && at.sec >= 0 {
            return Some(at.sec as u64 * 1_000_000 + at.nsec as u64 / 1000);
        }
        None
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

/// When the app landed, on this process's clock: the event's own stamp (`t_us`, the runtime's
/// frame of the landing) read against the clock now, believed up to `LATE_MOST` back; `now`
/// where there is no stamp to read.
pub fn landed_at(now: Instant, clock_us: Option<u64>, t_us: u64) -> Instant {
    match clock_us {
        Some(c) if t_us != 0 && c >= t_us => {
            let late = std::time::Duration::from_micros(c - t_us).min(std::time::Duration::from_secs_f32(LATE_MOST));
            now.checked_sub(late).unwrap_or(now)
        }
        // told ahead: the app arrives then
        Some(c) if t_us != 0 => now + std::time::Duration::from_micros(t_us - c).min(std::time::Duration::from_secs_f32(AHEAD_MOST)),
        _ => now,
    }
}

/// Home's tiles as the runtime reads them: "/apps/NAME x y w h" a line, device pixels, under a
/// first line "ground 0xAARRGGBB", the tone of Home's ground (the look's `chassis`): the runtime
/// fills the hole the closing application's tile leaves with it (round 4). The runtime finds an
/// application's line by its first word, so the line is passed over by a reader that does not
/// know it.
pub fn list(home: &Home, s: &State) -> String {
    let mut out = format!("ground 0x{:08X}\n", violet::faceplate::look().ground.chassis | 0xff00_0000);
    // (9 Dec) the tiles' corner as Home draws them (fp::tile: the look's `corner.tile`, 23 in
    // Studio), device px: the window opening out of a tile and closing into it is cut round
    // from it to the glass's own (app_motion `cut_corner`, `corner_of`)
    out.push_str(&format!("corner {}\n", corner()));
    for (i, app) in s.apps.iter().enumerate() {
        if app.name.starts_with(crate::edit::SUGGEST) || home.gone.as_deref() == Some(app.name.as_str()) {
            continue;
        }
        if let Some(r) = home.tile_rect(i) {
            out.push_str(&format!("{} {} {} {} {}\n", app.path(), r.x0, r.y0, r.width(), r.height()));
        }
    }
    out
}

/// The corner of Home's tiles, device px.
pub fn corner() -> i32 {
    (violet::faceplate::look().corner.tile * violet::faceplate::SCALE).round() as i32
}

/// Tell the runtime where every tile stands now (both `/tmp/.home-tiles` for app-motion
/// landing and `/tmp/.ui-tree-home.json` for semantic UI tree inspection).
pub fn publish(home: &Home, s: &State) {
    // (on the Mac too: the host's scenes of the landing read it, tools/faceplate_scenes_home30.py)
    if let Err(err) = std::fs::write(TILES, list(home, s)) {
        println!("home: tiles not told: {err}");
    }
    let _ = violet::faceplate::semantics::publish(&ui_tree(home, s));
}

/// Build the `violet.ui_tree.v1` semantic snapshot of Home's current laid-out tiles & controls.
pub fn ui_tree(home: &Home, s: &State) -> violet::faceplate::semantics::UiTreeSnapshot {
    use violet::faceplate::semantics::{UiElement, UiTreeSnapshot};
    let mut elements = Vec::with_capacity(s.apps.len() + 3);
    for (i, app) in s.apps.iter().enumerate() {
        if app.name.starts_with(crate::edit::SUGGEST) || home.gone.as_deref() == Some(app.name.as_str()) {
            continue;
        }
        if let Some(r) = home.tile_rect(i) {
            let label = home.layout.names.get(&app.name).cloned().unwrap_or_else(|| app.title.clone());
            let mut el = UiElement::from_rect(format!("tile.{}", app.name), "app_tile", label, r);
            el.package = Some(app.name.clone());
            el.running = s.running.contains(&app.path());
            el.lead = i == 0;
            elements.push(el);
        }
    }
    if let Some(k) = home.key_layout(s) {
        let r = violet::faceplate::bounds(k.key.0, k.key.1, k.key.2, k.key.3);
        elements.push(UiElement::from_rect("home.agent_key", "button", "Ask Violet", r));
    }
    if let Some(r) = home.update_rect() {
        elements.push(UiElement::from_rect("home.update_card", "card", "Update", r));
    }
    if let Some(r) = home.mac_offer_rect() {
        let label = s.mac_offer.as_ref().map_or_else(|| "From your Mac".to_string(), |o| o.title.clone());
        elements.push(UiElement::from_rect("home.mac_offer_card", "card", label, r));
        if s.mac_offer.as_ref().is_none_or(|o| o.dismissible()) {
            elements.push(UiElement::from_rect("home.mac_offer_dismiss", "button", "Dismiss", crate::mac_offer::dismiss_rect(r)));
        }
    }
    if let Some(r) = home.build_rect() {
        elements.push(UiElement::from_rect("home.build_card", "card", "Build", r));
    }
    UiTreeSnapshot {
        app: String::from("home"),
        scroll_y: violet::faceplate::px(home.scroll),
        editing: home.editing,
        searching: home.searching,
        elements,
    }
}

/// How far the tile has given way `t` s after the landing, for a deepest `depth` on a spring
/// of `omega` (1/s): the impulse response of a critically damped spring,
/// depth · e · ωt · e^(−ωt). It starts at depth · e · ω a second: the app's own rate.
pub fn give(depth: f32, omega: f32, t: f32) -> f32 {
    if t <= 0.0 {
        return 0.0;
    }
    let x = omega * t;
    depth * std::f32::consts::E * x * (-x).exp()
}

/// A landing told ahead, waiting to be made ready: the tile is drawn alone (and the first frame
/// of it) only shortly before the app arrives, not while the window is still on its way, when
/// that work took a frame from the window's movement on the phone (a 26 ms gap after a flick).
#[derive(Clone, Copy, Debug)]
pub struct Told {
    pub x: i32,
    pub y: i32,
    pub code: u16,
    pub began: Instant,
}

/// How long before the app arrives its tile is made ready.
pub const READY: std::time::Duration = std::time::Duration::from_millis(12);

impl Told {
    /// From the event (its stamp: when the app arrives).
    pub fn of(x: i32, y: i32, code: u16, t_us: u64, now: Instant) -> Told {
        Told { x, y, code, began: landed_at(now, monotonic_us(), t_us) }
    }

    /// When to make it ready.
    pub fn due(&self) -> Instant {
        self.began.checked_sub(READY).unwrap_or(self.began)
    }
}

pub struct Landing {
    pub name: String,
    pub rect: Rect,
    sprite: Canvas,
    began: Instant,
    depth: f32,
    omega: f32,
    new_install: bool,
    /// the last frame drawn
    pub drawn: Instant,
    /// frames, the time drawing them and the longest, for the log ("home: landing")
    frames: u32,
    drawing: std::time::Duration,
    longest: std::time::Duration,
}

impl Landing {
    /// The app landed in the tile whose middle is (`x`, `y`), at `t_us` (the event's own
    /// stamp): the tile there, if it is the same (its middle within two pixels: Home did not
    /// move it meanwhile). Its clock starts at the landing itself, not when Home has the event
    /// and has drawn the tile: the tile gives way at the rate the app was shrinking, one
    /// movement, instead of standing a frame or two and then dipping.
    pub fn start(home: &Home, s: &State, x: i32, y: i32, code: u16, t_us: u64) -> Option<Landing> {
        Self::start_at(home, s, x, y, code, landed_at(Instant::now(), monotonic_us(), t_us))
    }

    /// `start`, the app arriving at `began`.
    pub fn start_at(home: &Home, s: &State, x: i32, y: i32, code: u16, began: Instant) -> Option<Landing> {
        Self::start_at_with(home, s, x, y, code, began, None)
    }

    /// `start_at`, taking its tile canvas from `stage` instead of allocating fresh memory.
    pub fn start_at_in(home: &Home, s: &State, x: i32, y: i32, code: u16, began: Instant, stage: &mut crate::glide::Stage) -> Option<Landing> {
        Self::start_at_with(home, s, x, y, code, began, Some(stage))
    }

    fn start_at_with(home: &Home, s: &State, x: i32, y: i32, code: u16, began: Instant, stage: Option<&mut crate::glide::Stage>) -> Option<Landing> {
        let i = home.hit(&s.apps, x, y).filter(|&i| i < s.apps.len())?;
        let rect = home.tile_rect(i)?;
        if ((rect.x0 + rect.x1) / 2 - x).abs() > 2 || ((rect.y0 + rect.y1) / 2 - y).abs() > 2 {
            return None;
        }
        let (w, h) = (rect.width().max(1) as usize, rect.height().max(1) as usize);
        let canvas = match stage {
            Some(st) => st.canvas(w, h),
            None => Canvas::new(w, h),
        };
        let sprite = crate::glide::draw_alone_in(home, s, i, canvas)?;
        let now = Instant::now();
        let (depth, omega) = unpack(code);
        Some(Landing { name: s.apps[i].name.clone(), rect, sprite, began, depth: depth.clamp(0.0, MOST), omega, new_install: false, drawn: now, frames: 0, drawing: Default::default(), longest: Default::default() })
    }

    /// Give the newly installed top tile a brief entrance. It uses the same
    /// cached tile and partial-frame renderer as an app returning to Home.
    pub fn install_arrival_in(home: &Home, s: &State, stage: &mut crate::glide::Stage) -> Option<Self> {
        let app = s.apps.first()?;
        if !home.layout.new_apps.contains(&app.name) {
            return None;
        }
        let rect = home.tile_rect(0)?;
        let mut landing = Self::start_at_in(
            home, s, (rect.x0 + rect.x1) / 2, (rect.y0 + rect.y1) / 2, 0, Instant::now(), stage,
        )?;
        landing.new_install = true;
        Some(landing)
    }

    /// Return the pooled tile canvas when the landing finishes.
    pub fn into_canvas(self) -> Canvas {
        self.sprite
    }

    /// Seconds into the landing for a frame drawn at `now`: the time it will be on the glass.
    /// (Below 0 before the app arrives.)
    fn t(&self, now: Instant) -> f32 {
        let ahead = self.began.saturating_duration_since(now).as_secs_f32();
        now.saturating_duration_since(self.began).as_secs_f32() - ahead + LEAD
    }

    pub fn over(&self, now: Instant) -> bool {
        let end = if self.new_install { INSTALL_ARRIVAL } else { SETTLE / self.omega };
        self.t(now) >= end
    }

    /// Its size at `now`, a part of its own.
    pub fn scale(&self, now: Instant) -> f32 {
        if self.new_install {
            let remaining = 1.0 - (self.t(now) / INSTALL_ARRIVAL).clamp(0.0, 1.0);
            1.0 - 0.06 * remaining.powi(3)
        } else {
            1.0 - give(self.depth, self.omega, self.t(now))
        }
    }

    /// How fast its size changes at `now` (a part of its own a second; below 0 while it gives
    /// way).
    pub fn rate(&self, now: Instant) -> f32 {
        let t = self.t(now);
        let h = 0.001;
        (give(self.depth, self.omega, t) - give(self.depth, self.omega, t + h)) / h
    }

    /// One frame into `out`: the ground of its box, and the tile in it at its size of the moment.
    pub fn frame(&mut self, out: &mut Canvas, now: Instant) {
        self.drawn = now;
        // (the app has not arrived: the tile is as it stands, under the window)
        if self.t(now) <= 0.0 && self.frames > 0 {
            return;
        }
        let began = Instant::now();
        scaled(out, &self.sprite, self.rect, self.scale(now), violet::faceplate::g().chassis);
        let took = began.elapsed();
        self.frames += 1;
        self.drawing += took;
        self.longest = self.longest.max(took);
    }

    /// For the log, when it is over.
    pub fn report(&self) -> String {
        format!(
            "home: landing in {} {}x{}, gave {:.1} % on {:.0}/s, {} frames, drawn avg {:.1} ms, longest {:.1} ms",
            self.name,
            self.rect.width(),
            self.rect.height(),
            self.depth * 100.0,
            self.omega,
            self.frames,
            self.drawing.as_secs_f64() * 1000.0 / self.frames.max(1) as f64,
            self.longest.as_secs_f64() * 1000.0
        )
    }
}

/// Home's surface is read by the runtime at any moment: round an application opening or closing
/// over Home, and for the face of the tile it goes into (runtime/open/device.rs `render_motion`).
/// Home drawn whole straight into it (the ground over everything first, then tile by tile: 50 to
/// 85 ms on the phone) was seen half drawn there, its tiles missing or half there round the window
/// and in its face (the owner, 9 December). So Home is drawn whole apart, into `apart` (a canvas
/// of the screen's size, `glide::Stage::screen`), and only then put into the surface `c`, row by
/// row and only where it changed: every row the runtime reads is Home as it was or as it is.
/// `draw` draws what is within the rectangle it is given. The rows that changed.
pub fn draw_apart(c: &mut Canvas, apart: &mut Canvas, r: Rect, draw: impl FnOnce(&mut Canvas, Rect)) -> u32 {
    let r = r.intersect(c.bounds());
    if r.is_empty() {
        return 0;
    }
    if (apart.w, apart.h) != (c.w, c.h) {
        // (no canvas apart: drawn in place, as it was)
        draw(c, r);
        return r.height() as u32;
    }
    apart.reset_clip();
    draw(apart, r);
    settle(c, apart, r)
}

/// The rows of `r` where `from` differs from `c`, put into `c`. How many.
pub fn settle(c: &mut Canvas, from: &Canvas, r: Rect) -> u32 {
    let r = r.intersect(c.bounds()).intersect(from.bounds());
    let mut changed = 0;
    for y in r.y0..r.y1 {
        let at = y as usize * c.w;
        let (a, b) = (at + r.x0 as usize, at + r.x1 as usize);
        if c.px[a..b] != from.px[a..b] {
            c.px[a..b].copy_from_slice(&from.px[a..b]);
            changed += 1;
        }
    }
    changed
}

/// `sprite` (the size of `rect`) into `out` at `rect`, `k` times its size about its middle,
/// sampled between pixels; the rest of the box is `ground`.
pub fn scaled(out: &mut Canvas, sprite: &Canvas, rect: Rect, k: f32, ground: u32) {
    scaled_in(out, sprite, rect, k, ground, Rect::new(0, 0, out.w as i32, out.h as i32));
}

/// `scaled`, only within `clip`.
pub fn scaled_in(out: &mut Canvas, sprite: &Canvas, rect: Rect, k: f32, ground: u32, clip: Rect) {
    let area = rect.intersect(Rect::new(0, 0, out.w as i32, out.h as i32)).intersect(clip);
    if area.is_empty() || sprite.w == 0 || sprite.h == 0 {
        return;
    }
    let (w, h) = (sprite.w as i32, sprite.h as i32);
    let k = k.clamp(0.5, 1.0);
    // where a pixel's middle falls in the sprite, in 1/256 of a pixel, per column and row
    let at = |d: i32, size: i32| -> i32 {
        let c = size as f32 / 2.0;
        (((d as f32 + 0.5 - c) / k + c - 0.5) * 256.0).round() as i32
    };
    thread_local! {
        static COLS: std::cell::RefCell<Vec<i32>> = const { std::cell::RefCell::new(Vec::new()) };
    }
    COLS.with(|buf| {
        let mut cols = buf.borrow_mut();
        cols.clear();
        cols.extend((area.x0..area.x1).map(|x| at(x - rect.x0, w)));
        let len = cols.len();
        let sw = sprite.w;
        // a sample outside the sprite is the ground (its edge is then softened into it)
        let px = |sx: i32, sy: i32| -> u32 {
            if sx < 0 || sy < 0 || sx >= w || sy >= h { ground } else { sprite.px[(sy * w + sx) as usize] }
        };
        let ground_opaque = 0xff00_0000 | ground;
        let row_of = |sy: i32| (sy >= 0 && sy < h).then(|| &sprite.px[sy as usize * sw..(sy as usize + 1) * sw]);
        for y in area.y0..area.y1 {
            let fy = at(y - rect.y0, h);
            let (sy, wy) = (fy >> 8, (fy & 255) as u32);
            let row = y as usize * out.w + area.x0 as usize;
            if sy < -1 || sy >= h {
                out.px[row..row + len].fill(ground_opaque);
                continue;
            }
            let rows = row_of(sy).zip(row_of(sy + 1));
            let mut n = 0;
            while n < len {
                let fx = cols[n];
                let (sx, wx) = (fx >> 8, (fx & 255) as u32);
                if let Some((top, bottom)) = rows.filter(|_| sx >= 0 && sx + 1 < w) {
                    let (sxu, c) = (sx as usize, top[sx as usize]);
                    if top[sxu + 1] == c && bottom[sxu] == c && bottom[sxu + 1] == c {
                        let last = sxu + 1 + crate::tremble::same_run(&top[sxu + 2..], &bottom[sxu + 2..], c);
                        let mut m = n + 1;
                        while m < len && (cols[m] >> 8) as usize + 1 <= last {
                            m += 1;
                        }
                        out.px[row + n..row + m].fill(0xff00_0000 | c);
                        n = m;
                        continue;
                    }
                } else if sx < -1 || sx >= w {
                    let mut m = n + 1;
                    while m < len {
                        let msx = cols[m] >> 8;
                        if msx >= -1 && msx < w {
                            break;
                        }
                        m += 1;
                    }
                    out.px[row + n..row + m].fill(ground_opaque);
                    n = m;
                    continue;
                }
                let top = violet::canvas::mix_w(px(sx, sy), px(sx + 1, sy), wx);
                let bottom = violet::canvas::mix_w(px(sx, sy + 1), px(sx + 1, sy + 1), wx);
                out.px[row + n] = violet::canvas::mix_w(top, bottom, wy);
                n += 1;
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_tile_gives_way_a_few_percent_and_is_whole_again_within_a_quarter_second() {
        let depth = 0.03;
        let deepest = (1..300).map(|ms| give(depth, OMEGA, ms as f32 / 1000.0)).fold(0.0f32, f32::max);
        assert!((deepest - depth).abs() < 2e-4, "deepest {deepest}");
        // at its deepest about 45 ms after the landing
        let at = (1..300).max_by(|a, b| give(depth, OMEGA, *a as f32 / 1000.0).total_cmp(&give(depth, OMEGA, *b as f32 / 1000.0))).unwrap();
        assert!((40..=50).contains(&at), "{at} ms");
        // never larger than it is (no swing past its size), and within a third of a pixel of
        // a tile 330 high by 250 ms
        assert!((0..1000).all(|ms| give(depth, OMEGA, ms as f32 / 1000.0) >= 0.0));
        assert!(give(depth, OMEGA, 0.25) * 330.0 < 0.75, "{}", give(depth, OMEGA, 0.25) * 330.0);
        assert!(give(depth, OMEGA, SETTLE / OMEGA) * 330.0 < 0.34);
        assert_eq!(give(depth, OMEGA, 0.0), 0.0, "it starts from its own size");
    }

    /// A landing told as the app is let go: its depth and spring travel in the code, the
    /// spring the harder the throw the faster (the hardest deepest after 12.5 ms); the tile
    /// stands as it is until the app arrives.
    #[test]
    fn a_hard_throw_gives_way_at_once_and_a_soft_one_slowly() {
        assert_eq!(unpack((80 << 9) | 350), (0.035, 80.0));
        assert_eq!(unpack(120), (0.012, OMEGA), "an older runtime's code is the depth alone");
        let deepest_at = |omega: f32| (1..300).max_by(|a, b| give(0.035, omega, *a as f32 / 1000.0).total_cmp(&give(0.035, omega, *b as f32 / 1000.0))).unwrap();
        assert!((12..=13).contains(&deepest_at(80.0)), "{}", deepest_at(80.0));
        assert!((44..=46).contains(&deepest_at(OMEGA)));
        // its first speed is depth · e · ω: 7.6 a second for the hardest
        let v0 = give(0.035, 80.0, 1e-4) / 1e-4;
        assert!((v0 - 0.035 * std::f32::consts::E * 80.0).abs() < 0.1, "{v0}");
        // told 40 ms ahead, a frame drawn now is not into it yet
        let now = Instant::now();
        let began = landed_at(now, Some(10_000_000), 10_040_000);
        assert!(began > now && began - now <= std::time::Duration::from_millis(40));
        assert_eq!(give(0.035, 80.0, -0.02), 0.0);
    }

    /// The landing's clock is the event's: a landing Home hears of 30 ms late, and draws for
    /// the next refresh, is already well into giving way on its first frame (it stood still
    /// for a frame or two, then dipped) (runtime-app-motion-4).
    #[test]
    fn the_landing_starts_at_the_landing_not_when_home_hears_of_it() {
        let now = Instant::now();
        let began = landed_at(now, Some(10_030_000), 10_000_000);
        assert_eq!(now.duration_since(began).as_micros(), 30_000);
        // never further back than LATE_MOST, nor with no clock or no stamp
        let began = landed_at(now, Some(20_000_000), 10_000_000);
        assert_eq!(now.duration_since(began).as_secs_f32(), LATE_MOST);
        assert_eq!(landed_at(now, None, 10_000_000), now);
        assert_eq!(landed_at(now, Some(10_000_000), 0), now);
        // the first frame drawn the moment Home has it is drawn for the glass: given way
        let l = Landing { name: "a".into(), rect: Rect::new(0, 0, 10, 10), sprite: Canvas::new(10, 10), began: now, depth: 0.03, omega: OMEGA, new_install: false, drawn: now, frames: 0, drawing: Default::default(), longest: Default::default() };
        assert!(1.0 - l.scale(now) > 0.5 * 0.03, "{}", 1.0 - l.scale(now));
        assert!(l.rate(now) < 0.0, "still giving way (its size going down)");
    }

    #[test]
    fn a_tile_at_its_own_size_is_its_own_pixels_and_smaller_has_ground_round_it() {
        let ground = 0xff10_1010;
        let mut sprite = Canvas::new(40, 20);
        for (n, p) in sprite.px.iter_mut().enumerate() {
            *p = 0xff00_0000 | (n as u32 * 997) & 0xffffff;
        }
        let rect = Rect::new(10, 30, 50, 50);
        let mut out = Canvas::new(80, 80);
        scaled(&mut out, &sprite, rect, 1.0, ground);
        for y in 0..20 {
            for x in 0..40 {
                assert_eq!(out.px[(30 + y) * 80 + 10 + x], sprite.px[y * 40 + x]);
            }
        }
        let mut solid = Canvas::new(40, 20);
        solid.px.iter_mut().for_each(|p| *p = 0xffff_ffff);
        scaled(&mut out, &solid, rect, 0.9, ground);
        // its corners are the ground now, its middle the tile, nothing outside its box touched
        assert_eq!(out.px[30 * 80 + 10], ground);
        assert_eq!(out.px[40 * 80 + 30], 0xffff_ffff);
        assert_eq!(out.px[29 * 80 + 10], 0xff00_0000);
    }

    /// Home drawn whole while a window closes over it: what the runtime may read from its surface
    /// at any moment is never a half-drawn Home (the ground laid over everything first, the tiles
    /// coming one by one), only Home as it was or as it is; unchanged, nothing is written.
    #[test]
    fn home_drawn_whole_under_a_window_is_never_seen_half_drawn() {
        let _look = violet::faceplate::look::hold_worn();
        let fonts = violet::Fonts::load();
        let mut home = Home::new();
        let listing: String = crate::ui::BUILT_IN.iter().map(|(n, t)| format!("{n}\t{t}\n")).collect();
        let mut s = state(crate::ui::apps(&listing));
        home.arrange(&s.apps);
        let (w, h) = (violet::W, violet::H);
        let all = Rect::new(0, 0, w as i32, h as i32);
        // Home at rest, as its surface holds it while the app is in front
        let mut surface = Canvas::new(w, h);
        home.draw(&mut surface, &fonts, &s, all);
        let rest = surface.px.to_vec();
        // drawn whole again (the hand-over at the release): never into the surface itself, and
        // with nothing changed, not one row of it is written
        let mut apart = Canvas::new(w, h);
        let at = surface.px.as_ptr() as usize;
        let changed = draw_apart(&mut surface, &mut apart, all, |cv, r| {
            assert_ne!(cv.px.as_ptr() as usize, at, "drawn apart, not in the surface the runtime reads");
            home.draw(cv, &fonts, &s, r);
        });
        assert_eq!(changed, 0, "nothing changed: nothing written");
        assert!(surface.px[..] == rest[..]);
        // something changed (an app opened: its tile's lamp): only those rows, each whole
        s.running.insert(s.apps[2].path());
        let mut fresh = Canvas::new(w, h);
        home.draw(&mut fresh, &fonts, &s, all);
        let changed = draw_apart(&mut surface, &mut apart, all, |cv, r| home.draw(cv, &fonts, &s, r));
        assert!(surface.px[..] == fresh.px[..], "Home as it is now");
        let differ = (0..h).filter(|&y| rest[y * w..(y + 1) * w] != fresh.px[y * w..(y + 1) * w]).count() as u32;
        assert_eq!(changed, differ, "only the rows that changed");
        // one tile's rectangle alone (a landing cut short): nothing outside it touched
        let r = home.tile_rect(1).unwrap();
        let before = surface.px.to_vec();
        s.running.clear();
        draw_apart(&mut surface, &mut apart, r, |cv, r| home.draw(cv, &fonts, &s, r));
        for y in 0..h {
            for x in 0..w {
                if !r.contains(x as i32, y as i32) {
                    assert_eq!(surface.px[y * w + x], before[y * w + x]);
                }
            }
        }
    }

    fn state(apps: Vec<crate::ui::App>) -> crate::ui::State {
        crate::ui::State {
            now: None,
            apps,
            running: Default::default(),
            pressed: None,
            launch_error: None,
            notice: None,
            can_lock: false,
            shield: Default::default(),
            wifi: crate::ui::WifiStatus::Off,
            wifi_name: String::new(),
            wifi_joining: false,
            battery: -1,
            charging: false,
            listening: false,
            agent: Default::default(),
            setup: crate::ui::Setup::Ready,
            anim_tick: 0,
            row_scroll: [0; crate::ui::CATEGORY_COUNT],
            sheet: None,
            build: None,
            built: None,
            update: None,
            mac_offer: None,
            offer_sheet: None,
        }
    }

    #[test]
    fn home_tells_the_runtime_every_tile_of_an_application() {
        let _look = violet::faceplate::look::hold_worn();
        let mut home = Home::new();
        let listing: String = crate::ui::BUILT_IN.iter().map(|(n, t)| format!("{n}\t{t}\n")).collect();
        let mut s = crate::ui::State {
            now: None,
            apps: crate::ui::apps(&listing),
            running: Default::default(),
            pressed: None,
            launch_error: None,
            notice: None,
            can_lock: false,
            shield: Default::default(),
            wifi: crate::ui::WifiStatus::Off,
            wifi_name: String::new(),
            wifi_joining: false,
            battery: -1,
            charging: false,
            listening: false,
            agent: Default::default(),
            setup: crate::ui::Setup::Ready,
            anim_tick: 0,
            row_scroll: [0; crate::ui::CATEGORY_COUNT],
            sheet: None,
            build: None,
            built: None,
            update: None,
            mac_offer: None,
            offer_sheet: None,
        };
        s.apps.push(crate::ui::App { name: format!("{}community", crate::edit::SUGGEST), title: "Community".into() });
        home.arrange(&s.apps);
        let text = list(&home, &s);
        // (round 4: the ground's tone first, then a line a tile)
        let ground = format!("ground 0x{:08X}", violet::faceplate::look().ground.chassis | 0xff00_0000);
        assert_eq!(text.lines().next(), Some(ground.as_str()));
        let hex = ground.strip_prefix("ground 0x").unwrap();
        assert_eq!(u32::from_str_radix(hex, 16).ok(), Some(violet::faceplate::look().ground.chassis | 0xff00_0000));
        assert_eq!(text.lines().nth(1), Some(format!("corner {}", corner()).as_str()), "the tiles' corner second");
        let lines: Vec<&str> = text.lines().skip(2).collect();
        assert_eq!(lines.len(), s.apps.len() - 1, "no line for a suggestion: {text}");
        for (i, line) in lines.iter().enumerate() {
            let r = home.tile_rect(i).unwrap();
            assert_eq!(*line, format!("/apps/{} {} {} {} {}", s.apps[i].name, r.x0, r.y0, r.width(), r.height()));
        }
        // scrolled, the tiles are told where they are now
        home.scroll = 40.0;
        let moved = list(&home, &s);
        let first = home.tile_rect(0).unwrap();
        assert!(moved.lines().nth(2).unwrap().ends_with(&format!("{} {} {} {}", first.x0, first.y0, first.width(), first.height())));
        assert_ne!(moved, text);
    }

    #[test]
    fn scaled_in_same_run_matches_reference_pixel_by_pixel() {
        let ground = 0xff18_1818;
        let mut sprite = Canvas::new(120, 80);
        sprite.fill(sprite.bounds(), ground);
        sprite.round_rect(Rect::new(0, 0, 120, 80), 18.0, 0xffe8_e4dc);
        for y in 20..50 {
            for x in 30..90 {
                if (x + y) % 7 == 0 {
                    sprite.px[y * 120 + x] = 0xff22_55aa;
                }
            }
        }
        let rect = Rect::new(20, 30, 140, 110);
        let reference = |out: &mut Canvas, k: f32, clip: Rect| {
            let area = rect.intersect(out.bounds()).intersect(clip);
            let (w, h) = (sprite.w as i32, sprite.h as i32);
            let k = k.clamp(0.5, 1.0);
            let at = |d: i32, size: i32| -> i32 {
                let c = size as f32 / 2.0;
                (((d as f32 + 0.5 - c) / k + c - 0.5) * 256.0).round() as i32
            };
            let px = |sx: i32, sy: i32| -> u32 {
                if sx < 0 || sy < 0 || sx >= w || sy >= h { ground } else { sprite.px[(sy * w + sx) as usize] }
            };
            for y in area.y0..area.y1 {
                let fy = at(y - rect.y0, h);
                let (sy, wy) = (fy >> 8, (fy & 255) as u32);
                for x in area.x0..area.x1 {
                    let fx = at(x - rect.x0, w);
                    let (sx, wx) = (fx >> 8, (fx & 255) as u32);
                    let top = violet::canvas::mix_w(px(sx, sy), px(sx + 1, sy), wx);
                    let bot = violet::canvas::mix_w(px(sx, sy + 1), px(sx + 1, sy + 1), wx);
                    out.px[y as usize * out.w + x as usize] = violet::canvas::mix_w(top, bot, wy);
                }
            }
        };
        for k in [0.55, 0.85, 0.94, 0.975, 1.0] {
            for clip in [Rect::new(0, 0, 180, 160), Rect::new(35, 45, 125, 95)] {
                let mut fast = Canvas::new(180, 160);
                let mut ref_cv = Canvas::new(180, 160);
                scaled_in(&mut fast, &sprite, rect, k, ground, clip);
                reference(&mut ref_cv, k, clip);
                assert!(fast.px[..] == ref_cv.px[..], "mismatch at k={k} clip={clip:?}");
            }
        }
    }
}
