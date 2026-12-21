//! Integrity of the installed apps and of /data's metadata, on the host: the
//! shipped app store (runtime/open/appstore.rs) and the shipped Storage
//! (mount.rs: the app extent under the APPS cipher, the directory's tag and
//! its generation in /data's integrity record; violetfs/seal.rs: the
//! metadata tag) over a disk the test can rewrite while the phone is off,
//! as someone holding the eMMC can. docs/encryption-at-rest.md "Integrity".
use crate::open::appstore::{self, Medium, Store};
use crate::storage::writeback;
use crate::storage::writeback::proto;
use crate::storage::violetfs::SealEvent;
use crate::testdisk::TestDisk;
use crate::world::*;

/// QEMU's 16 MiB disk (extent.rs): the installed apps from sector 4096, /data's volume from 28672.
const DISK: usize = 32768;
const APPS: usize = 4096;
const APP_SECTORS: usize = 24576;
const DATA: usize = 28672;
/// /data's integrity record: sectors 2 and 3 of the key block (crypt ANCHOR_SECTOR).
const RECORD: usize = DATA + 8 + 2;

/// The Open Runtime's `Medium` (data.rs `AppWindow`) on the shipped Storage.
pub(super) struct Io;
impl Medium for Io {
    fn sectors(&mut self) -> u32 {
        crate::storage::apps(false, 0, 0, &mut []).unwrap_or(0)
    }
    fn read(&mut self, first: u32, count: u32, out: &mut Vec<u8>) -> bool {
        for k in 0..count {
            let mut s = [0u8; 512];
            if crate::storage::apps(false, (first + k) as usize, 1, &mut s).is_err() {
                return false;
            }
            out.extend_from_slice(&s);
        }
        true
    }
    fn write(&mut self, first: u32, data: &[u8]) -> bool {
        for (k, chunk) in data.chunks(512).enumerate() {
            let mut s = [0u8; 512];
            s[..chunk.len()].copy_from_slice(chunk);
            if crate::storage::apps(true, first as usize + k, 1, &mut s).is_err() {
                return false;
            }
        }
        true
    }
    fn flush(&mut self) -> bool {
        crate::storage::apps(true, 0, 0, &mut []).is_ok()
    }
    fn seal(&mut self, generation: u32, digest: &[u8; 32]) -> Option<[u8; 32]> {
        let mut d = generation.to_le_bytes().to_vec();
        d.extend_from_slice(digest);
        let (status, _, data) = ask(proto::APPS_SEAL, &d);
        (status == 0).then(|| data[..32].try_into().unwrap())
    }
    fn check(&mut self, generation: u32, digest: &[u8; 32], tag: Option<&[u8; 32]>) -> Option<(u64, u32, bool)> {
        let mut d = generation.to_le_bytes().to_vec();
        d.extend_from_slice(digest);
        if let Some(t) = tag {
            d.extend_from_slice(t);
        }
        let (status, value, data) = ask(proto::APPS_CHECK, &d);
        (status == 0).then(|| (value, u32::from_le_bytes(data[..4].try_into().unwrap()), data[4] != 0))
    }
}
/// A request through data.rs's port: status, value, data.
fn ask(op: u32, data: &[u8]) -> (i32, u64, Vec<u8>) {
    use writeback::Port;
    let mut p = crate::storage::Port;
    let a = p.call(&proto::Req { op, ..proto::Req::default() }, b"", data);
    (a.status, a.value, p.data().to_vec())
}

fn phone() -> World {
    World::boot_with(Image::new(), Persisted { disk: Some(TestDisk::new(DISK)), ..Persisted::default() }, 1)
}
fn off(w: World) -> (Image, Persisted, TestDisk) {
    let (image, kept) = w.shutdown();
    let disk = kept.disk.clone().unwrap();
    (image, kept, disk)
}
fn on(image: &Image, kept: &Persisted, seed: u64) -> World {
    World::boot_with(image.clone(), kept.clone(), seed)
}
fn install(w: &mut World, store: &mut Store, name: &str, program: &[u8]) {
    *w.rt.fs.writable(crate::open::policy::STAGED, true, true, 0).unwrap() = program.to_vec();
    store.install(&mut w.rt.fs, &mut Io, name, name, 7).unwrap_or_else(|e| panic!("{name}: {e}"));
}
fn app(w: &World, name: &str) -> Option<Vec<u8>> {
    w.rt.fs.contents(&format!("/apps/{name}")).map(|b| b.to_vec())
}
fn sectors(disk: &TestDisk, first: usize, count: usize) -> Vec<u8> {
    disk.image()[first * 512..(first + count) * 512].to_vec()
}
fn put(disk: &TestDisk, first: usize, bytes: &[u8]) {
    disk.0.borrow_mut().image[first * 512..first * 512 + bytes.len()].copy_from_slice(bytes);
}

#[test]
fn an_installed_app_comes_back_checked_against_its_sealed_directory() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: none yet"), 1, "{}", w.log());
    let notes = program("notes v1");
    install(&mut w, &mut store, "notes", &notes);
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 2);
    let store = Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: directory generation 1 checked"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), Some(notes));
    assert!(store.list().starts_with("notes\t"));
    // Storage gives no tag for a generation that is not above its record.
    assert_eq!(Io.seal(1, &[0; 32]), None);
    assert!(Io.seal(2, &[0; 32]).is_some());
}

