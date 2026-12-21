//! The original contact drives the pad. A second contact latches selection,
//! even if it lifts first. Never interpret a surviving finger as a new key.
use super::{fp, Duration, Instant, Key, Keyboard, TOP};
use crate::{device::*, Event};

// Safari simulator capture: first pressed frame 45.560, first trackpad
// frame 45.930. Key legend contrast fell through the next 87 ms.
const HOLD: Duration = Duration::from_millis(370);
const SLOP: f32 = 10.;

#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Pad {
    Begin,
    Move(f32, f32),
    Anchor,
    End,
}

#[derive(Default)]
pub(super) struct Trackpad {
    pub enabled: bool,
    pub deadline: Option<Instant>,
    pub active: bool,
    pub fade: fp::spring::Motion,
    pub events: Vec<Pad>,
    owner: Option<u16>,
    secondary: Option<u16>,
}

impl Keyboard {
    /// A control consuming pad events through take_pad.
    pub fn editing(mut self) -> Self {
        self.pad.enabled = true;
        self
    }

    pub fn take_pad(&mut self) -> Vec<Pad> {
        std::mem::take(&mut self.pad.events)
    }

    pub fn cancel_touch(&mut self) {
        self.held = None;
        self.shown = None;
        self.pressed = None;
        self.pad = Trackpad {
            enabled: self.pad.enabled,
            ..Default::default()
        };
    }

    pub(super) fn arm_space(&mut self, now: Instant) {
        self.pad.deadline = self.pad.enabled.then_some(now + HOLD);
    }

    pub(super) fn update_pad(&mut self, now: Instant) -> bool {
        if self.pad.deadline.is_some_and(|at| now >= at) {
            self.pad.deadline = None;
            self.pressed = None;
            if !self.pad.enabled {
                return false;
            }
            self.pad.active = true;
            self.pad.events.push(Pad::Begin);
            fp::feel::haptic("tick");
            self.pad.fade.aim(1.);
        }
        if !self.pad.fade.moving() {
            return false;
        }
        if fp::look().settings.is("reduce", "on") {
            self.pad.fade.set(self.pad.fade.target);
        } else {
            self.pad
                .fade
                .advance(now, &fp::spring::spring(0.145, 1.), 0.005);
        }
        true
    }

    pub(super) fn space_touch(
        &mut self,
        kind: u16,
        x: f32,
        y: f32,
        now: Instant,
        out: &mut Vec<Key>,
    ) -> bool {
        if !self.held.is_some_and(|h| h.key == Some(Key::Space)) {
            return false;
        }
        self.update_pad(now);
        if !self.pad.active && kind == TOUCH_DOWN {
            if self.pad.deadline.take().is_some()
                || (!self.pad.enabled && self.pressed == Some(Key::Space))
            {
                out.push(Key::Space);
            }
            return false;
        }
        let held = self.held.as_mut().unwrap();
        match kind {
            TOUCH_DOWN if y >= super::tray_top() => self.pad.events.push(Pad::Anchor),
            TOUCH_MOVE if self.pad.active => {
                self.pad
                    .events
                    .push(Pad::Move(x - held.last.0, y - held.last.1));
                held.last = (x, y);
            }
            TOUCH_MOVE => {
                if (x - held.from.0).hypot(y - held.from.1) > SLOP {
                    self.pad.deadline = None;
                    self.pressed = None;
                }
            }
            TOUCH_UP => {
                if self.pad.active {
                    self.pad.events.push(Pad::End);
                    self.pad.active = false;
                    self.pad.fade.aim(0.);
                    self.update_pad(now);
                } else if self.pad.deadline.take().is_some()
                    || (!self.pad.enabled && self.pressed == Some(Key::Space))
                {
                    out.push(Key::Space);
                }
                self.held = None;
                self.pressed = None;
            }
            _ => {}
        }
        true
    }

