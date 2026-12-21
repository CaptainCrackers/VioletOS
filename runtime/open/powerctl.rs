//! Open apps' wake locks and Power's state, as /dev/violet/sys commands:
//!
//!   wakelock 1   keep the CPU awake after the screen goes off (playing in the
//!                background, finishing a download). It lapses after ten
//!                minutes unless taken again, and ends with the app. With
//!                the screen off it cannot be newly taken and lasts at most
//!                thirty minutes ("error screen-off"); "error busy" means
//!                Power's lock table is full.
//!   wakelock 0   release it.
//!   wakelocks    who holds locks now and each holder's totals.
//!   power        the thermal level, operating point and battery estimate.
//!   power hw [n] the board's power hardware as raw words (bring-up).
//!   power dvfs auto|off|N  the frequency governor by the load, off (the
//!                board's boot point) or held at point N (developer).
//!   power spm [n]  suspend to RAM's raw words (the handset): the secure
//!                monitor's answers, the SPM's wake registers, the totals,
//!                and from 16 the sleeps, the last first (developer).
//!   power suspend S N [system|core|reset-entry|reset-eret|sspm]  N sleeps
//!                of S seconds (1-25) to RAM, eight seconds apart (system:
//!                PSCI SYSTEM_SUSPEND; the rest bring-up, services/power/README.md);
//!                `power suspend stop` ends a run; `power suspend auto on|off|force`
//!                sleeps whenever the screen is off, no lock is held and (but
//!                for force) no cable is in, once 20 sleeps in a row have come
//!                back in this boot (developer).
//!   power spm-firmware N  the SPM firmware image the monitor runs (developer).
//!   power spm-start  start the SPM's firmware as the factory kernel does at
//!                boot: the image for the DRAM, then its run (developer).
//!   power spm-park [mcdi|linux|sram]  park the other cores and bring them
//!                straight back (bring-up; MCDI's masks, in Linux's order, or after
//!                MCDI's SRAM is zeroed).
//!
//! The accounting lives in the Power service (services/power/policy.rs),
//! which knows an app by its pid; the log says which program that was when
//! a lock is taken, released or left held at exit (a lock Power ends with
//! the screen off shows in its `lapsed` count).
//!
//! A held lock also keeps its holder running behind (`left_ns`, called by
//! mod.rs `own_facts`): an app that asked to stay awake is not frozen
//! fifteen seconds after it left the screen. It is not a reason to rank the
//! app above others for memory, though: anyone may take a lock (no
//! capability), so a holder stays Cached, which Low pressure freezes and
//! Critical pressure or a background app's fault may close. It ends when
//! Power's lock does: released, refused, or at the expiry Power gave with
//! its last OK (ten minutes on, or the screen-off bound if that is sooner).
use super::lifecycle::GRACE_NS;
use super::request_with;
use crate::protocol::*;
use alloc::string::String;

/// An app's lock lapses this long after it was last taken with the screen
/// on (policy::APP_LOCK_MS); Power's OK says when exactly.
pub const LAPSE_NS: u64 = 600_000_000_000;
/// Who took a lock here and has not released it, and when it lapses (ns);
/// pid 0 is a free row. An app's exit only costs a request to Power if it
/// held one.
static mut HOLDERS: [(u32, u64); super::MAX_APPS] = [(0, 0); super::MAX_APPS];
fn holders() -> &'static mut [(u32, u64); super::MAX_APPS] {
    // The Open Runtime is single-threaded.
    unsafe { &mut *core::ptr::addr_of_mut!(HOLDERS) }
}

/// Whether the app with this pid holds a wake lock that has not lapsed.
pub fn holds(pid: u32, now_ns: u64) -> bool {
    holders().iter().any(|h| h.0 == pid && now_ns < h.1)
}

/// The lifecycle's `Facts::left_ns` for the app with this pid, which left
/// the front at `left`: with a lock it counts as having just finished its
/// grace period, so it stays Cached and running however long it is behind.
pub fn left_ns(pid: u32, left: u64, now_ns: u64) -> u64 {
    // (In the first GRACE_NS after boot this is in the future: Visible.)
    if holds(pid, now_ns) { left.max(now_ns.wrapping_sub(GRACE_NS)) } else { left }
}