#[test]
fn a_program_changed_on_the_disk_is_refused_and_the_others_still_load() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let disk = crate::storage::disk().unwrap();
    let before = disk.image();
    install(&mut w, &mut store, "notes", &program("notes"));
    let after = disk.image();
    install(&mut w, &mut store, "clock", &program("clock"));
    // The longest run of sectors the first install wrote past the directory: its program.
    let changed: Vec<usize> = (APPS + 8..APPS + APP_SECTORS).filter(|&s| before[s * 512..][..512] != after[s * 512..][..512]).collect();
    let first = changed[0];
    assert!(changed.len() > 40 && changed.windows(2).take(40).all(|p| p[1] == p[0] + 1), "{changed:?}");
    let (image, kept, disk) = off(w);
    // One byte of the program's ciphertext: 16 bytes of noise in its plaintext.
    disk.0.borrow_mut().image[(first + 20) * 512 + 7] ^= 0x40;
    let mut w = on(&image, &kept, 3);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: notes does not match the sealed directory and was refused"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), None, "nothing of it is in /apps, so it cannot be run");
    assert_eq!(app(&w, "clock"), Some(program("clock")));
}

#[test]
fn an_app_store_put_back_from_an_older_state_is_refused() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "notes", &program("notes 1.0, with the bug"));
    let disk = crate::storage::disk().unwrap();
    let older = sectors(&disk, APPS, APP_SECTORS);
    install(&mut w, &mut store, "notes", &program("notes 1.1, fixed"));
    let (image, kept, disk) = off(w);
    let newer = disk.image();
    // The directory's two copies from then: refused, and no app loads.
    put(&disk, APPS, &older[..8 * 512]);
    let mut w = on(&image, &kept, 4);
    let store = Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: the directory was put back from an older state (generation 1, the record has 2); no app is loaded"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), None);
    assert!(store.entries.is_empty());
    drop(w);
    // The whole extent from then, programs too: the same.
    let disk = TestDisk::from_image(newer.clone());
    put(&disk, APPS, &older);
    let mut w = on(&image, &Persisted { disk: Some(disk), ..kept.clone() }, 5);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("put back from an older state"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), None);
    drop(w);
    // As it is now: the fixed one.
    let mut w = on(&image, &Persisted { disk: Some(TestDisk::from_image(newer)), ..kept }, 6);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(app(&w, "notes"), Some(program("notes 1.1, fixed")));
}

#[test]
fn the_app_store_and_the_data_record_put_back_together_are_not_noticed() {
    // The limit docs/encryption-at-rest.md states: the record is on the same
    // eMMC. Put back with the app store, the older app store opens (the
    // newer /data is taken as written by a build without integrity, seal.rs).
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "notes", &program("notes 1.0"));
    let (image, kept, disk) = off(w);
    let (apps, record) = (sectors(&disk, APPS, APP_SECTORS), sectors(&disk, RECORD, 2));
    let mut w = on(&image, &kept, 7);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "notes", &program("notes 1.1"));
    let (image, kept, disk) = off(w);
    put(&disk, APPS, &apps);
    put(&disk, RECORD, &record);
    let mut w = on(&image, &kept, 8);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(crate::storage::seal_event(), Some(SealEvent::Reanchored));
    assert_eq!(app(&w, "notes"), Some(program("notes 1.0")));
}

/// A directory as the builds before integrity wrote it (no table, no tag).
fn untagged(generation: u32, entries: &[(&str, u32, &[u8])]) -> Vec<u8> {
    let mut raw = vec![0u8; 2048];
    raw[..8].copy_from_slice(b"VAPPS1\0\0");
    raw[8..12].copy_from_slice(&generation.to_le_bytes());
    for (k, (name, first, data)) in entries.iter().enumerate() {
        let e = &mut raw[32 + 64 * k..96 + 64 * k];
        e[..name.len()].copy_from_slice(name.as_bytes());
        e[24..24 + name.len()].copy_from_slice(name.as_bytes());
        for (j, v) in [*first, data.len() as u32, appstore::crc32(data), 0].iter().enumerate() {
            e[48 + 4 * j..52 + 4 * j].copy_from_slice(&v.to_le_bytes());
        }
    }
    let crc = appstore::crc32(&raw[16..2048]);
    raw[12..16].copy_from_slice(&crc.to_le_bytes());
    raw
}

#[test]
fn an_app_store_an_earlier_build_wrote_is_taken_once_and_sealed() {
    let mut w = phone();
    // What gaps-wave1's appstore.rs left: its program at sector 8, its directory in copy 0.
    let old = program("from an earlier build");
    assert!(Io.write(8, &old) && Io.write(0, &untagged(3, &[("old", 8, &old)])) && Io.flush());
    let disk = crate::storage::disk().unwrap();
    let as_left = sectors(&disk, APPS, 8);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: directory sealed (generation 4)"), 1, "{}", w.log());
    assert_eq!(app(&w, "old"), Some(old.clone()));
    // A newer one it writes later (another branch's image on the phone) is
    // taken too, and sealed: an install by the earlier build after this one.
    install(&mut w, &mut store, "mine", &program("mine"));
    let gen5 = sectors(&disk, APPS, 8);
    let (image, kept, _) = off(w);
    let other = program("written by an earlier build since");
    let copy1 = untagged(6, &[("old", 8, &old), ("later", 4000, &other)]);
    let mut w = on(&image, &kept, 9);
    assert!(Io.write(4000, &other) && Io.write(4, &copy1) && Io.flush());
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: directory sealed (generation 7)"), 1, "{}", w.log());
    assert_eq!(app(&w, "later"), Some(other));
    let (image, kept, disk2) = off(w);
    // An untagged directory put back from before the seal is not taken again.
    put(&disk2, APPS, &as_left);
    let mut w = on(&image, &kept, 10);
    Store::load(&mut w.rt.fs, &mut Io);
    assert!(w.logged("no app is loaded") == 1, "{}", w.log());
    assert_eq!(app(&w, "old"), None);
    drop(w);
    // Nor the tagged one of generation 5.
    put(&disk2, APPS, &gen5);
    let mut w = on(&image, &kept, 11);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("put back from an older state"), 1, "{}", w.log());
}

