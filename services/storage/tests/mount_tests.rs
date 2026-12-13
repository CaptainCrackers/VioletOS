//! Where /data's volume is (mount.rs, extent.rs `decide`), with the shipped
//! adapter between the filesystem and the disk driver: Storage's own
//! mount.rs over the stand-in driver (tests/block.rs), on QEMU-sized disks
//! and on one playing the handset, whose userdata extent comes and goes.
use crate::block::Disk;
use crate::extent::{self, Place};
use crate::files_tests::{bytes, Store, OPEN};
use crate::mount::{self, Mount, RECORD};
use crate::testdisk::*;
use crate::vfsproto::*;
use std::collections::BTreeMap;

/// QEMU's disk of 16 MiB: the volume goes after the installed apps.
const QEMU: usize = 32768;
/// A handset's claimed userdata, in the stand-in's numbering.
const USERDATA: Place = Place { first: 33000, count: 4096, raw: true };

std::thread_local! {
    /// What the runtime's random bytes are made from: the same every boot
    /// unless a test changes it.
    static ENTROPY_SEED: std::cell::Cell<u8> = const { std::cell::Cell::new(3) };
}

struct Boot {
    m: Box<Mount>,
    d: Disk,
    win: Vec<u8>,
    epoch: u32,
}
impl Boot {
    /// Storage starting on `dev`, its driver offering `offer` (None: as QEMU's does).
    fn new(dev: &TestDisk, offer: Option<Place>) -> (Boot, String) {
        Boot::start(dev, offer, mount::Root::Given(test_root()))
    }
    /// As `new`, with the root key from `root` (`OnDisk`: the handset's).
    fn start(dev: &TestDisk, offer: Option<Place>, root: mount::Root) -> (Boot, String) {
        let mut d = Disk::new(dev.clone());
        if let Some(p) = offer {
            d.offer = p;
        }
        let mut m = Box::new(Mount::new());
        m.set_root(root);
        let mut why = String::from_utf8_lossy(m.open(&mut d)).into_owned();
        let mut b = Boot { m, d, win: vec![0; WINDOW], epoch: 0 };
        if why.is_empty() {
            // The runtime's first request: the volume key, with its random bytes.
            let a = b.unlock(None);
            if a.state != crate::vfsproto::OPEN {
                why = String::from_utf8_lossy(&b.win[REPLY + KEYINFO..REPLY + answer(&b.win).len]).into_owned();
            }
        }
        b.epoch = b.call(HELLO, 0, "", b"").map_or(0, |_| b.epoch_seen());
        (b, why)
    }
    /// UNLOCK, as the runtime sends it (writeback.rs `key_call`).
    fn unlock(&mut self, secret: Option<&[u8; 32]>) -> KeyInfo {
        let seed = ENTROPY_SEED.with(|s| s.get());
        let mut data: Vec<u8> = (0..ENTROPY).map(|i| (i as u8).wrapping_mul(29).wrapping_add(seed)).collect();
        data.extend_from_slice(secret.map_or(&[][..], |s| &s[..]));
        let r = Req { op: UNLOCK, ..Req::default() };
        let n = encode(&mut self.win, &r, b"", b"", b"", &data).unwrap();
        self.m.serve(&mut self.d, &mut self.win, n, 0, mount::Caller::Display);
        let a = answer(&self.win);
        KeyInfo::decode(a.value, &self.win[REPLY..REPLY + a.len])
    }
    fn epoch_seen(&self) -> u32 {
        answer(&self.win).epoch
    }
    fn call(&mut self, op: u32, flags: u32, path: &str, data: &[u8]) -> Result<Vec<u8>, i32> {
        let r = Req { op, flags, offset: 0, len: 0, mode: if op == READ { DATA_MAX as u32 } else { 0o644 }, time: 9, epoch: self.epoch };
        let n = encode(&mut self.win, &r, path.as_bytes(), b"", b"", data).unwrap();
        self.m.serve(&mut self.d, &mut self.win, n, 0, mount::Caller::Runtime);
        let a = answer(&self.win);
        if a.status != 0 {
            return Err(a.status);
        }
        Ok(self.win[REPLY..REPLY + a.len].to_vec())
    }
    fn put(&mut self, path: &str, data: &[u8]) {
        self.call(PUT, FIRST | LAST, path, data).unwrap();
        self.call(COMMIT, 0, "", b"").unwrap();
    }
    fn read(&mut self, path: &str) -> Result<Vec<u8>, i32> {
        self.call(READ, 0, path, b"")
    }
}
pub fn test_root() -> crate::crypt::RootKey {
    crate::crypt::RootKey::new(&core::array::from_fn(|i| 0x40 + i as u8))
}
fn record(dev: &TestDisk) -> Option<(Place, bool)> {
    let image = dev.image();
    let s: [u8; 512] = image[RECORD * 512..RECORD * 512 + 512].try_into().unwrap();
    mount::parse(&s)
}
fn region(dev: &TestDisk, p: Place) -> Vec<u8> {
    dev.image()[p.first as usize * 512..(p.first + p.count) as usize * 512].to_vec()
}
fn old_lock(dev: &TestDisk) {
    let mut s = Store::new(dev);
    s.replace(OPEN, ".lock", b"old passcode").unwrap();
    s.replace(OPEN, ".grants", b"camera=notes").unwrap();
}

#[test]
fn the_rule_for_where_data_is() {
    let small = extent::small(2048);
    let qemu = Place { first: 28672, count: 4096, raw: false };
    assert_eq!(extent::small(2047), extent::NOWHERE);
    assert_eq!(extent::decide(None, qemu, small), Ok((qemu, true)));
    assert_eq!(extent::decide(None, extent::NOWHERE, extent::NOWHERE), Err(&b"DATA NO ROOM"[..]));
    assert_eq!(extent::decide(Some((qemu, false)), qemu, small), Ok((qemu, true)), "made, not yet filled");
    assert_eq!(extent::decide(Some((qemu, true)), qemu, small), Ok((qemu, false)), "never formatted or filled again");
    // Made in the first megabyte; userdata claimed since: it stays.
    assert_eq!(extent::decide(Some((small, true)), USERDATA, small), Ok((small, false)));
    // Made on userdata; this boot could not read the claim: nothing, not the small one.
    assert_eq!(extent::decide(Some((USERDATA, true)), small, small), Err(&b"DATA PLACE GONE"[..]));
    assert_eq!(extent::decide(Some((USERDATA, false)), small, small), Err(&b"DATA PLACE GONE"[..]));
    // A QEMU disk made smaller.
    assert_eq!(extent::decide(Some((qemu, true)), small, small), Err(&b"DATA PLACE GONE"[..]));
    // Record and header round trip; anything else is no record.
    let s = mount::record(USERDATA, true);
    assert_eq!(mount::parse(&s), Some((USERDATA, true)));
    let mut torn = s;
    torn[30] ^= 1;
    assert_eq!(mount::parse(&torn), None);
    assert_eq!(mount::parse(&[0; 512]), None);
}

