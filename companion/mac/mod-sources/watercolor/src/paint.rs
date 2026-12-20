// The paper, wet pigment and tool overlays are independent. A stroke saves only
// the tiles it touches, so small marks don't require a full screen for each undo.
use std::collections::VecDeque;
use violet::{canvas::mix_w, rgb, Rect};
pub const WIDTH: usize = 720;
const TOP: usize = 72;
const HEIGHT: usize = 1600;
const LEN: usize = WIDTH * HEIGHT;
pub const SHEET: Rect = Rect::new(0, TOP as i32, WIDTH as i32, HEIGHT as i32);
const SIDE: usize = 48;
const COLS: usize = WIDTH / SIDE;
const COUNT: usize = COLS * HEIGHT.div_ceil(SIDE);
pub const INKS: [u32; 6] = [
    0xff343437, 0xff334e9c, 0xff159e88, 0xffefb532, 0xffd23d34, 0xffa34a8e,
];
pub const RAINBOW: usize = INKS.len();

fn tile(id: usize) -> Rect {
    let x = (id % COLS * SIDE) as i32;
    let y = (id / COLS * SIDE) as i32;
    Rect::new(x, y, x + SIDE as i32, y + SIDE as i32).intersect(SHEET)
}

struct Stroke {
    hue: f32,
    saved: Vec<(usize, Vec<u32>)>,
    seen: [bool; COUNT],
}

pub struct Painting {
    paper: Vec<u32>,
    pub pixels: Vec<u32>,
    texture: Vec<f32>,
    wet: Vec<u8>,
    drying: [bool; COUNT],
    history: VecDeque<Stroke>,
    hue: f32,
    last: Option<(f32, f32)>,
    pub ink: usize,
    pub size: usize,
    pub smudge: bool,
    pub dirty: Rect,
}

fn spectrum(h: f32) -> u32 {
    let channel = |n: f32| {
        let k = (n + h / 30.) % 12.;
        (130. - 89. * (k - 3.).min(9. - k).clamp(-1., 1.)) as u8
    };
    rgb(channel(0.), channel(8.), channel(4.))
}

// Cold press paper and a correlated capillary offset for the brush boundary.
fn paper() -> (Vec<u32>, Vec<f32>) {
    let mut seed = 10598u32;
    let mut random = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        seed as f32 / 4294967296. - 0.5
    };
    let grid: Vec<_> = (0..65536).map(|_| random()).collect();
    let noise = |x: f32, y: f32| {
        let (i, j) = (x.floor() as i32, y.floor() as i32);
        let (a, b) = (x - i as f32, y - j as f32);
        let row = |j: i32| {
            let p = ((j & 255) * 256) as usize;
            grid[p + (i & 255) as usize] * (1. - a) + grid[p + ((i + 1) & 255) as usize] * a
        };
        row(j) * (1. - b) + row(j + 1) * b
    };
    let mut pixels = vec![0xffffffff; LEN];
    let mut texture = vec![0.; LEN];
    for i in TOP * WIDTH..LEN {
        let x = (i % WIDTH) as f32;
        let y = (i / WIDTH - TOP) as f32;
        let a = (x + y) * 0.707;
        let b = (x - y) * 0.707;
        let grain = random();
        let l = (13. * noise(a * 0.45, b * 0.18)
            + 9. * noise(a * 0.26, b * 0.09)
            + 6. * noise(a * 0.08, b * 0.05)
            + 6. * noise(a * 0.025, b * 0.028)
            + 9. * grain
            + 3. * noise(x / 120., y / 120.))
        .round();
        pixels[i] = rgb((247. + l) as u8, (244. + l) as u8, (237. + l) as u8);
        texture[i] = 0.17 * noise(x / 16., y / 16.) + 0.068 * noise(x / 5., y / 5.) + 0.035 * grain;
    }
    (pixels, texture)
}