pub(super) fn word(m: &Message, i: usize) -> u32 {
    u32::from_le_bytes([m.data[i * 4], m.data[i * 4 + 1], m.data[i * 4 + 2], m.data[i * 4 + 3]])
}
fn long(m: &Message, i: usize) -> u64 {
    u64::from(word(m, i)) | u64::from(word(m, i + 1)) << 32
}

/// The app with this pid exited: release what it held.
pub fn app_gone(pid: u32) {
    if let Some(h) = holders().iter_mut().find(|h| h.0 == pid && pid != 0) {
        h.0 = 0;
        request_with(EXECUTE, POWER, POWER_LOCK | 2 << 4, pid);
        crate::log!("wakelock: pid {} ended holding its lock", pid);
    }
}

/// Power numbers apps from 0x100 (policy::APP_OWNER) and services by component.
fn owner(id: u32) -> (&'static str, u32) {
    if id >= 0x100 { ("pid", id - 0x100) } else { ("service", id) }
}

/// `name` is the calling program's path, for the log.
pub fn command(pid: u32, name: &str, line: &str) -> String {
    let mut words = line.split_whitespace();
    match (words.next(), words.next(), words.next()) {
        (Some("wakelock"), Some(v @ ("0" | "1")), None) if pid != 0 => {
            let on = v == "1";
            let held = holders().iter().position(|h| h.0 == pid);
            let r = request_with(EXECUTE, POWER, POWER_LOCK | (on as u32) << 4, pid);
            // After any answer the row says what Power holds: a lock until
            // the expiry its OK to a take gave (arg, ms; 0 from a Power that
            // gives none: it lapses at once here), else none.
            let taken = on && r.op == OK;
            if let Some(i) = if taken { held.or_else(|| holders().iter().position(|h| h.0 == 0)) } else { held } {
                holders()[i] = if taken { (pid, super::sys::now_ns() + u64::from(r.arg) * 1_000_000) } else { (0, 0) };
            }
            match r.op {
                // EMPTY: releasing a lock that already lapsed.
                OK | EMPTY => {
                    // Renewals are not logged: one line when it starts, one when it ends.
                    if r.op == OK && on != held.is_some() {
                        crate::log!("wakelock: pid {} {} {}", pid, name, if on { "took a lock" } else { "released its lock" });
                    }
                    String::from("ok\n")
                }
                DENIED if r.arg == POWER_LOCK_FULL => String::from("error busy\n"),
                // Power dropped the lock (or never gave one); its `lapsed` count says so.
                DENIED if r.arg == POWER_LOCK_SCREEN_OFF => String::from("error screen-off\n"),
                _ => String::from("error\n"),
            }
        }
        (Some("wakelocks"), None, None) => {
            use core::fmt::Write;
            let mut out = String::new();
            // The held locks, then each owner's totals.
            for totals in 0..2 {
                for i in 0..16 {
                    let r = request_with(GET, POWER, POWER_LOCKS | i, totals);
                    if r.op != OK {
                        break;
                    }
                    let (who, n) = owner(r.value);
                    let _ = if totals == 0 {
                        write!(out, "held {}:{} kind={} ms={}\n", who, n, r.arg, long(&r, 0))
                    } else {
                        write!(
                            out,
                            "owner {}:{} holding={} taken={} lapsed={} total_ms={} longest_ms={}\n",
                            who, n, r.arg, word(&r, 4), word(&r, 5), long(&r, 0), long(&r, 2)
                        )
                    };
                }
            }
            if out.is_empty() {
                out += "none\n";
            }
            out
        }
        (Some("power"), Some("accel"), None) => {
            let r = request_with(GET, POWER, POWER_ACCEL, 0);
            if r.op != OK {
                return String::from("accel offline\n");
            }
            let chip = match (r.arg >> 8) as u8 {
                1 => "stk83xx",
                2 => "lis2doc",
                3 => "bma2x2",
                4 => "ssc",
                _ => "none",
            };
            let id = r.arg & 0xff;
            alloc::format!(
                "accel state={} chip={} id=0x{:02x} seq={} x={} y={} z={}\n",
                r.value,
                chip,
                id,
                word(&r, 0),
                word(&r, 1) as i32,
                word(&r, 2) as i32,
                word(&r, 3) as i32,
            )
        }
        (Some("power"), None, None) => {
            let r = request_with(GET, POWER, POWER_INFO, 0);
            if r.op != OK {
                return String::from("error\n");
            }
            // sensor: 0 none on this board (no thermal control), 1 working, 2 failing.
            // (Power reports a failing sensor only where there is one.)
            let sensor = (r.arg & POWER_INFO_SENSOR) + (r.arg & POWER_INFO_SENSOR_FAILED) / POWER_INFO_SENSOR_FAILED;
            let charge = u32::from_le_bytes([r.tail[0], r.tail[1], r.tail[2], r.tail[3]]);
            let volts = u32::from_le_bytes([r.tail[4], r.tail[5], r.tail[6], r.tail[7]]);
            alloc::format!(
                "sensor={} temp_mc={} level={} dvfs={} opp={} khz={} battery={} locks={} held={} screen={} deferred={} charge={} source={} input_ma={} charge_ma={} vreg_mv={}\n",
                sensor, word(&r, 0) as i32, r.value, (r.arg & POWER_INFO_DVFS != 0) as u32, word(&r, 1), word(&r, 2),
                word(&r, 5) as i32, word(&r, 4), word(&r, 3),
                (r.arg & POWER_INFO_SCREEN_OFF == 0) as u32, (r.arg & POWER_INFO_SLEEP_DEFERRED != 0) as u32,
                charge_state(charge & 0xf), ["none", "usb", "adapter", "detecting"][((charge >> 4) & 3) as usize],
                ((charge >> 12) & 0xff) * 100, ((charge >> 20) & 0xff) * 20, volts & 0xffff
            )
        }
        (Some("power"), Some("dvfs"), Some(mode)) => {
            // The frequency governor: by the load, off (the boot point), or one point.
            let code = match mode {
                "auto" => Some(0),
                "off" => Some(1),
                n => n.parse::<u32>().ok().filter(|&n| n < 16).map(|n| 0x10 | n),
            };
            let Some(code) = code else { return String::from("error\n") };
            let r = request_with(EXECUTE, POWER, POWER_DVFS | code, 0);
            if r.op == OK { alloc::format!("ok opp={}\n", r.value) } else { String::from("error\n") }
        }
        (Some("power"), Some("hw"), Some(n)) => {
            use core::fmt::Write;
            // One page, which may act (the board's bring-up experiments).
            let Ok(page) = n.parse::<u32>() else { return String::from("error\n") };
            let r = request_with(GET, POWER, POWER_HW | (page & 0xff), 0);
            if r.op != OK {
                return String::from("error\n");
            }
            let mut out = String::new();
            let _ = write!(out, "hw{} {:08x} {:08x}", page, r.value, r.arg);
            for i in 0..8 {
                let _ = write!(out, " {:08x}", word(&r, i));
            }
            for t in r.tail.chunks_exact(4) {
                let _ = write!(out, " {:08x}", u32::from_le_bytes([t[0], t[1], t[2], t[3]]));
            }
            out.push('\n');
            out
        }
        (Some("power"), Some("hw"), None) => {
            use core::fmt::Write;
            // The board's power hardware, raw (POWER_HW), a line a page.
            let mut out = String::new();
            for page in 0..7 {
                let r = request_with(GET, POWER, POWER_HW | page, 0);
                if r.op != OK {
                    break;
                }
                let _ = write!(out, "hw{} {:08x} {:08x}", page, r.value, r.arg);
                for i in 0..8 {
                    let _ = write!(out, " {:08x}", word(&r, i));
                }
                for t in r.tail.chunks_exact(4) {
                    let _ = write!(out, " {:08x}", u32::from_le_bytes([t[0], t[1], t[2], t[3]]));
                }
                out.push('\n');
            }
            if out.is_empty() {
                out += "none\n";
            }
            out
        }
        // The watch words (platform/sel4/include/watch.h): where each thread
        // stood when the last boot ended (a watchdog reset), or now ("live"),
        // one line a slot that has notes: its notes, kind, argument, the time
        // in ms and the message.
        // The watch words (platform/sel4/include/watch.h): where each thread
        // stood when the last boot ended (a watchdog reset), or now ("live"),
        // one line a slot that has notes: its notes, kind, argument, the time
        // in ms and the message; "?" and the copy's words where the slot's
        // two copies differ (a bit the DRAM lost across the reset).
        (Some("power"), Some("watch"), which) => {
            use core::fmt::Write;
            let mut w = alloc::vec![0u32; 43 * 12];
            for page in 0..43u32 {
                let r = request_with(GET, POWER, POWER_SUSPEND | (140 + page), 0);
                if r.op != OK {
                    return String::from("watch: none\n");
                }
                let at = page as usize * 12;
                w[at] = r.value;
                w[at + 1] = r.arg;
                for i in 0..8 {
                    w[at + 2 + i] = word(&r, i);
                }
                for (i, t) in r.tail.chunks_exact(4).enumerate() {
                    w[at + 10 + i] = u32::from_le_bytes([t[0], t[1], t[2], t[3]]);
                }
            }
            let live = which == Some("live");
            let base = if live { 0 } else { 128 };
            let mut out = String::new();
            for slot in 0..32 {
                let a = &w[base + slot * 4..base + slot * 4 + 4];
                let b = &w[256 + base + slot * 4..256 + base + slot * 4 + 4];
                if a.iter().all(|&v| v == 0) && b.iter().all(|&v| v == 0) {
                    continue;
                }
                let _ = write!(out, "watch{} {:02} n={} k={} a={:x} t={} d={:08x}", if live { "-live" } else { "" },
                               slot, a[0], a[1] >> 24, a[1] & 0xff_ffff, a[2], a[3]);
                if a != b {
                    let _ = write!(out, " ? n={} k={} a={:x} t={} d={:08x}", b[0], b[1] >> 24, b[1] & 0xff_ffff, b[2], b[3]);
                }
                out.push('\n');
            }
            if out.is_empty() {
                out += "watch: empty\n";
            }
            out
        }
        (Some("power"), Some("spm"), n) => {
            use core::fmt::Write;
            // One page, or the monitor's answers, the registers and the totals
            // (0-10) and every recorded sleep (16 on).
            let pages: &[u32] = &[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];
            let one;
            let list: &mut dyn Iterator<Item = u32> = match n {
                Some(n) => {
                    let Ok(p) = n.parse::<u32>() else { return String::from("error\n") };
                    one = [p & 0xff];
                    &mut one.iter().copied()
                }
                None => &mut pages.iter().copied().chain(16..48),
            };
            let mut out = String::new();
            for page in list {
                let r = request_with(GET, POWER, POWER_SUSPEND | page, 0);
                if r.op != OK {
                    if page < 16 && n.is_some() {
                        return String::from("error\n");
                    }
                    continue;
                }
                let _ = write!(out, "spm{} {:08x} {:08x}", page, r.value, r.arg);
                for i in 0..8 {
                    let _ = write!(out, " {:08x}", word(&r, i));
                }
                for t in r.tail.chunks_exact(4) {
                    let _ = write!(out, " {:08x}", u32::from_le_bytes([t[0], t[1], t[2], t[3]]));
                }
                out.push('\n');
            }
            if out.is_empty() {
                out += "none\n";
            }
            out
        }
        (Some("power"), Some("suspend"), Some("auto")) => {
            let mode = match words.next() {
                Some("off") => 0,
                Some("on") => 1,
                Some("force") => 2,
                _ => return String::from("error\n"),
            };
            let r = request_with(EXECUTE, POWER, POWER_SUSPEND_AUTO | mode, 0);
            if r.op == OK { alloc::format!("ok auto={}\n", r.value) } else { String::from("error\n") }
        }
        (Some("power"), Some("suspend"), Some(s)) => {
            // `power suspend S N` or `power suspend stop`.
            let (seconds, count) = if s == "stop" {
                (0, 0)
            } else {
                let Ok(seconds) = s.parse::<u32>() else { return String::from("error\n") };
                let count = words.next().map_or(Some(1), |c| c.parse::<u32>().ok());
                let Some(count) = count.filter(|&c| c <= 255) else { return String::from("error\n") };
                // `system`: PSCI SYSTEM_SUSPEND instead of the factory kernel's CPU_SUSPEND.
                let how = match words.next() {
                    None => 0,
                    Some("system") => 1u32 << 28,
                    // Bring-up of the resume path: the core alone powered down
                    // for a few ms; or a reset at the resume's EL2 entry or eret.
                    Some("core") => 2u32 << 28,
                    Some("reset-entry") => 3u32 << 28,
                    Some("reset-eret") => 4u32 << 28,
                    Some("sspm") => 5u32 << 28,
                    Some(_) => return String::from("error\n"),
                };
                (seconds | how, count)
            };
            let r = request_with(EXECUTE, POWER, POWER_SUSPEND | count, seconds);
            if r.op == OK { alloc::format!("ok runs={}\n", r.value) } else { String::from("error\n") }
        }
        // Start the SPM's firmware as the factory kernel does at boot
        // (system/supervisor/suspend.h suspend_spm_start).
        (Some("power"), Some("spm-start"), None) => {
            let r = request_with(EXECUTE, POWER, POWER_SUSPEND_FIRMWARE | 0x80, 0);
            if r.op == OK { alloc::format!("ok {:08x}\n", r.value) } else { String::from("error\n") }
        }
        // Bring-up: the other cores parked and straight back (suspend.h).
        (Some("power"), Some("spm-park"), mcdi) => {
            // "mcdi": the masks around it; "linux": in Linux's hotplug order;
            // "sram": that after MCDI's SRAM is zeroed.
            let op = match mcdi {
                None => 0x81,
                Some("mcdi") => 0x82,
                Some("linux") => 0x83,
                Some("sram") => 0x84,
                Some(_) => return String::from("error\n"),
            };
            let r = request_with(EXECUTE, POWER, POWER_SUSPEND_FIRMWARE | op, 0);
            if r.op == OK { alloc::format!("ok {:08x}\n", r.value) } else { String::from("error\n") }
        }
        // Bring-up: the MCDI masks (suspend.h suspend_mcdi): 0 Linux's start,
        // 1 only the boot core available, 2 every core available.
        (Some("power"), Some("spm-mcdi"), Some(n)) => {
            let Some(n) = n.parse::<u32>().ok().filter(|&n| n < 3) else { return String::from("error\n") };
            let r = request_with(EXECUTE, POWER, POWER_SUSPEND_FIRMWARE | (0x90 + n), 0);
            if r.op == OK { alloc::format!("ok {:08x}\n", r.value) } else { String::from("error\n") }
        }
        (Some("power"), Some("spm-firmware"), Some(n)) => {
            let Some(n) = n.parse::<u32>().ok().filter(|&n| n < 5) else { return String::from("error\n") };
            let r = request_with(EXECUTE, POWER, POWER_SUSPEND_FIRMWARE | n, 0);
            if r.op == OK { alloc::format!("ok {:08x}\n", r.value) } else { String::from("error\n") }
        }
        _ => String::from("error\n"),
    }
}

/// POWER_CHARGE_* as `power` prints it (and Settings / Home read it).
pub fn charge_state(state: u32) -> &'static str {
    match state {
        POWER_CHARGE_UNPLUGGED => "unplugged",
        POWER_CHARGE_CHARGING => "charging",
        POWER_CHARGE_FULL => "full",
        POWER_CHARGE_HOT => "too-hot",
        POWER_CHARGE_COLD => "too-cold",
        POWER_CHARGE_NO_TEMPERATURE => "no-temperature",
        POWER_CHARGE_FAULT => "fault",
        POWER_CHARGE_IDLE => "not-charging",
        _ => "none",
    }
}