#[test]
fn the_first_boot_places_the_volume_moves_the_old_files_in_and_says_so() {
    let dev = TestDisk::from_image(vec![0; QEMU * 512]);
    old_lock(&dev);
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!(why, "");
    let qemu = Place { first: extent::QEMU_FIRST as u32, count: extent::QEMU_SECTORS as u32, raw: false };
    assert_eq!(record(&dev), Some((qemu, true)));
    assert_eq!(b.read(".lock"), Ok(b"old passcode".to_vec()));
    // The volume is where extent.rs says and nowhere else: through the shipped adapter.
    let header = &dev.image()[extent::QEMU_FIRST * 512..extent::QEMU_FIRST * 512 + 24];
    assert_eq!(header, b"VioletOS data volume v1\n");
    b.put(".lock", b"new passcode");
    drop(b);
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!((why.as_str(), b.read(".lock")), ("", Ok(b"new passcode".to_vec())));
}

#[test]
fn a_volume_on_userdata_is_never_replaced_by_the_small_one() {
    let dev = TestDisk::from_image(vec![0; (USERDATA.first + USERDATA.count) as usize * 512]);
    old_lock(&dev);
    let (mut b, why) = Boot::new(&dev, Some(USERDATA));
    assert_eq!(why, "");
    b.put(".lock", b"new passcode");
    b.call(REMOVE, 0, ".grants", b"").unwrap();
    b.call(COMMIT, 0, "", b"").unwrap();
    drop(b);
    // A boot whose read of the claim failed offers the first megabyte.
    let small = extent::small(2048);
    let before = region(&dev, small);
    let (mut b, why) = Boot::new(&dev, Some(small));
    assert_eq!(why, "DATA PLACE GONE");
    assert_eq!(b.read(".lock"), Err(ENODEV), "not served: the runtime keeps the phone locked");
    assert_eq!(b.call(PUT, FIRST | LAST, "x", b"y"), Err(ENODEV));
    assert_eq!(region(&dev, small), before, "the small extent is neither formatted nor filled");
    drop(b);
    // The next boot that reads the claim has everything as it was.
    let (mut b, why) = Boot::new(&dev, Some(USERDATA));
    assert_eq!(why, "");
    assert_eq!(b.read(".lock"), Ok(b"new passcode".to_vec()));
    assert_eq!(b.read(".grants"), Err(ENOENT), "a revoked grant stays revoked");
}

#[test]
fn a_volume_made_before_userdata_was_claimed_stays_where_it_is() {
    let dev = TestDisk::from_image(vec![0; (USERDATA.first + USERDATA.count) as usize * 512]);
    old_lock(&dev);
    let small = extent::small(2048);
    let (mut b, why) = Boot::new(&dev, Some(small));
    assert_eq!(why, "");
    b.put(".lock", b"set on the small volume");
    drop(b);
    let (mut b, why) = Boot::new(&dev, Some(USERDATA));
    assert_eq!(why, "");
    assert_eq!(b.read(".lock"), Ok(b"set on the small volume".to_vec()), "not the old slots again");
    assert!(region(&dev, USERDATA).iter().all(|&x| x == 0), "userdata is not touched");
}

#[test]
fn a_volume_that_is_gone_is_lost_not_made_again_from_the_old_slots() {
    let dev = TestDisk::from_image(vec![0; QEMU * 512]);
    old_lock(&dev);
    let (mut b, _) = Boot::new(&dev, None);
    b.put(".lock", b"new passcode");
    drop(b);
    // Header and superblocks gone (wear, or someone with the medium).
    let at = extent::QEMU_FIRST * 512;
    dev.0.borrow_mut().image[at..at + 64 * 512].fill(0);
    let damaged = dev.image();
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!(why, "DATA LOST");
    assert_eq!(b.read(".lock"), Err(ENODEV), "neither the old passcode nor none");
    assert_eq!(dev.image(), damaged, "nothing is formatted over it");
}

#[test]
fn a_disk_with_no_room_or_no_record_answers_enodev_not_offline() {
    // Room for the old slots (.lock among them) but not for a volume.
    let dev = TestDisk::from_image(vec![0; 1500 * 512]);
    old_lock(&dev);
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!(why, "DATA NO ROOM");
    assert_eq!(b.read(".lock"), Err(ENODEV));
    // The record cannot be read: nothing is placed or formatted.
    let dev = TestDisk::from_image(vec![0; QEMU * 512]);
    dev.fail_at(Some(0));
    let (_, why) = Boot::new(&dev, None);
    assert_eq!(why, "DATA PLACE READ");
    // A QEMU disk made smaller: its volume is out of reach.
    let dev = TestDisk::from_image(vec![0; QEMU * 512]);
    drop(Boot::new(&dev, None));
    let small = TestDisk::from_image(dev.image()[..4096 * 512].to_vec());
    let (_, why) = Boot::new(&small, None);
    assert_eq!(why, "DATA PLACE GONE");
}

#[test]
fn a_cut_during_the_first_boot_leaves_the_old_files_or_nothing_yet() {
    let dev = TestDisk::from_image(vec![0; QEMU * 512]);
    old_lock(&dev);
    dev.record();
    drop(Boot::new(&dev, None));
    let s = dev.0.borrow();
    let want = BTreeMap::from([(".lock", b"old passcode".to_vec()), (".grants", b"camera=notes".to_vec())]);
    let images = sweep_par(&s.base, &s.log, |cut, image| {
        let dev = TestDisk::from_image(image);
        let (mut b, why) = Boot::new(&dev, None);
        assert_eq!(why, "", "cut {cut}");
        for (name, data) in &want {
            assert_eq!(b.read(name).as_ref(), Ok(data), "cut {cut}");
        }
        assert!(record(&dev).is_some_and(|(_, done)| done), "cut {cut}");
    });
    assert!(images > 20, "{images}");
}