impl Painting {
    pub fn new() -> Self {
        let (paper, texture) = paper();
        let mut p = Self {
            pixels: paper.clone(),
            paper,
            texture,
            wet: vec![0; LEN],
            drying: [false; COUNT],
            history: VecDeque::new(),
            hue: 221.,
            last: None,
            ink: RAINBOW,
            size: 1,
            smudge: false,
            dirty: SHEET,
        };
        p.begin();
        p.save(SHEET);
        // After the Breeze. Each byte skips clean paper or gives a run of RGB pixels.
        let mut data = include_bytes!("breeze.bin").as_slice();
        let mut pos = TOP * WIDTH;
        while let Some((&tag, rest)) = data.split_first() {
            let n = (tag & 127) as usize;
            data = rest;
            if tag & 128 != 0 {
                for pixel in &mut p.pixels[pos..pos + n] {
                    *pixel = rgb(data[0], data[1], data[2]);
                    data = &data[3..];
                }
            }
            pos += n;
        }
        assert_eq!(pos, LEN);
        p
    }

    fn begin(&mut self) {
        self.history.push_back(Stroke {
            hue: self.hue,
            saved: Vec::new(),
            seen: [false; COUNT],
        });
    }
    fn save(&mut self, r: Rect) {
        if r.is_empty() {
            return;
        }
        let Some(stroke) = self.history.back_mut() else {
            return;
        };
        for ty in r.y0 as usize / SIDE..=(r.y1 - 1) as usize / SIDE {
            for tx in r.x0 as usize / SIDE..=(r.x1 - 1) as usize / SIDE {
                let id = ty * COLS + tx;
                if stroke.seen[id] {
                    continue;
                }
                stroke.seen[id] = true;
                let t = tile(id);
                let mut copy = Vec::with_capacity(SIDE * SIDE);
                for y in t.y0..t.y1 {
                    let i = y as usize * WIDTH + t.x0 as usize;
                    copy.extend_from_slice(&self.pixels[i..i + SIDE]);
                }
                stroke.saved.push((id, copy));
            }
        }
        while self.history.len() > 24
            || self.history.iter().map(|s| s.saved.len()).sum::<usize>() > 3 * COUNT
        {
            self.history.pop_front();
        }
    }

