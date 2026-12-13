//! Full-system updates: the `update` commands of /dev/violet/sys, for
//! Settings (which fetches a signed bundle over HTTPS) and the Agent (which
//! may push one). Either app puts each piece of the bundle, at most 64 KiB,
//! in its own /data/NAME.ota-staging (`staging`: only that app can write or
//! read it, policy.rs `owns_data`; the name is too long for /data to keep it
//! across restarts) and then:
//!
//!   update info               "slot=SECTORS running=a|b trial=0|1", or "slot=0"
//!                             (no updates); trial=1: the running slot is not yet
//!                             marked successful, and Storage refuses to write.
//!                             Then " try=no" (this board cannot only try a system),
//!                             "can", "checking" (this start is a try, not yet known to
//!                             run well) or "on" (it runs well and can be kept). "error
//!                             the slots cannot be read now": nothing is known by it
//!   update hand               "ok", or "error touch the phone": the last touch came from a
//!                             computer. manifest, ask, keep and back then answer the
//!                             same to Home and Settings (sysui.rs `needs_a_hand`)
//!   update manifest           the 512-byte manifest (Storage holds it until apply)
//!   update check              the supervisor checks the manifest: "ok version=V system=S
//!                             sectors=N key=K" (the image's sectors; the key ID)
//!   update write SECTOR       the piece into the inactive slot from SECTOR
//!   update hash FIRST COUNT   Storage reads back and hashes COUNT (<= 2048) sectors
//!   update apply              the supervisor checks signature, version and the
//!                             read-back digest and makes the slot the next boot
//!   update ask                for a system the phone's owner built (key ID 3), which
//!                             the check refuses with 10 until the person has said yes:
//!                             "ok pending", Display's prompt is up for the manifest held
//!   update ask try            the same, but to try it: the next boot is that system, and
//!                             the one after it this one again unless it is kept
//!   update keep               "ok pending": Display asks about keeping the system that is
//!                             being tried (Home and Settings). Its yes is the act: the
//!                             answer "allowed" means that it is kept
//!   update answer             "none", "pending", "allowed" or "denied": what came of the
//!                             prompt this app raised
//!   update can-back           "ok yes|no": the other slot holds a system that ran well
//!   update back               "ok pending": Display asks about going back to it
//!   update back-apply         the next boot is that system, once the person has said yes
//!                             to this app
//!
//! While a system is only being tried (try=checking or on) the other slot is
//! the one a restart goes back to: manifest, write, apply, ask and back answer
//! "error trying a system" until it is kept or the phone has restarted.
//!
//! A refusal answers "error refused=N system=S sectors=N key=K" (N as in
//! ota_verify, supervisor.c). The answer to a prompt is only told here: what
//! the supervisor goes by is the approval Display itself left in Storage, for
//! that one manifest, gone after a restart. The Agent takes its systems from
//! the paired Mac, so it may write and apply only one the person approved:
//! the other slot's system is not lost to anything else it sends. A Home or
//! Settings that the Mac replaced (overlay.rs) may write and apply only a
//! release or such a system. Only the supervisor can make a slot bootable: whatever an app writes here is booted
//! only if it is a signed system for this phone, no older than the running
//! one (system/package-manager/ota.rs).
use crate::protocol::*;
use alloc::string::String;

use super::sysui::System;
use super::{trusted_ui, Files};