#[test]
fn the_old_slots_are_read_a_slot_at_a_time_as_files_rs_has_them() {
    let dev = TestDisk::from_image(vec![0; 2048 * 512]);
    let mut s = Store::new(&dev);
    let mut want = BTreeMap::new();
    for k in 0..32u8 {
        let name = format!("f{k}");
        let data = bytes(k, 4096 - k as usize * 100);
        // Some twice, so that the newer bank is the other one.
        if k % 3 == 0 {
            s.replace(OPEN, &name, b"first").unwrap();
        }
        s.replace(OPEN, &name, &data).unwrap();
        want.insert(name, data);
    }
    assert_eq!(s.list(OPEN).unwrap(), want, "files.rs itself");
    let mut d = Disk::new(dev.clone());
    let mut got = BTreeMap::new();
    let mut out = [0u8; 4096];
    for slot in 0..crate::legacy::SLOTS {
        let (name, len) = crate::legacy::file(&mut d, slot, &mut out).unwrap().unwrap();
        let n = name.iter().position(|&c| c == 0).unwrap_or(16);
        got.insert(String::from_utf8(name[..n].to_vec()).unwrap(), out[..len].to_vec());
    }
    assert_eq!(got, want);
    assert!(d.reads <= 32 * 10, "{} sector reads for 32 full slots", d.reads);
    // A page that does not match its checksum: the slot cannot be read.
    let image = dev.image();
    let at = (0..2048).find(|s| image[s * 512..(s + 1) * 512] == want["f5"][..512]).unwrap();
    dev.0.borrow_mut().image[at * 512] ^= 1;
    let mut d = Disk::new(dev.clone());
    let failed = (0..32).filter(|&k| crate::legacy::file(&mut d, k, &mut out).is_err()).count();
    assert_eq!(failed, 1, "the slot holding that page");
}

#[test]
fn files_and_installed_apps_are_ciphertext_on_the_disk_and_closed_until_unlocked() {
    let dev = TestDisk::new(QEMU);
    let marker = b"PLAINTEXT-MARKER-in-a-file-0123456789";
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!(why, "");
    b.put("notes", marker);
    // An installed app's sector through the APPS cipher.
    let mut win = vec![0u8; 128 * 512];
    win[..marker.len()].copy_from_slice(marker);
    assert_eq!(b.m.apps(&mut b.d, true, 9, 1, &mut win), Ok(1));
    assert_eq!(b.m.apps(&mut b.d, true, 0, 0, &mut win), Ok(0), "flush");
    let image = dev.image();
    assert!(!image.windows(16).any(|w| w == &marker[..16]), "neither the file nor the app is on the disk in the clear");
    assert!(!image.windows(5).any(|w| w == b"notes"), "nor the file's name");
    let mut back = vec![0u8; 128 * 512];
    assert_eq!(b.m.apps(&mut b.d, false, 9, 1, &mut back), Ok(1));
    assert_eq!(&back[..marker.len()], &marker[..]);
    // A new boot before the UNLOCK: nothing is served, the apps are not readable.
    let mut d = Disk::new(dev.clone());
    let mut m = Box::new(Mount::new());
    m.set_root(mount::Root::Given(test_root()));
    assert!(m.open(&mut d).is_empty());
    assert_eq!(m.apps(&mut d, false, 9, 1, &mut back), Err(mount::AppsError::Offline));
    assert_eq!(m.apps(&mut d, false, 0, 0, &mut back), Ok(extent::QEMU_APP_SECTORS as u32), "its size is no secret");
    let mut c = Boot { m, d, win: vec![0; WINDOW], epoch: 0 };
    assert_eq!(c.call(HELLO, 0, "", b""), Err(ENODEV));
    assert_eq!(c.unlock(None).state, crate::vfsproto::OPEN);
    c.epoch = c.call(HELLO, 0, "", b"").map(|_| c.epoch_seen()).unwrap();
    assert_eq!(c.read("notes"), Ok(marker.to_vec()));
    // Another root key: closed, and the disk as it was.
    let image = dev.image();
    let mut d = Disk::new(dev.clone());
    let mut m = Box::new(Mount::new());
    m.set_root(mount::Root::Given(crate::crypt::RootKey::new(&[9; 32])));
    m.open(&mut d);
    let mut e = Boot { m, d, win: vec![0; WINDOW], epoch: 0 };
    assert_eq!(e.unlock(None).state, crate::vfsproto::CLOSED);
    assert_eq!(e.call(HELLO, 0, "", b""), Err(ENODEV));
    assert_eq!(dev.image(), image);
}

#[test]
fn a_passcode_set_through_storage_is_needed_counted_and_changed_without_rewriting_data() {
    let dev = TestDisk::new(QEMU);
    let (mut b, _) = Boot::new(&dev, None);
    b.put("notes", b"kept");
    let secret = |n: u8| [n; 32];
    let setpin = |b: &mut Boot, old: Option<[u8; 32]>, new: Option<[u8; 32]>| -> KeyInfo {
        let mut data = vec![7u8; ENTROPY];
        let flags = old.map_or(0, |_| KEY_OLD) | new.map_or(0, |_| KEY_NEW | KEY_ALNUM);
        data.extend_from_slice(&flags.to_le_bytes());
        data.extend_from_slice(&1000u32.to_le_bytes());
        data.extend_from_slice(&[3; 16]);
        data.extend_from_slice(&old.unwrap_or([0; 32]));
        data.extend_from_slice(&new.unwrap_or([0; 32]));
        let r = Req { op: SETPIN, ..Req::default() };
        let n = encode(&mut b.win, &r, b"", b"", b"", &data).unwrap();
        b.m.serve(&mut b.d, &mut b.win, n, 0, mount::Caller::Display);
        let a = answer(&b.win);
        KeyInfo::decode(a.value, &b.win[REPLY..REPLY + a.len])
    };
    let k = setpin(&mut b, None, Some(secret(1)));
    assert!(k.state == crate::vfsproto::OPEN && k.pin_set && k.alnum && k.iterations == 1000 && k.salt == [3; 16]);
    assert!(!b.win[REPLY + KEYINFO..].windows(32).any(|w| w == secret(1)), "the secret is not left in the window");
    let data = |dev: &TestDisk| dev.image()[(QEMU - 4096 + 16) * 512..].to_vec();
    // The next boot: locked; the wrong secret counted; the right one opens it.
    let (mut c, why) = Boot::new(&dev, None);
    assert_eq!(why, "");
    assert_eq!(c.call(HELLO, 0, "", b""), Err(ENODEV), "nothing served while locked");
    assert_eq!(c.unlock(None).state, crate::vfsproto::LOCKED);
    let w = c.unlock(Some(&secret(2)));
    assert_eq!((w.state, w.failures), (crate::vfsproto::WRONG, 1));
    assert_eq!(c.unlock(Some(&secret(1))).state, crate::vfsproto::OPEN);
    c.epoch = c.call(HELLO, 0, "", b"").map(|_| c.epoch_seen()).unwrap();
    assert_eq!(c.read("notes"), Ok(b"kept".to_vec()));
    // Open: the lock screen's check is counted the same way.
    assert_eq!(c.unlock(Some(&secret(2))).state, crate::vfsproto::WRONG);
    assert_eq!(c.unlock(Some(&secret(1))).state, crate::vfsproto::OPEN);
    // Changed: the old one no longer opens it; no data sector was rewritten.
    let before = data(&dev);
    assert_eq!(setpin(&mut c, Some(secret(2)), Some(secret(4))).state, crate::vfsproto::WRONG);
    assert_eq!(setpin(&mut c, Some(secret(1)), Some(secret(4))).state, crate::vfsproto::OPEN);
    assert_eq!(data(&dev), before);
    let (mut e, _) = Boot::new(&dev, None);
    assert_eq!(e.unlock(Some(&secret(1))).state, crate::vfsproto::WRONG);
    assert_eq!(e.unlock(Some(&secret(4))).state, crate::vfsproto::OPEN);
}