    pub fn has_undo(&self) -> bool {
        !self.history.is_empty()
    }
    pub fn release(&mut self) {
        self.history.clear();
    }
    fn dry(&mut self) {
        self.drying.fill(false);
        self.wet.fill(0);
    }
    pub fn undo(&mut self) {
        if let Some(stroke) = self.history.pop_back() {
            self.dry();
            self.hue = stroke.hue;
            for (id, copy) in stroke.saved {
                let t = tile(id);
                for (y, row) in (t.y0..t.y1).zip(copy.chunks_exact(SIDE)) {
                    let i = y as usize * WIDTH + t.x0 as usize;
                    self.pixels[i..i + SIDE].copy_from_slice(row);
                }
                self.dirty = self.dirty.union(t);
            }
        }
    }
    pub fn blank(&mut self) {
        self.begin();
        self.save(SHEET);
        self.dry();
        self.pixels.copy_from_slice(&self.paper);
        self.dirty = SHEET;
    }
    pub fn lift(&mut self) {
        self.last = None;
    }
    pub fn down(&mut self, x: i32, y: i32) {
        self.begin();
        self.last = None;
        self.drag(x, y);
    }
    pub fn drag(&mut self, x: i32, y: i32) {
        let (x, y) = (x.clamp(0, 719) as f32, y.clamp(72, 1599) as f32);
        let start = self.last.replace((x, y));
        let (a, b) = start.unwrap_or((x, y));
        let distance = (x - a).hypot(y - b);
        if start.is_some() && distance == 0. {
            return;
        }
        let r = [11., 32., 62.][self.size];
        let count = (distance / (r * 0.186)).ceil().max(1.) as i32;
        let step = distance / count as f32;
        let load = if start.is_none() {
            0.32
        } else {
            0.084 * (step / (r * 0.175)).min(1.)
        };
        let dx = (x - a) / count as f32;
        let dy = (y - b) / count as f32;
        for n in 1..=count {
            if !self.smudge {
                self.hue = (self.hue + step * 0.146) % 360.;
            }
            self.dab(a + dx * n as f32, b + dy * n as f32, r, load, dx, dy);
        }
    }
    pub fn moving(&mut self, x: i32, y: i32) {
        if self.last.is_some() {
            self.drag(x, y);
        }
    }
    fn dab(&mut self, x: f32, y: f32, r: f32, load: f32, dx: f32, dy: f32) {
        let pigment = if self.ink == RAINBOW {
            spectrum(self.hue)
        } else {
            INKS[self.ink]
        };
        let margin = (r * 1.16) as i32 + 3;
        let area = Rect::new(
            x as i32 - margin,
            y as i32 - margin,
            x as i32 + margin + 1,
            y as i32 + margin + 1,
        )
        .intersect(SHEET);
        self.save(area);
        self.dirty = self.dirty.union(area);
        // Read from behind the brush before overwriting those pixels.
        for row in area.y0..area.y1 {
            let j = if dy > 0. {
                area.y1 - 1 - (row - area.y0)
            } else {
                row
            };
            for col in area.x0..area.x1 {
                let k = if dx > 0. {
                    area.x1 - 1 - (col - area.x0)
                } else {
                    col
                };
                let i = j as usize * WIDTH + k as usize;
                let d = ((k as f32 - x).powi(2) + (j as f32 - y).powi(2)).sqrt();
                let edge = r * (1. + self.texture[i]) - d;
                if edge < -1.5 {
                    continue;
                }
                let old = self.pixels[i];
                let amount = ((edge + 1.5) * 0.55).min(1.);
                let color = if self.smudge {
                    let u = (k - dx.round() as i32).clamp(0, 719);
                    let v = (j - dy.round() as i32).clamp(72, 1599);
                    let src = self.pixels[v as usize * WIDTH + u as usize];
                    mix_w(
                        old,
                        src,
                        (164. * amount * (1. - d / (r * 1.2)).max(0.)) as u32,
                    )
                } else {
                    let grain = (self.paper[i] & 255) as f32 - 237.;
                    let rim = (1. - (edge - 0.7).abs() * 0.55).max(0.);
                    let opacity = load * amount * (1. + 0.74 * rim - 0.012 * grain);
                    let mul = |s: u32| (((old >> s) & 255) * ((pigment >> s) & 255) / 255) as u8;
                    mix_w(old, rgb(mul(16), mul(8), mul(0)), (opacity * 256.) as u32)
                };
                self.pixels[i] = color;
                self.wet[i] = self.wet[i].max((amount * 20.) as u8);
                self.drying[j as usize / SIDE * COLS + k as usize / SIDE] = true;
            }
        }
    }

    pub fn is_wet(&self) -> bool {
        self.drying.contains(&true)
    }
    // Short diffusion passes in wet tiles only. More absorbent fibres draw in
    // pigment faster. Dry paper stays sharp, including the underlying drawing.
    pub fn settle(&mut self) {
        for id in 0..COUNT {
            if !self.drying[id] {
                continue;
            }
            let t = tile(id);
            self.save(t);
            self.dirty = self.dirty.union(t);
            self.drying[id] = false;
            for y in t.y0.max(73)..t.y1.min(1599) {
                let base = y as usize * WIDTH;
                for x in t.x0.max(1)..t.x1.min(719) {
                    let i = base + x as usize;
                    let w = self.wet[i];
                    if w == 0 {
                        continue;
                    }
                    let avg = mix_w(
                        mix_w(self.pixels[i - 1], self.pixels[i + 1], 128),
                        mix_w(self.pixels[i - WIDTH], self.pixels[i + WIDTH], 128),
                        128,
                    );
                    let flow = (w as f32 * (4. + self.texture[i] * 20.)) as u32;
                    self.pixels[i] = mix_w(self.pixels[i], avg, flow);
                    self.wet[i] -= 1;
                    self.drying[id] |= w > 1;
                }
            }
        }
    }
}
