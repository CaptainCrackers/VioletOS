//! A passive Display overlay. One reversible playhead travels from the port
//! (0) to the pill (OPEN) and on to the real band battery (END). Direction
//! changes keep both position and velocity. Times are in ms, never frames.
use super::{expf, status_band as band, Hardware, Pen, Rect, BAND_H, H, W};
use crate::protocol::{CABLE_CHARGING, CABLE_FULL, CABLE_OUT};

const ARRIVE: f32 = 285.0;
const OPEN: f32 = 570.0;
const END: f32 = 860.0;
const FRAME_MS: u32 = 16;

#[derive(Default)]
pub struct Motion {
    state: u8,
    connected: u8,
    position: f32,
    velocity: f32,
    last: u64,
    hold_until: u64,
    active: bool,
}

impl Motion {
    pub fn update(&mut self, state: u8, now: u64) {
        if state == 0 || state == self.state {
            return;
        }
        let was = self.state;
        self.state = state;
        if state != CABLE_OUT {
            self.connected = state;
        }
        if was == 0 {
            self.position = if state == CABLE_OUT { 0.0 } else { END };
        } else if (was == CABLE_OUT) != (state == CABLE_OUT) {
            self.hold_until = 0;
            self.last = now;
            self.active = true;
        }
    }

    pub fn next_ms(&self, now: u64) -> Option<u32> {
        self.active.then(|| {
            if self.hold_until > now {
                (self.hold_until - now).div_ceil(1_000_000) as u32
            } else {
                FRAME_MS
            }
        })
    }

    pub fn cancel(&mut self) {
        self.active = false;
        self.velocity = 0.0;
        self.position = if self.state == CABLE_OUT { 0.0 } else { END };
    }

    pub fn frame(&mut self, now: u64, status: u32, studio: bool, lock: bool, reduce: bool) -> Frame {
        if !self.active {
            return Frame::default();
        }
        let forward = self.state != CABLE_OUT;
        if self.hold_until <= now {
            let dt = now.saturating_sub(self.last.max(self.hold_until)) as f32 * 1e-6;
            // Integrate the exponential velocity change analytically. A reversal
            // brakes over ~2 frames even when the panel skips a refresh.
            // Reconnecting while leaving the battery approaches the hold
            // from above. Don't jump the whole remaining distance to OPEN.
            let from_icon = forward && self.hold_until == 0 && self.position > OPEN;
            let speed = if forward && !from_icon { 1.0 } else { -END / 485.0 };
            let decay = expf(-dt / 18.0);
            let delta = self.velocity - speed;
            self.position = (self.position + speed * dt + delta * 18.0 * (1.0 - decay)).clamp(0.0, END);
            self.velocity = speed + delta * decay;
            self.last = now;
            let reached = if from_icon { self.position <= OPEN } else { self.position >= OPEN };
            if forward && self.hold_until == 0 && (reached || reduce) {
                self.position = OPEN;
                self.velocity = 0.0;
                self.hold_until = now + if lock { 2_500_000_000 } else { 1_450_000_000 };
            } else if reduce || (forward && self.position >= END) || (!forward && self.position <= 0.0) {
                self.cancel();
                return Frame::default();
            }
        }
        let pct = if status & (1 << 17) != 0 { Some(((status >> 18) & 127).min(100) as u8) } else { None };
        Frame::at(self.position, self.connected, pct, studio, lock, forward)
    }
}

/// A critically damped step, normalised to arrive exactly at the next joint.
fn spring(t: f32) -> f32 {
    let x = t.clamp(0.0, 1.0) * 7.0;
    (1.0 - (1.0 + x) * expf(-x)) / (1.0 - 8.0 * expf(-7.0))
}

#[derive(Clone, Copy, Default, PartialEq)]
pub struct Frame {
    pub bounds: Rect,
    alpha: f32,
    text: [u8; 20],
    len: usize,
    label: f32,
    bolt: bool,
    light: bool,
}

