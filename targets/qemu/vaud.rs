//! VSHM Audio ("VAUD") v1 shared-memory wire protocol and lock-free SPSC ring
//! helper for QEMU AArch64 (`PA 0x491A_0000..0x491C_FFFF`, 192 KiB).
//!
//! Pure arithmetic/atomics (`#![no_std]` compatible when included as a submodule
//! in `targets/qemu/audio.rs`, and standalone `rustc --test` on the host).

use core::sync::atomic::{fence, AtomicU32, AtomicU64, Ordering};

/// Guest virtual addresses mapped by `system/supervisor/supervisor.c` inside `AUDIO`
/// when `VM_AARCH64 && !defined(VIOLET_FOGONA)`.
pub const VAUD_H2G_VA: usize = 0x0910_0000; // PA 0x491A_0000 (4 KiB, RO to Audio)
pub const VAUD_G2H_VA: usize = 0x0910_4000; // PA 0x491A_4000 (4 KiB, RW to Audio)
pub const VAUD_RING_VA: usize = 0x0911_0000; // PA 0x491B_0000..0x491C_FFFF (128 KiB, RW to Audio)

/// Wire magics and version.
pub const VAUD_HOST_MAGIC: u32 = 0x4855_4156; // "VAUH" LE
pub const VAUD_GUEST_MAGIC: u32 = 0x4455_4156; // "VAUD" LE
pub const VAUD_VERSION: u32 = 1;

pub const VAUD_SAMPLE_RATE: u32 = 48_000;
pub const VAUD_CHANNELS: u32 = 2;
pub const VAUD_FMT_S16LE: u32 = 1;
pub const VAUD_RING_FRAMES: u32 = 32_768; // 128 KiB interleaved stereo S16LE (682.67 ms)
pub const VAUD_RING_MASK: u32 = VAUD_RING_FRAMES - 1;
pub const VAUD_LEAD_FRAMES: u64 = 1_440; // 30 ms nominal guest lead ahead of playback

/// `VaudHostHeader.host_flags` bits (written by Mac host).
pub const HOST_READY: u32 = 1 << 0;
pub const HOST_PLAYING: u32 = 1 << 1;
pub const HOST_MUTED: u32 = 1 << 2;
pub const HOST_SLEEPING: u32 = 1 << 3;
pub const HOST_PAUSED: u32 = 1 << 4;

/// `VaudGuestHeader.guest_flags` bits (written by Audio service).
pub const GUEST_OUTPUT_ON: u32 = 1 << 0;
pub const GUEST_STREAM_ACTIVE: u32 = 1 << 1;
pub const GUEST_HEADPHONES: u32 = 1 << 2;
pub const GUEST_SILENT: u32 = 1 << 3;

pub const SOUND_STREAM: u32 = 6;

/// Byte offsets within `VaudHostHeader` (`H2G`, 64 bytes at `0x491A_0000`).
pub const HOST_OFF_MAGIC: usize = 0x00;
pub const HOST_OFF_VERSION: usize = 0x04;
pub const HOST_OFF_SESSION_ID: usize = 0x08;
pub const HOST_OFF_READ_FRAME: usize = 0x10;
pub const HOST_OFF_GUEST_ACK: usize = 0x18;
pub const HOST_OFF_FLAGS: usize = 0x20;
pub const HOST_OFF_VOLUME_Q15: usize = 0x24;
pub const HOST_OFF_UNDERRUNS: usize = 0x28;
pub const HOST_OFF_OVERRUNS: usize = 0x2C;

/// Byte offsets within `VaudGuestHeader` (`G2H`, 80 bytes at `0x491A_4000`).
pub const GUEST_OFF_MAGIC: usize = 0x00;
pub const GUEST_OFF_VERSION: usize = 0x04;
pub const GUEST_OFF_SESSION_ID: usize = 0x08;
pub const GUEST_OFF_WRITE_FRAME: usize = 0x10;
pub const GUEST_OFF_LAST_NONZERO_FRAME: usize = 0x18;
pub const GUEST_OFF_SAMPLE_RATE: usize = 0x20;
pub const GUEST_OFF_CHANNELS: usize = 0x24;
pub const GUEST_OFF_FORMAT: usize = 0x28;
pub const GUEST_OFF_RING_FRAMES: usize = 0x2C;
pub const GUEST_OFF_FLAGS: usize = 0x30;
pub const GUEST_OFF_VOLUME: usize = 0x34;
pub const GUEST_OFF_SOUND: usize = 0x38;
pub const GUEST_OFF_SERIAL: usize = 0x3C;
pub const GUEST_OFF_NONZERO_EPOCH: usize = 0x40;
pub const GUEST_OFF_TARGET_LEAD: usize = 0x44;
pub const GUEST_OFF_WRITE_TICKS: usize = 0x48;

