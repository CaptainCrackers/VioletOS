//! Private files and a durable checkpoint per application. Sectors 0 and 1 retain the
//! original stopwatch journal layout. Launcher uses sectors 2–3 and Wi-Fi Setup uses 4–5.
#[path = "files.rs"]
mod files;
// /data: VioletFS on the data volume, served by path (vfs.rs).
#[path = "legacy.rs"]
mod legacy;
#[path = "vfs.rs"]
mod vfs;
#[path = "vfsproto.rs"]
mod vfsproto;
#[path = "violetfs/mod.rs"]
mod violetfs;
// Encryption at rest: the volume and the installed apps (docs/encryption-at-rest.md).
#[path = "crypt/mod.rs"]
mod crypt;
#[path = "volume.rs"]
mod volume;
use crate::protocol::*;
use crate::{
    block::Disk,
    journal::{recover, Record},
};
#[cfg(package_catalog)]
mod catalog {
    use crate::block::PackageDisk as Disk;
    mod volume { include!(env!("VIOLET_CATALOG_VOLUME_RS")); }
    pub fn commit(length: u32, bank: u32) -> u32 {
        unsafe { volume::commit_bank(0x0d100000 as *const u8, length as usize, bank) }
    }
}
extern "C" {
    fn storage_reply(ok: bool, value: u32);
    fn clock_init();
}

