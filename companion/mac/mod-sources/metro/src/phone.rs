#[path = "tempo_digits.rs"]
mod tempo_digits;

use super::*;
use std::{
    fs::OpenOptions,
    io::{self, Write},
    sync::mpsc::{self, Receiver, Sender, TryRecvError},
    thread,
    time::{Duration, Instant},
};
use violet::{
    device,
    faceplate as fp,
    Canvas, Color, Screen,
};

const FRAMES: usize = 480;
const CLICK: usize = 576;

fn render_clicks() -> [[i32; CLICK]; 4] {
    [
        (720.0, 4500.0),
        (1050.0, 9100.0),
        (1500.0, 14500.0),
        (430.0, 10000.0),
    ]
    .map(|(hz, gain)| {
        std::array::from_fn(|i| {
            let time = i as f64 / RATE as f64;
            let attack = (i as f64 / 18.0).min(1.0);
            let decay = (1.0 - i as f64 / CLICK as f64).powi(3);
            (gain * attack * decay * (std::f64::consts::TAU * hz * time).sin()) as i32
        })
    })
}

fn audio(settings: Settings, stop: &Receiver<()>, beats: &Sender<Instant>) -> io::Result<()> {
    let mut output = OpenOptions::new().write(true).open("/dev/violet/audio")?;
    let mut rhythm = Schedule::new(settings);
    let clicks = render_clicks();
    let mut voices = [None; 4];
    let mut position = 0;
    let mut next = rhythm.next();
    let mut pcm = [0_u8; FRAMES * 4];
    while matches!(stop.try_recv(), Err(TryRecvError::Empty)) {
        let mut beat = false;
        for stereo in pcm.chunks_exact_mut(4) {
            if next == position {
                let (_, primary, secondary) = rhythm.pop();
                next = rhythm.next();
                if let Some(voice) = primary {
                    voices[voice] = Some(position);
                    beat |= voice != 0;
                }
                if secondary {
                    voices[3] = Some(position);
                }
            }
            let sample: i32 = voices
                .iter_mut()
                .zip(&clicks)
                .map(|(onset, click)| {
                    if let Some(frame) = *onset {
                        if let Some(value) = click.get((position - frame) as usize) {
                            return *value;
                        }
                        *onset = None;
                    }
                    0
                })
                .sum();
            let mono = (sample as i16).to_le_bytes();
            stereo[..2].copy_from_slice(&mono);
            stereo[2..].copy_from_slice(&mono);
            position += 1;
        }
        output.write_all(&pcm)?;
        if beat {
            let _ = beats.send(Instant::now());
        }
    }
    Ok(())
}

fn haptics(settings: Settings, stop: &Receiver<()>, beats: &Sender<Instant>) {
    let mut rhythm = Schedule::new(settings);
    let start = Instant::now();
    loop {
        let (frame, primary, secondary) = rhythm.pop();
        let deadline = start
            + Duration::from_secs(frame / RATE)
            + Duration::from_nanos(frame % RATE * 1_000_000_000 / RATE);
        match stop.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if deadline.elapsed() < Duration::from_millis(30) {
                    if matches!(primary, Some(1 | 2)) {
                        let _ = beats.send(Instant::now());
                    }
                    violet::haptic(if primary == Some(2) || (primary.is_some() && secondary) {
                        "press"
                    } else {
                        "tick"
                    });
                }
            }
            _ => return,
        }
    }
}

struct Player {
    _stop: Sender<()>,
    done: Receiver<io::Result<()>>,
    beats: Receiver<Instant>,
}

impl Player {
    fn start(settings: Settings) -> Self {
        let (stop, command) = mpsc::channel();
        let (result, done) = mpsc::channel();
        let (beat, beats) = mpsc::channel();
        thread::spawn(move || {
            let status = if settings.silent {
                haptics(settings, &command, &beat);
                Ok(())
            } else {
                audio(settings, &command, &beat)
            };
            let _ = result.send(status);
        });
        Self { _stop: stop, done, beats }
    }
}

const MIN_BPM: u64 = 20;
const MAX_BPM: u64 = 300;
const TAP_SLOP: i32 = 18;
const PIXELS_PER_BPM: f32 = 36.;
const WHEEL_AREA: (f32, f32, f32, f32) = (0., 176., 360., 334.);
const SETTLE_TIME: Duration = Duration::from_millis(150);
const SWING_ANGLE: f32 = 0.9;
const SKY_BLUE: Color = 0xFFE0F2FF;

fn wrap_tempo(value: i32) -> u64 {
    let count = (MAX_BPM - MIN_BPM + 1) as i32;
    MIN_BPM + (value - MIN_BPM as i32).rem_euclid(count) as u64
}

