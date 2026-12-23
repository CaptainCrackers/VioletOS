//! The file bridge (component 29): /data out of the Open Runtime. The
//! shipped server and the runtime's shipped side of it (vfs.rs, datalink.rs)
//! over the shipped Storage: an app's calls reach only its own view, files
//! go through and come back after a restart, a fault fails only the call in
//! flight and restarts the bridge alone, and the Open Runtime holds no
//! Storage capability.
use crate::filebridge::{self as fb, bridge::proto, App};

fn notes() -> Option<App> {
    // An app pushed or written since boot: the minimal profile.
    Some(App { owner: "notes".into(), origin: 2, manifest: String::new() })
}
fn settings() -> Option<App> {
    Some(App { owner: "settings".into(), origin: 0, manifest: "caps: net wifi-admin system\ndata: networks relay certificates\n".into() })
}
fn weather() -> Option<App> {
    // An Agent-built app: a manifest of its own, whose data: lines count for nothing.
    Some(App { owner: "weather".into(), origin: 1, manifest: "caps: net\ndata: networks\n".into() })
}
const ENOENT: i32 = -2;
const EACCES: i32 = -13;

#[test]
fn factory_code_is_visible_only_to_the_image_agent_after_a_restart() {
    for path in ["/data/.publish-code", "/data/.publish-key"] {
        let image_agent = Some(App { owner: "agent".into(), origin: 0, manifest: "caps: system".into() });
        let replacement = Some(App { owner: "agent".into(), origin: 1, manifest: "caps: system".into() });
        let (mut rt, bridge) = fb::phone(vec![image_agent, replacement, notes()]);
        assert!(rt.fs.replace(path, b"test credential", 1));
        assert!(fb::data::sync(&mut rt.fs));
        fb::restart(&bridge, &mut rt);
        // Access checks exercise the actual Files service independently of Runtime.
        let who = rt.who(0, path);
        assert_eq!(rt.fs.read_at_as(&who, path, 0, 32).as_deref(), Some(&b"test credential"[..]));
        assert!(!rt.fs.create_as(&who, path, true, true, 2));
        for i in [1, 2] {
            let who = rt.who(i, path);
            assert!(rt.fs.read_at_as(&who, path, 0, 32).is_none());
        }
    }
}

