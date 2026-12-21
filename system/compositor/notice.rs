//! A system notification is a short-lived way back to an item. The current
//! app stays interactive outside it. Display owns the visual queue and touch
//! claims. Only the Open Runtime knows how to find the sending application.
use super::{trusted, ui, Hardware, Pen, Rect, BAND_H, W};
use crate::protocol::*;

#[path = "notice_motion.rs"]
mod motion;
#[path = "notice_view.rs"]
mod view;

use motion::{Action, Motion};
use view::{Frame, Layout};

const TIMEOUT: u64 = 5_000_000_000;
const READING: u64 = 12_000_000_000;

#[derive(Clone, Copy)]
struct Note {
    pid: u32,
    route: [u8; 8],
    title: [u8; 20],
    text: [u8; 80],
    mark: [u8; 12],
    installed: bool,
    large: bool,
    count: u8,
}

#[derive(Default)]
pub struct Notices {
    active: Option<Note>,
    waiting: [Option<Note>; 7],
    motion: Motion,
    layout: Layout,
    pub frame: Frame,
    pub printed: Frame,
    remaining: u64,
    clock: u64,
    staged: Option<(u32, [u8; 80], u32)>,
    open: Option<(u32, [u8; 8])>,
    feedback: u32,
}

// The guest runs one Display per address space, on a guarded two-page
// stack. Keep both frame descriptions and the bounded queue off that stack.
// Each host test world instead owns an independent allocation.
#[cfg(target_os = "none")]
pub type Store = &'static mut Notices;
#[cfg(not(target_os = "none"))]
pub type Store = Box<Notices>;

#[cfg(not(target_os = "none"))]
pub fn store() -> Store {
    Box::default()
}

#[cfg(target_os = "none")]
pub fn store() -> Store {
    use core::sync::atomic::{AtomicBool, Ordering};
    static TAKEN: AtomicBool = AtomicBool::new(false);
    static mut STORAGE: core::mem::MaybeUninit<Notices> = core::mem::MaybeUninit::uninit();
    assert!(!TAKEN.swap(true, Ordering::Relaxed));
    // SAFETY: only the first caller can reach this write or take a reference.
    unsafe { (*core::ptr::addr_of_mut!(STORAGE)).write(Notices::default()) }
}

impl Notices {
    pub fn clear(&mut self) {
        if self.active.is_none() && self.staged.is_none() && self.events() == 0 && self.printed.rect.is_empty() {
            return;
        }
        self.active = None;
        self.waiting.fill(None);
        self.staged = None;
        self.feedback = 0;
        self.open = None;
        self.motion = Motion::default();
        self.layout = Layout::default();
        self.frame = Frame::default();
        self.printed = Frame::default();
    }

    pub fn request(&mut self, m: &Message, now: u64) -> Message {
        if m.value == 0 {
            return Message::error(INVALID);
        }
        // Two 40-byte body fragments followed by an atomic header. A lock,
        // wrong sender, missing fragment or out-of-order write aborts staging.
        if m.key == SCREEN_NOTICE_TEXT {
            if m.arg == 0 {
                self.staged = Some((m.value, [0; 80], 0));
            }
            if let Some((pid, bytes, next)) = &mut self.staged {
                if *pid == m.value && m.arg < 2 && m.arg == *next {
                    let at = m.arg as usize * 40;
                    bytes[at..at + 32].copy_from_slice(&m.data);
                    bytes[at + 32..at + 40].copy_from_slice(&m.tail);
                    *next += 1;
                    return Message::result(0);
                }
            }
        } else if let Some((pid, text, 2)) = self.staged.take() {
            if pid == m.value {
                let note = Note {
                    pid,
                    text,
                    route: m.tail,
                    installed: m.arg & 1 != 0,
                    large: m.arg & 2 != 0,
                    title: m.data[..20].try_into().unwrap(),
                    mark: m.data[20..].try_into().unwrap(),
                    count: 1,
                };
                self.push(note, now);
                return Message::result(0);
            }
        }
        self.staged = None;
        Message::error(INVALID)
    }

