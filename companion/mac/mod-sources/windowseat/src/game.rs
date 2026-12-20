// Distances are in half-resolution screen points, time is in seconds.
pub const X: f32 = 96.;
pub const STEP: f32 = 1. / 120.;
const GRAVITY: f32 = 1360.;
const LAUNCH: f32 = 538.;
const GRACE: f32 = 0.105;
const BUFFER: f32 = 0.14;
pub const BREAK_TIME: f32 = 0.52;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Mode {
    Ready,
    Running,
    Paused,
    Finished,
}
// Stages follow the odometer. Entering one never interrupts a jump.
pub const STAGES: [u32; 6] = [0, 100, 250, 500, 750, 1000];
pub fn stage(metres: u32) -> usize {
    STAGES.partition_point(|&at| at <= metres) - 1
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Hazard {
    Clear,
    Barricade,
    Tyre,
    LowSign,
    Hoist,
    Tunnel,
}
impl Hazard {
    pub fn overhead(self) -> bool {
        matches!(self, Self::LowSign | Self::Hoist | Self::Tunnel)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Surface {
    House(u8),
    Van,
    Sign,
    Wire,
    Wall,
    Bus,
    Truck,
    Girder,
    Scaffold,
    Train,
    Crumble,
}
use Surface::*;
#[derive(Clone, Copy, Debug)]
pub struct Ledge {
    pub left: f32,
    pub top: f32,
    pub width: f32,
    pub kind: Surface,
    pub hazard: Hazard,
    pub cracked: Option<f32>,
}
impl Ledge {
    // left and right are the odometer positions at contact. The sprite moves
    // at a relative rate, so timing, collision and drawing share one transform.
    pub fn rate(self) -> f32 {
        match self.kind {
            Bus => 0.81,
            Truck => 1.18,
            Train => 1.24,
            _ => 1.,
        }
    }
    pub fn right(self) -> f32 {
        self.left + self.width / self.rate()
    }
    pub fn screen_x(self, pos: f32) -> f32 {
        X + (self.left - pos) * self.rate()
    }
    pub fn broken(self, clock: f32) -> bool {
        self.age(clock) >= BREAK_TIME
    }
    pub fn age(self, clock: f32) -> f32 {
        self.cracked.map_or(0., |t| clock - t)
    }
    // Centre and half-width of the live obstacle in screen coordinates.
    pub fn obstacle(self, pos: f32, clock: f32) -> (f32, f32) {
        let mut x = self.screen_x(pos) + self.width * 0.5;
        let half = match self.hazard {
            Hazard::Tyre => {
                x += (x - X) * 0.23;
                15.
            }
            Hazard::Hoist => {
                x += 30. * (clock * 2.6).sin();
                29.
            }
            Hazard::LowSign | Hazard::Tunnel => {
                // Infrastructure is stationary even while a vehicle moves under it.
                x = X + (x - X) / self.rate();
                if self.hazard == Hazard::Tunnel {
                    65.
                } else {
                    40.
                }
            }
            Hazard::Barricade => 18.,
            Hazard::Clear => 0.,
        };
        (x, half)
    }
    pub fn hits(self, pos: f32, feet: f32, clock: f32) -> bool {
        if self.hazard == Hazard::Clear {
            return false;
        }
        let (x, half) = self.obstacle(pos, clock);
        if (x - X).abs() > half + 5. {
            return false;
        }
        let rise = self.top - feet;
        if self.hazard.overhead() {
            rise > 21. && rise < 112.
        } else {
            rise < 29. && rise > -43.
        }
    }
    pub fn height(self, x: f32) -> f32 {
        let t = ((x - self.left) / self.width).clamp(0., 1.);
        self.top
            + if matches!(self.kind, Wire) {
                112. * t * (1. - t)
            } else {
                0.
            }
    }
}

#[derive(Clone, Copy, Debug)]
pub enum Cue {
    Jump,
    Land,
    Perfect(u32),
    Miss,
}

pub struct Game {
    pub mode: Mode,
    pub road: Vec<Ledge>,
    pub pos: f32,
    pub feet: f32,
    pub ground: Option<usize>,
    pub clock: f32,
    pub air: f32,
    pub flight: f32,
    pub flip: i32,
    pub last_land: f32,
    pub takeoff: f32,
    pub best: u32,
    pub record: bool,
    pub chain: u32,
    pub cue: Option<Cue>,
    pub speed: f32,
    pub last_jump: f32,
    pub fall: f32,
    pub crash: Hazard,
    stage_index: usize,
    section_step: usize,
    vy: f32,
    pub previous: usize,
    grace: f32,
    buffer: f32,
    seed: u32,
    training_seed: u32,
    count: u32,
    jumps: u32,
    accurate: bool,
}

impl Game {
    pub fn new(best: u32, seed: u32) -> Self {
        let mut g = Self {
            mode: Mode::Ready,
            road: vec![Ledge {
                left: -38.,
                top: 477.,
                width: 174.,
                kind: House(0),
                hazard: Hazard::Clear,
                cracked: None,
            }],
            pos: X,
            feet: 477.,
            ground: Some(0),
            clock: 0.,
            air: 0.,
            flight: 1.,
            flip: 0,
            last_land: 10.,
            takeoff: 0.,
            best,
            record: false,
            chain: 0,
            cue: None,
            speed: 157.,
            last_jump: 10.,
            fall: 0.,
            crash: Hazard::Clear,
            stage_index: 0,
            section_step: 0,
            vy: 0.,
            previous: 0,
            grace: GRACE,
            buffer: 0.,
            seed,
            training_seed: 97,
            count: 0,
            jumps: 0,
            accurate: false,
        };
        g.extend();
        g
    }
    fn random(&mut self) -> f32 {
        // Keep the first section learnable. Later sections vary on retry.
        let state = if self.stage_index == 0 {
            &mut self.training_seed
        } else {
            &mut self.seed
        };
        *state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        (*state >> 8) as f32 / 16777216.
    }
    fn segment(&mut self, level: usize) -> (Surface, Hazard) {
        use Hazard::*;
        if level != self.stage_index {
            self.stage_index = level;
            self.section_step = 0;
        }
        let n = self.section_step;
        self.section_step += 1;
        // Introduce each silhouette alone before alternating high and low.
        let sequence: &[(Surface, Hazard)] = match level {
            1 => &[
                (Bus, Barricade),
                (Truck, LowSign),
                (Van, Clear),
                (Truck, Barricade),
                (Bus, LowSign),
                (Sign, Clear),
            ],
            2 => &[
                (Girder, Hoist),
                (Scaffold, Clear),
                (Girder, Barricade),
                (Sign, Clear),
                (Girder, Hoist),
                (Scaffold, Clear),
                (Truck, Tyre),
                (Wire, Clear),
            ],
            3 => &[
                (Train, Tunnel),
                (Crumble, Clear),
                (Train, Tyre),
                (Scaffold, Clear),
                (Train, Tunnel),
                (Sign, Clear),
                (Crumble, Clear),
                (Train, Barricade),
            ],
            4 => &[
                (Crumble, Clear),
                (Girder, Hoist),
                (Wire, Clear),
                (Truck, Tyre),
                (Crumble, Clear),
                (Train, Tunnel),
                (Scaffold, Clear),
                (Bus, Barricade),
            ],
            5 => &[
                (Train, Tunnel),
                (Crumble, Clear),
                (Wire, Clear),
                (Girder, Hoist),
                (Truck, Tyre),
                (Scaffold, Clear),
                (Bus, LowSign),
                (Crumble, Clear),
                (Train, Barricade),
                (House(0), Clear),
                (Sign, Clear),
                (Van, Clear),
            ],
            _ => {
                return (
                    match self.count {
                        1 => House(1),
                        2 => House(3),
                        3 => Van,
                        4 => Wall,
                        5 => Sign,
                        6 | 7 => Wire,
                        _ => House((self.random() * 5.) as u8),
                    },
                    Clear,
                )
            }
        };
        let (kind, hazard) = sequence[n % sequence.len()];
        if level >= 4 && n >= sequence.len() && self.random() < 0.45 {
            return match kind {
                Bus | Truck => (
                    kind,
                    if hazard.overhead() {
                        Barricade
                    } else {
                        LowSign
                    },
                ),
                Train => (Train, if hazard.overhead() { Tyre } else { Tunnel }),
                Girder => (Girder, Barricade),
                House(_) => (House((self.random() * 5.) as u8), Clear),
                _ => (kind, hazard),
            };
        }
        (kind, hazard)
    }
    fn extend(&mut self) {
        while self.road.last().unwrap().left < self.pos + 460. {
            let last = *self.road.last().unwrap();
            self.count += 1;
            let i = self.count;
            let level = stage(((last.right() + 100. - X) / 26.) as u32);
            let (kind, hazard) = self.segment(level);
            let (width, y) = match kind {
                House(k) => (
                    [174., 150., 132., 192., 144.][k as usize],
                    447. + self.random() * 81.,
                ),
                Van => (134., 562.),
                Bus => (392., 538.),
                Truck => (438., 531.),
                Train => (472., 521.),
                Girder => (406., 459. + self.random() * 47.),
                Scaffold => (153., 444. + self.random() * 57.),
                Crumble => (137., 490. + self.random() * 34.),
                Wall => (162., 569.),
                Sign => (119., 506. + self.random() * 16.),
                Wire => (242., 450. + self.random() * 20.),
            };
            let y = match i {
                1 => 499.,
                2 => 470.,
                _ => y,
            };
            // Leave room to clear an uphill lip even on a late jump. Keep a full
            // approach on the far side for the earliest possible next takeoff.
            let top = y.clamp(last.top - 63., last.top + 98.);
            let ramp = ((i as f32 - 3.) / 34.).clamp(0., 1.);
            let gap = if i == 1 {
                50.
            } else {
                55. + self.random() * (22. + 33. * ramp) + 16. * ramp
            };
            let velocity = (157_f32.powi(2) + 1.8 * (last.right() - X))
                .sqrt()
                .min(215.);
            let range = |dy: f32| {
                velocity * (LAUNCH + (LAUNCH * LAUNCH + 2. * GRAVITY * dy).sqrt()) / GRAVITY
            };
            let sag = if matches!(last.kind, Wire) { 16. } else { 0. };
            let reach = range(top - last.top - sag);
            let gap = if level >= 4 {
                // Keep a small, predictable runway on storm jumps.
                reach - 30. - self.random() * 17.
            } else if hazard != Hazard::Clear {
                // On long decks the player needs room to settle before the obstacle.
                reach - 48. - self.random() * 19.
            } else {
                gap
            };
            let gap = gap
                .max(range(top - last.top) - width + 30.)
                .min(reach - 31.);
            let left = last.right() + gap;
            self.road.push(Ledge {
                kind,
                hazard,
                cracked: None,
                top,
                width,
                left,
            });
        }
    }
    pub fn metres(&self) -> u32 {
        ((self.pos - X) / 26.) as u32
    }
    fn finish(&mut self, hit: Hazard) {
        self.mode = Mode::Finished;
        self.crash = hit;
        self.fall = self.clock;
        self.record = self.metres() > self.best;
        self.best = self.best.max(self.metres());
        self.cue = Some(Cue::Miss);
    }
    pub fn pause(&mut self) {
        if self.mode == Mode::Running {
            self.mode = Mode::Paused;
            self.buffer = 0.;
        }
    }
    pub fn tap(&mut self) {
        match self.mode {
            Mode::Paused => {
                self.mode = Mode::Running;
                return;
            }
            Mode::Finished => {
                *self = Self::new(self.best, self.seed.wrapping_add(1));
            }
            _ => {}
        }
        self.mode = Mode::Running;
        self.buffer = BUFFER;
        self.try_jump();
    }
    fn try_jump(&mut self) {
        if self.buffer <= 0. || (self.ground.is_none() && self.grace <= 0.) {
            return;
        }
        let from = self.road[self.previous];
        self.accurate = (from.right() - self.pos).abs() <= 14.;
        if !from.hazard.overhead() && from.hazard != Hazard::Clear {
            let (x, _) = from.obstacle(self.pos, self.clock);
            self.accurate |= ((x - X) / from.rate() - self.speed * 0.39).abs() < 17.;
        }
        self.ground = None;
        self.takeoff = self.feet;
        self.vy = -LAUNCH;
        self.air = 0.;
        self.last_jump = 0.;
        self.jumps += 1;
        self.flip = match (self.jumps - 1) % 5 {
            0 | 3 => 1,
            2 => -1,
            _ => 0,
        };
        let next = self.road[self.previous + 1];
        // Estimate contact time for the tuck, independent of the collision test.
        let mut ground = from;
        if self.pos + self.speed * 0.79 > from.right() {
            ground = next;
        }
        let dy = (ground.height(self.pos + self.speed * 0.79) - self.feet).max(-100.);
        self.flight = (LAUNCH + (LAUNCH * LAUNCH + 2. * GRAVITY * dy).sqrt()) / GRAVITY;
        self.buffer = 0.;
        self.grace = 0.;
        self.cue = Some(Cue::Jump);
    }
    pub fn step(&mut self) {
        if self.mode == Mode::Paused {
            return;
        }
        self.clock += STEP;
        if self.mode != Mode::Running {
            return;
        }
        self.pos += self.speed * STEP;
        self.speed = (self.speed + 0.9 * STEP).min(215.);
        self.last_land += STEP;
        self.last_jump += STEP;
        self.extend();
        if self.road[0].right() < self.pos - 300. && self.previous > 0 {
            self.road.remove(0);
            self.previous -= 1;
            if let Some(i) = self.ground.as_mut() {
                *i -= 1;
            }
        }
        if let Some(i) = self.ground {
            let p = self.road[i];
            self.feet = p.height(self.pos);
            if self.pos > p.right() || p.broken(self.clock) {
                self.ground = None;
                self.vy = 0.;
                self.grace = GRACE;
                self.air = 0.;
                self.flip = 0;
            }
        }
        if self.ground.is_none() {
            self.air += STEP;
            self.grace -= STEP;
            let old = self.feet;
            self.feet += self.vy * STEP + 0.5 * GRAVITY * STEP * STEP;
            self.vy += GRAVITY * STEP;
            if self.vy > 0. {
                for (i, p) in self.road.iter().enumerate().skip(self.previous) {
                    if self.pos < p.left - 7. || self.pos > p.right() || p.broken(self.clock) {
                        continue;
                    }
                    let y = p.height(self.pos);
                    if old <= y + 2. && self.feet >= y {
                        self.feet = y;
                        self.ground = Some(i);
                        self.vy = 0.;
                        self.grace = GRACE;
                        self.last_land = 0.;
                        let hurdle = i == self.previous
                            && !p.hazard.overhead()
                            && p.hazard != Hazard::Clear
                            && p.obstacle(self.pos, self.clock).0 < X;
                        self.chain = if self.accurate && (i != self.previous || hurdle) {
                            self.chain + 1
                        } else {
                            0
                        };
                        if p.kind == Crumble && p.cracked.is_none() {
                            self.road[i].cracked = Some(self.clock);
                        }
                        self.previous = i;
                        self.cue = Some(if self.chain > 0 {
                            Cue::Perfect(self.chain)
                        } else {
                            Cue::Land
                        });
                        break;
                    }
                }
            }
            if self.feet > 721. {
                self.finish(Hazard::Clear);
                return;
            }
        }
        if let Some(p) = self
            .road
            .iter()
            .find(|p| p.hits(self.pos, self.feet, self.clock))
        {
            self.finish(p.hazard);
            return;
        }
        self.try_jump();
        self.buffer -= STEP;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn run(g: &mut Game, n: u32) {
        for _ in 0..n {
            g.step()
        }
    }
    #[test]
    fn one_tap_and_retry() {
        let mut g = Game::new(0, 22);
        g.tap();
        run(&mut g, 110);
        assert_eq!(g.ground, Some(1));
        run(&mut g, 230);
        assert_eq!(g.mode, Mode::Finished);
        let best = g.best;
        assert!(best > 0);
        g.tap();
        assert_eq!(g.best, best);
        assert_eq!(g.ground, None);
        assert_eq!(g.mode, Mode::Running);
    }
    #[test]
    fn no_double_jump_or_pause_drift() {
        let mut g = Game::new(0, 3);
        g.tap();
        run(&mut g, 40);
        g.tap();
        run(&mut g, 10);
        g.pause();
        let p = g.pos;
        run(&mut g, 500);
        assert_eq!(p, g.pos);
        g.tap();
        run(&mut g, 59);
        assert_eq!(g.jumps, 1);
        assert!(g.ground.is_some());
    }
    #[test]
    fn late_and_buffered() {
        let mut g = Game::new(0, 8);
        g.tap();
        run(&mut g, 93);
        g.tap();
        run(&mut g, 15);
        assert_eq!(g.jumps, 2);
        let mut g = Game::new(0, 1);
        g.tap();
        run(&mut g, 190);
        assert!(g.ground.is_none());
        g.tap();
        assert_eq!(g.jumps, 2);
    }
    #[test]
    fn stages_and_pattern() {
        let mut g = Game::new(0, 4);
        let mut seen = vec![];
        for (i, &m) in STAGES.iter().enumerate() {
            assert_eq!(stage(m), i);
            if i > 0 {
                assert_eq!(stage(m - 1), i - 1);
            }
            for _ in 0..12 {
                seen.push(g.segment(i).1);
            }
        }
        for h in [
            Hazard::Tyre,
            Hazard::Barricade,
            Hazard::Hoist,
            Hazard::LowSign,
            Hazard::Tunnel,
        ] {
            assert!(seen.contains(&h));
        }
    }
    fn fixture(kind: Surface, hazard: Hazard) -> Game {
        let mut g = Game::new(0, 22);
        g.road.clear();
        g.road.push(Ledge {
            kind,
            hazard,
            cracked: None,
            left: X,
            top: 500.,
            width: 400.,
        });
        g.feet = 500.;
        g.speed = 215.;
        g.mode = Mode::Running;
        g.extend();
        g
    }
    #[test]
    fn jump_the_low_obstacles_and_run_under_the_high_ones() {
        use Hazard::*;
        for (kind, h) in [
            (Truck, Barricade),
            (Bus, Barricade),
            (Train, Tyre),
            (Girder, Hoist),
            (Truck, LowSign),
            (Train, Tunnel),
        ] {
            for jump in [true, false] {
                let mut g = fixture(kind, h);
                let half = g.road[0].width / (2. * g.road[0].rate());
                let n = ((half / g.speed - 0.39) / STEP).round() as u32;
                run(&mut g, n);
                if jump {
                    g.tap();
                }
                run(&mut g, 97);
                if jump == h.overhead() {
                    assert_eq!(g.mode, Mode::Finished, "{h:?}");
                    assert_eq!(g.crash, h);
                    let best = g.best;
                    g.tap();
                    assert_eq!(g.best, best);
                    assert_eq!(g.mode, Mode::Running);
                    assert_eq!(g.crash, Clear);
                } else {
                    assert_eq!(g.mode, Mode::Running, "{h:?}");
                    assert_eq!(g.ground, Some(0));
                }
            }
        }
    }
    #[test]
    fn planks_fall_and_cannot_be_reused() {
        let mut g = fixture(Crumble, Hazard::Clear);
        g.road[0].cracked = Some(0.);
        g.road[0].width = 137.;
        run(&mut g, 60);
        assert!(g.ground.is_some());
        run(&mut g, 5);
        assert!(g.road[0].broken(g.clock));
        assert!(g.ground.is_none());
        run(&mut g, 80);
        assert_eq!(g.mode, Mode::Finished);
    }
    #[test]
    fn routes_remain_reachable() {
        for seed in 0..256 {
            let mut g = Game::new(0, seed);
            g.tap();
            for _ in 0..23000 {
                if let Some(i) = g.ground {
                    let p = g.road[i];
                    let hurdle = matches!(p.hazard, Hazard::Barricade | Hazard::Tyre);
                    let d = (p.obstacle(g.pos, g.clock).0 - X) / p.rate();
                    if (hurdle && d > 0. && d < g.speed * 0.39 + ((seed % 21) as f32 - 10.))
                        || p.right() - g.pos < 2. + (seed % 32) as f32
                    {
                        g.tap();
                    }
                }
                g.step();
                assert_eq!(
                    g.mode,
                    Mode::Running,
                    "seed {seed}, ledge {} at {}, {:?}",
                    g.count,
                    g.pos,
                    g.road
                );
            }
            assert!(g.metres() > 1400);
            assert!(g.road.len() < 10);
        }
    }
}
