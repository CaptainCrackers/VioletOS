//! A stationary press never consumes a scroll. Poll on deadline even when no
//! additional touch events arrive, then suppress the corresponding tap on lift.
use std::time::{Duration, Instant};

const DELAY: Duration = Duration::from_millis(430);
const SLOP: f32 = 18.0; // device pixels

#[derive(Default)]
pub struct Hold {
    pending: Option<(Instant, i32, i32)>,
    fired: bool,
}

impl Hold {
    pub fn begin(&mut self, x: i32, y: i32) {
        self.pending = Some((Instant::now() + DELAY, x, y));
        self.fired = false;
    }

    pub fn moved(&mut self, x: i32, y: i32) {
        if self.pending.is_some_and(|(_, x0, y0)| {
            (x as f32 - x0 as f32).hypot(y as f32 - y0 as f32) > SLOP
        }) {
            self.pending = None;
        }
    }

    pub fn wait(&self) -> Option<Duration> {
        self.pending.map(|(at, ..)| at.saturating_duration_since(Instant::now()))
    }

    /// The original down location, once, when the delay has elapsed.
    pub fn take(&mut self) -> Option<(i32, i32)> {
        let (at, x, y) = self.pending?;
        if Instant::now() < at {
            return None;
        }
        self.pending = None;
        self.fired = true;
        Some((x, y))
    }

    /// Cancel on blur, or on lift. True if the lift belongs to a menu.
    pub fn finish(&mut self) -> bool {
        self.pending = None;
        std::mem::take(&mut self.fired)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_commit_per_hold_and_drift_cancels_it() {
        let mut hold = Hold::default();
        hold.begin(1, 2);
        assert!(hold.take().is_none());
        hold.moved(20, 2);
        assert!(hold.wait().is_none());
        assert!(!hold.finish());
        hold.pending = Some((Instant::now(), 4, 6));
        hold.moved(7, 10);
        assert_eq!(hold.take(), Some((4, 6)));
        assert_eq!(hold.take(), None);
        assert!(hold.finish());
        assert!(!hold.finish());
    }
}
