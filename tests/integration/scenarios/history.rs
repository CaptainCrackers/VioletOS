//! Shipped file bridge, Storage, Sentinel, app store and restore code.
//! The stand-in supplies the clock, app notifications and authenticated
//! foreground. trusted_ui.rs separately drives the owner check through Display.
use crate::filebridge::{self as fb, twin};
use crate::open::{appstore, bundle, elf, manifest, policy, sha256, sysui};
use crate::testdisk::TestDisk;
use history_format::{Snapshot, LIVE, SLOTS, UNDO, WINDOW};

#[path = "../../../runtime/open/history.rs"]
mod history;
#[path = "../../../runtime/open/history_apps.rs"]
mod history_apps;
#[path = "../../../runtime/open/history_format.rs"]
mod history_format;

mod sys {
    pub struct Lowered;
    impl Lowered {
        pub fn new() -> Self {
            Self
        }
    }
}

mod data {
    pub(super) use super::super::integrity::Io as AppWindow;
    use std::cell::Cell;
    // Drop this phone immediately after one real durable sync.
    thread_local!(pub static CUT: Cell<usize> = const { Cell::new(0) });
    pub fn sync(fs: &mut crate::filebridge::Files) -> bool {
        let ok = crate::filebridge::data::sync(fs);
        CUT.with(|at| {
            let left = at.get();
            if left > 0 {
                at.set(left - 1);
                if left == 1 && ok {
                    std::panic::panic_any("power cut")
                }
            }
        });
        ok
    }
}

const NOTE: &str = "/data/notes.faceplate.0";
const HOME: &str = "/data/home.layout";
const EXTRA: &str = "/data/weather.reading";
const SECRET: &[u8] = b"disposable network credential";
const INITIAL: &[u8] = b"owner draft at checkpoint";
const LIVE_NOTE: &[u8] = b"edited after checkpoint";

struct Running {
    path: String,
    owner: String,
}
struct Runtime {
    fs: fb::Files,
    store: appstore::Store,
    book: manifest::Book,
    apps: Vec<Option<Running>>,
    auth: sysui::HistoryAuth,
    grants: &'static str,
}

impl Runtime {
    fn boot(disk: TestDisk) -> Self {
        let (mut rt, _) = fb::phone_on(Vec::new(), disk);
        let store = appstore::Store::load(rt.fs.local_mut(), &mut data::AppWindow);
        let book = manifest::Book::load(rt.fs.local_mut());
        let mut rt = Runtime {
            fs: rt.fs,
            store,
            book,
            apps: Vec::new(),
            auth: Default::default(),
            grants: "",
        };
        assert!(rt.history_recover());
        rt
    }
    fn authenticate(&mut self) {
        self.auth = sysui::HistoryAuth::Asking(1);
        self.auth.update(1, sysui::Mode::App, true, 0);
    }
    fn history_authorized(&self, i: usize) -> bool {
        self.auth.valid(i as u32, 1)
    }
    fn clock(&self, _: u32) -> u64 {
        7_000_000_000
    }
    fn consents(&self, _: Option<&str>) -> String {
        self.grants.into()
    }
    fn finish_app_change(&mut self, _: &str, wipe: bool) {
        assert!(!wipe)
    }
    fn apps_changed(&mut self) {}
    fn sync_trusted_ui_setting(_: &str, _: &str) {}
    fn setting(&self, k: &str) -> Option<String> {
        let text = self.bytes(manifest::SETTINGS);
        std::str::from_utf8(&text)
            .unwrap()
            .lines()
            .filter_map(|line| line.split_once('='))
            .find_map(|(key, value)| (key == k).then(|| value.to_string()))
    }
    fn bytes(&self, path: &str) -> Vec<u8> {
        self.fs.with(path, |b| b.to_vec()).unwrap_or_default()
    }
    fn put(&mut self, path: &str, b: &[u8]) {
        assert!(self.fs.replace(path, b, 1))
    }
    fn cmd(&mut self, line: &str) -> String {
        self.history_command(1, line.split_whitespace())
    }
    fn read(&mut self, slot: usize) -> (String, Snapshot) {
        let s = self.cmd(&format!("read {slot}"));
        let id = s
            .strip_prefix("ok ")
            .unwrap_or_else(|| panic!("read {slot}: {s}"))
            .to_owned();
        (id, Snapshot::decode(&self.bytes(WINDOW)).unwrap())
    }
    fn request(&mut self, verb: &str, slot: usize, arg: &str) -> String {
        let (live, _) = self.read(LIVE);
        let (id, past) = self.read(slot);
        if arg == "0" {
            self.put(WINDOW, &past.notes[0]);
        }
        format!("{verb} {slot} 123456 {live} {id} {arg}")
    }
    fn unrelated(&self) {
        assert_eq!(self.bytes(EXTRA), b"unrelated");
        assert_eq!(self.bytes("/data/networks"), SECRET);
        assert_eq!(self.setting("agent.token").as_deref(), Some("present"));
    }
    fn before(&self) {
        assert_eq!(self.bytes(NOTE), LIVE_NOTE);
        assert_eq!(self.bytes(HOME), b"layout B");
        assert_eq!(self.setting("time.city").as_deref(), Some("2"));
        self.unrelated();
    }
    fn after(&self) {
        assert_eq!(self.bytes(NOTE), INITIAL);
        assert_eq!(self.bytes(HOME), b"layout A");
        assert_eq!(self.setting("time.city").as_deref(), Some("1"));
        self.unrelated();
    }
}

