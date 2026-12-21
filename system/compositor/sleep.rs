//! A short press transfers scanout to Display, including the last black frame.
//! Time is monotonic, independent of the number of IPCs or missed vblanks.
use super::{display, ui, Hardware, H, W};

const FRAME: u64 = 16_666_667;
const DARK: u64 = 620_000_000;
const LIGHT: u64 = 690_000_000;
const REDUCED: u64 = 120_000_000;
const KEY: u32 = (ui::droplet::KEY_Y * 2.0) as u32;

#[derive(Clone, Copy)]
pub(super) struct Motion {
    pub waking: bool,
    pub reduced: bool,
    start: u64,
    duration: u64,
    from: f32,
    speed: f32,
    pub next: u64,
    pub black: bool,
}

impl Motion {
    pub fn new(now: u64, waking: bool, reduced: bool, old: Option<Self>) -> Self {
        let (from, speed) = old.map_or((if waking { 0.0 } else { 1.0 }, 0.0), |m| m.sample(now));
        let duration = if reduced {
            REDUCED
        } else if waking {
            LIGHT
        } else {
            DARK
        };
        let distance = if waking { 1.0 - from } else { from };
        let duration = (duration as f32 * (0.35 + 0.65 * distance)) as u64;
        Self {
            waking,
            reduced,
            start: now,
            duration,
            from,
            speed,
            next: now,
            black: false,
        }
    }

    pub fn done(self, now: u64) -> bool {
        now.saturating_sub(self.start) >= self.duration
    }

    // Smoothstep with a slightly earlier rise on wake. Carry velocity
    // through reversals with a damped term that vanishes at both ends.
    pub fn sample(self, now: u64) -> (f32, f32) {
        let target = if self.waking { 1.0 } else { 0.0 };
        if self.done(now) {
            return (target, 0.0);
        }
        let seconds = self.duration as f32 * 1e-9;
        let t = now.saturating_sub(self.start) as f32 * 1e-9 / seconds;
        let r = 1.0 - t;
        let skew = if self.waking { 1.5 } else { 0.0 };
        let u = t * t * (3.0 - 2.0 * t + skew * r * r);
        let du = 2.0 * t * r * (3.0 + skew * (1.0 - 2.0 * t));
        let momentum = self.speed * ui::expf(-10.0 * t);
        let value = self.from + (target - self.from) * u + momentum * seconds * t * r * r;
        let velocity = (target - self.from) * du / seconds
            + momentum * r * (1.0 - 3.0 * t - 10.0 * t * r);
        (value.clamp(0.0, 1.0), velocity)
    }

    // On interruption the lock controls emerge from the redacted image.
    // They must not pop in at the (possibly still high) current brightness.
    pub fn privacy_weight(self, now: u64) -> u32 {
        if !self.waking || self.from == 0.0 {
            return 0;
        }
        let span = self.duration.min(160_000_000);
        let t = (now.saturating_sub(self.start) as f32 / span as f32).min(1.0);
        ((1.0 - t * t * (3.0 - 2.0 * t)) * 256.0 + 0.5) as u32
    }

    pub fn advance(&mut self, now: u64) {
        self.next = (self.start + (now.saturating_sub(self.start) / FRAME + 1) * FRAME)
            .min(self.start + self.duration);
    }

    pub fn black_frame(&mut self, now: u64) {
        self.black = true;
        self.next = now + FRAME;
    }
}

// Never alias the consent snapshot or either Open buffer. The only writer
// is Display's single event loop. Tests have a private phone per thread.
#[cfg(not(target_os = "none"))]
std::thread_local! {
    static IMAGE: core::cell::RefCell<Vec<u32>> = core::cell::RefCell::new(vec![0; display::PIXELS]);
}
pub(super) fn image(f: impl FnOnce(&mut [u32])) {
    #[cfg(target_os = "none")]
    f(unsafe { core::slice::from_raw_parts_mut(0x02b0_0000 as *mut u32, display::PIXELS) });
    #[cfg(not(target_os = "none"))]
    IMAGE.with(|p| f(&mut p.borrow_mut()));
}

pub(super) struct Private<'a, B>(pub &'a mut [u32], pub &'a B);
impl<B: Hardware> Hardware for Private<'_, B> {
    fn scanout(&mut self) -> &mut [u32] {
        self.0
    }
    fn glyph(&self, c: u8) -> Option<[u8; 5]> {
        self.1.glyph(c)
    }
    fn classic_row(&mut self, _: u32, _: usize, _: &mut [u32; display::CLASSIC_W]) {
        unreachable!()
    }
    fn ticks(&mut self) -> u32 {
        0
    }
    fn ticks_per_ms(&mut self) -> u32 {
        1
    }
}

// Uniform contraction about (W, KEY). Compute inverse coordinates once per
// column and row. All channels reach digital zero, including the margins.
pub(super) fn paint(dst: &mut [u32], src: &[u32], level: f32, reduced: bool, privacy: u32) {
    let gain = (level * 256.0 + 0.5) as u32;
    let inset = if reduced {
        0
    } else {
        ((1.0 - level) * 30.0 + 0.5) as u32
    };
    let w = W - inset;
    let top = (KEY * inset + W / 2) / W;
    let height = (H * w + W / 2) / W;
    let dst = &mut dst[..display::PIXELS];
    if gain == 0 {
        dst.fill(0);
        return;
    }
    let mut xs = [0u16; W as usize];
    for x in 0..w {
        xs[x as usize] = ((x * W + W / 2) / w) as u16;
    }
    if privacy != 0 {
        // dst was freshly painted with the public cover. Walk outwards
        // from the anchor so a write never overwrites a source still
        // needed by the contraction. No second private allocation.
        let old = (gain * privacy + 128) >> 8;
        for y in (0..KEY).rev().chain(KEY..H) {
            let dy = y.wrapping_sub(top);
            let base = (y * W) as usize;
            if dy >= height {
                dst[base..base + W as usize].fill(0);
                continue;
            }
            let sy = (dy * H + H / 2) / height;
            let sy = if y < KEY { sy.min(y) } else { sy.max(y) };
            for x in (0..w as usize).rev() {
                let i = (sy * W) as usize + xs[x] as usize;
                let a = dst[i];
                let b = src[i];
                let channels = |mask: u32| (((a & mask) * old + (b & mask) * (gain - old)) >> 8) & mask;
                dst[base + inset as usize + x] = 0xff000000u32 | channels(0xff00ff) | channels(0xff00);
            }
            dst[base..base + inset as usize].fill(0);
        }
        return;
    }
    for (y, row) in dst.chunks_exact_mut(W as usize).enumerate() {
        let dy = (y as u32).wrapping_sub(top);
        if dy >= height {
            row.fill(0);
            continue;
        }
        let sy = (dy * H + H / 2) / height;
        let line = &src[(sy * W) as usize..][..W as usize];
        row[..inset as usize].fill(0);
        for (d, &x) in row[inset as usize..].iter_mut().zip(&xs) {
            let c = line[x as usize];
            *d = 0xff000000
                | ((((c & 0xff00ff) * gain) >> 8) & 0xff00ff)
                | ((((c & 0xff00) * gain) >> 8) & 0xff00);
        }
    }
}