/// Where `app` (/apps/NAME) stages each piece: /data/NAME.ota-staging.
pub fn staging(app: &str) -> String {
    alloc::format!("/data/{}.ota-staging", app.trim_start_matches("/apps/"))
}
/// The steps into the inactive boot slot. On AArch32 this process makes
/// them: Runtime's APPSTORE requests to Storage, the pieces through its
/// window (data.rs). On AArch64 the file bridge makes them itself, with the
/// staged pieces it holds under /data (datalink.rs `update`, services/files
/// proto.rs UPDATE): this process reaches no sector of the slot.
#[cfg(not(any(target_arch = "aarch64", test)))]
mod slot {
    use super::*;
    const WINDOW: *mut u8 = super::super::data::WINDOW;
    const WINDOW_BYTES: usize = 128 * 512;
    /// In APPSTORE's value: the inactive boot slot (services/storage/storage.rs).
    const SLOT: u32 = 1 << 31;
    /// Runtime's APPSTORE request to Storage, waited for (data.rs `app_call`).
    fn storage(op: u32, value: u32, count: u32) -> Message {
        super::super::data::app_call(op, value, count)
    }
    pub fn word() -> u32 {
        let r = storage(GET, SLOT, 0);
        if r.op == OK { r.value } else { 0 }
    }
    pub fn hash(first: u32, count: u32) -> Option<u32> {
        let r = storage(EXECUTE, SLOT | HASH | first, count);
        (r.op == OK).then_some(r.value)
    }
    /// Copy the staged piece into the window and write it at `sector`.
    pub fn write(fs: &mut Files, chunk: &str, sector: u32, exact: Option<usize>) -> Result<u32, &'static str> {
        let data = fs.with(chunk, |d| d.to_vec()).ok_or("nothing staged")?;
        if data.is_empty() || data.len() > WINDOW_BYTES || exact.is_some_and(|n| n != data.len()) {
            return Err("bad piece size");
        }
        let n = data.len().div_ceil(512);
        let _ = fs.unlink(chunk, false);
        // The window is free of the background write-back's request first (data.rs).
        super::super::data::settle();
        unsafe {
            core::ptr::copy_nonoverlapping(data.as_ptr(), WINDOW, data.len());
            core::ptr::write_bytes(WINDOW.add(data.len()), 0, n * 512 - data.len());
        }
        if storage(EXECUTE, SLOT | sector, n as u32).op != OK {
            return Err("write failed");
        }
        Ok(n as u32)
    }
}
#[cfg(any(target_arch = "aarch64", test))]
mod slot {
    use super::*;
    use super::super::data::{proto, update};
    pub fn word() -> u32 {
        match update(proto::UPDATE_INFO, "", &[]) {
            Ok((r, _)) if r.op == OK => r.value,
            Ok(_) => 0,
            Err(_) => super::UNREAD,
        }
    }
    pub fn hash(first: u32, count: u32) -> Option<u32> {
        update(proto::UPDATE_HASH, "", &[first, count]).ok().filter(|(r, _)| r.op == OK).map(|(r, _)| r.value)
    }
    /// The bridge reads the staged piece, removes it and writes it at `sector`.
    pub fn write(_: &mut Files, chunk: &str, sector: u32, exact: Option<usize>) -> Result<u32, &'static str> {
        match update(proto::UPDATE_WRITE, chunk, &[sector, exact.unwrap_or(0) as u32]) {
            Ok((r, n)) if r.op == OK => Ok(n),
            Ok(_) => Err("write failed"),
            Err(proto::ENOENT) => Err("nothing staged"),
            Err(proto::EINVAL) => Err("bad piece size"),
            Err(_) => Err("write failed"),
        }
    }
}
use slot::write;
/// In APPSTORE's value: the slot's read-back hash; numbers stay below it.
const HASH: u32 = 1 << 30;
const CHECK: u32 = 0x3141_544f; // "OTA1"
const APPLY: u32 = 0x3241_544f; // "OTA2"
const BACK: u32 = 0x3441_544f; // "OTA4"
/// The key ID of a manifest that carries its owner's key, and the refusal of
/// one that only waits for the person's yes (system/package-manager/ota.rs).
const OWNER_KEY_ID: u32 = 3;
/// The key ID of a release (image/keys/README.md).
const RELEASE_KEY_ID: u32 = 1;
const NOT_APPROVED: u32 = 10;
/// The apps that may update the system.
pub fn allowed(path: &str) -> bool {
    path == super::wifi::SETTINGS_APP || path == super::appstore::INSTALLER || path == "/apps/home"
}