fn phone() -> Runtime {
    let mut r = Runtime::boot(TestDisk::new(crate::storage::SECTORS));
    r.put(NOTE, INITIAL);
    r.put(HOME, b"layout A");
    r.put(EXTRA, b"unrelated");
    r.put("/data/networks", SECRET);
    r.put(
        manifest::SETTINGS,
        b"time.city=1\nagent.token=never-restore\n",
    );
    assert!(r.cmd("save 0 12345").starts_with("error"));
    r.authenticate();
    assert_eq!(r.cmd("save 0 12345"), "ok");
    assert!(r
        .history_command(2, "read 0".split_whitespace())
        .starts_with("error"));
    let (_, saved) = r.read(0);
    assert_eq!(saved.date, 12345);
    assert_eq!(saved.prefs, b"time.city=1\n");
    assert_eq!(saved.notes[0], INITIAL);
    let disk = crate::storage::disk().unwrap().image();
    assert!(!disk.windows(INITIAL.len()).any(|bytes| bytes == INITIAL));
    r.put(NOTE, LIVE_NOTE);
    r.put(HOME, b"layout B");
    r.put(manifest::SETTINGS, b"time.city=2\nagent.token=present\n");
    assert!(data::sync(&mut r.fs));
    r
}

fn reboot() -> Runtime {
    Runtime::boot(TestDisk::from_image(
        crate::storage::disk().unwrap().image(),
    ))
}

#[test]
fn time_machine_full_restore_and_undo_survive_reboot() {
    let mut rt = phone();
    let req = rt.request("full", 0, "0");
    assert_eq!(rt.cmd(&req), "ok");
    rt.after();
    let mut rt = reboot();
    rt.after();
    assert!(rt.cmd("read 0").starts_with("error"));
    rt.authenticate();
    let undo = rt.request("full", UNDO, "0");
    assert_eq!(rt.cmd(&undo), "ok");
    reboot().before();
}

#[test]
fn time_machine_denies_stale_previews_recovers_deletion_and_checks_the_seal() {
    let mut rt = phone();
    let stale = rt.request("notes", 0, "0");
    rt.fs.unlink(NOTE, false).unwrap();
    assert!(rt.cmd(&stale).starts_with("error Data changed"));
    assert!(rt.fs.absent(NOTE));
    let req = rt.request("notes", 0, "0");
    assert_eq!(rt.cmd(&req), "ok");
    assert_eq!(rt.bytes(NOTE), INITIAL);
    assert_eq!(rt.bytes(HOME), b"layout B");
    assert_eq!(rt.setting("time.city").as_deref(), Some("2"));
    rt.unrelated();
    let mut b = rt.bytes("/data/.history-0");
    *b.last_mut().unwrap() ^= 1;
    rt.put("/data/.history-0", &b);
    assert!(rt.cmd("read 0").starts_with("error"));
}