#[test]
fn an_apps_calls_reach_only_its_own_view() {
    let (mut rt, _b) = fb::phone(vec![notes(), settings(), weather()]);
    // The runtime's own saves name no app: its dot files, another app's, a shared one.
    for (p, d) in [("/data/.settings", &b"city=Lisbon\n"[..]), ("/data/weather.cache", b"sunny"), ("/data/networks", b"home\n")] {
        assert!(rt.fs.replace(p, d, 1), "{p}");
    }
    let me = rt.who(0, "/data/notes");
    assert!(rt.fs.create_as(&me, "/data/notes", true, true, 2));
    assert_eq!(rt.fs.write_as(&me, "/data/notes", 0, false, b"hello", 2).map(|w| w.end), Ok(5));
    assert_eq!(rt.fs.write_as(&me, "/data/notes", 0, true, b", world", 2).map(|w| w.end), Ok(12));
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes", 0, 64).as_deref(), Some(&b"hello, world"[..]));
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes", 7, 3).as_deref(), Some(&b"wor"[..]));
    assert!(rt.fs.mkdir_as(&me, "/data/notes.d").is_ok());
    // Everything else under /data is not there for it, whatever the
    // runtime's own check (which these calls skip) would have said.
    for p in ["/data/.settings", "/data/weather.cache", "/data/networks", "/data/notesx", "/data/.grants"] {
        let w = rt.who(0, p);
        assert!(rt.fs.stat_as(&w, p).is_none(), "{p}");
        assert_eq!(rt.fs.read_at_as(&w, p, 0, 64), None, "{p}");
        assert!(!rt.fs.create_as(&w, p, true, true, 3), "{p}");
        assert_eq!(rt.fs.write_as(&w, p, 0, false, b"x", 3), Err(ENOENT), "{p}");
        assert_eq!(rt.fs.resize_as(&w, p, 0, 3), Err(ENOENT), "{p}");
        assert_eq!(rt.fs.unlink_as(&w, p, false), Err(ENOENT), "{p}");
        assert_eq!(rt.fs.rename_as(&w, p, "/data/notes.stolen"), Err(ENOENT), "{p}");
    }
    // Nor can it move its own file onto another's name, or make /data's names.
    assert_eq!(rt.fs.rename_as(&me, "/data/notes", "/data/weather.cache"), Err(ENOENT));
    assert_eq!(rt.fs.mkdir_as(&me, "/data"), Err(EACCES));
    // Its listing of /data has its own names only; /data itself is there.
    let names: Vec<String> = rt.fs.list_as(&me, "/data").into_iter().map(|(n, _)| n).collect();
    assert_eq!(names, ["notes", "notes.d"]);
    assert!(rt.fs.stat_as(&me, "/data").is_some());
    // Settings' image manifest shares networks; an installed app's naming it does not.
    let s = rt.who(1, "/data/networks");
    assert_eq!(rt.fs.read_at_as(&s, "/data/networks", 0, 64).as_deref(), Some(&b"home\n"[..]));
    let w = rt.who(2, "/data/networks");
    assert_eq!(rt.fs.read_at_as(&w, "/data/networks", 0, 64), None);
    assert_eq!(rt.fs.read_at_as(&w, "/data/weather.cache", 0, 64).as_deref(), Some(&b"sunny"[..]));
    // The runtime's own requests reach all of /data.
    assert_eq!(rt.fs.with("/data/notes", |d| d.to_vec()).as_deref(), Some(&b"hello, world"[..]));
    assert_eq!(rt.fs.list("/data").len(), 5);
    // A raw request for an app is held to the rule too, and nothing but a
    // resolved path under /data is served, even for the runtime.
    let ask = |owner: &str, path: &str| fb::ask(proto::STAT, 0, &[], &proto::Paths { owner, origin: 2, manifest: "", path, path2: "" }, &[]).op as i32;
    assert_eq!(ask("notes", "/data/.settings"), ENOENT);
    assert_eq!(ask("notes", "/data/notes"), 0);
    for p in ["/apps/home", "/tmp/x", "/data/../apps/home", "/data//notes", "/data/./notes", "data/notes", "/datax"] {
        assert_eq!(ask("", p), ENOENT, "{p}");
    }
    // A request with an owner that can own nothing reaches no file.
    assert_eq!(ask("/", "/data/notes"), ENOENT);
}

