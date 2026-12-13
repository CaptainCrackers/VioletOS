//! The passcode's key derivation: PBKDF2-HMAC-SHA-256 (RFC 8018), one
//! 32-byte block, computed a slice at a time so that the trusted UI's loop
//! keeps running while a guess is checked. The Open Runtime builds this file
//! (runtime/open/sysui.rs includes it with sha.rs); Storage never sees the
//! passcode, only the 32 bytes this returns (the key block's passcode secret).
//!
//! Speed is the point: the count of iterations is chosen so that one guess
//! costs about a second on the device (`iterations_for`, timed when a
//! passcode is set), and that is what a guess costs anyone else with the
//! same processor. The HMAC key's two padded blocks are hashed once at the
//! start and their states reused, so an iteration is two compressions of
//! SHA-256, as in a good attacker's implementation; a slower one here would
//! only buy fewer iterations for the same second.
//!
//! Constant time: no branch or index depends on the passcode or on any
//! intermediate value; the passcode is padded to one block (a passcode over
//! 64 bytes is hashed first, as HMAC does). Everything that held key
//! material is wiped when dropped.
use super::sha::{compress, hmac, sha256, wipe, wipe_words, H0};

/// The fewest iterations any new passcode gets, however fast the clock
/// says the device is: the fixed count the trusted UI used before.
pub const MIN_ITERATIONS: u32 = 100_000;
/// The most the key block accepts (keys.rs `set_pin`).
pub const MAX_ITERATIONS: u32 = 10_000_000;
/// What one guess should cost on the device.
pub const TARGET_MS: u64 = 1000;
/// Iterations timed to calibrate (`iterations_for`): about 10 ms on the handset.
pub const PROBE: u32 = 8192;

/// The count for a new passcode from a timing of `PROBE` iterations that
/// took `ns` nanoseconds: TARGET_MS worth, within MIN..MAX.
pub fn iterations_for(ns: u64) -> u32 {
    let per_target = (PROBE as u64).saturating_mul(TARGET_MS * 1_000_000) / ns.max(1);
    per_target.clamp(MIN_ITERATIONS as u64, MAX_ITERATIONS as u64) as u32
}

pub struct Pbkdf2 {
    /// SHA-256 states after the key's inner and outer padded blocks.
    inner: [u32; 8],
    outer: [u32; 8],
    u: [u8; 32],
    t: [u8; 32],
    left: u32,
}

impl Pbkdf2 {
    /// Start for `password` (any length) with `salt` and `iterations` (at least 1).
    pub fn start(password: &[u8], salt: &[u8], iterations: u32) -> Pbkdf2 {
        let mut key = [0u8; 64];
        if password.len() > 64 {
            let mut h = sha256(&[password]);
            key[..32].copy_from_slice(&h);
            wipe(&mut h);
        } else {
            key[..password.len()].copy_from_slice(password);
        }
        let mut pad = [0u8; 64];
        let mut inner = H0;
        let mut outer = H0;
        for (p, k) in pad.iter_mut().zip(&key) {
            *p = k ^ 0x36;
        }
        compress(&mut inner, &pad);
        for (p, k) in pad.iter_mut().zip(&key) {
            *p = k ^ 0x5c;
        }
        compress(&mut outer, &pad);
        wipe(&mut pad);
        wipe(&mut key);
        // U1 = HMAC(P, S || INT(1)): the salt may be any length.
        let u = hmac(password, &[salt, &1u32.to_be_bytes()]);
        Pbkdf2 { inner, outer, u, t: u, left: iterations.max(1) - 1 }
    }

    /// HMAC of a 32-byte message from the two midstates: one block each.
    fn mac32(&self, msg: &[u8; 32]) -> [u8; 32] {
        // 64 bytes of key block before, 32 of message: 768 bits.
        let mut block = [0u8; 64];
        block[32] = 0x80;
        block[62] = 0x03;
        block[..32].copy_from_slice(msg);
        let mut h = self.inner;
        compress(&mut h, &block);
        for (i, w) in h.iter().enumerate() {
            block[4 * i..4 * i + 4].copy_from_slice(&w.to_be_bytes());
        }
        let mut o = self.outer;
        compress(&mut o, &block);
        let mut out = [0u8; 32];
        for (i, w) in o.iter().enumerate() {
            out[4 * i..4 * i + 4].copy_from_slice(&w.to_be_bytes());
        }
        wipe(&mut block);
        wipe_words(&mut h);
        wipe_words(&mut o);
        out
    }

    /// Up to `n` more iterations; the derived key once all are done (and
    /// on every later call).
    pub fn step(&mut self, n: u32) -> Option<[u8; 32]> {
        for _ in 0..n.min(self.left) {
            let next = self.mac32(&self.u);
            self.u = next;
            for (t, u) in self.t.iter_mut().zip(&self.u) {
                *t ^= u;
            }
            self.left -= 1;
        }
        (self.left == 0).then_some(self.t)
    }
}

impl Drop for Pbkdf2 {
    fn drop(&mut self) {
        wipe_words(&mut self.inner);
        wipe_words(&mut self.outer);
        wipe(&mut self.u);
        wipe(&mut self.t);
    }
}

/// What the phone's key store is asked to MAC for a passcode's secret, where
/// the owner turned hardware protection on (keys.rs): it never sees the
/// secret, and its answer is no use without it.
#[allow(dead_code)]
pub fn challenge(secret: &[u8; 32]) -> [u8; 32] {
    hmac(secret, &[b"violet key store try v1"])
}

/// The whole derivation at once (host tests, calibration).
pub fn pbkdf2(password: &[u8], salt: &[u8], iterations: u32) -> [u8; 32] {
    let mut k = Pbkdf2::start(password, salt, iterations);
    loop {
        if let Some(out) = k.step(u32::MAX) {
            return out;
        }
    }
}
