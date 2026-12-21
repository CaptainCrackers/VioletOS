//! Touches, from Display. Display reads the touch controller first (Touch's
//! interrupt ring on the handset, which only Display maps; Touch itself when
//! asked to sample) and routes every report (system/compositor/server.rs):
//! the lock screen, the passcode pad, the prompts and the band keep theirs,
//! and this process is handed only those on its own rows. Touch signals
//! Display for each report it puts in the ring, and Display passes the
//! signal on to this process's notification (sys::TOUCH_BADGE) while nothing
//! of the system covers its rows, so a touch reaches the app in front
//! without a poll. Under the lock screen, the pad or a prompt it is not
//! woken, and `down` stays false.
use super::sys;
use crate::protocol::*;

/// A report as Display hands it over: x, y, down, and `cancel`: a lift Display owes this process
/// for a contact it took away under it (the agent's liquid covering its rows: server.rs
/// `lift_owed`). That is not the finger's release, and nothing is decided by it (device.rs
/// `touch_lost`): a window held from the bottom edge goes back, never home. Last, the primary
/// contact's multi-touch slot, where Display names it.
pub type Report = (i32, i32, bool, bool, Option<u8>);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MultiSlot {
    pub id: u8,
    pub x: i32,
    pub y: i32,
    pub down: bool,
    pub ev: u8,
    pub p: u8,
}

#[derive(Default)]
pub struct Ring {
    /// Display says Touch's interrupt ring runs (handset).
    live: bool,
    /// A finger is on the glass (as Display last said).
    pub down: bool,
    /// Display says multi-touch slots are active or transitioning.
    pub multi: bool,
    /// One complete frame was consumed. Read its slots before asking for another.
    pub framed: bool,
    /// When the last report arrived.
    pub last_ns: u64,
    /// When Touch was last asked to sample (the watchdog's liveness poll).
    pub polled_ns: u64,
    /// Touch signalled since the reports were last asked for.
    pub signalled: bool,
}

impl Ring {
    pub fn live(&self) -> bool {
        self.live
    }

    fn note_status(&mut self, value: u32) {
        super::trusted_ui::note_word(value);
        self.live = value & ST_RING != 0;
        self.down = value & ST_DOWN != 0;
        self.multi = value & ST_MULTI != 0;
    }

    /// Like `take`, plus unpacked hardware sample times in monotonic ns (`0` if unavailable).
    pub fn take_timed(&mut self, sample: bool, now_ns: u64) -> ([Report; TOUCH_REPORTS], [u64; TOUCH_REPORTS], usize) {
        let mut out = [(0, 0, false, false, None); TOUCH_REPORTS];
        let mut hw_ns = [0u64; TOUCH_REPORTS];
        let r = Message::new(EXECUTE, SCREEN_TOUCH, sample as u32 * TOUCH_SAMPLE).call(sys::SLOT_DISPLAY);
        self.signalled = false;
        self.framed = r.op == OK && r.value & ST_TOUCH_FRAME != 0;
        self.note_status(r.value);
        if sample {
            self.polled_ns = now_ns;
        }
        if r.op != OK {
            return (out, hw_ns, 0);
        }
        let text = r.text();
        let n = (r.arg as usize & 0xf).min(TOUCH_REPORTS);
        for (k, o) in out.iter_mut().enumerate().take(n) {
            let b = &text[k * 6..k * 6 + 6];
            // (b[5]: protocol.rs REPORT_CANCELLED; 0x80 | slot, the primary contact's slot)
            let slot_id = (b[5] & 0x80 != 0).then_some(b[5] & 0x0f);
            *o = (u16::from_le_bytes([b[0], b[1]]) as i32, u16::from_le_bytes([b[2], b[3]]) as i32, b[4] != 0, b[4] == 0 && b[5] & REPORT_CANCELLED != 0, slot_id);
        }
        if n > 0 {
            let mut times_us = [0u64; TOUCH_REPORTS];
            if unpack_touch_times(n, r.key, r.arg, &r.tail[4..8], now_ns / 1000, &mut times_us) {
                for k in 0..n {
                    hw_ns[k] = times_us[k].saturating_mul(1000);
                }
                self.last_ns = hw_ns[n - 1];
            } else {
                self.last_ns = now_ns;
            }
        }
        (out, hw_ns, n)
    }

    /// The reports Display has for this process (`sample`: and the
    /// controller's state now), in order: x, y, down, cancel, primary slot (`Report`).
    pub fn take(&mut self, sample: bool) -> ([Report; TOUCH_REPORTS], usize) {
        let (out, _, n) = self.take_timed(sample, sys::now_ns());
        (out, n)
    }

    /// Fetch cached Open-owned multi-touch slots from Display (only called when `self.multi` is true;
    /// zero extra controller SPI reads).
    pub fn take_slots(&mut self) -> ([MultiSlot; TOUCH_SLOTS], usize) {
        let mut out = [MultiSlot::default(); TOUCH_SLOTS];
        let r = Message::new(EXECUTE, SCREEN_TOUCH_SLOTS, 0).call(sys::SLOT_DISPLAY);
        self.note_status(r.value);
        if r.op != OK {
            return (out, 0);
        }
        let text = r.text();
        let n = (r.arg as usize & 0xff).min(TOUCH_SLOTS);
        for (k, o) in out.iter_mut().enumerate().take(n) {
            let b = &text[k * 6..k * 6 + 6];
            *o = MultiSlot {
                x: u16::from_le_bytes([b[0], b[1]]) as i32,
                y: u16::from_le_bytes([b[2], b[3]]) as i32,
                id: b[4],
                down: b[5] & 1 != 0,
                ev: (b[5] >> 1) & 7,
                p: b[5] & 0xf0,
            };
        }
        let stamp = u64::from(r.key) | (u64::from(u32::from_le_bytes(r.tail[4..8].try_into().unwrap())) << 32);
        self.last_ns = self.last_ns.max(if stamp == 0 { sys::now_ns() } else { stamp });
        (out, n)
    }
}

/// "ring=live" (or "ring=off"), for the frames report.
pub fn describe(ring: &Ring) -> alloc::string::String {
    alloc::string::String::from(if ring.live() { "ring=live" } else { "ring=off" })
}