#[test]
fn the_passcodes_requests_are_judged_on_the_request_served() {
    // storage.rs serves the Open Runtime from a window it can rewrite at any
    // time: Mount::serve decodes once and judges that (mount.rs `may`).
    let dev = TestDisk::new(QEMU);
    let (mut b, _) = Boot::new(&dev, None);
    let send = |b: &mut Boot, op: u32, data: &[u8], who: mount::Caller| -> (bool, Vec<u8>) {
        let r = Req { op, ..Req::default() };
        let n = encode(&mut b.win, &r, b"", b"", b"", data).unwrap();
        let before = b.win.clone();
        let served = b.m.serve(&mut b.d, &mut b.win, n, 0, who);
        assert!(served || b.win == before, "a refused request is not answered");
        (served, b.win.clone())
    };
    let mut with_secret = vec![1u8; ENTROPY];
    with_secret.extend_from_slice(&[5; 32]);
    let setpin = vec![2u8; SETPIN_LEN];
    // The Open Runtime: the boot's UNLOCK, and files; never a secret or SETPIN.
    assert!(send(&mut b, UNLOCK, &vec![1u8; ENTROPY], mount::Caller::Runtime).0);
    assert!(!send(&mut b, UNLOCK, &with_secret, mount::Caller::Runtime).0);
    assert!(!send(&mut b, SETPIN, &setpin, mount::Caller::Runtime).0);
    assert!(send(&mut b, HELLO, b"", mount::Caller::Runtime).0);
    // Display: the key block's requests and nothing else, not even a malformed one.
    assert!(send(&mut b, UNLOCK, &with_secret, mount::Caller::Display).0);
    assert!(!send(&mut b, HELLO, b"", mount::Caller::Display).0);
    assert!(!b.m.serve(&mut b.d, &mut b.win, 3, 0, mount::Caller::Display));
    // A file request rewritten into a key request after it was judged reaches
    // the filesystem, which serves none (EINVAL), and the key block is untouched.
    for op in [UNLOCK, SETPIN] {
        let r = Req { op, epoch: b.epoch, ..Req::default() };
        let n = encode(&mut b.win, &r, b"", b"", b"", &setpin).unwrap();
        b.m.vfs.serve(&mut b.win, n);
        assert_eq!(answer(&b.win).status, EINVAL);
    }
}

/// An earlier build's unencrypted volume at `p` (cipher 1, a filesystem in
/// the clear after the header), with `marker` in its first megabyte, the
/// record saying it is done, and the old slots' files still there.
fn plaintext_volume(dev: &TestDisk, p: Place, marker: &[u8]) {
    old_lock(dev);
    let mut h = [0u8; 512];
    h[..24].copy_from_slice(b"VioletOS data volume v1\n");
    h[24..28].copy_from_slice(&1u32.to_le_bytes());
    h[28..36].copy_from_slice(&((p.count as u64 - 8) / 8 * 8).to_le_bytes());
    let sum = crate::violetfs::crc32(&h[..508]);
    h[508..].copy_from_slice(&sum.to_le_bytes());
    let mut s = dev.0.borrow_mut();
    let first = p.first as usize * 512;
    s.image[first..first + 512].copy_from_slice(&h);
    s.image[first + 512..first + 1024].copy_from_slice(&h);
    s.image[first + 40 * 512..][..marker.len()].copy_from_slice(marker);
    for copy in 0..2 {
        s.image[(RECORD + copy) * 512..][..512].copy_from_slice(&mount::record(p, true));
    }
}
/// After a boot that made /data over an old volume: a file kept across a
/// reboot, the record done at `p`, the old secrets gone, and the volume
/// still at `p` on the boot after (whatever the driver offers).
fn remade_and_kept(dev: &TestDisk, offer: Option<Place>, p: Place, root: fn() -> mount::Root, what: &str) {
    let (mut b, why) = Boot::start(dev, offer, root());
    assert_eq!(why, "", "{what}");
    assert_eq!(record(dev), Some((p, true)), "{what}");
    assert_eq!(b.read(".lock"), Err(ENOENT), "{what}: the old slots' passcode record is not moved in");
    b.put("kept", b"after the re-make");
    drop(b);
    let (mut b, why) = Boot::start(dev, offer, root());
    assert_eq!(why, "", "{what}: the next boot");
    assert_eq!(b.read("kept"), Ok(b"after the re-make".to_vec()), "{what}");
    assert_eq!(record(dev), Some((p, true)), "{what}");
}

/// The operations of a boot recorded on `dev` at which to cut it: every one
/// next to a flush (where one step of making the volume ends and the next
/// begins), the first and last few, and every seventh in the long runs of
/// writes between (the slots' and the old volume's erase, the format).
fn cut_points(dev: &TestDisk) -> Vec<usize> {
    let s = dev.0.borrow();
    let flush = |k: usize| matches!(s.log.get(k), Some(Op::Flush));
    let n = s.log.len();
    (0..n).filter(|&k| k < 16 || k + 16 >= n || k % 7 == 0 || (k.saturating_sub(3)..k + 4).any(flush)).collect()
}

/// A handset's userdata extent, small enough to cut a boot at every
/// operation in a test: the erase still covers the whole ERASE sectors.
const PART: Place = Place { first: 2048, count: 2560, raw: true };