#[test]
fn data_metadata_put_back_from_an_earlier_boot_keeps_the_phone_locked() {
    let w = phone();
    assert_eq!(crate::storage::seal_event(), Some(SealEvent::First));
    let (image, kept, disk) = off(w);
    let first = disk.image();
    // Every boot's mount commits (vfs.rs counts mounts in /.vfs/epoch).
    let w = on(&image, &kept, 12);
    assert_eq!(crate::storage::seal_event(), Some(SealEvent::Checked));
    let (image, kept, disk) = off(w);
    let second = disk.image();
    // /data's volume as the first boot left it, under today's record.
    let fs = DATA + 16;
    let end = DATA + 4096;
    disk.0.borrow_mut().image[fs * 512..end * 512].copy_from_slice(&first[fs * 512..end * 512]);
    let w = on(&image, &kept, 13);
    assert_eq!(crate::storage::diag(), "DATA INTEGRITY");
    assert!(w.locked() && w.rt.apps.iter().flatten().count() == 0, "nothing runs on it");
    // And so does any one metadata block of then, with the journal record of then.
    drop(w);
    let mut refused = 0;
    for b in 3..(4096 - 16) / 8 {
        let at = (fs + b * 8) * 512;
        if first[at..at + 4096] == second[at..at + 4096] {
            continue;
        }
        let d = TestDisk::from_image(second.clone());
        let rec = (fs + 2 * 8) * 512;
        d.0.borrow_mut().image[at..at + 4096].copy_from_slice(&first[at..at + 4096]);
        d.0.borrow_mut().image[rec..rec + 4096].copy_from_slice(&first[rec..rec + 4096]);
        let w = on(&image, &Persisted { disk: Some(d), ..kept.clone() }, 14);
        if crate::storage::diag() == "DATA INTEGRITY" {
            refused += 1;
        } else {
            // File data (the mount count itself): not covered.
            assert!(!w.locked(), "{}", w.log());
        }
    }
    assert!(refused >= 2, "{refused}");
}

/// The app extent as `Io`, but writes from the `fail`th on fail (a cut, or
/// the card refusing them), and with `quiet` Storage hears no APPS_CHECK
/// (the answer lost, or the power cut before it was asked).
struct Cut {
    writes: usize,
    fail: usize,
    quiet: bool,
}
impl Cut {
    fn new(fail: usize, quiet: bool) -> Cut {
        Cut { writes: 0, fail, quiet }
    }
}
impl Medium for Cut {
    fn sectors(&mut self) -> u32 {
        Io.sectors()
    }
    fn read(&mut self, first: u32, count: u32, out: &mut Vec<u8>) -> bool {
        Io.read(first, count, out)
    }
    fn write(&mut self, first: u32, data: &[u8]) -> bool {
        self.writes += 1;
        self.writes <= self.fail && Io.write(first, data)
    }
    fn flush(&mut self) -> bool {
        Io.flush()
    }
    fn seal(&mut self, generation: u32, digest: &[u8; 32]) -> Option<[u8; 32]> {
        Io.seal(generation, digest)
    }
    fn check(&mut self, generation: u32, digest: &[u8; 32], tag: Option<&[u8; 32]>) -> Option<(u64, u32, bool)> {
        if self.quiet {
            return None;
        }
        Io.check(generation, digest, tag)
    }
}

#[test]
fn an_update_cut_before_its_directory_keeps_the_version_before() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "keep", &program("keep"));
    install(&mut w, &mut store, "notes", &program("notes v1"));
    // An update writes the program, then the hash table, then the directory:
    // the third write fails. The table must not have gone over v1.
    *w.rt.fs.writable(crate::open::policy::STAGED, true, true, 0).unwrap() = program("notes v2");
    assert_eq!(store.install(&mut w.rt.fs, &mut Cut::new(2, false), "notes", "notes", 7).err(), Some("directory write failed"));
    // A removal writes the table, then the directory.
    assert_eq!(store.remove(&mut w.rt.fs, &mut Cut::new(1, false), "keep").err(), Some("directory write failed"));
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 20);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: directory generation 2 checked"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), Some(program("notes v1")), "{}", w.log());
    assert_eq!(app(&w, "keep"), Some(program("keep")));
}

#[test]
fn a_directory_written_but_not_yet_checked_is_taken_at_the_next_start() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "notes", &program("notes v1"));
    let disk = crate::storage::disk().unwrap();
    let older = sectors(&disk, APPS, APP_SECTORS);
    // The update's directory is durable; the power goes before Storage is told.
    *w.rt.fs.writable(crate::open::policy::STAGED, true, true, 0).unwrap() = program("notes v2");
    store.install(&mut w.rt.fs, &mut Cut::new(usize::MAX, true), "notes", "notes", 7).unwrap();
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 21);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: directory generation 2 checked"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), Some(program("notes v2")));
    // The record moved up: the directory of before is refused from now on.
    let (image, kept, disk) = off(w);
    put(&disk, APPS, &older);
    let mut w = on(&image, &kept, 22);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("put back from an older state (generation 1, the record has 2)"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), None);
}

#[test]
fn a_directory_whose_tag_does_not_verify_is_refused() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "notes", &program("notes"));
    // The first install went to copy 1. Its title changed, the CRC made
    // right, as someone who could write the plaintext would: the tag is
    // Storage's, under a key that never leaves it.
    let mut raw = Vec::new();
    assert!(Io.read(4, 4, &mut raw));
    assert_eq!(&raw[32..37], b"notes");
    raw[56] = b'N';
    let crc = appstore::crc32(&raw[16..2048]);
    raw[12..16].copy_from_slice(&crc.to_le_bytes());
    assert!(Io.write(4, &raw) && Io.flush());
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 23);
    let store = Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(w.logged("installed apps: the directory was changed outside VioletOS (generation 1, the record has 1); no app is loaded"), 1, "{}", w.log());
    assert_eq!(app(&w, "notes"), None);
    assert!(store.entries.is_empty());
}

