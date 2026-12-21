//! Native implementation of Faceplate 0.12's bottom-edge Home gesture.
//! The reference recognizer is src/motion/gesture.js and the transition is os/shell.js. The
//! swipe itself is iPhone's, read out of the iOS 27 simulator's SpringBoard and UIKit: when a
//! contact in the edge strip becomes the gesture, how the window follows the finger while it is
//! held (a scaled screen whose foot stays under the finger), how the release is decided (in the
//! finger's own space, the same for every app and the agent), and how the window flies home
//! (one landing clock on iPhone's row springs, each part keeping the finger's speed).
#[allow(dead_code)]
#[path = "../../system/compositor/motion_math.rs"]
mod math;
#[allow(dead_code)]
#[path = "../../apps/lib/violet/src/faceplate/tokens.rs"]
mod tokens;
use tokens::{gesture, layout, spring};

/// Up to here the opening movement shows only the tile's face (render_motion's cover is
/// whole until 0.2): it can run before the app has drawn anything.
pub const FACE_ONLY: f32 = 0.2;
/// From here on the face is gone and the app alone is drawn (the end of os/shell.js place()'s
/// `1 - smooth(0.2, 0.7, p)`).
const FACE_GONE: f32 = 0.7;
/// Opening out of its own tile, the face has gone into the tile's plain box here, and the app
/// comes out of the box from here to FACE_GONE (`open_shares`).
const OPEN_BOX: f32 = 0.45;
pub const W: i32 = 720;
pub const H: i32 = 1600;
/// The glass's own corner (device px): the cut's corner grows with the app no further than it,
/// so at full size the cut is the screen's own rounding rather than a larger one that pops away.
pub const SCREEN_CORNER: i32 = (tokens::device::HANDSET.corner * tokens::device::HANDSET.scale) as i32;
/// The pace of the touch controller's reports (ns, about 250 a second): a batch of them taken
/// together is spread back from the moment it was taken at this pace (`report_time`).
const REPORT_GAP: u64 = 4_000_000;
/// Where a swipe Home may begin: the bottom 56 logical px. The design's strip is 20
/// (gesture::EDGE_WIDTH), made for a mouse; on the glass the owner found 20 and then 34
/// hard to aim at ("very finicky to hit that sweet spot ... there should be more allowance").
/// A tap there that does not become the gesture is the application's all the same
/// (device.rs `home_contact` hands it back), and so is a drag sideways or down.
pub const EDGE: i32 = (56.0 * tokens::device::HANDSET.scale) as i32;
/// Device px a millimetre on the Moto G Play 2024's glass (6.5 in, 720 x 1600: 269.9 an inch).
/// SpringBoard measures the home gesture's distances and speeds in millimetres
/// (`_SBMainScreenPointsPerMillimeter`), so iPhone's numbers come over as they are.
const PX_MM: f32 = 10.63;

// ---- recognition (UIKit _UIScreenEdgePanRecognizer, SpringBoard SBHomeGestureSettings)

/// Above the strip, a margin (28 logical px) where a contact may still become the gesture: a
/// flick whose first report came late. Its first move carried back (2·p0 − p1, UIKit's initial
/// back projection, `_incorporateIncrementalSample`) must land in the strip; anything else
/// there is the app's at its first move.
pub const MARGIN: i32 = 56;
/// How long a contact in the margin waits for that first move before it is the app's (ns): a
/// press there reaches the app this much later, nothing more.
const MARGIN_WAIT: u64 = 12_000_000;
/// Moved this far, and upward (rising at least half as much as it goes across: within 63.4°
/// of straight up, the owner's slant), the contact is the gesture at once: os/shell.js's 4
/// logical px, close to iPhone's 5 pt `hysteresis` on a phone without a home button.
const SLOP: i32 = (4.0 * tokens::device::HANDSET.scale) as i32;
/// Moved this far it is decided whatever its way (`hysteresis` 10 pt): upward within the edge
/// angle window it is the gesture, otherwise the app's. Between SLOP and this a contact that is
/// not yet clearly upward waits and is looked at again on every report (a thumb flattening as
/// it lands moves the point a little sideways or down before it rises).
const HYSTERESIS: i32 = (10.0 * tokens::device::HANDSET.scale) as i32;
/// SpringBoard's `edgeAngleWindow`, 2.70526 rad: within 77.5° of straight up (tan 4.51).
const WIDE: f32 = 4.51;
/// A contact resting undecided this long is a press, the app's (ns). UIKit gives an edge swipe
/// 0.25 s (`maximumSwipeDuration`); a swipe has passed the slop by its second or third report,
/// and a key in the strip should not wait a quarter of a second for its press.
const PENDING_MAX: u64 = 120_000_000;
/// A report this far from the last, faster than JUMP_SPEED, is another finger (a palm, the other
/// hand): the gesture's finger let go where it was last seen (UIKit fails an edge pan on a jump
/// of more than 100 pt, 16.6 mm).
const JUMP: i32 = 176;
const JUMP_SPEED: f32 = 20_000.0;
/// The finger's speed: a least-squares line through its reports over the last 1/24 s
/// (SpringBoard `averageTouchVelocityOverTimeDuration`), at least 8 ms of them.
const WINDOW: u64 = 41_666_667;
const MIN_SPAN: u64 = 8_000_000;
/// A lift reported this long after the last move means the finger stood still before it
/// lifted (the controller reports changes only): it counts, a point where the finger stopped.
/// One sooner is the controller's next report: the finger was moving as it lifted.
const STILL: u64 = REPORT_GAP * 3 / 2;
/// How long the samples are kept (ns).
const KEEP: u64 = (gesture::VELOCITY_WINDOW * 1_000_000.0) as u64;

// ---- the release (SBHomeGestureFinalDestinationSwitcherModifier, in the finger's own space)

/// Up faster than this it goes home (`velocityYThresholdForUnconditionalHome` 204 mm/s).
const V_HOME: f32 = 204.0 * PX_MM;
/// Risen this far it goes home whatever it does at the end (`unconditionalDistanceThresholdForHome`:
/// 0.6 of the screen less 50 pt).
const D_HOME: f32 = 0.6 * H as f32 - 50.0 * tokens::device::HANDSET.scale;
/// Coming back down faster than this (`pauseVelocityThresholdForAppSwitcher` 51 mm/s), mostly
/// down (`velocitySlopeThresholdForCurrentLayout` 1), and fallen back FELL from its highest: it
/// goes back. (A thumb rolling a few px down as it lifts has not turned back.)
const V_BACK: f32 = 51.0 * PX_MM;
const FELL: f32 = 24.0;
/// A flick up: faster than this, within 63.4° of straight up, risen 4 mm.
const FLICK: f32 = 280.0;
const FLICK_RISE: f32 = 4.0 * PX_MM;
/// Risen this far, with what the throw would carry it (a paging deceleration, 0.99 a ms:
/// v · 0.099 s), it goes home (64 logical px, the owner's 3 December rule).
const FAR: f32 = 64.0 * tokens::device::HANDSET.scale;
const CARRY: f32 = 0.099;

// ---- the window held

/// Which window the finger holds. The owner, 3 December, on round four's iPhone card: swipe
/// home "is now more reliable, which is great, but the animation was better" in the morning's
/// build (5804372): the window on its own opening path toward its tile, its foot one to one under
/// the finger, the tile's face coming in as it shrinks, Home lit behind it, and one spring on that
/// path carrying the finger's speed into the tile. That is the window again (`Mode::Follow`),
/// with round four's recognition (`touch`, `decide`). Built with `--cfg swipe_card`: round
/// four's card (SBHomeGestureSwitcherModifier, below), kept to compare.
const SWIPE_CARD: bool = !cfg!(morning_window);
/// The morning's window at its smallest on its path: about its tile.
const SMALLEST: f32 = 0.02;
/// Held, the window follows the finger one to one down to HELD_SOFT of its way, and from there
/// gives way less and less, never smaller than HELD_LEAST (a rubber band): it is never in its
/// tile under the finger, so letting go always leaves it a way to fly, on the close spring,
/// carrying the throw. (The morning's window reached its tile under a fast finger and then
/// went the last two percent in 40 ms: the owner, 4 December, "when you swipe fast the app
/// closes super fast and instantaneous, not smooth at all".)
const HELD_SOFT: f32 = 0.45;
const HELD_LEAST: f32 = 0.22;
/// A throw home takes at least this long to land (s): the hand's speed is carried, but a
/// flick no faster than this, so the window is seen going into its tile.
const MIN_FLIGHT: f32 = 0.18;
/// The fastest a throw home leaves, in the even speed over MIN_FLIGHT: it glides in slowing to
/// a tenth of it.
const GLIDE_MOST: f32 = 2.5;

/// The window's place on its path for the finger's `raw` one (HELD_SOFT, HELD_LEAST).
fn held_p(raw: f32) -> f32 {
    if raw >= HELD_SOFT {
        raw.min(1.04)
    } else {
        // (as steep as the finger where it begins)
        HELD_SOFT - band((HELD_SOFT - raw) / 0.55, HELD_SOFT - HELD_LEAST)
    }
}

/// `held_p` undone.
fn raw_for(p: f32) -> f32 {
    if p >= HELD_SOFT {
        p
    } else {
        HELD_SOFT - 0.55 * unband(HELD_SOFT - p, HELD_SOFT - HELD_LEAST)
    }
}

/// The throw into the tile is the finger's speed over its last 50 ms, its lift counted where it
/// was last (the morning's: a finger held still before it lets go throws nothing).
const RECENT: u64 = 50_000_000;

// ---- round four's card (SBHomeGestureSwitcherModifier, from an app; SWIPE_CARD)

/// The finger's travel for the whole of the scale (`_distanceYToMaxTranslation`: H/2 −
/// round(−0.2·H) = 0.7·H): the window's scale is 1 − rise / TRAVEL.
pub const TRAVEL: f32 = 0.7 * H as f32;
/// `homeGestureCenterZoomDownCenterYOffsetFactor`: the window's middle rises 0.2·H over TRAVEL,
/// so its foot stays exactly under the finger while it is no smaller than LEAST_SCALE.
const CENTRE_Y: f32 = -0.2;
/// `homeGestureMinimumCardScale` 0.4, rubber-banded below it over a range of 0.4; above the
/// glass (pushed down) over 0.05.
const LEAST_SCALE: f32 = 0.4;
const LEAST_BAND: f32 = 0.4;
const MOST_BAND: f32 = 0.05;
/// Sideways the window follows the finger one to one when it goes slowly, and only 0.3 of it at
/// 6000 pt/s up (`_updateFrameOffsetForXRubberbandingForTranslation:`).
const X_FAST: f32 = 12_000.0;
const X_LOSS: f32 = 0.7;
/// The window is drawn where the finger is at the refresh it is shown on: the finger's line
/// carried on from its last report, at most this far ahead (ns).
const AHEAD: u64 = 8_000_000;
/// No report this long after the last (the controller reports only changes; a moving finger
/// reports every 4 ms): the finger has stood still since. The line is carried on less and less
/// from then, none after SETTLE more, so the window comes back under a finger that stopped
/// rather than staying where the line would have taken it.
const STOPPED: u64 = AHEAD + 2 * REPORT_GAP;
const SETTLE: u64 = 2 * AHEAD;
/// A refresh of the panel (ns, 60 a second), at most: frames go on this long past the settling.
const A_REFRESH: u64 = 17_000_000;
/// A window caught moving (an opening, a swipe going back) is taken to the finger on a
/// critically damped spring of this response (s, iPhone's tracking response 0.145), from the
/// speed it had: no jump, no stop.
const CATCH: f32 = 0.145;
/// What the landing clock does not carry of a part's speed at the release dies out in this
/// (s): a critically damped impulse, under a pixel by the landing.
const IMPULSE: f32 = 0.2;
/// Home behind the window is dimmed (`dimmingAlphaInApplication` 0.5 on a phone without a home
/// button), as the window shrinks no less than 0.2 (`homeScreenDimmingAlpha`), and to nothing as
/// it lands.
const DIM: f32 = 0.5;
/// ... and made smaller by this part (homeScreenScaleInApplication 0.95).
const HOME_SMALLER: f32 = 0.05;
const DIM_LEAST: f32 = 0.2;
/// Below this scale the window is sampled from the app's frame made half size (device.rs): a
/// small window's text and lines do not crawl. From SMALL_SOON the half frame is made.
pub const SMALL: f32 = 0.6;
pub const SMALL_SOON: f32 = 0.8;
/// A window going home into its tile (held by the finger, let go, or sent home) is the app alone,
/// one picture, until its last stretch: from FACE_LATE times the tile's size (the larger of the
/// two sides) it goes into the tile's plain box, and from there the tile's name and picture come
/// in, whole at FACE_WHOLE, where the face IS the tile Home draws (os/shell.js: "the last frame
/// of closing IS the tile"). The app and the face are never seen over each other. (The owner, 8
/// and 9 December: the face laid over the whole close, enlarged to twice the tile and more, drew
/// Settings' name twice, offset, and its gear twice, "a clone of the other app".)
const FACE_LATE: f32 = 1.45;
const FACE_WHOLE: f32 = 1.03;

// ---- closing into the tile as iOS 27 closes an app into its widget (Faceplate
// os/interactions.js `closeToTile`, 9 December; read out of SpringBoard's
// _setHomeGestureAnimationDefaultValues, SBGestureInitiatedIconZoomAnimationAttributesSwitcherModifier
// and SBFluidSwitcherIconOverlayView). Let go home, three springs at once, each from the speed the
// window had: its middle, its scale (the app's picture, one scale) and its shape (how much of the
// app's picture is shown, its top kept; the corner goes with it). Responses are iOS's times 0.75
// on a phone (homeGestureZoomDownScaleMultiplierWidgets).
/// (response s, damping ratio)
const TO_TILE_POSITION: (f32, f32) = (0.45 * 0.75, 0.88);
const TO_TILE_SCALE: (f32, f32) = (0.54 * 0.75, 0.96);
/// The shape's, by the tile's size: a full tile (4 x 2) is iOS's medium widget, a half (2 x 2) its
/// small one, a quarter (2 x 1) takes the small one's, a tile 4 x 4 its large one.
const TO_TILE_LAYOUT_FULL: (f32, f32) = (0.32 * 0.75, 0.96);
const TO_TILE_LAYOUT_HALF: (f32, f32) = (0.425 * 0.75, 1.1);
const TO_TILE_LAYOUT_LARGE: (f32, f32) = (0.4 * 0.75, 0.96);
/// Sent home without a finger (the band held, `home`): one critically damped spring for all
/// three, no dip (iconZoomDownSettings 1 / 0.336 s).
const TO_TILE_KEY: (f32, f32) = (0.336, 1.0);
/// Let go before home: back to the app, over-damped (homeGestureCenterRowZoomUpSettings).
const TO_APP_BACK: (f32, f32) = (0.3, 1.1);
/// The dip: for its first DIP_SECONDS after a hand let go the scale aims at the tile's times
/// DIP_SLOW (let go at DIP_FROM iOS points a second or slower) to DIP_FAST (DIP_TO or faster),
/// then at the tile itself: the window goes a touch smaller than its tile and eases back out
/// into it (zoomDownWidgetScaleOvershoot{Min,Max}Multiplier, Duration 0.1, ...VelocityY{Min,Max}).
const DIP_SECONDS: f32 = 0.1;
const DIP_SLOW: f32 = 0.8;
const DIP_FAST: f32 = 0.7;
const DIP_FROM: f32 = 3000.0;
const DIP_TO: f32 = 5000.0;
/// iOS points a device px (402 points across where the handset has 720 px).
const PT_PER_PX: f32 = 402.0 / 720.0;
/// The tile's face comes over the window as its shape turns into the tile's: m, from 0 (the
/// app's shape) to 1 (the tile's). The face from FACE_FROM to FACE_TO on CSS's `ease`
/// (_setUpIconCrossfadeAnimatableProperty), the app under it whole until the face is 0.9 there
/// (`card_face`).
const FACE_FROM: f32 = 0.4;
const FACE_TO: f32 = 0.85;
/// Where a part is close enough to stop: device px for the middle, the scale, device px of the
/// app's picture for the shape.
const STOP_PX: f32 = 0.6;
const STOP_SCALE: f32 = 0.0008;
const STOP_SHAPE: f32 = 1.0;

/// The app goes home on iPhone's own springs for it (iOS 27.0 simulator runtime,
/// SpringBoard.framework, -[SBFluidSwitcherAnimationSettings _setHomeGestureAnimationDefaultValues]
/// at 0x423d0, the phone's values of its `userInterfaceIdiom` choices): the position of an app
/// closing into an icon in the top row `homeGestureTopRowZoomDownPositionSettings` (damping ratio
/// 0.80, response 0.45 s), into one in the bottom row `homeGestureBottomRowZoomDownPositionSettings`
/// (0.86, 0.55 s); its scale (`...ZoomDownScaleSettings`) 0.84, 0.55 s. Here one clock moves the
/// app's place, size and shape together, taken between the top row's and the bottom row's by
/// where its tile stands on the glass (`close_spring`); each part keeps the finger's speed.
const CLOSE_TOP: tokens::Spring = tokens::Spring { response: 0.45, damping_ratio: 0.80, stiffness: 0.0, damping: 0.0 };
const CLOSE_BOTTOM: tokens::Spring = tokens::Spring { response: 0.55, damping_ratio: 0.86, stiffness: 0.0, damping: 0.0 };
/// A swipe that goes back to its app: iPhone's `homeGestureCenterRowZoomUpSettings` (damping
/// ratio 1.1, response 0.30 s; `homeGestureEdgeRowZoomUpSettings` 0.34 s at the top and the
/// foot), the same method. Over-damped: it comes back from the hand's speed without a swing.
const BACK_CENTRE: tokens::Spring = tokens::Spring { response: 0.30, damping_ratio: 1.1, stiffness: 0.0, damping: 0.0 };
const BACK_EDGE: f32 = 0.34;
/// How fast the tile gives way as the app lands in it, and comes back (1/s): a critically
/// damped spring struck by the landing, at its deepest after 45 ms, as deep as the app came in
/// hard. (A faster spring for a harder throw, 12.5 to 25 ms, and every flick at the deepest,
/// was tried on 4 December: the owner, "it bounces weird now". The soft one stays; Home is now
/// told ahead and starts it on the frame the app arrives.) Home draws it
/// (apps/open/home/src/land.rs).
pub const LAND_OMEGA: f32 = 22.0;
pub const LAND_OMEGA_MOST: f32 = 22.0;
/// A finger letting go at this speed (device px a second) lands the app as hard as one
/// shrinking by its whole size a second: a flick (3000 and up) gives way the most and the
/// soonest, a slow drag let go (300) about the least.
const THROWN_PX: f32 = 1000.0;
/// What the depth was reckoned on before (1/s): a spring this slow struck at the app's rate
/// reaches `nudge_for`; the depths are as they were.
const NUDGE_OMEGA: f32 = 22.0;
/// The least and the most the tile gives way (a part of its size): a few percent, as an icon
/// on the iPhone is nudged when its app lands in it.
const NUDGE_LEAST: f32 = 0.012;
const NUDGE_MOST: f32 = 0.035;
const PRECISION: f32 = 0.0015;
const ONE_TILE_ROW: i32 = (((tokens::device::HANDSET.width - 2.0 * layout::MARGIN + layout::SEAM)
    / layout::COLS_COMPACT
    - layout::SEAM)
    * tokens::device::HANDSET.scale) as i32;

/// How far the tile gives way for a landing at `rate` (a part of its size a second): what a
/// critically damped spring of NUDGE_OMEGA struck at that rate reaches, a hint to a few percent.
pub fn nudge_for(rate: f32) -> f32 {
    (rate / (NUDGE_OMEGA * core::f32::consts::E)).clamp(NUDGE_LEAST, NUDGE_MOST)
}

/// The spring (1/s) the tile gives way on for a landing at `rate`: the harder, the sooner.
pub fn omega_for(_rate: f32) -> f32 {
    LAND_OMEGA
}

/// The landing as Home is told it (the lifecycle event's `code`): the depth in ten-thousandths
/// in the low nine bits, the spring in 1/s above them (apps/open/home/src/land.rs `unpack`).
pub fn landing_code(rate: f32) -> u16 {
    let depth = ((nudge_for(rate) * 10_000.0) as u16).min(511);
    let omega = (omega_for(rate) as u16).min(127);
    omega << 9 | depth
}