#[test]
fn preserving_a_plaintext_volume_refuses_unlock_without_changing_any_sector() {
    let dev = TestDisk::from_image(vec![0; (PART.first + PART.count) as usize * 512]);
    let place = Place { raw: false, ..PART };
    plaintext_volume(&dev, place, b"saved network");
    let before = dev.image();
    let mut d = Disk::new(dev.clone());
    d.offer = place;
    let mut m = Box::new(Mount::with_plain_volume_policy(true));
    m.set_root(mount::Root::Given(test_root()));
    assert!(m.open(&mut d).is_empty());
    let mut b = Boot { m, d, win: vec![0; WINDOW], epoch: 0 };
    assert_eq!(b.unlock(None).state, CLOSED);
    assert_eq!(&b.win[REPLY + KEYINFO..REPLY + answer(&b.win).len], b"DATA NEEDS MIGRATION");
    assert!(dev.image() == before);
}

#[test]
fn an_earlier_plaintext_volume_is_made_again_from_any_cut_and_never_mounted() {
    let marker = b"OLD-PLAINTEXT-VOLUME-MARKER";
    let given = || mount::Root::Given(test_root());
    let on_disk = || mount::Root::OnDisk;
    let small = extent::small(2048);
    // (what, offer, place, root): a place after the first megabyte as
    // QEMU's (a smaller one, so every cut is tried); the handset's userdata with
    // its root key never made (the phone this image first boots on); and
    // the first megabyte's volume on a handset that claimed userdata since,
    // where the record sits inside the volume's extent.
    for (what, offer, p, root) in [
        ("qemu", Some(Place { first: 2048, count: 2560, raw: false }), Place { first: 2048, count: 2560, raw: false }, given as fn() -> mount::Root),
        ("handset userdata", Some(PART), PART, on_disk as fn() -> mount::Root),
        ("first megabyte, userdata offered", Some(PART), small, on_disk as fn() -> mount::Root),
    ] {
        let dev = TestDisk::from_image(vec![0; (PART.first + PART.count) as usize * 512]);
        plaintext_volume(&dev, p, marker);
        let base = dev.image();
        // A clean boot: erased, made again, the marker gone, kept.
        let clean = TestDisk::from_image(base.clone());
        clean.record();
        let (b, why) = Boot::start(&clean, offer, root());
        assert_eq!(why, "", "{what}");
        let (ops, cuts) = (clean.log_len(), cut_points(&clean));
        drop(b);
        let image = clean.image();
        let at = p.first as usize * 512;
        assert!(!image[at..at + p.count as usize * 512].windows(marker.len()).any(|w| w == marker), "{what}: the old volume's start is erased");
        assert!(!image.windows(12).any(|w| w == b"old passcode"), "{what}: the old slots are erased");
        remade_and_kept(&clean, offer, p, root, what);
        // Cut that boot anywhere: the next boot makes it again.
        let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).min(16).min(cuts.len()).max(1);
        let chunk = (cuts.len() + workers - 1) / workers;
        std::thread::scope(|s| {
            for part in cuts.chunks(chunk) {
                let base_ref = &base;
                s.spawn(move || {
                    for &cut in part {
                        let d = TestDisk::from_image(base_ref.clone());
                        d.fail_at(Some(cut));
                        drop(Boot::start(&d, offer, root()));
                        d.fail_at(None);
                        let (mut b, why) = Boot::start(&d, offer, root());
                        assert_eq!(why, "", "{what}: cut at {cut} of {ops}");
                        assert_eq!(b.read(".lock"), Err(ENOENT), "{what}: cut at {cut}");
                        if cut % 97 == 0 {
                            drop(b);
                            remade_and_kept(&d, offer, p, root, what);
                        }
                    }
                });
            }
        });
    }
}

#[test]
fn a_volume_under_a_lost_root_key_is_made_again_from_any_cut() {
    // The handset's root key sectors blank under a volume of ours (both
    // copies lost): nothing under the old key can be read; a new key and
    // an empty volume, and a cut anywhere in that is made good next boot.
    // Every boot after the first brings other random bytes, as the
    // runtime's do.
    let dev = TestDisk::from_image(vec![0; (PART.first + PART.count) as usize * 512]);
    let (mut b, why) = Boot::start(&dev, Some(PART), mount::Root::OnDisk);
    assert_eq!(why, "");
    b.put("old", b"under the lost key");
    drop(b);
    dev.0.borrow_mut().image[mount::ROOT_SECTOR * 512..(mount::ROOT_SECTOR + 2) * 512].fill(0);
    let base = dev.image();
    let clean = TestDisk::from_image(base.clone());
    clean.record();
    ENTROPY_SEED.with(|s| s.set(5));
    drop(Boot::start(&clean, Some(PART), mount::Root::OnDisk));
    let (ops, cuts) = (clean.log_len(), cut_points(&clean));
    let workers = std::thread::available_parallelism().map_or(4, |n| n.get()).min(16).min(cuts.len()).max(1);
    let chunk = (cuts.len() + workers - 1) / workers;
    std::thread::scope(|s| {
        for part in cuts.chunks(chunk) {
            let base_ref = &base;
            s.spawn(move || {
                for &cut in part {
                    let d = TestDisk::from_image(base_ref.clone());
                    d.fail_at(Some(cut));
                    ENTROPY_SEED.with(|s| s.set(5));
                    drop(Boot::start(&d, Some(PART), mount::Root::OnDisk));
                    d.fail_at(None);
                    ENTROPY_SEED.with(|s| s.set(7));
                    let (mut b, why) = Boot::start(&d, Some(PART), mount::Root::OnDisk);
                    assert_eq!(why, "", "cut at {cut} of {ops}");
                    assert_eq!(b.read("old"), Err(ENOENT), "cut at {cut}");
                    assert!(d.image()[mount::ROOT_SECTOR * 512..].starts_with(b"VioletOS root key v1\n"), "cut at {cut}: a key kept");
                    assert_eq!(record(&d), Some((PART, true)), "cut at {cut}");
                }
            });
        }
    });
}

#[test]
fn a_large_file_reaches_the_driver_in_multi_block_runs_and_reads_back() {
    let dev = TestDisk::from_image(vec![0; QEMU * 512]);
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!(why, "");
    let n = (DATA_MAX / 4096) * 4096;
    let body: Vec<u8> = (0..n).map(|i| (i * 7 + i / 4096) as u8).collect();
    b.d.runs.clear();
    b.put("big", &body);
    // A contiguous write fills the configured ciphertext batch at the driver.
    let longest = *b.d.runs.iter().max().unwrap();
    assert_eq!(longest, crate::crypt::DATA_BATCH / 512, "runs {:?}", b.d.runs);
    assert!(longest >= 8, "a whole filesystem block should travel together");
    assert_eq!(b.read("big"), Ok(body.clone()));
    // DISK_INFO: the card's 16 bytes and the driver's rate (zeros off the handset).
    let info = b.call(DISK_INFO, 0, "", b"").unwrap();
    assert_eq!(info, vec![0; 32]);
    drop(b);
    let (mut b, why) = Boot::new(&dev, None);
    assert_eq!((why.as_str(), b.read("big")), ("", Ok(body)));
}