#[test]
fn one_damaged_record_copy_does_not_let_the_app_store_go_back() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    install(&mut w, &mut store, "notes", &program("notes 1.0, with the bug"));
    let disk = crate::storage::disk().unwrap();
    let older = sectors(&disk, APPS, APP_SECTORS);
    install(&mut w, &mut store, "notes", &program("notes 1.1, fixed"));
    let (image, kept, disk) = off(w);
    let newer = disk.image();
    // The record's two copies are one record: no older one is left.
    assert_eq!(sectors(&disk, RECORD, 1), sectors(&disk, RECORD + 1, 1));
    for k in 0..2 {
        let d = TestDisk::from_image(newer.clone());
        put(&d, APPS, &older);
        put(&d, RECORD + k, &[0x5a; 512]);
        let mut w = on(&image, &Persisted { disk: Some(d), ..kept.clone() }, 24 + k as u64);
        assert_eq!(crate::storage::seal_event(), Some(SealEvent::Checked));
        Store::load(&mut w.rt.fs, &mut Io);
        assert_eq!(w.logged("put back from an older state (generation 1, the record has 2)"), 1, "copy {k}: {}", w.log());
        assert_eq!(app(&w, "notes"), None);
    }
}

#[test]
fn a_sealed_ro_app_bundle_mounts_demand_reads_coexists_and_catches_tampering() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    // Coexists with a regular single-binary app.
    install(&mut w, &mut store, "notes", &program("notes 1.0"));
    let lib_payload = vec![0xab; 10_000];
    let raw = crate::open::bundle::encode(
        "bin/browser",
        "net\naudio\n",
        &[
            ("bin/browser", 0o755, b"\x7fELFbrowser-entry"),
            ("libexec/WebContent", 0o755, b"\x7fELFwebcontent"),
            ("lib/libweb.so", 0o644, &lib_payload),
        ],
    )
    .unwrap();
    let mut cursor = 0usize;
    let n = store
        .install_bundle_stream(&mut w.rt.fs, &mut Io, "browser", "Browser", 0, raw.len() as u32, |dst| {
            let take = dst.len().min(raw.len() - cursor);
            dst[..take].copy_from_slice(&raw[cursor..cursor + take]);
            cursor += take;
            Ok(take)
        })
        .unwrap();
    assert_eq!(n, raw.len());
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/browser"), Some("/apps/browser/bin/browser"));
    let backing = w.rt.fs.bundle_file("/apps/browser/lib/libweb.so").unwrap();
    let slice = appstore::read_bundle_slice(&mut Io, backing, 4096, 512).unwrap();
    assert_eq!(slice, vec![0xab; 512]);

    // Reboot: bundle reloads from Storage via streaming SHA-256 and mounts without loading payloads.
    let (image, kept, _disk) = off(w);
    let mut w = on(&image, &kept, 30);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(app(&w, "notes"), Some(program("notes 1.0")));
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/browser"), Some("/apps/browser/bin/browser"));
    let wc = w.rt.fs.bundle_file("/apps/browser/libexec/WebContent").unwrap();
    assert_eq!(appstore::read_bundle_slice(&mut Io, wc, 0, 64).unwrap(), b"\x7fELFwebcontent");

    // Uninstall removes the bundle mount cleanly while keeping other apps.
    store.remove(&mut w.rt.fs, &mut Io, "browser").unwrap();
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/browser"), None);
    assert!(w.rt.fs.bundle_file("/apps/browser/bin/browser").is_none());
    assert_eq!(app(&w, "notes"), Some(program("notes 1.0")));

    // Incremental chunk upload (as USB `bundle-push` sends 64 KiB blocks) works identically.
    let mut offset = 0usize;
    while offset < raw.len() {
        let end = (offset + 4096).min(raw.len());
        assert_eq!(store.push_bundle_chunk(&mut w.rt.fs, &mut Io, "browser", "Browser", offset as u32, &raw[offset..end], 0), Ok(false));
        if offset == 0 {
            let side = program("side");
            let sum = crate::open::sha256(&side).iter().map(|b| format!("{b:02x}")).collect::<String>();
            *w.rt.fs.writable(&format!("/tmp/get-{sum}"), true, true, 0).unwrap() = side;
            assert_eq!(store.add_app(&mut w.rt.fs, &mut Io, "side", "Side", &sum, 0), Ok(true));
        }
        offset = end;
    }
    assert_eq!(store.push_bundle_chunk(&mut w.rt.fs, &mut Io, "browser", "Browser", raw.len() as u32, &[], 0), Ok(true));
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 31);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(app(&w, "side"), Some(program("side")));
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/browser"), Some("/apps/browser/bin/browser"));
}