#[test]
fn time_machine_recovers_after_every_restore_commit_boundary() {
    for cut in 1..=5 {
        let mut rt = phone();
        let req = rt.request("full", 0, "0");
        data::CUT.with(|at| at.set(cut));
        let stopped =
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| rt.cmd(&req))).unwrap_err();
        assert_eq!(stopped.downcast_ref::<&str>(), Some(&"power cut"));
        let rt = reboot();
        if cut == 5 {
            rt.after()
        } else {
            rt.before()
        }
        assert!(rt.fs.absent("/data/.history-intent"));
    }
}

#[test]
fn time_machine_recovers_after_a_failed_write() {
    let mut rt = phone();
    let req = rt.request("full", 0, "0");
    let disk = crate::storage::disk().unwrap();
    disk.fail_at(Some(0));
    assert!(rt.cmd(&req).starts_with("error"));
    disk.fail_at(None);
    reboot().before();
}

#[test]
fn time_machine_retains_only_the_newest_dated_slots() {
    let mut rt = phone();
    for n in 0..SLOTS {
        assert_eq!(rt.cmd(&format!("save 0 {}", 12346 + n)), "ok");
    }
    assert_eq!(rt.read(0).1.date, (12345 + SLOTS) as i64);
    assert_eq!(rt.cmd(&format!("read {UNDO}")), "empty");
}

#[test]
fn time_machine_installs_only_a_compatible_version_and_keeps_user_data() {
    let mut rt = Runtime::boot(TestDisk::new(32768));
    rt.authenticate();
    rt.put("/bin/python3", b"test interpreter");
    rt.put("/data/tally", b"seven");
    let install = |r: &mut Runtime, script: &[u8]| {
        r.store
            .install_bytes(
                r.fs.local_mut(),
                &mut data::AppWindow,
                "tally",
                "Tally",
                1,
                &mut script.to_vec(),
            )
            .unwrap();
    };
    let first = b"#!/bin/python3\nprint(1)\n";
    let second = b"#!/bin/python3\nprint(2)\n";
    install(&mut rt, first);
    assert_eq!(rt.cmd("save 0 100"), "ok");
    assert_eq!(rt.read(0).1.apps[0].1, sha256(first));
    install(&mut rt, second);
    let full = rt.request("full", 0, "-");
    assert!(rt.cmd(&full).starts_with("error"));
    let req = rt.request("app", 0, "tally");
    rt.apps.push(Some(Running {
        path: "/apps/tally".into(),
        owner: "tally".into(),
    }));
    assert!(rt.cmd(&req).starts_with("error"));
    assert_eq!(rt.cmd(&format!("read {UNDO}")), "empty");
    rt.apps.clear();
    assert_eq!(rt.cmd(&req), "ok");
    assert_eq!(rt.bytes("/apps/tally"), first);
    let rt = reboot();
    assert_eq!(rt.bytes("/apps/tally"), first);
    assert_eq!(rt.bytes("/data/tally"), b"seven");
}

