mod game;
mod scene;

use game::{Cue, Game, Mode, STEP};
use std::io::Write;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};
use violet::{device, Screen};

const SAVE: &str = "/data/windowseat";

// A plucked pentatonic scale for consecutive edge jumps, a quick rising
// whistle on launch, and a muted low impact for ordinary landings.
fn sound(cue: Cue) -> Vec<u8> {
    use std::f32::consts::TAU;
    let (freq, slide, seconds, level) = match cue {
        Cue::Jump => (385., 1370., 0.115, 2790.),
        Cue::Land => (160., -440., 0.075, 2500.),
        Cue::Perfect(n) => (
            [523.25, 587.33, 659.26, 784., 880., 1046.5][(n as usize - 1) % 6],
            0.,
            0.29,
            3650.,
        ),
        Cue::Miss => (310., -345., 0.34, 3300.),
    };
    let frames = (48000. * seconds) as usize;
    let mut pcm = Vec::with_capacity(frames * 4);
    for i in 0..frames {
        let t = i as f32 / 48000.;
        let phase = TAU * t * (freq + t * slide);
        let env = (t * 180.).min(1.) * (1. - t / seconds).powi(2);
        let a = phase.sin() + 0.28 * (2.01 * phase).sin() + 0.10 * (3.02 * phase).sin();
        let s = ((a * env * level) as i16).to_le_bytes();
        pcm.extend_from_slice(&[s[0], s[1], s[0], s[1]]);
    }
    pcm
}
fn audio() -> mpsc::SyncSender<Cue> {
    let (tx, rx) = mpsc::sync_channel(2);
    let _ = std::thread::Builder::new()
        .name("chimes".into())
        .spawn(move || {
            let mut file = None;
            loop {
                let cue = if file.is_some() {
                    match rx.recv_timeout(Duration::from_millis(1600)) {
                        Ok(c) => c,
                        Err(RecvTimeoutError::Timeout) => {
                            file = None;
                            continue;
                        }
                        Err(_) => break,
                    }
                } else if let Ok(c) = rx.recv() {
                    c
                } else {
                    break;
                };
                if file.is_none() {
                    file = std::fs::OpenOptions::new()
                        .write(true)
                        .open("/dev/violet/audio")
                        .ok();
                }
                if let Some(out) = file.as_mut() {
                    for chunk in sound(cue).chunks(8192) {
                        if out.write_all(chunk).is_err() {
                            file = None;
                            break;
                        }
                    }
                }
            }
        });
    tx
}
fn main() -> std::io::Result<()> {
    let mut screen = Screen::open()?;
    let mut c = screen.canvas();
    let events = violet::events()?;
    let mut art = scene::Art::load();
    let best = std::fs::read_to_string(SAVE)
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let mut game = Game::new(best, device::monotonic_us() as u32);
    let audio = audio();
    let mut focused = true;
    let mut last = Instant::now();
    let mut remainder = 0.;
    let mut wait = Duration::ZERO;
    loop {
        let first = match events.recv_timeout(wait) {
            Ok(e) => Some(e),
            Err(RecvTimeoutError::Timeout) => None,
            Err(_) => break,
        };
        let now = Instant::now();
        let dt = now.duration_since(last).as_secs_f32().min(0.075);
        last = now;
        if focused {
            remainder += dt;
            while remainder >= STEP {
                game.step();
                remainder -= STEP;
            }
        }
        if let Some(Cue::Miss) = game.cue {
            if game.record {
                if let Err(e) = std::fs::write(SAVE, game.best.to_string()) {
                    eprintln!("Window Seat: saving best distance failed: {e}");
                }
            }
        }
        for e in first.into_iter().chain(events.try_iter()) {
            match e.kind {
                device::LIFECYCLE => match e.value {
                    device::FOCUS_LOST => {
                        focused = false;
                        game.pause();
                    }
                    device::FOCUS_GAINED => focused = true,
                    device::QUIT => return Ok(()),
                    _ => {}
                },
                device::TOUCH_DOWN if focused && e.y < 1488 => game.tap(),
                _ => {}
            }
        }
        if let Some(cue) = game.cue.take() {
            if focused {
                let _ = audio.try_send(cue);
                violet::haptic(match cue {
                    Cue::Jump => "press",
                    Cue::Land => "tick",
                    Cue::Perfect(_) => "success",
                    Cue::Miss => "warning",
                });
            }
        }
        if !focused {
            wait = Duration::from_secs(60);
            continue;
        }
        screen.begin_frame();
        art.draw(&mut c, &game);
        screen.show_all(&c);
        wait = match game.mode {
            Mode::Running => screen
                .vsync_due()
                .unwrap_or_else(|| Duration::from_micros(16667).saturating_sub(now.elapsed())),
            Mode::Paused => Duration::from_secs(60),
            _ => Duration::from_millis(42).saturating_sub(now.elapsed()),
        };
    }
    Ok(())
}