// Full-system updates into the inactive boot slot (slotwrite.rs). Built for
// QEMU (no package_catalog), Fogona (`fogona_slot_health`: real A<->B
// inactive-slot GPT ping-pong across LUN 3 `boot_a` and LUN 5 `boot_b`), and,
// only with `--cfg slot_ota`, for Ellis (targets/moto-g-pure/emmc.rs).
#[cfg(any(slot_ota, not(package_catalog)))]
#[path = "slotwrite.rs"]
mod slotwrite;
#[cfg(all(fogona_slot_health, any(slot_ota, not(package_catalog))))]
mod ota {
    use super::slotwrite::{Approvals, Error, FogonaAbUpdater, FogonaSlotMedium, Sector, HASH_STEP};
    use super::{APP_WINDOW, APP_WINDOW_SECTORS};
    use crate::block::Disk;
    use crate::protocol::*;
    /// In APPSTORE's `value`: the inactive OTA boot slot instead of the app extent.
    pub const SLOT: u32 = 1 << 31;
    /// With SLOT on EXECUTE: hash `arg` sectors (at most HASH_STEP) from `value`.
    pub const HASH: u32 = 1 << 30;
    /// The supervisor's requests (badge 0). `OTAK` is handled by `mark_or_hold`.
    pub const INFO: u32 = 0x4f54_4149; // "OTAI"
    pub const MANIFEST: u32 = 0x4f54_414d; // "OTAM"
    pub const DIGEST: u32 = 0x4f54_4144; // "OTAD"
    pub const SWITCH: u32 = 0x4f54_4153; // "OTAS"
    pub const APPROVED: u32 = 0x4f54_4150; // "OTAP"
    pub const BACK: u32 = 0x4f54_4142; // "OTAB"
    pub struct Raw<'a>(pub &'a mut Disk);
    impl FogonaSlotMedium for Raw<'_> {
        fn running_proven(&mut self) -> Result<bool, ()> { self.0.ab_running_proven() }
        fn target_proven(&mut self) -> Result<bool, ()> { self.0.ab_target_proven() }
        fn guard_target_unbootable(&mut self) -> Result<(), ()> { self.0.ab_guard_target_unbootable() }
        fn switch_to_target(&mut self, as_try: bool) -> Result<(), ()> { self.0.ab_switch_to_target(as_try) }
        fn running_try(&mut self) -> Result<bool, ()> { self.0.ab_running_try() }
        fn keep_running(&mut self) -> Result<(), ()> { self.0.ab_keep_running() }
        fn write_target_run(&mut self, first: u32, buf: &[u8]) -> Result<(), ()> { self.0.ab_write_target_run(first, buf) }
        fn read_target_run(&mut self, first: u32, buf: &mut [u8]) -> Result<(), ()> { self.0.ab_read_target_run(first, buf) }
        fn flush_target(&mut self) -> Result<(), ()> { self.0.ab_flush_target() }
        fn validate_head(&self, s0: &Sector, s8: &Sector) -> Result<(), ()> { self.0.ab_validate_head(s0, s8) }
    }
    pub fn open(d: Option<&mut Disk>) -> FogonaAbUpdater {
        FogonaAbUpdater::new(d.and_then(|disk| disk.open_ab_ota()))
    }
    fn answer(r: Result<u32, Error>) -> Message {
        match r {
            Ok(v) => Message::result(v),
            Err(Error::Bounds | Error::Order | Error::Trial | Error::Approval | Error::NoPrevious | Error::NothingToKeep) => Message::error(DENIED),
            Err(Error::Digest | Error::Metadata(_) | Error::NoTry) => Message::error(INVALID),
            Err(Error::Unavailable | Error::Io) => Message::error(OFFLINE),
        }
    }
    /// The Open Runtime / File Bridge requests (badge 3), through the 64 KiB app window.
    pub fn serve(d: &mut Disk, u: &mut FogonaAbUpdater, write: bool, value: u32, count: u32) -> Message {
        let mut m = Raw(d);
        if !write && value == 0 && count == 0 {
            return Message::result(u.info(&mut m));
        }
        if write && value & HASH != 0 {
            if count == 0 || count > HASH_STEP {
                return Message::error(DENIED);
            }
            return answer(u.hash(&mut m, value & !HASH, count));
        }
        if write && count == 0 {
            return answer(m.flush_target().map(|_| 0).map_err(|_| Error::Io));
        }
        if count == 0 || count as usize > APP_WINDOW_SECTORS {
            return Message::error(DENIED);
        }
        // 16 KiB (32 sectors = 4 UFS blocks) batches fit comfortably on Storage's
        // 128 KiB stack, keep sector 0 + sector 8 together for v4 head validation,
        // and use multi-block UFS DMA runs on the inactive target LUN.
        let mut buf = [0u8; 32 * 512];
        let mut done = 0u32;
        while done < count {
            let n = (count - done).min(32);
            let bytes = n as usize * 512;
            let window = unsafe { APP_WINDOW.add(done as usize * 512) };
            let r = if write {
                unsafe { core::ptr::copy_nonoverlapping(window, buf.as_mut_ptr(), bytes) };
                u.write_bytes(&mut m, value + done, &buf[..bytes])
            } else {
                u.read_bytes(&mut m, value + done, &mut buf[..bytes]).map(|_| {
                    unsafe { core::ptr::copy_nonoverlapping(buf.as_ptr(), window, bytes) };
                })
            };
            if let Err(e) = r {
                return answer(Err(e));
            }
            done += n;
        }
        Message::result(count)
    }
    /// Display's requests about the person's approvals (protocol.rs STORAGE_OWNER_OS).
    pub fn display(d: &mut Disk, u: &mut FogonaAbUpdater, m: &Message) -> Message {
        let mut raw = Raw(d);
        match m.op - STORAGE_OWNER_OS {
            0 => {
                let at = m.value as usize;
                match Approvals::<Raw>::staged(u).owner().and_then(|b| b.get(at..at.checked_add(40)?)) {
                    Some(b) => {
                        let mut r = Message::result(0);
                        r.data.copy_from_slice(&b[..32]);
                        r.tail.copy_from_slice(&b[32..]);
                        r
                    }
                    None => Message::error(DENIED),
                }
            }
            1 => answer(Approvals::<Raw>::approve(u, &m.data, m.value & 1 != 0).map(|_| 0)),
            2 => answer(u.can_go_back(&mut raw).map(u32::from)),
            3 => answer(u.approve_back(&mut raw).map(|_| 0)),
            4 => answer(u.can_keep(&mut raw).map(u32::from)),
            _ => answer(u.keep(&mut raw).map(|_| 0)),
        }
    }
    /// The supervisor's requests (badge 0): info, manifest, read-back digest, switch, approval, going back.
    pub fn supervisor(d: &mut Disk, u: &mut FogonaAbUpdater, m: &Message) -> Option<Message> {
        let mut raw = Raw(d);
        let mut r = match m.op {
            INFO => Message::result(u.capacity()),
            MANIFEST => match u.manifest(&mut raw) {
                Ok(s) if m.value as usize <= 512 - 40 => {
                    let at = m.value as usize;
                    let mut r = Message::result(0);
                    r.data.copy_from_slice(&s[at..at + 32]);
                    r.tail.copy_from_slice(&s[at + 32..at + 40]);
                    r
                }
                Ok(_) => Message::error(DENIED),
                Err(e) => answer(Err(e)),
            },
            DIGEST => match u.digest(m.value) {
                Ok(digest) => {
                    let mut r = Message::result(m.value);
                    r.data = digest;
                    r
                }
                Err(e) => answer(Err(e)),
            },
            SWITCH => answer(u.switch(&mut raw, m.value, &m.data).map(|_| 0)),
            // What the person approved on Display, for the supervisor to
            // compare with the manifest it read; and the switch back.
            APPROVED => match Approvals::<Raw>::staged(u).approved() {
                Some(digest) => {
                    let mut r = Message::result(0);
                    r.data = digest;
                    r
                }
                None => answer(Err(Error::Approval)),
            },
            BACK => answer(u.go_back(&mut raw).map(|_| 0)),
            _ => return None,
        };
        if r.op == OK {
            r.arg = u.running().unwrap_or(0) as u32;
        }
        Some(r)
    }
}
#[cfg(all(not(fogona_slot_health), any(slot_ota, not(package_catalog))))]
mod ota {
    use super::slotwrite::{Approvals, Error, Geometry, Medium, Sector, Updater, HASH_STEP};
    use super::{APP_WINDOW, APP_WINDOW_SECTORS};
    use crate::block::Disk;
    use crate::protocol::*;
    /// In APPSTORE's `value`: the inactive boot slot instead of the app extent.
    pub const SLOT: u32 = 1 << 31;
    /// With SLOT on EXECUTE: hash `arg` sectors (at most HASH_STEP) from `value`.
    pub const HASH: u32 = 1 << 30;
    /// The supervisor's requests (badge 0).
    pub const INFO: u32 = 0x4f54_4149; // "OTAI"
    pub const MANIFEST: u32 = 0x4f54_414d; // "OTAM"
    pub const DIGEST: u32 = 0x4f54_4144; // "OTAD"
    pub const SWITCH: u32 = 0x4f54_4153; // "OTAS"
    pub const APPROVED: u32 = 0x4f54_4150; // "OTAP"
    pub const BACK: u32 = 0x4f54_4142; // "OTAB"
    pub const MARK: u32 = 0x4f54_414b; // "OTAK"
    pub struct Raw<'a>(pub &'a mut Disk);
    impl Medium for Raw<'_> {
        fn read(&mut self, lba: u32) -> Result<Sector, ()> {
            self.0.slot_read(lba)
        }
        fn write(&mut self, lba: u32, s: &mut Sector) -> Result<(), ()> {
            self.0.slot_write(lba, s)
        }
        fn flush(&mut self) -> Result<(), ()> {
            self.0.flush()
        }
    }
    pub fn open(d: Option<&mut Disk>) -> Updater {
        let Some(d) = d else { return Updater::new(None, None) };
        let geo = d.slot_geometry().map(|(control, first, sectors)| Geometry { control, first, sectors });
        // QEMU: tools/ota_boot.py records the slot it started in slot_suffix.
        // The handset's bootloader passes it on the command line, which the
        // loader does not read yet: no running slot, so nothing is allowed.
        #[cfg(not(package_catalog))]
        return Updater::from_control(geo, &mut Raw(d));
        #[cfg(package_catalog)]
        return Updater::new(geo, None);
    }
    fn answer(r: Result<u32, Error>) -> Message {
        match r {
            Ok(v) => Message::result(v),
            Err(Error::Bounds | Error::Order | Error::Trial | Error::Approval | Error::NoPrevious | Error::NothingToKeep) => Message::error(DENIED),
            Err(Error::Digest | Error::Metadata(_) | Error::NoTry) => Message::error(INVALID),
            Err(Error::Unavailable | Error::Io) => Message::error(OFFLINE),
        }
    }
    /// The Open Runtime's requests (badge 3), through the app window.
    pub fn serve(d: &mut Disk, u: &mut Updater, write: bool, value: u32, count: u32) -> Message {
        let mut m = Raw(d);
        if !write && value == 0 && count == 0 {
            return Message::result(u.info(&mut m));
        }
        if write && value & HASH != 0 {
            if count == 0 || count > HASH_STEP {
                return Message::error(DENIED);
            }
            return answer(u.hash(&mut m, value & !HASH, count));
        }
        if write && count == 0 {
            return answer(m.flush().map(|_| 0).map_err(|_| Error::Io));
        }
        if count == 0 || count as usize > APP_WINDOW_SECTORS {
            return Message::error(DENIED);
        }
        let mut sectors = [[0u8; 512]; 8];
        let mut done = 0;
        while done < count {
            let n = (count - done).min(8);
            let window = unsafe { APP_WINDOW.add(done as usize * 512) };
            let batch = &mut sectors[..n as usize];
            let r = if write {
                for (k, s) in batch.iter_mut().enumerate() {
                    unsafe { core::ptr::copy_nonoverlapping(window.add(k * 512), s.as_mut_ptr(), 512) };
                }
                u.write(&mut m, value + done, batch)
            } else {
                u.read(&mut m, value + done, batch).map(|_| {
                    for (k, s) in batch.iter().enumerate() {
                        unsafe { core::ptr::copy_nonoverlapping(s.as_ptr(), window.add(k * 512), 512) };
                    }
                })
            };
            if let Err(e) = r {
                return answer(Err(e));
            }
            done += n;
        }
        Message::result(count)
    }
    /// Display's requests about the person's approvals (protocol.rs STORAGE_OWNER_OS).
    pub fn display(d: &mut Disk, u: &mut Updater, m: &Message) -> Message {
        let mut raw = Raw(d);
        match m.op - STORAGE_OWNER_OS {
            0 => {
                let at = m.value as usize;
                match Approvals::<Raw>::staged(u).owner().and_then(|b| b.get(at..at.checked_add(40)?)) {
                    Some(b) => {
                        let mut r = Message::result(0);
                        r.data.copy_from_slice(&b[..32]);
                        r.tail.copy_from_slice(&b[32..]);
                        r
                    }
                    None => Message::error(DENIED),
                }
            }
            1 => answer(Approvals::<Raw>::approve(u, &m.data, m.value & 1 != 0).map(|_| 0)),
            2 => answer(u.can_go_back(&mut raw).map(u32::from)),
            3 => answer(u.approve_back(&mut raw).map(|_| 0)),
            4 => answer(u.can_keep(&mut raw).map(u32::from)),
            _ => answer(u.keep(&mut raw).map(|_| 0)),
        }
    }
    /// The supervisor's requests (badge 0): read the manifest, the read-back
    /// digest, switch, mark the running slot, what was approved and go back.
    pub fn supervisor(d: &mut Disk, u: &mut Updater, m: &Message) -> Option<Message> {
        let mut raw = Raw(d);
        let mut r = match m.op {
            INFO => Message::result(u.capacity()),
            MANIFEST => match u.manifest(&mut raw) {
                Ok(s) if m.value as usize <= 512 - 40 => {
                    let at = m.value as usize;
                    let mut r = Message::result(0);
                    r.data.copy_from_slice(&s[at..at + 32]);
                    r.tail.copy_from_slice(&s[at + 32..at + 40]);
                    r
                }
                Ok(_) => Message::error(DENIED),
                Err(e) => answer(Err(e)),
            },
            DIGEST => match u.digest(m.value) {
                Ok(digest) => {
                    let mut r = Message::result(m.value);
                    r.data = digest;
                    r
                }
                Err(e) => answer(Err(e)),
            },
            SWITCH => answer(u.switch(&mut raw, m.value, &m.data).map(|_| 0)),
            // What the person approved on Display, for the supervisor to
            // compare with the manifest it read; and the switch back.
            APPROVED => match Approvals::<Raw>::staged(u).approved() {
                Some(digest) => {
                    let mut r = Message::result(0);
                    r.data = digest;
                    r
                }
                None => answer(Err(Error::Approval)),
            },
            BACK => answer(u.go_back(&mut raw).map(|_| 0)),
            MARK => answer(u.mark_successful(&mut raw).map(u32::from)),
            _ => return None,
        };
        if r.op == OK {
            r.arg = u.running().unwrap_or(0) as u32;
        }
        Some(r)
    }
}

