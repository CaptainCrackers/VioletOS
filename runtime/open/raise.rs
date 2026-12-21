//! Gravity-relative lift detector. Units are milliseconds and milli-g in phone
//! axes (+Y towards the earpiece, +Z out of the glass). No allocation or floats.
//! A sleeping phone checks the hub's latest sample at 5 Hz. Only a departure
//! from a stable rest gets up to 1.1 s at the hub's native 25 Hz.
#[derive(Default, Clone, Copy, Debug)]
pub struct Sample(pub u32, pub [i32; 3]);

#[derive(Default)]
pub struct Detector {
    due: u64,
    last: Option<Sample>,
    at: u64,
    rest: Option<([i32; 3], u64)>,
    burst: Option<u64>,
    settle: Option<([i32; 3], u64)>,
    progress: i32,
}

fn distance(a: [i32; 3], b: [i32; 3]) -> i32 {
    (a[0] - b[0])
        .abs()
        .max((a[1] - b[1]).abs())
        .max((a[2] - b[2]).abs())
}

fn origin([x, y, z]: [i32; 3]) -> bool {
    // Table, inverted pocket or sideways pocket. Never arm face down,
    // nor from an upright viewing pose (including a manual power lock).
    (z > 885 && y.abs() < 320 && x.abs() < 320)
        || (z.abs() < 370 && (y < -820 || (x.abs() > 850 && y.abs() < 350)))
}

impl Detector {
    pub fn reset(&mut self, due: u64) {
        *self = Self {
            due,
            ..Self::default()
        };
    }

    pub fn due(&self, now: u64) -> bool {
        now >= self.due
    }

    pub fn feed(&mut self, now: u64, sample: Option<Sample>) -> bool {
        if !self.due(now) {
            return false;
        }
        let Some(Sample(seq, v @ [x, y, z])) = sample else {
            self.reset(now + 1500);
            return false;
        };
        let fast = self.burst.is_some();
        let gap = now.saturating_sub(self.at);
        if gap > if fast { 160 } else { 480 } {
            self.reset(now);
        }
        self.due = now + if self.burst.is_some() { 40 } else { 200 };
        if self.last.is_some_and(|s| s.0 == seq) {
            return false;
        }
        if v.iter().any(|n| n.unsigned_abs() > 1400) {
            self.reset(now + 450);
            return false;
        }
        let norm = x * x + y * y + z * z;
        if z < -380 || !(720 * 720..=1280 * 1280).contains(&norm) {
            self.reset(now + 450);
            return false;
        }
        let previous = self.last.replace(Sample(seq, v));
        self.at = now;
        let quiet = (910 * 910..=1090 * 1090).contains(&norm);
        if self.burst.is_none() && origin(v) && quiet {
            match self.rest {
                Some((base, _)) if distance(base, v) <= 125 => return false,
                // A slow lift starts while still nearly flat. A pocket lift
                // can even pass through flat between two standby samples.
                // Keep the armed origin in both cases.
                Some((_, since)) if now - since >= 360 => {}
                _ => {
                    self.rest = Some((v, now));
                    return false;
                }
            }
        }
        let Some((base, since)) = self.rest else {
            return false;
        };
        if since + 360 > now || previous.is_none() {
            self.reset(now + 200);
            return false;
        }
        let start = *self.burst.get_or_insert(now);
        self.due = now + 40;
        // Require directed travel. A rocking mount, a sharp shock or a
        // reversing swing invalidates the entire candidate, including rest.
        let travel = y - base[1];
        if now - start > 1100
            || travel + 210 < self.progress
            || (now > start
                && distance(previous.unwrap().1, v) > 425
                && (travel <= self.progress + 100 || gap < 35))
        {
            self.reset(now + 600);
            return false;
        }
        self.progress = self.progress.max(travel);
        if !quiet || y < 675 || travel < 620 || x.abs() > 420 || !(100..=745).contains(&z) {
            self.settle = None;
            return false;
        }
        if let Some((pose, t)) = self.settle {
            if distance(pose, v) <= 115 {
                if now - t >= 120 {
                    self.reset(now + 900);
                    return true;
                }
                return false;
            }
        }
        self.settle = Some((v, now));
        false
    }
}
