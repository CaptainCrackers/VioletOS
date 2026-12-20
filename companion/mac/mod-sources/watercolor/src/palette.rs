use crate::paint::{Painting, INKS, RAINBOW, SHEET};
use std::f32::consts::{FRAC_PI_2, TAU};
use violet::{canvas::mix, Canvas, Rect};
const INK: u32 = 0xff48443d;
const Y: i32 = 1499;
const BAR: Rect = Rect::new(29, Y - 53, 691, Y + 53);
const TOOLS: Rect = Rect::new(231, Y - 164, 691, Y - 70);
const MAGNET: i32 = 10;
pub const OVERLAY: Rect = Rect::new(0, Y - 188, 720, 1600);

pub fn down(p: &mut Painting, open: &mut bool, x: i32, y: i32) {
    p.lift();
    let expanded = *open;
    *open = false;
    if BAR.inset(-MAGNET).contains(x, y) {
        match ((x - 36) / 72).clamp(0, 8) {
            0 => p.undo(),
            8 => *open = !expanded,
            index => {
                p.ink = index as usize - 1;
                p.smudge = false;
            }
        }
    } else if expanded && TOOLS.inset(-8).contains(x, y) {
        match ((x - 246) / 86).clamp(0, 4) {
            3 => p.smudge = !p.smudge,
            4 => p.blank(),
            i => {
                p.size = i as usize;
                p.smudge = false;
            }
        }
    } else {
        if SHEET.contains(x, y) && y < 1560 {
            p.down(x, y);
        }
        if expanded {
            p.dirty = p.dirty.union(OVERLAY);
        }
        return;
    }
    p.dirty = p.dirty.union(OVERLAY);
    violet::haptic("tick");
}

fn tray(c: &mut Canvas, r: Rect) {
    let radius = r.height() as f32 / 2.;
    for (grow, dy, alpha) in [
        (19, 12, 0.013),
        (12, 10, 0.023),
        (6, 7, 0.035),
        (2, 4, 0.085),
        (2, 0, 0.105),
    ] {
        c.round_rect_alpha(
            r.inset(-grow).offset(0, dy),
            radius + grow as f32,
            0xff6c4924,
            alpha,
        );
    }
    c.round_rect(r, radius, 0xfffffdf8);
    for y in r.y0 + 2..r.y1 {
        let h = (y - r.y0) as f32 - radius;
        let end = radius - (radius * radius - h * h).max(0.).sqrt();
        for x in r.x0 + end.ceil() as i32..r.x1 - end.ceil() as i32 {
            let weight = (h / radius + 1.) * 0.44 + 0.12 * (x - r.x0) as f32 / r.width() as f32;
            c.px[y as usize * 720 + x as usize] = mix(0xfffffcf6, 0xfff4efe6, weight * weight);
        }
    }
}
fn swatch(c: &mut Canvas, x: i32, i: usize, selected: bool) {
    const WHEEL: [u32; 8] = [
        0xffec5753, 0xffefb343, 0xffbccc62, 0xff43b998, 0xff518cd4, 0xff8a63be, 0xffda6199,
        0xffec5753,
    ];
    if selected {
        c.ring(x as f32, Y as f32, 33.6, 2.5, INK);
    }
    c.circle(x as f32, (Y + 1) as f32, 26.5, 0xffffffff);
    let mut seed = x as u32;
    for v in -26..=26 {
        for u in -26..=26 {
            let (dx, dy) = (u as f32, v as f32);
            let d = (dx * dx + dy * dy).sqrt();
            if d >= 26.4 {
                continue;
            }
            let base = if i == RAINBOW {
                let f = ((dy.atan2(dx) + FRAC_PI_2) / TAU).rem_euclid(1.) * 7.;
                let k = (f as usize).min(6);
                mix(WHEEL[k], WHEEL[k + 1], f - k as f32)
            } else {
                INKS[i]
            };
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            let grain = (seed as f32 / 4294967296. - 0.5) * 0.24;
            let light = 0.16 * (1. - ((dx + 9.).powi(2) + (dy + 15.).powi(2)) / 750.).max(0.);
            let shade = ((d - 19.) / 7.).max(0.).powi(2) * (0.14 - dy * 0.004);
            let a = grain + light - shade;
            let color = mix(base, if a > 0. { 0xffffffff } else { 0xff180d09 }, a.abs());
            c.blend(x + u, Y + v, color, (26.4 - d).min(1.));
        }
    }
}
fn path(c: &mut Canvas, x: i32, y: i32, points: &[(i32, i32)], color: u32) {
    for pair in points.windows(2) {
        let [(a, b), (d, e)] = [pair[0], pair[1]];
        c.line(
            (x + a) as f32,
            (y + b) as f32,
            (x + d) as f32,
            (y + e) as f32,
            2.55,
            color,
        );
    }
}
pub fn draw(c: &mut Canvas, p: &Painting, open: bool) {
    tray(c, BAR);
    let arrow = if p.has_undo() { INK } else { 0xffc8c5bf };
    path(c, 72, Y, &[(-6, -11), (-15, -2), (-6, 7)], arrow);
    path(
        c,
        72,
        Y,
        &[
            (-15, -2),
            (6, -2),
            (10, -1),
            (13, 2),
            (14, 6),
            (13, 10),
            (10, 13),
            (6, 14),
            (-3, 14),
        ],
        arrow,
    );
    for i in 0..=RAINBOW {
        swatch(c, 144 + 72 * i as i32, i, p.ink == i && !p.smudge);
    }
    path(
        c,
        648,
        Y,
        &[
            (-16, 4),
            (-8, -4),
            (4, 8),
            (-4, 16),
            (-10, 10),
            (-7, 5),
            (-12, 8),
            (-16, 4),
        ],
        INK,
    );
    path(
        c,
        648,
        Y,
        &[
            (-9, -3),
            (-5, -9),
            (-1, -9),
            (2, -6),
            (9, -15),
            (13, -16),
            (16, -13),
            (15, -9),
            (6, -2),
            (9, 1),
            (9, 5),
            (3, 9),
        ],
        INK,
    );
    if p.smudge {
        c.circle(648., (Y + 32) as f32, 3.2, INK);
    }
    if open {
        tray(c, TOOLS);
        let y = Y - 117;
        for (i, r) in [5.4, 10.8, 19.3].iter().enumerate() {
            c.circle((289 + i * 86) as f32, y as f32, *r, INK);
        }
        path(
            c,
            547,
            y,
            &[
                (0, -16),
                (5, -8),
                (11, 0),
                (12, 5),
                (10, 10),
                (6, 14),
                (0, 16),
                (-6, 14),
                (-10, 10),
                (-12, 5),
                (-11, 0),
                (-5, -8),
                (0, -16),
            ],
            INK,
        );
        path(
            c,
            633,
            y,
            &[
                (-9, -15),
                (3, -15),
                (12, -6),
                (12, 12),
                (9, 15),
                (-9, 15),
                (-12, 12),
                (-12, -12),
                (-9, -15),
            ],
            INK,
        );
        path(c, 633, y, &[(3, -15), (3, -6), (12, -6)], INK);
        let selected = if p.smudge { 3 } else { p.size };
        c.circle((289 + 86 * selected) as f32, (y + 33) as f32, 3.2, INK);
    }
    c.round_rect(Rect::new(312, 1584, 408, 1589), 2.5, 0xffb5b1a9);
}