/// The supervisor's request to mark the running slot (ota.rs MARK's number, "OTAK").
#[cfg(slot_mark)]
const MARK_SLOT: u32 = 0x4f54_414b;

/// The 64 KiB window shared with the Open Runtime for the app extent.
const APP_WINDOW: *mut u8 = 0x0d30_0000 as *mut u8;
/// The page shared with Display for the passcode's requests (supervisor.c).
const KEY_WINDOW: *mut u8 = 0x0d32_0000 as *mut u8;
/// The 64 KiB window shared with Fingerprint alone for `.fp.db` & W-LUN 0xC4 RPMB courier (supervisor.c).
const FP_WINDOW: *mut u8 = 0x0d35_0000 as *mut u8;
const FINGERPRINT_COMPONENT: u32 = 30;
#[cfg(fogona_fp_rpmb)]
const FP_RPMB_OP: u32 = 0x5250_4d42; // "RPMB"
const APP_WINDOW_SECTORS: usize = 128;
/// The page Storage shares with the supervisor alone (supervisor.c
/// STORAGE_READY; the supervisor maps it read-only): SERVING in its first
/// word once Storage takes requests. Until then the supervisor's loop
/// calls nothing here (supervisor.c storage_call): on the handset's first
/// boot after userdata is claimed, the move of the installed apps and the
/// volume's making take minutes before the first request is read, and a
/// supervisor waiting in that call stops its heartbeat, and with it the
/// watchdog's kicks (platform/sel4/include/watchdog_gate.h).
const READY_PAGE: *mut u32 = 0x0d34_0000 as *mut u32;
/// "SERV" (supervisor.c STORAGE_SERVING).
const SERVING: u32 = 0x5652_4553;
/// Word 7, "TRIA": the running slot is on trial
/// (targets/moto-g-play-2024/trial_watchdog.h).
#[cfg(fogona_slot_health)]
const ON_TRIAL: u32 = 0x4149_5254;

