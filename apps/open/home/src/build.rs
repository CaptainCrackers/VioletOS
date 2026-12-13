//! (9 Dec) The build on Home (Faceplate os/shell.js `drawHome`, os/looks.css `.os-building`,
//! `interactions.building`; references owner-building-ring, owner-building-plant): while the Mac
//! builds an app for the phone, one black tile stands first on Home, 84 high and 23 round, in
//! Home's margin, Home's gap under it; the tiles stand under it and scroll with it. In it the
//! picture moving (48 square, 20 in, 18 down: the agent's ring drawn by a pen, or a plant that
//! grows, `buildIcon`), "Building <Name>" and under it the stage the Mac reported (14/20, white
//! and white at 60 %, 84 in; one line each, cut with an ellipsis), and a 3 high line 20 in from each side, 12 over the foot, white at
//! 22 % filled in white by stage. While its Mac is away: the picture still, no line, its words at 82 %. A tap opens the agent.
//!
//! What it says comes from the agent (violet::faceplate::building, the shared setting
//! `agent.build`); when the app is installed the tile goes and the app arrives on Home as any
//! new install does (land.rs `install_arrival`).
use std::cell::Cell;

use violet::faceplate::{self as fp, building::Build, interactions::building, marks, tokens::layout, Typography};
use violet::{Canvas, Color, Rect};

/// The tile's height, its corner, the line's (`interactions.building`, os/looks.css).
pub const HEIGHT: f32 = building::HEIGHT;
const RADIUS: f32 = 23.0;
const LINE: f32 = building::LINE;
/// Inside the tile (os/looks.css: padding 0 24 0 20, the picture 48, a gap of 16; the line 20 in,
/// 12 over the foot)
const PICTURE: (f32, f32, f32) = (20.0, 18.0, 48.0);
const WORDS_X: f32 = 84.0;
const WORDS_RIGHT: f32 = 24.0;
const LINE_IN: f32 = 20.0;
const LINE_UP: f32 = 12.0;
const BLACK: Color = 0xFF00_0000;
/// os/looks.css `.os-building:active`
const PRESSED: Color = 0xFF26_2626;
const WHITE: Color = 0xFFFF_FFFF;
/// white at 60 % and at 22 % on black; the words of one that stands still at 82 % (`.os-building.is-failed`)
const SAYS: Color = 0xFF99_9999;
const TRACK: Color = 0xFF38_3838;
const STILL: Color = 0xFFD1_D1D1;

thread_local! {
    /// Whether the tile stands on Home: the tiles stand under it (bento.rs `grid_y`). Kept apart
    /// from Home's state because every tile's place is read from it (Home draws on one thread).
    static SHOWN: Cell<bool> = const { Cell::new(false) };
}

pub fn shown() -> bool {
    SHOWN.with(Cell::get)
}

/// Home is told of the build (or that there is none): true when that moved the tiles.
pub fn show(build: Option<&Build>) -> bool {
    SHOWN.with(|s| s.replace(build.is_some())) != build.is_some()
}

/// How far the tiles stand lower while the tile is there: its height and Home's gap.
pub fn room() -> f32 {
    if shown() { HEIGHT + layout::SEAM } else { 0.0 }
}

/// The tile's box at rest, its top where the tiles would begin without it.
pub fn rest(top: f32) -> Rect {
    fp::bounds(layout::MARGIN, top, fp::tokens::device::HANDSET.width - 2.0 * layout::MARGIN, HEIGHT)
}

/// The picture of the look's choice (`buildIcon`): the marker films `build` and `plant`.
pub fn picture() -> &'static str {
    if fp::look().settings.is("buildIcon", "plant") { "plant" } else { "build" }
}

/// The picture's frame `ms` after the tile appeared: as the design plays `<fp-dots playing>`
/// (marks::at), the picture at rest for an interval, the drawing once, then its film for as long
/// as the build goes on; still on its rest picture while its Mac is away, and with reduced motion.
pub fn frame(build: &Build, ms: f64) -> usize {
    let Some((fps, count, from, _)) = marks::film(picture()) else { return 0 };
    if !build.moving() || count < 2 || fp::look().settings.is("reduce", "on") {
        return 0;
    }
    marks::at(picture(), fps, count, from, true, ms, false).0
}

/// How long (ms) until the picture shows another frame than it does `ms` after the tile
/// appeared; None when it stands still.
pub fn next(build: &Build, ms: f64) -> Option<f64> {
    let (fps, count, from, _) = marks::film(picture())?;
    if !build.moving() || count < 2 || fp::look().settings.is("reduce", "on") {
        return None;
    }
    marks::at(picture(), fps, count, from, true, ms, false).1.map(|ms| ms.max(0.5))
}