#[repr(C, align(8))]
pub struct VaudHostHeader {
    pub magic: u32,
    pub version: u32,
    pub host_session_id: u64,
    pub read_frame: u64,
    pub guest_session_ack: u64,
    pub host_flags: u32,
    pub host_volume_q15: u32,
    pub host_underruns: u32,
    pub host_overruns: u32,
    pub reserved: [u32; 4],
}

#[repr(C, align(8))]
pub struct VaudGuestHeader {
    pub magic: u32,
    pub version: u32,
    pub guest_session_id: u64,
    pub write_frame: u64,
    pub last_nonzero_frame: u64,
    pub sample_rate: u32,
    pub channels: u32,
    pub format: u32,
    pub ring_frames: u32,
    pub guest_flags: u32,
    pub guest_volume: u32,
    pub active_sound: u32,
    pub guest_serial: u32,
    pub nonzero_epoch: u32,
    pub target_lead_frames: u32,
    pub guest_write_ticks: u64,
}

#[inline]
unsafe fn load_u32(base: *const u8, off: usize, order: Ordering) -> u32 {
    (*AtomicU32::from_ptr(base.add(off) as *mut u32)).load(order)
}

#[inline]
unsafe fn load_u64(base: *const u8, off: usize, order: Ordering) -> u64 {
    (*AtomicU64::from_ptr(base.add(off) as *mut u64)).load(order)
}

#[inline]
unsafe fn store_u32(base: *mut u8, off: usize, v: u32, order: Ordering) {
    (*AtomicU32::from_ptr(base.add(off) as *mut u32)).store(v, order)
}