/// AArch64: the page Storage shares with the Bluetooth service alone
/// (supervisor.c STORAGE_BT_KEY; the service maps it read-only), for that
/// service's sealing key: HMAC(device root key, mount.rs BLUETOOTH_SEAL),
/// written once the volume is open. The Open Runtime, which carries the
/// sealed bond store to /data, never sees it.
#[cfg(all(target_arch = "aarch64", target_os = "none"))]
fn publish_bluetooth_key() {
    static mut DONE: bool = false;
    if unsafe { DONE } {
        return;
    }
    if let Some(mut key) = data().derived(mount::BLUETOOTH_SEAL) {
        for (i, b) in key.iter().enumerate() {
            unsafe { ((0x0d33_0000 + i) as *mut u8).write_volatile(*b) };
        }
        crypt::wipe(&mut key);
        unsafe { DONE = true };
    }
}

#[path = "../../system/sentinel/key_page.rs"]
mod sentinel_key_page;

/// Publish before replying to either caller that can unlock the volume,
/// so the first authenticated load after unlock cannot race the publication.
fn publish_sentinel_key() {
    let page = 0x0d37_0000 as *mut u8;
    if unsafe { sentinel_key_page::ready(page) } {
        return;
    }
    if let Some(mut key) = data().derived(mount::SENTINEL_SEAL) {
        unsafe { sentinel_key_page::publish(page, &key) };
        crypt::wipe(&mut key);
    }
}

