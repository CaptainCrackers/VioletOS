//! The messages of the phone's KeyMint application (`keymaster64`, resident in
//! the secure world), and what the key page (keypage.rs) asks of it: make a
//! key, use a key.
//!
//! A request is [command u32 LE][CBOR map]; a reply is [status i32 LE]
//! [length u32 LE][CBOR map]. The bytes are those of the RAM trial
//! (targets/moto-g-play-2024/loader/key_msg.h), which a phone answered:
//! tests/key_vectors.inc holds both to the same ones. `Wire` carries a message
//! to the key store and back, so a host test can play the key store. Every
//! reply is untrusted: lengths are checked against what is left.
//!
//! Not here: giving up an operation whose `finish` failed. The trial never
//! needed that command and its number is not known, so such an operation stays
//! open in the key store until it drops it or the phone restarts.

use core::sync::atomic::{compiler_fence, Ordering};

use super::keypage::{Answer, Page, BLOB_MAX, DONE, FAILED, INTERVAL, MAKE, REFUSED, TOO_SOON, USE};

/// How messages reach the key store.
pub trait Wire {
    /// Send `req` once and copy the reply into `rsp`. Returns the reply's
    /// whole length, which may be more than `rsp` took. An error says the call
    /// itself failed; the key store may have acted on the message or not, so
    /// nobody sends it again.
    fn send(&mut self, req: &[u8], rsp: &mut [u8]) -> Result<usize, ()>;
    /// Milliseconds that only go forward (and wrap).
    fn now_ms(&mut self) -> u32;
}

const GET_VERSION: u32 = 0x200;
const SET_VERSION: u32 = 0x207;
const DATE_SUPPORT: u32 = 0x215;
const CONFIGURE: u32 = 0x2116;
const GENERATE_KEY: u32 = 0x3108;
const BEGIN: u32 = 0x310f;
const FINISH: u32 = 0x3112;
const HAL_VERSION: u32 = 0x3121;

// Map keys.
const KEY_INTEGER: u32 = 0x0b;
const KEY_PARAM_COUNT: u32 = 0x16;
const KEY_BLOB: u32 = 0x17;
const KEY_OPERATION: u32 = 0x22;
const KEY_INPUT: u32 = 0x23;
const KEY_OUTPUT: u32 = 0x24;
const KEY_ATTEST: u32 = 0x33;
const KEY_NOT_BEFORE: u32 = 0x34;
const KEY_NOT_AFTER: u32 = 0x35;
const KEY_ISSUER: u32 = 0x36;

// Android KeyMint tags (type << 28 | number) and the values used here.
const TAG_PURPOSE: u32 = 0x2000_0001;
const TAG_ALGORITHM: u32 = 0x1000_0002;
const TAG_KEY_SIZE: u32 = 0x3000_0003;
const TAG_DIGEST: u32 = 0x2000_0005;
const TAG_MIN_MAC_LENGTH: u32 = 0x3000_0008;
const TAG_MIN_SECONDS_BETWEEN_OPS: u32 = 0x3000_0193;
const TAG_OS_VERSION: u32 = 0x3000_02c1;
const TAG_OS_PATCHLEVEL: u32 = 0x3000_02c2;
const TAG_VENDOR_PATCHLEVEL: u32 = 0x3000_02ce;
const TAG_MAC_LENGTH: u32 = 0x3000_03eb;
const TAG_NO_AUTH_REQUIRED: u32 = 0x7000_01f7;
const PURPOSE_SIGN: u64 = 2;
const ALGORITHM_HMAC: u64 = 128;
const DIGEST_SHA_2_256: u64 = 4;

/// The system version and patch dates (YYYYMM) every key is bound to. NEVER
/// change them, whatever Android release the phone's firmware came from: the
/// key store then refuses every key made before (-62), and with them the
/// owner's passcode.
const OS_VERSION: u64 = 140_000;
const OS_PATCH: u64 = 202_608;
const VENDOR_PATCH: u64 = 202_608;

// Statuses (KeyMint's ErrorCode).
const KEY_RATE_LIMIT_EXCEEDED: i32 = -54;
/// What the key store answers about a key it will never take: wrong purpose
/// (-3), algorithm (-5) or digest (-13) for it, outside its dates (-24, -25),
/// altered or another phone's (-33), used up (-56), made under another
/// version or patch date (-62).
const KEY_REFUSED: [i32; 8] = [-3, -5, -13, -24, -25, -33, -56, -62];

// ---- Writing ----

