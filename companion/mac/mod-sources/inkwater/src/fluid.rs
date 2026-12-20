// A native CPU study after Karan Bansal's Ink & Water.
// Pressure and velocity live on a coarse lattice. Pigment travels on a finer
// one, keeping thin strands intact without four times as many pressure solves.
const W: usize = 90;
const H: usize = 200;
const N: usize = W * H;
const S: usize = 4;
const DW: usize = W * S;
const DH: usize = H * S;
const DN: usize = DW * DH;
type V = [f32; 2];
type Ink = [f32; 3];
pub const PALETTE: [u32; 5] = [0xff26221d, 0xffcf3b1e, 0xff27468b, 0xff2f7a5f, 0xffc8962e];
pub struct Water {
    vel: Vec<V>,
    next: Vec<V>,
    dye: Vec<Ink>,
    out: Vec<Ink>,
    curl: Vec<f32>,
    div: Vec<f32>,
    p: Vec<f32>,
    q: Vec<f32>,
    paper: Vec<u32>,
    transmit: Vec<u32>,
    row: Vec<u32>,
}
#[inline(always)]
fn sample<const C: usize>(a: &[[f32; C]], w: usize, h: usize, x: f32, y: f32) -> [f32; C] {
    let x = x.clamp(0., (w - 1) as f32 - 0.001);
    let y = y.clamp(0., (h - 1) as f32 - 0.001);
    let i = x as usize + w * y as usize;
    let (u, v) = (x - x.floor(), y - y.floor());
    let (a, b, c, d) = (a[i], a[i + 1], a[i + w], a[i + w + 1]);
    std::array::from_fn(|k| {
        let l = a[k] + u * (b[k] - a[k]);
        l + v * (c[k] + u * (d[k] - c[k]) - l)
    })
}
fn deposit<const C: usize>(
    a: &mut [[f32; C]],
    w: usize,
    h: usize,
    x: f32,
    y: f32,
    r: f32,
    val: [f32; C],
) {
    let (x, y) = (x * w as f32 - 0.5, y * h as f32 - 0.5);
    let radius = r * h as f32;
    let falloff = 1. / (radius * radius);
    let extent = radius * 2.8;
    for j in (y - extent) as usize..h.min((y + extent + 1.) as usize) {
        for i in (x - extent) as usize..w.min((x + extent + 1.) as usize) {
            let (dx, dy) = (i as f32 - x, j as f32 - y);
            let amount = (-(dx * dx + dy * dy) * falloff).exp();
            let px = &mut a[j * w + i];
            for k in 0..C {
                px[k] += amount * val[k];
            }
        }
    }
}
fn average(a: u32, b: u32) -> u32 {
    (a & b) + (((a ^ b) & 0xfefefefe) >> 1)
}
impl Water {
    pub fn new() -> Self {
        let mut seed = 7357u32;
        // Small stationary grain tile, with a non-power-of-two period.
        let paper = (0..720 * 113)
            .map(|_| {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                (seed % 6) * 0x010101
            })
            .collect();
        Self {
            vel: vec![[0.; 2]; N],
            next: vec![[0.; 2]; N],
            dye: vec![[0.; 3]; DN],
            out: vec![[0.; 3]; DN],
            curl: vec![0.; N],
            div: vec![0.; N],
            p: vec![0.; N],
            q: vec![0.; N],
            paper,
            transmit: (0..3072)
                .map(|i| (244. * (-(i as f32) / 512.).exp() + 0.5) as u32)
                .collect(),
            row: vec![0; DW + 1],
        }
    }
    pub fn clear(&mut self) {
        self.vel.fill([0.; 2]);
        self.dye.fill([0.; 3]);
        self.p.fill(0.);
        self.q.fill(0.);
    }
    pub fn pour(
        &mut self,
        x: f32,
        y: f32,
        vx: f32,
        vy: f32,
        r: f32,
        ink: Option<u32>,
        dose: f32,
    ) {
        deposit(&mut self.vel, W, H, x, y, r, [vx, vy]);
        if let Some(color) = ink {
            let amount =
                [16, 8, 0].map(|shift| dose * (1. - ((color >> shift) & 255u32) as f32 / 255.));
            deposit(&mut self.dye, DW, DH, x, y, r, amount);
        }
    }
    pub fn opening(&mut self, i: usize) {
        let (x, y, u, v) = if i == 0 {
            (0.37, 0.37, 56., 266.)
        } else {
            (0.62, 0.60, -73., -234.)
        };
        self.pour(x, y, u, v, 0.088, Some(PALETTE[i]), 2.1);
        self.pour(x + 0.028, y - 0.012, -u * 0.6, v * 0.45, 0.052, None, 0.);
        self.pour(x - 0.024, y + 0.015, u * 0.4, v * 0.6, 0.049, None, 0.);
    }
    pub fn step(&mut self, dt: f32, [body, swirl, fade]: [f32; 3]) {
        let drag = 1. / (1. + dt * (0.02 + body.powf(1.6) * 5.));
        let keep = 1. / (1. + dt * fade * fade * 2.);
        let v = &mut self.vel;
        let c = &mut self.curl;
        // Vorticity confinement restores fine eddies lost to grid diffusion.
        for i in W..N - W {
            c[i] = 0.5 * (v[i + 1][1] - v[i - 1][1] - v[i + W][0] + v[i - W][0]);
        }
        for i in W..N - W {
            let gx = c[i + 1].abs() - c[i - 1].abs();
            let gy = c[i + W].abs() - c[i - W].abs();
            let k = dt * swirl * 55. * c[i] / ((gx * gx + gy * gy).sqrt() + 0.0002);
            v[i][0] += gy * k;
            v[i][1] -= gx * k;
        }
        for row in v.chunks_exact_mut(W) {
            row[0] = [0.; 2];
            row[W - 1] = [0.; 2];
        }
        for i in W..N - W {
            self.div[i] = 0.5 * (v[i + 1][0] - v[i - 1][0] + v[i + W][1] - v[i - W][1]);
            self.p[i] *= 0.8;
        }
        // Jacobi pressure projection, no flow through the sheet edges.
        for _ in 0..16 {
            let (p, q) = (&self.p, &mut self.q);
            for i in W..N - W {
                q[i] = (p[i - 1] + p[i + 1] + p[i - W] + p[i + W] - self.div[i]) * 0.25;
            }
            for row in q.chunks_exact_mut(W) {
                row[0] = row[1];
                row[W - 1] = row[W - 2];
            }
            q.copy_within(W..2 * W, 0);
            q.copy_within(N - 2 * W..N - W, N - W);
            std::mem::swap(&mut self.p, &mut self.q);
        }
        let p = &self.p;
        for i in W..N - W {
            v[i][0] = (v[i][0] - p[i + 1] + p[i - 1]).clamp(-600., 600.);
            v[i][1] = (v[i][1] - p[i + W] + p[i - W]).clamp(-600., 600.);
        }
        for j in 1..H - 1 {
            for i in 1..W - 1 {
                let k = j * W + i;
                self.next[k] = sample(v, W, H, i as f32 - v[k][0] * dt, j as f32 - v[k][1] * dt)
                    .map(|a| a * drag);
            }
        }
        std::mem::swap(v, &mut self.next);
        for j in 0..DH {
            let y = (j as f32 + 0.5) / S as f32 - 0.5;
            for i in 0..DW {
                let x = (i as f32 + 0.5) / S as f32 - 0.5;
                let [u, w] = sample(v, W, H, x, y);
                self.out[j * DW + i] = sample(
                    &self.dye,
                    DW,
                    DH,
                    i as f32 - u * dt * S as f32,
                    j as f32 - w * dt * S as f32,
                )
                .map(|a| a * keep);
            }
        }
        std::mem::swap(&mut self.dye, &mut self.out);
    }
    pub fn paint(&mut self, pixels: &mut [u32]) {
        // Beer-Lambert transmission, then 2x interpolation in display space.
        let lut = &self.transmit;
        for j in 0..DH {
            for (p, d) in self.row.iter_mut().zip(&self.dye[j * DW..(j + 1) * DW]) {
                let [r, g, b] = d.map(|a| lut[((a * 512.) as usize).min(3071)]);
                *p = 0xff000000 | (r << 16) | (((g * 252) >> 8) << 8) | ((b * 245) >> 8);
            }
            self.row[DW] = self.row[DW - 1];
            let y = 1440 * j;
            for i in 0..DW {
                pixels[y + i * 2] = self.row[i];
                pixels[y + i * 2 + 1] = average(self.row[i], self.row[i + 1]);
            }
            if j > 0 {
                for i in y - 720..y {
                    pixels[i] = average(pixels[i - 720], pixels[i + 720]);
                }
            }
        }
        pixels.copy_within(1598 * 720..1599 * 720, 1599 * 720);
        for chunk in pixels.chunks_mut(self.paper.len()) {
            for (p, g) in chunk.iter_mut().zip(&self.paper) {
                *p += g;
            }
        }
    }
}
