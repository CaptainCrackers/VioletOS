//! One finger owns an alert from touchdown through lift. This module knows
//! nothing about rectangles, glyphs, app identities or the display protocol.
//! Time is monotonic ns. Distances are 2x panel pixels, velocities px/s.
use super::ui::expf;

const HOLD: u64 = 500_000_000;
const SLOP: i32 = 20;
const STALE: u64 = 75_000_000;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Target {
    Body,
    Open,
    Dismiss,
    Outside,
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Action {
    None,
    Expand,
    Open,
    Dismiss,
}

#[derive(Default)]
struct Spring {
    x: f32,
    v: f32,
}

impl Spring {
    // Exact critically damped solution. No fixed step or frame-count dependency.
    fn advance(&mut self, target: f32, dt: f32, omega: f32, reduce: bool) {
        let dx = self.x - target;
        let b = self.v + omega * dx;
        let decay = expf(-omega * dt.min(1.0));
        self.x = target + (dx + b * dt) * decay;
        self.v = (self.v - omega * b * dt) * decay;
        if reduce || ((self.x - target).abs() < 0.35 && self.v.abs() < 6.0) {
            self.x = target;
            self.v = 0.0;
        }
    }
}

struct Finger {
    x: i32,
    y: i32,
    start: u64,
    at: u64,
    last: i32,
    origin: f32,
    velocity: f32,
    target: Target,
    dragged: bool,
    cancelled: bool,
    held: bool,
}

#[derive(Default)]
pub struct Motion {
    offset: Spring,
    reveal: Spring,
    finger: Option<Finger>,
    at: u64,
    pub expanded: bool,
    pub leaving: bool,
}

impl Motion {
    pub fn enter(now: u64, height: u32) -> Self {
        Self {
            at: now,
            offset: Spring {
                x: -(height as f32) - 8.,
                v: 0.,
            },
            ..Self::default()
        }
    }

    pub fn captured(&self) -> bool {
        self.finger.is_some()
    }
    pub fn pressed(&self) -> Target {
        self.finger
            .as_ref()
            .filter(|f| !f.dragged && !f.held && !f.cancelled)
            .map_or(Target::Outside, |f| f.target)
    }
    pub fn offset(&self) -> i32 {
        self.offset.x as i32
    }
    pub fn extra(&self) -> u32 {
        self.reveal.x.max(0.0) as u32
    }
    pub fn gone(&self, height: u32) -> bool {
        self.leaving && self.offset.x <= -(height as f32)
    }
    pub fn leave(&mut self) {
        self.leaving = true;
    }
    pub fn down(&mut self, target: Target, x: i32, y: i32, now: u64) {
        // Re-grab the current presentation position, including a timeout exit.
        self.leaving = false;
        self.at = now;
        self.offset.v = 0.;
        self.finger = Some(Finger {
            x,
            y,
            start: now,
            at: now,
            last: y,
            velocity: 0.,
            origin: self.offset.x,
            target,
            dragged: false,
            cancelled: false,
            held: false,
        });
    }

    fn hold(&mut self, now: u64) -> Action {
        if let Some(f) = self.finger.as_mut() {
            if !self.expanded && f.target == Target::Body && !f.cancelled && !f.dragged && now.saturating_sub(f.start) >= HOLD {
                f.held = true;
                self.expanded = true;
                return Action::Expand;
            }
        }
        Action::None
    }

    pub fn touch(&mut self, x: i32, y: i32, down: bool, hit: Target, now: u64) -> Action {
        let Some(f) = self.finger.as_mut() else { return Action::None };
        let dx = x - f.x;
        let dy = y - f.y;
        if !f.dragged && dx.abs().max(dy.abs()) > SLOP {
            f.dragged = true;
            f.cancelled |= dx.abs() >= dy.abs();
        }
        if y != f.last {
            let dt = now.saturating_sub(f.at);
            let v = ((y - f.last) as f32 * 1e9 / dt.max(4_000_000) as f32).clamp(-3800., 3800.);
            f.velocity = if f.at == f.start || dt > STALE {
                v
            } else {
                0.35 * f.velocity + 0.65 * v
            };
            f.at = now;
            f.last = y;
        }
        if f.dragged && !f.cancelled {
            // Rubber band only beyond the resting edge. Upward travel is 1:1.
            let raw = f.origin + dy as f32;
            self.offset.x = if raw < 0. { raw } else { raw / (1. + raw / 102.) };
        }
        let hold = self.hold(now);
        if down {
            return hold;
        }
        let f = self.finger.take().unwrap();
        self.at = now;
        if f.cancelled {
            return Action::None;
        }
        if f.dragged {
            let v = if now.saturating_sub(f.at) > STALE { 0. } else { f.velocity };
            self.offset.v = if self.offset.x > 0. {
                let gain = (1. - self.offset.x / 102.).max(0.);
                v * gain * gain
            } else {
                v
            };
            // Project in points using the notification framework's signed v²
            // model, then return to 2x panel pixels. Compact thresholds are
            // tuned for our 136 px surface. These are not hardware constants.
            let projected = dy as f32 + v * v.abs() / (2. * 10_000. * 0.998 * 2. * 2.);
            if dy < -SLOP && projected <= -72. {
                return Action::Dismiss;
            }
            if dy > SLOP && projected >= 92. && !self.expanded {
                self.expanded = true;
                return Action::Expand;
            }
            return Action::None;
        }
        if f.held || hit != f.target {
            return hold;
        }
        match f.target {
            Target::Open | Target::Body => Action::Open,
            Target::Dismiss => Action::Dismiss,
            Target::Outside => Action::None,
        }
    }

    pub fn advance(&mut self, now: u64, height: u32, extra: u32, reduce: bool) -> Action {
        let dt = now.saturating_sub(self.at) as f32 * 1e-9;
        self.at = now;
        let action = self.hold(now);
        if !self.captured() {
            let goal = if self.leaving { -(height as f32) - 12. } else { 0. };
            self.offset.advance(goal, dt, if self.leaving { 28. } else { 17. }, reduce);
        }
        self.reveal.advance(if self.expanded { extra as f32 } else { 0. }, dt, 20., reduce);
        action
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn partial_swipe_projects_velocity_and_regrabs_the_moving_surface() {
        let mut m = Motion::default();
        let release = |m: &mut Motion, duration| {
            m.down(Target::Body, 360, 180, 0);
            m.touch(360, 142, true, Target::Body, duration);
            m.touch(360, 142, false, Target::Body, duration)
        };
        assert_eq!(release(&mut Motion::default(), 20_000_000), Action::Dismiss);
        assert_eq!(release(&mut m, 220_000_000), Action::None);
        m.advance(240_000_000, 136, 100, false);
        let at = m.offset();
        assert!(at > -45 && at < 0);
        m.down(Target::Body, 360, 155, 250_000_000);
        m.advance(287_000_000, 136, 100, false);
        assert_eq!(m.offset(), at);
        assert_eq!(m.touch(480, 155, false, Target::Open, 290_000_000), Action::None);
        m.advance(300_000_000, 136, 100, true);
        assert_eq!(m.offset(), 0);
    }

    #[test]
    fn resting_before_lift_drops_velocity_and_a_slide_between_actions_cancels() {
        let mut m = Motion::default();
        m.down(Target::Body, 300, 150, 0);
        m.touch(300, 110, true, Target::Body, 20_000_000);
        assert_eq!(m.touch(300, 110, false, Target::Body, 200_000_000), Action::None);
        m.down(Target::Open, 355, 300, 300_000_000);
        assert_eq!(m.touch(370, 300, false, Target::Dismiss, 400_000_000), Action::None);
    }
}
