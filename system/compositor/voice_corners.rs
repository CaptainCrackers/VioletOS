//! Faceplate's paired voice drawings. Edge uses the solid dots, two rows and
//! three-row ramp from 606bc824. Sample the same short history as Bars, so
//! Display needs neither a second animation loop nor a frame-sized canvas.
use super::super::sinf;
use super::{disc_rows, over, round_box, Hardware, Pen, VoiceRender, INSET, W};

pub const CORNER_ROWS: u32 = 128;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum VoiceStyle {
    #[default]
    Edge,
    Bars,
    Wave,
    Gauge,
    Lamp,
    Glow,
}

impl VoiceStyle {
    pub fn decode(flags: u8) -> Self {
        match (flags >> 3) & 7 {
            1 => Self::Bars,
            2 => Self::Wave,
            3 => Self::Gauge,
            4 => Self::Lamp,
            5 => Self::Glow,
            _ => Self::Edge,
        }
    }
}

fn smooth(t: f32) -> f32 {
    let t = t.clamp(0., 1.);
    t * t * (3. - 2. * t)
}

// Distances along each row in logical pixels. The longer radius follows the
// actual Play glass (see faceplate/edge.rs). Only the painting extends down
// the sides. The system's touch target stays at 72 physical rows.
fn edge(p: &mut Pen<impl Hardware>, v: &VoiceRender, ink: u32, accent: u32) {
    use core::f32::consts::{FRAC_PI_2, FRAC_PI_4, TAU};
    let radius = if cfg!(fogona_board) { 34.0 } else { 24.0 };
    let (pitch, first, gap, rows, min, max) = if v.three {
        (4.6, 3.8, 3.9, 3, 0.46, 1.2)
    } else {
        (5.0, 4.0, 4.6, 2, 0.5, 1.3)
    };
    let arc = radius * FRAC_PI_4;
    // A separate 36-point band cannot paint over the app. Taper the last
    // dot inside it instead of clipping a full-size dot at the boundary.
    let vertical = if cfg!(band_over_app) { 50. } else { arc + 34. - radius };
    for row in 0..rows {
        let d = first + row as f32 * gap;
        let r = radius - d;
        let half = r * FRAC_PI_4;
        let reach = if v.three { [1., 0.68, 0.4][row] } else { 1. };
        let mut n = -((vertical - arc + half) / pitch + 0.5) as i32;
        while n as f32 * pitch <= 104. - arc + half {
            let u = n as f32 * pitch;
            n += 1;
            let (x, y, s) = if u > half {
                (radius + u - half, d, arc + u - half)
            } else if u < -half {
                (d, radius - u - half, -(arc - u - half))
            } else {
                let a = FRAC_PI_4 + u / r;
                (
                    radius - sinf(a + FRAC_PI_2) * r,
                    radius - sinf(a) * r,
                    u / r * radius,
                )
            };
            let y = ((y * 4. + 0.5) as i32) as f32 * 0.5;
            if y + 4. < p.clip.y0 as f32 || y - 4. > p.clip.y1 as f32 {
                continue;
            }
            let a = s.abs();
            let far = a / (if s > 0. { 104. } else { vertical } * reach);
            if far >= 1. {
                continue;
            }
            let x = ((x * 4. + 0.5) as i32) as f32 * 0.5;
            for side in 0..2 {
                let left = side == 0;
                if !left && v.muted {
                    continue;
                }
                let history = if left { &v.out_history } else { &v.in_history };
                // Voice travels from the corner outward at 320 logical pixels/s.
                let delay = ((a / 320. + row as f32 * 0.02) * 30.).min(10.999);
                let i = delay as usize;
                let f = delay - i as f32;
                let level = (history[11 - i] as f32 * (1. - f) + history[10 - i] as f32 * f) / 255.;
                let breath = if v.reduced {
                    0.
                } else {
                    0.045 * sinf(v.clock_s * 1.25 + side as f32 * 1.6)
                };
                let rest = smooth((0.8 + breath - far - row as f32 * 0.03) / 0.3)
                    * [1., 0.84, 0.68][row]
                    * if left { 0.76 } else { 0.68 };
                let signal = if left && v.thinking && !v.reduced {
                    let wave =
                        0.5 + 0.5 * sinf(((a - v.clock_s * 84.) / 44. - row as f32 * 0.12) * TAU);
                    wave * wave * wave
                } else if v.reduced {
                    if (if left { v.out_env } else { v.in_env }) > 0.15 {
                        0.9
                    } else {
                        0.
                    }
                } else {
                    smooth((level * 1.4 - far - row as f32 * 0.04) / 0.2)
                };
                let strength = if left && v.thinking {
                    0.22 + 0.78 * signal
                } else {
                    rest.max(signal)
                };
                let size = (min + (max - min) * strength)
                    * [1., 0.82, 0.67][row]
                    * ((1. - far) * 5.).min(1.);
                if size >= 0.3 {
                    disc_rows(
                        p,
                        if left { x } else { W as f32 - x },
                        y,
                        size * 2.,
                        if left { accent } else { ink },
                        1.,
                        CORNER_ROWS as i32,
                    );
                }
            }
        }
    }
}