struct Gesture {
    x: i32,
    y: i32,
    bpm: u64,
    offset: f32,
    moved: bool,
    on_wheel: bool,
}

impl Gesture {
    fn update(&mut self, x: i32, y: i32, bpm: &mut u64) -> f32 {
        let dy = self.y - y;
        self.moved |= self.x.abs_diff(x) >= TAP_SLOP as u32 || dy.abs() >= TAP_SLOP;
        if self.moved && self.on_wheel {
            let position = self.bpm as f32 + self.offset + dy as f32 / PIXELS_PER_BPM;
            let nearest = position.round();
            *bpm = wrap_tempo(nearest as i32);
            return position - nearest;
        }
        0.
    }
}

fn fill_outline(cv: &mut Canvas, edges: &[[[f32; 2]; 2]], ink: violet::Color) {
    let x_min = edges.iter().flatten().map(|p| p[0].floor() as i32).min().unwrap();
    let x_max = edges.iter().flatten().map(|p| p[0].ceil() as i32).max().unwrap();
    let y_min = edges.iter().flatten().map(|p| p[1].floor() as i32).min().unwrap();
    let y_max = edges.iter().flatten().map(|p| p[1].ceil() as i32).max().unwrap();
    let mut coverage = vec![0.; (x_max - x_min) as usize];
    let mut crossings = Vec::new();
    for y in y_min..y_max {
        coverage.fill(0.);
        for sample in [0.125, 0.375, 0.625, 0.875] {
            let scan_y = y as f32 + sample;
            crossings.clear();
            for &[[x0, y0], [x1, y1]] in edges {
                if (y0 > scan_y) != (y1 > scan_y) {
                    crossings.push(x0 + (x1 - x0) * (scan_y - y0) / (y1 - y0));
                }
            }
            crossings.sort_unstable_by(f32::total_cmp);
            for span in crossings.chunks_exact(2) {
                let (left, right) = (span[0], span[1]);
                for x in left.floor() as i32..right.ceil() as i32 {
                    let covered = right.min((x + 1) as f32) - left.max(x as f32);
                    coverage[(x - x_min) as usize] += covered * 0.25;
                }
            }
        }
        for (x, alpha) in coverage.iter().enumerate() {
            cv.blend(x_min + x as i32, y, ink, *alpha);
        }
    }
}

fn draw_wheel(cv: &mut Canvas, bpm: u64, offset: f32) {
    cv.fill(cv.bounds(), SKY_BLUE);
    let display = fp::t().display;
    let theme_ink = fp::b().ink_1;
    let ink = if (theme_ink >> 8) & 0xFF > 0x70 {
        0xFF1F1D1C
    } else {
        theme_ink
    };
    let axis = fp::px(180.) as f32;
    let center = fp::px(347. - 29. * offset) as f32;
    let depth = 0.0016 / fp::px(1.) as f32;
    for step in [-1, 1, 0] {
        let (size, ink) = if step == 0 {
            (display.size, ink)
        } else {
            ((display.size * 0.40).round(), violet::mix(SKY_BLUE, ink, 0.45))
        };
        let value = wrap_tempo(bpm as i32 + step).to_string();
        let mut contours = Vec::new();
        let mut cursor = 0.;
        let mut bounds = [f32::INFINITY, f32::NEG_INFINITY];
        let scale = fp::px(size) as f32 / 1000.;
        for byte in value.bytes() {
            let digit = &tempo_digits::DIGITS[(byte - b'0') as usize];
            for &outline in digit.contours {
                let contour: Vec<_> = outline.iter().map(|&[x, y]| {
                    let x = cursor + x as f32;
                    bounds[0] = bounds[0].min(x);
                    bounds[1] = bounds[1].max(x);
                    [x, y as f32]
                }).collect();
                contours.push(contour);
            }
            cursor += digit.advance + 1000. * display.tracking_em;
        }
        let mid_x = (bounds[0] + bounds[1]) / 2.;
        let row = fp::px(80. * step as f32) as f32;
        let mut edges = Vec::new();
        for contour in contours {
            // Transform the outline before computing pixel coverage on the screen.
            let projected: Vec<_> = contour.into_iter().map(|[x, y]| {
                let y = row + (350. - y) * scale;
                let perspective = 1. / (1. - depth * y);
                [axis + (x - mid_x) * scale * perspective, center + 0.82 * y * perspective]
            }).collect();
            for (from, to) in projected.iter().zip(projected.iter().cycle().skip(1)) {
                edges.push([*from, *to]);
            }
        }
        fill_outline(cv, &edges, ink);
    }
}

