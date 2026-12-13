//! The page Display (the trusted UI) and the key service share, and nobody
//! else maps: how the passcode reaches the phone's hardware key store.
//!
//! The key store makes a key VioletOS never sees and hands back a sealed
//! copy ("blob", the phone's secure world alone can open it). Each passcode
//! typed at start needs one MAC made with that key, and the key store makes
//! one per `INTERVAL` seconds at most. So a copied disk is no use without
//! the phone, and the phone answers slowly.
//!
//! The service (process.rs, component 30) polls the page in its loop, as it
//! does its command page. Display writes a request and then a new `SEQ`;
//! the service takes one copy of it, works, writes the answer and then the
//! same number in `ANSWERED`. One request at a time. Neither side waits in a
//! call: Display looks again at its next tick and gives up after
//! `PATIENCE_MS`. The passcode's secret never crosses: the message is an
//! HMAC under it (services/storage/crypt/kdf.rs `challenge`).
//!
//! Words are little-endian u32s at these byte offsets.

use core::sync::atomic::{fence, Ordering};

pub const PAGE: usize = 4096;
pub const MAGIC: u32 = 0x3153_4b56; // "VKS1"

// The service's, written once it knows.
pub const READY_MAGIC: usize = 0;
/// 0 not known yet, then one of READY, ABSENT.
pub const STATE: usize = 4;
/// 1: this is the service's first life since the phone started (and not a
/// rebuild of user space), so a key that works now has survived a restart.
pub const COLD: usize = 8;

// Display's.
pub const SEQ: usize = 256;
pub const OP: usize = 260;
pub const BLOB_LEN: usize = 264;
pub const MESSAGE: usize = 272;
pub const BLOB: usize = 320;

// The service's answer.
pub const ANSWERED: usize = 1024;
pub const STATUS: usize = 1028;
pub const WAIT_SECS: usize = 1032;
pub const NEW_LEN: usize = 1036;
pub const MAC: usize = 1040;
pub const NEW_BLOB: usize = 1088;

pub const READY: u32 = 1;
pub const ABSENT: u32 = 2;

/// Make a key and MAC the message with it (its first use is not held back):
/// the answer has both the sealed key and the MAC.
pub const MAKE: u32 = 1;
/// MAC the message with the sealed key given.
pub const USE: u32 = 2;

pub const DONE: u32 = 0;
/// Used less than `INTERVAL` ago: `WAIT_SECS` more.
pub const TOO_SOON: u32 = 1;
/// The key store will not take this key: altered, another phone's, or made
/// under other firmware. The recovery code is the way in.
pub const REFUSED: u32 = 2;
/// The key store failed or did not answer. Says nothing about the key.
pub const FAILED: u32 = 3;

/// The most a sealed key takes (190 bytes without a limit on this phone).
pub const BLOB_MAX: usize = 256;
/// Seconds between uses, fixed in the key when it is made.
pub const INTERVAL: u32 = 30;
/// Display gives up after this.
pub const PATIENCE_MS: u64 = 10_000;

/// The page, mapped in this process. Volatile words and bytes: the other
/// side may write at any time, so each field is read once, into a copy.
#[derive(Clone, Copy)]
pub struct Page(*mut u8);

pub struct Request {
    pub seq: u32,
    pub op: u32,
    pub message: [u8; 32],
    pub blob: [u8; BLOB_MAX],
    pub len: usize,
}
pub struct Answer {
    pub status: u32,
    pub wait: u32,
    pub mac: [u8; 32],
    pub blob: [u8; BLOB_MAX],
    pub len: usize,
}
impl Answer {
    pub const fn fail(status: u32) -> Answer {
        Answer { status, wait: 0, mac: [0; 32], blob: [0; BLOB_MAX], len: 0 }
    }
}