/// /data: the filesystem server (vfs.rs) on the volume mount.rs places.
/// The server is a static that outlives every borrow of the disk, so the
/// disk is lent to it for the length of one call.
#[path = "mount.rs"]
mod mount;
static mut MOUNT: mount::Mount = mount::Mount::new();
fn data() -> &'static mut mount::Mount {
    unsafe { &mut *core::ptr::addr_of_mut!(MOUNT) }
}

/// Read or write `count` sectors of the installed apps' extent at `first`
/// through the shared window, under the volume key (mount.rs `apps`). A
/// count of 0 asks the size (read) or flushes (write).
fn apps(d: &mut Disk, write: bool, first: usize, count: usize) -> Message {
    let window = unsafe { core::slice::from_raw_parts_mut(APP_WINDOW, APP_WINDOW_SECTORS * 512) };
    match data().apps(d, write, first, count, window) {
        Ok(n) => Message::result(n),
        Err(mount::AppsError::Denied) => Message::error(DENIED),
        Err(mount::AppsError::Offline) => Message::error(OFFLINE),
    }
}

/// Seconds since boot, from the generic timer (the passcode's back-off).
fn seconds() -> u64 {
    let (count, freq): (u64, u64);
    #[cfg(target_arch = "aarch64")]
    unsafe {
        core::arch::asm!("isb; mrs {0}, cntvct_el0", out(reg) count);
        core::arch::asm!("mrs {0}, cntfrq_el0", out(reg) freq);
    }
    #[cfg(target_arch = "arm")]
    unsafe {
        let (lo, hi, f): (u32, u32, u32);
        core::arch::asm!("isb; mrrc p15, 1, {0}, {1}, c14", out(reg) lo, out(reg) hi);
        core::arch::asm!("mrc p15, 0, {0}, c14, c0, 0", out(reg) f);
        count = (hi as u64) << 32 | lo as u64;
        freq = f as u64;
    }
    count / freq.max(1)
}

/// The device root key. QEMU: the provisioning blob's page (tools/root_key.py,
/// tools/run.py), mapped read-only into Storage alone. The handset: kept on
/// the eMMC itself (mount.rs `disk_root`), which no hardware binds.
fn root() -> mount::Root {
    #[cfg(disk_root_key)]
    return mount::Root::OnDisk;
    #[cfg(not(disk_root_key))]
    match unsafe { crypt::provision::from_page(crypt::provision::QEMU_PAGE) } {
        #[cfg(preserve_plain_volume)]
        Some(k) => mount::Root::OnDiskOrLegacy(k),
        #[cfg(not(preserve_plain_volume))]
        Some(k) => mount::Root::Given(k),
        None => mount::Root::Missing,
    }
}

