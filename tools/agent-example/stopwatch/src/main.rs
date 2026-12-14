//! Stopwatch: start, pause and reset, to the tenth of a second. The time is
//! kept in /data/NAME (this app's own name in /data: an app may keep files
//! only under its own name), so a paused watch survives a restart.
use std::time::{Duration, Instant};

use violet::faceplate::{self as fp, studio as st, Typography};
use violet::{Canvas, Rect, Screen, W};

const TITLE: &str = "Stopwatch";
const DIGITS: Rect = Rect::new(0, 520, W as i32, 820);
const START: Rect = Rect::new(32, 1120, 688, 1246);
const RESET: Rect = Rect::new(32, 1262, 688, 1388);
// Same 44 pt navigation control, icon and touch inset as Settings.
const BACK: Rect = Rect::new(16, 60, 144, 180);

#[derive(Clone, Copy, PartialEq)]
enum Action { Toggle, Reset, Back }

fn hit(x: i32, y: i32, confirming: bool) -> Option<Action> {
    if confirming && BACK.contains(x, y) { Some(Action::Back) }
    else if !confirming && START.contains(x, y) { Some(Action::Toggle) }
    else if RESET.contains(x, y) { Some(Action::Reset) }
    else { None }
}

fn header(c: &mut Canvas, fonts: &Typography, title: &str, detail: bool, pressed: bool) {
    st::name(c, fonts, &fonts.fit(fp::t().title, title, 240.0), st::NAME_TOP);
    if detail {
        let bg = if pressed { st::PRESSED } else { st::TILE };
        c.round_rect(st::rect(12.0, 38.0, 44.0, 44.0), st::KEY_RADIUS * fp::SCALE, bg);
        fp::icon(c, "chevron-left", 26.0, 52.0, 16.0, st::INK);
    }
}

#[derive(Default)]
struct Watch {
    base: Duration,
    since: Option<Instant>,
}

impl Watch {
    fn elapsed(&self) -> Duration {
        self.base + self.since.map_or(Duration::ZERO, |s| s.elapsed())
    }
}

/// /data/NAME, NAME being the app's: the program is /apps/NAME.
fn saved() -> String {
    let program = std::env::args().next().unwrap_or_default();
    format!("/data/{}", program.rsplit('/').next().filter(|n| !n.is_empty()).unwrap_or("stopwatch"))
}

fn load() -> Duration {
    let tenths = std::fs::read_to_string(saved()).ok().and_then(|s| s.trim().parse::<u64>().ok()).unwrap_or(0);
    Duration::from_millis(tenths * 100)
}

fn save(d: Duration) {
    if let Err(e) = std::fs::write(saved(), format!("{}\n", d.as_millis() / 100)) {
        println!("stopwatch: could not save: {e}");
    }
}

fn format(d: Duration) -> String {
    let t = d.as_millis() / 100;
    let s = t / 10;
    format!("{:02}:{:02}.{}", s / 60 % 100, s % 60, t % 10)
}

fn main() {
    let mut screen = Screen::open().expect("no screen");
    let events = violet::events().expect("no events");
    let fonts = Typography::load();
    let mut c = screen.canvas();
    let mut w = Watch { base: load(), since: None };
    println!("stopwatch: starting at {}", format(w.base));

    let draw_digits = |c: &mut Canvas, w: &Watch| {
        c.fill(DIGITS, st::GROUND);
        st::figure(c, &fonts, &format(w.elapsed()), "", 300.0);
    };
    let draw = |c: &mut Canvas, w: &Watch, confirming: bool, held: Option<Action>| {
        st::page(c);
        header(c, &fonts, if confirming { "Reset timer" } else { TITLE }, confirming, held == Some(Action::Back));
        let pressed = |action| if held == Some(action) { 1.0_f32 } else { 0.0 };
        if confirming {
            st::words_centred(c, &fonts, "Clear the elapsed time?", 180.0, 310.0, st::INK);
        } else {
            draw_digits(c, w);
            st::key(c, &fonts, 16.0, 560.0, 328.0, st::KEY_H, if w.since.is_some() { "Pause" } else { "Start" },
                    true, pressed(Action::Toggle), 0.0, |_, _, _, _, _| {});
        }
        st::key(c, &fonts, 16.0, 631.0, 328.0, st::KEY_H, "Reset", confirming,
                pressed(Action::Reset), 0.0, |_, _, _, _, _| {});
        fp::home_indicator(c);
    };
    let mut confirming = false;
    let mut held = None;
    draw(&mut c, &w, confirming, held);
    screen.show_all(&c);
    let mut shown = String::new();
    loop {
        // Tick every 50 ms while running; otherwise wait for a touch.
        let timeout = if w.since.is_some() { Duration::from_millis(50) } else { Duration::from_secs(3600) };
        match events.recv_timeout(timeout) {
            Ok(e) if e.focus_gained() => {
                held = None;
                draw(&mut c, &w, confirming, held);
                screen.show_all(&c);
            }
            Ok(e) if e.kind == violet::device::TOUCH_DOWN => {
                held = hit(e.x, e.y, confirming);
                draw(&mut c, &w, confirming, held);
                screen.show_all(&c);
            }
            Ok(e) if e.kind == violet::device::TOUCH_UP => {
                if hit(e.x, e.y, confirming) == held {
                    match held {
                        Some(Action::Back) => confirming = false,
                        Some(Action::Reset) if !confirming => confirming = true,
                        Some(Action::Reset) => {
                            w = Watch::default();
                            save(Duration::ZERO);
                            confirming = false;
                        }
                        Some(Action::Toggle) if w.since.is_some() => {
                            w.base = w.elapsed();
                            w.since = None;
                            save(w.base);
                        }
                        Some(Action::Toggle) => w.since = Some(Instant::now()),
                        None => {}
                    }
                }
                held = None;
                draw(&mut c, &w, confirming, held);
                screen.show_all(&c);
            }
            Ok(_) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(_) => return,
        }
        let s = format(w.elapsed());
        if !confirming && s != shown {
            shown = s;
            draw_digits(&mut c, &w);
            screen.show(&c, DIGITS);
        }
    }
}