#[test]
fn store_python_download_preserves_agent_staging_and_survives_restart() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let name = "py0123456789";
    let source = b"#!/bin/python3\nprint(123)\n";
    let hash = crate::open::sha256(source).iter().map(|b| format!("{b:02x}")).collect::<String>();
    let path = format!("/tmp/get-{hash}");
    let fs = &mut w.rt.fs;
    *fs.writable(crate::open::policy::STAGED, true, true, 0).unwrap() = b"agent transfer".to_vec();
    *fs.writable(&path, true, true, 0).unwrap() = b"#!/bin/python3\nchanged".to_vec();
    assert_eq!(store.add_app(fs, &mut Io, name, "Tally", &hash, 0), Err("download changed"));
    *fs.writable(&path, true, true, 0).unwrap() = source.to_vec();
    assert_eq!(store.add_app(fs, &mut Cut::new(1, false), name, "Tally", &hash, 0), Err("directory write failed"));
    assert!(store.entries.is_empty());
    assert_eq!(fs.contents(&path), Some(source.as_slice()));
    assert_eq!(store.add_app(fs, &mut Io, name, "Tally", &hash, 0), Ok(true));
    fs.unlink(&path, false).unwrap();
    assert_eq!(store.add_app(fs, &mut Io, name, "Tally", &hash, 0), Ok(false));
    assert_eq!(fs.contents(crate::open::policy::STAGED), Some(b"agent transfer".as_slice()));
    assert_eq!(store.entries.len(), 1);
    let other = b"#!/bin/python3\nprint(456)\n";
    let other_sum = crate::open::sha256(other).iter().map(|b| format!("{b:02x}")).collect::<String>();
    *fs.writable(&format!("/tmp/get-{other_sum}"), true, true, 0).unwrap() = other.to_vec();
    assert_eq!(store.add_app(fs, &mut Io, name, "Tally", &other_sum, 0), Err("remove existing version first"));
    let package = b"VGZ1\0\0\0\0system runtime";
    let sum = crate::open::sha256(package).iter().map(|b| format!("{b:02x}")).collect::<String>();
    *fs.writable(&format!("/tmp/get-{sum}"), true, true, 0).unwrap() = package.to_vec();
    assert!(store.add_app(fs, &mut Io, "runtime", "Runtime", &sum, 0).is_err());
    let native = program("native");
    let sum = crate::open::sha256(&native).iter().map(|b| format!("{b:02x}")).collect::<String>();
    *fs.writable(&format!("/tmp/get-{sum}"), true, true, 0).unwrap() = native.clone();
    store.add_app(fs, &mut Io, "native", "Native", &sum, 0).unwrap();
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 2);
    Store::load(&mut w.rt.fs, &mut Io);
    assert_eq!(app(&w, name).as_deref(), Some(source.as_slice()));
    assert_eq!(app(&w, "native"), Some(native));
}

/// A package as tools/build_python_package.py makes it: "VGZ1", the gzip's
/// length, then the gzip (stored blocks) of a newc cpio archive.
fn package(files: &[(&str, &[u8])]) -> Vec<u8> {
    let mut cpio = Vec::new();
    let mut entry = |name: &str, mode: u32, data: &[u8]| {
        let fields = [0, mode, 0, 0, 1, 0, data.len() as u32, 0, 0, 0, 0, name.len() as u32 + 1, 0];
        cpio.extend_from_slice(b"070701");
        for f in fields {
            cpio.extend_from_slice(format!("{f:08x}").as_bytes());
        }
        cpio.extend_from_slice(name.as_bytes());
        cpio.push(0);
        cpio.resize(cpio.len().next_multiple_of(4), 0);
        cpio.extend_from_slice(data);
        cpio.resize(cpio.len().next_multiple_of(4), 0);
    };
    for (name, data) in files {
        entry(name, 0o100755, data);
    }
    entry("TRAILER!!!", 0, b"");
    let mut gz = vec![0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff];
    let blocks: Vec<&[u8]> = cpio.chunks(0xffff).collect();
    for (i, block) in blocks.iter().enumerate() {
        gz.push(u8::from(i + 1 == blocks.len()));
        gz.extend_from_slice(&(block.len() as u16).to_le_bytes());
        gz.extend_from_slice(&(!(block.len() as u16)).to_le_bytes());
        gz.extend_from_slice(block);
    }
    gz.extend_from_slice(&appstore::crc32(&cpio).to_le_bytes());
    gz.extend_from_slice(&(cpio.len() as u32).to_le_bytes());
    let mut out = b"VGZ1".to_vec();
    out.extend_from_slice(&(gz.len() as u32).to_le_bytes());
    out.extend_from_slice(&gz);
    out
}

/// `Io`, noting each whole program it reads (a package or an ELF) and
/// whether the caller had already reserved room for all of it.
#[derive(Default)]
struct Watch {
    read: Vec<&'static str>,
    grew: bool,
}
impl Medium for Watch {
    fn sectors(&mut self) -> u32 {
        Io.sectors()
    }
    fn read(&mut self, first: u32, count: u32, out: &mut Vec<u8>) -> bool {
        let room = out.capacity() - out.len() >= count as usize * 512;
        let ok = Io.read(first, count, out);
        let kind = if out.starts_with(b"VGZ1") { "package" } else if out.starts_with(b"\x7fELF") { "program" } else { "" };
        if count > 1 && !kind.is_empty() {
            self.read.push(kind);
            self.grew |= !room;
        }
        ok
    }
    fn write(&mut self, first: u32, data: &[u8]) -> bool {
        Io.write(first, data)
    }
    fn flush(&mut self) -> bool {
        Io.flush()
    }
    fn seal(&mut self, generation: u32, digest: &[u8; 32]) -> Option<[u8; 32]> {
        Io.seal(generation, digest)
    }
    fn check(&mut self, generation: u32, digest: &[u8; 32], tag: Option<&[u8; 32]>) -> Option<(u64, u32, bool)> {
        Io.check(generation, digest, tag)
    }
}