#[no_mangle]
pub extern "C" fn storage_task() {
    unsafe { clock_init() };
    let opened = Disk::open_checked();
    let mut diagnostic = opened.as_ref().err().copied().unwrap_or(b"");
    let mut disk = opened.ok();
    // XTS on the AES instructions once the CPU is known to have them.
    #[cfg(disk_reports_aes)]
    crypt::use_aes_instructions(disk.as_ref().is_some_and(|d| d.cpu_has_aes()));
    // Before anything that can take long or fail: the supervisor limits the
    // time a trial has to become healthy. The loader says so as well, unless
    // the image has no modem firmware to read from UFS.
    #[cfg(fogona_slot_health)]
    if disk.as_mut().is_some_and(|d| d.on_trial()) {
        unsafe { READY_PAGE.add(7).write_volatile(ON_TRIAL) };
    }
    // The installed apps move to Android's userdata partition once VioletOS has claimed it.
    // Only a failed move is reported (the Open Runtime logs the room the apps have).
    if let Some(device) = disk.as_mut() {
        let adopted = device.adopt_userdata();
        if adopted.starts_with(b"APPS MOVE") || adopted == b"USERDATA READ" {
            diagnostic = adopted;
        }
    }
    // /data's volume. A disk that is there always answers for it: a volume
    // that does not open (or has no room, or is not where it was made)
    // answers ENODEV and is reported, never OFFLINE ("nothing kept").
    // A disk lost after this (a failed read below or a timed-out commit)
    // does not turn into "no disk, nothing kept" for /data (see below).
    let had_disk = disk.is_some();
    if let Some(device) = disk.as_mut() {
        data().set_root(root());
        let wrong = data().open(device);
        if !wrong.is_empty() && diagnostic.is_empty() {
            diagnostic = wrong;
        }
    }
    let mut stages = [files::Stage::new(); 8];
    let mut records = [None; 7];
    if let Some(device) = disk.as_mut() {
        #[cfg(boot_trace)]
        let _ = device.boot_record(6);
        for (index, record) in records.iter_mut().enumerate() {
            if index * 2 + 1 >= device.sectors {
                break;
            }
            let pair = device
                .read(index * 2)
                .and_then(|a| device.read(index * 2 + 1).map(|b| (a, b)));
            match pair {
                Ok((a, b)) => *record = recover(&a, &b).ok(),
                Err(()) => {
                    disk = None;
                    break;
                }
            }
        }
    }
    #[cfg(any(slot_ota, not(package_catalog)))]
    let mut updater = ota::open(disk.as_mut());
    // Everything before the first request is done: the supervisor may call.
    unsafe { READY_PAGE.write_volatile(SERVING) };
    loop {
        // Before each request: the volume may have opened in the last one.
        #[cfg(all(target_arch = "aarch64", target_os = "none"))]
        publish_bluetooth_key();
        publish_sentinel_key();
        // What the disk's runs moved (DISK_INFO's rate), for the
        // supervisor's status (the Moto G Play's USB status).
        if let Some(d) = disk.as_ref() {
            let r = d.rate();
            for k in 0..4 {
                let w = u32::from_le_bytes([r[4 * k], r[4 * k + 1], r[4 * k + 2], r[4 * k + 3]]);
                unsafe { READY_PAGE.add(1 + k).write_volatile(w) };
            }
            // And DISK_INFO's first 8 bytes (on the Moto G Play: the UFS
            // link and one read's cost, targets/moto-g-play-2024/ufs.rs `link`).
            #[cfg(fogona_board)]
            {
                let c = d.card_info();
                for k in 0..2 {
                    let w = u32::from_le_bytes([c[4 * k], c[4 * k + 1], c[4 * k + 2], c[4 * k + 3]]);
                    unsafe { READY_PAGE.add(5 + k).write_volatile(w) };
                }
            }
        }
        let (badge, m) = Message::receive(2);
        // Fogona uses the Motorola GPT attributes for this request. 0: marked
        // before, 1: marked now, 2: a try, held and not marked.
        #[cfg(fogona_slot_health)]
        if badge == 0 && m.op == 0x4f54_414b {
            use crate::block::slot_health::Marked;
            let result = disk.as_mut().and_then(|d| d.mark_or_hold().ok());
            match result {
                None => Message::error(INVALID),
                Some(Marked::Already) => Message::result(0),
                Some(Marked::Now) => Message::result(1),
                Some(Marked::Held) => {
                    #[cfg(any(slot_ota, not(package_catalog)))]
                    updater.hold();
                    Message::result(2)
                }
            }
            .reply();
            continue;
        }
        #[cfg(any(slot_ota, not(package_catalog)))]
        if badge == 0 {
            if let Some(r) = disk.as_mut().and_then(|d| ota::supervisor(d, &mut updater, &m)) {
                r.reply();
                continue;
            }
        }
        #[cfg(any(slot_ota, not(package_catalog)))]
        if (STORAGE_APPS..STORAGE_APPS + 2).contains(&m.op) && m.value & ota::SLOT != 0 {
            let response = if badge != 3 {
                Message::error(DENIED)
            } else if let Some(d) = disk.as_mut() {
                ota::serve(d, &mut updater, m.op == STORAGE_APPS + 1, m.value & !ota::SLOT, m.arg)
            } else {
                Message::error(OFFLINE)
            };
            response.reply();
            continue;
        }
        // The handset: mark the boot slot the loader says LK started
        // successful (emmc.rs mark_running_slot). `value` is the loader's
        // "SL" word, passed on by the supervisor; anything else writes nothing.
        #[cfg(slot_mark)]
        if m.op == MARK_SLOT && badge == 0 {
            let response = match (m.value >> 16 == 0x534c, m.value & 0xffff) {
                (true, n @ (1 | 2)) => match disk.as_mut() {
                    Some(d) => {
                        let (mut before, mut after) = ([0u8; 32], [0u8; 32]);
                        match d.mark_running_slot(n as usize - 1, &mut before, &mut after) {
                            Ok(changed) => {
                                let mut r = Message::result(changed as u32);
                                r.arg = n - 1;
                                r.data = before;
                                r.tail.copy_from_slice(&after[12..20]);
                                r
                            }
                            Err(crate::block::slot::Error::Io) => Message::error(OFFLINE),
                            Err(_) => Message::error(INVALID),
                        }
                    }
                    None => Message::error(OFFLINE),
                },
                _ => Message::error(DENIED),
            };
            response.reply();
            continue;
        }
        #[cfg(package_catalog)]
        if m.op == 0x56464c53 && badge == 0 {
            let flushed = disk.as_mut().is_some_and(|device| device.flush().is_ok());
            (if flushed { Message::result(0) } else { Message::error(OFFLINE) }).reply();
            continue;
        }
        #[cfg(package_catalog)]
        if m.op == 0x56434d54 && badge == 0 {
            let bank = catalog::commit(m.value, m.arg);
            (if bank != 0 { Message::result(bank) } else { Message::error(OFFLINE) }).reply();
            continue;
        }
        // What the person approved in a prompt of Display's: its own badge alone.
        if (STORAGE_OWNER_OS..STORAGE_OWNER_OS + 6).contains(&m.op) {
            let response = match disk.as_mut() {
                _ if badge != DISPLAY_COMPONENT => Message::error(DENIED),
                #[cfg(any(slot_ota, not(package_catalog)))]
                Some(d) => ota::display(d, &mut updater, &m),
                _ => Message::error(OFFLINE),
            };
            response.reply();
            continue;
        }
        // The passcode's requests to the key block, from the trusted UI in
        // Display (system/compositor/server.rs), in the page only the two
        // share; nothing else (mount.rs `may`).
        if badge == DISPLAY_COMPONENT && (STORAGE_APPS..STORAGE_APPS + 2).contains(&m.op) {
            let window = unsafe { core::slice::from_raw_parts_mut(KEY_WINDOW, 4096) };
            let response = match disk.as_mut() {
                _ if m.op != STORAGE_APPS + 1 || m.value != vfsproto::VFS => Message::error(DENIED),
                // Only the key block's requests (mount.rs `may`, judged as served).
                Some(d) => {
                    if data().serve(d, window, m.arg as usize, seconds(), mount::Caller::Display) { Message::result(0) } else { Message::error(DENIED) }
                }
                None if had_disk => Message::error(INVALID),
                None => Message::error(OFFLINE),
            };
            publish_sentinel_key();
            response.reply();
            continue;
        }
        // Isolated UFS W-LUN 0xC4 RPMB courier for Fingerprint alone (KEY_PROG hard-blocked).
        #[cfg(fogona_fp_rpmb)]
        if badge == FINGERPRINT_COMPONENT && m.op == FP_RPMB_OP {
            let window = unsafe { core::slice::from_raw_parts_mut(FP_WINDOW, vfsproto::WINDOW) };
            let (rsp_half, req_half) = window.split_at_mut(32768);
            let response = match disk.as_mut() {
                Some(d) => match m.value {
                    1 => match d.rpmb_init() {
                        Ok((num_sectors, rel_wr)) => {
                            rsp_half[0..4].copy_from_slice(&num_sectors.to_le_bytes());
                            rsp_half[4..8].copy_from_slice(&rel_wr.to_le_bytes());
                            rsp_half[8..12].copy_from_slice(&9u32.to_le_bytes()); // UFS_RPMB
                            Message::result(0)
                        }
                        Err(()) => Message::error(INVALID),
                    },
                    2 => {
                        let blk_cnt = (m.arg >> 16) as usize;
                        let req_len = (m.arg & 0xffff) as usize;
                        if req_len > req_half.len() {
                            Message::error(DENIED)
                        } else {
                            match d.rpmb_read(blk_cnt, &req_half[..req_len], rsp_half) {
                                Ok(n) => Message::result(n as u32),
                                Err(()) => Message::error(DENIED),
                            }
                        }
                    }
                    3 => {
                        let blk_cnt = (m.arg >> 16) as usize;
                        let frames_per_op = (m.arg & 0xffff) as usize;
                        let req_len = blk_cnt.saturating_mul(512);
                        if req_len > req_half.len() {
                            Message::error(DENIED)
                        } else {
                            let rsp_frame: &mut [u8; 512] = (&mut rsp_half[..512]).try_into().unwrap();
                            match d.rpmb_write(blk_cnt, frames_per_op, &req_half[..req_len], rsp_frame) {
                                Ok(n) => Message::result(n as u32),
                                Err(()) => Message::error(DENIED),
                            }
                        }
                    }
                    _ => Message::error(DENIED),
                },
                None if had_disk => Message::error(INVALID),
                None => Message::error(OFFLINE),
            };
            response.reply();
            continue;
        }
        // Private encrypted template DB blob (`.fp.db`), from the isolated
        // Fingerprint service alone, on its own 64 KiB window.
        if badge == FINGERPRINT_COMPONENT && (STORAGE_APPS..STORAGE_APPS + 2).contains(&m.op) {
            let window = unsafe { core::slice::from_raw_parts_mut(FP_WINDOW, vfsproto::WINDOW) };
            let response = match disk.as_mut() {
                _ if m.op != STORAGE_APPS + 1 || m.value != vfsproto::VFS => Message::error(DENIED),
                Some(d) => {
                    if data().serve(d, window, m.arg as usize, seconds(), mount::Caller::Fingerprint) { Message::result(0) } else { Message::error(DENIED) }
                }
                None if had_disk => Message::error(INVALID),
                None => Message::error(OFFLINE),
            };
            response.reply();
            continue;
        }
        // /data, by path (vfsproto.rs): the Open Runtime's requests only,
        // and of the key block's only the boot's open with no passcode.
        if (STORAGE_APPS..STORAGE_APPS + 2).contains(&m.op) && m.value & vfsproto::VFS != 0 {
            let window = unsafe { core::slice::from_raw_parts_mut(APP_WINDOW, vfsproto::WINDOW) };
            let response = match disk.as_mut() {
                _ if badge != 3 || m.op != STORAGE_APPS + 1 || m.value != vfsproto::VFS => Message::error(DENIED),
                // Not the passcode's requests (mount.rs `may`, judged on the
                // one decode it serves: this window is the Open Runtime's too).
                Some(d) => {
                    if data().serve(d, window, m.arg as usize, seconds(), mount::Caller::Runtime) { Message::result(0) } else { Message::error(DENIED) }
                }
                // OFFLINE says there never was a disk (nothing was kept); a
                // disk that was there and is lost now is a failure (EIO).
                None if had_disk => Message::error(INVALID),
                None => Message::error(OFFLINE),
            };
            publish_sentinel_key();
            response.reply();
            continue;
        }
        if m.op == STORAGE_DIAGNOSTIC && badge == 3 {
            let mut r = Message::result(0);
            r.put_text(if diagnostic.is_empty() { data().diag() } else { diagnostic });
            r.reply();
            continue;
        }
        if (STORAGE_APPS..STORAGE_APPS + 2).contains(&m.op) {
            let response = if badge != 3 {
                Message::error(DENIED)
            } else if let Some(d) = disk.as_mut() {
                apps(d, m.op == STORAGE_APPS + 1, m.value as usize, m.arg as usize)
            } else {
                Message::error(OFFLINE)
            };
            response.reply();
            continue;
        }
        if (STORAGE_FILE..STORAGE_FILE + 8).contains(&m.op) {
            let response = if badge != 3 {
                Message::error(DENIED)
            } else if let Some(d) = disk.as_mut() {
                files::dispatch(d, &mut stages, m.op - STORAGE_FILE, m).unwrap_or_else(Message::error)
            } else {
                Message::error(OFFLINE)
            };
            response.reply();
            continue;
        }
        let verb = m.op;
        let value = m.key;
        let index = (verb / 2) as usize;
        let mut result = None;
        if let (Some(device), Some(Some((slot, current)))) = (disk.as_mut(), records.get_mut(index))
        {
            if verb % 2 == 0 {
                result = Some(current.tenths);
            } else if let Some(generation) = current.generation.checked_add(1) {
                let next = Record {
                    generation,
                    tenths: value,
                };
                let target = 1 - *slot;
                if device
                    .commit(index * 2 + target, &mut next.encode())
                    .is_ok()
                {
                    *slot = target;
                    *current = next;
                    result = Some(value);
                } else {
                    // A timed-out device may still own the DMA buffers.
                    disk = None;
                }
            }
        }
        unsafe {
            storage_reply(result.is_some(), result.unwrap_or(0));
        }
    }
}