#[test]
fn files_go_through_the_bridge_and_come_back_after_a_restart() {
    let (mut rt, b) = fb::phone(vec![notes()]);
    let me = rt.who(0, "/data/notes");
    // A file larger than one request (the test volume is small: an app may
    // hold a quarter of it), a folder with a file in it, a rename,
    // a move in from /tmp (the runtime's) and one out to /tmp.
    let big: Vec<u8> = (0..70_000u32).map(|i| (i * 7 % 251) as u8).collect();
    assert!(rt.fs.create_as(&me, "/data/notes.big", true, true, 5));
    assert_eq!(rt.fs.write_as(&me, "/data/notes.big", 0, false, &big, 5).map(|w| w.end), Ok(big.len() as u64));
    assert_eq!(rt.fs.stat_as(&me, "/data/notes.big").map(|s| s.size), Some(big.len() as u64));
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes.big", 0, 1 << 20).as_deref(), Some(&big[..]));
    assert_eq!(rt.fs.rename_as(&me, "/data/notes.big", "/data/notes.bigger"), Ok(()));
    assert!(rt.fs.stat_as(&me, "/data/notes.big").is_none());
    assert_eq!(rt.fs.mkdir_as(&me, "/data/notes"), Ok(()));
    assert!(rt.fs.create_as(&me, "/data/notes/a.txt", true, false, 6));
    assert_eq!(rt.fs.write_as(&me, "/data/notes/a.txt", 3, false, b"abc", 6).map(|w| w.end), Ok(6));
    assert_eq!(rt.fs.resize_as(&me, "/data/notes/a.txt", 5, 6), Ok(()));
    assert!(rt.fs.local_mut().replace("/tmp/x", b"from tmp", 7));
    assert_eq!(rt.fs.rename_as(&me, "/tmp/x", "/data/notes.moved"), Ok(()));
    assert!(rt.fs.local().contents("/tmp/x").is_none());
    assert!(rt.fs.create_as(&me, "/data/notes.out", true, true, 7) && rt.fs.write_as(&me, "/data/notes.out", 0, false, b"out", 7).is_ok());
    assert_eq!(rt.fs.rename_as(&me, "/data/notes.out", "/tmp/out"), Ok(()));
    assert_eq!(rt.fs.local().contents("/tmp/out"), Some(&b"out"[..]));
    // The 16 MiB bound on a file is the bridge's too (vma.rs resize_file).
    assert_eq!(rt.fs.write_as(&me, "/data/notes/a.txt", 17 << 20, false, b"x", 8), Err(-27));
    // An fsync of a file waits for the write-back's passes (Wait::Sync on
    // the phone), then says it is stored.
    let sync = fb::data::fsync(&mut rt.fs, &me, Some("/data/notes.bigger"), 0, 1);
    let mut answer = match sync {
        fb::data::Sync::Now(r) => Some(r),
        fb::data::Sync::Later(id) => {
            let mut a = None;
            for _ in 0..1000 {
                fb::data::flush(&mut rt.fs);
                a = fb::data::answer(id, 0);
                if a.is_some() {
                    break;
                }
            }
            a
        }
    };
    assert_eq!(answer.take(), Some(0));
    // An fsync of a file or folder outside /data has nothing to store and
    // answers 0 at once, as on 32-bit (data.rs), without asking the bridge.
    for p in ["/tmp/out", "/tmp", "/apps/home", "/", "/datax"] {
        assert!(matches!(fb::data::fsync(&mut rt.fs, &me, Some(p), 0, 1), fb::data::Sync::Now(0)), "{p}");
    }
    // The runtime's own small files: whether the volume holds them as they are.
    assert!(rt.fs.replace("/data/.shield-mode", b"sealed", 9) && !rt.fs.saved("/data/.shield-mode", b"sealed"));
    assert!(fb::data::sync(&mut rt.fs) && rt.fs.saved("/data/.shield-mode", b"sealed"));
    // After a clean restart the bridge has them all from Storage.
    fb::restart(&b, &mut rt);
    let me = rt.who(0, "/data/notes");
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes.bigger", 0, 1 << 20).as_deref(), Some(&big[..]));
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes/a.txt", 0, 64).as_deref(), Some(&b"\0\0\0ab"[..]));
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes.moved", 0, 64).as_deref(), Some(&b"from tmp"[..]));
    let mut names: Vec<String> = rt.fs.list_as(&me, "/data").into_iter().map(|(n, _)| n).collect();
    names.sort();
    assert_eq!(names, ["notes", "notes.bigger", "notes.moved"]);
    assert_eq!(rt.fs.with("/data/.shield-mode", |d| d.to_vec()).as_deref(), Some(&b"sealed"[..]));
}

#[test]
fn a_fault_in_the_bridge_fails_the_call_in_flight_and_restarts_it_alone() {
    let (mut rt, b) = fb::phone(vec![notes()]);
    let me = rt.who(0, "/data/notes");
    assert!(rt.fs.create_as(&me, "/data/notes", true, true, 1) && rt.fs.write_as(&me, "/data/notes", 0, false, b"kept", 1).is_ok());
    assert!(fb::data::sync(&mut rt.fs), "on the volume");
    assert!(rt.fs.local_mut().replace("/tmp/scratch", b"the runtime's", 1));
    // A write not yet written back, and an fsync waiting for it.
    assert!(rt.fs.create_as(&me, "/data/notes.more", true, true, 2) && rt.fs.write_as(&me, "/data/notes.more", 0, false, b"lost", 2).is_ok());
    let fb::data::Sync::Later(id) = fb::data::fsync(&mut rt.fs, &me, Some("/data/notes.more"), 0, 2) else { panic!("the fsync waits for the passes") };
    // The bridge faults on the next request: that call fails with EIO, the
    // runtime sees the new start and reads /data into the new bridge.
    b.borrow_mut().fault_next = true;
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes", 0, 64), None, "the call in flight fails");
    assert_eq!(fb::data::restarts(), 1);
    assert_eq!(b.borrow().server.starts, 2);
    assert!(fb::data::kept(), "/data was read whole into the new bridge");
    // What fsync said was stored is there; the write that was not is gone,
    // and the fsync that waited for it is answered EIO, not left waiting.
    assert_eq!(rt.fs.read_at_as(&me, "/data/notes", 0, 64).as_deref(), Some(&b"kept"[..]));
    assert!(rt.fs.stat_as(&me, "/data/notes.more").is_none());
    assert_eq!(fb::data::answer(id, 0), Some(-5));
    // The runtime's own files were never the bridge's; new calls go on.
    assert_eq!(rt.fs.local().contents("/tmp/scratch"), Some(&b"the runtime's"[..]));
    assert!(rt.fs.create_as(&me, "/data/notes.after", true, true, 3));
    assert!(fb::data::sync(&mut rt.fs));
    assert_eq!(fb::data::restarts(), 1);
    // An emulator image's probe request (proto.rs PROBE_FAULT) is refused by
    // a build without the probe: it does not fault the bridge.
    assert_eq!(fb::data::probe_fault(), proto::EINVAL);
}