#[test]
fn python_comes_back_after_a_restart_unpacked_before_the_other_programs_are_read() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let notes = program("notes");
    install(&mut w, &mut store, "notes", &notes);
    let stdlib = vec![b'#'; 3000];
    install(&mut w, &mut store, "python", &package(&[("bin/python3", b"\x7fELF python"), ("lib/python3.12/os.py", &stdlib)]));
    assert_eq!(w.rt.fs.contents("/bin/python3"), Some(&b"\x7fELF python"[..]));
    let (image, kept, _) = off(w);
    let mut w = on(&image, &kept, 2);
    let mut io = Watch::default();
    let store = Store::load(&mut w.rt.fs, &mut io);
    assert_eq!(w.logged("installed apps: package python (2 files)"), 1, "{}", w.log());
    assert_eq!(w.rt.fs.contents("/bin/python3"), Some(&b"\x7fELF python"[..]));
    assert_eq!(w.rt.fs.contents("/lib/python3.12/os.py"), Some(stdlib.as_slice()));
    assert_eq!(app(&w, "notes"), Some(notes));
    // Unpacking needs the heap's largest block (Python: 14 MB in one piece
    // on the phone), so the package is read first, though installed last,
    // and every program is read into room reserved for all of it.
    assert_eq!(io.read, ["package", "program"]);
    assert!(!io.grew);
    assert!(store.list().contains("python\t"));
}

#[test]
fn a_large_bundle_says_how_far_its_check_is_until_it_mounts() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let lib = vec![0x5a; appstore::EAGER_BUNDLE as usize + (1 << 20)];
    let raw = crate::open::bundle::encode("bin/big", "", &[("bin/big", 0o755, b"\x7fELFbig"), ("lib/libbig.so", 0o644, &lib)]).unwrap();
    let mut cursor = 0usize;
    store
        .install_bundle_stream(&mut w.rt.fs, &mut Io, "big", "Big", 0, raw.len() as u32, |dst| {
            let take = dst.len().min(raw.len() - cursor);
            dst[..take].copy_from_slice(&raw[cursor..cursor + take]);
            cursor += take;
            Ok(take)
        })
        .unwrap();
    assert_eq!(store.checking("big"), None, "a fresh install is checked as it arrives");

    // After a restart it is hashed in the background, and says so meanwhile.
    let (image, kept, _disk) = off(w);
    let mut w = on(&image, &kept, 30);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    assert!(store.verifying());
    assert_eq!(store.checking("big"), Some(0));
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/big"), None);
    let mut last = 0;
    while store.verifying() {
        store.verify_step(&mut w.rt.fs, &mut Io, 4);
        if let Some(pct) = store.checking("big") {
            assert!(pct >= last && pct < 100);
            last = pct;
        }
    }
    assert!(last > 0);
    assert_eq!(store.checking("big"), None);
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/big"), Some("/apps/big/bin/big"));
}

#[test]
fn a_chunked_bundle_checks_each_chunk_against_its_table() {
    use crate::open::bundle::{self, CHUNK_SHIFT};
    let big = (0..300_000u32).map(|i| (i * 7 + i / 300) as u8).collect::<Vec<u8>>();
    let raw = bundle::encode_with("bin/app", "net\n", &[("bin/app", 0o755, b"\x7fELFapp"), ("lib/big.so", 0o644, &big)], true).unwrap();
    let meta = bundle::parse_metadata(&raw).unwrap();
    let h = &meta.header;
    assert!(h.chunked());
    let start = h.payload_start().unwrap();
    assert_eq!(start % (1 << CHUNK_SHIFT), 0);
    for f in meta.files.iter().filter(|f| f.len > 0) {
        assert_eq!(f.offset % (1 << CHUNK_SHIFT), 0, "{} starts on a chunk", f.path);
    }
    let meta_bytes = &raw[..h.metadata_end().unwrap() as usize];
    let chunks = h.chunk_table_len / 32;
    assert_eq!(chunks, (h.total_size - start) >> CHUNK_SHIFT);
    for k in 0..chunks {
        let at = (start + (k << CHUNK_SHIFT)) as usize;
        assert!(bundle::check_chunk(h, meta_bytes, k, &raw[at..at + (1 << CHUNK_SHIFT)]), "chunk {k}");
    }
    // A changed byte fails its chunk alone.
    let lib = meta.files.iter().find(|f| f.path == "lib/big.so").unwrap();
    let mut bad = raw.clone();
    bad[lib.offset as usize + 70_000] ^= 1;
    let k = bundle::chunk_of(h, lib.offset + 70_000).unwrap();
    let at = (start + (k << CHUNK_SHIFT)) as usize;
    assert!(!bundle::check_chunk(h, meta_bytes, k, &bad[at..at + (1 << CHUNK_SHIFT)]));
    assert!(bundle::check_chunk(h, meta_bytes, k - 1, &bad[at - (1 << CHUNK_SHIFT)..at]));
    // A table that does not cover the payload is refused.
    let mut short = raw.clone();
    short[52..56].copy_from_slice(&(h.chunk_table_len - 32).to_le_bytes());
    assert_eq!(bundle::parse_header(&short), Err("bad bundle chunk table"));
    // Unchunked bundles parse as before.
    assert!(!bundle::parse_header(&bundle::encode("bin/app", "", &[("bin/app", 0o755, b"x")]).unwrap()).unwrap().chunked());
}