#[test]
fn fogona_chooses_the_disk_key_and_only_accepts_an_authenticated_legacy_key() {
    let old = || mount::Root::Given(test_root());
    let fogona = || mount::Root::OnDiskOrLegacy(test_root());
    let dev = TestDisk::new(QEMU);
    let (mut b, why) = Boot::start(&dev, None, old());
    assert_eq!(why,"");
    b.put("networks",b"original");
    drop(b);
    let (mut b, why) = Boot::start(&dev,None,fogona());
    assert_eq!(why,"");
    assert_eq!(b.read("networks"),Ok(b"original".to_vec()));
    drop(b);
    let dev = TestDisk::new(QEMU);
    let (mut b, why) = Boot::start(&dev,None,fogona());
    assert_eq!(why,"");
    b.put("networks",b"new key");
    drop(b);
    let (mut b, why) = Boot::start(&dev,None,fogona());
    assert_eq!(why,"");
    assert_eq!(b.read("networks"),Ok(b"new key".to_vec()));
    drop(b);
    dev.0.borrow_mut().image[mount::ROOT_SECTOR*512..(mount::ROOT_SECTOR+2)*512].fill(0);
    let original = dev.image();
    let (_,why) = Boot::start(&dev,None,fogona());
    assert_eq!(why,"DATA ROOT LOST");
    assert!(dev.image() == original);
}

// ---- hardware protection and the recovery code, as the trusted UI asks for them ----

/// The phone's key store: MACs under keys it made, one seed a phone.
fn store_blob(n: u8) -> Vec<u8> {
    (0..190).map(|i| n ^ i as u8).collect()
}
fn store_mac(phone: u8, blob: &[u8], secret: &[u8; 32]) -> [u8; 32] {
    crate::crypt::hmac(&[phone; 32], &[blob, &crate::crypt::challenge(&crate::crypt::PinSecret::new(secret))])
}
const OPENED: u64 = crate::vfsproto::OPEN;
const PHONE: u8 = 0x51;
const OLD: [u8; 32] = [4; 32];
const NEW: [u8; 32] = [5; 32];

impl Boot {
    /// One request of the trusted UI's: the KeyInfo and what follows it.
    fn key(&mut self, op: u32, data: &[u8], now: u64) -> (KeyInfo, Vec<u8>) {
        let n = encode(&mut self.win, &Req { op, ..Req::default() }, b"", b"", b"", data).unwrap();
        assert!(self.m.serve(&mut self.d, &mut self.win, n, now, mount::Caller::Display));
        let a = answer(&self.win);
        (KeyInfo::decode(a.value, &self.win[REPLY..REPLY + a.len]), self.win[REPLY + KEYINFO..REPLY + a.len].to_vec())
    }
    /// UNLOCK as Display sends it: no random bytes of its own.
    fn try_pin(&mut self, secret: &[u8; 32], mac: Option<[u8; 32]>, now: u64) -> KeyInfo {
        let mut data = vec![0; ENTROPY];
        data.extend_from_slice(secret);
        data.extend_from_slice(mac.as_ref().map_or(&[], |m| &m[..]));
        self.key(UNLOCK, &data, now).0
    }
    fn set(&mut self, old: Option<&[u8; 32]>, new: Option<&[u8; 32]>, salt: u8, more: u32, hw: Option<&[u8]>) -> KeyInfo {
        let mut data = vec![0; SETPIN_LEN];
        let flags = more | old.map_or(0, |_| KEY_OLD) | new.map_or(0, |_| KEY_NEW) | hw.map_or(0, |_| KEY_HW);
        data[ENTROPY..ENTROPY + 4].copy_from_slice(&flags.to_le_bytes());
        data[ENTROPY + 4..ENTROPY + 8].copy_from_slice(&1000u32.to_le_bytes());
        data[ENTROPY + 8..ENTROPY + 24].fill(salt);
        data[ENTROPY + 24..ENTROPY + 56].copy_from_slice(old.unwrap_or(&[0; 32]));
        data[ENTROPY + 56..ENTROPY + 88].copy_from_slice(new.unwrap_or(&[0; 32]));
        if let Some(blob) = hw {
            data.extend(part(blob, new.unwrap()));
        }
        self.key(SETPIN, &data, 0).0
    }
    /// The owner's file, read as the runtime does once the volume is open.
    fn kept(&mut self) -> Result<Vec<u8>, i32> {
        self.call(HELLO, 0, "", b"")?;
        self.epoch = self.epoch_seen();
        self.read("kept")
    }
    fn blob(&mut self) -> Option<Vec<u8>> {
        let (_, more) = self.key(HW_KEY, b"", 0);
        (more.len() == 260).then(|| more[4..4 + le32(&more, 0) as usize].to_vec())
    }
}
fn part(blob: &[u8], secret: &[u8; 32]) -> Vec<u8> {
    let mut v = store_mac(PHONE, blob, secret).to_vec();
    v.extend((blob.len() as u32).to_le_bytes());
    v.extend(blob);
    v.resize(HW_PART, 0);
    v
}
fn staged_request(blob: &[u8], secret: &[u8; 32]) -> Vec<u8> {
    [&secret[..], &part(blob, secret)].concat()
}
/// A phone with a file, passcode OLD and protection asked for: the code.
fn asked(dev: &TestDisk, root: fn() -> mount::Root) -> Vec<u8> {
    let (mut b, why) = Boot::start(dev, Some(USERDATA), root());
    assert_eq!(why, "");
    b.put("kept", b"the owner's file");
    let i = b.set(None, Some(&OLD), 1, 0, None);
    assert!(i.state == OPENED && i.pin_set && !i.hw && !i.recovery && !i.hw_staged);
    let wrong = b.key(HW_STAGE, &staged_request(&store_blob(1), &NEW), 0);
    assert_eq!((wrong.0.state, wrong.0.failures, wrong.1.len()), (WRONG, 1, 0), "only the passcode's owner");
    let image = dev.image();
    let (i, code) = b.key(HW_STAGE, &staged_request(&store_blob(1), &OLD), 0);
    assert_eq!((i.state, code.len(), i.recovery), (OPENED, CODE, false));
    let at = USERDATA.first as usize * 512;
    assert!(dev.image()[at + 12 * 512..at + 14 * 512] == image[at + 12 * 512..at + 14 * 512], "nothing staged before the code is typed back");
    let mut typo = code.clone();
    typo[3] = if typo[3] == b'7' { b'8' } else { b'7' };
    assert_eq!(b.key(HW_KEEP, &typo, 0).0.state, WRONG);
    let i = b.key(HW_KEEP, &code.to_ascii_lowercase(), 0).0;
    assert!(i.state == OPENED && i.hw_staged && i.recovery && !i.hw);
    code
}
fn given() -> mount::Root {
    mount::Root::Given(test_root())
}
fn handset() -> mount::Root {
    mount::Root::OnDiskOrLegacy(test_root())
}
fn big() -> TestDisk {
    TestDisk::from_image(vec![0; (USERDATA.first + USERDATA.count) as usize * 512])
}
/// And restarted into it: protected.
fn protect(dev: &TestDisk, root: fn() -> mount::Root) -> Vec<u8> {
    let code = asked(dev, root);
    let (mut b, _) = Boot::start(dev, Some(USERDATA), root());
    let blob = b.blob().unwrap();
    let i = b.try_pin(&OLD, Some(store_mac(PHONE, &blob, &OLD)), 0);
    assert!(i.state == OPENED && i.hw && !i.hw_mac && !i.hw_staged && i.recovery);
    assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()));
    code
}