/// Where the picture is drawn in the tile whose box is `r` (with a little air for the pen's
/// round caps).
pub fn picture_area(r: Rect) -> Rect {
    let (x, y, side) = PICTURE;
    Rect::new(r.x0 + fp::px(x) - 4, r.y0 + fp::px(y) - 4, r.x0 + fp::px(x + side) + 4, r.y0 + fp::px(y + side) + 4)
}

/// The tile, its box at `r`, within `visible`; `ms` since it appeared (its picture's frame).
pub fn draw(canvas: &mut Canvas, f: &Typography, build: &Build, r: Rect, visible: Rect, pressed: bool, ms: f64) {
    let previous = canvas.clip();
    let clip = previous.intersect(visible).intersect(r);
    if clip.is_empty() {
        return;
    }
    canvas.set_clip(clip);
    canvas.round_rect(r, RADIUS * fp::SCALE, if pressed { PRESSED } else { BLACK });
    let (x0, y0) = (r.x0 as f32 / fp::SCALE, r.y0 as f32 / fp::SCALE);
    let width = r.width() as f32 / fp::SCALE;
    let (px, py, side) = PICTURE;
    marks::draw(canvas, picture(), frame(build, ms), (x0 + px) * fp::SCALE, (y0 + py) * fp::SCALE, side * fp::SCALE, WHITE);
    // two lines of 20 in the middle of the tile's 84
    let words = fp::Style { size: 14.0, line: 20.0, tracking_em: -0.112 / 14.0, ..fp::t().body };
    let room = width - WORDS_X - WORDS_RIGHT;
    let top = y0 + (HEIGHT - 2.0 * words.line) / 2.0;
    f.label(canvas, words, &f.fit(words, &build.heading(), room), x0 + WORDS_X, top, WHITE);
    let says = if build.moving() { SAYS } else { STILL };
    f.label(canvas, words, &f.fit(words, &build.says(), room), x0 + WORDS_X, top + words.line, says);
    if let Some(share) = build.filled() {
        let line = fp::bounds(x0 + LINE_IN, y0 + HEIGHT - LINE_UP - LINE, width - 2.0 * LINE_IN, LINE);
        let radius = (LINE / 2.0).min(2.0) * fp::SCALE;
        canvas.round_rect(line, radius, TRACK);
        let fill = Rect::new(line.x0, line.y0, line.x0 + (line.width() as f32 * share).round() as i32, line.y1);
        canvas.round_rect(fill, radius, WHITE);
    }
    canvas.set_clip(previous);
}

#[cfg(test)]
mod tests {
    use super::*;
    use violet::faceplate::building::Stage;

    /// owner-building-ring.json: the tile 12, 40, 336 × 84; the tiles from 128.
    #[test]
    fn the_tile_stands_first_and_the_tiles_under_it() {
        assert_eq!(rest(40.0), fp::bounds(12.0, 40.0, 336.0, 84.0));
        let _ = show(None);
        assert_eq!(room(), 0.0);
        let b = Build { title: "Rounds".into(), stage: Stage::Queued };
        assert!(show(Some(&b)));
        assert!(!show(Some(&b)), "told again, nothing moves");
        assert_eq!(40.0 + room(), 128.0);
        assert!(show(None));
        assert_eq!(room(), 0.0);
    }

    #[test]
    fn the_picture_draws_itself_once_then_turns_and_stands_still_while_its_mac_is_away() {
        let going = Build { title: "Rounds".into(), stage: Stage::Building };
        let waiting = Build { title: "Rounds".into(), stage: Stage::Waiting };
        let Some((fps, count, from, turns)) = marks::film("build") else { panic!("marks.bin has build") };
        assert!(turns && count > from && from > 1);
        let at = |k: f64| (k + 0.5) * 1000.0 / fps;
        // (as dots.js plays it: the picture at rest for an interval, then the drawing, then the film)
        assert_eq!(frame(&going, at(0.0)), 0);
        assert_eq!(frame(&going, at(1.0)), 1);
        assert_eq!(frame(&going, at((from - 1) as f64)), from - 1);
        assert_eq!(frame(&going, at(from as f64)), from);
        assert_eq!(frame(&going, at((count - 1) as f64)), count - 1);
        // round and round: after the film it starts again where the drawing ended
        assert_eq!(frame(&going, at(count as f64)), from);
        assert_ne!(frame(&going, at(3.0)), frame(&going, at(4.0)));
        assert_eq!(frame(&waiting, at(5.0)), 0);
        assert_eq!(next(&waiting, 100.0), None);
        assert!(next(&going, 0.0).is_some_and(|ms| ms > 0.0 && ms <= 1000.0 / fps));
        assert!(marks::film("plant").is_some_and(|(_, n, _, turns)| turns && n > 2));
    }
}