impl Frame {
    fn at(pos: f32, state: u8, pct: Option<u8>, studio: bool, lock: bool, forward: bool) -> Self {
        let mut f = Self { light: lock, ..Self::default() };
        let (bx, by, bw, bh) = if lock {
            band::LOCK_BATTERY
        } else {
            band::battery_box_in(pct.unwrap_or(0) as u32, state == CABLE_CHARGING, studio)
        };
        let right_edge = bx + bw;
        // Bend out towards the bezel before rising, clear of the home
        // gesture and the Lock Screen's keypad. Stretch only while moving.
        let (right, cy, w, h) = if pos < ARRIVE {
            let t = pos / ARRIVE;
            let u = t * t * (3.0 - 2.0 * t);
            let reach = spring(t * 2.0);
            let x =
                W as f32 / 2.0 + (W as f32 / 2.0 - 16.0) * reach + (right_edge - 10.0 - (W as f32 - 16.0)) * u * u * u;
            let y = H as f32 - (H as f32 - 112.0) * u;
            let stretch = 4.0 * t * (1.0 - t);
            let w = 20.0 + 82.0 * (1.0 - reach) - 9.0 * stretch;
            f.alpha = 0.26 + 0.45 * u;
            (x + w / 2.0, y, w, 20.0 + 94.0 * stretch * reach)
        } else {
            f.bolt = state == CABLE_CHARGING;
            let name: &[u8] = match state {
                CABLE_CHARGING => b"Charging",
                CABLE_FULL => b"Full",
                _ => b"Not charging",
            };
            f.text[..name.len()].copy_from_slice(name);
            f.len = name.len();
            if let Some(pct) = pct {
                let mut digits = [0; 20];
                let s = super::trusted::dec(u64::from(pct), &mut digits);
                f.text[f.len] = b' ';
                f.text[f.len + 1..f.len + 1 + s.len()].copy_from_slice(s);
                f.len += 1 + s.len();
                f.text[f.len] = b'%';
                f.len += 1;
            }
            let open = spring((pos - ARRIVE) / (OPEN - ARRIVE));
            // Lead with the collapse. By the time the top crosses into the
            // status band, the pill fits the clear lane beside the signals.
            let collapse = spring((pos - OPEN) / 170.0);
            let dock = spring((pos - OPEN - 110.0) / (END - OPEN - 110.0));
            let amount = open * (1.0 - collapse);
            let width = f.width() + 48 + if f.bolt { 26 } else { 0 };
            // On unplug retain the outline, but immediately remove the old
            // charging claim. Only the percentage travels back to the port.
            if !forward {
                f.bolt = false;
                let start = (name.len() + 1).min(f.len);
                f.text.copy_within(start..f.len, 0);
                f.len -= start;
            }
            f.label = ((amount - 0.87) / 0.13).clamp(0.0, 1.0);
            f.alpha = (0.71 + 0.29 * open) * (1.0 - dock * dock);
            (
                right_edge,
                112.0 + (by + bh * 0.5 - 112.0) * dock,
                20.0 * (1.0 - open) + width as f32 * amount + bw * collapse,
                20.0 * (1.0 - open) + 58.0 * amount + bh * collapse,
            )
        };
        let left = (right - w + 0.5) as u32;
        let top = (cy - h * 0.5 + 0.5) as u32;
        f.bounds = Rect::new(left, top, (right + 0.5) as u32, ((cy + h * 0.5 + 0.5) as u32).min(H));
        f
    }

    pub fn near(&self, x: i32, y: i32) -> bool {
        let b = self.bounds;
        x + 54 >= b.x0 as i32 && x - 54 < b.x1 as i32 && y + 54 >= b.y0 as i32 && y - 54 < b.y1 as i32
    }

    fn width(&self) -> u32 {
        #[cfg(any(band_over_app, target_arch = "aarch64", not(target_os = "none")))]
        return super::prompt_type::face(1).width(&self.text[..self.len]).div_ceil(16);
        #[cfg(all(not(band_over_app), not(target_arch = "aarch64"), target_os = "none"))]
        return self.len as u32 * 18;
    }