/// Of the slot's word (services/storage/slotwrite.rs INFO_*).
const TRY: u32 = 1 << 29;
const HELD: u32 = 1 << 28;
const CAN_TRY: u32 = 1 << 27;
const SIZE: u32 = CAN_TRY - 1;
/// The whole word when Storage could not read the slots' records.
const UNREAD: u32 = 1 << 30;
fn try_state(info: u32) -> &'static str {
    if info & TRY == 0 {
        if info & CAN_TRY == 0 { "no" } else { "can" }
    } else if info & HELD == 0 {
        "checking"
    } else {
        "on"
    }
}
/// The slot's word, 0 with no second slot. None: it cannot be told now.
fn info() -> Option<u32> {
    Some(slot::word()).filter(|&w| w != UNREAD)
}
/// The running system is only being tried: a restart goes back to the one before.
/// None: it cannot be told now, which is not a no.
pub fn trying() -> Option<bool> {
    info().map(|w| w & TRY != 0)
}
pub const TRYING: &str = "error trying a system\n";
pub const NOT_READ: &str = "error the slots cannot be read now\n";

fn number(w: Option<&str>) -> Option<u32> {
    w.and_then(|w| w.parse::<u32>().ok()).filter(|&v| v < HASH)
}

/// The supervisor's answer to one of its requests (`value`).
struct Verdict(Message);
impl Verdict {
    fn ask(value: u32) -> Verdict {
        Verdict(super::request(EXECUTE, INSTALL, value))
    }
    fn ok(&self) -> bool {
        self.0.op == OK
    }
    fn word(&self, at: usize) -> u32 {
        u32::from_le_bytes(self.0.data[at..at + 4].try_into().unwrap())
    }
    /// The manifest is right and of the owner's key, approved or not.
    fn owners(&self) -> bool {
        self.word(4) == OWNER_KEY_ID && (self.ok() || self.0.value == NOT_APPROVED)
    }
    fn line(&self) -> String {
        let what = if self.ok() { "ok version" } else { "error refused" };
        alloc::format!("{}={} system={} sectors={} key={}\n", what, self.0.value, self.0.arg, self.word(0), self.word(4))
    }
}

/// Put up `path`'s prompt about a whole system, unless it is up already.
fn raise(path: &str, what: System) -> String {
    let up = if trusted_ui::system_ask(|a| a.asking(path, what)) { OK } else { trusted_ui::ask_system(path, what) };
    String::from(match (up, what) {
        (OK, _) => "ok pending\n",
        (INVALID, System::Back) => "error no previous system\n",
        (INVALID, System::Keep) => "error nothing to keep\n",
        // (the check went by the one an earlier update left in the slot)
        (INVALID, _) => "error no manifest\n",
        _ => "error busy\n",
    })
}

/// What `path` may put in the other slot: the image's own Settings and Home
/// anything (the supervisor says what may start), the Agent only the owner's
/// system that the supervisor finds right and approved now, and a Settings or
/// Home that the Mac `replaced` that or a release: a build's developer key is
/// on the Mac too, and nobody is asked about a system it signed. Err: the answer.
fn may_install(path: &str, replaced: bool) -> Result<(), String> {
    let agent = path == super::appstore::INSTALLER;
    if !agent && !replaced {
        return Ok(());
    }
    let held = Verdict::ask(CHECK);
    if !held.ok() {
        Err(held.line())
    } else if held.owners() || !agent && held.word(4) == RELEASE_KEY_ID {
        Ok(())
    } else if agent {
        Err(String::from("error only Settings and Home install a release\n"))
    } else {
        Err(String::from("error an app from the Mac installs only a release or an approved system\n"))
    }
}