#[test]
fn protection_takes_effect_after_a_restart_and_then_the_key_store_is_needed() {
    for root in [given as fn() -> mount::Root, handset] {
        let dev = big();
        asked(&dev, root);
        // No key store, a key store that lost its key: opened as ever, still staged.
        for mac in [None, Some([9; 32])] {
            let (mut b, _) = Boot::start(&dev, Some(USERDATA), root());
            let i = b.try_pin(&OLD, mac, 0);
            assert!(i.state == OPENED && !i.hw && i.hw_staged);
            assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()));
        }
        let dev = big();
        protect(&dev, root);
        let (mut b, _) = Boot::start(&dev, Some(USERDATA), root());
        let i = b.unlock(None);
        assert!(i.state == LOCKED && i.hw && i.hw_mac && i.recovery && i.failures == 0);
        let blob = b.blob().unwrap();
        assert_eq!(blob, store_blob(1));
        let i = b.try_pin(&OLD, None, 0);
        assert!(i.state == LOCKED && i.failures == 0, "without the key store nothing is tried or counted");
        assert_eq!(b.try_pin(&OLD, Some(store_mac(0x77, &blob, &OLD)), 0).state, WRONG, "another phone's key store");
        assert_eq!(b.try_pin(&NEW, Some(store_mac(PHONE, &blob, &NEW)), 0).failures, 2);
        assert_eq!(b.try_pin(&OLD, Some(store_mac(PHONE, &blob, &OLD)), 0).state, OPENED);
        // Open: the lock screen's checks need no key store, and count.
        assert_eq!(b.try_pin(&NEW, None, 0).failures, 1);
        assert_eq!(b.try_pin(&OLD, None, 0).state, OPENED);
    }
}

#[test]
fn a_protected_passcode_changes_and_protection_goes_only_when_asked() {
    let dev = big();
    let code = protect(&dev, handset);
    let boot = || Boot::start(&dev, Some(USERDATA), handset()).0;
    let open = |b: &mut Boot, secret: &[u8; 32]| {
        let blob = b.blob().unwrap();
        b.try_pin(secret, Some(store_mac(PHONE, &blob, secret)), 0).state
    };
    let mut b = boot();
    assert_eq!(b.set(None, Some(&NEW), 2, 0, Some(&store_blob(2))).state, CLOSED, "not while locked");
    assert_eq!(open(&mut b, &OLD), OPENED);
    assert_eq!(b.set(Some(&OLD), Some(&NEW), 2, 0, None).state, CLOSED, "never weakened unasked");
    assert_eq!(b.set(Some(&NEW), Some(&NEW), 2, 0, Some(&store_blob(2))).state, WRONG);
    let i = b.set(Some(&OLD), Some(&NEW), 2, 0, Some(&store_blob(2)));
    assert!(i.state == OPENED && i.hw && !i.hw_mac);
    assert_eq!(b.try_pin(&NEW, None, 0).state, OPENED);
    let mut b = boot();
    assert_eq!(b.blob().unwrap(), store_blob(2));
    assert_eq!((open(&mut b, &OLD), open(&mut b, &NEW)), (WRONG, OPENED));
    // Off: the passcode alone again, and the code opens nothing any more.
    let i = b.set(Some(&NEW), Some(&NEW), 3, KEY_HW_OFF, None);
    assert!(i.state == OPENED && !i.hw && !i.recovery && i.pin_set);
    let mut b = boot();
    assert_eq!(b.blob(), None);
    assert_eq!(b.key(RECOVER, &code, 0).0.state, CLOSED);
    assert_eq!(b.try_pin(&NEW, None, 0).state, OPENED);
    assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()));
    assert_eq!(dev.image()[mount::SPARE_RECOVERY * 512..][..512], [0; 512]);
}

#[test]
fn the_recovery_code_opens_the_volume_whatever_else_is_lost() {
    let root = mount::ROOT_SECTOR * 512;
    let key = USERDATA.first as usize * 512 + 4096;
    let spare = mount::SPARE_RECOVERY * 512;
    // What is wiped or spoiled: (the key store's key only), the key block,
    // and the recovery copy beside it, the root key erased or damaged, the
    // spare copy, and both keys at once.
    let cases: [&[(usize, usize, u8)]; 7] =
        [&[], &[(key, 1024, 0xee)], &[(key, 1024, 0), (key + 2048, 2048, 0)], &[(root, 1024, 0)], &[(root, 1024, 0xee), (root, 1, 1)], &[(spare, 512, 0)], &[(root, 1024, 0), (key, 1024, 0x33), (key + 2048, 2048, 0x33)]];
    for (n, case) in cases.iter().enumerate() {
        let dev = big();
        let code = protect(&dev, handset);
        for &(at, len, v) in *case {
            dev.0.borrow_mut().image[at..at + len].fill(v);
        }
        let before = dev.image();
        // Starting again and again writes nothing over it.
        for _ in 0..2 {
            let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
            let i = b.unlock(None);
            assert!(i.state != OPENED && i.recovery, "case {n}: {i:?}");
        }
        assert!(dev.image() == before, "case {n}: untouched");
        let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
        let mut typo = code.clone();
        typo[0] = if typo[0] == b'7' { b'8' } else { b'7' };
        assert_eq!(b.key(RECOVER, &typo, 0).0.state, WRONG, "case {n}");
        assert_eq!(b.call(HELLO, 0, "", b""), Err(ENODEV));
        let i = b.key(RECOVER, &code, 0).0;
        assert!(i.state == OPENED && i.recovered, "case {n}: {i:?}");
        assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()), "case {n}");
        // A new passcode with no old one, once, under a new key of the key store.
        let i = b.set(None, Some(&NEW), 7, 0, Some(&store_blob(3)));
        assert!(i.state == OPENED && i.hw && !i.recovered && i.recovery, "case {n}: {i:?}");
        assert_eq!(b.set(None, Some(&OLD), 7, 0, Some(&store_blob(4))).state, LOCKED, "case {n}: only once");
        let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
        let blob = b.blob().unwrap();
        assert_eq!(b.try_pin(&NEW, Some(store_mac(PHONE, &blob, &NEW)), 0).state, OPENED, "case {n}");
        assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()), "case {n}");
    }
}

