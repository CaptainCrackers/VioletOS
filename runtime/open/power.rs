//! The power key and power off.
//!
//! A short press of the power key turns the screen off; the next turns it on.
//! Turning the screen off locks the phone if a passcode is set: the trusted
//! UI (trusted_ui.rs) then owns the screen and every touch until the right
//! passcode is typed on its own keypad. Holding the key brings Home's power
//! sheet, which can power the phone off. The key's rules are in lock.rs.
//!
//! In /dev/violet/sys:
//!   power off               Home and Settings: save /data and power down
//!   power reboot            Home and Settings: save /data and warm reboot
use alloc::string::String;

use super::abi::*;
use super::lock::{self, Press};
use super::{data, request, sys, trusted_ui, Runtime, HOME_APP};
use crate::log;
use crate::protocol::*;

const KEY_POLL_NS: u64 = 40_000_000;

#[derive(Default)]
pub struct Power {
    key: lock::Key,
    polled_ns: u64,
    /// Power does not answer for the key (no Power service): ask rarely.
    quiet: bool,
    /// The screen is off.
    pub asleep: bool,
    lift: super::raise::Detector,
    monitor: bool,
    pub(super) raised: bool,
}

impl Runtime {
    /// Read the power key and act on it. Called on every pass of the loop.
    /// The question goes out on Power's lane and its answer is picked up on
    /// a later pass (`super::key_answer`), so the loop serves apps while
    /// Power, behind the other services on its core, gets to it.
    pub fn power_tick(&mut self, now: u64) {
        if let Some(key) = super::key_answer() {
            self.power.quiet = key.op != OK;
            if key.op != OK {
                return;
            }
            let press = self.power.key.update(key.value & 1 != 0, key.arg, now, !self.power.asleep);
            match press {
                Some(Press::Short) if self.power.asleep => self.screen_on(),
                // (9 Dec, the owner: "to close the agent you should just need to press the button again
                // once: while the agent is on you can't put the phone out until you close the agent
                // first and then tap again") a press while the agent is on sends it away
                Some(Press::Short) if self.agent_on() => {
                    let verb = self.toggle_agent_voice_call(now);
                    log!("power key pressed: the agent goes ({verb})");
                }
                Some(Press::Short) => self.screen_off(),
                // (9 Dec, the owner: a press turns the screen on or off, a hold brings the agent at
                // once, two presses power off; os/interactions.js powerKey)
                Some(Press::Double) => self.power_sheet(),
                Some(Press::Long) => self.power_hold(now),
                None if key.value & 1 == 0 => self.lift_tick(now / 1_000_000),
                None => {}
            }
            return;
        }
        if super::key_pending() || now.wrapping_sub(self.power.polled_ns) < if self.power.quiet { 2_000_000_000 } else { KEY_POLL_NS } {
            return;
        }
        self.power.polled_ns = now;
        if super::key_ask().is_err() {
            self.power.quiet = true;
        }
    }

    /// Poll the isolated Fingerprint service's shared state page for Level 1
    /// capacitive Finger-ID button transitions and deliver KEY_FINGER events
    /// to the foreground app when unlocked and uncovered.
    pub fn fp_tick(&mut self) {
        super::device::fp::sync_lock_sensor(
            self.fp,
            trusted_ui::locked(),
            trusted_ui::covers(),
            self.power.asleep,
            trusted_ui::fp_armed(),
        );
        if !super::device::fp::present(self.fp) {
            return;
        }
        let seq = super::device::fp::touch_seq();
        if seq == self.fp_touch_seen {
            return;
        }
        let delta = seq.wrapping_sub(self.fp_touch_seen);
        self.fp_touch_seen = seq;
        if !self.focused || trusted_ui::covers() {
            return;
        }
        let Some(fg) = self.foreground else { return };
        let ts = sys::now_ns() / 1000;
        if super::device::fp::touch_down() {
            self.event(fg, InputEvent { timestamp_us: ts, kind: EVENT_KEY_DOWN, code: KEY_FINGER, x: 0, y: 0, value: 1 });
        } else {
            if delta >= 2 {
                self.event(fg, InputEvent { timestamp_us: ts, kind: EVENT_KEY_DOWN, code: KEY_FINGER, x: 0, y: 0, value: 1 });
            }
            let (gesture, hold_ms) = super::device::fp::gesture();
            self.event(fg, InputEvent { timestamp_us: ts, kind: EVENT_KEY_UP, code: KEY_FINGER, x: gesture as i32, y: 0, value: hold_ms as i32 });
        }
    }