/// Installing a bundle over one whose files' pages are kept (the page cache
/// of runtime/open/pagein.rs, kept after an app exits) forgets them, and so
/// does removing it: a later launch reads what is installed now.
#[test]
fn a_bundle_installed_over_or_removed_forgets_the_pages_kept_for_its_files() {
    use crate::open::memory::{pagein, Source};
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let push = |store: &mut Store, w: &mut World, byte: u8| {
        let raw = crate::open::bundle::encode("bin/web", "", &[("bin/web", 0o755, b"\x7fELFweb"), ("lib/libweb.so", 0o644, &vec![byte; 8192])]).unwrap();
        assert_eq!(store.push_bundle_chunk(&mut w.rt.fs, &mut Io, "web", "Web", 0, &raw, 0), Ok(false));
        assert_eq!(store.push_bundle_chunk(&mut w.rt.fs, &mut Io, "web", "Web", raw.len() as u32, &[], 0), Ok(true));
    };
    push(&mut store, &mut w, 0xab);
    let _manager = super::procmgr::manager(crate::open::pool::PAGES);
    /// pagein.rs's reads, through the shipped Storage (data.rs `AppWindow`).
    struct Extent;
    impl pagein::Sectors for Extent {
        fn read(&mut self, first: u32, count: u32, out: &mut Vec<u8>) -> bool {
            Io.read(first, count, out)
        }
        fn send(&mut self, _: u32, _: u32) -> bool {
            false
        }
        fn take(&mut self, _: &mut Vec<u8>) -> Option<bool> {
            Some(false)
        }
    }
    pagein::host::set(Box::new(Extent));
    // An app mapped libweb.so (syscall.rs `file_object`'s key), touched a page, and exited.
    let path = "/apps/web/lib/libweb.so";
    let object = |w: &World| {
        let b = *w.rt.fs.bundle_file(path).unwrap();
        pagein::object(format!("{}\0bundle {} {} {}", path, b.first_sector, b.offset, b.len), u64::from(b.len), Source::Bundle(b)).unwrap()
    };
    let first_page = |o: &crate::open::memory::FileObj| {
        let bytes = o.source.read(0, o.page as usize).unwrap();
        let mut page = bytes.clone();
        page.resize(o.page as usize, 0);
        o.fill(0, &page).unwrap();
        bytes[0]
    };
    let old = object(&w);
    assert_eq!(first_page(&old), 0xab);
    let id = old.id;
    drop(old);
    assert_eq!(pagein::kept(), (1, 1, 1));
    assert_eq!(object(&w).id, id, "kept for the next launch");
    // Installed over: forgotten, and the next launch reads the new build.
    push(&mut store, &mut w, 0xcd);
    assert_eq!(pagein::kept(), (0, 0, 0), "pages of the old build kept");
    let new = object(&w);
    assert_ne!(new.id, id);
    assert_eq!(first_page(&new), 0xcd);
    drop(new);
    // Removed: forgotten too.
    store.remove(&mut w.rt.fs, &mut Io, "web").unwrap();
    assert_eq!(pagein::kept().0, 0);
}

/// The background check of a large bundle as the loop runs it (mod.rs
/// `page_ins`): one window asked for at a time (`verify_next`), fed when
/// Storage has read it (`verify_feed`); a window read for a copy that was
/// installed over meanwhile is passed over, and a failed read drops it.
#[test]
fn a_large_bundle_is_checked_a_window_at_a_time_as_storage_reads_it() {
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let lib = vec![0x5a; appstore::EAGER_BUNDLE as usize + (1 << 20)];
    let raw = crate::open::bundle::encode("bin/big", "", &[("bin/big", 0o755, b"\x7fELFbig"), ("lib/libbig.so", 0o644, &lib)]).unwrap();
    let mut cursor = 0usize;
    store
        .install_bundle_stream(&mut w.rt.fs, &mut Io, "big", "Big", 0, raw.len() as u32, |dst| {
            let take = dst.len().min(raw.len() - cursor);
            dst[..take].copy_from_slice(&raw[cursor..cursor + take]);
            cursor += take;
            Ok(take)
        })
        .unwrap();
    let (image, kept, _disk) = off(w);
    let mut w = on(&image, &kept, 30);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    assert!(store.verifying());
    let mut windows = 0;
    while store.verifying() {
        let (first, count) = store.verify_next().expect("a window to read");
        assert_eq!(store.verify_next(), None, "a second window asked before the first was fed");
        let mut buf = Vec::new();
        assert!(Io.read(first, count, &mut buf));
        store.verify_feed(&mut w.rt.fs, &mut Io, Some(&buf));
        windows += 1;
    }
    assert_eq!(windows, raw.len().div_ceil(64 << 10));
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/big"), Some("/apps/big/bin/big"));

    // Again after a restart: a read that fails refuses the bundle.
    let (image, kept, _disk) = off(w);
    let mut w = on(&image, &kept, 31);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let _ = store.verify_next().unwrap();
    store.verify_feed(&mut w.rt.fs, &mut Io, None);
    assert!(!store.verifying());
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/big"), None);

    // And a window asked for a copy installed over meanwhile is not hashed into anything.
    let (image, kept, _disk) = off(w);
    let mut w = on(&image, &kept, 32);
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let (first, count) = store.verify_next().unwrap();
    let small = crate::open::bundle::encode("bin/big", "", &[("bin/big", 0o755, b"\x7fELFsmall")]).unwrap();
    assert_eq!(store.push_bundle_chunk(&mut w.rt.fs, &mut Io, "big", "Big", 0, &small, 0), Ok(false));
    assert_eq!(store.push_bundle_chunk(&mut w.rt.fs, &mut Io, "big", "Big", small.len() as u32, &[], 0), Ok(true));
    let mut buf = Vec::new();
    assert!(Io.read(first, count, &mut buf));
    store.verify_feed(&mut w.rt.fs, &mut Io, Some(&buf));
    assert!(!store.verifying());
    assert_eq!(w.rt.fs.resolve_app_entry("/apps/big"), Some("/apps/big/bin/big"), "the new copy stays mounted");
}