#[test]
fn time_machine_restores_the_companions_single_program_bundle_exactly() {
    let mut rt = Runtime::boot(TestDisk::new(32768));
    rt.authenticate();
    rt.put("/bin/python3", b"test interpreter");
    rt.put("/data/tick", b"five");
    let pack = |script: &[u8], manifest: &str| {
        bundle::encode_with(
            "bin/tick",
            manifest,
            &[("bin/tick", 0o100755, script)],
            true,
        )
        .unwrap()
    };
    let install = |r: &mut Runtime, image: &[u8]| {
        for (i, chunk) in image.chunks(65536).enumerate() {
            assert!(!r
                .store
                .push_bundle_chunk(
                    r.fs.local_mut(),
                    &mut data::AppWindow,
                    "tick",
                    "Tick",
                    i as u32 * 65536,
                    chunk,
                    1
                )
                .unwrap());
        }
        r.store
            .push_bundle_finish_verified(
                r.fs.local_mut(),
                &mut data::AppWindow,
                "tick",
                image.len() as u32,
                sha256(image),
                1,
            )
            .unwrap();
    };
    let v1 = b"#!/bin/python3\nprint('v1')\n";
    let v2 = b"#!/bin/python3\nprint('v2')\n";
    let first = pack(v1, "caps: net\n");
    let second = pack(v2, "caps: net\n");
    install(&mut rt, &first);
    assert_eq!(rt.cmd("save 0 100"), "ok");
    assert_eq!(
        rt.read(0).1.apps,
        vec![("tick".into(), sha256(&first).to_vec())]
    );
    assert!(rt.bytes("/data/.history-0").len() < 4096);
    assert!(rt.history_apps(64).is_empty());
    let mut compact = rt.history_apps(65536).pop().unwrap().1;
    *compact.last_mut().unwrap() ^= 1;
    assert!(history_apps::digest("tick", &compact).is_none());
    install(&mut rt, &pack(v2, "caps: location\n"));
    let req = rt.request("app", 0, "tick");
    assert!(rt.cmd(&req).starts_with("error Incompatible"));
    assert_eq!(rt.cmd(&format!("read {UNDO}")), "empty");
    install(&mut rt, &second);
    let req = rt.request("app", 0, "tick");
    rt.grants = "net=allow";
    assert!(rt.cmd(&req).starts_with("error Reset app permissions"));
    assert_eq!(rt.cmd(&format!("read {UNDO}")), "empty");
    rt.grants = "net=ask";
    assert_eq!(rt.cmd(&req), "ok");
    let check = |r: &mut Runtime, script: &[u8], original: &[u8]| {
        let code = r.fs.local().bundle_file("/apps/tick/bin/tick").unwrap();
        assert_eq!(
            appstore::read_bundle_slice(&mut data::AppWindow, code, 0, 1024).unwrap(),
            script
        );
        assert_eq!(r.bytes("/data/tick"), b"five");
        r.put("/bin/python3", b"test interpreter");
        r.authenticate();
        assert_eq!(r.read(LIVE).1.apps[0].1, sha256(original));
    };
    let mut rt = reboot();
    check(&mut rt, v1, &first);
    let undo = rt.request("app", UNDO, "tick");
    assert_eq!(rt.cmd(&undo), "ok");
    check(&mut reboot(), v2, &second);
}

#[test]
fn time_machine_requires_room_for_undo_before_changing_live_files() {
    let mut rt = phone();
    // The disposable volume is 464 KiB. Fill it to less than one 32 KiB
    // allocation, then request a restore whose recovery image needs more.
    let body = vec![b'x'; 48 * 1024];
    rt.put(NOTE, &body);
    assert!(data::sync(&mut rt.fs));
    let req = rt.request("full", 0, "0");
    let mut exhausted = false;
    for n in 0..16 {
        let path = format!("/data/.disposable-{n}");
        rt.put(&path, &body[..32 * 1024]);
        if !data::sync(&mut rt.fs) {
            exhausted = true;
            rt.fs.unlink(&path, false).unwrap();
            assert!(data::sync(&mut rt.fs));
            break;
        }
    }
    assert!(exhausted);
    assert!(rt.cmd(&req).starts_with("error"));
    assert_eq!(rt.bytes(NOTE), body);
    let mut rt = reboot();
    rt.authenticate();
    assert_eq!(rt.bytes(NOTE), body);
    assert_eq!(rt.bytes(HOME), b"layout B");
    assert!(rt.fs.absent("/data/.history-intent"));
    assert_eq!(rt.read(0).1.notes[0], INITIAL);
    rt.unrelated();
}

#[test]
fn time_machine_blocks_launch_if_recovery_record_does_not_verify() {
    let mut rt = phone();
    rt.put("/data/.history-intent", b"invalid intent");
    assert!(!rt.history_recover());
    assert!(rt.cmd("save 0 12345").starts_with("error"));
    rt.before();
}