    // Sample the latest hub reading on the existing key cadence. No timer, wake lock or sensor request
    // while disabled. A key transition always wins over a coincident lift.
    fn lift_tick(&mut self, now: u64) {
        if !self.power.asleep || !self.power.monitor || !self.power.lift.due(now) {
            return;
        }
        if !trusted_ui::locked() {
            self.power.monitor = false;
            return;
        }
        #[cfg(fogona_board)]
        let sample = {
            use super::powerctl::word;
            let r = request(GET, POWER, POWER_ACCEL);
            (r.op == OK && r.value == 1).then(|| super::raise::Sample(
                word(&r, 0), [1, 2, 3].map(|i| word(&r, i) as i32 / 9807),
            ))
        };
        #[cfg(all(qemu_board, target_arch = "aarch64"))]
        let sample = super::shm::motion();
        #[cfg(not(any(fogona_board, all(qemu_board, target_arch = "aarch64"))))]
        let sample = None;

        if self.power.lift.feed(now, sample) {
            log!("raise: lift accepted at {} ms", now);
            self.screen_on();
            self.power.raised = true;
        }
    }

    pub(super) fn screen_off(&mut self) {
        // With a passcode set, the trusted UI's lock screen is what comes back.
        trusted_ui::screen_off();
        super::device::fp::sync_lock_sensor(self.fp, trusted_ui::locked(), true, true, false);
        if self.focused {
            if let Some(i) = self.foreground {
                self.lifecycle(i, LIFECYCLE_FOCUS_LOST);
            }
        }
        // Off the screen before Runtime says so, so nothing is drawn after the blank.
        self.focused = false;
        super::device::fill(0, 0, super::device::WIDTH, super::device::HEIGHT, 0xff00_0000);
        self.power.asleep = true;
        self.power.raised = false;
        self.power.monitor = cfg!(any(fogona_board, all(qemu_board, target_arch = "aarch64")))
            && trusted_ui::locked() && self.setting("fp.raise").as_deref() == Some("on");
        self.power.lift.reset(sys::now_ns() / 1_000_000 + 700);
        log!("screen off{}", if trusted_ui::locked() { ", locked" } else { "" });
        request(EXECUTE, POWER, 1);
    }

    /// The next poll of Runtime finds this process in front again and shows
    /// the app in front, or the lock screen over it.
    pub(super) fn screen_on(&mut self) {
        self.power.asleep = false;
        self.power.monitor = false;
        self.power.raised = false;
        trusted_ui::screen_on();
        super::device::fp::sync_lock_sensor(
            self.fp,
            trusted_ui::locked(),
            trusted_ui::covers(),
            false,
            trusted_ui::fp_armed(),
        );
        log!("screen on");
        request(EXECUTE, POWER, 0);
    }