#[test]
fn the_bridge_relays_only_what_the_runtime_still_asks_of_storage() {
    // phone(): the volume key request at boot went through RELAY.
    let (_rt, b) = fb::phone(vec![notes()]);
    assert!(b.borrow().seen.contains(&proto::RELAY));
    use fb::data::writeback::{proto as vfs, Port};
    let mut port = fb::data::Storage(0);
    // The eMMC facts (zeros off the handset), relayed.
    assert_eq!(port.call(&vfs::Req { op: vfs::DISK_INFO, ..Default::default() }, b"", &[]).status, 0);
    // A request for /data's files, or one with a path or an app named, is
    // not relayed: those are reached through the bridge's own requests only.
    for (op, path) in [(vfs::LIST, &b""[..]), (vfs::READ, b"notes"), (vfs::PUT, b"notes"), (vfs::REMOVE, b".grants"), (vfs::SETPIN, b""), (vfs::DISK_INFO, b"x")] {
        assert_eq!(port.call(&vfs::Req { op, ..Default::default() }, path, &[]).status, proto::EINVAL, "op {op}");
    }
    // Sectors: never with the filesystem's bit, never another op.
    assert_eq!(fb::data::app_call(crate::protocol::EXECUTE, vfs::VFS | 1, 1).op, crate::protocol::OFFLINE);
    assert_eq!(fb::data::app_call(7, 0, 0).op, crate::protocol::OFFLINE);
    let refused = b.borrow().server.refused;
    assert!(refused >= 8, "{refused}");
}

/// A page-in's read of the app extent that neither side waits for
/// (SECTORS_SEND, SECTORS_TAKE: runtime/open/pagein.rs): the sectors a
/// waited-for read gets (this small test disk has no app extent: Storage
/// answers OFFLINE, and the read taken later failed), one request at a
/// time, never the slot.
#[test]
fn a_read_of_the_app_extent_is_sent_and_taken_later() {
    let (_rt, _b) = fb::phone(vec![notes()]);
    assert_eq!(fb::data::app_call(crate::protocol::GET, 8, 4).op, crate::protocol::OFFLINE);
    assert!(fb::data::app_send(8, 4));
    assert!(!fb::data::app_send(9, 1), "a second read before the first was taken");
    let mut got = Vec::new();
    assert_eq!(fb::data::app_take(&mut got), Some(false), "a failed read taken as read");
    assert_eq!(fb::data::app_take(&mut got), Some(false), "nothing asked");
    assert!(fb::data::app_send(9, 1), "the next read, once the last was taken");
    assert_eq!(fb::data::app_take(&mut got), Some(false));
    assert!(!fb::data::app_send(proto::SLOT | 8, 1), "the boot slot");
    assert!(!fb::data::app_send(8, 129), "more than a window");
}