fn round(n: f32) -> i32 {
    (n + if n < 0.0 { -0.5 } else { 0.5 }) as i32
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Tile {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}
impl Tile {
    pub fn read(words: &mut core::str::SplitWhitespace<'_>) -> Option<Self> {
        let mut next = || words.next()?.parse().ok();
        let tile = Self {
            x: next()?,
            y: next()?,
            w: next()?,
            h: next()?,
        };
        (tile.x >= 0
            && tile.x < W
            && tile.y > -H
            && tile.y < H
            && tile.w > 0
            && tile.w <= W - tile.x
            && tile.h > 0
            && tile.h <= H)
            .then_some(tile)
    }
    /// The tile Home shows now for the application the `is_owner` path names, from Home's
    /// list of its tiles (/tmp/.home-tiles, written by Home whenever something comes in front
    /// of it: "/apps/NAME x y w h" a line, device pixels, where each tile stands with Home
    /// scrolled as it is). None when Home shows no tile for it, or its tile is mostly off the
    /// glass (scrolled away): the app then goes to the middle (`fallback`), never off screen.
    pub fn from_home(list: &str, is_owner: impl Fn(&str) -> bool) -> Option<Self> {
        list.lines().find_map(|line| {
            let mut words = line.split_whitespace();
            let path = words.next()?;
            if !is_owner(path) {
                return None;
            }
            Self::read(&mut words).filter(|t| t.on_glass())
        })
    }

    /// At least half of it is on the glass.
    pub fn on_glass(self) -> bool {
        let seen = (self.y + self.h).min(H) - self.y.max(0);
        seen * 2 >= self.h
    }

    /// Its middle, device pixels.
    pub fn centre(self) -> (i32, i32) {
        (self.x + self.w / 2, self.y + self.h / 2)
    }

    /// How tall the app is seen in the tile at the app's own width: the tile is the top of the
    /// app, its foot cut away.
    fn visible(self) -> f32 {
        self.h as f32 * W as f32 / self.w.max(1) as f32
    }

    /// The app's width and height at `p`, unrounded.
    fn size_at(self, p: f32) -> (f32, f32) {
        let lerp = |a: f32, b: f32| a + (b - a) * p;
        let scale = lerp(self.w as f32 / W as f32, 1.0);
        let visible = lerp(self.visible(), H as f32).min(H as f32);
        (W as f32 * scale, visible * scale)
    }

    /// Where the tile stands on the glass, from 0 (its middle at the top) to 1 (at the foot).
    fn row(self) -> f32 {
        ((self.y + self.h / 2) as f32 / H as f32).clamp(0.0, 1.0)
    }

    /// The spring that takes an app home into this tile: iPhone's top row's at the top of the
    /// glass, its bottom row's at the foot, in between by where the tile stands.
    fn close_spring(self) -> tokens::Spring {
        let f = self.row();
        let lerp = |a: f32, b: f32| a + (b - a) * f;
        tokens::Spring {
            response: lerp(CLOSE_TOP.response, CLOSE_BOTTOM.response),
            damping_ratio: lerp(CLOSE_TOP.damping_ratio, CLOSE_BOTTOM.damping_ratio),
            stiffness: 0.0,
            damping: 0.0,
        }
    }

    /// The spring that brings the app back when the swipe did not take it home: iPhone's centre
    /// row's for a tile in the middle of the glass, its edge rows' at the top and the foot.
    fn back_spring(self) -> tokens::Spring {
        let edge = (self.row() * 2.0 - 1.0).abs();
        tokens::Spring { response: BACK_CENTRE.response + (BACK_EDGE - BACK_CENTRE.response) * edge, ..BACK_CENTRE }
    }

    pub const fn fallback() -> Self {
        Self {
            x: W / 2 - 80,
            y: H / 2 - 80,
            w: 160,
            h: 160,
        }
    }
    /// Where the app's foot is at `p` on the opening's path (device rows).
    pub fn foot_at(self, p: f32) -> f32 {
        let lerp = |a: f32, b: f32| a + (b - a) * p;
        let scale = lerp(self.w as f32 / W as f32, 1.0);
        let visible = lerp(self.visible(), H as f32).min(H as f32);
        lerp(self.y as f32, 0.0) + visible * scale
    }

    /// The `p` at which the app's foot has risen `rise` rows from the bottom of the glass: the
    /// app follows the finger one to one (it ran ahead of the finger, or fell behind it, by
    /// as much as the tile was low or high on Home). Below the glass's foot it gives way, a
    /// quarter as much.
    pub fn p_for_rise(self, rise: f32) -> f32 {
        if rise <= 0.0 {
            return (1.0 - rise / H as f32 * 0.25).min(1.04);
        }
        let want = H as f32 - rise;
        let (mut lo, mut hi) = (0.0f32, 1.0f32);
        if self.foot_at(lo) >= want {
            return SMALLEST;
        }
        for _ in 0..24 {
            let mid = (lo + hi) / 2.0;
            if self.foot_at(mid) < want {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        ((lo + hi) / 2.0).max(SMALLEST)
    }

    /// `p_for_rise`, carried on past the tile (below 0) at the whole way home's rate: the finger's
    /// own place for the window once it has gone above the tile's foot, which the rubber band
    /// (`held_p`) still answers.
    pub fn raw_for_rise(self, rise: f32) -> f32 {
        let beyond = rise - (H as f32 - self.foot_at(0.0));
        if beyond > 0.0 {
            -beyond / (H as f32 - self.foot_at(0.0)).max(EDGE as f32)
        } else {
            self.p_for_rise(rise)
        }
    }

    /// How far the app's foot has risen at `p`.
    pub fn rise_at(self, p: f32) -> f32 {
        if p > 1.0 {
            return -(p - 1.0) * H as f32 * 4.0;
        }
        H as f32 - self.foot_at(p)
    }

    /// The app on the opening's path at `p` (0 the tile, 1 the glass): os/shell.js place().
    pub fn at(self, p: f32) -> Self {
        let lerp = |a: f32, b: f32| a + (b - a) * p;
        let scale = lerp(self.w as f32 / W as f32, 1.0);
        let visible = lerp(self.visible(), H as f32).min(H as f32);
        // Each edge rounded where it is, not the place and the size apart: rounded apart, the far
        // edge (round(x) + round(w)) stepped back a pixel on some frames while it moved on.
        let (x, y) = (lerp(self.x as f32, 0.0), lerp(self.y as f32, 0.0));
        let (x0, y0) = (round(x), round(y));
        Self {
            x: x0,
            y: y0,
            w: (round(x + W as f32 * scale) - x0).max(1),
            h: (round(y + visible * scale) - y0).max(1),
        }
    }

    /// The corner of the cut at `p` on the path (device px): the tile's own `corner` at the tile,
    /// the glass's own (SCREEN_CORNER, the corner of the panel, which Display's liquid runs round
    /// too) at full size, between them by the same part of the way as the window's size (its
    /// width goes from the tile's to the glass's by `p`): no frame changes its shape at once
    /// (9 December: the runtime cut every tile's window at 16 where Studio's tiles are 46 round,
    /// and grew it by its width). None at full size: the app at rest is not cut, and the glass
    /// rounds it as much.
    pub fn cut_corner(self, rect: Self, p: f32, corner: i32) -> i32 {
        let _ = rect;
        if p >= 0.999 {
            return 0;
        }
        let t = p.clamp(0.0, 1.0);
        round(corner as f32 + (SCREEN_CORNER - corner) as f32 * t).max(0)
    }

    /// The tile's corner grown with the app at `rect`, no rounder than the glass.
    fn grown_corner(self, rect: Self, corner: i32) -> i32 {
        (corner * rect.w / self.w.max(1)).clamp(corner, SCREEN_CORNER.max(corner))
    }

    /// The tile face grows without stretching its contents: rows center the
    /// label and icon, while taller tiles pin the label and icon to their edges.
    /// Translate the two halves apart across the empty center of the tile.
    /// A row of the window the tile has none for is outside the tile's own rows: motion_draw
    /// shows the tile's plain box there (its top or bottom row repeated drew the ground of its
    /// round corners down the window's sides, 9 December).
    pub fn face_row(self, rect: Self, row: i32) -> i32 {
        let y = (row - rect.y) * self.w / rect.w.max(1);
        let height = (rect.h * self.w / rect.w.max(1)).max(1);
        let extra = height - self.h;
        let source = if self.h <= ONE_TILE_ROW + 1 {
            y - extra / 2
        } else if y >= height / 2 {
            y - extra
        } else {
            y
        };
        self.y + source
    }
}

/// A window at `rect` going into `tile`: how much of the tile's face lies over it and how much of
/// its plain box (each 0 to 256; the app has the rest). The app alone while it is FACE_LATE times
/// the tile or more (in width or height); over the first half of the way from there to FACE_WHOLE
/// the app goes into the box, over the second the face comes out of it, eased.
pub fn home_face(tile: Tile, rect: Tile) -> (u32, u32) {
    let k = (rect.w as f32 / tile.w.max(1) as f32).max(rect.h as f32 / tile.h.max(1) as f32);
    let u = ((FACE_LATE - k) / (FACE_LATE - FACE_WHOLE)).clamp(0.0, 1.0);
    let ease = |t: f32| {
        let t = t.clamp(0.0, 1.0);
        t * t * (3.0 - 2.0 * t)
    };
    let face = round(ease(2.0 * u - 1.0) * 256.0) as u32;
    let app = round((1.0 - ease(2.0 * u)) * 256.0) as u32;
    (face, 256 - face - app)
}

/// The card going into its tile, its shape `m` of the way from the app's to the tile's (by width
/// over shown height, `_currentFadeValue`): how much of it is the tile's face and how much the
/// tile's plain box (0 to 256; the app has the rest). The face 1 − E((FACE_TO − m) / (FACE_TO −
/// FACE_FROM)), E CSS's `ease`: none until m = 0.40, whole at 0.85; the app under it whole until
/// the face is 0.9 there and gone with it, min(1, 10 · (1 − face)) (closeToTile.face). What the
/// two leave (at most a tenth, as the face comes whole) is the tile's box, Home's tile's tone.
pub fn card_face(m: f32) -> (u32, u32) {
    let face = (1.0 - css_ease((FACE_TO - m) / (FACE_TO - FACE_FROM))).clamp(0.0, 1.0);
    let app = (1.0 - face) * (10.0 * (1.0 - face)).min(1.0);
    let face = round(face * 256.0) as u32;
    let app = (round(app * 256.0) as u32).min(256 - face);
    (face, 256 - face - app)
}

/// How far a window of `rect` has turned from the app's shape (0) into `tile`'s (1), by width
/// over the height shown (`_currentFadeValue`); 1 if the two shapes are one.
pub fn shape_way(tile: Tile, rect: Tile) -> f32 {
    let a0 = W as f32 / H as f32;
    let a1 = tile.w as f32 / tile.h.max(1) as f32;
    if (a1 - a0).abs() < 1e-4 {
        return 1.0;
    }
    ((rect.w as f32 / rect.h.max(1) as f32 - a0) / (a1 - a0)).clamp(0.0, 1.0)
}

/// CSS's `ease`, cubic-bezier(0.25, 0.1, 0.25, 1), at `x` (0 to 1).
fn css_ease(x: f32) -> f32 {
    let x = x.clamp(0.0, 1.0);
    let (x1, y1, x2, y2) = (0.25f32, 0.1f32, 0.25f32, 1.0f32);
    let bez = |t: f32, a: f32, b: f32| 3.0 * (1.0 - t) * (1.0 - t) * t * a + 3.0 * (1.0 - t) * t * t * b + t * t * t;
    // the t whose x is `x`, by halving
    let (mut lo, mut hi) = (0.0f32, 1.0f32);
    for _ in 0..24 {
        let mid = (lo + hi) / 2.0;
        if bez(mid, x1, x2) < x {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    bez((lo + hi) / 2.0, y1, y2)
}

/// A tap's opening out of its own tile at `p` on its way: how much of the window is the tile's
/// face and how much the app (0 to 256; the tile's plain box has the rest). The face alone to
/// FACE_ONLY, as before (it can run before the app has drawn); the face into the box to OPEN_BOX;
/// the app out of the box to FACE_GONE; eased. (A frame or two each: the opening goes fastest
/// at its start, a fifth of its way in its first frame.)
pub fn open_shares(p: f32) -> (u32, u32) {
    let ease = |t: f32| {
        let t = t.clamp(0.0, 1.0);
        t * t * (3.0 - 2.0 * t)
    };
    let face = round((1.0 - ease((p - FACE_ONLY) / (OPEN_BOX - FACE_ONLY))) * 256.0) as u32;
    let app = round(ease((p - OPEN_BOX) / (FACE_GONE - OPEN_BOX)) * 256.0) as u32;
    (face, app)
}

/// The corner of Home's tiles (device px), from its list's line "corner N" (an older Home's list
/// has none).
pub fn corner_of(list: &str) -> Option<i32> {
    list.lines().find_map(|line| {
        let mut words = line.split_whitespace();
        (words.next()? == "corner").then(|| words.next()?.parse().ok()).flatten().filter(|c: &i32| (0..=200).contains(c))
    })
}

/// Home's ground (0xAARRGGBB), from the first line of its list of tiles: "ground 0xAARRGGBB".
/// The place of the tile the window goes into is filled with it while the window is away, so
/// the tile is not seen twice.
pub fn ground_of(list: &str) -> Option<u32> {
    let line = list.lines().next()?;
    let mut words = line.split_whitespace();
    if words.next()? != "ground" {
        return None;
    }
    let word = words.next()?;
    let hex = word.strip_prefix("0x").or_else(|| word.strip_prefix("0X"))?;
    u32::from_str_radix(hex, 16).ok()
}

/// The window, as SpringBoard moves it: its middle, its scale (of the glass), and its shape
/// from the tile's (0: the top of the app, cut to the tile's proportions) to the glass's (1).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Card {
    pub cx: f32,
    pub cy: f32,
    pub s: f32,
    pub a: f32,
}

impl Card {
    pub const FULL: Card = Card { cx: W as f32 / 2.0, cy: H as f32 / 2.0, s: 1.0, a: 1.0 };
    const ZERO: Card = Card { cx: 0.0, cy: 0.0, s: 0.0, a: 0.0 };

    /// The window exactly in `tile`.
    pub fn of(tile: Tile) -> Card {
        Card { cx: tile.x as f32 + tile.w as f32 / 2.0, cy: tile.y as f32 + tile.h as f32 / 2.0, s: tile.w as f32 / W as f32, a: 0.0 }
    }

    /// The window on the opening's path at `p` (`Tile::at`), as a card.
    pub fn path(tile: Tile, p: f32) -> Card {
        let lerp = |a: f32, b: f32| a + (b - a) * p;
        let s = lerp(tile.w as f32 / W as f32, 1.0);
        let shown = tile.visible();
        let visible = lerp(shown, H as f32).min(H as f32);
        let (x, y) = (lerp(tile.x as f32, 0.0), lerp(tile.y as f32, 0.0));
        let a = if H as f32 - shown > 1e-3 { (visible - shown) / (H as f32 - shown) } else { 1.0 };
        Card { cx: x + W as f32 * s / 2.0, cy: y + visible * s / 2.0, s, a }
    }

    /// Its height on the glass.
    fn height(self, tile: Tile) -> f32 {
        let shown = tile.visible();
        (shown + (H as f32 - shown) * self.a).min(H as f32) * self.s
    }

    /// Where it is drawn, each edge rounded where it is (so none steps back a pixel while it
    /// moves on).
    pub fn rect(self, tile: Tile) -> Tile {
        let (w, h) = (W as f32 * self.s, self.height(tile));
        let (x, y) = (self.cx - w / 2.0, self.cy - h / 2.0);
        let (x0, y0) = (round(x), round(y));
        Tile { x: x0, y: y0, w: (round(x + w) - x0).max(1), h: (round(y + h) - y0).max(1) }
    }

    fn plus(self, o: Card, k: f32) -> Card {
        Card { cx: self.cx + o.cx * k, cy: self.cy + o.cy * k, s: self.s + o.s * k, a: self.a + o.a * k }
    }

    fn less(self, o: Card) -> Card {
        self.plus(o, -1.0)
    }

    fn tiny(self) -> bool {
        self.cx.abs() < 0.25 && self.cy.abs() < 0.25 && self.s.abs() < 3e-4 && self.a.abs() < 1e-3
    }
}

/// The rubber band (BaseBoardUI `BSUIConstrainValueWithRubberBand`): `x` beyond the limit gives
/// way less and less, never more than `d`.
fn band(x: f32, d: f32) -> f32 {
    (1.0 - 1.0 / (0.55 * x / d + 1.0)) * d
}

/// `band` undone: how far beyond the limit gives `y`.
fn unband(y: f32, d: f32) -> f32 {
    let y = y.clamp(0.0, d * 0.999);
    d / 0.55 * (1.0 / (1.0 - y / d) - 1.0)
}

/// How many times slower than the glass's own time the openings and closings run: 1 on every
/// phone; 12 in an image built with VIOLET_MOTION_SLOW=1 (image/packages/build.py), only to look
/// at their frames one by one over the cable, whose screenshot reads a row at a time.
const SLOW: f32 = if cfg!(motion_slow) { 12.0 } else { 1.0 };

/// The window's scale at progress `p` (the finger's rise over TRAVEL): SpringBoard's
/// `_scaleForTranslation:` from an app.
pub fn scale_for(p: f32) -> f32 {
    let lin = (1.0 - p).max(0.0);
    if lin > 1.0 {
        1.0 + band(lin - 1.0, MOST_BAND)
    } else if lin >= LEAST_SCALE {
        lin
    } else {
        LEAST_SCALE - band(LEAST_SCALE - lin, LEAST_BAND)
    }
}

/// The progress whose scale is `s` (as near as the curve comes).
fn progress_for(s: f32) -> f32 {
    if s > 1.0 {
        -unband(s - 1.0, MOST_BAND)
    } else if s >= LEAST_SCALE {
        1.0 - s
    } else {
        1.0 - (LEAST_SCALE - unband(LEAST_SCALE - s, LEAST_BAND)).max(0.0)
    }
}

/// How much of the finger's sideways way the window follows, going up at `up` px a second.
fn follow(up: f32) -> f32 {
    1.0 - X_LOSS * up.clamp(0.0, X_FAST) / X_FAST
}

/// A critically damped spring of response `response`, left `d` from rest at `v`: where it is
/// `t` s later.
fn settle(d: f32, v: f32, response: f32, t: f32) -> f32 {
    let w = core::f32::consts::TAU / response;
    (d + (v + w * d) * t) * math::expf(-w * t)
}

/// What the landing clock moves of the window's scale (`q` from 1 to 0): its value and its
/// slope at 1 are q^0.85's, so the scale lags a little as on iPhone's slower scale spring.
fn by_scale(q: f32) -> f32 {
    q * (1.15 - 0.15 * q)
}

/// ... and of its shape: q^1.4's, so the shape leads as on iPhone's quicker layout spring.
fn by_shape(q: f32) -> f32 {
    q * (0.6 + 0.4 * q)
}

#[derive(Clone, Copy)]
enum Drag {
    Pending,
    Across,
    /// The gesture: where its rise counts from (the slop taken off, so nothing jumps), and its
    /// highest point so far.
    Vertical { from_y: i32, peak: i32 },
}

#[derive(Clone, Copy)]
struct Contact {
    origin: (i32, i32),
    /// When it came down.
    since: u64,
    last: (i32, i32),
    last_t: u64,
    drag: Drag,
    /// It came down in the margin above the strip.
    margin: bool,
    /// How many moves it reported (for the log).
    moves: u32,
    samples: [(i32, i32, u64); 48],
    count: usize,
}

impl Contact {
    fn new(x: i32, y: i32, now: u64, margin: bool) -> Self {
        let mut contact = Self {
            origin: (x, y),
            since: now,
            last: (x, y),
            last_t: now,
            drag: Drag::Pending,
            margin,
            moves: 0,
            samples: [(0, 0, 0); 48],
            count: 0,
        };
        contact.add(x, y, now);
        contact
    }

    fn add(&mut self, x: i32, y: i32, now: u64) {
        // (never before the report before it: batches are stamped back from when they were
        // taken, `report_time`, and the line through them reads time forward)
        let now = if self.count > 0 { now.max(self.samples[self.count - 1].2) } else { now };
        if self.count == self.samples.len() {
            self.samples.copy_within(1.., 0);
            self.count -= 1;
        }
        self.samples[self.count] = (x, y, now);
        self.count += 1;
        let mut first = 0;
        while self.count - first > 2 && now.saturating_sub(self.samples[first].2) > KEEP {
            first += 1;
        }
        if first != 0 {
            self.samples.copy_within(first..self.count, 0);
            self.count -= first;
        }
    }

    /// The finger at its last report, time and place.
    fn moved(&mut self, x: i32, y: i32, now: u64) {
        let now = now.max(self.last_t);
        self.last = (x, y);
        self.last_t = now;
        self.moves += 1;
        self.add(x, y, now);
    }

    /// A report too far from the last, too soon: another finger.
    fn jumped(&self, x: i32, y: i32, now: u64) -> bool {
        let (dx, dy) = ((x - self.last.0) as f32, (y - self.last.1) as f32);
        let d = math::sqrtf(dx * dx + dy * dy);
        d > JUMP as f32 && d * 1e9 > JUMP_SPEED * now.saturating_sub(self.last_t) as f32
    }

    /// The finger's speed into the tile as the morning's window took it (device px a second, y,
    /// down positive): from its report RECENT before the last to its lift, counted where it was
    /// last, so a finger that stood still before it let go throws nothing.
    fn throw(&self, lift: u64) -> f32 {
        let lift = lift.max(self.last_t);
        let from = (0..self.count).find(|&k| lift.saturating_sub(self.samples[k].2) <= RECENT).unwrap_or(self.count.saturating_sub(1));
        let (_, y, t) = self.samples[from];
        if lift <= t {
            return 0.0;
        }
        (self.last.1 - y) as f32 * 1e9 / (lift - t) as f32
    }

    /// The finger's speed (device px a second, x and y, down positive): the least-squares line
    /// through its reports over the last 1/24 s, at least 8 ms of them. `lift`: it let go then,
    /// counted where it was last if it had stood still before (STILL).
    fn velocity(&self, lift: Option<u64>) -> (f32, f32) {
        let lift = lift.filter(|&t| t > self.last_t + STILL);
        let n = self.count + lift.is_some() as usize;
        let at = |k: usize| if k < self.count { self.samples[k] } else { (self.last.0, self.last.1, lift.unwrap_or(0)) };
        let newest = at(n - 1).2;
        let mut first = n - 1;
        while first > 0 {
            let (span, before) = (newest.saturating_sub(at(first).2), newest.saturating_sub(at(first - 1).2));
            if before <= WINDOW || span < MIN_SPAN {
                first -= 1;
            } else {
                break;
            }
        }
        if first + 1 >= n {
            return (0.0, 0.0);
        }
        let m = (n - first) as f32;
        let t = |k: usize| newest.saturating_sub(at(k).2) as f32 * -1e-6;
        let (mut st, mut sx, mut sy) = (0.0f32, 0.0f32, 0.0f32);
        for k in first..n {
            st += t(k);
            sx += at(k).0 as f32;
            sy += at(k).1 as f32;
        }
        let (tm, xm, ym) = (st / m, sx / m, sy / m);
        let (mut stt, mut stx, mut sty) = (0.0f32, 0.0f32, 0.0f32);
        for k in first..n {
            let dt = t(k) - tm;
            stt += dt * dt;
            stx += dt * (at(k).0 as f32 - xm);
            sty += dt * (at(k).1 as f32 - ym);
        }
        if stt < 1e-6 {
            return (0.0, 0.0);
        }
        (stx / stt * 1000.0, sty / stt * 1000.0)
    }
}

/// How a swipe let go was decided (and, for the log, what it was read from).
#[derive(Clone, Copy, Debug)]
pub struct Decision {
    pub home: bool,
    pub why: &'static str,
    /// How far the finger rose (device px) and its speed (device px a second, down positive).
    pub rise: f32,
    pub vx: f32,
    pub vy: f32,
    /// The moves it reported, and the time from the last of them to the lift (ms).
    pub moves: u32,
    pub quiet_ms: u32,
}

/// Where a swipe let go at `now` goes: home, or back to its app. In the finger's own space (its
/// whole rise from where it came down), the same for every app wherever its tile is, and for the
/// agent (iPhone's order: home by speed or by distance first, then back if it is coming down,
/// then home if it flicked or went far).
fn decide(c: &Contact, peak: i32, now: u64) -> Decision {
    let (vx, vy) = c.velocity(Some(now));
    let rise = (c.origin.1 - c.last.1) as f32;
    let fell = (c.last.1 - peak) as f32;
    let (home, why) = if vy <= -V_HOME {
        (true, "fast")
    } else if rise >= D_HOME {
        (true, "far up")
    } else if vy >= V_BACK && vy >= vx.abs() && fell >= FELL {
        (false, "coming back down")
    } else if vy <= -FLICK && -vy >= 0.5 * vx.abs() && rise >= FLICK_RISE {
        (true, "flick")
    } else if rise - CARRY * vy >= FAR {
        (true, "far")
    } else {
        (false, "short")
    };
    let quiet_ms = (now.saturating_sub(c.last_t) / 1_000_000) as u32;
    Decision { home, why, rise, vx, vy, moves: c.moves, quiet_ms }
}

/// What the shell does with a report of a contact that came down in the edge strip (device.rs
/// `home_contact`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Edge {
    /// The system keeps it: nothing for the app.
    Kept,
    /// It became the gesture on this report (the agent's screen: its lip begins here).
    Began,
    /// It is not the gesture: the app's, from its start. The app gets a DOWN at `origin`, then
    /// this report as a MOVE (a finger still down) or an UP (a tap).
    Hand { origin: (i32, i32) },
    /// Let go as the gesture: home, or back to the app.
    Let { home: bool },
    /// Another finger took over: the gesture let go where it was last seen (`home` as `Let`),
    /// and this report is a new contact.
    Jumped { home: bool },
}

/// The window held by the finger.
#[derive(Clone, Copy)]
struct Track {
    from_y: f32,
    /// The finger's column when it took the window: the window scales about it.
    x0: f32,
    /// The progress the window had when it was taken (0 for an app at rest): it goes on from
    /// that scale, its foot under the finger.
    p0: f32,
    /// How far the window has followed the finger sideways.
    off_x: f32,
    /// The finger's last report and its speed then.
    last: (f32, f32),
    last_t: u64,
    v: (f32, f32),
    /// A window caught moving: how far it was from where the finger holds it, and how fast that
    /// changed, at `since`: it settles (`CATCH`).
    catch: Card,
    catch_v: Card,
    since: u64,
}

impl Track {
    /// The window held at `at` by the finger at (fx, fy).
    fn card(&self, fx: f32, fy: f32, at: u64) -> Card {
        let p = (self.p0 + (self.from_y - fy) / TRAVEL).clamp(-0.5, 1.5);
        let s = scale_for(p);
        let off = self.off_x + (fx - self.last.0) * follow(-self.v.1);
        let cy = H as f32 / 2.0 + CENTRE_Y * H as f32 * p + TRAVEL * self.p0;
        let held = Card { cx: W as f32 / 2.0 + off + (1.0 - s) * (self.x0 - W as f32 / 2.0), cy, s, a: 1.0 };
        let t = at.saturating_sub(self.since) as f32 * 1e-9;
        let k = |d: f32, v: f32| if d == 0.0 && v == 0.0 { 0.0 } else { settle(d, v, CATCH, t) };
        let mut card = Card {
            cx: held.cx + k(self.catch.cx, self.catch_v.cx),
            cy: held.cy + k(self.catch.cy, self.catch_v.cy),
            s: held.s + k(self.catch.s, self.catch_v.s),
            a: held.a + k(self.catch.a, self.catch_v.a),
        };
        card.a = card.a.clamp(0.0, 1.0);
        card.s = card.s.max(0.05);
        card
    }

    /// How far past its last report the finger's line is carried at `at` (s): at most AHEAD, and
    /// once no report came for STOPPED (it stood still), less and less, none after SETTLE more.
    fn ahead(&self, at: u64) -> f32 {
        let since = at.saturating_sub(self.last_t);
        let fade = if since <= STOPPED { 1.0 } else { (1.0 - (since - STOPPED) as f32 / SETTLE as f32).max(0.0) };
        since.min(AHEAD) as f32 * 1e-9 * fade
    }

    /// The window drawn at the refresh `at`: the finger's line carried on from its last report.
    fn shown(&self, at: u64) -> Card {
        let ahead = self.ahead(at);
        self.card(self.last.0 + self.v.0 * ahead, self.last.1 + self.v.1 * ahead, at)
    }

    /// The finger's line is still being let go of after its last report (frames go on until the
    /// window is under the finger that stopped).
    fn settling(&self, now: u64) -> bool {
        (self.v.0 != 0.0 || self.v.1 != 0.0) && now.saturating_sub(self.last_t) < STOPPED + SETTLE + A_REFRESH
    }

    /// Its speed at `at` (each part a second) with the finger going at `v`.
    fn speed(&self, at: u64, v: (f32, f32)) -> Card {
        let ahead = self.ahead(at);
        let (fx, fy) = (self.last.0 + self.v.0 * ahead, self.last.1 + self.v.1 * ahead);
        let h = 0.002;
        let a = self.card(fx, fy, at);
        let b = self.card(fx + v.0 * h, fy + v.1 * h, at + 2_000_000);
        b.less(a).scaled(1.0 / h)
    }

    /// Still settling a window caught moving.
    fn catching(&self, at: u64) -> bool {
        if self.catch.tiny() && self.catch_v.tiny() {
            return false;
        }
        let t = at.saturating_sub(self.since) as f32 * 1e-9;
        let w = core::f32::consts::TAU / CATCH;
        // (the settling is under a quarter pixel by then)
        t * w < 12.0
    }
}

impl Card {
    fn scaled(self, k: f32) -> Card {
        Card { cx: self.cx * k, cy: self.cy * k, s: self.s * k, a: self.a * k }
    }
}

/// The window let go: from where it was to the tile (home) or the glass (back), its middle, its
/// scale and its shape each on a spring of its own from the speed it had (`closeToTile`).
#[derive(Clone, Copy)]
struct Flight {
    from: Card,
    to: Card,
    /// Each part's speed when it was let go (a second).
    v: Card,
    /// The springs (response s, damping ratio) of the middle, the scale and the shape.
    springs: [(f32, f32); 3],
    /// The dip: for how long, and to what part of the tile's scale (home only).
    dip: Option<(f32, f32)>,
    t: f32,
    home: bool,
    /// The window drawn before the last frame, and the time between them (s).
    prev: Card,
    prev_dt: f32,
}

impl Flight {
    /// The window `t` s after the release, and whether every part has come to rest.
    fn at(&self, t: f32) -> (Card, bool) {
        let part = |from: f32, to: f32, v: f32, sp: (f32, f32), t: f32| {
            let spring = tokens::Spring { response: sp.0, damping_ratio: sp.1, stiffness: 0.0, damping: 0.0 };
            let (x, xv) = spring_at(&spring, from - to, v, t);
            (to + x, xv)
        };
        let (cx, vx) = part(self.from.cx, self.to.cx, self.v.cx, self.springs[0], t);
        let (cy, vy) = part(self.from.cy, self.to.cy, self.v.cy, self.springs[0], t);
        let (s, vs) = match self.dip {
            Some((seconds, k)) if t < seconds => part(self.from.s, self.to.s * k, self.v.s, self.springs[1], t),
            Some((seconds, k)) => {
                let (s1, v1) = part(self.from.s, self.to.s * k, self.v.s, self.springs[1], seconds);
                part(s1, self.to.s, v1, self.springs[1], t - seconds)
            }
            None => part(self.from.s, self.to.s, self.v.s, self.springs[1], t),
        };
        let (a, va) = part(self.from.a, self.to.a, self.v.a, self.springs[2], t);
        // (back to the glass: never past it, however fast it was let go; the over-damped spring
        // passes its place only when thrown toward it)
        let keep = |v: f32, from: f32, to: f32| if self.home { v } else if from > to { v.max(to) } else { v.min(to) };
        let (cx, cy) = (keep(cx, self.from.cx, self.to.cx), keep(cy, self.from.cy, self.to.cy));
        let (s, a) = (keep(s, self.from.s, self.to.s), keep(a, self.from.a, self.to.a));
        let card = Card { cx, cy, s: s.max(0.05), a: a.clamp(0.0, 1.0) };
        // (the shape in px of the app's picture: what is shown of its height)
        let span = H as f32 * self.to.s.max(0.05);
        let rest = (cx - self.to.cx).abs() < STOP_PX
            && (cy - self.to.cy).abs() < STOP_PX
            && vx.abs() < STOP_PX * 30.0
            && vy.abs() < STOP_PX * 30.0
            && (s - self.to.s).abs() < STOP_SCALE
            && vs.abs() < STOP_SCALE * 30.0
            && ((a - self.to.a) * span).abs() < STOP_SHAPE
            && (va * span).abs() < STOP_SHAPE * 30.0
            && self.dip.is_none_or(|(seconds, _)| t >= seconds);
        (card, rest)
    }
}

#[derive(Clone, Copy)]
enum Mode {
    /// On the opening's path (a tap's opening, a band hold's closing, a swipe let go): `p` on its
    /// spring.
    Path,
    /// Held by the finger on that path (the morning's window, `SWIPE_CARD` false): `p` puts its
    /// foot under the finger, from where it was (`initial`) when the finger took it.
    Follow { initial: f32 },
    /// Held by the finger.
    Held(Track),
    /// Let go.
    Flight(Flight),
}

/// What render_motion draws for the movement now.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Look {
    pub rect: Tile,
    pub corner: i32,
    /// The tile's face over the app (256: the face alone).
    pub cover: u32,
    /// The tile's plain box between the app and the face (motion_draw `Plan::plain`).
    pub plain: u32,
    /// How much of Home's light is kept round the window, in 32nds.
    pub keep: u32,
    /// The tile's place on Home, filled with Home's ground while the window is away.
    pub hole: Option<Tile>,
    /// The window is small: sampled from the app's frame made half size.
    pub small: bool,
    /// It soon will be: the half frame is made now.
    pub small_soon: bool,
    /// Home behind it at this part of its size, in 1024ths (motion_draw `Plan::zoom`).
    pub zoom: u32,
}

#[derive(Clone, Copy)]
pub struct Motion {
    pub owner: u32,
    pub tile: Tile,
    pub p: f32,
    pub goal: f32,
    pub dirty: bool,
    next_draw: Option<u64>,
    /// One of the panel's refreshes (ns), taken at the movement's first frame: every frame of
    /// it is read on this grid (`frame_at`).
    phase: Option<u64>,
    /// Display still held the buffer: the same frame is tried again then.
    retry: Option<u64>,
    contact: Option<Contact>,
    mode: Mode,
    /// The window as last drawn (held or let go).
    card: Card,
    initial: f32,
    initial_velocity: f32,
    elapsed: f32,
    stepped: u64,
    /// A finger let the app go (a swipe), rather than a tap opening it.
    released: bool,
    /// The tile is the one Home shows for the app (its own list, or the tile it was opened
    /// from): Home is told when the app lands in it, and gives way under it.
    pub at_home: bool,
    /// How fast the window was shrinking into its tile as it landed (a part of its size a
    /// second; 0 until it has).
    landing: f32,
    /// How hard the hand threw it home, as the same rate: the finger's speed when it let go,
    /// in THROWN_PX a second (wherever its tile is). A window at its smallest when the finger lets go creeps the last
    /// two percent into its tile, and the throw would be lost there; the tile takes this.
    thrown: f32,
    /// A throw home glides into its tile on this τ (s) instead of its spring (`glide_for`); 0:
    /// the spring.
    glide: f32,
    /// The app has not drawn its first frame: only the face is drawn (`surface`).
    face_only: bool,
    /// The app's first frame came after the face had grown past FACE_ONLY: the face fades from
    /// there on a MOVE spring of its own, from rest at FACE_ONLY (its time, s, and its p).
    reveal: Option<(f32, f32)>,
    /// The app drawn round the movement (its pid): the one that opened this one, so it does not
    /// vanish while the new one grows over it. None: Home.
    pub under: Option<u32>,
    /// Home's ground (0xAARRGGBB): the tile's place is filled with it while the window is away.
    pub ground: Option<u32>,
    /// The corner of Home's tiles (device px), from its list (`corner_of`).
    pub corner: Option<i32>,
    /// The window dipped into its tile itself (a hand's throw): Home's tile does not give way.
    window_dip: bool,
    /// How the last release was decided (for the log).
    pub decided: Option<Decision>,
}

impl Motion {
    pub fn opening(owner: u32, tile: Tile, now: u64) -> Self {
        Self {
            owner,
            tile,
            p: 0.0,
            goal: 1.0,
            dirty: true,
            next_draw: None,
            phase: None,
            retry: None,
            contact: None,
            mode: Mode::Path,
            card: Card::of(tile),
            initial: 0.0,
            initial_velocity: 0.0,
            elapsed: 0.0,
            stepped: now,
            released: false,
            at_home: false,
            landing: 0.0,
            thrown: 0.0,
            glide: 0.0,
            face_only: false,
            reveal: None,
            under: None,
            ground: None,
            corner: None,
            window_dip: false,
            decided: None,
        }
    }

    pub fn opened(owner: u32, tile: Tile, now: u64) -> Self {
        Self {
            p: 1.0,
            initial: 1.0,
            dirty: false,
            card: Card::FULL,
            ..Self::opening(owner, tile, now)
        }
    }

    /// The app in front sent home without a finger (the band held for a second, `home`):
    /// os/shell.js close(), on the closing spring into its tile, from rest.
    pub fn closing(owner: u32, tile: Tile, now: u64) -> Self {
        let mut motion = Self::opened(owner, tile, now);
        motion.retarget(0.0, true, now);
        motion
    }

    /// Turn the movement toward `goal` from where it is, at the speed it has now (an app still
    /// closing that is opened again turns back from there, as a spring caught in flight does):
    /// `released` picks the back spring over the opening's for a goal of 1.
    pub fn retarget(&mut self, goal: f32, released: bool, now: u64) {
        let now = now.max(self.stepped);
        if let Mode::Follow { .. } = self.mode {
            // (held on its path: it turns from where it stands, from rest)
            self.mode = Mode::Path;
            self.initial = self.p;
            self.initial_velocity = 0.0;
            self.elapsed = 0.0;
        }
        if SWIPE_CARD && goal == 0.0 && matches!(self.mode, Mode::Path) && self.p >= 0.999 && self.velocity() == 0.0 {
            // (the app at rest sent home, the band held or `home`: the whole app on one critically
            // damped spring into its tile, as a hand's close but without the dip)
            self.contact = None;
            self.goal = 0.0;
            self.released = released;
            self.fly(Card::FULL, Card::ZERO, Card::of(self.tile), [TO_TILE_KEY; 3], None, true, now);
            return;
        }
        if let Mode::Path = self.mode {
            let velocity = self.velocity();
            self.contact = None;
            self.initial = self.p;
            self.initial_velocity = velocity;
            self.goal = goal;
            self.released = released;
            self.elapsed = 0.0;
            // (p and its speed are the last frame's, read at the refresh it is shown on, which may
            // be ahead of `now`: the new spring starts there, or that time would be counted twice
            // and the first step after the turn would jump)
            self.stepped = now;
            self.landing = 0.0;
        self.thrown = 0.0;
        self.glide = 0.0;
            self.dirty = true;
            return;
        }
        // held or flying: it flies from where it is drawn, at the speed it has
        let (from, v) = (self.card, self.card_speed(now));
        self.contact = None;
        self.goal = goal;
        self.released = released;
        let (to, springs) = if goal == 0.0 {
            (Card::of(self.tile), [TO_TILE_KEY; 3])
        } else if released {
            (Card::FULL, [TO_APP_BACK; 3])
        } else {
            (Card::FULL, [(spring::MOVE.response, spring::MOVE.damping_ratio); 3])
        };
        self.fly(from, v, to, springs, None, goal == 0.0, now);
    }

    /// How fast it goes now on its path (p a second).
    fn velocity(&self) -> f32 {
        let d = self.initial - self.goal;
        if !matches!(self.mode, Mode::Path) || (d == 0.0 && self.initial_velocity == 0.0) || self.p == self.goal {
            return 0.0;
        }
        spring_at(&self.spring(), d, self.initial_velocity, self.elapsed).1
    }

    /// The window's speed now, each part a second.
    fn card_speed(&self, now: u64) -> Card {
        match self.mode {
            Mode::Path => {
                let h = 0.002;
                Card::path(self.tile, self.p + self.velocity() * h).less(Card::path(self.tile, self.p)).scaled(1.0 / h)
            }
            Mode::Held(t) => t.speed(now, t.v),
            Mode::Follow { .. } => Card::ZERO,
            Mode::Flight(f) => {
                let h = 0.002;
                f.at(f.t).0.less(f.at((f.t - h).max(0.0)).0).scaled(1.0 / h)
            }
        }
    }

    /// The window as it is drawn now.
    fn current(&self) -> Card {
        match self.mode {
            Mode::Path | Mode::Follow { .. } => Card::path(self.tile, self.p),
            _ => self.card,
        }
    }

    /// Opening from a tap: the earlier spring (the owner's, 3 December); going home and going
    /// back after a swipe: iPhone's.
    fn spring(&self) -> tokens::Spring {
        if self.goal == 0.0 {
            self.tile.close_spring()
        } else if self.released {
            self.tile.back_spring()
        } else {
            spring::MOVE
        }
    }

    /// Whether the app has a frame to show. Before its first one the movement runs on as
    /// designed with the face alone (render_motion draws only the face without an app), and
    /// if the face has grown past FACE_ONLY by the time the frame comes, the app shows through
    /// as the face fades on a MOVE spring of its own from FACE_ONLY: nothing stops and starts.
    pub fn surface(&mut self, ready: bool) {
        if !ready {
            self.face_only |= self.goal == 1.0;
            return;
        }
        // (into its own tile's box: once the app's share of the window has begun, `home_face`)
        let late = if self.at_home {
            open_shares(self.p).1 > 0
        } else {
            self.p > FACE_ONLY
        };
        if core::mem::take(&mut self.face_only) && matches!(self.mode, Mode::Path) && late && self.reveal.is_none() {
            self.reveal = Some((0.0, FACE_ONLY));
            self.dirty = true;
        }
    }

    /// The p the face's fade (`1 - smooth(0.2, 0.7, p)`) is read at: the movement's own, or,
    /// while an app that drew late shows through, the slower of it and the reveal's.
    pub fn cover_p(&self) -> f32 {
        match self.mode {
            Mode::Path => self.reveal.map_or(self.p, |(_, r)| r.min(self.p)),
            Mode::Follow { .. } => self.p,
            _ => self.card.a,
        }
    }

    /// When a contact resting undecided in the strip becomes a press (ns).
    fn press_at(&self) -> Option<u64> {
        let c = self.contact?;
        matches!(c.drag, Drag::Pending).then(|| c.since + if c.margin { MARGIN_WAIT } else { PENDING_MAX })
    }

    /// The runtime must wake for the next display frame independently of its service poll, and
    /// when a contact resting in the strip becomes a press.
    pub fn draw_deadline(&self, now: u64) -> Option<u64> {
        let held_still = match self.mode {
            Mode::Held(t) => !t.catching(now) && !t.settling(now),
            // (the morning's window is drawn where a report put it: a frame only when one moved it)
            Mode::Follow { .. } => true,
            _ => false,
        };
        let idle = self.shows_app() && self.retry.is_none();
        let frame = ((!held_still || self.dirty) && !idle).then_some(self.retry.or(self.next_draw).unwrap_or(now));
        match (frame, self.press_at()) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        }
    }

    /// The refresh a frame drawn at `now` is shown on, the time the movement is read at: the
    /// first of the panel's refreshes at least `least` (the least time to draw it and for
    /// Display's copy) after `now`. The grid is the panel's (`vsync`, one of its refreshes, when
    /// it is known), taken at the first frame and kept: however late the loop wakes within a
    /// frame, the positions stand an even period apart, as the panel shows them.
    pub fn frame_at(&mut self, now: u64, period: u64, least: u64, vsync: Option<u64>) -> u64 {
        let period = period.max(1);
        let ready = now + least;
        let phase = *self.phase.get_or_insert(vsync.unwrap_or(ready));
        if ready <= phase {
            phase - (phase - ready) / period * period
        } else {
            phase + (ready - phase).div_ceil(period) * period
        }
    }

    /// The frame for the refresh `at` is drawn: the next is drawn `budget` before the refresh
    /// after it.
    pub fn painted(&mut self, at: u64, period: u64, budget: u64) {
        self.next_draw = Some(at + period - budget.min(period));
        self.retry = None;
    }

    pub fn retry_at(&mut self, now: u64) {
        self.retry = Some(now + 1_000_000);
    }

    pub fn clear_retry(&mut self) {
        self.retry = None;
    }

    /// A finger came down in the strip (or the margin above it): undecided until it moves.
    pub fn grab(&mut self, x: i32, y: i32, now: u64) {
        if let Mode::Held(_) | Mode::Follow { .. } = self.mode {
            // a contact whose lift never came: the window goes back from where it is (and this
            // contact may catch it)
            self.retarget(1.0, true, now);
        }
        self.contact = Some(Contact::new(x, y, now, y < H - EDGE));
    }

    /// The app stands whole in its place: nothing of the movement is drawn (a finger waiting
    /// in the edge strip, before it is the gesture), so the app's own frames reach the screen.
    pub fn shows_app(&self) -> bool {
        matches!(self.mode, Mode::Path) && self.p >= 1.0 && self.goal == 1.0 && !self.dragging() && !self.face_only && self.reveal.is_none()
    }

    pub fn has_contact(&self) -> bool {
        self.contact.is_some()
    }

    pub fn dragging(&self) -> bool {
        self.contact.is_some_and(|c| matches!(c.drag, Drag::Vertical { .. }))
    }

    /// Where a contact began, while it has not become the Home gesture.
    pub fn pending_origin(&self) -> Option<(i32, i32)> {
        self.contact.filter(|c| matches!(c.drag, Drag::Pending)).map(|c| c.origin)
    }

    /// A contact rests undecided in the strip past its time (PENDING_MAX; MARGIN_WAIT above the
    /// strip): it is a press, the app's. Where it came down and where it is now: the app gets a
    /// DOWN at the first, and a MOVE to the second if it moved.
    pub fn press_due(&mut self, now: u64) -> Option<((i32, i32), (i32, i32))> {
        let due = self.press_at()?;
        if now < due {
            return None;
        }
        let c = self.contact.take()?;
        Some((c.origin, c.last))
    }

    /// The system lost the finger (its lift never came, Display took the touch away): a held
    /// window goes back to its app, never home; nothing else of the contact happens.
    pub fn cancel(&mut self, now: u64) {
        if self.contact.take().is_some() {
            if let Mode::Held(_) | Mode::Follow { .. } = self.mode {
                self.retarget(1.0, true, now);
            }
        }
    }

    /// The finger moved (device.rs: `touch` with a finger down).
    pub fn moved(&mut self, x: i32, y: i32, now: u64) -> Edge {
        self.touch(x, y, true, now)
    }

    /// A report of the contact that came down in the strip (`down`: the finger is on the glass;
    /// a lift's own place is not read, the controller's release need not carry one).
    pub fn touch(&mut self, x: i32, y: i32, down: bool, now: u64) -> Edge {
        let Some(mut c) = self.contact else { return Edge::Kept };
        if !down {
            if matches!(c.drag, Drag::Vertical { .. }) {
                let home = self.release(now);
                return Edge::Let { home };
            }
            // a tap: the app's, a DOWN where it began and the lift
            self.contact = None;
            return Edge::Hand { origin: c.origin };
        }
        if c.last == (x, y) {
            return Edge::Kept;
        }
        if matches!(c.drag, Drag::Vertical { .. }) && c.jumped(x, y, now) {
            let lift = now.min(c.last_t + REPORT_GAP).max(c.last_t);
            let home = self.release(lift);
            return Edge::Jumped { home };
        }
        let was_x = c.last.0;
        c.moved(x, y, now);
        let (dx, dy) = (x - c.origin.0, y - c.origin.1);
        let mut began = false;
        if let Drag::Pending = c.drag {
            let d2 = dx * dx + dy * dy;
            let up = dy < 0 && 2 * -dy >= dx.abs();
            let gesture = if c.margin {
                // above the strip: only a flick whose first move, carried back, began in it
                Some(d2 >= SLOP * SLOP && up && 2 * c.origin.1 - y >= H - EDGE)
            } else if d2 >= SLOP * SLOP && up {
                Some(true)
            } else if d2 >= HYSTERESIS * HYSTERESIS {
                Some(dy < 0 && dx.abs() as f32 <= WIDE * -dy as f32)
            } else {
                None
            };
            match gesture {
                Some(true) => {
                    c.drag = Drag::Vertical { from_y: c.origin.1 + dy.clamp(-SLOP, SLOP), peak: y };
                    began = true;
                }
                Some(false) => {
                    c.drag = Drag::Across;
                    self.contact = None;
                    return Edge::Hand { origin: c.origin };
                }
                None => {}
            }
        }
        if let Drag::Vertical { peak, .. } = &mut c.drag {
            *peak = (*peak).min(y);
        }
        self.contact = Some(c);
        if began {
            self.hold(&c, now);
            return Edge::Began;
        }
        if let (Mode::Follow { initial }, Drag::Vertical { from_y, .. }) = (self.mode, c.drag) {
            // the app's foot under the finger: where it was when the finger took it, and as far
            // again as the finger has risen since
            let rise = self.tile.rise_at(initial) - (y - from_y) as f32;
            let p = held_p(self.tile.raw_for_rise(rise).min(1.04));
            self.dirty |= p != self.p;
            self.p = p;
        }
        if let Mode::Held(mut t) = self.mode {
            let v = c.velocity(None);
            t.off_x += (x - was_x) as f32 * follow(-t.v.1);
            t.last = (x as f32, y as f32);
            t.last_t = c.last_t;
            t.v = v;
            self.mode = Mode::Held(t);
            self.dirty = true;
        }
        Edge::Kept
    }

    /// The contact became the gesture: the finger holds the window from where it is drawn. One
    /// still moving (an opening, a swipe going back) is caught: it settles under the finger from
    /// the speed it had (CATCH).
    fn hold(&mut self, c: &Contact, now: u64) {
        let Drag::Vertical { from_y, .. } = c.drag else { return };
        if !SWIPE_CARD {
            // the morning's window: it stops where it is (an opening, a swipe going back) and its
            // foot follows the finger from there, already for the report that made it the gesture
            // (`initial`: the finger's own place for it, under the rubber band)
            let initial = raw_for(match self.mode {
                Mode::Path | Mode::Follow { .. } => self.p,
                _ => self.card.a.clamp(SMALLEST, 1.0),
            }).max(SMALLEST);
            self.mode = Mode::Follow { initial };
            let rise = self.tile.rise_at(initial) - (c.last.1 - from_y) as f32;
            self.p = held_p(self.tile.raw_for_rise(rise).min(1.04));
            self.goal = 1.0;
            self.released = false;
            self.reveal = None;
            self.landing = 0.0;
        self.thrown = 0.0;
        self.glide = 0.0;
            self.dirty = true;
            self.stepped = now.max(self.stepped);
            return;
        }
        let moving = !matches!(self.mode, Mode::Path) || self.p < 1.0 || self.goal != 1.0;
        let was = self.current();
        let was_v = if moving { self.card_speed(now) } else { Card::ZERO };
        let (x, y) = (c.last.0 as f32, c.last.1 as f32);
        let mut t = Track {
            from_y: from_y as f32,
            x0: x,
            p0: if moving { progress_for(was.s) } else { 0.0 },
            off_x: 0.0,
            last: (x, y),
            last_t: c.last_t,
            v: (0.0, 0.0),
            catch: Card::ZERO,
            catch_v: Card::ZERO,
            since: now,
        };
        if moving {
            t.catch = was.less(t.card(x, y, now));
            t.catch_v = was_v;
        }
        self.mode = Mode::Held(t);
        self.card = t.card(x, y, now);
        self.goal = 1.0;
        self.released = false;
        self.reveal = None;
        self.landing = 0.0;
        self.thrown = 0.0;
        self.glide = 0.0;
        self.dirty = true;
        self.stepped = now.max(self.stepped);
    }

    /// The finger let go of the gesture at `now`: home or back (`decide`), and the window flies
    /// there from where it is, at the finger's speed. True: home.
    pub fn release(&mut self, now: u64) -> bool {
        let Some(c) = self.contact.take() else { return false };
        let Drag::Vertical { peak, .. } = c.drag else { return false };
        if let Mode::Follow { .. } = self.mode {
            return self.let_go_on_path(&c, peak, now);
        }
        let Mode::Held(t) = self.mode else { return false };
        let d = decide(&c, peak, now);
        self.decided = Some(d);
        let now = now.max(self.stepped);
        let from = t.shown(now);
        let v = t.speed(now, (d.vx, d.vy));
        self.goal = if d.home { 0.0 } else { 1.0 };
        self.released = true;
        if d.home {
            let (springs, dip) = self.to_tile(d.vy);
            self.fly(from, v, Card::of(self.tile), springs, dip, true, now);
        } else {
            self.fly(from, v, Card::FULL, [TO_APP_BACK; 3], None, false, now);
        }
        // the movement after the finger has its own grid, from the release's frame: the drag's
        // frames came only as the finger moved, and on their grid the first frames after the
        // release stood up to a refresh and a half apart (25 ms on the phone)
        self.phase = None;
        self.next_draw = None;
        d.home
    }

    /// The morning's window let go: home or back as `decide` says, on one spring along its path
    /// from where it stands, the finger's speed turned into the path's (rows a second into p a
    /// second where it is), so its foot goes on at the finger's speed. True: home.
    fn let_go_on_path(&mut self, c: &Contact, peak: i32, now: u64) -> bool {
        let d = decide(c, peak, now);
        self.decided = Some(d);
        let speed = c.throw(now);
        let now = now.max(self.stepped);
        let rise = self.tile.rise_at(self.p);
        let mut per_row = self.tile.p_for_rise(rise + 1.0) - self.tile.p_for_rise(rise);
        // Under the rubber band (HELD_SOFT) the app hardly follows the finger, and its speed read
        // through it would be lost: there it goes on at the finger's speed as the whole way home
        // measures it (the foot from the glass's to the tile's), and a finger held still lets it
        // settle.
        let banded = self.p < HELD_SOFT;
        if banded {
            per_row = -1.0 / (H as f32 - self.tile.foot_at(0.0)).max(EDGE as f32);
        }
        self.mode = Mode::Path;
        self.initial = self.p;
        self.initial_velocity = -speed * per_row;
        self.goal = if d.home { 0.0 } else { 1.0 };
        if d.home {
            // at most so fast that it glides in over MIN_FLIGHT without a leap on its first frame
            // (GLIDE_MOST times the even speed)
            let most = GLIDE_MOST * self.p / MIN_FLIGHT;
            self.initial_velocity = self.initial_velocity.max(-most);
        }
        self.glide = if d.home { self.glide_for(self.initial_velocity) } else { 0.0 };
        self.released = true;
        self.landing = 0.0;
        // (up is below 0)
        self.thrown = if d.home && speed < 0.0 { -speed / THROWN_PX } else { 0.0 };
        self.elapsed = 0.0;
        self.stepped = now;
        self.dirty = true;
        // the movement after the finger has its own grid, from the release's frame
        self.phase = None;
        self.next_draw = None;
        d.home
    }

    /// Fly from `from` going `v` to `to`, each part on its own spring (`Flight`), with the dip
    /// into the tile when a hand threw it home.
    fn fly(&mut self, from: Card, v: Card, to: Card, springs: [(f32, f32); 3], dip: Option<(f32, f32)>, home: bool, now: u64) {
        let f = Flight { from, to, v, springs, dip, t: 0.0, home, prev: from, prev_dt: 0.0 };
        self.window_dip = home && dip.is_some();
        self.mode = Mode::Flight(f);
        self.card = from;
        self.p = from.a;
        self.reveal = None;
        self.elapsed = 0.0;
        self.stepped = now;
        self.landing = 0.0;
        self.thrown = 0.0;
        self.glide = 0.0;
        self.dirty = true;
    }

    /// The springs into the tile for a hand's throw (its middle, its scale, its shape by the
    /// tile's size) and the dip for the hand's speed (`speed`, device px a second).
    fn to_tile(&self, speed: f32) -> ([(f32, f32); 3], Option<(f32, f32)>) {
        let t = self.tile;
        let layout = if 2 * t.w <= W {
            TO_TILE_LAYOUT_HALF
        } else if 4 * t.h >= 3 * t.w {
            TO_TILE_LAYOUT_LARGE
        } else {
            TO_TILE_LAYOUT_FULL
        };
        let pt = speed.abs() * PT_PER_PX;
        let k = ((pt - DIP_FROM) / (DIP_TO - DIP_FROM)).clamp(0.0, 1.0);
        ([TO_TILE_POSITION, TO_TILE_SCALE, layout], Some((DIP_SECONDS, DIP_SLOW + (DIP_FAST - DIP_SLOW) * k)))
    }

    /// The landing as Home is told it: how far its tile gives way, and on what spring. A window
    /// that dipped into its tile has given way itself: the tile does not again.
    pub fn landing_code_for(&self, rate: f32) -> u16 {
        if self.window_dip {
            (omega_for(rate) as u16).min(127) << 9
        } else {
            landing_code(rate)
        }
    }

    /// The swipe let go and the app is going back to fill the glass (for the log: "back").
    pub fn went_back(&self) -> bool {
        self.released && self.goal == 1.0
    }

    /// The app has landed in its tile (the closing is over).
    pub fn landed(&self) -> bool {
        self.goal == 0.0 && self.p == 0.0 && self.landing > 0.0
    }

    /// How far the tile gives way as the app lands in it (a part of its size): the app's own
    /// shrinking at the moment it lands goes on into the tile, which takes it on a critically
    /// damped spring (`LAND_OMEGA`): struck at the app's rate r (1/s), it is deepest at
    /// r / (LAND_OMEGA e). Kept between a hint and a few percent.
    pub fn nudge(&self) -> f32 {
        nudge_for(self.hit())
    }

    /// How hard it lands: as it came in (it now glides in with the throw, so that carries it).
    fn hit(&self) -> f32 {
        self.landing
    }

    /// The landing as Home is told it (`landing_code`).
    pub fn landed_code(&self) -> u16 {
        self.landing_code_for(self.hit())
    }

    /// How fast the tile gives way (1/s): the one at which it starts at the app's own rate,
    /// for the depth `nudge` (LAND_OMEGA to LAND_OMEGA_MOST).
    pub fn landing_omega(&self) -> f32 {
        omega_for(self.hit())
    }

    /// The landing to come, the moment a window on its path is let go toward its tile: in how
    /// many seconds from its last step it reaches the tile, and how fast it is shrinking then
    /// (a part of its size a second). Home is told then, so its tile gives way on the frame
    /// the window arrives (not a frame or two after Home hears of it). None while a finger
    /// holds it, on its way back, or on round four's flight.
    pub fn landing_ahead(&self) -> Option<(f32, f32)> {
        if let Mode::Flight(f) = self.mode {
            // (let go into the tile: when every part comes to rest there, and how fast its size
            // was changing a frame before)
            if !f.home || self.has_contact() {
                return None;
            }
            let mut t = f.t;
            while t < f.t + 1.5 {
                t += 0.004;
                if f.at(t).1 {
                    let (a, b) = (f.at((t - 1.0 / 60.0).max(0.0)).0, f.at(t).0);
                    let rate = ((a.s - b.s).abs() / b.s.max(0.05)) * 60.0;
                    return Some((t - f.t, rate));
                }
            }
            return None;
        }
        if !matches!(self.mode, Mode::Path) || self.goal != 0.0 || self.has_contact() || self.landing > 0.0 {
            return None;
        }
        let d = self.initial - self.goal;
        if d <= 0.0 {
            return None;
        }
        let mut t = self.elapsed;
        while t < self.elapsed + 1.5 {
            t += 0.0005;
            let (position, velocity) = self.path_at(d, self.initial_velocity, t);
            if position <= 0.0 {
                return Some((t - self.elapsed, self.rate_at_tile(velocity)));
            }
            if position.abs() < PRECISION && velocity.abs() < PRECISION * 20.0 {
                return Some((t - self.elapsed, self.rate_at_tile(velocity)));
            }
        }
        None
    }

    /// A throw home the close spring would land sooner than MIN_FLIGHT: it glides instead,
    /// leaving at the hand's speed and slowing as a coasting scroll does (e^(−t/τ)), into its
    /// tile at MIN_FLIGHT, still moving. The τ (s) for that, or 0: the spring.
    fn glide_for(&self, v: f32) -> f32 {
        let d = self.p;
        if d <= 0.0 || v >= 0.0 || -v * MIN_FLIGHT <= d {
            return 0.0;
        }
        let spring = self.tile.close_spring();
        let mut t = 0.0;
        while t < MIN_FLIGHT {
            t += 0.002;
            if spring_at(&spring, d, v, t).0 <= 0.0 {
                break;
            }
        }
        if t >= MIN_FLIGHT {
            return 0.0;
        }
        // −v τ (1 − e^(−T/τ)) = d: the way grows with τ from 0 to −v T
        let (mut lo, mut hi) = (1e-4f32, 50.0f32);
        for _ in 0..40 {
            let mid = math::sqrtf(lo * hi);
            if -v * mid * (1.0 - math::expf(-MIN_FLIGHT / mid)) < d { lo = mid } else { hi = mid }
        }
        hi
    }

    /// Where the window is on its way `t` s after it was let go, from `d` of its way going `v`,
    /// and how fast: its glide (`glide`), or its spring.
    fn path_at(&self, d: f32, v: f32, t: f32) -> (f32, f32) {
        if self.glide > 0.0 {
            let k = math::expf(-t / self.glide);
            (d + v * self.glide * (1.0 - k), v * k)
        } else {
            spring_at(&self.spring(), d, v, t)
        }
    }

    /// The app's shrinking as it lands, a part of its size a second, for a speed of `v` along
    /// its path.
    fn rate_at_tile(&self, v: f32) -> f32 {
        let (w, h) = self.tile.size_at(0.0);
        let (w1, h1) = self.tile.size_at(0.01);
        (v.abs() * ((w1 - w) / w).max((h1 - h) / h) / 0.01).max(1e-3)
    }

    /// The window began from the app shown, not from a tap on its tile: held by the finger, let
    /// go (home or back), or sent home.
    fn from_shown(&self) -> bool {
        match self.mode {
            Mode::Follow { .. } => true,
            Mode::Path => self.goal == 0.0 || self.released,
            _ => false,
        }
    }

    /// Let the top land as the tile gives way to the app. Otherwise the last few
    /// rows of Home hang above a dark app throughout the spring's slow tail.
    /// Only lift within the header, keeping the foot and horizontal path intact.
    fn land_header(mut rect: Tile, p: f32) -> Tile {
        let band = tokens::device::HANDSET.safe_top * tokens::device::HANDSET.scale;
        if rect.y > 0 && (rect.y as f32) < band {
            let t = ((p - 0.35) / (FACE_GONE - 0.35)).clamp(0., 1.);
            let lift = (band - rect.y as f32).min(rect.y as f32);
            let dy = round(lift * t * t * (3. - 2. * t));
            rect.y -= dy;
            rect.h += dy;
        }
        rect
    }

    /// What is drawn now; `corner`: the tile's own corner (device px).
    pub fn look(&self, corner: i32) -> Look {
        let tile = self.tile;
        let (card, rect, rounded) = match self.mode {
            Mode::Path | Mode::Follow { .. } => {
                let mut rect = tile.at(self.p);
                if cfg!(band_over_app) {
                    rect = Self::land_header(rect, self.p);
                }
                (Card::path(tile, self.p), rect, tile.cut_corner(rect, self.p, corner))
            }
            _ => {
                let rect = self.card.rect(tile);
                // held: the glass's own corner (from none at full size, where the app at rest is
                // not cut, to all of it a few percent smaller); let go into its tile, from that to
                // the tile's own with its shape (closeToTile: the corner goes with the layout)
                let s = self.card.s.min(1.0);
                let glass = SCREEN_CORNER as f32 * ((1.0 - s) / 0.03).clamp(0.0, 1.0);
                let a = self.card.a.clamp(0.0, 1.0);
                (self.card, rect, round(corner as f32 + (glass - corner as f32) * a).max(0))
            }
        };
        // On its path (an opening, the morning's window held and let go) Home stays lit; round
        // four's card dims Home.
        let on_path = matches!(self.mode, Mode::Path | Mode::Follow { .. });
        // On that path between its own tile and the glass, either way (a tap's opening, the window
        // held, let go or sent home), it is one picture at a time: the tile's face, the tile's
        // plain box, the app, never two of them over each other (the owner, 9 December: a clone
        // of the tile over the app). The tile's place is Home's ground while the window is away:
        // the window does not always cover it (a low, short tile's foot shows under a window cut
        // to the screen's shape), and the tile was seen twice, beside the window and in it.
        let own_tile = on_path && self.at_home;
        let (cover, plain) = if own_tile {
            let (face, app) = if self.from_shown() {
                // going home: by how near the tile it is (`home_face`), over its slow last frames
                let (face, plain) = home_face(tile, rect);
                (face, 256 - face - plain)
            } else {
                // a tap's opening: by its way, as its first frames go fastest (`open_shares`)
                open_shares(self.p)
            };
            // An app that has not drawn yet leaves its share to the box, and one that drew late
            // comes out of the box on the reveal's spring, never at once.
            let app = if self.face_only {
                0
            } else if let Some((_, r)) = self.reveal {
                let v = ((r - FACE_ONLY) / (FACE_GONE - FACE_ONLY)).clamp(0.0, 1.0);
                app.min(round(v * v * (3.0 - 2.0 * v) * 256.0) as u32)
            } else {
                app
            };
            (face, 256 - face - app)
        } else if !on_path && self.at_home && self.goal == 0.0 {
            // the card going into its own tile: by how far its shape has turned into the tile's
            // (closeToTile.face), the app into the box first, then the face out of it
            card_face(shape_way(tile, rect))
        } else if !on_path && self.at_home {
            // held, or going back to the glass: the app alone
            (0, 0)
        } else {
            let u = ((self.cover_p() - FACE_ONLY) / (FACE_GONE - FACE_ONLY)).clamp(0.0, 1.0);
            (((1.0 - u * u * (3.0 - 2.0 * u)) * 256.0) as u32, 0)
        };
        let a = card.a.clamp(0.0, 1.0);
        let dim = if on_path { 0.0 } else { a * (DIM * card.s.min(1.0)).max(DIM_LEAST) };
        let keep = 32 - round(dim * 32.0).clamp(0, 32) as u32;
        // and a little smaller, as it is dimmed (closeToTile.behind.scale), whole again as the
        // window turns into its tile
        let zoom = if on_path { 1024 } else { 1024 - round(HOME_SMALLER * a * 1024.0).clamp(0, 512) as u32 };
        let away = rect != tile && (!on_path || own_tile);
        // (round four's card only: an opening grows out of the face, and the app it shows is
        // still drawing its first frames; the morning's window is sampled between pixels from
        // the app's own frame, motion_draw SMOOTH_BELOW: making the half frame during its
        // flight took a frame from it on the phone, a 26 ms gap after a flick into a half tile)
        let swiped = !on_path;
        let s = card.s;
        Look {
            rect,
            corner: rounded,
            cover,
            plain,
            keep,
            hole: (self.at_home && self.ground.is_some() && away).then_some(tile),
            small: swiped && s < SMALL,
            small_soon: swiped && s < SMALL_SOON,
            zoom,
        }
    }

    pub fn advance(&mut self, now: u64) -> bool {
        match self.mode {
            Mode::Held(t) => {
                // the window where the finger is at the refresh this frame is shown on
                let card = t.shown(now);
                if t.catching(now) || t.settling(now) {
                    self.dirty |= card != self.card;
                }
                self.card = card;
                self.p = card.a;
                return false;
            }
            // (the morning's window is where the reports put it)
            Mode::Follow { .. } => return false,
            Mode::Flight(f) => return self.fly_on(f, now),
            Mode::Path => {}
        }
        // (never back in time: a frame read before the release or the tap does not move it)
        let now = now.max(self.stepped);
        let dt = ((now - self.stepped) as f32 * 1e-9).min(0.064);
        let dt = dt / SLOW;
        self.elapsed += dt;
        self.stepped = now;
        if let Some((t, _)) = self.reveal {
            let t = t + dt;
            let (position, velocity) = spring_at(&spring::MOVE, FACE_ONLY - 1.0, 0.0, t);
            let r = 1.0 + position;
            let over = r >= FACE_GONE || (position.abs() < PRECISION && velocity.abs() < PRECISION * 20.0);
            self.reveal = (!over).then_some((t, r));
            self.dirty = true;
        }
        let d = self.initial - self.goal;
        let (position, velocity) = self.path_at(d, self.initial_velocity, self.elapsed);
        // Never past its place: the app lands in its tile the moment it reaches it (what is left
        // of its speed the tile takes, `nudge`), and it fills the glass again without going
        // beyond it. (iPhone's springs would carry it on by a percent or two and back.)
        let crossed = d != 0.0 && position * d <= 0.0;
        let settled = position.abs() < PRECISION && velocity.abs() < PRECISION * 20.0;
        let done = crossed || settled;
        if done && self.goal == 0.0 {
            // the app's shrinking as it lands, a part of its size a second
            self.landing = self.rate_at_tile(velocity);
        }
        let p = if done { self.goal } else { self.goal + position };
        self.dirty |= self.p != p;
        self.p = p;
        // An app that has not drawn yet waits whole, its face filling the glass at rest (nothing
        // moves, so nothing stops); one that drew late is over once its face has faded.
        let waiting = self.goal == 1.0 && (self.face_only || self.reveal.is_some());
        // A finger waiting to cross the edge slop still owns its contact when the app settles.
        done && !waiting && !self.has_contact()
    }

    /// The window let go, a frame on: it lands in its tile the moment its clock reaches it (the
    /// window is the tile on that frame, and Home is told), or it is back filling the glass.
    fn fly_on(&mut self, mut f: Flight, now: u64) -> bool {
        let now = now.max(self.stepped);
        let dt = ((now - self.stepped) as f32 * 1e-9).min(0.064);
        self.stepped = now;
        if dt > 0.0 {
            f.prev = self.card;
            f.prev_dt = dt;
        }
        f.t += dt / SLOW;
        let (card, rest) = f.at(f.t);
        let tile = self.tile;
        if f.home && rest {
            // landed: how hard it came in on its last frame (its size changing, or the whole of it
            // arriving, a part of the tile's size a second) goes on into the tile
            let (tw, th) = (f.to.s, f.to.height(tile));
            let was = f.prev;
            let rate = if f.prev_dt > 0.0 {
                let size = ((was.s - tw).abs() / tw).max((was.height(tile) - th).abs() / th);
                let (dx, dy) = (was.cx - f.to.cx, was.cy - f.to.cy);
                let arriving = math::sqrtf(dx * dx + dy * dy) / tile.w.max(tile.h) as f32;
                size.max(arriving) / f.prev_dt
            } else {
                0.0
            };
            self.card = f.to;
            self.mode = Mode::Path;
            self.p = 0.0;
            self.initial = 0.0;
            self.initial_velocity = 0.0;
            self.landing = rate.max(1e-3);
            self.dirty = true;
            return !self.has_contact();
        }
        let full = Card::FULL.rect(tile);
        let settled = !f.home && (rest || card.rect(tile) == full);
        if settled {
            self.card = Card::FULL;
            self.mode = Mode::Path;
            self.p = 1.0;
            self.initial = 1.0;
            self.initial_velocity = 0.0;
            self.elapsed = 0.0;
            self.dirty = true;
            let waiting = self.face_only;
            return !waiting && !self.has_contact();
        }
        self.dirty |= card != self.card;
        self.card = card;
        self.p = card.a;
        self.mode = Mode::Flight(f);
        false
    }

    /// The Home gesture recognised on the agent's own screen: its finger, as the agent's lip
    /// (None while the contact is not a drag up).
    pub fn lip(&self) -> Option<Lip> {
        let contact = self.contact?;
        let Drag::Vertical { from_y, .. } = contact.drag else { return None };
        Some(Lip { contact, from: from_y, p: 1.0 })
    }
}

/// The agent's screen is left from the bottom edge as any application is (Faceplate round 35),
/// but it is no app shrinking into a tile: it IS the liquid's outline at p, which follows the
/// finger (os/agent.js `lip`: `p.set(clamp(1 + dy / span(), 0.02, 1.02))`, span the screen less
/// 30 logical px; here in device px). Display draws the outline (status_band.rs `track`).
pub const LIP_SPAN: f32 = (H - 60) as f32;

/// A finger holding the agent's screen from the bottom edge.
#[derive(Clone, Copy)]
pub struct Lip {
    contact: Contact,
    /// The row its way counts from: where it came down, and the slop taken off, so the screen
    /// does not jump as the drag is recognised (gesture.js `oy`).
    from: i32,
    /// The p the screen stands at (Display's answer to the finger's last move: it counts from
    /// where a screen still going back to 1 was caught).
    pub p: f32,
}

impl Lip {
    /// The finger's way since the drag began, a share of the span (up is negative).
    pub fn way(&self) -> f32 {
        (self.contact.last.1 - self.from) as f32 / LIP_SPAN
    }

    /// The finger moved: true if its way changed.
    pub fn moved(&mut self, x: i32, y: i32, now: u64) -> bool {
        if self.contact.last == (x, y) {
            return false;
        }
        let was = self.contact.last.1;
        self.contact.moved(x, y, now);
        if let Drag::Vertical { peak, .. } = &mut self.contact.drag {
            *peak = (*peak).min(y);
        }
        y != was
    }

    /// How a lift at `now` is decided: as any app's swipe is (`decide`), the same rule.
    pub fn decision(&self, now: u64) -> Decision {
        let peak = match self.contact.drag {
            Drag::Vertical { peak, .. } => peak,
            _ => self.contact.last.1,
        };
        decide(&self.contact, peak, now)
    }

    /// The finger let go at `now`: whether the screen closes, and the hand's speed in p a
    /// second (the closing and the return keep it).
    pub fn release(&mut self, now: u64) -> (bool, f32) {
        let d = self.decision(now);
        (d.home, d.vy / LIP_SPAN)
    }

    /// How many moves it reported, and its last row (for the log).
    pub fn moves(&self) -> (u32, i32) {
        (self.contact.moves, self.contact.last.1)
    }

    /// Where the finger was last reported.
    pub fn last(&self) -> (i32, i32) {
        self.contact.last
    }

    /// A report at (x, y) is another finger (as for any app's swipe, `Contact::jumped`): when the
    /// swipe's own finger let go (its next report's time at the latest).
    pub fn jumped(&self, x: i32, y: i32, now: u64) -> Option<u64> {
        self.contact.jumped(x, y, now).then(|| now.min(self.contact.last_t + REPORT_GAP).max(self.contact.last_t))
    }

    /// How long (s) a screen let go at `p` with `v` (p a second) takes on its way back to 1 to
    /// reach `to`: agent.js `p.to(1, { velocity })` on p's own spring, 'sheet' (Display's
    /// `track_back` runs the same). 0 if it is there already; None if it never gets there.
    pub fn back_after(p: f32, v: f32, to: f32) -> Option<f32> {
        if p >= to {
            return Some(0.0);
        }
        let v = v.clamp(-40.0, 40.0);
        (1..=2000).map(|ms| ms as f32 / 1000.0).find(|&t| 1.0 + spring_at(&spring::SHEET, p - 1.0, v, t).0 >= to)
    }
}

/// When the `k`th of `n` touch reports taken together at `now` was most likely made: the ring
/// carries no time, and a batch waits while a frame is drawn, so its reports are spread back
/// from `now` at the controller's pace, never before the batch before it (`prev`). Read with
/// one time for all, the finger's speed at the release was misjudged by the wait.
pub fn report_time(prev: u64, now: u64, k: usize, n: usize) -> u64 {
    if n <= 1 || k + 1 >= n {
        return now;
    }
    let step = (now.saturating_sub(prev) / n as u64).min(REPORT_GAP);
    now - (n - 1 - k) as u64 * step
}

/// Every touch report waiting, in order, into `out`: `take(sample)` asks for the next batch
/// (`sample`: and the controller's state now, only the first time) and gives its reports and how
/// many. Display answers at most `full` a time (one slot kept for a band press handed over): a
/// full batch is followed by another, at most eight. How many there were, and whether they were
/// all taken. (They are one run: the caller spreads them back together, `report_time`, from
/// when the last was taken.)
pub fn drain_reports<T: Copy, const N: usize>(
    full: usize,
    out: &mut [T],
    mut take: impl FnMut(bool) -> ([T; N], usize),
) -> (usize, bool) {
    let mut count = 0;
    for k in 0..8 {
        let (reports, n) = take(k == 0);
        for &r in &reports[..n.min(N)] {
            if count < out.len() {
                out[count] = r;
                count += 1;
            }
        }
        if n + 1 < full {
            return (count, true);
        }
    }
    (count, false)
}

/// A report of a contact the system ended while the finger was still down (`swallow`): it is no
/// one's until the finger lifts. False: the report goes on as any other.
pub fn swallowed(swallow: &mut bool, down: bool) -> bool {
    if !*swallow {
        return false;
    }
    if !down {
        *swallow = false;
    }
    true
}

/// A spring of `s`'s response and damping ratio, let go `d` from its rest at speed `v` (toward
/// rest is the sign that takes `d` to 0): where it is and how fast it goes `t` s later.
fn spring_at(s: &tokens::Spring, d: f32, v: f32, t: f32) -> (f32, f32) {
    let w = core::f32::consts::TAU / s.response;
    let z = s.damping_ratio;
    if z < 0.999 {
        let a = z * w;
        let wd = w * math::sqrtf(1.0 - z * z);
        let c = (v + a * d) / wd;
        let e = math::expf(-a * t);
        let cos = math::sinf(wd * t + core::f32::consts::FRAC_PI_2);
        let sin = math::sinf(wd * t);
        (e * (d * cos + c * sin), e * ((c * wd - a * d) * cos - (a * c + d * wd) * sin))
    } else if z <= 1.001 {
        let c = v + w * d;
        let e = math::expf(-w * t);
        (e * (d + c * t), e * (c - w * (d + c * t)))
    } else {
        let root = w * math::sqrtf(z * z - 1.0);
        let (r1, r2) = (-z * w + root, -z * w - root);
        let c2 = (v - r1 * d) / (r2 - r1);
        let c1 = d - c2;
        let (e1, e2) = (math::expf(r1 * t), math::expf(r2 * t));
        (c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn opened() -> Motion {
        Motion::opened(1, Tile::fallback(), 0)
    }
    const PERIOD: u64 = 16_666_667;
    const MS: u64 = 1_000_000;

    #[test]
    fn a_cold_open_grows_on_without_a_stop_and_its_face_fades_when_the_app_draws() {
        // (the movement used to freeze at FACE_ONLY until the first frame, from about 6.5 p a
        // second, and start again at that speed)
        let tile = Tile { x: 368, y: 1300, w: 328, h: 160 };
        let mut cold = Motion::opening(1, tile, 0);
        let mut warm = Motion::opening(1, tile, 0);
        let mut steps = Vec::new();
        let mut last = 0.0f32;
        for k in 1..=40u64 {
            cold.surface(false);
            warm.surface(true);
            let done = cold.advance(k * PERIOD);
            warm.advance(k * PERIOD);
            assert_eq!(cold.p, warm.p, "the face grows on the designed curve");
            assert!(!done, "it waits whole for the app");
            steps.push(cold.p - last);
            last = cold.p;
        }
        // through FACE_ONLY without a stop: every step until it is nearly there moves it on
        let through = steps.iter().take_while(|_| true).position(|&s| s <= 0.0).unwrap_or(steps.len());
        assert!(cold.p == 1.0 && through >= 10, "{steps:?}");
        assert!(!cold.shows_app(), "the face, not the app, fills the glass");
        // the app draws: its face fades from FACE_ONLY's cover, on a spring from rest
        cold.surface(true);
        assert!((cold.cover_p() - FACE_ONLY).abs() < 1e-6);
        let mut was = cold.cover_p();
        let mut first = None;
        let mut n = 0;
        for k in 41..100u64 {
            n += 1;
            let done = cold.advance(k * PERIOD);
            let c = cold.cover_p();
            assert!(c >= was - 1e-6, "the face only fades: {was} then {c}");
            first.get_or_insert(c - was);
            was = c;
            if done {
                break;
            }
        }
        assert!(first.unwrap() < 0.05, "from rest: {first:?}");
        assert!(cold.shows_app() && n <= 20, "faded within a third of a second: {n} frames");
        // an app that draws before the face has grown that far needs no fade of its own
        let mut m = Motion::opening(1, tile, 0);
        m.surface(false);
        m.advance(PERIOD);
        assert!(m.p < FACE_ONLY);
        m.surface(true);
        assert_eq!(m.cover_p(), m.p);
    }

    #[test]
    fn the_movement_after_a_release_keeps_a_frame_a_refresh() {
        let tile = Tile { x: 368, y: 1300, w: 328, h: 160 };
        let mut m = Motion::opened(1, tile, 0);
        m.grab(360, 1590, 0);
        // the drag draws on its own grid, from its first frame
        m.moved(360, 1500, 3_000_000);
        let first = m.frame_at(3_000_000, PERIOD, PERIOD / 8, None);
        m.advance(first);
        m.painted(first, PERIOD, PERIOD / 2);
        // let go 87 ms later, at no particular point of that grid
        m.release(90_300_000);
        let due = m.draw_deadline(90_300_000).unwrap();
        assert_eq!(due, 90_300_000, "drawn at once");
        let at = m.frame_at(due, PERIOD, PERIOD / 8, None);
        assert!(at - due <= PERIOD / 8 + 1, "read where it is shown: {}", at - due);
        m.advance(at);
        m.painted(at, PERIOD, PERIOD / 2);
        let next = m.frame_at(m.draw_deadline(0).unwrap(), PERIOD, PERIOD / 8, None);
        assert_eq!(next - at, PERIOD, "a refresh apart");
    }

    #[test]
    fn frames_are_read_on_the_panels_grid_however_late_the_loop_wakes() {
        // (the spring used to be read whenever the loop reached motion_tick, which wandered by
        // milliseconds from frame to frame)
        let tile = Tile { x: 368, y: 1300, w: 328, h: 160 };
        let budget = PERIOD / 2;
        let least = PERIOD / 4;
        let vsync = 3_000_000;
        let mut steady = Motion::opening(1, tile, 1_000_000);
        let mut jittery = Motion::opening(1, tile, 1_000_000);
        // woken up to 4 ms late (poll_runtime, the touches, the band before motion_tick)
        let jitter = [0u64, 3_100_000, 700_000, 3_900_000, 1_200_000, 2_400_000, 0, 4_000_000];
        let mut shown = Vec::new();
        for k in 0..24usize {
            let due = |m: &Motion| m.draw_deadline(1_000_000).unwrap();
            let (a, b) = (due(&steady), due(&jittery));
            let at_a = steady.frame_at(a, PERIOD, least, Some(vsync));
            let at_b = jittery.frame_at(b + jitter[k % jitter.len()], PERIOD, least, Some(vsync + 7 * PERIOD));
            assert_eq!(at_a, at_b, "frame {k}: the same refresh");
            assert_eq!((at_a - vsync) % PERIOD, 0, "on the panel's refreshes");
            steady.advance(at_a);
            jittery.advance(at_b);
            assert_eq!(steady.p, jittery.p, "frame {k}: the same position");
            steady.painted(at_a, PERIOD, budget);
            jittery.painted(at_b, PERIOD, budget);
            shown.push(at_a);
        }
        assert!(shown.windows(2).all(|w| w[1] - w[0] == PERIOD), "an even period apart: {shown:?}");
        // the next frame is drawn the budget before the refresh after it
        assert_eq!(steady.draw_deadline(0), Some(shown[23] + PERIOD - budget));
        // a frame the loop reaches too late for its refresh is read at the next, still on the grid
        let late = shown[23] + PERIOD - least + 1;
        assert_eq!(steady.frame_at(late, PERIOD, least, None), shown[23] + 2 * PERIOD);
        // Display held the buffer: tried again a millisecond later, for the same refresh
        steady.retry_at(shown[23] + PERIOD - budget);
        assert_eq!(steady.draw_deadline(0), Some(shown[23] + PERIOD - budget + 1_000_000));
        assert_eq!(steady.frame_at(shown[23] + PERIOD - budget + 1_000_000, PERIOD, least, None), shown[23] + PERIOD);
        // the first frame of an open already moves: it is read at the refresh it is shown on
        let mut m = Motion::opening(1, tile, 10_000_000);
        let at = m.frame_at(10_000_000, PERIOD, least, Some(vsync));
        assert!(at >= 10_000_000 + least && at < 10_000_000 + least + PERIOD);
        m.advance(at);
        assert!(m.p > 0.0);
    }

    /// The window's foot, the finger's row less where its rise counts from: they stay together.
    fn foot(m: &Motion) -> i32 {
        let r = m.look(16).rect;
        r.y + r.h
    }

    #[test]
    fn first_move_and_velocity_survive_release() {
        // (rewritten for the window that follows the finger as iPhone's does: the foot under
        // the finger, not a crop rising from the tile's path)
        let mut m = opened();
        m.grab(359, 1590, 0);
        m.moved(359, 1584, 1_000_000);
        assert!(!m.dragging(), "inside the slop");
        m.moved(359, 1580, 2_000_000);
        m.advance(2_000_000);
        // past the slop, 2 rows of rise: the foot is 2 rows up
        assert_eq!(foot(&m), H - 2);
        m.moved(359, 1460, 16_000_000);
        m.advance(16_000_000);
        assert_eq!(foot(&m), H - 122);
        assert!(!m.release(18_000_000) || m.goal == 0.0);
        assert_eq!(m.goal, 0.0);
        // it goes on at the finger's speed and lands in the tile, never back up
        let fr = rects(&mut m, 18_000_000);
        let (last, done) = *fr.last().unwrap();
        assert!(done && last == m.tile && m.landed(), "{fr:?}");
    }

    #[test]
    fn frame_deadlines_do_not_drift_to_the_service_poll() {
        // (the grid is now the panel's refreshes, a frame drawn the budget before each)
        let mut m = Motion::opening(1, Tile::fallback(), 0);
        let (period, budget) = (16_666_667, 8_000_000);
        assert_eq!(m.draw_deadline(0), Some(0));
        let at = m.frame_at(0, period, 4_000_000, Some(period));
        assert_eq!(at, period);
        m.painted(at, period, budget);
        assert_eq!(m.draw_deadline(16_000_000), Some(2 * period - budget));
        // woken a millisecond late: the same refresh, and the next wake stays on the grid
        let at = m.frame_at(2 * period - budget + 1_000_000, period, 4_000_000, None);
        assert_eq!(at, 2 * period);
        m.painted(at, period, budget);
        assert_eq!(m.draw_deadline(0), Some(3 * period - budget));
        // woken frames late: the next refresh it can make
        let at = m.frame_at(4 * period + 500_000, period, 4_000_000, None);
        assert_eq!(at, 5 * period);
        m.painted(at, period, budget);
        assert_eq!(m.draw_deadline(0), Some(6 * period - budget));
        // an app standing whole needs no frame (a finger resting in the strip): only its press
        let mut m = opened();
        assert_eq!(m.draw_deadline(0), None);
        m.grab(300, 1580, 5 * MS);
        assert_eq!(m.draw_deadline(6 * MS), Some(5 * MS + PENDING_MAX));
    }

    /// The window's four edges.
    fn edges(r: Tile) -> [i32; 4] {
        [r.x, r.y, r.x + r.w, r.y + r.h]
    }
    fn step(a: Tile, b: Tile) -> i32 {
        edges(a).iter().zip(edges(b)).map(|(p, q)| (p - q).abs()).max().unwrap()
    }

    #[test]
    fn an_app_closing_that_is_opened_again_turns_back_without_a_jump() {
        for tile in TILES {
            let mut m = Motion::opened(1, tile, 0);
            let at = swipe(&mut m, 10, 12, 16_666_667);
            assert_eq!(m.goal, 0.0);
            // two frames into the close, its tile is tapped
            let mut t = at;
            let mut rs = vec![m.look(16).rect];
            for _ in 0..2 {
                t += PERIOD;
                m.advance(t);
                rs.push(m.look(16).rect);
            }
            let speed = step(rs[1], rs[2]);
            m.retarget(1.0, false, t);
            assert_eq!((m.goal, m.went_back(), m.landed()), (1.0, false, false));
            // it goes on the way it was going for a moment, turning, never jumping
            t += PERIOD;
            m.advance(t);
            let first = step(rs[2], m.look(16).rect);
            assert!(first <= speed + 4, "no jump: {first} after a step of {speed}");
            let fr = rects(&mut m, t);
            assert_eq!(fr.last().unwrap().0, Tile { x: 0, y: 0, w: W, h: H }, "it opens again: {fr:?}");
            assert!(m.shows_app());
        }
    }

    #[test]
    fn a_turn_between_frames_starts_from_the_last_frames_time() {
        // A frame is read at the refresh it is shown on, ahead of the loop's clock: a turn
        // (`home`, the band held, the tile tapped again) taken before that refresh starts the
        // new spring from it, exactly as a turn taken at that refresh would.
        let tile = TILES[2];
        let shown = 5 * PERIOD;
        let mut a = Motion::opening(1, tile, 0);
        a.advance(shown);
        let mut b = a;
        a.retarget(0.0, true, shown - 12_000_000);
        b.retarget(0.0, true, shown);
        for k in 1..=4u64 {
            a.advance(shown + k * PERIOD);
            b.advance(shown + k * PERIOD);
            assert_eq!(a.p, b.p, "frame {k}");
        }
    }

    #[test]
    fn a_band_hold_closes_on_the_close_spring_into_the_tile() {
        for tile in TILES {
            let mut m = Motion::closing(1, tile, 0);
            assert!(m.goal == 0.0 && m.p == 1.0 && !m.shows_app());
            let fr = frames(&mut m, 0);
            assert!(m.landed() && fr.iter().all(|&(p, _)| p >= 0.0), "{fr:?}");
            // from rest: the first frame barely moves
            assert!(1.0 - fr[0].0 < 0.05, "{fr:?}");
            assert!(fr.len() <= 36, "{} frames", fr.len());
            assert!((NUDGE_LEAST..=NUDGE_MOST).contains(&m.nudge()));
        }
        // an opening caught by it turns back from where it is, at its speed
        let mut m = Motion::opening(1, TILES[1], 0);
        for k in 1..=5u64 {
            m.advance(k * PERIOD);
        }
        let (p, was) = (m.p, m.velocity());
        assert!(was > 0.0);
        m.retarget(0.0, true, 5 * PERIOD);
        m.advance(6 * PERIOD);
        assert!(m.p > p, "still going up a moment: {p} then {}", m.p);
        let fr = frames(&mut m, 6 * PERIOD);
        assert!(m.landed(), "{fr:?}");
    }

    #[test]
    fn the_cut_edges_never_step_against_the_way_they_move() {
        // each edge is its true place rounded, so it never steps back a pixel while the true
        // edge moves on (the right edge was round(x) + round(w))
        for tile in TILES.iter().copied().chain([Tile::fallback()]) {
            let right = |p: f32| tile.x as f32 * (1.0 - p) + W as f32 * (tile.w as f32 / W as f32 + (1.0 - tile.w as f32 / W as f32) * p);
            let mut was = tile.at(0.0);
            assert_eq!((was.x, was.y, was.w, was.h), (tile.x, tile.y, tile.w, tile.h));
            for k in 1..=2000 {
                let (p0, p) = ((k - 1) as f32 / 2000.0, k as f32 / 2000.0);
                let r = tile.at(p);
                assert!(r.x <= was.x && r.y.abs() <= was.y.abs(), "the top left goes to the glass's corner: {k}");
                assert!(((r.x + r.w) - was.x - was.w) as f32 * (right(p) - right(p0)) >= 0.0, "the right edge: {k}");
                assert!(((r.y + r.h) - was.y - was.h) as f32 * (tile.foot_at(p) - tile.foot_at(p0)) >= 0.0, "the foot: {k}");
                assert!(((r.y + r.h) as f32 - tile.foot_at(p)).abs() <= 0.5 + 1e-3, "the foot where it is: {k}");
                was = r;
            }
            assert_eq!((was.x, was.y, was.w, was.h), (0, 0, W, H));
        }
    }

    #[test]
    fn the_path_as_a_card_is_the_path() {
        // a window caught on its way open is taken from exactly where it is drawn
        for tile in TILES.iter().copied().chain([Tile::fallback(), Tile { x: 24, y: 1420, w: 328, h: 160 }]) {
            for k in 0..=200 {
                let p = k as f32 / 200.0;
                assert!(step(Card::path(tile, p).rect(tile), tile.at(p)) <= 1, "{tile:?} at {p}");
            }
            assert_eq!(Card::of(tile).rect(tile), tile);
            assert_eq!(Card::FULL.rect(tile), Tile { x: 0, y: 0, w: W, h: H });
        }
    }

    /// Home's list says how round its tiles are; the window is cut from that corner at the tile
    /// to the glass's at full size, by the same part of the way as its size.
    #[test]
    fn the_cut_goes_from_the_tiles_own_corner_to_the_glasss_with_the_size() {
        let list = "ground 0xFFFFFFFF\ncorner 46\n/apps/settings 24 1270 332 162\n";
        assert_eq!(corner_of(list), Some(46));
        assert_eq!(corner_of("ground 0xFFFFFFFF\n/apps/settings 24 1270 332 162\n"), None, "an older Home's list");
        assert_eq!(Tile::from_home(list, |p| p == "/apps/settings"), Some(Tile { x: 24, y: 1270, w: 332, h: 162 }));
        let tile = Tile { x: 24, y: 1270, w: 332, h: 162 };
        let mut was = tile.cut_corner(tile.at(0.0), 0.0, 46);
        assert_eq!(was, 46);
        for k in 1..999 {
            let p = k as f32 / 1000.0;
            let c = tile.cut_corner(tile.at(p), p, 46);
            assert!(c >= was && c - was <= 1 && c <= SCREEN_CORNER, "{p}: {was} then {c}");
            was = c;
        }
        assert_eq!(was, SCREEN_CORNER);
        assert_eq!(tile.cut_corner(tile.at(1.0), 1.0, 46), 0, "at rest the app is not cut");
        // a tile rounder than the glass goes down to it as smoothly
        assert_eq!(tile.cut_corner(tile.at(0.0), 0.0, 60), 60);
        assert_eq!(tile.cut_corner(tile.at(0.5), 0.5, 60), 54);
    }

    #[test]
    fn the_cut_is_never_rounder_than_the_glass() {
        assert_eq!(SCREEN_CORNER, 48);
        for tile in TILES.iter().copied().chain([Tile::fallback()]) {
            let mut was = 0;
            for k in 0..=1000 {
                let p = k as f32 / 1000.0;
                let c = tile.cut_corner(tile.at(p), p, 16);
                if p < 0.999 {
                    assert!((16..=SCREEN_CORNER).contains(&c) && c >= was, "{p}: {c}");
                    was = c;
                } else {
                    assert_eq!(c, 0);
                }
            }
        }
        // a small tile keeps its own corner
        let t = Tile { x: 24, y: 160, w: 672, h: 330 };
        assert_eq!(t.cut_corner(t.at(0.0), 0.0, 16), 16);
    }

    #[test]
    fn a_batch_of_touches_is_spread_back_at_the_controllers_pace() {
        assert_eq!(report_time(0, 100_000_000, 0, 1), 100_000_000);
        // three reports waiting behind a frame: 4 ms apart, the last now
        let t: Vec<u64> = (0..3).map(|k| report_time(80_000_000, 100_000_000, k, 3)).collect();
        assert_eq!(t, [92_000_000, 96_000_000, 100_000_000]);
        // never before the batch before
        let t: Vec<u64> = (0..4).map(|k| report_time(98_000_000, 100_000_000, k, 4)).collect();
        assert!(t[0] > 98_000_000 && t.windows(2).all(|w| w[0] < w[1]) && t[3] == 100_000_000, "{t:?}");
        // a finger going up 3750 px a second, reported every 4 ms, read three at a time every
        // 12 ms (the loop drawing meanwhile): its speed is the finger's, not a third more
        let speed = |spread: bool| {
            let mut m = opened();
            m.grab(360, 1590, 0);
            let mut y = 1590;
            for batch in 1..=6u64 {
                let now = batch * 12_000_000;
                for k in 0..3 {
                    y -= 15;
                    m.moved(360, y, if spread { report_time(now - 12_000_000, now, k, 3) } else { now });
                }
            }
            m.contact.unwrap().velocity(None).1
        };
        assert!((speed(true) + 3750.0).abs() < 50.0, "{}", speed(true));
        // (read with one time for all, a speed from two of them was a third off; the line through
        // all of them in the window is not fooled, but each report keeps its own time all the same)
        assert!((speed(false) + 3750.0).abs() < 100.0, "(read at once: {})", speed(false));
    }

    #[test]
    fn every_report_waiting_is_taken_in_one_pass_four_ms_apart() {
        // ten reports behind a long frame, the lift the last: Display gives six at a time (one
        // slot kept for a band press): both batches in one pass, in order, at the controller's pace
        let ring: Vec<(i32, i32, bool)> = (0..10).map(|k| (360, 1590 - 20 * k, k < 9)).collect();
        let mut at = 0;
        let mut calls = 0;
        let mut samples = Vec::new();
        let mut got = [(0, 0, false); 48];
        let (n, all) = drain_reports(6, &mut got, |sample| {
            calls += 1;
            samples.push(sample);
            let mut out = [(0, 0, false); 6];
            let n = (ring.len() - at).min(5);
            out[..n].copy_from_slice(&ring[at..at + n]);
            at += n;
            (out, n)
        });
        assert!(all && n == 10 && calls == 3, "{calls} {n}");
        assert_eq!(samples, [true, false, false], "the controller sampled once");
        assert!(got[..n].iter().zip(&ring).all(|(g, r)| g == r), "in order");
        // one run, spread back from when the last batch was taken (the batch before at 50 ms)
        let times: Vec<u64> = (0..n).map(|k| report_time(50 * MS, 100 * MS, k, n)).collect();
        assert!(times.windows(2).all(|w| w[1] - w[0] == REPORT_GAP) && times[9] == 100 * MS, "{times:?}");
    }

    #[test]
    fn diagonal_recognition_never_adds_travel() {
        let mut m = opened();
        m.grab(359, 1580, 0);
        assert_eq!(m.moved(365, 1574, 10_000_000), Edge::Began);
        assert!(m.dragging());
        m.advance(10_000_000);
        assert_eq!(m.look(16).rect, Tile { x: 0, y: 0, w: W, h: H }, "no jump at recognition");
        m.moved(365, 1571, 14_000_000);
        m.advance(14_000_000);
        assert_eq!(foot(&m), H - 3);
    }

    #[test]
    fn crossing_the_hysteresis_sideways_refuses_the_gesture() {
        // (was crossing_slop_horizontally_refuses_the_gesture: 18 px across is now still
        // undecided, as a thumb rolling before it rises; past 20 px flat it is the app's)
        let mut m = opened();
        m.grab(359, 1580, 0);
        assert_eq!(m.moved(377, 1578, 10_000_000), Edge::Kept, "18 px across: still undecided");
        assert_eq!(m.moved(382, 1578, 14_000_000), Edge::Hand { origin: (359, 1580) });
        assert!(!m.has_contact() && m.shows_app() && m.goal == 1.0);
        // a rolled thumb, 18 px across and then up at 70 degrees from straight up: the gesture
        let mut m = opened();
        m.grab(359, 1580, 0);
        m.moved(377, 1578, 10_000_000);
        assert_eq!(m.moved(392, 1572, 14_000_000), Edge::Began, "within the edge angle window");
    }

    #[test]
    fn a_paused_short_drag_returns_to_the_app() {
        let mut m = opened();
        m.grab(359, 1590, 0);
        m.moved(359, 1500, 20_000_000);
        assert_eq!(m.touch(359, 1500, false, 220_000_000), Edge::Let { home: false });
        assert_eq!(m.goal, 1.0);
        let fr = rects(&mut m, 220_000_000);
        assert_eq!(fr.last().unwrap().0, Tile { x: 0, y: 0, w: W, h: H });
        assert!(m.shows_app());
    }

    #[test]
    fn a_tap_in_the_edge_strip_is_the_apps() {
        // a key in the keyboard's bottom padding: down and up without leaving the slop
        let mut m = opened();
        m.grab(300, 1580, 0);
        assert_eq!(m.moved(302, 1582, 8_000_000), Edge::Kept);
        assert_eq!(m.pending_origin(), Some((300, 1580)));
        assert_eq!(m.touch(302, 1582, false, 16_000_000), Edge::Hand { origin: (300, 1580) });
        assert!(!m.has_contact() && m.goal == 1.0 && m.shows_app());
    }

    #[test]
    fn a_finger_resting_in_the_strip_is_a_press() {
        let mut m = opened();
        m.grab(300, 1580, 10 * MS);
        m.moved(302, 1582, 50 * MS);
        assert_eq!(m.press_due(10 * MS + PENDING_MAX - 1), None);
        assert_eq!(m.press_due(10 * MS + PENDING_MAX), Some(((300, 1580), (302, 1582))));
        assert!(!m.has_contact() && m.shows_app());
        // above the strip, in the margin: a press as soon as no flick came
        let mut m = opened();
        m.grab(300, H - EDGE - 10, 0);
        assert_eq!(m.press_due(MARGIN_WAIT), Some(((300, H - EDGE - 10), (300, H - EDGE - 10))));
    }

    #[test]
    fn a_drag_sideways_or_down_from_the_edge_is_the_apps() {
        for (x, y) in [(330, 1575), (300, 1595)] {
            let mut m = opened();
            m.grab(300, 1570, 0);
            assert_eq!(m.moved(x, y, 16_000_000), Edge::Hand { origin: (300, 1570) });
            assert!(!m.dragging() && !m.has_contact() && m.shows_app());
        }
        // up is the Home gesture, and it is not let go
        let mut m = opened();
        m.grab(300, 1580, 0);
        assert_eq!(m.moved(300, 1560, 16_000_000), Edge::Began);
        assert!(m.dragging() && !m.shows_app());
    }

    #[test]
    fn a_short_flick_up_closes_and_a_slow_short_drag_does_not() {
        // 60 px up in 80 ms (750 px a second): closes
        let mut m = opened();
        m.grab(360, 1590, 0);
        for k in 1..=8u64 {
            m.moved(360, 1590 - (k as i32) * 8, k * 10_000_000);
        }
        m.release(80_000_000);
        assert_eq!(m.goal, 0.0, "a flick closes");
        // 40 px up over a second: goes back
        let mut m = opened();
        m.grab(360, 1590, 0);
        for k in 1..=20u64 {
            m.moved(360, 1590 - (k as i32) * 2, k * 50_000_000);
        }
        m.release(1_000_000_000);
        assert_eq!(m.goal, 1.0, "a slow short drag goes back");
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_foot_is_under_the_finger_wherever_the_tile_is() {
        // (was the_app_follows_the_finger_one_to_one_wherever_its_tile_is, which let a tile low
        // on Home collapse the window into it, a 700 to 1370 px jump: now the window is a scaled
        // screen whose foot stays under the finger down to the least scale, whatever the tile)
        for tile in TILES.iter().copied().chain([Tile::fallback(), Tile { x: 24, y: 1420, w: 328, h: 160 }, Tile { x: 368, y: 1100, w: 328, h: 330 }]) {
            let mut m = Motion::opened(1, tile, 0);
            m.grab(360, 1590, 0);
            m.moved(360, 1582, 4 * MS);
            let mut t = 4 * MS;
            let mut y = 1582;
            let mut was = m.look(16).rect;
            while y > 182 {
                y -= 2;
                t += 4 * MS;
                m.moved(360, y, t);
                m.advance(t);
                let r = m.look(16).rect;
                let rise = 1582 - y;
                if rise as f32 <= 0.6 * TRAVEL {
                    assert!((r.y + r.h - (y + H - 1582)).abs() <= 1, "{tile:?}: foot {} for the finger at {y}", r.y + r.h);
                }
                assert!(step(was, r) <= 4, "{tile:?}: no jump at {y}: {was:?} then {r:?}");
                was = r;
            }
        }
    }

    #[test]
    fn header_lands_with_the_app_without_moving_its_foot() {
        let tile = Tile { x: 368, y: 80, w: 328, h: 330 };
        let mut top = tile.y;
        for i in 0..=100 {
            let p = i as f32 / 100.;
            let rect = tile.at(p);
            let shown = Motion::land_header(rect, p);
            assert!(shown.y <= top);
            assert_eq!(shown.y + shown.h, rect.y + rect.h);
            if p <= 0.35 { assert_eq!(shown, rect); }
            if p >= FACE_GONE { assert_eq!(shown.y, 0); }
            top = shown.y;
        }
    }

    #[test]
    fn the_scale_curve_is_springboards() {
        // rise in points, scale: SpringBoard's own table
        for (pt, s) in [(0.0f32, 1.0f32), (80.0, 0.857), (160.0, 0.714), (280.0, 0.5), (360.0, 0.378), (440.0, 0.319), (600.0, 0.258)] {
            let got = scale_for(pt * 2.0 / TRAVEL);
            assert!((got - s).abs() < 0.002, "{pt} pt: {got} for {s}");
        }
        // pushed down it grows only a little
        assert!(scale_for(-0.5) < 1.05 && scale_for(-0.5) > 1.0);
        // and the curve undone gives the progress back
        for k in 0..=100 {
            let p = -0.3 + k as f32 * 0.012;
            assert!((progress_for(scale_for(p)) - p.min(1.0)).abs() < 2e-3, "{p}");
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_point_under_the_finger_stays_under_it() {
        for x0 in [60, 360, 660] {
            let mut m = opened();
            m.grab(x0, 1590, 0);
            m.moved(x0, 1580, 4 * MS);
            for (k, y) in [1500, 1300, 1000, 900].iter().enumerate() {
                let t = (k as u64 + 2) * 40 * MS;
                m.moved(x0, *y, t);
                m.advance(t);
                let r = m.look(16).rect;
                let column = (x0 - r.x) * W / r.w;
                assert!((column - x0).abs() <= 1, "{x0} at {y}: column {column}");
            }
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_card_follows_the_finger_sideways() {
        // slowly: one to one
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1500, 400 * MS);
        m.advance(400 * MS);
        let was = m.card.cx;
        for k in 1..=20 {
            m.moved(360 + 5 * k, 1500, 400 * MS + k as u64 * 40 * MS);
        }
        m.advance(1300 * MS);
        assert!((m.card.cx - was - 100.0).abs() <= 1.0, "{}", m.card.cx - was);
        // during a flick up at 12000 px a second: 0.3 of it
        let mut m = opened();
        m.grab(360, 1590, 0);
        let mut t = 0;
        let mut y = 1590;
        for _ in 0..6 {
            t += 4 * MS;
            y -= 48;
            m.moved(360, y, t);
        }
        m.advance(t);
        let was = m.card.cx;
        t += 4 * MS;
        y -= 48;
        m.moved(460, y, t);
        m.advance(t);
        assert!((m.card.cx - was - 30.0).abs() <= 2.0, "{}", m.card.cx - was);
    }

    #[cfg(not(morning_window))]
    #[test]
    fn pushing_down_grows_the_card_about_its_centre() {
        let mut m = opened();
        m.grab(360, 1390 + EDGE, 0);
        m.moved(360, 1390 + EDGE - 10, 4 * MS);
        m.moved(360, 1390 + EDGE + 190, 200 * MS);
        m.advance(200 * MS);
        assert!(m.card.s > 1.0 && m.card.s <= 1.05, "{}", m.card.s);
        assert!((m.card.cx - 360.0).abs() <= 1.0 && m.card.cy > 800.0);
        assert!(foot(&m) > H);
        // let go, it comes back to its place, never smaller than the glass
        assert!(!m.release(220 * MS));
        let mut t = 220 * MS;
        loop {
            t += PERIOD;
            let done = m.advance(t);
            assert!(m.card.s >= 1.0 - 1e-6, "{}", m.card.s);
            if done {
                break;
            }
        }
        assert!(m.shows_app());
    }

    #[test]
    fn a_thumbs_swipe_that_slows_before_it_lifts_closes() {
        // 140 logical px in 300 ms, easing out to a stop: closes
        let mut m = opened();
        m.grab(360, 1590, 0);
        for k in 1..=37u64 {
            let f = k as f32 / 37.0;
            let f = 1.0 - (1.0 - f) * (1.0 - f);
            m.moved(360, 1590 - (280.0 * f) as i32, k * 8_000_000);
        }
        m.release(380_000_000);
        assert_eq!(m.goal, 0.0);
        // up, then back down on the way out: stays
        let mut m = opened();
        m.grab(360, 1590, 0);
        for (k, y) in [1560, 1480, 1400, 1380, 1420, 1470].iter().enumerate() {
            m.moved(360, *y, 16_000_000 * (k as u64 + 1));
        }
        m.release(110_000_000);
        assert_eq!(m.goal, 1.0);
    }
    #[test]
    fn a_swipe_can_begin_34_points_above_the_bottom() {
        assert_eq!(EDGE, 112);
    }

    /// A swipe up from the foot: `steps` moves of `dy` device px, `dt` ns apart, then let go.
    fn swipe(m: &mut Motion, steps: u64, dy: i32, dt: u64) -> u64 {
        m.grab(360, 1590, 0);
        for k in 1..=steps {
            m.moved(360, 1590 - k as i32 * dy, k * dt);
        }
        let at = steps * dt + 4_000_000;
        m.release(at);
        at
    }
    /// Frames of 60 a second from `from` until the movement is over: each p, and whether the
    /// frame was the last.
    fn frames(m: &mut Motion, from: u64) -> Vec<(f32, bool)> {
        let mut out = Vec::new();
        for i in 1..200u64 {
            let done = m.advance(from + i * 16_666_667);
            out.push((m.p, done));
            if done {
                break;
            }
        }
        out
    }
    /// The same, each frame's window.
    fn rects(m: &mut Motion, from: u64) -> Vec<(Tile, bool)> {
        let mut out = Vec::new();
        for i in 1..200u64 {
            let done = m.advance(from + i * 16_666_667);
            out.push((m.look(16).rect, done));
            if done {
                break;
            }
        }
        out
    }
    const TILES: [Tile; 4] = [
        // a full tile at the top, a half one in the middle, a quarter (a row) at the foot, and
        // a half one scrolled half under the top of the glass
        Tile { x: 24, y: 160, w: 672, h: 330 },
        Tile { x: 24, y: 700, w: 328, h: 330 },
        Tile { x: 368, y: 1300, w: 328, h: 160 },
        Tile { x: 368, y: -120, w: 328, h: 330 },
    ];
    // ---- the morning's window (the default; round four's card: --cfg swipe_card)

    #[cfg(morning_window)]
    #[test]
    fn the_window_follows_the_finger_one_to_one_wherever_its_tile_is() {
        for tile in [Tile { x: 24, y: 160, w: 672, h: 330 }, Tile { x: 368, y: 1300, w: 328, h: 160 }, Tile::fallback()] {
            let mut m = Motion::opened(1, tile, 0);
            m.grab(360, 1590, 0);
            m.moved(360, 1582, 8_000_000);
            for (k, y) in [1500, 1300, 1000, 700].iter().enumerate() {
                m.moved(360, *y, 16_000_000 * (k as u64 + 2));
                let rise = m.tile.rise_at(m.p);
                let want = (1582 - y) as f32;
                // one to one down to HELD_SOFT of its way; from there it gives way less and less,
                // never into its tile under the finger
                if m.p > HELD_SOFT + 1e-3 {
                    assert!((rise - want).abs() < 0.5, "tile {:?}: rise {rise} for {want}", (tile.y, tile.h));
                } else {
                    assert!(m.p > HELD_LEAST && rise <= want + 0.5, "tile {:?}: p {}", (tile.y, tile.h), m.p);
                }
            }
        }
    }
    #[cfg(morning_window)]
    #[test]
    fn the_window_lands_exactly_in_its_tile_and_never_past_it() {
        for tile in TILES {
            for (steps, dy, dt) in [(4u64, 60, 12_000_000u64), (20, 14, 16_000_000), (40, 12, 30_000_000)] {
                let mut m = Motion::opened(1, tile, 0);
                let at = swipe(&mut m, steps, dy, dt);
                assert_eq!(m.goal, 0.0);
                let fr = frames(&mut m, at);
                let (last, done) = *fr.last().unwrap();
                assert!(done && last == 0.0 && m.landed(), "lands: {fr:?}");
                assert!(fr.iter().all(|&(p, _)| p >= 0.0), "never smaller than its tile: {fr:?}");
                // the frame it lands on is the first at its tile
                assert_eq!(fr.iter().position(|&(p, _)| p == 0.0), Some(fr.len() - 1));
                assert_eq!(m.look(16).rect, tile, "its exact place");
                // a close takes about as long as iPhone's: under half a second from the release
                assert!(fr.len() <= 30, "{} frames", fr.len());
            }
        }
    }
    #[cfg(morning_window)]
    #[test]
    fn the_window_keeps_the_fingers_speed_into_its_tile_without_a_leap() {
        for tile in TILES {
            let mut m = Motion::opened(1, tile, 0);
            m.grab(360, 1590, 0);
            let mut last = m.p;
            let mut step = 0.0f32;
            for k in 1..=10u64 {
                m.moved(360, 1590 - k as i32 * 30, k * 16_666_667);
                step = last - m.p;
                last = m.p;
            }
            m.release(10 * 16_666_667 + 2_000_000);
            m.advance(11 * 16_666_667);
            let first = last - m.p;
            // as the finger did, or (under the rubber band, where the window held back) thrown
            // on at the hand's speed, never faster than the glide's start (GLIDE_MOST)
            let most = GLIDE_MOST * last / MIN_FLIGHT / 60.0;
            assert!(first > 0.0 && first < (step * 2.0 + 0.01).max(most * 1.1), "the first frame after the release goes on as the finger did: {first} after {step}");
        }
    }
    #[cfg(morning_window)]
    #[test]
    fn under_the_window_home_stays_lit_its_tile_away_and_the_window_is_the_app_alone() {
        // the morning's window: no dimming; the tile's place Home's ground while the window is
        // away (9 December: it showed under a short tile's window, the tile seen twice); the app
        // alone in it while it is held, no face over it; sampled from the app's own frame
        // (between pixels once small, motion_draw), never the half frame
        let tile = TILES[1];
        let mut m = Motion::opened(1, tile, 0);
        m.ground = Some(0xffe0_dfd8);
        m.at_home = true;
        m.grab(360, 1590, 0);
        for k in 1..=24u64 {
            m.moved(360, 1590 - k as i32 * 30, k * 16_666_667);
            let look = m.look(16);
            assert_eq!(look.keep, 32, "Home lit");
            assert_eq!(look.hole, (look.rect != tile).then_some(tile), "the tile's place is the ground while the window is away");
            assert!(!look.small && !look.small_soon, "sampled whole");
            assert_eq!(look.cover, 0, "held, the window is the app alone");
        }
        // let go home: the face comes over it only as it lands, and the last frame is the tile
        let at = 25 * 16_666_667;
        m.release(at);
        assert_eq!(m.goal, 0.0);
        let mut t = at;
        let mut covers = Vec::new();
        loop {
            t += 16_666_667;
            let done = m.advance(t);
            let look = m.look(16);
            let k = (look.rect.w as f32 / tile.w as f32).max(look.rect.h as f32 / tile.h as f32);
            assert!(look.cover == 0 || k <= FACE_LATE, "the face only as it lands: {} at {k}", look.cover);
            assert!(look.cover == 0 || look.cover + look.plain == 256, "never the app and the face over each other: {look:?}");
            covers.push(look.cover);
            if done || covers.len() > 120 {
                assert_eq!((look.rect, look.cover, look.hole), (tile, 256, None), "it lands as the tile itself");
                break;
            }
        }
        assert!(covers.windows(2).all(|w| w[1] >= w[0]), "{covers:?}");
        // a tap's opening still grows out of the tile's face
        let mut o = Motion::opening(1, tile, 0);
        o.at_home = true;
        o.ground = Some(0xffe0_dfd8);
        assert_eq!((o.look(16).cover, o.look(16).plain, o.look(16).hole), (256, 0, None));
    }
    #[cfg(morning_window)]
    #[test]
    fn a_window_dragged_back_down_glides_back_without_a_jump_or_a_swing() {
        for tile in TILES {
            // up, then back down before the finger lifts
            let mut m = Motion::opened(1, tile, 0);
            m.grab(360, 1590, 0);
            let ys = [1560, 1480, 1380, 1300, 1340, 1420, 1500];
            let mut step = 0.0f32;
            for (k, y) in ys.iter().enumerate() {
                let was = m.p;
                m.moved(360, *y, 16_666_667 * (k as u64 + 1));
                step = m.p - was;
            }
            let at = 16_666_667 * ys.len() as u64 + 3_000_000;
            let before = m.p;
            m.release(at);
            assert_eq!(m.goal, 1.0);
            assert!(m.went_back());
            let fr = frames(&mut m, at);
            // no jump: the first frame goes on at about the finger's last step, no further
            assert!(fr[0].0 - before <= step * 1.3 + 0.005, "no jump: {before} then {} (the finger's step {step})", fr[0].0);
            let mut was = before;
            for &(p, _) in &fr {
                assert!(p >= was - 1e-6 && p <= 1.0, "straight back, never past the glass: {fr:?}");
                was = p;
            }
            assert_eq!(fr.last().unwrap().0, 1.0);
            assert!(fr.len() <= 30, "back within half a second: {}", fr.len());
            assert!(m.shows_app());
        }
    }
    #[cfg(morning_window)]
    #[test]
    fn a_flick_flies_into_its_tile_and_is_seen_going() {
        // a fast flick: the window is short of its tile under the finger, and let go it flies
        // the rest on the close spring, at the hand's speed but for MIN_FLIGHT at least, each
        // frame a smaller step than the last (the owner, 4 December: a fast swipe closed
        // "super fast and instantaneous, not smooth at all")
        for tile in TILES {
            let mut m = Motion::opened(1, tile, 0);
            let at = swipe(&mut m, 4, 60, 12_000_000);
            assert!(m.p > HELD_LEAST && m.goal == 0.0, "{}", m.p);
            let fr = frames(&mut m, at);
            assert!(m.landed(), "{fr:?}");
            let took = fr.len() as f32 / 60.0;
            assert!(took >= MIN_FLIGHT && took < 0.45, "{took} s: {fr:?}");
            let mut was = m.initial;
            let mut last_step = f32::MAX;
            for &(p, _) in &fr {
                let step = was - p;
                // (a throw slower than the spring's own pull, into a tile far from the finger
                // or above the glass, picks up speed from it first, never with a leap)
                assert!(step >= 0.0 && step <= last_step * 1.6 + 1e-4, "{tile:?}: {fr:?}");
                last_step = step;
                was = p;
            }
        }
    }
    #[cfg(morning_window)]
    #[test]
    fn the_landing_is_known_as_the_window_is_let_go() {
        let mut codes = Vec::new();
        for (steps, dy, dt) in [(4, 60, 12_000_000u64), (12, 40, 30_000_000)] {
            let tile = TILES[2];
            let mut m = Motion::opened(1, tile, 0);
            let at = swipe(&mut m, steps, dy, dt);
            let first = at + 16_666_667;
            m.advance(first);
            let (ahead, rate) = m.landing_ahead().expect("on its way to its tile");
            let lands = first + (ahead * 1e9) as u64;
            let mut k = 1u64;
            while !m.advance(first + k * 16_666_667) {
                k += 1;
                assert!(k < 200);
            }
            let landed_at = first + k * 16_666_667;
            assert!(m.landed() && landed_at >= lands && landed_at < lands + 16_666_667, "told {lands}, landed {landed_at}");
            assert!((m.hit() - rate).abs() <= rate * 0.5, "{} against {rate}", m.hit());
            assert!(m.landing_ahead().is_none(), "landed: nothing to come");
            codes.push(landing_code(rate));
        }
        // the soft spring always; a flick gives way at least as much as a slow drag
        assert!(codes.iter().all(|c| c >> 9 == LAND_OMEGA as u16), "{codes:?}");
        assert!(codes[0] & 511 >= codes[1] & 511, "{codes:?}");
        // caught again: no landing to come
        let mut m = Motion::opened(1, TILES[2], 0);
        let at = swipe(&mut m, 12, 40, 30_000_000);
        m.advance(at + 16_666_667);
        assert!(m.landing_ahead().is_some());
        m.grab(360, 900, at + 20_000_000);
        assert!(m.landing_ahead().is_none());
    }
    #[cfg(morning_window)]
    #[test]
    fn a_window_pushed_down_comes_back_up_to_its_place() {
        let mut m = opened();
        m.grab(360, 1560, 0);
        m.moved(360, 1540, 10_000_000);
        m.moved(360, 1599, 30_000_000);
        assert!(m.p > 1.0);
        m.release(60_000_000);
        let fr = frames(&mut m, 60_000_000);
        assert!(fr.iter().all(|&(p, _)| p >= 1.0), "{fr:?}");
        assert_eq!(fr.last().unwrap().0, 1.0);
    }

    /// Every tile an app may go home into: those, one on the bottom row, and the middle.
    fn all_tiles() -> Vec<Tile> {
        TILES.iter().copied().chain([Tile { x: 24, y: 1420, w: 328, h: 160 }, Tile { x: 368, y: 1100, w: 328, h: 330 }, Tile::fallback()]).collect()
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_app_lands_exactly_in_its_tile_on_iphones_three_springs() {
        // (was the_app_lands_exactly_in_its_tile_on_contact_and_never_past_it: one clock; since 9
        // December its middle, scale and shape each on a spring of its own, closeToTile)
        for tile in all_tiles() {
            for (steps, dy, dt) in [(4u64, 60, 12_000_000u64), (20, 14, 16_000_000), (40, 12, 30_000_000), (10, 30, 8_000_000)] {
                let mut m = Motion::opened(1, tile, 0);
                let at = swipe(&mut m, steps, dy, dt);
                assert_eq!(m.goal, 0.0);
                let Mode::Flight(f) = m.mode else { panic!() };
                let fr = rects(&mut m, at);
                let (last, done) = *fr.last().unwrap();
                assert!(done && last == tile && m.landed(), "lands: {tile:?} {fr:?}");
                // its middle passes its place by a hair at most (damping 0.88); its scale dips into
                // the tile by no more than DIP_FAST of it and comes back out to it
                let mut g = f;
                for k in 1..fr.len() {
                    g.t = k as f32 / 60.0;
                    let (c, _) = g.at(g.t);
                    let over = |v: f32, to: f32, from: f32| ((v - to) * (from - to).signum()).min(0.0).abs();
                    let way = |a: f32, b: f32| (a - b).abs().max(1.0);
                    assert!(over(c.cx, f.to.cx, f.from.cx) <= 0.01 * way(f.from.cx, f.to.cx) + 0.6, "{tile:?} frame {k}: {c:?}");
                    assert!(over(c.cy, f.to.cy, f.from.cy) <= 0.01 * way(f.from.cy, f.to.cy) + 0.6, "{tile:?} frame {k}: {c:?}");
                    // (a window let go smaller than that goes on a little from its own speed)
                    assert!(c.s >= (f.to.s * DIP_FAST).min(f.from.s) * 0.9 - 1e-3, "{tile:?} frame {k}: {c:?}");
                }
                // within a few pixels of its tile in half a second (iOS: the widget's edges within 2 pt
                // by about 370 ms; a window let go smaller than a wide tile grows back out to it on
                // the scale's spring, 0.405 s)
                let near = fr.iter().position(|&(r, _)| (r.x - tile.x).abs() <= 2 && (r.y - tile.y).abs() <= 2 && (r.w - tile.w).abs() <= 3 && (r.h - tile.h).abs() <= 3).unwrap();
                assert!(near <= 30, "{tile:?}: near its tile at frame {near}: {fr:?}");
                assert!(fr.len() <= 60, "{tile:?}: {} frames", fr.len());
                // a hand's throw dips the window: Home's tile does not give way again
                assert_eq!(m.landed_code() & 511, 0);
            }
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_release_keeps_every_parts_speed() {
        for tile in all_tiles() {
            let mut m = Motion::opened(1, tile, 0);
            m.grab(300, 1590, 0);
            let mut t = 0;
            for k in 1..=20 {
                t += 4 * MS;
                m.moved(300 + k, 1590 - 9 * k, t);
            }
            let Mode::Held(track) = m.mode else { panic!() };
            assert!(m.release(t + 4 * MS));
            let d = m.decided.unwrap();
            let want = track.speed(t + 4 * MS, (d.vx, d.vy));
            let Mode::Flight(f) = m.mode else { panic!() };
            let h = 1e-4;
            let got = f.at(h).0.less(f.at(0.0).0).scaled(1.0 / h);
            assert!((got.cy - want.cy).abs() <= 0.02 * want.cy.abs() + 2.0, "{tile:?}: {got:?} for {want:?}");
            assert!((got.cx - want.cx).abs() <= 0.02 * want.cx.abs() + 2.0 || (f.from.cx - f.to.cx).abs() < 1.0, "{tile:?}: {got:?} for {want:?}");
            // (the scale's impulse toward the tile is kept short of it; away from it, whole)
            assert!(f.at(0.0).0.less(f.from).tiny(), "from where it was");
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn a_cancelled_swipe_glides_back_without_a_jump_or_a_swing() {
        for tile in all_tiles() {
            // up, then back down before the finger lifts
            let mut m = Motion::opened(1, tile, 0);
            m.grab(360, 1590, 0);
            let ys = [1560, 1480, 1380, 1300, 1340, 1420, 1500];
            let mut last_step = 0;
            let mut was = Tile { x: 0, y: 0, w: W, h: H };
            for (k, y) in ys.iter().enumerate() {
                let t = 16_666_667 * (k as u64 + 1);
                m.moved(360, *y, t);
                m.advance(t);
                last_step = step(was, m.look(16).rect);
                was = m.look(16).rect;
            }
            let at = 16_666_667 * ys.len() as u64 + 3_000_000;
            assert!(!m.release(at));
            assert!(m.went_back());
            let fr = rects(&mut m, at);
            // no jump: the first frame goes on at about the finger's last step, no further
            assert!(step(was, fr[0].0) <= last_step + 6, "no jump: {was:?} then {:?} (the finger's step {last_step})", fr[0].0);
            let mut w = was.w;
            for &(r, _) in &fr {
                assert!(r.w >= w && r.w <= W, "straight back, never past the glass: {fr:?}");
                w = r.w;
            }
            assert_eq!(fr.last().unwrap().0, Tile { x: 0, y: 0, w: W, h: H });
            assert!(fr.len() <= 30, "back within half a second: {}", fr.len());
            assert!(m.shows_app());
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn a_flick_into_a_low_tile_flies_without_a_jump() {
        // (was a_flick_past_a_low_tile_keeps_its_speed_and_lands_at_once, where the window had
        // already collapsed into its tile under the finger: now it is a scaled screen to the
        // release, and flies into the tile from there)
        for tile in [TILES[2], Tile { x: 24, y: 1420, w: 328, h: 160 }] {
            let mut m = Motion::opened(1, tile, 0);
            m.grab(360, 1590, 0);
            let mut was = m.look(16).rect;
            let mut most = 0;
            for k in 1..=4u64 {
                m.moved(360, 1590 - k as i32 * 60, k * 12 * MS);
                m.advance(k * 12 * MS);
                most = most.max(step(was, m.look(16).rect));
                was = m.look(16).rect;
            }
            assert!(m.release(52 * MS));
            let fr = rects(&mut m, 52 * MS);
            for &(r, _) in &fr {
                most = most.max(step(was, r));
                was = r;
            }
            assert!(m.landed() && fr.last().unwrap().0 == tile);
            // (each part from the speed it had: the flick's own steps go on, 9 December's springs)
            assert!(most <= 180, "{tile:?}: the largest step {most}: {fr:?}");
        }
    }

    #[test]
    fn the_springs_are_iphones_by_where_the_tile_stands() {
        let top = Tile { x: 24, y: 0, w: 160, h: 0 + 2 };
        let s = Tile { y: -1, h: 2, ..top }.close_spring();
        assert!((s.response - 0.45).abs() < 0.01 && (s.damping_ratio - 0.80).abs() < 0.01);
        let s = Tile { y: H - 1, h: 2, ..top }.close_spring();
        assert!((s.response - 0.55).abs() < 0.01 && (s.damping_ratio - 0.86).abs() < 0.01);
        assert!((Tile { y: H / 2 - 1, h: 2, ..top }.back_spring().response - 0.30).abs() < 0.01);
        assert!((Tile { y: -1, h: 2, ..top }.back_spring().response - 0.34).abs() < 0.01);
    }
    #[test]
    fn the_spring_matches_its_equation_at_every_damping() {
        // against a fine numerical integration of x'' = -w^2 x - 2 z w x'
        for z in [0.8f32, 1.0, 1.1] {
            let s = tokens::Spring { response: 0.4, damping_ratio: z, stiffness: 0.0, damping: 0.0 };
            let w = core::f32::consts::TAU / s.response;
            let (mut x, mut v) = (1.0f64, -3.0f64);
            let dt = 1e-5f64;
            for i in 1..=30_000 {
                let a = -(w as f64).powi(2) * x - 2.0 * z as f64 * w as f64 * v;
                v += a * dt;
                x += v * dt;
                if i % 5_000 == 0 {
                    let (p, q) = spring_at(&s, 1.0, -3.0, i as f32 * dt as f32);
                    assert!((p as f64 - x).abs() < 2e-3 && (q as f64 - v).abs() < 2e-2, "z {z} t {}: {p} {q} vs {x} {v}", i as f64 * dt);
                }
            }
        }
    }
    #[test]
    fn the_tile_home_shows_now_is_the_one_the_app_goes_to() {
        let list = "ground 0xff1b1a1f\n/apps/notes 24 160 672 330\n/apps/music 368 1300 328 160\n/apps/maps 24 -400 328 330\n/apps/bad 1 2 three 4\n";
        let music = Tile::from_home(list, |p| p == "/apps/music").unwrap();
        assert_eq!((music.x, music.y, music.w, music.h), (368, 1300, 328, 160));
        // scrolled away: not off the glass, to the middle
        assert!(Tile::from_home(list, |p| p == "/apps/maps").is_none());
        assert!(Tile::from_home(list, |p| p == "/apps/bad").is_none());
        assert!(Tile::from_home(list, |p| p == "/apps/compass").is_none());
        assert!(Tile::from_home("", |_| true).is_none());
        assert_eq!(Tile { x: 24, y: 160, w: 672, h: 330 }.centre(), (360, 325));
        // Home's ground, from the first line
        assert_eq!(ground_of(list), Some(0xff1b1a1f));
        assert_eq!(ground_of("/apps/notes 24 160 672 330\n"), None);
        assert_eq!(ground_of("ground nothing\n"), None);
    }
    #[test]
    fn an_opening_caught_by_the_edge_and_swiped_home_lands_back_in_its_tile() {
        let tile = TILES[1];
        let mut m = Motion::opening(1, tile, 0);
        for k in 1..=6u64 {
            m.advance(k * 16_666_667);
        }
        assert!(m.p > 0.3 && m.p < 1.0 && !m.went_back(), "opening: {}", m.p);
        let t = 7 * 16_666_667;
        m.grab(360, 1590, t);
        for k in 1..=5u64 {
            m.moved(360, 1590 - k as i32 * 50, t + k * 12_000_000);
        }
        m.release(t + 64_000_000);
        assert_eq!(m.goal, 0.0);
        let fr = rects(&mut m, t + 64_000_000);
        assert!(m.landed() && fr.last().unwrap().0 == tile);
        // a tap's opening is not a swipe going back
        let mut m = Motion::opening(1, tile, 0);
        frames(&mut m, 0);
        assert!(m.p == 1.0 && !m.went_back() && !m.landed());
    }

    #[cfg(not(morning_window))]
    #[test]
    fn catching_an_opening_does_not_jump() {
        for tile in all_tiles() {
            let mut m = Motion::opening(1, tile, 0);
            let mut was = tile.at(0.0);
            let mut last_step = 0;
            for k in 1..=5u64 {
                m.advance(k * PERIOD);
                let r = m.look(16).rect;
                last_step = step(was, r);
                was = r;
            }
            // a finger comes down in the strip and goes up: the window is caught where it is
            let t = 5 * PERIOD + 2 * MS;
            m.grab(360, 1590, t);
            assert_eq!(m.moved(360, 1580, t + 4 * MS), Edge::Began);
            m.advance(6 * PERIOD);
            let first = step(was, m.look(16).rect);
            assert!(first <= last_step + last_step / 3 + 3, "{tile:?}: the opening stepped {last_step}, the catch {first}");
            // and it settles under the finger
            let mut t = t + 4 * MS;
            for k in 1..=30 {
                t += 8 * MS;
                m.moved(360, 1580 - k, t);
            }
            m.advance(t);
            assert!((foot(&m) - (1580 - 30 + 8 + H - 1590)).abs() <= 2, "{tile:?}: {}", foot(&m));
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_card_has_the_glass_corner_while_held() {
        let mut m = opened();
        m.grab(360, 1590, 0);
        let mut t = 0;
        for y in (300..1582).rev().step_by(37) {
            t += 8 * MS;
            m.moved(360, y, t);
            m.advance(t);
            let s = m.card.s.min(1.0);
            // the glass's own corner (closeToTile: the display's), from none at full size
            let want = round(48.0 * ((1.0 - s) / 0.03).clamp(0.0, 1.0));
            assert_eq!(m.look(16).corner, want, "at scale {s}");
        }
        // none at full size: nothing pops on the first frame of a drag
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1582, 4 * MS);
        m.advance(4 * MS);
        assert_eq!(m.look(16).corner, 0);
    }

    #[test]
    fn the_corner_reaches_the_tiles_at_landing() {
        for tile in all_tiles() {
            let mut m = Motion::opened(1, tile, 0);
            let at = swipe(&mut m, 10, 30, 8 * MS);
            let mut t = at;
            loop {
                t += PERIOD;
                let done = m.advance(t);
                let c = m.look(16).corner;
                assert!((0..=SCREEN_CORNER).contains(&c));
                if done {
                    assert_eq!(c, 16, "{tile:?}");
                    break;
                }
            }
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn home_is_dimmed_by_the_windows_scale_and_lit_as_it_lands() {
        let mut m = opened();
        m.at_home = true;
        m.ground = Some(0xff101010);
        m.grab(360, 1590, 0);
        m.moved(360, 1582, 4 * MS);
        m.advance(4 * MS);
        assert_eq!(m.look(16).keep, 16, "half dark behind a whole window");
        m.moved(360, 1582 - 800, 400 * MS);
        m.advance(400 * MS);
        assert!(m.card.s < 0.4);
        assert_eq!(m.look(16).keep, 26, "never darker than 0.2 once it is small");
        assert_eq!(m.look(16).hole, Some(m.tile), "its tile's place is Home's ground while it is away");
        m.release(404 * MS);
        let mut t = 404 * MS;
        let mut keep = 0;
        loop {
            t += PERIOD;
            let done = m.advance(t);
            let l = m.look(16);
            assert!(l.keep >= keep, "lighter as it goes home: {} then {}", keep, l.keep);
            keep = l.keep;
            if done {
                assert_eq!((l.keep, l.hole, l.zoom), (32, None, 1024), "landed: Home as it is");
                break;
            }
            // (its tile's place the ground while it is away; settling in it, it covers it)
            assert!(l.hole == Some(m.tile) || l.rect == m.tile, "{l:?}");
        }
    }

    #[cfg(not(morning_window))]
    #[test]
    fn the_window_is_drawn_where_the_finger_is_at_the_refresh() {
        // a finger at a steady 2000 px a second, its reports 4 ms apart give or take a ms and a
        // half, drawn at 60 a second: every frame the same step (drawn at the reports' times it
        // stepped by up to a report's way more or less)
        let mut m = opened();
        m.grab(360, 1590, 0);
        let jitter = [0i64, 1_500_000, -1_200_000, 800_000, -1_500_000, 300_000];
        let mut k = 0u64;
        let mut feet = Vec::new();
        let mut at = 20 * MS;
        let report = |k: u64| (k as i64 * 4_000_000 + jitter[k as usize % jitter.len()]) as u64;
        while at < 300 * MS {
            while report(k + 1) + 2 * MS <= at {
                k += 1;
                let t = report(k);
                let y = 1590.0 - 2000.0 * t as f32 * 1e-9;
                m.moved(360, y as i32, t);
            }
            m.advance(at);
            feet.push(m.card.cy + m.card.s * H as f32 / 2.0);
            at += PERIOD;
        }
        let steps: Vec<f32> = feet.windows(2).map(|w| w[0] - w[1]).skip(3).collect();
        let mean = steps.iter().sum::<f32>() / steps.len() as f32;
        assert!((mean - 33.3).abs() < 1.5, "{steps:?}");
        assert!(steps.iter().all(|s| (s - mean).abs() <= 1.5), "{steps:?}");
    }

    #[cfg(not(morning_window))]
    #[test]
    fn a_window_drawn_ahead_comes_back_under_a_finger_that_stopped() {
        // a finger at 2000 px a second stops dead (the controller then reports nothing): the
        // window, drawn where the finger's line would have taken it, comes back under the finger
        // within a few frames, frames are asked for until it has, and none after
        let mut m = opened();
        m.grab(360, 1590, 0);
        let mut t = 0;
        let mut y = 1590;
        for _ in 0..40 {
            t += 4 * MS;
            y -= 8;
            m.moved(360, y, t);
        }
        let stop = t;
        // (the rise counts from 1582: the slop of the first move is taken off)
        let finger_foot = y + H - 1582;
        let mut at = stop + 2 * MS;
        let mut ahead_seen = 0;
        let mut frames_after = 0;
        while at < stop + 200 * MS {
            if m.draw_deadline(at).is_some_and(|due| due <= at) {
                m.advance(at + PERIOD / 2);
                m.dirty = false;
                m.painted(at + PERIOD / 2, PERIOD, PERIOD / 2);
                ahead_seen = ahead_seen.max(finger_foot - foot(&m));
                frames_after += 1;
            }
            at += MS;
        }
        assert!(ahead_seen >= 10, "drawn ahead while it moved: {ahead_seen}");
        assert!((foot(&m) - finger_foot).abs() <= 1, "back under the finger: {} for {}", foot(&m), finger_foot);
        assert!(frames_after <= 5, "a few frames, then none: {frames_after}");
        assert!(m.draw_deadline(stop + 300 * MS).is_none(), "held still: no frames");
    }

    #[test]
    fn a_report_stamped_before_the_last_never_runs_time_backward() {
        // (a batch spread back from when it was taken can start a hair before the last report of
        // the batch before: the line through them must not read that as a jump in time)
        let mut m = opened();
        m.grab(360, 1590, 0);
        for k in 1..=10u64 {
            m.moved(360, 1590 - 12 * k as i32, k * 4 * MS);
        }
        // the newest report stamped 0.3 ms before the one before it
        m.moved(360, 1590 - 132, 40 * MS - 300_000);
        let (vx, vy) = m.contact.unwrap().velocity(None);
        assert!(vx.abs() < 1.0 && (vy + 3000.0).abs() < 600.0, "{vx} {vy}");
        assert!(m.release(44 * MS), "a 3000 px a second flick goes home");
        assert!((m.decided.unwrap().vy + 3000.0).abs() < 600.0, "{:?}", m.decided);
    }

    #[test]
    fn a_lift_display_owes_passes_through_the_drain_in_its_place() {
        // (touch.rs `Report`: x, y, down, cancel; Display says the cancelled lift first)
        let ring = [(360, 1500, false, true), (300, 1590, true, false), (300, 1580, true, false)];
        let mut got = [(0, 0, false, false); 48];
        let mut first = true;
        let (n, all) = drain_reports(6, &mut got, |_| {
            let mut out = [(0, 0, false, false); 6];
            if core::mem::take(&mut first) {
                out[..3].copy_from_slice(&ring);
                (out, 3)
            } else {
                (out, 0)
            }
        });
        assert!(all && n == 3 && got[..3] == ring);
    }

    // ---- recognition: every swipe, every tile, the agent alike

    #[derive(Clone, Copy)]
    struct Finger {
        x0: f32,
        y0: f32,
        /// travel (device px) and duration (ms)
        travel: f32,
        ms: f32,
        /// degrees from straight up
        angle: f32,
        /// 0: steady; 1: easing out to a stop (a thumb that slows)
        shape: u8,
        /// held still this long (ms) before the lift
        hold: f32,
        /// the last report before the lift this many px lower (the finger rolling as it lifts)
        roll: i32,
        /// the first report this late (ms): the finger has moved by then
        late: f32,
        /// the first move after the down, before the swipe (a finger flattening as it lands)
        jitter: (i32, i32),
        /// the reports taken three at a time, every 12 ms, spread back (`report_time`)
        batched: bool,
    }
    const fn finger(travel: f32, ms: f32) -> Finger {
        Finger { x0: 360.0, y0: 1596.0, travel, ms, angle: 0.0, shape: 0, hold: 0.0, roll: 0, late: 0.0, jitter: (0, 0), batched: false }
    }
    fn place(f: &Finger, t: f32) -> (i32, i32) {
        let u = (t / f.ms).clamp(0.0, 1.0);
        let k = if f.shape == 1 { 1.0 - (1.0 - u) * (1.0 - u) } else { u };
        let d = f.travel * k;
        let a = f.angle.to_radians();
        (round(f.x0 - d * a.sin()) + f.jitter.0, round(f.y0 - d * a.cos()) + f.jitter.1)
    }
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Out {
        Home,
        Back,
        App,
    }
    /// device.rs `home_contact`'s order: a down in reach grabs; every report goes through
    /// `touch`; one resting undecided past its time is the app's (motion_tick's `press_due`).
    /// `tile`: None is the agent (its lip, Lip::release). `opening`: the finger lands 100 ms
    /// into a tap's opening.
    fn run(f: &Finger, tile: Option<Tile>, opening: bool) -> Out {
        let t0 = 100 * MS;
        let mut m = if opening { Motion::opening(1, tile.unwrap_or(Tile::fallback()), 0) } else { Motion::opened(1, tile.unwrap_or(Tile::fallback()), 0) };
        if opening {
            let mut t = 0;
            while t + PERIOD <= t0 {
                t += PERIOD;
                m.advance(t);
            }
        }
        // the reports: (x, y, down, ms)
        let mut reports = Vec::new();
        let first = place(f, f.late);
        let first = if f.jitter != (0, 0) { (first.0 - f.jitter.0, first.1 - f.jitter.1) } else { first };
        reports.push((first.0, first.1, true, 0.0f32));
        let mut t = f.late;
        if f.jitter != (0, 0) {
            t += 4.0;
            reports.push((first.0 + f.jitter.0, first.1 + f.jitter.1, true, t - f.late));
        }
        let mut last = reports.last().map(|r| (r.0, r.1)).unwrap();
        while t + 4.0 <= f.ms + f.late {
            t += 4.0;
            let (x, y) = place(f, t);
            reports.push((x, y, true, t - f.late));
            last = (x, y);
        }
        if f.roll != 0 {
            t += 4.0;
            reports.push((last.0, last.1 + f.roll, true, t - f.late));
        }
        reports.push((0, 0, false, t + 4.0 + f.hold - f.late));
        // the times they are read at: each at once, or three at a time spread back
        let times: Vec<u64> = if f.batched {
            let n = reports.len();
            let mut out = vec![0u64; n];
            let mut prev = t0;
            for c in (0..n).step_by(3) {
                let end = (c + 3).min(n);
                let now = t0 + ((reports[end - 1].3 * 1e6) as u64).div_ceil(12 * MS) * 12 * MS;
                for k in c..end {
                    out[k] = report_time(prev, now, k - c, end - c);
                }
                prev = now;
            }
            out
        } else {
            reports.iter().map(|r| t0 + (r.3 * 1e6) as u64).collect()
        };
        let (x, y, _, _) = reports[0];
        if y < H - EDGE - MARGIN {
            return Out::App;
        }
        m.grab(x, y, times[0]);
        let mut lip: Option<Lip> = None;
        for (k, &(x, y, down, _)) in reports.iter().enumerate().skip(1) {
            let now = times[k];
            if let Some(l) = lip.as_mut() {
                if down {
                    l.moved(x, y, now);
                    continue;
                }
                return if l.release(now).0 { Out::Home } else { Out::Back };
            }
            if m.press_due(now).is_some() {
                return Out::App;
            }
            match m.touch(x, y, down, now) {
                Edge::Hand { .. } => return Out::App,
                Edge::Began if tile.is_none() => lip = m.lip(),
                Edge::Let { home } | Edge::Jumped { home } => return if home { Out::Home } else { Out::Back },
                _ => {}
            }
        }
        unreachable!("no lift");
    }
    fn every(f: &Finger, want: Out, what: &str) {
        for tile in all_tiles() {
            assert_eq!(run(f, Some(tile), false), want, "{what} on {tile:?}");
        }
        assert_eq!(run(f, None, false), want, "{what} on the agent");
    }

    #[test]
    fn every_swipe_is_decided_the_same_for_every_app_and_the_agent() {
        // a thumb that slows to a stop: short ones go back, from 64 logical px they go home
        for (travel, ms, want) in [(60.0, 400.0, Out::Back), (100.0, 400.0, Out::Back), (128.0, 500.0, Out::Home), (140.0, 300.0, Out::Home), (200.0, 600.0, Out::Home), (400.0, 800.0, Out::Home), (800.0, 900.0, Out::Home)] {
            every(&Finger { shape: 1, ..finger(travel, ms) }, want, &format!("ease-out {travel}/{ms}"));
        }
        // flicks at a steady speed
        for (travel, ms, want) in [(40.0, 60.0, Out::Back), (60.0, 80.0, Out::Home), (80.0, 50.0, Out::Home), (150.0, 80.0, Out::Home), (300.0, 120.0, Out::Home), (600.0, 150.0, Out::Home)] {
            every(&finger(travel, ms), want, &format!("flick {travel}/{ms}"));
        }
        // slanted (a thumb): within the edge angle window, 77.5 degrees from straight up
        for angle in [30.0, 45.0, 55.0, 62.0, 65.0, 70.0, -70.0] {
            every(&Finger { angle, ..finger(300.0, 120.0) }, Out::Home, &format!("slanted {angle}"));
        }
        every(&Finger { angle: 82.0, ..finger(300.0, 120.0) }, Out::App, "nearly flat");
        // a long swipe with a roll down as the finger lifts
        for roll in [4, 8, 10, 12, 20] {
            every(&Finger { roll, shape: 1, ..finger(400.0, 500.0) }, Out::Home, &format!("lift roll {roll}"));
        }
        // a lift read late (the finger still meanwhile)
        for hold in [20.0, 40.0, 60.0, 200.0] {
            every(&Finger { hold, ..finger(150.0, 80.0) }, Out::Home, &format!("150/80 held {hold}"));
        }
        every(&Finger { hold: 20.0, ..finger(100.0, 60.0) }, Out::Home, "100/60 held 20");
        for hold in [40.0, 60.0, 200.0] {
            every(&Finger { hold, ..finger(100.0, 60.0) }, Out::Back, &format!("100/60 held {hold}"));
        }
        // where it comes down: in the strip; just above it, a flick (carried back into it)
        for y0 in [1599.0, 1560.0, 1500.0, 1489.0, 1480.0] {
            every(&Finger { y0, ..finger(300.0, 120.0) }, Out::Home, &format!("from {y0}"));
        }
        every(&Finger { y0: 1440.0, ..finger(300.0, 120.0) }, Out::App, "from 1440");
        every(&Finger { y0: 1480.0, shape: 1, ..finger(200.0, 600.0) }, Out::App, "a slow one from 1480");
        every(&Finger { y0: 1599.0, late: 8.0, ..finger(600.0, 60.0) }, Out::Home, "first report 8 ms late");
        // a finger flattening as it lands, then up
        for jitter in [(9, 0), (6, 6), (8, 2), (-9, -3), (12, 4), (14, 0), (0, 3)] {
            every(&Finger { jitter, ..finger(300.0, 120.0) }, Out::Home, &format!("landing {jitter:?}"));
        }
        // the reports read three at a time behind long frames
        for (travel, ms, shape, want) in [(150.0, 80.0, 0, Out::Home), (40.0, 60.0, 0, Out::Back), (128.0, 500.0, 1, Out::Home), (60.0, 400.0, 1, Out::Back)] {
            every(&Finger { batched: true, shape, ..finger(travel, ms) }, want, &format!("batched {travel}/{ms}"));
        }
    }

    #[test]
    fn a_swipe_during_an_opening_goes_home() {
        for f in [finger(150.0, 80.0), Finger { shape: 1, ..finger(200.0, 600.0) }] {
            for tile in all_tiles() {
                assert_eq!(run(&f, Some(tile), true), Out::Home, "{tile:?}");
            }
        }
    }

    /// Up `up` px in 8 px steps 4 ms apart, then down `down` at 800 px a second, and let go.
    fn up_then_down(up: i32, down: i32) -> (Out, Out) {
        let drive = |agent: bool| {
            let mut m = opened();
            m.grab(360, 1596, 0);
            let (mut t, mut y) = (0u64, 1596);
            let mut lip: Option<Lip> = None;
            let mut feed = |m: &mut Motion, y: i32, t: u64| {
                if let Some(l) = lip.as_mut() {
                    l.moved(360, y, t);
                } else if m.moved(360, y, t) == Edge::Began && agent {
                    lip = m.lip();
                }
            };
            for _ in 0..up / 8 {
                t += 4 * MS;
                y -= 8;
                feed(&mut m, y, t);
            }
            for _ in 0..down / 4 {
                t += 5 * MS;
                y += 4;
                feed(&mut m, y, t);
            }
            let home = match lip {
                Some(mut l) => l.release(t + 4 * MS).0,
                None => m.release(t + 4 * MS),
            };
            if home { Out::Home } else { Out::Back }
        };
        (drive(false), drive(true))
    }

    #[test]
    fn a_finger_that_turns_back_goes_back_unless_it_went_most_of_the_way() {
        assert_eq!(up_then_down(400, 200), (Out::Back, Out::Back));
        assert_eq!(up_then_down(200, 30), (Out::Back, Out::Back));
        assert_eq!(up_then_down(1000, 30), (Out::Home, Out::Home), "past 0.6 of the glass less 50 pt");
        // 65 px in 20 ms
        let mut m = opened();
        m.grab(360, 1596, 0);
        for k in 1..=5u64 {
            m.moved(360, 1596 - k as i32 * 13, k * 4 * MS);
        }
        assert!(m.release(24 * MS));
        // the thresholds: down 541 px a second is no turn back, 543 with as much across is
        let back = |vy: f32, vx: f32| {
            // (risen 560 px, then turned: far enough to go home unless it is coming back down)
            let mut c = Contact::new(360, 1560, 0, false);
            c.moved(360, 1000, 4 * MS);
            for k in 1..=10u64 {
                let t = k * 4 * MS;
                c.moved(360 + (vx * t as f32 * 1e-9) as i32, 1000 + (vy * t as f32 * 1e-9) as i32, 4 * MS + t);
            }
            !decide(&c, 1000, 44 * MS).home
        };
        assert!(!back(500.0, 0.0) && back(600.0, 0.0) && back(600.0, 590.0) && !back(600.0, 700.0));
    }

    #[test]
    fn another_finger_is_a_new_contact_not_a_turn_back() {
        let mut m = opened();
        m.grab(360, 1590, 0);
        for k in 1..=10u64 {
            m.moved(360, 1590 - k as i32 * 30, k * 4 * MS);
        }
        // a palm comes down 300 px lower, 4 ms later: the swipe let go where it was (home: it
        // rose 290 px), and the report is a new contact
        assert_eq!(m.moved(360, 1590, 44 * MS), Edge::Jumped { home: true });
        // a fast finger is no jump: 120 px in 4 ms
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1570, 4 * MS);
        assert_eq!(m.moved(360, 1450, 8 * MS), Edge::Kept);
    }

    #[test]
    fn the_cable_swipe_on_the_agent_is_read_from_what_reached_it() {
        // the evidence (3 December): two positions 200 ms apart, the lift 1.2 s later: it stood
        // still; 42 px up is short of FAR, back
        let mut m = opened();
        m.grab(360, 1592, 0);
        m.moved(360, 1542, 200 * MS);
        let mut l = m.lip().unwrap();
        let d = l.decision(1400 * MS);
        assert!(!d.home && d.vy == 0.0 && d.rise == 50.0 && d.quiet_ms == 1200, "{d:?}");
        assert!(!l.release(1400 * MS).0);
        // all 21 of its steps seen, 60 ms apart: home
        let mut m = opened();
        m.grab(360, 1592, 0);
        let mut lip: Option<Lip> = None;
        for k in 1..=20u64 {
            let y = 1592 - round(k as f32 * 49.6);
            match lip.as_mut() {
                Some(l) => {
                    l.moved(360, y, k * 60 * MS);
                }
                None => {
                    m.moved(360, y, k * 60 * MS);
                    lip = m.lip();
                }
            }
        }
        assert!(lip.unwrap().release(21 * 60 * MS).0);
    }

    #[test]
    fn the_fingers_speed_is_its_own() {
        // 150 px in 80 ms, the lift 4 ms after the last move: 1875 px a second within a tenth
        let mut c = Contact::new(360, 1596, 0, false);
        for k in 1..=20u64 {
            c.moved(360, 1596 - round(k as f32 * 7.5), k * 4 * MS);
        }
        let (_, vy) = c.velocity(Some(84 * MS));
        assert!((vy + 1875.0).abs() < 187.5, "{vy}");
        // at 45 degrees x as much as y
        let mut c = Contact::new(360, 1596, 0, false);
        for k in 1..=20u64 {
            c.moved(360 - k as i32 * 6, 1596 - k as i32 * 6, k * 4 * MS);
        }
        let (vx, vy) = c.velocity(None);
        assert!((vx - vy).abs() < 0.05 * vy.abs(), "{vx} {vy}");
        // one report 6 px off does not change much
        let mut c = Contact::new(360, 1596, 0, false);
        for k in 1..=20u64 {
            c.moved(360, 1596 - k as i32 * 12 + if k == 17 { 6 } else { 0 }, k * 4 * MS);
        }
        assert!((c.velocity(None).1 + 3000.0).abs() < 300.0, "{:?}", c.velocity(None));
    }

    #[test]
    fn a_contact_the_system_ended_is_no_ones_until_the_lift() {
        let mut swallow = false;
        assert!(!swallowed(&mut swallow, true), "nothing to swallow");
        swallow = true;
        // (the agent's lip refused at recognition: ten more moves and the lift reach no one)
        for _ in 0..10 {
            assert!(swallowed(&mut swallow, true));
        }
        assert!(swallowed(&mut swallow, false));
        assert!(!swallow && !swallowed(&mut swallow, true), "the next contact is a new one");
        // a held window whose lift was lost goes back to its app, never home
        let mut m = opened();
        m.grab(360, 1590, 0);
        for k in 1..=10u64 {
            m.moved(360, 1590 - k as i32 * 40, k * 4 * MS);
        }
        m.cancel(44 * MS);
        assert!(!m.has_contact() && m.goal == 1.0);
        rects(&mut m, 44 * MS);
        assert!(m.shows_app());
    }

    // ---- the agent's screen left from the bottom edge (os/agent.js `lip`)

    #[test]
    fn the_agents_lip_follows_the_finger_from_where_the_drag_began() {
        let mut m = opened();
        m.grab(360, 1580, 0);
        assert!(m.lip().is_none(), "not a drag yet");
        // up past the slop (8): the Home gesture, and the lip's way counts from the slop on
        m.moved(361, 1570, 8_000_000);
        let mut lip = m.lip().expect("a drag up");
        assert!((lip.way() - (-2.0 / LIP_SPAN)).abs() < 1e-6, "no jump at the slop: {}", lip.way());
        // one to one: a tenth of the span up is p 0.9 (agent.js 1 + dy / span)
        assert!(lip.moved(361, 1572 - 154, 16_000_000));
        assert!((lip.way() + 0.1).abs() < 1e-6, "{}", lip.way());
        assert!(!lip.moved(361, 1572 - 154, 20_000_000), "the same place is no move");
        // (span: the screen less 30 logical px, in device px)
        assert_eq!(LIP_SPAN, 1540.0);
        // a contact that went sideways is not the lip
        let mut m = opened();
        m.grab(360, 1580, 0);
        m.moved(390, 1578, 8_000_000);
        assert!(m.lip().is_none());
    }

    #[test]
    fn another_finger_on_the_agents_screen_lets_its_swipe_go_as_any_apps() {
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1580, 4 * MS);
        let mut lip = m.lip().unwrap();
        for k in 1..=20u64 {
            lip.moved(360, 1580 - 12 * k as i32, 4 * MS + k * 4 * MS);
        }
        // a fast finger is no jump (120 px in 4 ms)
        assert_eq!(lip.jumped(360, 1340 - 120, 88 * MS), None);
        // a palm at the other side of the glass, the next report: the swipe let go at its last
        // place by its next report's time, and decided as any app's would be (3000 px a second up)
        let lift = lip.jumped(60, 1500, 90 * MS).unwrap();
        assert!(lift == 88 * MS && lip.last() == (360, 1340));
        assert!(lip.release(lift).0, "a 3000 px a second swipe closes");
    }

    #[test]
    fn the_agents_lip_closes_as_any_app_closes() {
        // (was the_agents_lip_closes_where_the_throw_would_carry_it_short_of_072: 431 px at rest,
        // against 128 for any app; now the same rule decides both)
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1580, 4 * MS);
        let mut lip = m.lip().unwrap();
        let mut y = 1580;
        for k in 1..=37u64 {
            let f = k as f32 / 37.0;
            let f = 1.0 - (1.0 - f) * (1.0 - f);
            y = 1580 - (280.0 * f) as i32;
            lip.moved(360, y, 4 * MS + k * 8 * MS);
        }
        let _ = y;
        let (closes, v) = lip.release(4 * MS + 300 * MS + 4 * MS);
        assert!(closes, "a 140 pt thumb swipe that slows closes the agent too ({v})");
        // through the finger's own samples: up 20 px every 8 ms (2500 px/s) and let go
        let flick = |hold: u64| {
            let mut m = opened();
            m.grab(360, 1590, 0);
            let mut y = 1590;
            let mut t = 0;
            m.moved(360, y - 10, 4_000_000);
            let mut lip = m.lip().unwrap();
            for _ in 0..12 {
                y -= 20;
                t += 8_000_000;
                lip.moved(360, y, t);
            }
            lip.release(t + hold)
        };
        let (closes, v) = flick(4 * MS);
        assert!(closes, "flicked up: it closes");
        assert!((v - (-2500.0 / LIP_SPAN)).abs() < 0.2, "the hand's speed in p a second: {v}");
        // the same, held still a tenth of a second before it lifts: no throw, but 250 px risen
        let (closes, v) = flick(100_000_000);
        assert!(closes && v.abs() < 1e-3, "{closes} {v}");
        // drawn up, then pushed back down and let go moving down: it goes back with the hand's
        // (downward) speed
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1580, 4_000_000);
        let mut lip = m.lip().unwrap();
        let (mut y, mut t) = (1580, 4_000_000u64);
        for _ in 0..20 {
            y -= 30;
            t += 8_000_000;
            lip.moved(360, y, t);
        }
        for _ in 0..6 {
            y += 25;
            t += 8_000_000;
            lip.moved(360, y, t);
        }
        let (closes, v) = lip.release(t + 4 * MS);
        assert!(!closes && v > 1.5, "pushed back down: it goes back ({closes} {v})");
        // a move along the edge only is no change of its way (device.rs keeps its sample)
        let mut m = opened();
        m.grab(360, 1590, 0);
        m.moved(360, 1580, 4_000_000);
        let mut lip = m.lip().unwrap();
        assert!(!lip.moved(370, 1580, 8_000_000));
        assert!(lip.moved(370, 1560, 12_000_000));
    }

    #[test]
    fn the_agents_screen_let_go_short_is_known_on_its_way_back() {
        // on 'sheet' (0.42 s, critically damped) from 0.75 at rest: 1 − 0.25 e^(−wt)(1 + wt)
        let t = Lip::back_after(0.75, 0.0, 0.865).unwrap();
        let w = core::f32::consts::TAU / 0.42;
        let at = |t: f32| 1.0 - 0.25 * (-w * t).exp() * (1.0 + w * t);
        assert!(at(t) >= 0.865 && at(t - 0.001) < 0.865, "{t}");
        assert!((0.09..0.12).contains(&t), "about a tenth of a second: {t}");
        // thrown up it gets there sooner; already there: at once
        assert!(Lip::back_after(0.75, 2.0, 0.865).unwrap() < t);
        assert_eq!(Lip::back_after(0.9, 0.0, 0.865), Some(0.0));
        // thrown down hard it still comes back (critically damped, from below 0.02 it does)
        assert!(Lip::back_after(0.75, -5.0, 0.865).is_some());
    }

    #[test]
    fn gpu_face_row_piecewise_split_matches_tile_face_row() {
        let tall_tile = Tile { x: 24, y: 300, w: 328, h: 400 };
        let short_tile = Tile { x: 24, y: 300, w: 328, h: 160 };
        let rect = Tile { x: 60, y: 120, w: 600, h: 1333 };
        for tile in [tall_tile, short_tile] {
            let fy0 = tile.face_row(rect, rect.y);
            let fy_end = tile.face_row(rect, rect.y + rect.h);
            let height_i = (rect.h * tile.w / rect.w.max(1)).max(1);
            let piece_split = (fy_end - fy0) != height_i;
            assert_eq!(piece_split, tile.h > ONE_TILE_ROW + 1 && height_i != tile.h);
            let split_dy = (((height_i / 2) * rect.w + tile.w - 1) / tile.w).clamp(0, rect.h);
            for dy in [0, 1, split_dy - 1, split_dy, rect.h - 1] {
                let expected = tile.face_row(rect, rect.y + dy) as f32;
                let step = tile.w as f32 / rect.w as f32;
                let off = if piece_split && dy >= split_dy {
                    fy_end as f32 - rect.h as f32 * step
                } else {
                    fy0 as f32
                };
                let got = off + dy as f32 * step;
                assert!((got - expected).abs() <= 1.1, "dy={dy} got={got} expected={expected}");
            }
        }
    }
}

/// Reuse Home's analytic spring so reversing a menu keeps its current speed.
pub fn edit_spring(d: f32, v: f32, t: f32, closing: bool) -> (f32, f32) {
    let response = if closing { 0.16 } else { 0.245 };
    spring_at(&tokens::Spring { response, damping_ratio: 0.84, stiffness: 0., damping: 0. }, d, v, t)
}