/// `replaced`: the program at `path` is not the image's own.
pub fn command<'a>(path: &str, replaced: bool, fs: &mut Files, mut words: impl Iterator<Item = &'a str>) -> String {
    if !allowed(path) {
        return String::from("error only Settings and the agent update the system\n");
    }
    let chunk = staging(path);
    let verb = words.next();
    if matches!(verb, Some("manifest" | "apply" | "ask" | "back" | "back-apply")) && trying() == Some(true) {
        return String::from(TRYING);
    }
    let r = match verb {
        Some("info") => {
            let Some(v) = info() else { return String::from(NOT_READ) };
            return if v & SIZE == 0 {
                String::from("slot=0\n")
            } else {
                alloc::format!("slot={} running={} trial={} try={}\n", v & SIZE, if v >> 31 == 0 { 'a' } else { 'b' }, v >> 30 & 1, try_state(v))
            };
        }
        // (refused before it comes here: sysui.rs `needs_a_hand`)
        Some("hand") => return String::from("ok\n"),
        Some("manifest") => match info().map(|v| v & SIZE) {
            None => return String::from(NOT_READ),
            Some(0) => Err("no slot"),
            Some(cap) => {
                let r = write(fs, &chunk, cap - 1, Some(512));
                if r.is_ok() {
                    trusted_ui::system_replaced();
                }
                r
            }
        },
        Some("write") => match number(words.next()) {
            Some(sector) => {
                if let Err(answer) = may_install(path, replaced) {
                    return answer;
                }
                let r = write(fs, &chunk, sector, None);
                // (asked of Storage only then: an image is a thousand pieces)
                if r.is_err() && trying() == Some(true) {
                    return String::from(TRYING);
                }
                r
            }
            None => Err("usage: update write SECTOR"),
        },
        Some("hash") => match (number(words.next()), number(words.next())) {
            (Some(first), Some(count)) => slot::hash(first, count).ok_or("hash failed"),
            _ => Err("usage: update hash FIRST COUNT"),
        },
        Some(verb @ ("check" | "apply")) => {
            if verb == "apply" {
                if let Err(answer) = may_install(path, replaced) {
                    return answer;
                }
            }
            let r = Verdict::ask(if verb == "apply" { APPLY } else { CHECK });
            crate::log!("update {}: {} {}", verb, if r.ok() { "version" } else { "refused" }, r.0.value);
            if verb == "apply" && r.ok() {
                trusted_ui::system_ask(|a| a.used());
            }
            return r.line();
        }
        Some("ask") => {
            let what = match words.next() {
                None => System::Install,
                Some("try") => match info() {
                    None => return String::from(NOT_READ),
                    Some(v) if v & CAN_TRY != 0 => System::Try,
                    Some(_) => return String::from("error this phone cannot try a system\n"),
                },
                Some(_) => return String::from("error usage: update ask [try]\n"),
            };
            let held = Verdict::ask(CHECK);
            return if !held.owners() {
                if held.ok() { String::from("error a release needs no approval\n") } else { held.line() }
            } else if what == System::Install && held.ok() && trusted_ui::system_ask(|a| a.may_install() && !a.up()) {
                // Approved already, to be installed, and still the one held.
                trusted_ui::system_ask(|a| {
                    a.raised(path, what);
                    a.closed(true);
                });
                String::from("ok pending\n")
            } else {
                raise(path, what)
            };
        }
        Some("answer") => return String::from(trusted_ui::system_ask(|a| a.answer(path))) + "\n",
        // Not the Agent: it speaks for a Mac, and this is for the person in front of the phone.
        Some("keep") if path == super::appstore::INSTALLER => Err("only Settings and Home keep a system"),
        Some("keep") => return raise(path, System::Keep),
        Some("can-back") => return String::from(if trusted_ui::can_go_back() { "ok yes\n" } else { "ok no\n" }),
        Some("back") => return raise(path, System::Back),
        Some("back-apply") => {
            if !trusted_ui::system_ask(|a| a.may_go_back(path)) {
                return String::from("error not approved\n");
            }
            let r = Verdict::ask(BACK);
            crate::log!("update back: {} {}", if r.ok() { "ok" } else { "refused" }, r.0.value);
            if !r.ok() {
                return r.line();
            }
            trusted_ui::system_ask(|a| a.used());
            return String::from("ok\n");
        }
        _ => Err("usage: update info|hand|manifest|check|write|hash|apply|ask|keep|answer|can-back|back|back-apply"),
    };
    match r {
        Ok(n) => alloc::format!("ok {}\n", n),
        Err(e) => alloc::format!("error {}\n", e),
    }
}
