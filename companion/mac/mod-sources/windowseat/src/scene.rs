use crate::game::*;
use std::collections::HashMap;
use std::f32::consts::{PI, TAU};
use violet::{mix, rgb, Canvas, Rect};

// Expand the indexed art once. Runs of opaque pixels can be drawn straight
// into the mapped screen with one palette lookup per visible pixel.
struct Span {
    left: i32,
    start: usize,
    end: usize,
}
struct Sprite {
    w: i32,
    rows: Vec<Vec<Span>>,
    pixels: Vec<u8>,
    day: [u32; 256],
    sunset: [u32; 256],
    night: [u32; 256],
    colors: [u32; 256],
}
// Grade the small palette, so the time of day can change continuously
// without an extra pass over the framebuffer.
fn grade(name: &str, color: u32) -> (u32, u32) {
    let r = (color >> 16 & 255) as f32;
    let g = (color >> 8 & 255) as f32;
    let b = (color & 255) as f32;
    let l = r * 0.28 + g * 0.56 + b * 0.16;
    let tone = |x: f32, y: f32, z: f32| rgb(x as u8, y as u8, z as u8);
    if name == "sky" {
        let heat = ((r - 46.) / 147.).clamp(0., 1.);
        let sunset = mix(
            tone(r * 1.2 + 30., g * 0.52, b * 0.82),
            tone(r * 0.31 + 201., g * 0.85 - 23., b * 0.43 + 11.),
            heat,
        );
        let night = tone(l * 0.43 - 32., l * 0.62 - 40., l * 0.68 - 5.);

        return (sunset, night);
    }
    if name.starts_with("cloud") {
        return (
            tone(l * 1.2 - 39., l * 1.55 - 186., l - 106.),
            tone(l * 0.54 - 49., l * 0.52 - 35., l * 0.54 - 3.),
        );
    }
    let dusk = tone(0.86 * r + 0.38 * l, 0.72 * g + 0.05 * l, 0.61 * b + 37.);
    let dark = tone(
        0.25 * r + 0.10 * l + 5.,
        0.33 * g + 0.1 * l + 8.,
        0.47 * b + 0.11 * l + 23.,
    );
    if name == "train" {
        // Light inside the carriage stays warm after sunset.
        let lamp = ((r - b - 74.) / 40.).clamp(0., 1.) * ((g - 136.) / 47.).clamp(0., 1.);
        return (mix(dusk, color, lamp), mix(dark, color, lamp));
    }
    if name.starts_with("house") {
        let glow = ((b - r - 26.) / 21.).clamp(0., 1.) * ((g - r - 9.) / 17.).clamp(0., 1.);
        return (
            mix(dusk, rgb(244, 169, 98), glow * 0.6),
            mix(
                dark,
                tone(218. + l * 0.22, 117. + l * 0.48, 50. + l * 0.36),
                glow,
            ),
        );
    }
    if name == "coast" {
        let glow = ((r - g - 12.) / 20.).clamp(0., 1.)
            * ((r - b - 44.) / 28.).clamp(0., 1.)
            * ((r - 170.) / 65.).clamp(0., 1.);
        return (dusk, mix(dark, rgb(255, 212, 136), glow));
    }
    (dusk, dark)
}
impl Sprite {
    fn light(&mut self, phase: f32) {
        let (a, b, f) = if phase <= 1. {
            (&self.day, &self.sunset, phase)
        } else {
            (&self.sunset, &self.night, phase - 1.)
        };
        for i in 1..256 {
            self.colors[i] = mix(a[i], b[i], f);
        }
    }
    fn draw(&self, c: &mut Canvas, x: f32, y: f32) {
        let x = (x * 2.).round() as i32;
        let y = (y * 2.).round() as i32;
        if x >= 720 || x + self.w <= 0 {
            return;
        }
        for (j, spans) in self.rows.iter().enumerate().skip((-y).max(0) as usize) {
            let row = y + j as i32;
            if row >= 1600 {
                break;
            }
            for s in spans {
                let left = s.left + x;
                let first = s.start + (-left).max(0) as usize;
                let last = s
                    .end
                    .saturating_sub((left + (s.end - s.start) as i32 - 720).max(0) as usize);
                if last > first {
                    let off = (row * 720 + left.max(0)) as usize;
                    for (dst, &index) in c.px[off..off + (last - first)]
                        .iter_mut()
                        .zip(&self.pixels[first..last])
                    {
                        *dst = self.colors[index as usize];
                    }
                }
            }
        }
    }
}
pub struct Art(HashMap<&'static str, Sprite>);
impl Art {
    pub fn load() -> Self {
        let mut data = &include_bytes!("scenery.bin")[..];
        let mut atlas = HashMap::new();
        let short = |s: &[u8]| u16::from_le_bytes([s[0], s[1]]) as usize;
        while !data.is_empty() {
            let name = std::str::from_utf8(&data[..16])
                .unwrap()
                .trim_end_matches('\0');
            let w = short(&data[16..]);
            let h = short(&data[18..]);
            let mut palette = [0; 256];
            for (i, b) in data[20..785].chunks_exact(3).enumerate() {
                palette[i + 1] = rgb(b[0], b[1], b[2]);
            }
            data = &data[785..];
            let mut rows = Vec::with_capacity(h);
            let mut pixels = Vec::new();
            for _ in 0..h {
                let left = short(data);
                let len = short(&data[2..]) - left;
                let row = &data[4..4 + len];
                data = &data[4 + len..];
                let mut spans = vec![];
                let mut i = 0;
                while i < len {
                    if row[i] == 0 {
                        i += 1;
                        continue;
                    }
                    let start = pixels.len();
                    let x = left + i;
                    while i < len && row[i] != 0 {
                        pixels.push(row[i]);
                        i += 1;
                    }
                    spans.push(Span {
                        left: x as i32,
                        start,
                        end: pixels.len(),
                    });
                }
                rows.push(spans);
            }
            let mut sunset = palette;
            let mut night = palette;
            for i in 1..256 {
                (sunset[i], night[i]) = grade(name, palette[i]);
            }
            atlas.insert(
                name,
                Sprite {
                    w: w as i32,
                    rows,
                    pixels,
                    day: palette,
                    sunset,
                    night,
                    colors: palette,
                },
            );
        }
        Self(atlas)
    }
    fn obstacle(&self, c: &mut Canvas, p: Ledge, g: &Game) {
        let t = if g.mode == Mode::Finished {
            g.fall
        } else {
            g.clock
        };
        let (u, _) = p.obstacle(g.pos, t);
        let y = p.top;
        let art = &self.0;
        match p.hazard {
            Hazard::Clear => {}
            Hazard::Barricade => art["barrier"].draw(c, u - 22., y - 40.),
            Hazard::Tyre => {
                let hub = (u, y - 15.);
                for (r, col) in [
                    (16., 0xff202638),
                    (12., 0xffec502c),
                    (9., 0xff263748),
                    (5., 0xffffd584),
                ] {
                    disk(c, hub, r, col);
                }
                for i in 0..6 {
                    let a = i as f32 * TAU / 6. - t * 5.;
                    let spoke = |d: f32| (u + a.cos() * d, hub.1 + a.sin() * d);
                    line(c, spoke(11.), spoke(14.), 2., 0xffffce73);
                }
            }
            Hazard::LowSign => {
                let pole = u + 59.;
                line(c, (pole, y - 147.), (pole, y - 2.), 6., 0xff394959);
                line(
                    c,
                    (pole - 1., y - 147.),
                    (pole - 1., y - 2.),
                    2.,
                    0xffbdab89,
                );
                line(c, (pole, y - 131.), (u - 33., y - 131.), 5., 0xff354558);
                for a in [-27., 27.] {
                    line(c, (u + a, y - 130.), (u + a, y - 108.), 2., 0xff374450);
                }
                art["clearance"].draw(c, u - 41., y - 114.);
            }
            Hazard::Hoist => {
                let mid = p.screen_x(g.pos) + p.width * 0.5;
                let mast = mid - 114.;
                let steel = 0xff865232;
                let paint = 0xffe49b3e;
                truss(c, mast, y - 238., y, steel, paint);
                for h in [y - 208., y - 192.] {
                    line(c, (mast - 51., h), (mid + 88., h), 4., paint);
                }
                for j in 0..15 {
                    let a = mast - 50. + 16. * j as f32;
                    line(c, (a, y - 208.), (a + 16., y - 192.), 2.4, paint);
                }
                line(c, (mast - 48., y - 211.), (mast + 8., y - 238.), 1.6, steel);
                line(c, (mast + 8., y - 238.), (mid + 85., y - 211.), 1.6, steel);
                dot_light(c, (mast + 8., y - 241.), t);
                c.round_rect(bounds(mast - 51., y - 191., 30., 23.), 3., 0xff495463);
                let sway = 5. * (t * 2.6).sin().powi(2);
                for a in [-19., 19.] {
                    line(
                        c,
                        (mid + a, y - 191.),
                        (u + a, y - 110. - sway),
                        2.,
                        0xff26394a,
                    );
                }
                art["hoist"].draw(c, u - 30., y - 114. - sway);
            }
            Hazard::Tunnel => {
                // Side view of a cut through the rock above the train.
                c.round_rect(bounds(u - 64., y - 177., 128., 105.), 24., 0xff3c3f50);
                for j in 0..5 {
                    for k in 0..4 {
                        let x = u - 62. + k as f32 * 31.;
                        c.round_rect(
                            bounds(x, y - 165. + 10. * j as f32, 30., 9.),
                            2.,
                            if (k + j) % 3 == 1 {
                                0xff736065
                            } else {
                                0xff645a61
                            },
                        );
                    }
                }
                c.round_rect_alpha(bounds(u - 64., y - 71., 128., 71.), 0., 0xff101a2c, 0.6);
                for a in [-52., 52.] {
                    line(c, (u + a, y - 92.), (u + a, y), 11., 0xff263143);
                    dot_light(c, (u + a, y - 61.), t);
                }
                for a in [-29., 0., 29.] {
                    line(
                        c,
                        (u + a - 5., y - 64.),
                        (u + a + 5., y - 64.),
                        3.,
                        0xffffd48a,
                    );
                }
                art["tunnel"].draw(c, u - 65., y - 114.);
            }
        }
    }
    fn tile(&self, c: &mut Canvas, name: &str, offset: f32, y: f32) {
        let s = &self.0[name];
        let w = s.w as f32 * 0.5;
        let mut x = -offset.rem_euclid(w);
        while x < 360. {
            s.draw(c, x, y);
            x += w;
        }
    }
    fn number(&self, c: &mut Canvas, n: u32, y: f32, suffix: usize) {
        let text = n.to_string();
        let mut x = 180. - (text.len() as f32 + 1.) * 12. - 5.;
        for b in text.bytes() {
            self.0[format!("num{}", b - 48).as_str()].draw(c, x, y);
            x += 24.;
        }
        self.0[format!("num{suffix}").as_str()].draw(c, x + 1., y);
    }
    pub fn draw(&mut self, c: &mut Canvas, g: &Game) {
        let distance = (g.pos - X) / 26.;
        let sun = (distance % 540. - 270.).abs();
        let phase = if sun > 125. {
            ((201. - sun) / 61.).clamp(0., 1.)
        } else {
            1. + ((125. - sun) / 72.).clamp(0., 1.)
        };
        let level = stage(g.metres());
        let storm = level == 4 || level == 5 && distance % 240. > 183.;
        let night =
            ((distance - 478.) / 22.).clamp(0., 1.) * ((772. - distance) / 22.).clamp(0., 1.);
        let overcast =
            ((distance - 750.) / 22.).clamp(0., 1.) * ((1000. - distance) / 22.).clamp(0., 1.);
        let phase = phase * (1. - night - overcast)
            + 1.92 * night
            + overcast * (1.55 + 0.16 * (g.clock * 0.72).cos());
        for (&name, s) in self.0.iter_mut() {
            if matches!(
                name,
                "sky"
                    | "road"
                    | "wall"
                    | "sign"
                    | "van"
                    | "coast"
                    | "alps"
                    | "girder"
                    | "scaffold"
                    | "truck"
                    | "train"
                    | "bus"
            ) || name.starts_with("cloud")
                || name.starts_with("house")
            {
                s.light(phase);
            }
        }
        let art = &self.0;
        let travel = g.pos - X;
        let t = g.clock;
        art["sky"].draw(c, 0., 0.);
        if phase > 1. {
            for j in 0..76 {
                let x = ((j * j * 41 + j * 173 + 43) % 367) as f32;
                let y = (45 + (j * j * 127 + j * 3471) % 295) as f32;
                let r = (0.86 + 0.4 * (j as f32 * 1.4 + t * 2.1).sin()) * (phase - 1.);
                disk(c, (x, y), r, 0xffffefcd);
            }
        }
        disk(
            c,
            (255., 366. - phase * 7.),
            24.,
            mix(0xfffffbd3, 0xfffff3c7, phase * 0.5),
        );
        for (k, x, y, rate) in [
            (4, 300., 269., 0.04),
            (0, -98., 315., 0.04),
            (1, 177., 327., 0.034),
            (3, 370., 147., 0.052),
            (2, 153., 238., 0.064),
            (0, 528., 178., 0.07),
            (1, 14., 61., 0.07),
            (3, 233., 77., 0.081),
        ] {
            let x = (x - travel * rate - t * rate * 42. + 320.).rem_euclid(865.) - 320.;
            art[["cloud0", "cloud1", "cloud2", "cloud3", "cloud4"][k]].draw(c, x, y);
        }
        if storm {
            lightning(c, t);
        }
        if level == 5 {
            // Let the peaks emerge from the lake at the start of the pass.
            let blend = ((distance - 1000.) / 12.).clamp(0., 1.);
            if blend < 1. {
                self.tile(c, "coast", travel * 0.14, 336.);
            }
            self.tile(c, "alps", travel * 0.14, 266. + 357. * (1. - blend).powi(2));
        } else {
            self.tile(c, "coast", travel * 0.14, 336.);
        }
        for j in 0..5 {
            let p = j as f32;
            let x = (156. + p * 18. - travel * 0.22 - t * 7.).rem_euclid(526.) - 30.;
            let y = 352. - 14. * (p * 1.8).sin() + 3. * (t + p).sin();
            let wing = 2. * (t * 4. + p * 1.45).sin() - 1.;
            for a in [-1., 1.] {
                line(c, (x, y), (x + 2.5 * a, y - 1.8), 1.2, 0xff466877);
                line(
                    c,
                    (x + 2.5 * a, y - 1.8),
                    (x + 5. * a, y + wing),
                    0.9,
                    0xff466877,
                );
            }
        }
        self.tile(c, "road", travel * 0.62, 570.);
        for &p in &g.road {
            let x = p.screen_x(g.pos);
            if x > 430. || x + p.width < -65. {
                continue;
            }
            match p.kind {
                Surface::House(n) => art
                    [["house0", "house1", "house2", "house3", "house4"][n as usize]]
                    .draw(c, x - 9., p.top),
                Surface::Van => art["van"].draw(c, x - 9., p.top),
                Surface::Sign => art["sign"].draw(c, x, p.top),
                Surface::Wall => art["wall"].draw(c, x, p.top),
                Surface::Bus => art["bus"].draw(c, x - 6., p.top),
                Surface::Truck => art["truck"].draw(c, x - 6., p.top),
                Surface::Train => {
                    let y = p.top + 120.;
                    line(c, (x - 39., y), (x + p.width + 39., y), 6., 0xff364459);
                    for j in -1..18 {
                        let u = x + 28. * j as f32;
                        line(c, (u, y + 5.), (u + 10., y + 5.), 4., 0xff835743);
                    }
                    art["train"].draw(c, x - 8., p.top);
                }
                Surface::Scaffold | Surface::Girder => {
                    for u in [x + 22., x + p.width - 38.] {
                        truss(c, u, p.top + 18., 690., 0xff784637, 0xffbd724c);
                    }
                    art[if p.kind == Surface::Girder {
                        "girder"
                    } else {
                        "scaffold"
                    }]
                    .draw(c, x, p.top);
                }
                Surface::Crumble => {
                    let age = p.age(t);
                    if p.broken(t) {
                        let f = age - BREAK_TIME;
                        for j in 0..6 {
                            let a = j as f32;
                            let u = x + a * 23. + (a - 2.5) * f * 22.;
                            let y = p.top + (430. + a * 53.) * f * f;
                            line(
                                c,
                                (u, y),
                                (u + 20., y + f * 32. * (a * 5.).cos()),
                                10.,
                                0xffb77144,
                            );
                        }
                    } else {
                        let shake = (age * 77.).sin() * age * 4.;
                        art["planks"].draw(c, x + shake, p.top);
                        if age > 0. {
                            line(
                                c,
                                (x, p.top + 1.),
                                (x + p.width * (age / BREAK_TIME), p.top + 1.),
                                3.,
                                0xffec482a,
                            );
                            for j in 0..12 {
                                let f = (age * 2.3 + j as f32 * 0.35) % 1.;
                                disk(
                                    c,
                                    (x + 4. + j as f32 * 11., p.top + 18. + f * f * 93.),
                                    2. - f,
                                    0xffffc672,
                                );
                            }
                        }
                    }
                }
                Surface::Wire => {
                    for u in [x, x + p.width] {
                        line(c, (u, p.top), (u, 649.), 6., 0xff804535);
                        line(c, (u + 2., p.top), (u + 2., 649.), 1.6, 0xffda925d);
                        line(
                            c,
                            (u - 13., p.top + 7.),
                            (u + 13., p.top + 7.),
                            4.,
                            0xff703e33,
                        );
                        for a in [-10., 10.] {
                            line(c, (u + a, p.top + 1.), (u + a, p.top + 5.), 4., 0xff37596a);
                        }
                    }
                    for i in 0..32 {
                        let pt = |j: i32| {
                            let d = p.width * j as f32 / 32.;
                            (x + d, p.height(p.left + d))
                        };
                        let (a, b) = (pt(i), pt(i + 1));
                        line(c, (a.0, a.1 + 9.), (b.0, b.1 + 9.), 1., 0xff5e6360);
                        line(c, a, b, 2.4, 0xff243743);
                    }
                }
            }
            // The leading edge of each landing stays legible against the hills.
            if phase > 0.9 && !matches!(p.kind, Surface::Wire | Surface::Crumble) {
                line(
                    c,
                    (x, p.top + 1.),
                    (x + p.width, p.top + 1.),
                    1.6,
                    0xffffcc8e,
                );
            }
            self.obstacle(c, p, g);
        }
        if storm {
            rain(c, t);
        }
        if g.mode != Mode::Finished || g.crash != Hazard::Clear {
            runner(c, g, phase);
            if g.mode == Mode::Finished {
                for j in 0..9 {
                    let theta = j as f32 * TAU / 9.;
                    let ray = |r: f32| (X + r * theta.cos(), g.feet - 23. + r * theta.sin());
                    line(c, ray(26.), ray(36.), 2.5, 0xffffc452);
                }
            }
        }
        art["door"].draw(c, 0., 0.);
        let label = |c: &mut Canvas, key: &str, y: f32| art[key].draw(c, 89., y);
        match g.mode {
            Mode::Ready => {
                art["logo"].draw(c, 18., 110.);
                label(c, "start", 724. + 1.8 * (t * 3.).sin());
            }
            Mode::Running | Mode::Paused => {
                self.number(c, g.metres(), 69., 10);
                let sign = ["level0", "level1", "level2", "level3", "level4", "level5"][level];
                if g.mode == Mode::Running {
                    // Put warnings on the door, clear of the landing zone.
                    let mut text = sign;
                    if let Some(i) = g.ground {
                        let p = g.road[i];
                        let (u, r) = p.obstacle(g.pos, t);
                        if p.kind == Surface::Crumble {
                            text = "break";
                        } else if p.hazard != Hazard::Clear && u + r > X && u < X + 185. {
                            if p.hazard.overhead() {
                                text = "low";
                            } else if (u - X) / p.rate() < g.speed * 0.59 {
                                text = "jump";
                            }
                        }
                    }
                    art[text].draw(c, 56., 725.);
                    if level < 5 {
                        let progress = (distance - STAGES[level] as f32)
                            / (STAGES[level + 1] - STAGES[level]) as f32;
                        line(c, (105., 760.), (255., 760.), 2., 0xff535b62);
                        line(
                            c,
                            (105., 760.),
                            (105. + 150. * progress, 760.),
                            2.,
                            0xffedac70,
                        );
                        disk(c, (105. + 150. * progress, 760.), 2.8, 0xffffebc8);
                    }
                }
                if g.mode == Mode::Paused {
                    label(c, "resume", 724.);
                } else if distance - (STAGES[level] as f32) < 11. {
                    c.round_rect_alpha(Rect::new(125, 263, 595, 327), 32., 0xff193448, 0.70);
                    art[sign].draw(c, 56., 133.);
                } else if g.chain > 0 && g.last_land < 0.65 {
                    label(c, "perfect", 131. - 12. * g.last_land);
                    if g.chain > 1 {
                        self.number(c, g.chain, 152. - 12. * g.last_land, 11);
                    }
                }
            }
            Mode::Finished => {
                self.number(c, g.metres(), 92., 10);
                if g.record {
                    label(c, "record", 155.)
                } else {
                    label(c, "best", 155.);
                    self.number(c, g.best, 179., 10);
                }
                if g.crash != Hazard::Clear {
                    c.round_rect_alpha(Rect::new(197, 512, 523, 576), 32., 0xff193448, 0.76);
                    art[if g.crash.overhead() { "low" } else { "jump" }].draw(c, 56., 258.);
                }
                label(c, "retry", 724. + 1.8 * (t * 3.).sin());
            }
        }
        c.round_rect(Rect::new(312, 1585, 408, 1590), 2.5, rgb(163, 164, 155));
    }
}
type Pt = (f32, f32);
fn line(c: &mut Canvas, a: Pt, b: Pt, w: f32, col: u32) {
    c.line(a.0 * 2., a.1 * 2., b.0 * 2., b.1 * 2., w * 2., col)
}
fn disk(c: &mut Canvas, a: Pt, r: f32, col: u32) {
    c.circle(a.0 * 2., a.1 * 2., r * 2., col)
}
const DARK: u32 = 0xff141a28;
const FAR: u32 = 0xff303345;
const RED: u32 = 0xffe43a25;

fn runner(c: &mut Canvas, g: &Game, phase_light: f32) {
    let t = if g.mode == Mode::Finished {
        g.fall
    } else {
        g.clock
    };
    let waiting = g.mode == Mode::Ready;
    let flying = g.ground.is_none();
    let jumping = flying && g.last_jump < g.flight + 0.055;
    let phase = (g.pos - X) * TAU / 77.;
    let u = if jumping {
        (g.air / g.flight).clamp(0., 1.)
    } else {
        0.
    };
    let rot = ((u - 0.09) / 0.77).clamp(0., 1.);
    let rot = TAU * g.flip as f32 * (rot * rot * (3. - 2. * rot));
    let tuck = if jumping && g.flip != 0 {
        (PI * u).sin().powi(2)
    } else {
        0.
    };
    let land = (1. - g.last_land / 0.15).max(0.);
    let stride = if waiting { 0.55 } else { phase.sin() };
    let lift = if flying {
        24.
    } else if waiting {
        22. + (t * 3.).sin()
    } else {
        23. - stride.abs() * 3.3 - 6. * land
    };
    let center = (X, g.feet - lift - 5.);
    let (sn, cs) = rot.sin_cos();
    let point = |x: f32, y: f32| (center.0 + cs * x - sn * y, center.1 + sn * x + cs * y);
    let hip = point(0., 5.);
    let lean = if waiting {
        6.
    } else if flying {
        3. + 4. * tuck
    } else {
        6. + land * 5.
    };
    let shoulder = point(lean, -13. + tuck * 5. + land * 3.);
    let head = point(lean + 2.5, -21. + tuck * 4. + land * 3.);
    if !flying {
        c.round_rect_alpha(
            Rect::new(151, (2. * g.feet) as i32 - 1, 231, (2. * g.feet) as i32 + 6),
            3.,
            DARK,
            0.38,
        );
    }
    if phase_light > 1. {
        // A rim of backlight helps the runner stay visible in the tunnel.
        let light = mix(DARK, 0xffffc997, (phase_light - 1.).min(1.));
        disk(c, (head.0 + 0.65, head.1 - 0.5), 6.8, light);
        line(
            c,
            (hip.0 + 1., hip.1),
            (shoulder.0 + 1., shoulder.1),
            6.2,
            light,
        );
    }
    for side in [-1., 1.] {
        let color = if side < 0. { FAR } else { DARK };
        let s = side * stride;
        let (knee, foot, elbow, hand) = if flying {
            let split = if side > 0. { 1. } else { -1. };
            let a = if side > 0. {
                (14., 1., 10., 15., -8., -6., -17., -12.)
            } else {
                (-7., 17., -21., 15., 15., -9., 24., -16.)
            };
            let k = |from: f32, to: f32| from + (to - from) * tuck;
            (
                point(k(a.0, 12. + split * 2.), k(a.1, 4. - split * 5.)),
                point(k(a.2, 1. + split * 2.), k(a.3, 13. - split * 3.)),
                point(k(a.4, 21.), k(a.5, -8. + split * 2.)),
                point(k(a.6, 17.), k(a.7, 2. + split * 2.)),
            )
        } else {
            // Two-segment inverse kinematics. The supporting foot plants while the
            // trailing heel folds up. On the landing frame both knees absorb impact.
            let back = if waiting {
                0.
            } else {
                (side * phase.cos()).max(0.)
            };
            let fx = if waiting {
                side * 12.
            } else {
                15.5 * s - 3. - 6. * back
            };
            let fy = lift - 1.6 - 11. * back;
            let dist = fx.hypot(fy).max(1.);
            let bend = (14.2_f32.powi(2) - dist * dist / 4.).max(0.).sqrt() / dist;
            (
                point(fx / 2. + fy * bend, 5. + fy / 2. - fx * bend),
                point(fx, fy + 5.),
                point(lean - s * 11. - 5., -4. + land * 2.),
                point(lean - s * 22. + 1., -3. - s * s * 4. + s * 6. + land * 3.),
            )
        };
        line(c, hip, knee, 4.6, color);
        line(c, knee, foot, 3.5, color);
        line(c, foot, (foot.0 + 4.1 * cs, foot.1 + 4.1 * sn), 3.5, color);
        line(c, shoulder, elbow, 3.4, color);
        line(c, elbow, hand, 3., color);
        disk(c, hand, 1.8, color);
    }
    line(c, hip, shoulder, 6., DARK);
    line(c, shoulder, head, 3.6, DARK);
    disk(c, head, 6.4, DARK);
    let mut a = shoulder;
    for j in 1..=14 {
        let k = j as f32;
        let b = (
            shoulder.0 - k * 2.45,
            shoulder.1
                + 9. * sn * (k / 6.).min(1.)
                + (0.5 * k).sin() * (t * 11.).cos() * 2.
                + (k * 0.55 - t * 10.).sin() * k * 0.24
                - 0.34 * k,
        );
        line(
            c,
            a,
            b,
            4.7 - 0.19 * k,
            if j < 6 { RED } else { 0xffff5532 },
        );
        a = b;
    }
    line(
        c,
        (shoulder.0 - 2., shoulder.1),
        (shoulder.0 + 3., shoulder.1 - 0.8),
        4.5,
        RED,
    );
    if g.last_land < 0.28 || g.last_jump < 0.22 {
        let f = g.last_land.min(g.last_jump);
        let p = if g.last_land < g.last_jump {
            g.road[g.previous].height(g.pos - g.speed * f)
        } else {
            g.takeoff
        };
        for i in 0..10 {
            let j = i as f32;
            let x = X - g.speed * f + (j * 4.7).cos() * (5. + f * 74.);
            let y = p - f * (40. + (j * 8.3).sin() * 48.) + 123. * f * f;
            disk(
                c,
                (x, y),
                2.4 * (1. - f / 0.28),
                if g.chain > 0 { 0xffffc33d } else { 0xfffff3ca },
            );
        }
    }
}

fn bounds(x: f32, y: f32, w: f32, h: f32) -> Rect {
    Rect::new(
        (x * 2.) as i32,
        (y * 2.) as i32,
        ((x + w) * 2.) as i32,
        ((y + h) * 2.) as i32,
    )
}
fn dot_light(c: &mut Canvas, pt: Pt, t: f32) {
    disk(c, pt, 4., 0xffb23925);
    disk(
        c,
        pt,
        2.8,
        mix(0xffff592a, 0xffffec87, (t * 4.).cos() * 0.5 + 0.5),
    );
}
fn truss(c: &mut Canvas, x: f32, y: f32, bottom: f32, steel: u32, paint: u32) {
    for dx in [0., 16.] {
        line(c, (x + dx, y), (x + dx, bottom), 4., steel);
        line(c, (x + dx - 1., y), (x + dx - 1., bottom), 1.4, paint);
    }
    let mut h = y;
    while h + 19. <= bottom {
        line(c, (x, h), (x + 16., h + 19.), 2., paint);
        line(c, (x + 16., h), (x, h + 19.), 2., paint);
        h += 19.;
    }
}
fn rain(c: &mut Canvas, t: f32) {
    for i in 0..126 {
        let k = i as f32;
        let f = (i % 5) as f32;
        let x = (k * 107.5 - t * (183. + f * 14.)).rem_euclid(380.) - 5.;
        let y = (k * k * 13.7 + t * (460. + f * 45.)).rem_euclid(680.);
        line(
            c,
            (x, y),
            (x - 3.5, y + 9. + f),
            0.75,
            if i % 2 == 0 { 0xff8faabc } else { 0xffbdcfda },
        );
    }
}
fn lightning(c: &mut Canvas, t: f32) {
    let f = t % 4.4;
    if f > 0.46 {
        return;
    }
    let x = 65. + (t / 4.4).floor().rem_euclid(4.) * 67.;
    let col = mix(0xfffffde4, 0xff819bb9, f / 0.46);
    let mut last = (x, 192.);
    for j in 0..12 {
        let next = (
            x + ((j * j * 17 + j * 43 + 22) % 45) as f32 - 22. - j as f32 * 2.,
            209. + j as f32 * 16.,
        );
        line(c, last, next, 2., col);
        if j == 4 || j == 8 {
            line(c, next, (next.0 + 31., next.1 + 17.), 1., col);
            line(
                c,
                (next.0 + 31., next.1 + 17.),
                (next.0 + 25., next.1 + 34.),
                1.,
                col,
            );
        }
        last = next;
    }
}