fn draw_swing(cv: &mut Canvas, angle: f32) {
    let center_x = fp::px(180.) as f32;
    let center_y = fp::px(482.) as f32;
    let inner = fp::px(64.) as f32;
    let outer = fp::px(90.) as f32;
    let (sin, cos) = angle.sin_cos();
    cv.line(
        center_x + inner * sin,
        center_y + inner * cos,
        center_x + outer * sin,
        center_y + outer * cos,
        fp::px(3.) as f32,
        fp::b().accent,
    );
}

pub(super) fn run() {
    let mut screen = Screen::open().expect("screen");
    let events = violet::events().expect("events");
    let mut cv = screen.canvas();
    fp::refresh();
    let mut settings = Settings::default();
    let mut player: Option<Player> = None;
    let mut gesture: Option<Gesture> = None;
    let mut last_beat = None;
    let mut offset = 0.;
    let mut settling: Option<(Instant, f32)> = None;
    let mut right = true;
    let mut drawn_angle = None;
    let swing_area = fp::bounds(102., 515., 156., 63.);
    let mut dirty = true;
    loop {
        if let Some((started, initial_offset)) = settling {
            let progress = (started.elapsed().as_secs_f32() / SETTLE_TIME.as_secs_f32()).min(1.);
            offset = initial_offset * (1. - progress).powi(3);
            dirty = true;
            if progress == 1. {
                settling = None;
            }
        }
        if let Some(active) = &player {
            if matches!(active.done.try_recv(), Err(TryRecvError::Empty)) {
                for beat in active.beats.try_iter() {
                    right = !right;
                    last_beat = Some(beat);
                }
            } else {
                player = None;
                last_beat = None;
            }
        }
        let angle = last_beat.map(|beat| {
            let playing_bpm = gesture.as_ref().map_or(settings.bpm, |drag| drag.bpm);
            let progress = (beat.elapsed().as_secs_f32() * playing_bpm as f32 / 60.).min(1.);
            let endpoint = if right { SWING_ANGLE } else { -SWING_ANGLE };
            endpoint * (std::f32::consts::PI * progress).cos()
        });
        if dirty {
            draw_wheel(&mut cv, settings.bpm, offset);
            if let Some(angle) = angle {
                draw_swing(&mut cv, angle);
            }
            screen.show_all(&cv);
            dirty = false;
            drawn_angle = angle;
        } else if angle != drawn_angle {
            cv.set_clip(swing_area);
            cv.fill(swing_area, SKY_BLUE);
            if let Some(angle) = angle {
                draw_swing(&mut cv, angle);
            }
            cv.reset_clip();
            screen.show(&cv, swing_area);
            drawn_angle = angle;
        }
        let timeout = if player.is_some() || settling.is_some() { 16 } else { 80 };
        let event = match events.recv_timeout(Duration::from_millis(timeout)) {
            Ok(event) => event,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(_) => return,
        };
        match event.kind {
            device::LIFECYCLE => match event.value {
                device::QUIT => return,
                device::FOCUS_LOST => {
                    gesture = None;
                    player = None;
                    last_beat = None;
                    offset = 0.;
                    settling = None;
                    drawn_angle = None;
                    dirty = false;
                }
                device::FOCUS_GAINED => {
                    fp::refresh();
                    dirty = true;
                }
                _ => {}
            },
            device::TOUCH_DOWN => {
                let (x, y, w, h) = WHEEL_AREA;
                let on_wheel = fp::bounds(x, y, w, h).contains(event.x, event.y);
                if on_wheel {
                    settling = None;
                }
                gesture = Some(Gesture {
                    x: event.x,
                    y: event.y,
                    bpm: settings.bpm,
                    offset,
                    moved: false,
                    on_wheel,
                });
            }
            device::TOUCH_MOVE => {
                if let Some(drag) = &mut gesture {
                    let old_bpm = settings.bpm;
                    let next_offset = drag.update(event.x, event.y, &mut settings.bpm);
                    if drag.on_wheel && drag.moved {
                        dirty |= old_bpm != settings.bpm || offset != next_offset;
                        offset = next_offset;
                    }
                }
            }
            device::TOUCH_UP => {
                if let Some(mut drag) = gesture.take() {
                    let final_offset = drag.update(event.x, event.y, &mut settings.bpm);
                    if drag.on_wheel {
                        if drag.moved {
                            offset = final_offset;
                        }
                        settling = (offset != 0.).then(|| (Instant::now(), offset));
                    }
                    if !drag.moved {
                        last_beat = None;
                        if player.take().is_none() {
                            right = true;
                            player = Some(Player::start(settings));
                        }
                    } else if settings.bpm != drag.bpm && player.take().is_some() {
                        last_beat = None;
                        right = true;
                        player = Some(Player::start(settings));
                    }
                    dirty = true;
                }
            }
            _ => {}
        }
    }
}
