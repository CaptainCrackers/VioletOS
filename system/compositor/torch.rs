//! Lock shortcut. No gesture can become a keypad press (or vice versa).
//! Times are monotonic nanoseconds. A displaced or interrupted hold stays
//! cancelled until every finger has lifted.
const HOLD: u64 = 480_000_000;
pub const X: i32 = 112;
pub const Y: i32 = 684;

#[derive(Default)]
pub struct Shortcut {
    pub state: u32,
    pub silent: bool,
    pub depth: f32,
    speed: f32,
    last: u64,
    poll: u64,
    armed: u64,
    hold: Option<(u64, i32, i32, bool)>,
}

impl Shortcut {
    pub fn reset(&mut self, now: u64) {
        *self = Self {
            silent: self.silent,
            armed: now + super::trusted::ARM_NS,
            ..Self::default()
        };
    }

    pub fn cancel(&mut self) {
        self.hold = None;
    }

    pub fn touch(&mut self, x: i32, y: i32, down: bool, first: bool, now: u64) {
        if !down {
            self.cancel();
        } else if first
            && now >= self.armed
            && self.state != 0
            && x.abs_diff(X) <= 60
            && y.abs_diff(Y) <= 60
            && (x - X) * (x - X) + (y - Y) * (y - Y) <= 3600
        {
            self.hold = Some((now, x, y, matches!(self.state, 1 | 9)));
        } else if self
            .hold
            .is_some_and(|(_, a, b, _)| x.abs_diff(a) > 24 || y.abs_diff(b) > 24)
        {
            self.cancel();
        }
    }

    pub fn moving(&self) -> bool {
        self.hold.is_some() || self.depth != 0.0 || self.speed != 0.0
    }

    pub fn step(
        &mut self,
        now: u64,
        reduce: bool,
        mut command: impl FnMut(u32, bool) -> u32,
    ) -> bool {
        let old = (self.state, self.depth);
        let mut target = 0.0;
        if let Some((start, _, _, on)) = self.hold {
            let elapsed = now.saturating_sub(start);
            if elapsed >= HOLD {
                self.cancel();
                // Explicit target: a safety trip mid-hold must never toggle it back on.
                self.state = command(if on { 2 } else { 0 }, !self.silent);
                self.poll = now + 250_000_000;
            } else {
                target = 0.68 + 0.32 * elapsed as f32 / HOLD as f32;
            }
        }
        if now >= self.poll {
            self.state = command(crate::protocol::TORCH_QUERY, false);
            self.poll = now + 250_000_000;
        }
        if reduce {
            self.depth = 0.0;
            self.speed = 0.0;
        } else {
            // Integrate the spring in bounded substeps, keeping velocity on reversal.
            let mut dt = now.saturating_sub(self.last).min(80_000_000) as f32 * 1e-9;
            while dt > 0.0 {
                let h = dt.min(0.004);
                self.speed += (1024.0 * (target - self.depth) - 49.0 * self.speed) * h;
                self.depth += self.speed * h;
                dt -= h;
            }
            if (target - self.depth).abs() < 0.002 && self.speed.abs() < 0.06 {
                self.depth = target;
                self.speed = 0.0;
            }
        }
        self.last = now;
        old != (self.state, self.depth)
    }
}
