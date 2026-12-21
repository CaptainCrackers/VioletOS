//! The two applications' common loop: read where the handset is once a second, move what
//! moves, draw when something changed, and hand every touch to the screen in front.
use super::compass::Compass;
use super::maps::Maps;
use std::sync::mpsc::RecvTimeoutError;
use std::time::{Duration, Instant};
use violet::{device, keyboard, Fonts, Screen};

/// One frame while something moves.

enum View {
    Maps(Box<Maps>),
    Compass(Box<Compass>),
}

pub fn run(compass: bool) {
    let mut screen = Screen::open().expect("display");
    let input = violet::events().expect("input");
    if !compass { device::enable_multitouch(); }
    let mut cv = screen.canvas();
    let old = Fonts::load();
    let mut view = if compass { View::Compass(Box::new(Compass::new())) } else { View::Maps(Box::new(Maps::new())) };
    let mut active = true;
    let mut next = Instant::now();
    let mut dirty = true;
    println!("{}: ready", if compass { "compass" } else { "maps" });
    loop {
        let now = Instant::now();
        let mut moving = false;
        if active {
            if now >= next {
                dirty |= match &mut view {
                    View::Maps(maps) => maps.poll(),
                    View::Compass(compass) => compass.poll(),
                };
                next = now + Duration::from_secs(1);
            }
            moving = match &mut view {
                View::Maps(maps) => maps.tick() | maps.advance(now),
                View::Compass(compass) => compass.advance(now),
            };
            if dirty || moving {
                match &mut view {
                    View::Maps(maps) => maps.draw(&mut cv, &old),
                    View::Compass(compass) => compass.draw(&mut cv),
                }
                screen.show_all(&cv);
                dirty = false;
            }
        }
        let mut wait = next.saturating_duration_since(Instant::now());
        if let View::Maps(maps) = &view {
            if let Some(at) = maps.wake() {
                wait = wait.min(at.saturating_duration_since(Instant::now()));
            }
        }
        let first = if !active {
            match input.recv() {
                Ok(event) => event,
                Err(_) => break,
            }
        } else {
            match input.recv_timeout(if moving { violet::frame::due() } else { wait }) {
                Ok(event) => event,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(_) => break,
            }
        };
        // every touch that has come in by now, before the next picture is drawn
        let mut event = Some(first);
        while let Some(evt) = event {
            event = input.try_recv().ok();
            if evt.kind == device::LIFECYCLE {
                if evt.value == device::FOCUS_LOST {
                    active = false;
                    match &mut view {
                        View::Maps(maps) => maps.leave(),
                        View::Compass(compass) => compass.leave(),
                    }
                }
                if evt.focus_gained() {
                    match &mut view {
                        View::Maps(maps) => maps.arrive(),
                        View::Compass(compass) => compass.arrive(),
                    }
                    active = true;
                    dirty = true;
                    next = Instant::now();
                }
                continue;
            }
            if !active || evt.mirrored() {
                continue;
            }
            let (x, y) = (evt.x as f32 / 2.0, evt.y as f32 / 2.0);
            let at = Instant::now();
            match (&mut view, evt.kind) {
                (View::Maps(maps), device::MT_DOWN | device::MT_MOVE | device::MT_UP) => {
                    dirty |= maps.contact(&evt, at);
                    continue;
                }
                (View::Maps(maps), device::TOUCH_CANCEL) => maps.cancel(at),
                (View::Maps(maps), device::TOUCH_DOWN) => maps.down(x, y, at),
                (View::Maps(maps), device::TOUCH_MOVE) => maps.moved(x, y, at),
                (View::Maps(maps), device::TOUCH_UP) => maps.up(x, y, at),
                (View::Compass(compass), device::TOUCH_DOWN) => compass.down(x, y),
                (View::Compass(compass), device::TOUCH_MOVE) => compass.moved(x, y, at),
                (View::Compass(compass), device::TOUCH_UP) => compass.up(at),
                (View::Maps(maps), _) => {
                    if let Some(key) = keyboard::from_event(&evt) {
                        maps.typed(key);
                    }
                }
                _ => continue,
            }
            dirty = true;
        }
    }
}