struct Out<'a> {
    buf: &'a mut [u8],
    len: usize,
    /// Sticks once anything does not fit.
    bad: bool,
}

impl<'a> Out<'a> {
    fn start(buf: &'a mut [u8], command: u32, pairs: u64) -> Out<'a> {
        let mut o = Out { buf, len: 0, bad: false };
        o.raw(&command.to_le_bytes());
        o.head(5, pairs);
        o
    }
    fn raw(&mut self, bytes: &[u8]) {
        match self.buf.get_mut(self.len..self.len + bytes.len()) {
            Some(to) => {
                to.copy_from_slice(bytes);
                self.len += bytes.len();
            }
            None => self.bad = true,
        }
    }
    fn head(&mut self, major: u8, v: u64) {
        let (info, extra) = match v {
            0..=23 => (v as u8, 0),
            24..=0xff => (24, 1),
            0x100..=0xffff => (25, 2),
            0x1_0000..=0xffff_ffff => (26, 4),
            _ => (27, 8),
        };
        self.raw(&[major << 5 | info]);
        self.raw(&v.to_be_bytes()[8 - extra..]);
    }
    fn uint(&mut self, key: u32, v: u64) {
        self.head(0, key as u64);
        self.head(0, v);
    }
    fn bytes(&mut self, key: u32, b: &[u8]) {
        self.head(0, key as u64);
        self.head(2, b.len() as u64);
        self.raw(b);
    }
    fn date(&mut self, key: u32, tm: &[u16; 9]) {
        self.head(0, key as u64);
        self.head(4, 9);
        for v in tm {
            self.head(0, *v as u64);
        }
    }
    fn done(self) -> Option<usize> {
        (!self.bad).then_some(self.len)
    }
}

pub fn hal_version(buf: &mut [u8]) -> Option<usize> {
    let mut o = Out::start(buf, HAL_VERSION, 1);
    o.uint(KEY_INTEGER, 200); // KeyMint 2
    o.done()
}

pub fn configure(buf: &mut [u8]) -> Option<usize> {
    let mut o = Out::start(buf, CONFIGURE, 4);
    o.uint(KEY_PARAM_COUNT, 3);
    o.uint(TAG_OS_VERSION, OS_VERSION);
    o.uint(TAG_OS_PATCHLEVEL, OS_PATCH);
    o.uint(TAG_VENDOR_PATCHLEVEL, VENDOR_PATCH);
    o.done()
}

/// A 256-bit HMAC-SHA-256 key that never leaves the secure world in the clear
/// and rests `INTERVAL` seconds between uses. No rollback resistance and no
/// use limit: those make the key store write to secure storage.
pub fn generate(buf: &mut [u8]) -> Option<usize> {
    const FROM: [u16; 9] = [0, 0, 0, 1, 0, 100, 6, 0, 0]; // 2000-01-01
    const UNTIL: [u16; 9] = [59, 59, 23, 31, 11, 149, 5, 364, 0]; // 2049-12-31
    let mut o = Out::start(buf, GENERATE_KEY, 11);
    o.uint(KEY_PARAM_COUNT, 7);
    o.uint(TAG_PURPOSE, PURPOSE_SIGN);
    o.uint(TAG_ALGORITHM, ALGORITHM_HMAC);
    o.uint(TAG_KEY_SIZE, 256);
    o.uint(TAG_DIGEST, DIGEST_SHA_2_256);
    o.uint(TAG_MIN_MAC_LENGTH, 256);
    o.head(0, TAG_NO_AUTH_REQUIRED as u64);
    o.raw(&[0xf5]); // true
    o.uint(TAG_MIN_SECONDS_BETWEEN_OPS, INTERVAL as u64);
    // No attestation, but the stock library always sends the empty fields.
    o.head(0, KEY_ATTEST as u64);
    o.head(5, 3);
    o.bytes(KEY_BLOB, &[]);
    o.uint(KEY_PARAM_COUNT, 0);
    o.bytes(KEY_ISSUER, &[]);
    o.date(KEY_NOT_BEFORE, &FROM);
    o.date(KEY_NOT_AFTER, &UNTIL);
    o.done()
}

pub fn begin(buf: &mut [u8], blob: &[u8]) -> Option<usize> {
    let mut o = Out::start(buf, BEGIN, 5);
    o.uint(KEY_PARAM_COUNT, 3);
    o.uint(TAG_DIGEST, DIGEST_SHA_2_256);
    o.uint(TAG_MAC_LENGTH, 256);
    o.uint(TAG_PURPOSE, PURPOSE_SIGN);
    o.bytes(KEY_BLOB, blob);
    o.done()
}

pub fn finish(buf: &mut [u8], operation: u64, message: &[u8]) -> Option<usize> {
    let mut o = Out::start(buf, FINISH, 2);
    o.uint(KEY_OPERATION, operation);
    o.bytes(KEY_INPUT, message);
    o.done()
}

/// The messages that are plain words.
fn words(buf: &mut [u8], w: &[u32]) -> Option<usize> {
    let mut o = Out { buf, len: 0, bad: false };
    for v in w {
        o.raw(&v.to_le_bytes());
    }
    o.done()
}

// ---- Reading ----

fn head(p: &mut &[u8]) -> Option<(u8, u64)> {
    let (&b, rest) = p.split_first()?;
    let info = b & 31;
    let extra = match info {
        0..=23 => 0,
        24..=27 => 1usize << (info - 24),
        _ => return None,
    };
    let v = rest.get(..extra)?.iter().fold(0, |v, b| v << 8 | *b as u64);
    *p = &rest[extra..];
    Some((b >> 5, if extra == 0 { info as u64 } else { v }))
}

fn skip(p: &mut &[u8], depth: u32) -> Option<()> {
    if depth > 6 {
        return None;
    }
    let (major, v) = head(p)?;
    match major {
        2 | 3 => *p = p.get(usize::try_from(v).ok()?..)?,
        4 | 5 => {
            // Each takes a byte at least, so a longer count cannot be true.
            if v > p.len() as u64 {
                return None;
            }
            for _ in 0..v * (major as u64 - 3) {
                skip(p, depth + 1)?;
            }
        }
        6 => skip(p, depth + 1)?,
        _ => {}
    }
    Some(())
}

/// What is left of the reply map `p` at the value of `key`.
fn find(mut p: &[u8], key: u32) -> Option<&[u8]> {
    let (5, pairs) = head(&mut p)? else { return None };
    if pairs > p.len() as u64 {
        return None;
    }
    for _ in 0..pairs {
        // A map key may itself be a negative number, which is one head.
        match head(&mut p)? {
            (0, k) if k == key as u64 => return Some(p),
            (0 | 1, _) => skip(&mut p, 0)?,
            _ => return None,
        }
    }
    None
}

pub fn find_uint(map: &[u8], key: u32) -> Option<u64> {
    match head(&mut find(map, key)?)? {
        (0, v) => Some(v),
        _ => None,
    }
}

pub fn find_bytes(map: &[u8], key: u32) -> Option<&[u8]> {
    let mut p = find(map, key)?;
    match head(&mut p)? {
        (2, n) => p.get(..usize::try_from(n).ok()?),
        _ => None,
    }
}

// ---- Using the key store ----

/// Zero `b` with writes the compiler keeps: these bytes may unlock the disk.
pub fn wipe(b: &mut [u8]) {
    for v in b {
        unsafe { core::ptr::write_volatile(v, 0) };
    }
    compiler_fence(Ordering::SeqCst);
}

pub struct KeyStore {
    /// It took its configuration, so it makes and uses keys.
    ready: bool,
    /// The key used last and when, to say how long it still rests.
    last: [u8; BLOB_MAX],
    last_len: usize,
    last_ms: u32,
    req: [u8; 512],
    rsp: [u8; 4096],
}

impl KeyStore {
    pub const fn new() -> KeyStore {
        KeyStore { ready: false, last: [0; BLOB_MAX], last_len: 0, last_ms: 0, req: [0; 512], rsp: [0; 4096] }
    }

