//! AArch64 Audio → Open Runtime relay. Bluetooth never maps microphone,
//! playback or device pages. Audio fills this separate, bounded stereo ring
//! after its normal source selection. The Open Runtime sends it over the
//! existing Bluetooth service window, retiring only frames the service took.
#![allow(dead_code)] // Producer and consumer each build one half.
use core::sync::atomic::{fence, Ordering};

// Unused words in the PCM1 header, before CAPTURE_WANTED (16).
const REQUEST: usize = 5;
const ACK: usize = 6;
const WRITTEN: usize = 7;
const READ: usize = 8;
const LEVEL: usize = 9;
const REMOTE: usize = 10;
const GAIN: usize = 11;
const JACK: usize = 12;
/// After the header, 16 PCM pages and 8 microphone pages.
const OFFSET: usize = 25 * 4096;
pub const FRAMES: u32 = 4096;
pub const LOCAL: u32 = 0;
pub const HEADSET: u32 = 1;
/// Lose the private queue before returning to the local output.
pub const DISCARD: u32 = 2;

#[derive(Clone, Copy)]
pub struct Link(*mut u32);
impl Link {
    /// `header` points to the PCM1 header and the full mapping above.
    pub const unsafe fn new(header: *mut u32) -> Self {
        Self(header)
    }
    fn get(self, word: usize) -> u32 {
        let v = unsafe { self.0.add(word).read_volatile() };
        fence(Ordering::Acquire);
        v
    }
    fn set(self, word: usize, value: u32) {
        fence(Ordering::Release);
        unsafe { self.0.add(word).write_volatile(value) }
    }
    fn slot(self, cursor: u32) -> *mut [i16; 2] {
        unsafe { self.0.byte_add(OFFSET).cast::<[i16; 2]>().add((cursor % FRAMES) as usize) }
    }
    pub fn requested(self) -> u32 {
        self.get(REQUEST)
    }
    pub fn acknowledged(self) -> u32 {
        self.get(ACK)
    }
    /// Audio has stopped the previous sink. Reset the producer to the
    /// consumer head before inviting the next read, never replay a stale tail.
    pub fn acknowledge(self, request: u32) {
        self.set(WRITTEN, self.get(READ));
        self.set(ACK, request);
    }
    /// The Open Runtime calls this only after interrupting the old writers
    /// when `lost` is true. A quick reconnect cannot cancel a pending discard.
    pub fn select(self, active: bool, lost: bool) {
        let old = self.requested();
        if old & 3 == DISCARD && self.acknowledged() != old {
            return;
        }
        let new = if lost { DISCARD } else if active { HEADSET } else { LOCAL };
        if old & 3 != new {
            self.set(REQUEST, (old.wrapping_add(4) & !3) | new);
        }
    }
    pub fn plug(self, jack: bool) {
        self.set(JACK, jack as u32);
    }
    pub fn output(self) -> u32 {
        if self.acknowledged() & 3 == HEADSET { 2 } else { self.get(JACK).min(1) }
    }
    pub fn publish(self, level: u32, gain: i32) {
        self.set(GAIN, gain as u32);
        self.set(LEVEL, level);
    }
    pub fn level(self) -> u32 {
        self.get(LEVEL).min(15)
    }
    pub fn gain(self) -> u32 {
        self.get(GAIN).min(32767)
    }
    pub fn remote(self) -> u32 {
        self.get(REMOTE)
    }
    pub fn set_remote(self, level: u32) {
        self.set(REMOTE, (self.remote().wrapping_add(16) & !15) | level.min(15));
    }
    pub fn queued(self) -> u32 {
        self.get(WRITTEN).wrapping_sub(self.get(READ)).min(FRAMES)
    }
    /// Only Audio advances WRITTEN.
    pub fn write(self, count: u32, mut next: impl FnMut() -> [i16; 2]) -> u32 {
        let mut at = self.get(WRITTEN);
        let n = count.min(FRAMES - self.queued());
        for _ in 0..n {
            unsafe { self.slot(at).write_volatile(next()) };
            at = at.wrapping_add(1);
        }
        self.set(WRITTEN, at);
        n
    }
    /// Copy to the IPC window. Never expose old frames across a route change.
    pub fn copy(self, out: &mut [u8], limit: u32) -> u32 {
        let req = self.requested();
        if req & 3 != HEADSET || self.acknowledged() != req {
            return 0;
        }
        let at = self.get(READ);
        let n = self.queued().min(limit).min(out.len() as u32 / 4);
        for k in 0..n {
            let [l, r] = unsafe { self.slot(at.wrapping_add(k)).read_volatile() };
            let i = k as usize * 4;
            out[i..i + 2].copy_from_slice(&l.to_le_bytes());
            out[i + 2..i + 4].copy_from_slice(&r.to_le_bytes());
        }
        n
    }
    pub fn retire(self, frames: u32) {
        self.set(READ, self.get(READ).wrapping_add(frames));
    }
}

/// Pace by the source's 48 kHz clock. Keep fractional credit between polls,
/// bound catch-up after a stall and don't bank silence for the next track.
#[derive(Default)]
pub struct Clock {
    last_ns: u64,
    credit: u64,
}
impl Clock {
    pub const fn new() -> Self {
        Self { last_ns: 0, credit: 0 }
    }
    pub fn due(&mut self, now_ns: u64, limit: u32) -> u32 {
        let elapsed = now_ns.saturating_sub(self.last_ns).min(40_000_000);
        self.last_ns = now_ns;
        self.credit = (self.credit + elapsed * 48).min(40_000_000 * 48);
        limit.min((self.credit / 1_000_000) as u32)
    }
    pub fn retire(&mut self, offered: u32, taken: u32) {
        if offered == 0 {
            self.credit = 0;
        } else {
            self.credit = self.credit.saturating_sub(u64::from(taken) * 1_000_000);
        }
    }
}