    pub fn paint(&self, pen: &mut Pen<impl Hardware>) {
        let b = self.bounds;
        let clip = b.intersect(&pen.clip);
        if clip.is_empty() {
            return;
        }
        let (ink, paper) = if self.light { (0xffff_ffff, band::STUDIO_INK) } else { (band::STUDIO_INK, 0xffff_ffff) };
        let (w, h) = (b.x1 - b.x0, b.y1 - b.y0);
        let radius = w.min(h) as f32 / 2.0;
        for y in clip.y0..clip.y1 {
            // Inside the band only the battery itself is ever a destination.
            let left = if y < BAND_H { b.x0.max(band::BATTERY.0) } else { b.x0 };
            if let Some((first, row)) = pen.span(y, left, b.x1) {
                for (i, px) in row.iter_mut().enumerate() {
                    let a = band::round_cover(
                        b.x0 as f32,
                        b.y0 as f32,
                        w as f32,
                        h as f32,
                        radius,
                        radius,
                        (first + i as u32) as f32 + 0.5,
                        y as f32 + 0.5,
                    );
                    *px = band::mix(*px, ink, self.alpha * a);
                }
            }
        }
        if self.label <= 0.0 {
            return;
        }
        let share = (self.label * 256.0) as u32;
        let middle = (b.y0 + b.y1) / 2;
        let x = (b.x0 + b.x1 + if self.bolt { 26 } else { 0 } - self.width()) / 2;
        if self.bolt {
            band::bolt(pen, x - 18, middle, paper, share);
        }
        #[cfg(any(band_over_app, target_arch = "aarch64", not(target_os = "none")))]
        {
            let face = super::prompt_type::face(1);
            face.print(pen, x as i32 * 16, middle - face.line / 2, &self.text[..self.len], paper, share);
        }
        #[cfg(all(not(band_over_app), not(target_arch = "aarch64"), target_os = "none"))]
        pen.text(x, middle - 10, &self.text[..self.len], 3, paper);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn charging_docks_inside_the_battery_lane() {
        for state in [CABLE_CHARGING, CABLE_FULL, crate::protocol::CABLE_IDLE] {
            for ms in OPEN as u32..=END as u32 {
                let f = Frame::at(ms as f32, state, Some(100), true, false, true);
                if f.bounds.y0 < BAND_H {
                    assert!(f.bounds.x0 >= band::BATTERY.0, "clipped beside indicators at {ms} ms");
                }
            }
        }
    }

    #[test]
    fn charging_reverses_in_place_without_replaying_a_level() {
        let mut m = Motion::default();
        let status = (1 << 17) | (53 << 18);
        let at = |ms: u64| ms * 1_000_000;
        let frame = |m: &mut Motion, ms| m.frame(at(ms), status, true, false, false);
        m.update(CABLE_OUT, 0);
        assert!(m.next_ms(0).is_none());
        m.update(CABLE_CHARGING, at(1));
        let opening = frame(&mut m, 500);
        let v = m.velocity;
        m.update(CABLE_OUT, at(500));
        assert_eq!(opening.bounds, frame(&mut m, 500).bounds);
        assert!((v - m.velocity).abs() <= f32::EPSILON);
        frame(&mut m, 554);
        assert!(m.velocity < 0.0);
        m.update(CABLE_CHARGING, at(554));
        frame(&mut m, 900);
        let end = m.hold_until;
        m.update(CABLE_CHARGING, at(1200));
        m.update(CABLE_FULL, at(1300));
        assert_eq!(m.hold_until, end);
        frame(&mut m, 2700);
        assert!(m.next_ms(at(2700)).is_none());
        m.update(CABLE_OUT, at(2800));
        let departing = frame(&mut m, 2900);
        m.update(CABLE_FULL, at(2900));
        assert_eq!(departing.bounds, frame(&mut m, 2900).bounds);
        frame(&mut m, 3180);
        assert_eq!(m.position, OPEN);
    }
}