    /// Send what `build` writes, and hand `read` the reply's status and map.
    /// None: no such reply. Both buffers are zero again after it.
    fn exchange<T>(
        &mut self,
        wire: &mut impl Wire,
        build: impl FnOnce(&mut [u8]) -> Option<usize>,
        read: impl FnOnce(i32, &[u8]) -> T,
    ) -> Option<T> {
        let got = match build(&mut self.req) {
            Some(n) => wire.send(&self.req[..n], &mut self.rsp).ok(),
            None => None,
        };
        let out = got.and_then(|n| {
            let rsp = &self.rsp[..n.min(self.rsp.len())];
            let status = i32::from_le_bytes(rsp.get(..4)?.try_into().ok()?);
            let len = u32::from_le_bytes(rsp.get(4..8)?.try_into().ok()?) as usize;
            let map = &rsp[8..];
            Some(read(status, &map[..len.min(map.len())]))
        });
        wipe(&mut self.req);
        wipe(&mut self.rsp);
        out
    }

    /// The stock service's own opening: versions, then KeyMint 2, then the
    /// system's version and dates, without which the key store makes no key
    /// (-64). `configured`: an earlier life of this service did all that since
    /// the phone started, and the key store still holds it. As in the trial
    /// only the last message's status decides.
    pub fn open(&mut self, wire: &mut impl Wire, configured: bool) -> bool {
        self.ready = configured || self.opening(wire).is_some();
        self.ready
    }
    fn opening(&mut self, wire: &mut impl Wire) -> Option<()> {
        let seen = |_: i32, _: &[u8]| ();
        self.exchange(wire, |b| words(b, &[GET_VERSION]), seen)?;
        self.exchange(wire, |b| words(b, &[SET_VERSION, 4, 5, 4, 5, 0]), seen)?;
        self.exchange(wire, hal_version, seen)?;
        self.exchange(wire, |b| words(b, &[DATE_SUPPORT, 0, 0]), seen)?;
        (self.exchange(wire, configure, |status, _| status)? == 0).then_some(())
    }

