//! PCM, volume and headset controls over the Bluetooth tick. Audio owns
//! the output switch. A loss closes existing writers first, then requests
//! Audio to discard the private mix before it starts the local device.
use super::proto::*;
use crate::protocol::Message;

#[path = "../../services/audio/wireless.rs"]
pub mod wireless;
use wireless::{Clock, Link};

pub struct Relay {
    pub link: Option<Link>,
    clock: Clock,
    flags: u32,
    offered: u32,
    /// Last local level advertised. The remote side's own changes are
    /// acknowledged here without echoing them back quantized to 16 steps.
    sent: Option<u32>,
    remote: Option<u32>,
    seen: Option<u32>,
    output: Option<u32>,
    key: u8,
}

impl Relay {
    pub const fn new() -> Self {
        Self {
            link: None, clock: Clock::new(), flags: 0, offered: 0,
            sent: None, remote: None, seen: None, output: None, key: 0,
        }
    }
    pub fn active(&self) -> bool {
        self.flags & AUDIO_ACTIVE != 0
    }
    pub fn offer(&mut self, mut request: Message, now: u64, window: &mut [u8]) -> Message {
        self.offered = 0;
        let Some(link) = self.link.filter(|_| self.active()) else { return request };
        let n = self.clock.due(now, AUDIO_FRAMES);
        self.offered = link.copy(window, n);
        request.arg = self.offered * 4;
        let level = link.level();
        if self.sent != Some(level) {
            self.sent = Some(level);
            if self.remote != Some(level) {
                request.key = level + 1;
            }
            self.remote = None;
        }
        with_words(request, &[link.gain()])
    }
    pub fn answer(&mut self, flags: u32, taken: u32, key: u8) {
        let n = taken.min(self.offered);
        if let Some(link) = self.link {
            if n > 0 {
                link.retire(n);
            }
        }
        self.clock.retire(self.offered, n);
        self.offered = 0;
        if flags & AUDIO_ACTIVE == 0 || (flags ^ self.flags) & AUDIO_ABSOLUTE != 0 {
            self.sent = None;
            self.remote = None;
        }
        self.flags = flags;
        self.key = key;
    }
    pub fn lost(&self, link: Link) -> bool {
        !self.active() && self.flags & AUDIO_LOCAL == 0 && link.requested() & 3 == wireless::HEADSET
    }
    pub fn dispatch(&mut self, mut event: impl FnMut(u16, u32)) {
        let Some(link) = self.link else { return };
        let lost = self.lost(link);
        if lost {
            // Even a player that ignores or misses this event cannot leak
            // previously queued PCM to the local speaker.
            event(0, link.requested());
        }
        link.select(self.active(), lost);
        let output = link.output();
        if self.output != Some(output) {
            self.output = Some(output);
            event(2, output);
        }
        let level = link.level();
        if self.seen != Some(level) {
            self.seen = Some(level);
            event(1, level);
        }
        if !self.active() {
            self.key = 0;
            return;
        }
        match core::mem::take(&mut self.key) {
            op @ (0x44 | 0x46 | 0x4b | 0x4c) => event(u16::from(op), 0),
            0x41 => link.set_remote((self.remote.unwrap_or(level) + 1).min(15)),
            0x42 => link.set_remote(self.remote.unwrap_or(level).saturating_sub(1)),
            absolute @ 0x80..=0xff => {
                let v = from_remote(absolute & 0x7f);
                if v != level {
                    self.remote = Some(v);
                    link.set_remote(v);
                }
            }
            _ => {}
        }
    }
}

#[cfg(target_os = "none")]
pub fn notify(rt: &mut super::super::Runtime, code: u16, value: u32) {
    use super::super::{abi, device::Kind, sys};
    // Only explicit media subscribers receive controls, including while
    // Music is in the background. Never synthesize foreground key presses.
    let mut player = None;
    for i in 0..rt.apps.len() {
        let Some(app) = &rt.apps[i] else { continue };
        let mut subscribed = false;
        for fd in app.fds.iter().flatten() {
            let mut file = fd.borrow_mut();
            let Kind::Audio { at, pending, media, interrupted, .. } = &mut file.kind else { continue };
            subscribed |= *media;
            if code == 0 && (*media || at.is_some() || !pending.is_empty()) {
                *at = None;
                pending.clear();
                *interrupted = value;
            }
        }
        if !subscribed { continue; }
        if code <= 2 {
            // Interruptions and volume changes concern every subscriber.
            let app = rt.apps[i].as_mut().unwrap();
            if code == 0 && app.events.len() == 256 {
                app.events.pop_front();
            }
            rt.event(i, abi::InputEvent { timestamp_us: sys::now_ns() / 1000, kind: abi::EVENT_MEDIA,
                code, value: value as i32, ..Default::default() });
        } else {
            player = player.max(Some((app.used_ns, i)));
        }
    }
    if let Some((_, i)) = player {
        rt.event(i, abi::InputEvent { timestamp_us: sys::now_ns() / 1000, kind: abi::EVENT_MEDIA,
            code, ..Default::default() });
    }
}