#[test]
fn the_open_runtime_holds_no_storage_capability() {
    // On AArch64 /data is the bridge's: data is datalink.rs, which (with
    // volume.rs and update.rs, which it serves) names neither Runtime's
    // endpoint nor Storage's window; the supervisor maps that window into
    // the bridge instead of the Open Runtime whenever the bridge runs, gives
    // the bridge alone a Runtime endpoint for Storage's lane, and Runtime
    // refuses that lane to the Open Runtime while the bridge runs
    // (runtime/process.rs `the_file_bridge_asks_for_storage_only`).
    let runtime = include_str!("../../../runtime/open/mod.rs");
    assert!(runtime.contains("#[cfg_attr(target_arch = \"aarch64\", path = \"datalink.rs\")]\npub mod data;"));
    for (name, src) in [
        ("datalink.rs", include_str!("../../../runtime/open/datalink.rs")),
        ("volume.rs", include_str!("../../../runtime/open/volume.rs")),
        ("update.rs", include_str!("../../../runtime/open/update.rs")),
        ("vfs.rs", include_str!("../../../runtime/open/vfs.rs")),
    ] {
        assert!(!src.contains("SLOT_RUNTIME") && !src.contains("STORAGE_WINDOW") && !src.contains("0x0913"), "{name} reaches Storage itself");
    }
    let supervisor = include_str!("../../../system/supervisor/supervisor.c");
    assert!(supervisor.contains(
        "      if (files_run())\n        map_shared(frame, &procs[FILES].task, FILES_STORAGE_WINDOW + i * PAGE, seL4_AllRights);\n      else\n        map_shared(frame, t, 0x09130000 + i * PAGE, seL4_AllRights);"
    ));
    assert!(supervisor.contains("grant(&procs[FILES].task, FILES_SLOT_RUNTIME, procs[RUNTIME].ep, FILES_RUNTIME_BADGE, false);"));
    assert!(supervisor.contains("if (VM_AARCH64 && found[OPEN_RT] && !found[FILES])"));
    let broker = include_str!("../../../runtime/router.rs");
    assert!(broker.contains("if who == FILES_BRIDGE || (who == OPEN_APPS && self.inventory & (1 << FILES_COMPONENT) == 0) =>"));
    // Every path under /data is the bridge's (vfs.rs `bridged`), and the
    // AArch64 runtime's own file layer refuses to lend one out.
    let mut fs = fb::Files::new(&[]);
    assert!(fs.contents("/data/notes").is_none() && fs.writable("/data/notes", true, true, 0).is_none());
    assert!(fs.local_mut().replace("/tmp/t", b"t", 0) && fs.contents("/tmp/t").is_some());
}

#[test]
fn the_bridge_writes_an_update_itself() {
    // update.rs on AArch64: the inactive boot slot is reached only through
    // the bridge's UPDATE, which writes the staged piece it holds; the
    // runtime's SECTORS never names the slot.
    let (mut rt, _b) = fb::phone(vec![notes()]);
    for bit in [proto::SLOT, proto::HASH] {
        assert_eq!(fb::data::app_call(crate::protocol::GET, bit, 0).op, crate::protocol::OFFLINE);
    }
    let piece = "/data/agent.ota-staging";
    // Only an updater's staging file, and only one that is there.
    assert!(rt.fs.replace("/data/notes", b"x", 1));
    assert_eq!(fb::data::update(proto::UPDATE_WRITE, "/data/notes", &[0, 0]).err(), Some(proto::EINVAL));
    assert_eq!(fb::data::update(proto::UPDATE_WRITE, piece, &[0, 0]).err(), Some(proto::ENOENT));
    assert_eq!(fb::data::update(proto::UPDATE_WRITE, piece, &[proto::HASH, 0]).err(), Some(proto::EINVAL));
    // A piece of the wrong exact size stays staged; a good one is read,
    // removed and written by the bridge (2 sectors; the host disk has no slot).
    assert!(rt.fs.replace(piece, &[7u8; 700], 1));
    assert_eq!(fb::data::update(proto::UPDATE_WRITE, piece, &[0, 512]).err(), Some(proto::EINVAL));
    assert!(rt.fs.stat(piece).is_some());
    let (_, n) = fb::data::update(proto::UPDATE_WRITE, piece, &[0, 0]).expect("written");
    assert_eq!(n, 2);
    assert!(rt.fs.absent(piece));
    // The slot's facts and hash are asked of the bridge too.
    assert!(fb::data::update(proto::UPDATE_INFO, "", &[]).is_ok());
    assert!(fb::data::update(proto::UPDATE_HASH, "", &[0, 1]).is_ok());
    assert_eq!(fb::data::update(7, "", &[]).err(), Some(proto::EINVAL));
}