impl Page {
    /// # Safety
    /// `at` must be a mapped, writable, 4-byte aligned page that stays mapped.
    pub const unsafe fn new(at: *mut u8) -> Page {
        Page(at)
    }
    fn word(&self, at: usize) -> u32 {
        unsafe { (self.0.add(at) as *const u32).read_volatile() }
    }
    fn put(&self, at: usize, v: u32) {
        unsafe { (self.0.add(at) as *mut u32).write_volatile(v) }
    }
    fn read(&self, at: usize, out: &mut [u8]) {
        for (k, b) in out.iter_mut().enumerate() {
            *b = unsafe { self.0.add(at + k).read_volatile() };
        }
    }
    fn write(&self, at: usize, from: &[u8]) {
        for (k, b) in from.iter().enumerate() {
            unsafe { self.0.add(at + k).write_volatile(*b) };
        }
    }
    fn clear(&self, at: usize, n: usize) {
        for k in 0..n {
            unsafe { self.0.add(at + k).write_volatile(0) };
        }
    }

    // ---- the service ----

    /// Say whether the key store answers. A request left by an earlier life
    /// of the service is answered FAILED by `take`'s caller like any other.
    pub fn announce(&self, ready: bool, cold: bool) {
        self.put(COLD, cold as u32);
        self.put(STATE, if ready { READY } else { ABSENT });
        fence(Ordering::Release);
        self.put(READY_MAGIC, MAGIC);
    }
    /// A request not answered yet, copied out. Display may be writing its next
    /// one meanwhile: then this copy is mixed, its answer carries the old
    /// number and goes to nobody, and the new request is whole under its own.
    /// So nothing of a request is written here: Display wipes it.
    pub fn take(&self) -> Option<Request> {
        let seq = self.word(SEQ);
        if seq == 0 || seq == self.word(ANSWERED) {
            return None;
        }
        fence(Ordering::Acquire);
        let mut r = Request { seq, op: self.word(OP), message: [0; 32], blob: [0; BLOB_MAX], len: (self.word(BLOB_LEN) as usize).min(BLOB_MAX) };
        self.read(MESSAGE, &mut r.message);
        self.read(BLOB, &mut r.blob);
        Some(r)
    }
    pub fn answer(&self, seq: u32, a: &Answer) {
        self.put(STATUS, a.status);
        self.put(WAIT_SECS, a.wait);
        self.put(NEW_LEN, a.len.min(BLOB_MAX) as u32);
        self.write(MAC, &a.mac);
        self.write(NEW_BLOB, &a.blob);
        fence(Ordering::Release);
        self.put(ANSWERED, seq);
    }

    // ---- Display ----

    /// None: not known yet (the service has not started); then whether the
    /// key store answers, and `COLD`.
    pub fn state(&self) -> Option<(bool, bool)> {
        if self.word(READY_MAGIC) != MAGIC {
            return None;
        }
        fence(Ordering::Acquire);
        Some((self.word(STATE) == READY, self.word(COLD) == 1))
    }
    /// Ask. Returns the number to look for; None: the blob is too long.
    pub fn ask(&self, op: u32, message: &[u8; 32], blob: &[u8]) -> Option<u32> {
        if blob.len() > BLOB_MAX {
            return None;
        }
        // Past both numbers: an answer still on its way to an earlier
        // request is never taken for this one.
        let seq = self.word(SEQ).max(self.word(ANSWERED)).wrapping_add(1).max(1);
        self.put(OP, op);
        self.put(BLOB_LEN, blob.len() as u32);
        self.write(MESSAGE, message);
        self.clear(BLOB, BLOB_MAX);
        self.write(BLOB, blob);
        fence(Ordering::Release);
        self.put(SEQ, seq);
        Some(seq)
    }
    /// Give up on the request: what is left of it uses no key and opens
    /// nothing, if the service still comes to it.
    pub fn withdraw(&self) {
        self.put(OP, 0);
        self.clear(MESSAGE, 32);
        self.clear(MAC, 32);
    }
    /// The answer to `seq`, wiped from the page with its request. None: not yet.
    pub fn answered(&self, seq: u32) -> Option<Answer> {
        if self.word(ANSWERED) != seq {
            return None;
        }
        fence(Ordering::Acquire);
        let mut a = Answer { status: self.word(STATUS), wait: self.word(WAIT_SECS), mac: [0; 32], blob: [0; BLOB_MAX], len: (self.word(NEW_LEN) as usize).min(BLOB_MAX) };
        self.read(MAC, &mut a.mac);
        self.read(NEW_BLOB, &mut a.blob);
        self.clear(MAC, 32);
        self.clear(MESSAGE, 32);
        Some(a)
    }
}