/// A chunked bundle (bundle.rs HDR_CHUNKED) mounts at the next boot from its
/// metadata alone, with nothing checked in the background, and each chunk
/// is checked when read: a changed byte on the disk fails the reads of its
/// chunk only.
#[test]
fn a_chunked_bundle_mounts_at_boot_and_a_changed_chunk_fails_its_reads_alone() {
    use crate::open::bundle::{self, CHUNK_SHIFT};
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let disk = crate::storage::disk().unwrap();
    let before = disk.image();
    let lib: Vec<u8> = (0..300_000u32).map(|i| (i * 13 + i / 777) as u8).collect();
    let raw = bundle::encode_with("bin/app", "", &[("bin/app", 0o755, b"\x7fELFapp"), ("lib/big.so", 0o644, &lib)], true).unwrap();
    let mut cursor = 0usize;
    store
        .install_bundle_stream(&mut w.rt.fs, &mut Io, "chunky", "Chunky", 0, raw.len() as u32, |dst| {
            let take = dst.len().min(raw.len() - cursor);
            dst[..take].copy_from_slice(&raw[cursor..cursor + take]);
            cursor += take;
            Ok(take)
        })
        .unwrap();
    let meta = bundle::parse_metadata(&raw).unwrap();
    let end = meta.header.metadata_end().unwrap() as usize;
    let _ = end;
    let lib_backing = *w.rt.fs.bundle_file("/apps/chunky/lib/big.so").unwrap();
    assert_eq!(appstore::read_bundle_slice(&mut Io, &lib_backing, 1000, 5000).unwrap(), lib[1000..6000].to_vec());
    let after = disk.image();
    let first = (APPS + 8..APPS + APP_SECTORS).find(|&s| before[s * 512..][..512] != after[s * 512..][..512]).unwrap();

    // The next boot mounts it at once, nothing pending.
    let lib_entry = meta.files.iter().find(|f| f.path == "lib/big.so").unwrap();
    let (image, kept, disk) = off(w);
    let bad_at = lib_entry.offset as usize + 140_000;
    disk.0.borrow_mut().image[(first + bad_at / 512) * 512 + 3] ^= 0x10;
    let mut w = on(&image, &kept, 4);
    let store = Store::load(&mut w.rt.fs, &mut Io);
    assert!(!store.verifying(), "nothing checked in the background");
    assert_eq!(w.logged("installed apps: bundle chunky (2 files, entry bin/app, checked by chunk)"), 1, "{}", w.log());
    let b = *w.rt.fs.bundle_file("/apps/chunky/lib/big.so").unwrap();
    // Chunks 0 and 1 of the file read as installed; chunk 2 holds the change.
    assert_eq!(appstore::read_bundle_slice(&mut Io, &b, 0, 70_000).unwrap(), lib[..70_000].to_vec());
    assert_eq!(appstore::read_bundle_slice(&mut Io, &b, 140_000 - 10, 20), None, "the changed chunk is refused");
    assert_eq!(appstore::read_bundle_slice(&mut Io, &b, (3 << CHUNK_SHIFT) as u64, 100).unwrap(), lib[3 << CHUNK_SHIFT..(3 << CHUNK_SHIFT) + 100].to_vec());
}

/// Io that counts the sectors read.
struct Counted(u32);
impl Medium for Counted {
    fn sectors(&mut self) -> u32 {
        Io.sectors()
    }
    fn read(&mut self, first: u32, count: u32, out: &mut Vec<u8>) -> bool {
        self.0 += count;
        Io.read(first, count, out)
    }
    fn write(&mut self, first: u32, data: &[u8]) -> bool {
        Io.write(first, data)
    }
    fn flush(&mut self) -> bool {
        Io.flush()
    }
    fn seal(&mut self, generation: u32, digest: &[u8; 32]) -> Option<[u8; 32]> {
        Io.seal(generation, digest)
    }
    fn check(&mut self, generation: u32, digest: &[u8; 32], tag: Option<&[u8; 32]>) -> Option<(u64, u32, bool)> {
        Io.check(generation, digest, tag)
    }
}

#[test]
fn a_chunked_file_read_a_little_at_a_time_reads_each_chunk_once() {
    use crate::open::bundle::{self, sealed, CHUNK_SHIFT};
    let mut w = phone();
    let mut store = Store::load(&mut w.rt.fs, &mut Io);
    let lib: Vec<u8> = (0..300_000u32).map(|i| (i * 7 + i / 333) as u8).collect();
    let raw = bundle::encode_with("bin/app", "", &[("bin/app", 0o755, b"\x7fELFapp"), ("lib/big.so", 0o644, &lib)], true).unwrap();
    let mut cursor = 0usize;
    store
        .install_bundle_stream(&mut w.rt.fs, &mut Io, "pieces", "Pieces", 0, raw.len() as u32, |dst| {
            let take = dst.len().min(raw.len() - cursor);
            dst[..take].copy_from_slice(&raw[cursor..cursor + take]);
            cursor += take;
            Ok(take)
        })
        .unwrap();
    let b = *w.rt.fs.bundle_file("/apps/pieces/lib/big.so").unwrap();
    // The whole file in 4 KiB reads, as a buffered reader asks for it.
    let mut io = Counted(0);
    let mut got = Vec::new();
    while got.len() < lib.len() {
        got.extend(appstore::read_bundle_slice(&mut io, &b, got.len() as u64, 4096).unwrap());
    }
    assert_eq!(got, lib);
    let chunk = 1u32 << CHUNK_SHIFT;
    let chunks = (lib.len() as u32).div_ceil(chunk) + 1; // the file need not start on a chunk
    assert!(io.0 <= chunks * chunk / 512, "{} sectors read for {} chunks", io.0, chunks);
    // Read again: all from the kept chunks while they fit.
    assert!(chunks as usize <= sealed::KEPT);
    let mut again = Counted(0);
    assert_eq!(appstore::read_bundle_slice(&mut again, &b, 0, lib.len()).unwrap(), lib);
    assert_eq!(again.0, 0);
    // Removed while a program still holds the file: its extent is read no
    // more, never read unchecked.
    sealed::forget("pieces");
    assert!(sealed::gone(b.first_sector) && sealed::checked(b.first_sector));
    assert!(appstore::read_bundle_slice(&mut Counted(0), &b, 0, 4096).is_none());
    assert!(!sealed::check(b.first_sector, 0, &[0; 65536]));
}