#[test]
fn replacements_publish_only_complete_bytes() {
    let (mut rt, b) = fb::phone(vec![notes(), weather()]);
    let path = "/data/notes.db";
    let me = rt.who(0, path);
    assert!(rt.fs.replace(path, b"old", 1));
    assert!(fb::data::sync(&mut rt.fs));
    let piece = |owner: &str, at: u32, bytes: &[u8]| {
        let paths = proto::Paths { owner, origin: 2, manifest: "", path, path2: "" };
        fb::ask(proto::REPLACE, 6, &[at, 2], &paths, bytes).op as i32
    };
    assert_eq!(piece("notes", 0, b"abc"), 0);
    assert_eq!(b.borrow().server.fs.contents(path), Some(&b"old"[..]));
    assert!(b.borrow().server.fs.changed.is_empty());
    assert_eq!(piece("weather", 3, b"def"), ENOENT);
    assert_eq!(piece("notes", 3, b"def"), proto::EINVAL);
    assert_eq!(piece("notes", 0, b"abc"), 0);
    assert_eq!(piece("notes", 2, b"def"), proto::EINVAL);
    assert_eq!(piece("notes", 0, b"abc"), 0);
    fb::restart(&b, &mut rt);
    assert_eq!(rt.fs.read_at_as(&me, path, 0, 6).as_deref(), Some(&b"old"[..]));
    let payload = vec![7; proto::DATA_MAX + 3];
    assert!(rt.fs.replace("/tmp/new", &payload, 3));
    let other = rt.who(1, path);
    assert_eq!(rt.fs.rename_as(&other, "/tmp/new", path), Err(ENOENT));
    assert_eq!(rt.fs.local().contents("/tmp/new"), Some(payload.as_slice()));
    assert_eq!(rt.fs.read_at_as(&me, path, 0, 6).as_deref(), Some(&b"old"[..]));
    rt.fs.rename_as(&me, "/tmp/new", path).unwrap();
    assert!(rt.fs.absent("/tmp/new"));
    fb::restart(&b, &mut rt);
    assert_eq!(rt.fs.read_at_as(&me, path, 0, payload.len()), Some(payload));
    assert!(rt.fs.replace(path, b"", 4));
    assert_eq!(rt.fs.stat_as(&me, path).unwrap().size, 0);
}

#[test]
fn empty_writes_validate_without_touching_contents_or_metadata() {
    let (mut rt, b) = fb::phone(vec![notes(), weather()]);
    let me = rt.who(0, "/data/notes");
    let other = rt.who(1, "/data/notes");
    for (path, size) in [("/tmp/local", 3), ("/data/notes", 3), ("/data/notes.db", 80000)] {
        assert!(rt.fs.replace(path, &vec![5; size], 1));
        assert!(fb::data::sync(&mut rt.fs));
        let before = rt.fs.stat_as(&me, path).unwrap();
        for append in [false, true] {
            let w = rt.fs.write_as(&me, path, u64::MAX, append, &[], 8).unwrap();
            assert_eq!((w.count, w.end), (0, u64::MAX));
        }
        let after = rt.fs.stat_as(&me, path).unwrap();
        assert_eq!((after.size, after.mtime), (before.size, before.mtime));
        assert_eq!(rt.fs.read_at_as(&me, path, 0, size), Some(vec![5; size]));
    }
    assert_eq!(rt.fs.write_as(&other, "/data/notes", 0, false, &[], 9), Err(ENOENT));
    let bridge = b.borrow();
    assert_eq!(bridge.server.fs.remote_size("/data/notes.db"), Some(80000));
    assert!(bridge.server.fs.changed.is_empty());
}

#[test]
fn quota_returns_the_accepted_count_and_append_position() {
    // Stop both within the first window and on the request after it.
    for extra_blocks in [13, 14] {
        check_quota(extra_blocks);
    }
}