    /// One MAC of `message` under the sealed key `blob`. Each message is sent
    /// once: a begin that may have reached the key store has used the key.
    fn mac(&mut self, wire: &mut impl Wire, blob: &[u8], message: &[u8; 32]) -> Answer {
        let Some((status, operation)) =
            self.exchange(wire, |b| begin(b, blob), |status, map| (status, find_uint(map, KEY_OPERATION)))
        else {
            // Used or not, nobody knows: its rest is counted afresh.
            self.last_len = 0;
            return Answer::fail(FAILED);
        };
        if status == KEY_RATE_LIMIT_EXCEEDED {
            return Answer { wait: self.rest(wire, blob), ..Answer::fail(TOO_SOON) };
        }
        if KEY_REFUSED.contains(&status) {
            return Answer::fail(REFUSED);
        }
        if status != 0 {
            return Answer::fail(FAILED);
        }
        self.last = [0; BLOB_MAX];
        self.last_len = blob.len().min(BLOB_MAX);
        self.last[..self.last_len].copy_from_slice(&blob[..self.last_len]);
        self.last_ms = wire.now_ms();
        let Some(operation) = operation else {
            return Answer::fail(FAILED);
        };
        self.exchange(
            wire,
            |b| finish(b, operation, message),
            |status, map| {
                let mac = find_bytes(map, KEY_OUTPUT).and_then(|m| m.try_into().ok());
                match mac {
                    Some(mac) if status == 0 => Answer { mac, ..Answer::fail(DONE) },
                    _ => Answer::fail(FAILED),
                }
            },
        )
        .unwrap_or(Answer::fail(FAILED))
    }

    /// Seconds until the key store takes `blob` again: from this service's own
    /// clock if it used that key last, else the whole interval.
    fn rest(&mut self, wire: &mut impl Wire, blob: &[u8]) -> u32 {
        if self.last_len == 0 || self.last[..self.last_len] != *blob {
            return INTERVAL;
        }
        let gone = wire.now_ms().wrapping_sub(self.last_ms);
        (INTERVAL * 1000).saturating_sub(gone).div_ceil(1000).max(1)
    }

    /// A new sealed key, and the MAC of `message` under it: a key's first use
    /// is not held back.
    fn make(&mut self, wire: &mut impl Wire, message: &[u8; 32]) -> Answer {
        let mut blob = [0; BLOB_MAX];
        let len = self
            .exchange(wire, generate, |status, map| {
                let made = find_bytes(map, KEY_BLOB).filter(|b| status == 0 && !b.is_empty())?;
                blob.get_mut(..made.len())?.copy_from_slice(made);
                Some(made.len())
            })
            .flatten();
        let Some(len) = len else {
            return Answer::fail(FAILED);
        };
        let made = self.mac(wire, &blob[..len], message);
        // Whatever stopped a key made this instant is the key store's failure.
        if made.status != DONE {
            return Answer::fail(FAILED);
        }
        Answer { blob, len, ..made }
    }

    /// Answer the request on the key page, if there is one.
    pub fn serve(&mut self, page: &Page, wire: &mut impl Wire) {
        let Some(mut r) = page.take() else { return };
        let mut a = match r.op {
            MAKE if self.ready => self.make(wire, &r.message),
            USE if self.ready => self.mac(wire, &r.blob[..r.len], &r.message),
            _ => Answer::fail(FAILED),
        };
        page.answer(r.seq, &a);
        wipe(&mut r.message);
        wipe(&mut a.mac);
    }
}