    /// Normalize the duplicated primary/slot streams. The primary stream also
    /// works alone (QEMU, mouse, accessibility and older touch controllers).
    pub fn route(&mut self, e: &Event) -> Option<u16> {
        if e.kind == MT_DOWN && self.pad.deadline.is_some() {
            // A slot transition may precede the frame that would have fired the hold.
            self.update_pad(Instant::now());
        }
        let p = &mut self.pad;
        match e.kind {
            MT_DOWN if p.owner.is_none() && p.secondary.is_none() => {
                p.owner = Some(e.code);
                None
            }
            MT_DOWN if p.owner.is_some() && p.secondary.is_none() && e.y >= TOP => {
                if p.active {
                    p.secondary = Some(e.code);
                    p.events.push(Pad::Anchor);
                    None
                } else {
                    // A second letter is a rollover. Commit the first on this down.
                    p.owner = Some(e.code);
                    Some(TOUCH_DOWN)
                }
            }
            MT_MOVE if p.owner == Some(e.code) => Some(TOUCH_MOVE),
            MT_UP if p.owner == Some(e.code) => {
                p.owner = None;
                Some(TOUCH_UP)
            }
            MT_UP if p.secondary == Some(e.code) => {
                p.secondary = None;
                None
            }
            TOUCH_UP if p.owner.is_some() || p.secondary.is_some() => None,
            TOUCH_MOVE if p.owner.is_some() || p.secondary.is_some() => None,
            TOUCH_DOWN if p.secondary.is_some() => None,
            TOUCH_DOWN | TOUCH_MOVE | TOUCH_UP => Some(e.kind),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn space(k: &mut Keyboard) {
        assert_eq!(k.key_at(350, 1510), Some(Key::Space));
        assert!(k.touch(TOUCH_DOWN, 350, 1510, "").is_empty());
    }
    #[test]
    fn a_control_without_an_editor_still_gets_one_space() {
        let mut k = Keyboard::default();
        space(&mut k);
        assert!(k.next_tick().is_none());
        k.update_pad(Instant::now() + HOLD);
        assert_eq!(k.touch(TOUCH_UP, 350, 1510, ""), [Key::Space]);
        assert!(k.take_pad().is_empty());
    }

    #[test]
    fn tap_cancel_rollover_and_blur() {
        let mut k = Keyboard::default().editing();
        space(&mut k);
        assert_eq!(k.touch(TOUCH_UP, 350, 1510, ""), [Key::Space]);
        assert!(k.touch(TOUCH_UP, 350, 1510, "").is_empty());
        space(&mut k);
        k.touch(TOUCH_MOVE, 380, 1510, "");
        assert!(k.touch(TOUCH_UP, 350, 1510, "").is_empty());
        space(&mut k);
        assert_eq!(k.touch(TOUCH_DOWN, 40, TOP + 75, ""), [Key::Space]);
        assert_eq!(k.touch(TOUCH_UP, 40, TOP + 75, ""), [Key::Char('q')]);
        space(&mut k);
        k.cancel_touch();
        assert!(k.next_tick().is_none());
        assert!(k.touch(TOUCH_UP, 350, 1510, "").is_empty());
    }
    #[test]
    fn either_lift_order_preserves_one_anchor_and_no_key() {
        for first in [1, 7] {
            let mut k = Keyboard::default().editing();
            let event = |kind, code| Event {
                kind,
                code,
                x: 350,
                y: 1510,
                t_us: 0,
                value: 0,
            };
            space(&mut k);
            assert_eq!(k.route(&event(MT_DOWN, 1)), None);
            let t = k.next_tick().unwrap();
            k.update_pad(t - Duration::from_millis(1));
            assert!(!k.pad.active);
            fp::feel::record(true);
            k.update_pad(t);
            assert_eq!(fp::feel::take(), ["tick"]);
            fp::feel::record(false);
            assert_eq!(k.route(&event(MT_DOWN, 7)), None);
            assert_eq!(k.route(&event(MT_MOVE, 7)), None);
            assert_eq!(k.route(&event(TOUCH_MOVE, 0)), None);
            let kind = k.route(&event(MT_MOVE, 1)).unwrap();
            assert!(k.touch(kind, 220, 1350, "").is_empty());
            for id in [first, 8 - first] {
                if let Some(kind) = k.route(&event(MT_UP, id)) {
                    assert!(k.touch(kind, 220, 1350, "").is_empty());
                }
            }
            assert_eq!(
                k.take_pad(),
                [Pad::Begin, Pad::Anchor, Pad::Move(-65., -80.), Pad::End]
            );
            assert!(k.held.is_none());
            space(&mut k);
            assert_eq!(k.touch(TOUCH_UP, 350, 1510, ""), [Key::Space]);
        }
    }
}