fn check_quota(extra_blocks: usize) {
    use crate::storage::writeback::{proto::{le32, Req, HELLO, STATFS, QUOTA, EDQUOT}, Port};
    let (mut rt, b) = fb::phone(vec![notes(), weather()]);
    let path = "/data/notes.db";
    let me = rt.who(0, path);
    let other = rt.who(1, path);
    let original = 20 * 4096;
    assert!(rt.fs.replace(path, &vec![3; original], 1));
    assert!(fb::data::sync(&mut rt.fs));
    // Include any pointer blocks Storage charges to the owner.
    let mut port = crate::storage::Port;
    let epoch = port.call(&Req { op: HELLO, ..Req::default() }, b"", &[]).epoch;
    let stat = Req { op: STATFS, epoch, ..Req::default() };
    assert_eq!(port.call(&stat, b"notes.db", &[]).status, 0);
    let blocks = le32(port.data(), 16) as usize + extra_blocks;
    let quota = Req { op: QUOTA, epoch, offset: blocks as u64, mode: 8, ..Req::default() };
    assert_eq!(port.call(&quota, b"notes.db", &[]).status, 0);
    assert_eq!(rt.fs.write_as(&other, path, 0, true, b"x", 2), Err(ENOENT));
    let w = rt.fs.write_as(&me, path, 7, true, &vec![9; proto::DATA_MAX + 1], 2).unwrap();
    let accepted = extra_blocks * 4096;
    let end = (original + accepted) as u64;
    assert_eq!((w.count, w.end), (accepted, end));
    assert_eq!(rt.fs.write_as(&me, path, w.end, false, b"x", 3), Err(EDQUOT));
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(end));
    assert!(b.borrow().server.fs.changed.is_empty());
    fb::restart(&b, &mut rt);
    assert_eq!(rt.fs.stat_as(&me, path).unwrap().size, end);
    assert_eq!(rt.fs.read_at_as(&me, path, original as u64 - 1, 2), Some(vec![3, 9]));
    assert_eq!(rt.fs.read_at_as(&me, path, end - 1, 2), Some(vec![9]));
    rt.fs.resize_as(&me, path, 11, 4).unwrap();
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(11));
    fb::restart(&b, &mut rt);
    assert_eq!(rt.fs.read_at_as(&me, path, 0, 20), Some(vec![3; 11]));
}

#[test]
fn large_files_are_evicted_after_commit_and_streamed_from_storage() {
    let (mut rt, b) = fb::phone(vec![notes()]);
    let me = rt.who(0, "/data/notes");
    let path = "/data/notes.big";
    let payload: Vec<u8> = (0..80_000usize).map(|i| ((i * 31 + 7) & 0xff) as u8).collect();
    assert!(rt.fs.create_as(&me, path, true, true, 1));
    let mut off = 0u64;
    for chunk in payload.chunks(32 * 1024) {
        let end = rt.fs.write_as(&me, path, off, false, chunk, 1).expect("write").end;
        off = end;
    }
    assert_eq!(off, payload.len() as u64);
    assert!(fb::data::sync(&mut rt.fs));
    // After commit, the >64 KiB file is evicted from the bridge's RAM heap.
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(payload.len() as u64));
    assert_eq!(b.borrow().server.fs.stat(path).map(|s| s.size), Some(payload.len() as u64));
    // Streaming read_at returns all 150 KiB byte-for-byte directly from Storage.
    let mut back = Vec::new();
    while back.len() < payload.len() {
        let part = rt.fs.read_at_as(&me, path, back.len() as u64, 40_000).expect("stream read");
        assert!(!part.is_empty());
        back.extend_from_slice(&part);
    }
    assert_eq!(back, payload);
    // Still non-resident in RAM after streaming read.
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(payload.len() as u64));
    // After a bridge restart (metadata-only boot), it stays non-resident and readable!
    fb::restart(&b, &mut rt);
    let me = rt.who(0, "/data/notes");
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(payload.len() as u64));
    assert_eq!(rt.fs.read_at_as(&me, path, 70_000, 32).as_deref(), Some(&payload[70_000..70_032]));
    // Storage writes in place. No copy is needed even before sync.
    assert_eq!(rt.fs.write_as(&me, path, 70_000, false, b"VIOLETOS", 2).map(|w| w.end), Ok(70_008));
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(payload.len() as u64));
    assert!(fb::data::sync(&mut rt.fs));
    assert_eq!(rt.fs.read_at_as(&me, path, 70_000, 8).as_deref(), Some(&b"VIOLETOS"[..]));
}

