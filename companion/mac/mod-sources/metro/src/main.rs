#[cfg(not(test))]
mod phone;

const RATE: u64 = 48_000;
const MINUTE: u64 = RATE * 60;
const RATIOS: [(u64, u64); 5] = [(4, 0), (3, 2), (4, 3), (5, 4), (2, 3)];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Settings {
    bpm: u64,
    subdivision: u64,
    ratio: usize,
    accent: usize,
    silent: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            bpm: 120,
            subdivision: 1,
            ratio: 0,
            accent: 1,
            silent: false,
        }
    }
}

#[derive(Clone, Copy)]
struct Schedule {
    settings: Settings,
    primary: u64,
    secondary: u64,
}

fn offset(index: u64, beats: u64, divisor: u64) -> u64 {
    // Round each absolute onset independently. Fractional sample errors never accumulate.
    (index * MINUTE * beats + divisor / 2) / divisor
}

impl Schedule {
    fn new(settings: Settings) -> Self {
        Self {
            settings,
            primary: 0,
            secondary: 0,
        }
    }

    fn next(&self) -> u64 {
        let s = self.settings;
        let (a, b) = RATIOS[s.ratio];
        let primary = offset(self.primary, 1, s.bpm * s.subdivision);
        if b == 0 {
            return primary;
        }
        primary.min(offset(self.secondary, a, s.bpm * b))
    }

    // The optional primary value distinguishes subdivisions, ordinary beats and accents.
    fn pop(&mut self) -> (u64, Option<usize>, bool) {
        let frame = self.next();
        let s = self.settings;
        let (a, b) = RATIOS[s.ratio];
        let primary = if frame == offset(self.primary, 1, s.bpm * s.subdivision) {
            let beat = self.primary / s.subdivision % a;
            let accented = match s.accent {
                1 => beat == 0,
                2 => beat % 2 == 0,
                _ => false,
            };
            let voice = if self.primary % s.subdivision != 0 {
                0
            } else if accented {
                2
            } else {
                1
            };
            self.primary += 1;
            Some(voice)
        } else {
            None
        };
        let secondary = b != 0 && frame == offset(self.secondary, a, s.bpm * b);
        if secondary {
            self.secondary += 1;
        }
        (frame, primary, secondary)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absolute_offsets_stay_within_half_a_sample_for_ten_minutes() {
        for bpm in 20..=300 {
            for (beats, division) in [
                (1, 1),
                (1, 2),
                (1, 3),
                (1, 4),
                (3, 2),
                (4, 3),
                (5, 4),
                (2, 3),
            ] {
                let divisor = bpm * division;
                for i in 0..=10 * divisor / beats {
                    let ideal = i * MINUTE * beats;
                    assert!(ideal.abs_diff(offset(i, beats, divisor) * divisor) * 2 <= divisor);
                }
            }
        }
    }

    #[test]
    fn triplets_and_secondary_pulses_meet_at_the_bar() {
        let settings = Settings {
            bpm: 137,
            subdivision: 3,
            ratio: 1,
            ..Settings::default()
        };
        let mut rhythm = Schedule::new(settings);
        for bar in 0..300 {
            assert_eq!(rhythm.pop(), (offset(bar, 3, 137), Some(2), true));
            let mut secondary = 0;
            let mut primary = 0;
            while rhythm.next() < offset(bar + 1, 3, 137) {
                let (_, voice, pulse) = rhythm.pop();
                primary += usize::from(voice.is_some());
                secondary += usize::from(pulse);
            }
            assert_eq!((primary, secondary), (8, 1));
        }
    }
}

#[cfg(not(test))]
fn main() {
    phone::run();
}
