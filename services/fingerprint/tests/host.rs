//! Host test of the key service: keymint.rs against a key store played here,
//! asked through the same page (keypage.rs) Display asks through.

#[allow(dead_code)]
#[path = "../keymint.rs"]
mod keymint;
#[allow(dead_code)]
#[path = "../keypage.rs"]
mod keypage;

use keymint::{KeyStore, Wire};
use keypage::{Page, BLOB_MAX, DONE, FAILED, INTERVAL, MAKE, PAGE, REFUSED, TOO_SOON, USE};

/// The bytes the trial's C sends (../../../targets/moto-g-play-2024/test_key_msg.c).
fn vector(name: &str) -> Vec<u8> {
    let text = include_str!("key_vectors.inc");
    let line = text.lines().find_map(|l| l.strip_prefix(&format!("VECTOR({name}, \""))).expect(name);
    let hex = line.strip_suffix("\")").unwrap();
    (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
}
fn sealed() -> Vec<u8> {
    (0..190u32).map(|i| (i * 7 + 1) as u8).collect()
}
fn message() -> [u8; 32] {
    core::array::from_fn(|i| 0xa0 + i as u8)
}

type Writer = fn(&mut [u8]) -> Option<usize>;
fn written(f: impl Fn(&mut [u8]) -> Option<usize>) -> Vec<u8> {
    let mut b = vec![0; 1024];
    let n = f(&mut b).unwrap();
    b.truncate(n);
    b
}

#[test]
fn the_messages_are_the_trials_byte_for_byte() {
    assert_eq!(written(keymint::hal_version), vector("hal_version"));
    assert_eq!(written(keymint::configure), vector("configure"));
    assert_eq!(written(keymint::generate), vector("generate"));
    assert_eq!(written(|b| keymint::begin(b, &sealed())), vector("begin"));
    assert_eq!(written(|b| keymint::finish(b, 0x0102_0304_0506_0708, &message())), vector("finish"));
}

#[test]
fn a_message_that_does_not_fit_is_none() {
    for f in [keymint::hal_version as Writer, keymint::configure, keymint::generate] {
        let whole = written(f).len();
        for room in 0..whole {
            assert_eq!(f(&mut vec![0; room]), None);
        }
        assert_eq!(f(&mut vec![0; whole]), Some(whole));
    }
    assert_eq!(keymint::begin(&mut [0; 100], &sealed()), None);
}

const OPERATION: u64 = 0xffff_ffff_0000_0001;

#[derive(Clone, Copy, PartialEq, Debug)]
enum Trouble {
    None,
    /// The call fails (and the message may have arrived).
    Call(u32),
    /// The application answers this status.
    Status(u32, i32),
    /// The reply ends after so many bytes.
    Cut(u32, usize),
}

/// A key store with the rule the real one has: a key rests between uses.
struct Phone {
    ms: u32,
    /// Sealed keys made, and when each was used last.
    keys: Vec<(Vec<u8>, Option<u32>)>,
    configured: bool,
    open: Option<Vec<u8>>,
    trouble: Trouble,
    seen: Vec<u32>,
}

fn phone() -> Phone {
    Phone { ms: u32::MAX - 5_000, keys: vec![], configured: false, open: None, trouble: Trouble::None, seen: vec![] }
}

fn mac_of(blob: &[u8], message: &[u8]) -> [u8; 32] {
    core::array::from_fn(|i| message[i] ^ blob[i] ^ 0x5a)
}

fn reply(status: i32, map: &[u8]) -> Vec<u8> {
    [&status.to_le_bytes()[..], &(map.len() as u32).to_le_bytes(), map].concat()
}

fn noise(seed: &mut u64) -> u8 {
    *seed ^= *seed << 13;
    *seed ^= *seed >> 7;
    *seed ^= *seed << 17;
    (*seed >> 24) as u8
}

impl Phone {
    fn answer(&mut self, req: &[u8]) -> Vec<u8> {
        let command = u32::from_le_bytes(req[..4].try_into().unwrap());
        let map = &req[4..];
        match command {
            0x200 => [0u32, 4, 1, 4, 0x3f4].iter().flat_map(|w| w.to_le_bytes()).collect(),
            0x207 | 0x3121 | 0x215 => reply(0, &[0xa0]),
            0x2116 => {
                assert_eq!(req, vector("configure"));
                self.configured = true;
                reply(0, &[0xa0])
            }
            _ if !self.configured => reply(-64, &[]),
            0x3108 => {
                assert_eq!(req, vector("generate"));
                let blob: Vec<u8> = (0..197).map(|i| (i as u8) ^ (self.keys.len() as u8 + 1)).collect();
                self.keys.push((blob.clone(), None));
                // Other fields first, as a reply may have them: a map with a negative key.
                reply(0, &[&[0xa2, 0x18, 0x33, 0xa1, 0x20, 0x82, 2, 3, 0x17, 0x58, 197][..], &blob].concat())
            }
            0x310f => {
                let blob = keymint::find_bytes(map, 0x17).unwrap().to_vec();
                assert_eq!(req, written(|b| keymint::begin(b, &blob)));
                let Some(key) = self.keys.iter_mut().find(|k| k.0 == blob) else { return reply(-33, &[]) };
                if key.1.is_some_and(|at| self.ms.wrapping_sub(at) < INTERVAL * 1000) {
                    return reply(-54, &[]);
                }
                key.1 = Some(self.ms);
                self.open = Some(blob);
                reply(0, &[&[0xa1, 0x18, 0x22, 0x1b][..], &OPERATION.to_be_bytes()].concat())
            }
            0x3112 => {
                assert_eq!(keymint::find_uint(map, 0x22), Some(OPERATION));
                let message = keymint::find_bytes(map, 0x23).unwrap();
                let mac = mac_of(&self.open.take().unwrap(), message);
                reply(0, &[&[0xa1, 0x18, 0x24, 0x58, 32][..], &mac].concat())
            }
            c => panic!("unknown command {c:#x}"),
        }
    }
}

impl Wire for Phone {
    fn send(&mut self, req: &[u8], rsp: &mut [u8]) -> Result<usize, ()> {
        assert!(rsp.iter().all(|b| *b == 0), "the reply buffer was not wiped");
        let command = u32::from_le_bytes(req[..4].try_into().unwrap());
        self.seen.push(command);
        let mut r = self.answer(req);
        match self.trouble {
            Trouble::Call(c) if c == command => return Err(()),
            Trouble::Status(c, s) if c == command => r = reply(s, &r[8..]),
            Trouble::Cut(c, n) if c == command => r.truncate(n),
            _ => {}
        }
        rsp[..r.len()].copy_from_slice(&r);
        Ok(r.len())
    }
    fn now_ms(&mut self) -> u32 {
        self.ms
    }
}

#[repr(align(4096))]
struct Memory([u8; PAGE]);

/// Display, the page and the service, as on the phone.
struct Bench {
    memory: Box<Memory>,
    store: KeyStore,
    phone: Phone,
}
impl Bench {
    fn new(mut phone: Phone) -> Bench {
        let mut store = KeyStore::new();
        let ready = store.open(&mut phone, false);
        let mut b = Bench { memory: Box::new(Memory([0; PAGE])), store, phone };
        b.page().announce(ready, true);
        b.phone.seen.clear();
        b
    }
    fn page(&mut self) -> Page {
        unsafe { Page::new(self.memory.0.as_mut_ptr()) }
    }
    fn ask(&mut self, op: u32, message: &[u8; 32], blob: &[u8]) -> keypage::Answer {
        let page = self.page();
        let seq = page.ask(op, message, blob).unwrap();
        assert!(page.answered(seq).is_none());
        self.store.serve(&page, &mut self.phone);
        let a = page.answered(seq).expect("an answer to every request");
        // Nothing to take twice, and neither secret stays on the page.
        self.store.serve(&page, &mut self.phone);
        assert_eq!(self.memory.0[keypage::MESSAGE..keypage::MESSAGE + 32], [0; 32]);
        assert_eq!(self.memory.0[keypage::MAC..keypage::MAC + 32], [0; 32]);
        a
    }
    /// A key made while all was well.
    fn key(&mut self) -> Vec<u8> {
        let a = self.ask(MAKE, &message(), &[]);
        assert_eq!(a.status, DONE);
        a.blob[..a.len].to_vec()
    }
}

#[test]
fn opens_in_the_trials_order() {
    let mut phone = phone();
    assert!(KeyStore::new().open(&mut phone, false));
    assert_eq!(phone.seen, [0x200, 0x207, 0x3121, 0x215, 0x2116]);

    // User space was rebuilt: the key store is configured, and is told nothing again.
    phone.seen.clear();
    let mut later = KeyStore::new();
    assert!(later.open(&mut phone, true));
    assert_eq!(phone.seen, []);

    let mut broken = self::phone();
    broken.trouble = Trouble::Status(0x2116, -1000);
    assert!(!KeyStore::new().open(&mut broken, false));
    for command in [0x200, 0x207, 0x3121, 0x215, 0x2116] {
        let mut broken = self::phone();
        broken.trouble = Trouble::Call(command);
        assert!(!KeyStore::new().open(&mut broken, false));
        assert_eq!(broken.seen.last(), Some(&command), "stopped there, and not sent twice");
    }
}

#[test]
fn makes_a_key_and_uses_it() {
    let mut b = Bench::new(phone());
    assert_eq!(b.page().state(), Some((true, true)));
    let made = b.ask(MAKE, &message(), &[]);
    assert_eq!((made.status, made.len), (DONE, 197));
    let blob = made.blob[..made.len].to_vec();
    assert_eq!(made.mac, mac_of(&blob, &message()));
    assert_eq!(b.phone.seen, [0x3108, 0x310f, 0x3112]);

    b.phone.ms = b.phone.ms.wrapping_add(INTERVAL * 1000); // and the clock wraps on the way
    let other = [7; 32];
    let used = b.ask(USE, &other, &blob);
    assert_eq!((used.status, used.mac, used.len), (DONE, mac_of(&blob, &other), 0));
}

#[test]
fn says_how_long_a_key_still_rests() {
    let mut b = Bench::new(phone());
    let blob = b.key();
    for (later, wait) in [(0, INTERVAL), (1, INTERVAL), (12_000, INTERVAL - 12), (17_500, 1)] {
        b.phone.ms = b.phone.ms.wrapping_add(later);
        let a = b.ask(USE, &message(), &blob);
        assert_eq!((a.status, a.wait, a.mac), (TOO_SOON, wait, [0; 32]), "after {later}");
    }
    // Another key between them: this one's last use is not known any more.
    b.key();
    let a = b.ask(USE, &message(), &blob);
    assert_eq!((a.status, a.wait), (TOO_SOON, INTERVAL));
    // Nor is it to a service that was rebuilt.
    b.store = KeyStore::new();
    b.store.open(&mut b.phone, true);
    let a = b.ask(USE, &message(), &blob);
    assert_eq!((a.status, a.wait), (TOO_SOON, INTERVAL));
}

#[test]
fn tells_a_refused_key_from_a_failed_key_store() {
    let mut b = Bench::new(phone());
    let blob = b.key();
    let mut altered = blob.clone();
    altered[100] ^= 1;
    assert_eq!(b.ask(USE, &message(), &altered).status, REFUSED);
    assert_eq!(b.ask(USE, &message(), &[]).status, REFUSED);
    b.phone.ms = b.phone.ms.wrapping_add(INTERVAL * 1000);
    for (status, want) in [(-62, REFUSED), (-33, REFUSED), (-64, FAILED), (-31, FAILED), (-1000, FAILED), (1, FAILED)] {
        b.phone.trouble = Trouble::Status(0x310f, status);
        assert_eq!(b.ask(USE, &message(), &blob).status, want, "{status}");
        b.phone.ms = b.phone.ms.wrapping_add(INTERVAL * 1000);
    }
    // In the middle of it, or about a key just made, nothing is said about the key.
    b.phone.trouble = Trouble::Status(0x3112, -33);
    assert_eq!(b.ask(USE, &message(), &blob).status, FAILED);
    for command in [0x3108, 0x310f, 0x3112] {
        for status in [-33, -54] {
            b.phone.trouble = Trouble::Status(command, status);
            let a = b.ask(MAKE, &message(), &[]);
            assert_eq!((a.status, a.wait, a.len, a.mac), (FAILED, 0, 0, [0; 32]));
        }
    }
}

#[test]
fn a_failed_call_is_not_sent_again() {
    for command in [0x310f, 0x3112] {
        let mut b = Bench::new(phone());
        let blob = b.key();
        b.phone.ms = b.phone.ms.wrapping_add(INTERVAL * 1000);
        b.phone.trouble = Trouble::Call(command);
        b.phone.seen.clear();
        assert_eq!(b.ask(USE, &message(), &blob).status, FAILED);
        assert_eq!(b.phone.seen.iter().filter(|c| **c == command).count(), 1);
        // The message had arrived, so the key rests: for all this service knows, from now.
        b.phone.trouble = Trouble::None;
        let a = b.ask(USE, &message(), &blob);
        assert_eq!((a.status, a.wait), (TOO_SOON, INTERVAL));
    }
    let mut b = Bench::new(phone());
    b.phone.trouble = Trouble::Call(0x3108);
    assert_eq!(b.ask(MAKE, &message(), &[]).status, FAILED);
    assert_eq!(b.phone.seen, [0x3108]);
}

#[test]
fn a_key_store_that_did_not_open_fails_every_request() {
    let mut absent = phone();
    absent.trouble = Trouble::Call(0x200);
    let mut b = Bench::new(absent);
    assert_eq!(b.page().state(), Some((false, true)));
    for op in [MAKE, USE] {
        assert_eq!(b.ask(op, &message(), &sealed()).status, FAILED);
    }
    assert_eq!(b.phone.seen, []);
    let mut b = Bench::new(phone());
    assert_eq!(b.ask(77, &message(), &[]).status, FAILED);
    assert_eq!(b.phone.seen, []);
}

#[test]
fn a_request_from_before_the_service_started_is_answered() {
    for (trouble, want) in [(Trouble::None, DONE), (Trouble::Call(0x2116), FAILED)] {
        let mut memory = Box::new(Memory([0; PAGE]));
        let page = unsafe { Page::new(memory.0.as_mut_ptr()) };
        assert_eq!(page.state(), None);
        let seq = page.ask(MAKE, &message(), &[]).unwrap();

        let mut phone = phone();
        phone.trouble = trouble;
        let mut store = KeyStore::new();
        let ready = store.open(&mut phone, false);
        page.announce(ready, true);
        assert!(page.answered(seq).is_none());
        store.serve(&page, &mut phone);
        assert_eq!(page.answered(seq).unwrap().status, want);
    }
}

#[test]
fn a_reply_cut_short_anywhere_is_a_failure() {
    for (command, whole) in [(0x3108, 8 + 11 + 197), (0x310f, 8 + 12), (0x3112, 8 + 5 + 32)] {
        for n in 0..whole {
            let mut b = Bench::new(phone());
            b.phone.trouble = Trouble::Cut(command, n);
            let a = b.ask(MAKE, &message(), &[]);
            assert_eq!((a.status, a.len, a.mac), (FAILED, 0, [0; 32]), "{command:#x} cut at {n}");
        }
        let mut b = Bench::new(phone());
        b.phone.trouble = Trouble::Cut(command, whole);
        assert_eq!(b.ask(MAKE, &message(), &[]).status, DONE);
    }
}

#[test]
fn random_replies_do_no_harm() {
    let mut b = Bench::new(phone());
    let (mut done, mut failed) = (0, 0);
    let mut babble = Babble { command: 0, seed: 1 };
    for round in 0..300_000 {
        babble.command = [0x3108, 0x310f, 0x3112][round % 3];
        let page = b.page();
        let seq = page.ask(MAKE, &message(), &[]).unwrap();
        b.store.serve(&page, &mut babble);
        let a = page.answered(seq).unwrap();
        match a.status {
            DONE => {
                assert!(a.len > 0 && a.len <= BLOB_MAX);
                done += 1
            }
            FAILED => {
                assert_eq!((a.len, a.mac), (0, [0; 32]));
                failed += 1
            }
            s => panic!("status {s}"),
        }
    }
    assert!(failed > 1000 && done > 1000, "both kinds of reply came up: {done} {failed}");

    // The reader alone, on shorter maps and every kind of head.
    let mut s = 1;
    for _ in 0..1_000_000 {
        let mut x: Vec<u8> = (0..noise(&mut s) % 48).map(|_| noise(&mut s)).collect();
        if let Some(b) = x.first_mut() {
            *b = 0xa0 | *b & 7;
        }
        if let Some(v) = keymint::find_bytes(&x, 0x17) {
            assert!(v.len() < x.len());
        }
        keymint::find_uint(&x, 0x22);
    }
    // Absurd lengths and nesting.
    assert_eq!(keymint::find_bytes(&[0xa1, 0x17, 0x5b, 255, 255, 255, 255, 255, 255, 255, 255, 1], 0x17), None);
    assert_eq!(keymint::find_bytes(&[0xbb, 255, 255, 255, 255, 255, 255, 255, 255, 1, 1], 0x17), None);
    let mut deep = [0x81; 64];
    deep[..2].copy_from_slice(&[0xa1, 1]);
    assert_eq!(keymint::find_bytes(&deep, 0x17), None);
}

/// A key store that answers one command with random bytes behind a map's
/// first bytes, at a length that may lie, and every other one well.
struct Babble {
    command: u32,
    seed: u64,
}
impl Wire for Babble {
    fn send(&mut self, req: &[u8], rsp: &mut [u8]) -> Result<usize, ()> {
        let command = u32::from_le_bytes(req[..4].try_into().unwrap());
        let mut map = match command {
            0x3108 => [&[0xa1, 0x17, 0x58, 190][..], &sealed()].concat(),
            0x310f => vec![0xa1, 0x18, 0x22, 5],
            _ => [&[0xa1, 0x18, 0x24, 0x58, 32][..], &[9; 32]].concat(),
        };
        if command == self.command {
            // Its first bytes, up to the value's head, then noise.
            map.truncate(noise(&mut self.seed) as usize % 6);
            let n = noise(&mut self.seed) as usize * 2;
            map.extend((0..n).map(|_| noise(&mut self.seed)));
        }
        let mut r = reply(0, &map);
        if command == self.command && noise(&mut self.seed) & 3 == 0 {
            r[4..8].copy_from_slice(&[noise(&mut self.seed), noise(&mut self.seed) & 1, 0, noise(&mut self.seed) & 0x80]);
        }
        rsp[..r.len()].copy_from_slice(&r);
        Ok(r.len())
    }
    fn now_ms(&mut self) -> u32 {
        0
    }
}

#[test]
fn a_request_given_up_on_uses_no_key_and_the_next_one_is_whole() {
    let mut b = Bench::new(phone());
    let blob = b.key();
    b.phone.ms += INTERVAL * 1000 + 1000;
    let page = b.page();
    let old = page.ask(USE, &message(), &blob).unwrap();
    page.withdraw();
    b.phone.seen.clear();
    b.store.serve(&page, &mut b.phone);
    assert!(b.phone.seen.is_empty(), "nothing was sent to the key store");
    assert_eq!(page.answered(old).unwrap().status, FAILED);
    // The service copies a request just as Display replaces it: its answer is the old one's.
    let old = page.ask(USE, &[1; 32], &blob).unwrap();
    let taken = page.take().unwrap();
    let new = page.ask(USE, &message(), &blob).unwrap();
    page.answer(taken.seq, &keypage::Answer::fail(FAILED));
    assert!(taken.seq == old && page.answered(new).is_none());
    b.store.serve(&page, &mut b.phone);
    assert_eq!(page.answered(new).unwrap().status, DONE);
}