#[inline]
unsafe fn store_u64(base: *mut u8, off: usize, v: u64, order: Ordering) {
    (*AtomicU64::from_ptr(base.add(off) as *mut u64)).store(v, order)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HostSnapshot {
    pub flags: u32,
    pub session_id: u64,
    pub read_frame: u64,
    pub guest_session_ack: u64,
}

pub struct VaudState {
    host: *const u8,
    guest: *mut u8,
    ring: *mut [i16; 2],
    pub guest_session_id: u64,
    pub write_frame: u64,
    pub last_nonzero_frame: u64,
    pub paced_written: u64,
    pub nonzero_epoch: u32,
    pub guest_flags: u32,
    pub guest_volume: u32,
    pub active_sound: u32,
    pub guest_serial: u32,
    pub silent_suppressed: bool,
}

impl VaudState {
    pub const fn empty() -> Self {
        Self {
            host: core::ptr::null(),
            guest: core::ptr::null_mut(),
            ring: core::ptr::null_mut(),
            guest_session_id: 0,
            write_frame: 0,
            last_nonzero_frame: 0,
            paced_written: 0,
            nonzero_epoch: 0,
            guest_flags: 0,
            guest_volume: 0,
            active_sound: 0,
            guest_serial: 0,
            silent_suppressed: false,
        }
    }

    /// Initialize shared VAUD headers and zero the 128 KiB playback ring.
    /// Safety: `host` points to >= 64 bytes (8-byte aligned), `guest` to >= 80 bytes
    /// (8-byte aligned), and `ring` to `VAUD_RING_FRAMES` stereo `[i16; 2]` slots.
    pub unsafe fn init(
        &mut self,
        host: *const u8,
        guest: *mut u8,
        ring: *mut [i16; 2],
        entropy: u64,
        initial_volume: u32,
    ) {
        self.host = host;
        self.guest = guest;
        self.ring = ring;

        let (h_sid, prev_ack) = match self.read_host() {
            Some(h) => (h.session_id, h.guest_session_ack),
            None => (0, 0),
        };
        let mut sid = (entropy ^ h_sid.rotate_left(17) ^ 0x9e37_79b9_7f4a_7c15) | 1;
        if sid == prev_ack {
            sid = sid.wrapping_add(2) | 1;
        }

        store_u32(guest, GUEST_OFF_MAGIC, 0, Ordering::Release);
        for i in 0..VAUD_RING_FRAMES as usize {
            ring.add(i).write_volatile([0, 0]);
        }

        self.guest_session_id = sid;
        self.write_frame = 0;
        self.last_nonzero_frame = 0;
        self.paced_written = 0;
        self.nonzero_epoch = 0;
        self.guest_flags = 0;
        self.guest_volume = initial_volume;
        self.active_sound = 0;
        self.guest_serial = 0;
        self.silent_suppressed = false;

        store_u32(guest, GUEST_OFF_VERSION, VAUD_VERSION, Ordering::Relaxed);
        store_u64(guest, GUEST_OFF_SESSION_ID, sid, Ordering::Relaxed);
        store_u64(guest, GUEST_OFF_WRITE_FRAME, 0, Ordering::Relaxed);
        store_u64(guest, GUEST_OFF_LAST_NONZERO_FRAME, 0, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_SAMPLE_RATE, VAUD_SAMPLE_RATE, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_CHANNELS, VAUD_CHANNELS, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_FORMAT, VAUD_FMT_S16LE, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_RING_FRAMES, VAUD_RING_FRAMES, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_FLAGS, 0, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_VOLUME, initial_volume, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_SOUND, 0, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_SERIAL, 0, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_NONZERO_EPOCH, 0, Ordering::Relaxed);
        store_u32(guest, GUEST_OFF_TARGET_LEAD, VAUD_LEAD_FRAMES as u32, Ordering::Relaxed);
        store_u64(guest, GUEST_OFF_WRITE_TICKS, 0, Ordering::Relaxed);

        fence(Ordering::Release);
        store_u32(guest, GUEST_OFF_MAGIC, VAUD_GUEST_MAGIC, Ordering::Release);
    }

    pub fn read_host(&self) -> Option<HostSnapshot> {
        if self.host.is_null() {
            return None;
        }
        unsafe {
            let magic = load_u32(self.host, HOST_OFF_MAGIC, Ordering::Acquire);
            let version = load_u32(self.host, HOST_OFF_VERSION, Ordering::Relaxed);
            if magic != VAUD_HOST_MAGIC || version != VAUD_VERSION {
                return None;
            }
            Some(HostSnapshot {
                flags: load_u32(self.host, HOST_OFF_FLAGS, Ordering::Acquire),
                session_id: load_u64(self.host, HOST_OFF_SESSION_ID, Ordering::Acquire),
                read_frame: load_u64(self.host, HOST_OFF_READ_FRAME, Ordering::Acquire),
                guest_session_ack: load_u64(self.host, HOST_OFF_GUEST_ACK, Ordering::Acquire),
            })
        }
    }

    pub fn host_attached(&self) -> bool {
        matches!(self.read_host(), Some(h) if h.flags & HOST_READY != 0)
    }

    fn flush_flags(&self) {
        if !self.guest.is_null() {
            unsafe { store_u32(self.guest, GUEST_OFF_FLAGS, self.guest_flags, Ordering::Release) };
        }
    }

    pub fn on_start(&mut self, headphones: bool) {
        self.paced_written = 0;
        self.silent_suppressed = false;
        self.guest_flags = (self.guest_flags & !GUEST_SILENT)
            | GUEST_OUTPUT_ON
            | if headphones { GUEST_HEADPHONES } else { 0 };
        self.flush_flags();
    }

    pub fn on_route(&mut self, headphones: bool) {
        if headphones {
            self.guest_flags |= GUEST_HEADPHONES;
        } else {
            self.guest_flags &= !GUEST_HEADPHONES;
        }
        self.flush_flags();
    }

    pub fn on_stop(&mut self) {
        self.silent_suppressed = false;
        self.active_sound = 0;
        self.guest_flags &= !(GUEST_OUTPUT_ON | GUEST_STREAM_ACTIVE | GUEST_SILENT);
        if !self.guest.is_null() {
            unsafe { store_u32(self.guest, GUEST_OFF_SOUND, 0, Ordering::Relaxed) };
            self.flush_flags();
        }
    }

    pub fn on_volume(&mut self, level: u32, headphones: bool) {
        self.guest_volume = level;
        if headphones {
            self.guest_flags |= GUEST_HEADPHONES;
        } else {
            self.guest_flags &= !GUEST_HEADPHONES;
        }
        if !self.guest.is_null() {
            unsafe { store_u32(self.guest, GUEST_OFF_VOLUME, level, Ordering::Relaxed) };
            self.flush_flags();
        }
    }

    pub fn publish(&mut self, level: u32, headphones: bool, serial: u32, sound: u32) {
        self.guest_volume = level;
        self.guest_serial = serial;
        self.active_sound = sound;
        let mut flags = self.guest_flags & GUEST_SILENT;
        if sound != 0 {
            flags |= GUEST_OUTPUT_ON;
        } else {
            flags &= !GUEST_SILENT;
        }
        if sound == SOUND_STREAM {
            flags |= GUEST_STREAM_ACTIVE;
        }
        if headphones {
            flags |= GUEST_HEADPHONES;
        }
        self.guest_flags = flags;
        if !self.guest.is_null() {
            unsafe {
                store_u32(self.guest, GUEST_OFF_VOLUME, level, Ordering::Relaxed);
                store_u32(self.guest, GUEST_OFF_SERIAL, serial, Ordering::Relaxed);
                store_u32(self.guest, GUEST_OFF_SOUND, sound, Ordering::Relaxed);
            }
            self.flush_flags();
        }
    }

    /// Real-time 48 kHz pacing with empty-gap snap and host consumer backpressure.
    pub fn writable(
        &mut self,
        elapsed_ticks: u64,
        ticks_per_ms: u64,
        max_chunk: u64,
        legacy_lead: u64,
    ) -> usize {
        let host = self.read_host();
        let active_host = matches!(host, Some(h) if h.flags & HOST_READY != 0);
        let lead = if active_host { VAUD_LEAD_FRAMES } else { legacy_lead };
        let due = ((u128::from(elapsed_ticks) * 48) / u128::from(ticks_per_ms.max(1))) as u64 + lead;
        if due > self.paced_written.saturating_add(lead) {
            self.paced_written = due - lead;
        }
        let mut room = due.saturating_sub(self.paced_written).min(max_chunk);
        if let Some(h) = host {
            if (h.flags & HOST_READY) != 0
                && (h.flags & HOST_SLEEPING) == 0
                && h.guest_session_ack == self.guest_session_id
            {
                let unread = self.write_frame.saturating_sub(h.read_frame);
                let host_room = u64::from(VAUD_RING_FRAMES).saturating_sub(unread);
                room = room.min(host_room);
            }
        }
        room as usize
    }

    /// Write `frames` to the VAUD ring unless host is sleeping on an empty ring and
    /// all samples are zero (in which case 48 kHz pacing still advances cleanly).
    /// Returns `true` if frames were pushed into the VAUD ring.
    pub unsafe fn write_frames(&mut self, frames: &[[i16; 2]], now_ticks: u64) -> bool {
        self.paced_written = self.paced_written.saturating_add(frames.len() as u64);
        if self.guest.is_null() || self.ring.is_null() || frames.is_empty() {
            return false;
        }

        let last_nz = frames.iter().rposition(|f| f[0] != 0 || f[1] != 0);
        let host = self.read_host();
        let sleeping = matches!(host, Some(h) if (h.flags & HOST_READY) != 0 && (h.flags & HOST_SLEEPING) != 0);
        let rf = host.map_or(self.write_frame, |h| h.read_frame);

        if last_nz.is_none() && sleeping && self.write_frame == rf {
            self.silent_suppressed = true;
            self.guest_flags |= GUEST_SILENT;
            self.flush_flags();
            return false;
        }

        let wf = self.write_frame;
        let synced_active = matches!(
            host,
            Some(h) if (h.flags & HOST_READY) != 0 && h.guest_session_ack == self.guest_session_id
        );
        let cap = if synced_active {
            let unread = wf.saturating_sub(rf).min(u64::from(VAUD_RING_FRAMES));
            (u64::from(VAUD_RING_FRAMES) - unread) as usize
        } else {
            frames.len()
        };
        let count = frames.len().min(cap);
        if count == 0 {
            return false;
        }

        for (k, f) in frames[..count].iter().enumerate() {
            let slot = ((wf.wrapping_add(k as u64)) & u64::from(VAUD_RING_MASK)) as usize;
            self.ring.add(slot).write_volatile(*f);
        }
        let new_wf = wf.wrapping_add(count as u64);

        if let Some(rel_idx) = last_nz {
            if rel_idx < count {
                let new_nz = wf.wrapping_add(rel_idx as u64).wrapping_add(1);
                if self.silent_suppressed || self.last_nonzero_frame <= rf {
                    self.nonzero_epoch = self.nonzero_epoch.wrapping_add(1);
                    store_u32(self.guest, GUEST_OFF_NONZERO_EPOCH, self.nonzero_epoch, Ordering::Relaxed);
                }
                self.last_nonzero_frame = new_nz;
                store_u64(self.guest, GUEST_OFF_LAST_NONZERO_FRAME, new_nz, Ordering::Relaxed);
                self.silent_suppressed = false;
            }
        }

        self.guest_flags = (self.guest_flags & !GUEST_SILENT) | GUEST_OUTPUT_ON;
        store_u32(self.guest, GUEST_OFF_FLAGS, self.guest_flags, Ordering::Relaxed);
        store_u64(self.guest, GUEST_OFF_WRITE_TICKS, now_ticks, Ordering::Relaxed);

        fence(Ordering::Release);
        store_u64(self.guest, GUEST_OFF_WRITE_FRAME, new_wf, Ordering::Release);
        self.write_frame = new_wf;
        fence(Ordering::SeqCst);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::mem::{offset_of, size_of};

    #[repr(C, align(16))]
    struct Harness {
        host: [u8; 4096],
        guest: [u8; 4096],
        ring: [[i16; 2]; VAUD_RING_FRAMES as usize],
    }

    impl Harness {
        fn new() -> Box<Self> {
            Box::new(Self {
                host: [0; 4096],
                guest: [0xff; 4096],
                ring: [[1234, -1234]; VAUD_RING_FRAMES as usize],
            })
        }

        fn set_host(&mut self, flags: u32, session_id: u64, read_frame: u64, ack: u64) {
            unsafe {
                let p = self.host.as_mut_ptr();
                store_u32(p, HOST_OFF_VERSION, VAUD_VERSION, Ordering::Relaxed);
                store_u64(p, HOST_OFF_SESSION_ID, session_id, Ordering::Relaxed);
                store_u64(p, HOST_OFF_READ_FRAME, read_frame, Ordering::Relaxed);
                store_u64(p, HOST_OFF_GUEST_ACK, ack, Ordering::Relaxed);
                store_u32(p, HOST_OFF_FLAGS, flags, Ordering::Relaxed);
                fence(Ordering::Release);
                store_u32(p, HOST_OFF_MAGIC, VAUD_HOST_MAGIC, Ordering::Release);
            }
        }

        fn guest_u32(&self, off: usize) -> u32 {
            unsafe { load_u32(self.guest.as_ptr(), off, Ordering::Acquire) }
        }

        fn guest_u64(&self, off: usize) -> u64 {
            unsafe { load_u64(self.guest.as_ptr(), off, Ordering::Acquire) }
        }
    }

    #[test]
    fn wire_layout_matches_contract() {
        assert_eq!(size_of::<VaudHostHeader>(), 64);
        assert_eq!(size_of::<VaudGuestHeader>(), 80);
        assert_eq!(offset_of!(VaudHostHeader, magic), HOST_OFF_MAGIC);
        assert_eq!(offset_of!(VaudHostHeader, version), HOST_OFF_VERSION);
        assert_eq!(offset_of!(VaudHostHeader, host_session_id), HOST_OFF_SESSION_ID);
        assert_eq!(offset_of!(VaudHostHeader, read_frame), HOST_OFF_READ_FRAME);
        assert_eq!(offset_of!(VaudHostHeader, guest_session_ack), HOST_OFF_GUEST_ACK);
        assert_eq!(offset_of!(VaudHostHeader, host_flags), HOST_OFF_FLAGS);
        assert_eq!(offset_of!(VaudHostHeader, host_volume_q15), HOST_OFF_VOLUME_Q15);
        assert_eq!(offset_of!(VaudHostHeader, host_underruns), HOST_OFF_UNDERRUNS);
        assert_eq!(offset_of!(VaudHostHeader, host_overruns), HOST_OFF_OVERRUNS);

        assert_eq!(offset_of!(VaudGuestHeader, magic), GUEST_OFF_MAGIC);
        assert_eq!(offset_of!(VaudGuestHeader, version), GUEST_OFF_VERSION);
        assert_eq!(offset_of!(VaudGuestHeader, guest_session_id), GUEST_OFF_SESSION_ID);
        assert_eq!(offset_of!(VaudGuestHeader, write_frame), GUEST_OFF_WRITE_FRAME);
        assert_eq!(offset_of!(VaudGuestHeader, last_nonzero_frame), GUEST_OFF_LAST_NONZERO_FRAME);
        assert_eq!(offset_of!(VaudGuestHeader, sample_rate), GUEST_OFF_SAMPLE_RATE);
        assert_eq!(offset_of!(VaudGuestHeader, channels), GUEST_OFF_CHANNELS);
        assert_eq!(offset_of!(VaudGuestHeader, format), GUEST_OFF_FORMAT);
        assert_eq!(offset_of!(VaudGuestHeader, ring_frames), GUEST_OFF_RING_FRAMES);
        assert_eq!(offset_of!(VaudGuestHeader, guest_flags), GUEST_OFF_FLAGS);
        assert_eq!(offset_of!(VaudGuestHeader, guest_volume), GUEST_OFF_VOLUME);
        assert_eq!(offset_of!(VaudGuestHeader, active_sound), GUEST_OFF_SOUND);
        assert_eq!(offset_of!(VaudGuestHeader, guest_serial), GUEST_OFF_SERIAL);
        assert_eq!(offset_of!(VaudGuestHeader, nonzero_epoch), GUEST_OFF_NONZERO_EPOCH);
        assert_eq!(offset_of!(VaudGuestHeader, target_lead_frames), GUEST_OFF_TARGET_LEAD);
        assert_eq!(offset_of!(VaudGuestHeader, guest_write_ticks), GUEST_OFF_WRITE_TICKS);
    }

    #[test]
    fn init_zeroes_ring_and_session_reset_changes_id() {
        let mut h = Harness::new();
        h.set_host(HOST_READY, 42, 0, 0);
        let mut st = VaudState::empty();
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 100, 8);
        }
        assert_eq!(h.guest_u32(GUEST_OFF_MAGIC), VAUD_GUEST_MAGIC);
        assert_eq!(h.guest_u32(GUEST_OFF_VERSION), VAUD_VERSION);
        assert_eq!(h.guest_u32(GUEST_OFF_SAMPLE_RATE), 48_000);
        assert_eq!(h.guest_u32(GUEST_OFF_CHANNELS), 2);
        assert_eq!(h.guest_u32(GUEST_OFF_FORMAT), VAUD_FMT_S16LE);
        assert_eq!(h.guest_u32(GUEST_OFF_RING_FRAMES), VAUD_RING_FRAMES);
        assert_eq!(h.guest_u64(GUEST_OFF_WRITE_FRAME), 0);
        assert_eq!(h.guest_u64(GUEST_OFF_LAST_NONZERO_FRAME), 0);
        assert!(h.ring.iter().all(|&f| f == [0, 0]));

        let sid1 = st.guest_session_id;
        assert_ne!(sid1, 0);
        // Simulate QMP system_reset: host rotates session and ack was sid1,
        // even with identical timer entropy guest gets a fresh session ID.
        h.set_host(HOST_READY, 43, 0, sid1);
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 100, 8);
        }
        assert_ne!(st.guest_session_id, sid1);
        h.set_host(HOST_READY, 43, 0, st.guest_session_id);
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 100, 8);
        }
        // Even if host_session_id didn't rotate before ack check, sid != prev_ack.
        assert_ne!(st.guest_session_id, h.host_u64(HOST_OFF_GUEST_ACK));
    }

    impl Harness {
        fn host_u64(&self, off: usize) -> u64 {
            unsafe { load_u64(self.host.as_ptr(), off, Ordering::Acquire) }
        }
    }

    #[test]
    fn last_nonzero_frame_is_one_based_and_wraps_ring() {
        let mut h = Harness::new();
        let mut st = VaudState::empty();
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 7, 8);
        }
        h.set_host(HOST_READY, 1, 0, st.guest_session_id);

        // Frame 0 is non-zero -> last_nonzero_frame must be 1 (> read_frame 0).
        unsafe { assert!(st.write_frames(&[[100, -100], [0, 0]], 1)) };
        assert_eq!(h.guest_u64(GUEST_OFF_WRITE_FRAME), 2);
        assert_eq!(h.guest_u64(GUEST_OFF_LAST_NONZERO_FRAME), 1);
        assert_eq!(h.guest_u32(GUEST_OFF_NONZERO_EPOCH), 1);

        // Trailing silence does not regress last_nonzero_frame.
        unsafe { assert!(st.write_frames(&[[0, 0]; 10], 2)) };
        assert_eq!(h.guest_u64(GUEST_OFF_WRITE_FRAME), 12);
        assert_eq!(h.guest_u64(GUEST_OFF_LAST_NONZERO_FRAME), 1);

        // Cross the 32,768 ring wraparound boundary cleanly.
        let mut read_cursor = 12u64;
        for step in 0..327 {
            h.set_host(HOST_READY, 1, read_cursor, st.guest_session_id);
            let chunk = [[(step as i16) + 1, -((step as i16) + 1)]; 100];
            unsafe { assert!(st.write_frames(&chunk, 10 + step as u64)) };
            read_cursor += 100;
        }
        let wf = st.write_frame;
        assert_eq!(wf, 32_712);
        h.set_host(HOST_READY, 1, wf - 10, st.guest_session_id);
        let wrap_chunk: Vec<[i16; 2]> = (0..128).map(|i| [500 + i, -(500 + i)]).collect();
        unsafe { assert!(st.write_frames(&wrap_chunk, 999)) };
        assert_eq!(st.write_frame, 32_712 + 128);
        assert_eq!(h.guest_u64(GUEST_OFF_LAST_NONZERO_FRAME), 32_712 + 128);
        // Slots around index 32767 -> 0..72 match exact wraparound samples.
        assert_eq!(h.ring[32_767], [500 + 55, -(500 + 55)]);
        assert_eq!(h.ring[0], [500 + 56, -(500 + 56)]);
        assert_eq!(h.ring[71], [500 + 127, -(500 + 127)]);
    }

    #[test]
    fn gap_snap_and_backpressure_cap_work_without_latency_bloat() {
        let mut h = Harness::new();
        let mut st = VaudState::empty();
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 11, 8);
        }
        h.set_host(HOST_READY, 1, 0, st.guest_session_id);
        st.on_start(false);

        // At t=0, room is VAUD_LEAD_FRAMES (1440).
        assert_eq!(st.writable(0, 1000, 4096, 1920), 1440);
        unsafe { assert!(st.write_frames(&[[10, 10]; 1440], 0)) };
        assert_eq!(st.writable(0, 1000, 4096, 1920), 0);

        // After 10 seconds with nothing written, gap snap caps room at 1440 (not 4096).
        h.set_host(HOST_READY, 1, 1440, st.guest_session_id);
        assert_eq!(st.writable(10_000_000, 1000, 4096, 1920), 1440);

        // If host freezes read_frame and unread hits 32768, writable returns 0 (WouldBlock).
        let base_t = 10_000_000u64;
        for ms in 0..700u64 {
            let room = st.writable(base_t + ms * 1000, 1000, 4096, 1920);
            if room > 0 {
                let n = room.min(96);
                unsafe { st.write_frames(&[[42, 42]; 96][..n], base_t + ms * 1000) };
            }
        }
        assert_eq!(st.write_frame - 1440, u64::from(VAUD_RING_FRAMES));
        assert_eq!(st.writable(base_t + 900_000, 1000, 4096, 1920), 0);

        // When host is detached (HOST_READY == 0), guest never stalls on host_room.
        h.set_host(0, 1, 0, st.guest_session_id);
        assert!(st.writable(base_t + 1_000_000, 1000, 4096, 1920) > 0);
    }

    #[test]
    fn zero_burst_suppression_when_host_sleeping_on_empty_ring() {
        let mut h = Harness::new();
        let mut st = VaudState::empty();
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 19, 8);
        }
        h.set_host(HOST_READY | HOST_SLEEPING, 1, 0, st.guest_session_id);
        st.on_start(false);

        // Continuous zero writes while HOST_SLEEPING && write == read suppress VAUD writes,
        // while paced_written still advances cleanly at 48 kHz.
        for ms in 0..5u64 {
            let n = st.writable(ms * 1000, 1000, 4096, 1920).min(512);
            let zeros = vec![[0i16, 0]; n];
            let enqueued = unsafe { st.write_frames(&zeros, ms * 1000) };
            assert!(!enqueued);
        }
        assert_eq!(h.guest_u64(GUEST_OFF_WRITE_FRAME), 0);
        assert_ne!(h.guest_u32(GUEST_OFF_FLAGS) & GUEST_SILENT, 0);
        assert!(st.paced_written >= 512);

        // First non-zero pad immediately writes at frame 0 (zero stale zeros buffered ahead!).
        unsafe { assert!(st.write_frames(&[[777, -777]; 64], 6000)) };
        assert_eq!(h.guest_u64(GUEST_OFF_WRITE_FRAME), 64);
        assert_eq!(h.guest_u64(GUEST_OFF_LAST_NONZERO_FRAME), 64);
        assert_eq!(h.guest_u32(GUEST_OFF_FLAGS) & GUEST_SILENT, 0);
        assert_eq!(h.guest_u32(GUEST_OFF_NONZERO_EPOCH), 1);
        assert_eq!(h.ring[0], [777, -777]);
    }

    #[test]
    fn snapshot_restore_resync_muted_drain_and_publish_flags() {
        let mut h = Harness::new();
        let mut st = VaudState::empty();
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 31, 8);
        }
        assert!(!st.host_attached());

        // Host attaches and sets HOST_READY | HOST_MUTED; host advances read_frame at 48 kHz.
        h.set_host(HOST_READY | HOST_MUTED, 9, 0, st.guest_session_id);
        assert!(st.host_attached());
        st.on_start(true);
        st.publish(12, true, 5, SOUND_STREAM);
        assert_eq!(
            h.guest_u32(GUEST_OFF_FLAGS),
            GUEST_OUTPUT_ON | GUEST_STREAM_ACTIVE | GUEST_HEADPHONES
        );
        assert_eq!(h.guest_u32(GUEST_OFF_VOLUME), 12);
        assert_eq!(h.guest_u32(GUEST_OFF_SERIAL), 5);
        assert_eq!(h.guest_u32(GUEST_OFF_SOUND), SOUND_STREAM);

        // Snapshot restore scenario: guest has old write_frame = 2000 from snapshot;
        // before host fast-forwards read_frame and updates guest_session_ack, ack != sid,
        // so guest does not stall on stale read_frame. Once host catches read_frame = 2000
        // and sets ack = sid, host_room is full again (32768).
        h.set_host(HOST_READY, 99, 0, st.guest_session_id + 100);
        unsafe {
            st.write_frames(&[[123, -123]; 2000], 50_000);
        }
        assert_eq!(st.writable(50_000, 1000, 4096, 1920), 1440);
        h.set_host(HOST_READY, 99, st.write_frame, st.guest_session_id);
        assert_eq!(st.writable(50_000, 1000, 4096, 1920), 1440);

        st.on_stop();
        assert_eq!(h.guest_u32(GUEST_OFF_SOUND), 0);
        assert_eq!(h.guest_u32(GUEST_OFF_FLAGS), GUEST_HEADPHONES);
    }

    #[test]
    fn long_form_playback_past_u32_tick_wrap_never_stalls() {
        let mut h = Harness::new();
        let mut st = VaudState::empty();
        unsafe {
            st.init(h.host.as_ptr(), h.guest.as_mut_ptr(), h.ring.as_mut_ptr(), 77, 8);
        }
        h.set_host(HOST_READY, 1, 0, st.guest_session_id);
        st.on_start(false);

        // Apple Silicon HVF: 24 MHz (ticks_per_ms = 24_000), 32-bit wrap at 4_294_967_296 (~178.95 s).
        // Simulate steady 20 ms steps from 170 s straight past 250 s (6,000,000,000 elapsed ticks).
        let tpms = 24_000u64;
        let start_ticks = 4_080_000_000u64; // 170 s
        let end_ticks = 6_000_000_000u64; // 250 s (> u32::MAX!)
        st.paced_written = (start_ticks * 48) / tpms;
        st.write_frame = st.paced_written;
        h.set_host(HOST_READY, 1, st.write_frame, st.guest_session_id);

        let mut t = start_ticks;
        while t <= end_ticks {
            let room = st.writable(t, tpms, 4096, 1920);
            assert!(room > 0, "writable stalled at elapsed_ticks={t}");
            let n = room.min(960);
            let block = vec![[111i16, -111]; n];
            unsafe { assert!(st.write_frames(&block, t)) };
            h.set_host(HOST_READY, 1, st.write_frame, st.guest_session_id);
            t += 20 * tpms;
        }
        assert!(end_ticks > u64::from(u32::MAX));
        assert_eq!(st.writable(end_ticks + 100 * tpms, tpms, 4096, 1920), VAUD_LEAD_FRAMES as usize);
    }
}