    fn show(&mut self, note: Note, now: u64) {
        self.layout = Layout::new(&note);
        self.active = Some(note);
        self.motion = Motion::enter(now, self.layout.compact());
        self.clock = now;
        self.remaining = TIMEOUT;
    }

    fn push(&mut self, mut note: Note, now: u64) {
        let Some(front) = self.active else { return self.show(note, now) };
        // Never retarget a press or change the contents someone is reading.
        if front.pid == note.pid
            && !self.motion.captured()
            && !self.motion.expanded
            && !self.motion.leaving
            && !self.waiting.iter().flatten().any(|n| n.pid == note.pid)
        {
            note.count = front.count.saturating_add(1);
            self.layout = Layout::new(&note);
            self.active = Some(note);
            // A noisy sender cannot starve other apps indefinitely.
            if self.waiting[0].is_none() {
                self.remaining = TIMEOUT;
            }
            return;
        }
        for entry in &mut self.waiting {
            if let Some(other) = entry {
                if other.pid != note.pid {
                    continue;
                }
                note.count = other.count.saturating_add(1);
            }
            *entry = Some(note);
            return;
        }
        // Preserve the oldest waiting groups. The full history has its own
        // eight-entry bound in sysui::Notes.
        *self.waiting.last_mut().unwrap() = Some(note);
    }

    pub fn active(&self) -> bool {
        self.active.is_some()
    }
    pub fn bounds(&self) -> Rect {
        self.frame.rect.bound(&self.printed.rect)
    }

    fn act(&mut self, a: Action) {
        match a {
            Action::Expand => {
                self.remaining = READING;
                self.feedback = EV_NOTICE_HOLD;
            }
            Action::Open | Action::Dismiss => {
                if a == Action::Open {
                    self.open = self.active.map(|n| (n.pid, n.route));
                }
                self.feedback = EV_NOTICE_COMMIT;
                self.motion.leave();
            }
            Action::None => {}
        }
    }

    pub fn events(&self) -> u32 {
        self.feedback | if self.open.is_some() { EV_NOTICE_OPEN } else { 0 }
    }

    pub fn reply(&mut self, r: &mut Message) {
        r.arg |= self.events();
        self.feedback = 0;
        if let Some((pid, route)) = self.open.take() {
            r.data[16..20].copy_from_slice(&pid.to_le_bytes());
            r.tail = route;
        }
    }

    fn account(&mut self, now: u64) {
        if !self.motion.captured() {
            self.remaining = self.remaining.saturating_sub(now.saturating_sub(self.clock));
        }
        self.clock = now;
    }

    pub fn touch(&mut self, fresh: bool, x: i32, y: i32, down: bool, now: u64) -> bool {
        let hit = self.printed.hit(x, y);
        if fresh && self.printed.rect.contains(x, y) {
            self.account(now);
            if self.active() && self.open.is_none() && !self.printed.rect.is_empty() {
                if self.remaining == 0 {
                    self.remaining = TIMEOUT;
                }
                self.motion.down(hit, x, y, now);
            }
            return true;
        }
        if !self.motion.captured() {
            return false;
        }
        self.account(now);
        let action = self.motion.touch(x, y, down, hit, now);
        self.act(action);
        true
    }

    pub fn advance(&mut self, now: u64, reduce: bool) -> bool {
        if self.active() {
            self.account(now);
            if self.remaining == 0 && !self.motion.captured() {
                self.motion.leave();
            }
            let h = self.layout.compact() + self.motion.extra() + 8;
            let a = self.motion.advance(now, h, self.layout.extra(), reduce);
            self.act(a);
            if self.motion.gone(h) {
                self.active = None;
                if let Some(next) = self.waiting[0].take() {
                    self.waiting.rotate_left(1);
                    self.show(next, now);
                    self.motion.advance(now, self.layout.compact(), self.layout.extra(), reduce);
                }
            }
        }
        let frame = if self.active() {
            Frame::new(self.layout, &self.motion)
        } else {
            Frame::default()
        };
        let changed = self.frame != frame;
        self.frame = frame;
        changed
    }
}
