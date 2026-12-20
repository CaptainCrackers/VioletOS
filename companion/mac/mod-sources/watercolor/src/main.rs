mod paint;
mod palette;
use paint::{Painting, SHEET};
use std::sync::mpsc::RecvTimeoutError;
use std::time::{Duration, Instant};
use violet::{device::*, Event, Rect, Screen};

fn handle(event: Event, p: &mut Painting, open: &mut bool, front: &mut bool) -> bool {
    match event.kind {
        LIFECYCLE => match event.value {
            QUIT => return false,
            FOCUS_GAINED => {
                *front = true;
                p.dirty = SHEET;
            }
            FOCUS_LOST => {
                *front = false;
                p.lift();
            }
            LOW_MEMORY => p.release(),
            _ => {}
        },
        TOUCH_DOWN if *front => palette::down(p, open, event.x, event.y),
        TOUCH_MOVE if *front => p.moving(event.x, event.y),
        TOUCH_UP => p.lift(),
        _ => {}
    }
    true
}
fn main() {
    let mut screen = Screen::open().expect("surface");
    let mut c = screen.canvas();
    let events = violet::events().expect("events");
    let mut p = Painting::new();
    let mut front = true;
    let mut open = false;
    let mut next = Instant::now();
    loop {
        if front && p.is_wet() && Instant::now() >= next {
            p.settle();
            next = Instant::now() + Duration::from_millis(50);
        }
        if front && !p.dirty.is_empty() {
            let mut rect = p.dirty;
            if rect.touches(palette::OVERLAY) {
                rect = rect.union(palette::OVERLAY);
            }
            for y in rect.y0..rect.y1 {
                let row = y as usize * W;
                let range = row + rect.x0 as usize..row + rect.x1 as usize;
                c.px[range.clone()].copy_from_slice(&p.pixels[range]);
            }
            if rect.touches(palette::OVERLAY) {
                palette::draw(&mut c, &p, open);
            }
            screen.show(&c, rect);
            p.dirty = Rect::new(0, 0, 0, 0);
        }
        let wait = if front && p.is_wet() {
            next.saturating_duration_since(Instant::now())
        } else {
            Duration::from_secs(3600)
        };
        match events.recv_timeout(wait) {
            Ok(event) => {
                for e in std::iter::once(event).chain(events.try_iter().take(48)) {
                    if !handle(e, &mut p, &mut open, &mut front) {
                        return;
                    }
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(_) => return,
        }
    }
}