fn bars(p: &mut Pen<impl Hardware>, levels: &[u8; 12], mirror: bool, color: u32) {
    for (i, level) in levels.iter().enumerate() {
        let h = (u32::from(*level) * 40 / 255).max(if i == 11 { 6 } else { 0 });
        if h == 0 {
            continue;
        }
        let x = INSET + i as u32 * 10;
        let x = if mirror { W - x - 6 } else { x };
        round_box(p, x as f32, 32. - h as f32 * 0.5, 6., h as f32, 3., color);
    }
}

fn wave(p: &mut Pen<impl Hardware>, mirror: bool, level: f32, t: f32, color: u32) {
    // Three traveling curves under a bell. Composite each stroke directly
    // against the current row, including transparent hardware overlays.
    for x in 0..144 {
        let u = x as f32 / 36. - 2.;
        let f = 4. / (4. + u * u * u * u);
        let swing = 17.2 * level * f * f * f * f;
        let px = (INSET + x) as i32;
        let px = if mirror { W as i32 - 1 - px } else { px };
        for (k, shift, opacity) in [(0.34, 0., 0.2), (-0.6, 0.5, 0.45), (1., 1., 1.)] {
            let mid = 32. - swing * k * sinf(4.4 * u - t * 8. - shift);
            for y in (mid as i32 - 2).max(p.clip.y0 as i32)..(mid as i32 + 3).min(p.clip.y1 as i32)
            {
                let a = (2. - (y as f32 + 0.5 - mid).abs()).clamp(0., 1.);
                over(p, px, y, color, opacity * a);
            }
        }
    }
}

// A capsule in a U-shaped cradle. Leave a gap on either side of the
// diagonal so the slash stays visible on both light and dark surfaces.
fn microphone_off(p: &mut Pen<impl Hardware>, ink: u32) {
    use super::super::sqrtf;
    let x0 = W as i32 - 76;
    for y in 11.max(p.clip.y0)..54.min(p.clip.y1) {
        let dy = y as f32 + 0.5 - 32.;
        for x in -20..20 {
            let dx = x as f32 + 0.5;
            let cap = (dy + 5.).abs() - 6.;
            let capsule = 7.5 - sqrtf(dx * dx + cap.max(0.) * cap.max(0.));
            let radius = sqrtf(dx * dx + dy.max(0.) * dy.max(0.));
            let cradle = (2.25 - (radius - 12.).abs()).min(dy + 4.);
            let stem = (2.5 - dx.abs()).min(dy - 12.).min(21. - dy);
            let line = (dx - dy).abs() * core::f32::consts::FRAC_1_SQRT_2;
            let slash = (2.5 - line).min(33. - (dx + dy).abs());
            let glyph = capsule.max(cradle).max(stem).min(line - 4.5);
            over(p, x0 + x, y as i32, ink, slash.max(glyph).clamp(0., 1.));
        }
    }
}

pub(super) fn paint(p: &mut Pen<impl Hardware>, v: &VoiceRender, ink: u32, left_ink: u32, accent: u32) {
    if v.muted {
        microphone_off(p, ink);
    }
    if v.connecting {
        // A pending connection carries no microphone or playback levels.
        for i in 0..3 {
            let r = if v.reduced {
                4.
            } else {
                4. + 1.5 * sinf(v.clock_s * 6. - i as f32)
            };
            disc_rows(p, 56. + i as f32 * 16., 32., r, left_ink, 1., 72);
        }
        return;
    }
    if v.style == VoiceStyle::Glow {
        return super::super::draw_voice_band(p, v);
    }
    if v.style == VoiceStyle::Edge {
        return edge(p, v, ink, accent);
    }
    if p.clip.y0 >= 56 {
        return;
    }
    for right in [false, true] {
        if right && v.muted {
            continue;
        }
        let color = if right { ink } else { accent };
        let x = if right {
            W as f32 - INSET as f32 - 116.
        } else {
            INSET as f32
        };
        let level = if right { v.in_env } else { v.out_env };
        let thinking = !right && v.thinking;
        let t = if v.reduced { 0. } else { v.clock_s };
        let level = if thinking {
            0.42 + 0.22 * sinf(t * 5.)
        } else if v.reduced {
            if level > 0.15 {
                0.7
            } else {
                0.
            }
        } else {
            level
        };
        match v.style {
            VoiceStyle::Bars => {
                if thinking || v.reduced {
                    let mut h = [0; 12];
                    for (i, a) in h.iter_mut().enumerate() {
                        let dx = i as f32 - 5.5 - 5.5 * sinf(t * 4.);
                        *a = (level * 255. / (1. + dx * dx * 0.4)) as u8;
                    }
                    bars(p, &h, right, color);
                } else {
                    bars(
                        p,
                        if right { &v.in_history } else { &v.out_history },
                        right,
                        color,
                    );
                }
            }
            VoiceStyle::Wave => wave(p, right, level, t, color),
            VoiceStyle::Gauge => {
                let w = 10. + 106. * level;
                for y in 26..38 {
                    if y >= p.clip.y0 && y < p.clip.y1 {
                        for dx in 0..116 {
                            over(p, x as i32 + dx, y as i32, color, 0.22);
                        }
                    }
                }
                round_box(
                    p,
                    if right { x + 116. - w } else { x },
                    26.,
                    w,
                    12.,
                    6.,
                    color,
                );
            }
            VoiceStyle::Lamp => disc_rows(p, x + 58., 32., 5. + 12. * level, color, 1., 72),
            VoiceStyle::Edge | VoiceStyle::Glow => {}
        }
    }
}