#[test]
fn an_erased_integrity_record_stays_refused_and_nothing_is_written() {
    // The key block's whole 4 KiB, the integrity record in it too: the code
    // gives the volume key, but a volume whose record was erased is refused
    // (violetfs/seal.rs), as without protection. It is kept as it is.
    let dev = big();
    let code = protect(&dev, handset);
    let key = USERDATA.first as usize * 512 + 4096;
    dev.0.borrow_mut().image[key..key + 4096].fill(0);
    let before = dev.image();
    let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
    let (i, why) = b.key(RECOVER, &code, 0);
    assert_eq!((i.state, i.recovery, &why[..]), (CLOSED, true, &b"DATA INTEGRITY"[..]));
    assert!(dev.image() == before);
}

#[test]
fn a_reset_phone_starts_afresh_and_drops_the_spare_copy() {
    let dev = big();
    let code = protect(&dev, handset);
    // What `violet-moto reset` leaves: nothing of the volume, maybe the spare.
    {
        let mut s = dev.0.borrow_mut();
        s.image[USERDATA.first as usize * 512..].fill(0);
        s.image[mount::ROOT_SECTOR * 512..(mount::ROOT_SECTOR + 2) * 512].fill(0);
        s.image[RECORD * 512..(RECORD + 2) * 512].fill(0);
    }
    assert!(dev.image()[mount::SPARE_RECOVERY * 512..].starts_with(b"VRC1"));
    let (mut b, why) = Boot::start(&dev, Some(USERDATA), handset());
    assert_eq!((why.as_str(), b.kept()), ("", Err(ENOENT)));
    assert_eq!(b.key(RECOVER, &code, 0).0.state, CLOSED);
}

#[test]
fn the_runtime_may_ask_none_of_it() {
    let dev = big();
    let code = protect(&dev, handset);
    let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
    for (op, data) in [(HW_KEY, vec![]), (HW_STAGE, staged_request(&store_blob(1), &OLD)), (HW_KEEP, code.clone()), (RECOVER, code)] {
        for who in [mount::Caller::Runtime, mount::Caller::Fingerprint] {
            let n = encode(&mut b.win, &Req { op, ..Req::default() }, b"", b"", b"", &data).unwrap();
            assert!(!b.m.serve(&mut b.d, &mut b.win, n, 0, who), "{op}");
        }
    }
    assert!(!b.m.is_open());
}

#[test]
fn a_write_that_fails_anywhere_while_switching_loses_nothing() {
    let dev = big();
    asked(&dev, handset);
    let (ops, staged) = {
        let d = TestDisk::from_image(dev.image());
        let (mut b, _) = Boot::start(&d, Some(USERDATA), handset());
        d.fail_at(None);
        let blob = b.blob().unwrap();
        assert!(b.try_pin(&OLD, Some(store_mac(PHONE, &blob, &OLD)), 0).hw);
        let n = d.0.borrow().ops;
        (n, dev.image())
    };
    assert!(ops > 4);
    for at in 0..ops {
        let d = TestDisk::from_image(staged.clone());
        let (mut b, _) = Boot::start(&d, Some(USERDATA), handset());
        let blob = b.blob().unwrap();
        let mac = store_mac(PHONE, &blob, &OLD);
        d.fail_at(Some(at));
        let _ = b.try_pin(&OLD, Some(mac), 0);
        d.fail_at(None);
        let (mut b, _) = Boot::start(&d, Some(USERDATA), handset());
        assert_eq!(b.try_pin(&OLD, Some(mac), 0).state, OPENED, "stopped at write {at}");
        assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()), "stopped at write {at}");
    }
}

#[test]
fn a_recovery_ends_the_delay_of_the_passcode_it_replaces() {
    let dev = big();
    let code = protect(&dev, handset);
    let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
    let blob = b.blob().unwrap();
    let mut now = 0;
    for _ in 0..9 {
        now += 4000;
        assert_eq!(b.try_pin(&NEW, Some(store_mac(PHONE, &blob, &NEW)), now).state, WRONG);
    }
    assert_eq!(b.try_pin(&OLD, Some(store_mac(PHONE, &blob, &OLD)), now + 1).state, WAIT);
    assert_eq!(b.key(RECOVER, &code, now + 1).0.state, OPENED);
    let i = b.set(None, Some(&NEW), 7, 0, Some(&store_blob(3)));
    assert!(i.state == OPENED && i.failures == 0);
    assert_eq!(b.try_pin(&NEW, None, now + 2).state, OPENED, "the right new passcode, at once");
}

#[test]
fn after_a_change_that_is_not_sure_the_passcode_on_the_disk_works() {
    let dev = big();
    protect(&dev, handset);
    let mut unsure = 0;
    for n in 0..6 {
        let dev = TestDisk::from_image(dev.image());
        let (mut b, _) = Boot::start(&dev, Some(USERDATA), handset());
        let blob = b.blob().unwrap();
        assert_eq!(b.try_pin(&OLD, Some(store_mac(PHONE, &blob, &OLD)), 0).state, OPENED);
        dev.0.borrow_mut().fail_flush = Some(n);
        let i = b.set(Some(&OLD), Some(&NEW), 7, 0, Some(&store_blob(3)));
        dev.0.borrow_mut().fail_flush = None;
        if i.state != UNSURE {
            continue;
        }
        unsure += 1;
        assert!(i.hw_mac, "flush {n}: the key store is asked again");
        let blob = b.blob().unwrap();
        let on_disk = [&OLD, &NEW].iter().filter(|p| b.try_pin(p, Some(store_mac(PHONE, &blob, p)), 99_999).state == OPENED).count();
        assert!(on_disk >= 1, "flush {n}: one of the two opens without a restart");
        assert_eq!(b.kept(), Ok(b"the owner's file".to_vec()));
    }
    assert!(unsure > 0);
}