/// Ladybird's profile database on the Moto G Play: SQLite opens its file
/// O_RDWR (no O_TRUNC) at every start. The file, over 64 KiB, had been
/// evicted from the bridge's memory after a commit. That open used to mark
/// the file changed with its empty in-memory buffer, so the write-back
/// replaced it on the volume with nothing, while the bridge still gave its
/// old size: reads past 0 came back short (SQLite's 522) and a rename found
/// no bytes to bring in (EIO).
#[test]
fn opening_a_large_stored_file_keeps_its_bytes() {
    let (mut rt, b) = fb::phone(vec![notes()]);
    let me = rt.who(0, "/data/notes");
    let path = "/data/notes.db";
    let payload: Vec<u8> = (0..80_000usize).map(|i| ((i * 13 + 5) & 0xff) as u8).collect();
    assert!(rt.fs.create_as(&me, path, true, true, 1));
    let mut off = 0u64;
    for chunk in payload.chunks(32 * 1024) {
        off = rt.fs.write_as(&me, path, off, false, chunk, 1).expect("write").end;
    }
    assert!(fb::data::sync(&mut rt.fs));
    assert_eq!(b.borrow().server.fs.remote_size(path), Some(payload.len() as u64));
    for round in 0..2 {
        // open(O_RDWR | O_CREAT), then the write-back's passes and a sync.
        assert!(rt.fs.create_as(&me, path, true, false, 2));
        for _ in 0..8 {
            fb::data::flush(&mut rt.fs);
        }
        assert!(fb::data::sync(&mut rt.fs));
        let mut back = Vec::new();
        while back.len() < payload.len() {
            let part = rt.fs.read_at_as(&me, path, back.len() as u64, 40_000).expect("read");
            assert!(!part.is_empty(), "round {round}: short read at {}", back.len());
            back.extend_from_slice(&part);
        }
        assert_eq!(back, payload, "round {round}");
        // SQLite's recovery renames a database it cannot read.
        let broken = "/data/notes.db.broken";
        assert_eq!(rt.fs.rename_as(&me, path, broken), Ok(()), "round {round}");
        assert_eq!(rt.fs.rename_as(&me, broken, path), Ok(()), "round {round}");
        assert!(fb::data::sync(&mut rt.fs));
        fb::restart(&b, &mut rt);
    }
}

#[test]
fn open_files_follow_a_rename_of_their_file_or_its_directory() {
    use crate::open::fs::Fs;
    assert_eq!(Fs::renamed_path("/data/a.tmp", "/data/a.tmp", "/data/a").as_deref(), Some("/data/a"));
    assert_eq!(Fs::renamed_path("/data/d/x/y", "/data/d", "/data/e").as_deref(), Some("/data/e/x/y"));
    assert_eq!(Fs::renamed_path("/data/dd/x", "/data/d", "/data/e"), None, "a sibling with a longer name");
    assert_eq!(Fs::renamed_path("/data/b", "/data/a", "/data/b"), None, "the old file at the new name is not this one");
}

#[test]
fn twin_storage_boundary_tracks_home_layout_and_settings() {
    let (mut rt, _b) = fb::phone(vec![Some(fb::App {
        owner: String::from("home"),
        origin: 1,
        manifest: String::from("read /data\nwrite /data\n"),
    })]);
    let home = rt.who(0, "/data/home.layout");
    let _ = rt.fs.take_twin_dirty();
    let _ = rt.fs.take_settings_dirty();

    // Staging write to /data/home.layout.tmp must NOT mark twin dirty.
    assert!(rt.fs.create_as(&home, "/data/home.layout.tmp", true, true, 1));
    assert!(rt.fs.write_as(&home, "/data/home.layout.tmp", 0, false, b"{\"order\":[\"store\"]}", 1).is_ok());
    assert!(!rt.fs.take_twin_dirty(), "temp staging write must not bump generation");

    // Atomic rename to /data/home.layout (how Home saves tile edits/removals) MUST mark twin dirty.
    assert_eq!(rt.fs.rename_as(&home, "/data/home.layout.tmp", "/data/home.layout"), Ok(()));
    assert!(rt.fs.take_twin_dirty(), "rename onto /data/home.layout must mark twin dirty");
    assert!(!rt.fs.take_twin_dirty(), "take_twin_dirty must clear the flag");

    // Deleting /data/home.layout MUST also mark twin dirty.
    assert_eq!(rt.fs.unlink_as(&home, "/data/home.layout", false), Ok(()));
    assert!(rt.fs.take_twin_dirty(), "unlink of /data/home.layout must mark twin dirty");

    // Replacing /data/.settings marks settings_dirty (not twin_dirty directly).
    assert!(rt.fs.replace("/data/.settings", b"fp.theme=dark\n", 2));
    assert!(!rt.fs.take_twin_dirty());
    assert!(rt.fs.take_settings_dirty());

    // Writing /data/.twin-gen itself must NEVER mark dirty (prevents recursion).
    assert!(rt.fs.replace("/data/.twin-gen", b"42\n", 3));
    assert!(!rt.fs.take_twin_dirty());
    assert!(!rt.fs.take_settings_dirty());
}