    /// The power key held (LONG_NS): the live Agent voice call starts at that moment, before
    /// the key is let go; held again while it is on, nothing more (it is ended from its own
    /// screen or by swiping it away).
    fn power_hold(&mut self, now: u64) {
        if self.power.asleep {
            self.screen_on();
        }
        if trusted_ui::locked() {
            return;
        }
        let paired = self.agent_paired();
        // On the phone (the band over the app) the agent comes whether or not a Mac is paired:
        // its edge and the power key's droplet are the system's, to be seen and tried without
        // one (the owner, 3 December: the pairing screen there meant the agent could not be
        // tested). It cannot answer until a Mac is paired; the pairing page is in Settings.
        if !paired && cfg!(band_over_app) {
            log!("power key held: agent unpaired, its edge comes all the same");
        }
        if !paired && !cfg!(band_over_app) {
            log!("power key held: agent unpaired, opening agent");
            if let Some(n) = (0..super::MAX_APPS)
                .find(|&n| self.apps[n].as_ref().is_some_and(|a| a.path == super::appstore::INSTALLER))
            {
                if self.foreground != Some(n) {
                    self.set_foreground(Some(n));
                    if self.focused {
                        self.refresh(n);
                        self.lifecycle(n, LIFECYCLE_FOCUS_GAINED);
                    }
                }
            } else if let Ok(n) = self.launch(super::appstore::INSTALLER, &[], None) {
                self.set_foreground(Some(n));
                if self.focused {
                    let bg = self.launch_ground();
                    super::device::fill(0, 0, super::device::WIDTH, super::device::HEIGHT, bg);
                }
            }
            return;
        }
        let agent_running = (0..super::MAX_APPS)
            .any(|n| self.apps[n].as_ref().is_some_and(|a| a.path == super::appstore::INSTALLER));
        if !agent_running && self.fs.stat(super::appstore::INSTALLER).is_some() {
            match self.launch(super::appstore::INSTALLER, &[], None) {
                Ok(_) => log!("power key held: started agent in background"),
                Err(e) => {
                    log!("power key held: could not start agent: {}", e);
                    return;
                }
            }
        }
        self.summon_agent_voice_call(now);
    }

    /// Two presses: Home shows its power sheet (not over the lock screen,
    /// which owns the screen: there the press only turns the screen on).
    fn power_sheet(&mut self) {
        if self.power.asleep {
            self.screen_on();
        }
        if trusted_ui::locked() {
            return;
        }
        if self.home.is_none() {
            self.start_home(false);
        }
        let Some(home) = self.home else { return };
        if self.foreground != Some(home) {
            self.set_foreground(Some(home));
            if self.focused {
                self.refresh(home);
                self.lifecycle(home, LIFECYCLE_FOCUS_GAINED);
            }
        }
        log!("power key held");
        self.event(home, InputEvent { timestamp_us: sys::now_ns() / 1000, kind: EVENT_KEY_DOWN, code: KEY_POWER, x: 0, y: 0, value: 1 });
    }

    /// "power off" and "power reboot" in /dev/violet/sys (Home and Settings;
    /// the policy also asks for the system capability).
    pub fn power_command(&mut self, i: usize, words: &mut core::str::SplitWhitespace) -> String {
        let path = self.apps[i].as_ref().map_or("", |a| a.path.as_str());
        if path != HOME_APP && path != super::wifi::SETTINGS_APP {
            return String::from("error not allowed\n");
        }
        match (words.next(), words.next()) {
            // Settings › Power › Power off: the sheet the held key brings (hold to power off)
            (Some("sheet"), None) => {
                self.power_sheet();
                String::from("ok\n")
            }
            (Some(verb @ ("off" | "reboot")), None) => {
                let code = if verb.as_bytes()[0] == b'r' { 3 } else { 2 };
                if code == 3 {
                    log!("rebooting");
                } else {
                    log!("powering off");
                }
                if !data::sync(&mut self.fs) && data::kept() {
                    log!("/data: unsaved before power");
                }
                self.focused = false;
                super::device::fill(0, 0, super::device::WIDTH, super::device::HEIGHT, 0xff00_0000);
                let r = request(EXECUTE, POWER, code);
                if r.op == OK {
                    String::from("ok\n")
                } else {
                    log!("Power refused ({})", r.op);
                    String::from("error power failed\n")
                }
            }
            _ => String::from("error usage: power off|reboot\n"),
        }
    }
}
