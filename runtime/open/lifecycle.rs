//! Open apps' background lifecycle and the low-memory killer: the policy,
//! pure so the host tests it (make test-unit); mod.rs applies it.
//!
//! States, re-evaluated every second and whenever the front app changes:
//!   Foreground  the app on screen. Runs at the foreground tier; never closed.
//!   Visible     behind, but doing something the user notices or just left:
//!               Home, the agent, an app holding an audio stream, the
//!               microphone or Bluetooth, uploading or still connecting over TCP, and any app
//!               for GRACE_NS after it left the front (to save its state).
//!               Runs.
//!   Cached      behind with no such reason. Still runs for CACHED_RUN_NS, so
//!               a fetch or a save in progress can finish. An app holding a
//!               wake lock (`wakelock 1`, which needs no capability) stays
//!               here and running while Power holds the lock (powerctl.rs
//!               `facts`), so a lock never ranks it above cached apps for
//!               memory.
//!   Frozen      a cached app past that, or any cached app while memory is
//!               low: its threads are suspended, its memory kept. It runs
//!               again the moment it comes back to the front.
//! Home is never frozen, nor closed to make room for another app (only when
//! its own page fault finds nothing else to close). A child process (fork,
//! posix_spawn) takes its state from the app that started it (`inherit`): a
//! child of the app in front or of Home runs and is never closed for another.
//! A frozen app runs no code at all: an answer to a call it is blocked in
//! (a child's exit, a timer's signal, a futex) is held until it thaws, and a
//! call that slipped in before the freeze runs again then (mod.rs `wake`).
//! A Violet Shield freeze owns an app's threads while it lasts: such an app
//! counts as Cached, is never parked or resumed here and is never closed for
//! memory.
//!
//! Memory pressure, from the pool's free pages with hysteresis: Low below
//! twice the launch reserve (64 MiB): background apps hear LOW_MEMORY once
//! and cached apps freeze at once. Critical below half the reserve (16 MiB):
//! the runtime closes a Frozen or Cached app each second until it is out of
//! Critical. A launch, or an app whose page fault finds the pool empty,
//! closes apps on demand (`pick_victim`): a launch or a fault by the app in
//! front, Home or the agent from any class; a fault by an app behind only
//! frozen or cached ones (`fault_victim`), so an app cannot rank itself
//! Visible and evict the user's. Runtime heap short (pipe buffers and the
//! like): the app holding the most of it, whatever its state, else a cached
//! one (`heap_victim`); pipes are capped per pipe and per app (`pipe_room`).
//! Closing is exit status 137, logged with the reason, remembered for
//! `memory`; the app starts again from scratch when opened.

use alloc::string::String;
use alloc::vec::Vec;

/// Full speed after leaving the front, to save state.
pub const GRACE_NS: u64 = 5_000_000_000;
/// Then cached, still running, this long before it is frozen.
pub const CACHED_RUN_NS: u64 = 10_000_000_000;
/// EVENT_LIFECYCLE value: memory is low, free what you can (caches, buffers).
pub const LIFECYCLE_LOW_MEMORY: i32 = 4;
/// Exit status of an app closed for memory (SIGKILL, as Linux's OOM killer).
pub const EXIT_CLOSED: i32 = 137;
/// Closings remembered for `memory`.
pub const KEPT: usize = 8;

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum State {
    Foreground,
    /// Until its first tick (the app in front is made Foreground at once).
    #[default]
    Visible,
    Cached,
    Frozen,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Foreground => "fg",
            State::Visible => "visible",
            State::Cached => "cached",
            State::Frozen => "frozen",
        }
    }
}

/// One app's lifecycle: its state and the threads a freeze suspended (the
/// others were already blocked in a call; their waits are not served while
/// it is frozen).
#[derive(Default)]
pub struct Life {
    pub state: State,
    pub parked: Vec<usize>,
}

/// Whether an app's threads are held, by a Shield freeze (`shield`) or the
/// lifecycle: an answer to a call is kept (Wait::Held), no wait is served
/// and a call that arrives is made again after the thaw (mod.rs `wake`,
/// `defer_call`, check_waiters; syscall.rs `held`).
pub fn held(shield: bool, life: &Life) -> bool {
    shield || life.state == State::Frozen
}

/// Whether a Shield thaw may resume thread `slot` (guard.rs `thaw`): not one
/// the lifecycle parked while the app is still frozen.
pub fn shield_may_resume(life: &Life, slot: usize) -> bool {
    !(life.state == State::Frozen && life.parked.contains(&slot))
}

/// What the runtime knows about an app when deciding its state.
#[derive(Clone, Copy, Debug, Default)]
pub struct Facts {
    pub front: bool,
    pub home: bool,
    /// Audio, microphone or Bluetooth open, or the agent.
    pub reason: bool,
    /// Held by a Violet Shield freeze.
    pub shield: bool,
    /// When it last left the front (or started), ns.
    pub left_ns: u64,
}

/// A child process's facts: its own (an audio stream, a Shield freeze, when
/// it started) and those of `root`, the oldest ancestor still running, so a
/// child of the app in front or of Home keeps running (a reason) and one of
/// a cached app is cached with it.
pub fn inherit(own: Facts, root: &Facts) -> Facts {
    Facts {
        front: false,
        home: false,
        reason: own.reason || root.front || root.home || root.reason,
        shield: own.shield,
        left_ns: own.left_ns.max(root.left_ns),
    }
}

/// The oldest ancestor of `i` still in the table: `parent[n]` is n's
/// parent's index, if it runs. Bounded, so a cycle cannot hang the loop.
pub fn root_of(parent: &[Option<usize>], i: usize) -> usize {
    let mut at = i;
    for _ in 0..parent.len() {
        match parent.get(at).copied().flatten() {
            Some(p) if p != i && p < parent.len() => at = p,
            _ => break,
        }
    }
    at
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug, Default)]
pub enum Pressure {
    #[default]
    Normal,
    Low,
    Critical,
}

pub fn next_state(f: &Facts, now: u64, p: Pressure) -> State {
    if f.front {
        return State::Foreground;
    }
    let away = now.saturating_sub(f.left_ns);
    if f.home || f.reason || away < GRACE_NS {
        return State::Visible;
    }
    if !f.shield && (p >= Pressure::Low || away >= GRACE_NS + CACHED_RUN_NS) {
        State::Frozen
    } else {
        State::Cached
    }
}

/// Pressure from free pool pages; `reserve` is the launch reserve. Leaving a
/// level takes a quarter reserve more than entering it, so it does not flap.
pub fn pressure(free: usize, reserve: usize, was: Pressure) -> Pressure {
    let slack = |level: Pressure| if was >= level { reserve / 4 } else { 0 };
    if free < reserve / 2 + slack(Pressure::Critical) {
        Pressure::Critical
    } else if free < 2 * reserve + slack(Pressure::Low) {
        Pressure::Low
    } else {
        Pressure::Normal
    }
}

/// An app as the killer sees it.
#[derive(Clone, Copy, Debug, Default)]
pub struct Candidate {
    pub state: State,
    /// Never closed: the front app, Home, the caller, the agent, a Shield-held app.
    pub protected: bool,
    /// Settings: closed only after every other cached app, never while Visible.
    pub core: bool,
    pub audio: bool,
    pub used_ns: u64,
    /// Runtime heap it holds (bytes in its pipes), for `heap_victim`.
    pub heap: usize,
}

/// The order apps are closed in: 0 Frozen, 1 Cached, 2 a core app in the
/// background, 3 Visible (with an audio stream last of all). None: never.
pub fn class(c: &Candidate) -> Option<u8> {
    if c.protected || c.state == State::Foreground || (c.core && c.state == State::Visible) {
        return None;
    }
    Some(match (c.core, c.state) {
        (true, _) => 2,
        (_, State::Frozen) => 0,
        (_, State::Cached) => 1,
        _ => 3,
    })
}

/// The app to close: lowest class up to `max_class`, then without audio
/// before with, then least recently used. An index into `apps`.
pub fn pick_victim(apps: &[Option<Candidate>], max_class: u8) -> Option<usize> {
    apps.iter()
        .enumerate()
        .filter_map(|(i, c)| c.as_ref().and_then(|c| class(c).filter(|&k| k <= max_class).map(|k| (i, (k, c.audio, c.used_ns)))))
        .min_by_key(|&(_, key)| key)
        .map(|(i, _)| i)
}

/// A page fault the pool cannot serve: the app to close for it (the
/// faulting app itself is `protected`). `privileged`: it is the app in front,
/// Home, the agent or a child of one, and may close any app behind (up to
/// class 3). Any other app may close only frozen and cached ones; None: it
/// gets no page and is closed itself.
pub fn fault_victim(apps: &[Option<Candidate>], privileged: bool) -> Option<usize> {
    pick_victim(apps, if privileged { 3 } else { 1 })
}

/// Heap an app must hold to be closed for it before cached apps are.
pub const HEAP_HOG: usize = 256 << 10;

/// The runtime heap is short: the unprotected app holding the most of it
/// (at least HEAP_HOG, in any class), else the usual frozen or cached one.
pub fn heap_victim(apps: &[Option<Candidate>]) -> Option<usize> {
    apps.iter()
        .enumerate()
        .filter_map(|(i, c)| c.as_ref().filter(|c| c.heap >= HEAP_HOG && class(c).is_some()).map(|c| (i, c.heap)))
        .max_by_key(|&(_, h)| h)
        .map(|(i, _)| i)
        .or_else(|| pick_victim(apps, 1))
}

/// Bytes one pipe holds at most (Linux's default capacity).
pub const PIPE_CAP: usize = 64 << 10;
/// Past this much in all its pipes, an app's pipes hold one page each.
pub const APP_PIPE_SOFT: usize = 512 << 10;
/// An app's pipes hold no more than this in all (the runtime heap holds them).
pub const APP_PIPE_HARD: usize = 1 << 20;
/// Writes up to this size go into a pipe whole or not at all (POSIX PIPE_BUF).
pub const PIPE_BUF: usize = 4096;

/// How much of a `want`-byte write fits in a pipe holding `in_pipe` bytes,
/// when the writer's pipes hold `app_total` in all. 0: the write waits (or
/// EAGAIN, non-blocking).
pub fn pipe_room(in_pipe: usize, app_total: usize, want: usize) -> usize {
    let cap = if app_total >= APP_PIPE_SOFT { PIPE_BUF } else { PIPE_CAP };
    let room = cap.saturating_sub(in_pipe).min(APP_PIPE_HARD.saturating_sub(app_total));
    if want <= PIPE_BUF && room < want {
        0
    } else {
        room.min(want)
    }
}

/// An app's name as `memory` prints it: letters, digits, '.', '-' and '_'
/// (anything else is '_', at most 32), so a name cannot forge fields.
pub fn clean(name: &str) -> String {
    name.chars().take(32).map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' }).collect()
}

/// How many apps may run at once: the table's `capacity`, the kernel-memory
/// `slices` carved at boot, and what the pool holds: the launch reserve for
/// the app in front plus `per_app` pages for each one behind it.
pub fn app_limit(capacity: usize, slices: usize, app_pages: usize, reserve: usize, per_app: usize) -> usize {
    let by_pool = 1 + app_pages.saturating_sub(reserve) / per_app.max(1);
    capacity.min(slices).min(by_pool)
}

/// An app closed for memory, for `memory` and the log.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Closed {
    pub name: String,
    pub reason: &'static str,
    pub kib: usize,
    pub at_s: u64,
}

/// The runtime's lifecycle book: pressure, when it last looked, recent
/// closings, and the paired agent's keep-alive.
#[derive(Default)]
pub struct Book {
    pub pressure: Pressure,
    pub last_ns: u64,
    pub closed: Vec<Closed>,
    pub total_closed: u32,
    pub agent: Keeper,
}

impl Book {
    pub fn note(&mut self, c: Closed) {
        if self.closed.len() >= KEPT {
            self.closed.remove(0);
        }
        self.closed.push(c);
        self.total_closed = self.total_closed.saturating_add(1);
    }
    /// " closed=N last=name:reason:KiB@s,..." for `memory`.
    pub fn report(&self, out: &mut String) {
        use core::fmt::Write;
        let _ = write!(out, " pressure={} closed={}", ["normal", "low", "critical"][self.pressure as usize], self.total_closed);
        for (n, c) in self.closed.iter().enumerate() {
            let _ = write!(out, "{}{}:{}:{}@{}", if n == 0 { " last=" } else { "," }, clean(&c.name), c.reason.replace(' ', "_"), c.kib, c.at_s);
        }
    }
}

/// Exit status of an app closed because the runtime faulted while working
/// for it (mod.rs `impl contain::Host`, SIGABRT's 128 + 6).
pub const EXIT_RUNTIME_FAULT: i32 = 134;
/// How long the paired agent stays down before it is started again: the
/// first time, the second, the third, and every time after.
pub const KEEP_BACKOFF_NS: [u64; 4] = [2_000_000_000, 5_000_000_000, 15_000_000_000, 60_000_000_000];
/// After a runtime fault, longer than the supervisor's quiet period (10 s,
/// open_recover.h): a start that faults again then counts as a new fault,
/// not the next of three in a row, which would stop every app.
pub const KEEP_AFTER_FAULT_NS: u64 = 15_000_000_000;
/// Starts within KEEP_WINDOW_NS before the agent is left down.
pub const KEEP_STARTS: usize = 4;
pub const KEEP_WINDOW_NS: u64 = 600_000_000_000;
/// Starts after a runtime fault, until it has stayed up a while.
pub const KEEP_FAULT_STARTS: u8 = 2;
/// Warm restarts since boot (contain.rs `recovered`) past which an agent
/// the runtime faulted for is not started again: the supervisor allows 8
/// (OPEN_WARM_TOTAL), and the last ones are kept for every other app.
pub const KEEP_WARM_MAX: u32 = 6;
/// Up this long, the agent gets its tries back.
pub const KEEP_STABLE_NS: u64 = 120_000_000_000;
/// Not wanted when due (unpaired, a swap of it in progress): asked again this much later.
pub const KEEP_RECHECK_NS: u64 = 10_000_000_000;

/// What the runtime knows when the paired agent is down and due (`agent_wanted`).
#[derive(Clone, Copy, Debug)]
pub struct AgentFacts {
    /// Home was started (the phone is up), and the system's own screens are open.
    pub home_tried: bool,
    pub ui_opened: bool,
    /// Another build of the agent is being put in its place (a hot swap or an overlay, pending
    /// or on probation): that one's start is the swap's, not the keeper's.
    pub swapping: bool,
    pub pressure: Pressure,
    /// The runtime's own heap has more than its low mark free.
    pub heap_free: bool,
    /// The store is checking the agent's files (an install or update of it).
    pub checking: bool,
    pub installed: bool,
    pub paired: bool,
}

/// Is the agent to be started again now? mod.rs `keep_agent` asks this, and nothing else
/// decides it: only a paired, installed agent, on a phone that is up with memory to spare,
/// and never in the middle of a swap or a check of it.
pub fn agent_wanted(f: &AgentFacts) -> bool {
    f.home_tried && f.ui_opened && !f.swapping && f.pressure == Pressure::Normal && f.heap_free && !f.checking && f.installed && f.paired
}

/// What the keeper says this second.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Keep {
    Nothing,
    /// Start the agent in the background (behind Home, as at first focus).
    Start,
    /// It ended too often: leave it down until the owner opens it (or a restart).
    GiveUp,
}

/// The paired agent's keep-alive: it runs behind Home for the Mac, so when
/// it ends (its own fault, a runtime fault closing it, a close for memory,
/// a clean exit) it is started again, later each time, and left down when
/// it keeps ending. mod.rs `keep_agent` asks once a second.
#[derive(Default)]
pub struct Keeper {
    /// When it was first seen running this time.
    up_since: Option<u64>,
    /// When it is started again, once it was seen down.
    due: Option<u64>,
    /// It ended last with EXIT_RUNTIME_FAULT.
    fault: bool,
    /// When it was started again, within KEEP_WINDOW_NS.
    starts: Vec<u64>,
    fault_starts: u8,
    gave_up: bool,
}

impl Keeper {
    /// The agent ended with `status` (mod.rs `reap`).
    pub fn ended(&mut self, status: Option<i32>) {
        self.fault = status == Some(EXIT_RUNTIME_FAULT);
    }
    /// The decision at `now`. `wanted` (paired, installed, no swap of it
    /// pending) is asked only while the agent is down and its wait is over:
    /// the pairing is a file bridge call on AArch64. `warm_used`: warm
    /// restarts of the runtime since boot.
    pub fn tick(&mut self, now: u64, running: bool, warm_used: u32, wanted: impl FnOnce() -> bool) -> Keep {
        if running {
            self.due = None;
            self.gave_up = false;
            let up = *self.up_since.get_or_insert(now);
            if now.saturating_sub(up) >= KEEP_STABLE_NS {
                self.starts.clear();
                self.fault_starts = 0;
            }
            return Keep::Nothing;
        }
        self.up_since = None;
        if self.gave_up {
            return Keep::Nothing;
        }
        self.starts.retain(|&t| now.saturating_sub(t) < KEEP_WINDOW_NS);
        let mut wait = KEEP_BACKOFF_NS[self.starts.len().min(KEEP_BACKOFF_NS.len() - 1)];
        if self.fault {
            wait = wait.max(KEEP_AFTER_FAULT_NS);
        }
        let due = *self.due.get_or_insert(now.saturating_add(wait));
        if now < due {
            return Keep::Nothing;
        }
        if !wanted() {
            self.due = Some(now.saturating_add(KEEP_RECHECK_NS));
            return Keep::Nothing;
        }
        self.due = None;
        if self.starts.len() >= KEEP_STARTS || self.fault && (self.fault_starts >= KEEP_FAULT_STARTS || warm_used >= KEEP_WARM_MAX) {
            self.gave_up = true;
            return Keep::GiveUp;
        }
        self.starts.push(now);
        if self.fault {
            self.fault_starts += 1;
        }
        Keep::Start
    }
}

/// Free pool pages as a bitmap, beside the free list, so a page given back
/// while still free, taken while in use, or that was never the apps' (the
/// heap below, the unpacked image above) is caught instead of corrupting
/// memory. Pages carry no owner: a stale give-back after the page was taken
/// again (by another app) is not caught.
pub struct PageMap {
    free: Vec<u32>,
    /// Pages apps may ever hold: [lo, hi).
    lo: usize,
    hi: usize,
}

impl PageMap {
    /// The apps' pages are `managed`, all free at first.
    pub fn new(managed: core::ops::Range<usize>) -> PageMap {
        let mut m = PageMap { free: alloc::vec![0; (managed.end + 31) / 32], lo: managed.start, hi: managed.end };
        for i in managed {
            m.free[i / 32] |= 1 << (i % 32);
        }
        m
    }
    fn managed(&self, i: u32) -> bool {
        (self.lo..self.hi).contains(&(i as usize))
    }
    pub fn is_free(&self, i: u32) -> bool {
        self.managed(i) && self.free[i as usize / 32] & (1 << (i % 32)) != 0
    }
    /// Mark `i` in use; false if it was not free (or is not the apps').
    pub fn take(&mut self, i: u32) -> bool {
        if !self.is_free(i) {
            return false;
        }
        self.free[i as usize / 32] &= !(1 << (i % 32));
        true
    }
    /// Mark `i` free; false if it already was (a double give-back) or is not the apps'.
    pub fn give(&mut self, i: u32) -> bool {
        if !self.managed(i) || self.is_free(i) {
            return false;
        }
        self.free[i as usize / 32] |= 1 << (i % 32);
        true
    }
    /// The top `count` pages leave the apps for good (take_top).
    pub fn retire_top(&mut self, count: usize) {
        self.hi = self.hi.saturating_sub(count).max(self.lo);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const S: u64 = 1_000_000_000;

    fn away(left: u64) -> Facts {
        Facts { left_ns: left, ..Facts::default() }
    }

    #[test]
    fn states_follow_the_policy() {
        let n = Pressure::Normal;
        assert_eq!(next_state(&Facts { front: true, ..away(0) }, 100 * S, n), State::Foreground);
        // Grace, then cached while it may still finish work, then frozen.
        assert_eq!(next_state(&away(10 * S), 14 * S, n), State::Visible);
        assert_eq!(next_state(&away(10 * S), 15 * S, n), State::Cached);
        assert_eq!(next_state(&away(10 * S), 24 * S, n), State::Cached);
        assert_eq!(next_state(&away(10 * S), 25 * S, n), State::Frozen);
        // Low memory freezes a cached app at once, never one in its grace.
        assert_eq!(next_state(&away(10 * S), 15 * S, Pressure::Low), State::Frozen);
        assert_eq!(next_state(&away(10 * S), 12 * S, Pressure::Critical), State::Visible);
        // Home and apps with a reason keep running however long they are behind.
        assert_eq!(next_state(&Facts { home: true, ..away(0) }, 999 * S, Pressure::Critical), State::Visible);
        assert_eq!(next_state(&Facts { reason: true, ..away(0) }, 999 * S, Pressure::Critical), State::Visible);
        // A Shield-held app is never parked here.
        assert_eq!(next_state(&Facts { shield: true, ..away(0) }, 999 * S, Pressure::Critical), State::Cached);
        // A clock that went backwards counts as just left.
        assert_eq!(next_state(&away(50 * S), 10 * S, n), State::Visible);
    }

    #[test]
    fn pressure_has_hysteresis() {
        let r = 512;
        assert_eq!(pressure(5000, r, Pressure::Normal), Pressure::Normal);
        assert_eq!(pressure(1023, r, Pressure::Normal), Pressure::Low);
        assert_eq!(pressure(1024, r, Pressure::Normal), Pressure::Normal);
        // Leaving Low takes 128 pages more.
        assert_eq!(pressure(1100, r, Pressure::Low), Pressure::Low);
        assert_eq!(pressure(1152, r, Pressure::Low), Pressure::Normal);
        assert_eq!(pressure(255, r, Pressure::Low), Pressure::Critical);
        assert_eq!(pressure(300, r, Pressure::Critical), Pressure::Critical);
        assert_eq!(pressure(384, r, Pressure::Critical), Pressure::Low);
        assert_eq!(pressure(0, r, Pressure::Normal), Pressure::Critical);
    }

    fn c(state: State, used: u64) -> Option<Candidate> {
        Some(Candidate { state, used_ns: used, ..Candidate::default() })
    }

    #[test]
    fn victims_in_order() {
        // Frozen before cached before visible; least recently used first.
        let apps = [c(State::Visible, 1), c(State::Cached, 5), c(State::Frozen, 9), c(State::Frozen, 7), None];
        assert_eq!(pick_victim(&apps, 3), Some(3));
        assert_eq!(pick_victim(&apps[..2], 3), Some(1));
        assert_eq!(pick_victim(&apps[..1], 3), Some(0));
        // A proactive pass only closes frozen and cached apps.
        assert_eq!(pick_victim(&apps[..1], 1), None);
        // Audio goes last within its class.
        let music = Some(Candidate { audio: true, ..c(State::Visible, 1).unwrap() });
        assert_eq!(pick_victim(&[music, c(State::Visible, 9)], 3), Some(1));
        assert_eq!(pick_victim(&[music], 3), Some(0));
    }

    #[test]
    fn protected_apps_are_never_closed() {
        let p = |state| Some(Candidate { protected: true, ..c(state, 0).unwrap() });
        let apps = [p(State::Frozen), p(State::Cached), c(State::Foreground, 0), p(State::Visible)];
        assert_eq!(pick_victim(&apps, 3), None);
        // Settings: after every other cached app; never in its grace.
        let settings = |state, used| Some(Candidate { core: true, ..c(state, used).unwrap() });
        assert_eq!(pick_victim(&[settings(State::Frozen, 0), c(State::Cached, 9)], 3), Some(1));
        assert_eq!(pick_victim(&[settings(State::Frozen, 0), c(State::Visible, 9)], 3), Some(0));
        assert_eq!(pick_victim(&[settings(State::Frozen, 0)], 1), None);
        assert_eq!(pick_victim(&[settings(State::Visible, 0)], 3), None);
    }

    #[test]
    fn app_limit_is_the_tightest_bound() {
        // Handset: 4096 pages less a 768-page heap and a 320-page image.
        let surface = 2 * 71;
        assert_eq!(app_limit(12, 6, 3008, 512, surface + 32), 6);
        assert_eq!(app_limit(12, 14, 3008, 512, surface + 32), 12);
        assert_eq!(app_limit(12, 14, 1200, 512, surface + 32), 4);
        assert_eq!(app_limit(12, 14, 100, 512, surface + 32), 1);
        assert_eq!(app_limit(12, 0, 3008, 512, surface + 32), 0);
    }

    #[test]
    fn book_keeps_the_last_closings() {
        let mut b = Book::default();
        for n in 0..10 {
            b.note(Closed { name: alloc::format!("a{}", n), reason: "low memory", kib: 64, at_s: n });
        }
        assert_eq!(b.closed.len(), KEPT);
        assert_eq!(b.closed[0].name, "a2");
        let mut out = String::new();
        b.report(&mut out);
        assert!(out.starts_with(" pressure=normal closed=10 last=a2:low_memory:64@2,a3:"), "{}", out);
    }

    #[test]
    fn children_follow_the_app_that_started_them() {
        // A job started by the app in front runs however long it takes.
        let front = Facts { front: true, left_ns: 0, ..Facts::default() };
        let child = inherit(away(10 * S), &front);
        assert_eq!(next_state(&child, 999 * S, Pressure::Critical), State::Visible);
        assert!(!child.front && !child.home);
        // So does one of Home.
        assert_eq!(next_state(&inherit(away(0), &Facts { home: true, ..away(0) }), 999 * S, Pressure::Low), State::Visible);
        // One of a cached app freezes with it, counted from the later of the two.
        let cached = away(100 * S);
        assert_eq!(next_state(&inherit(away(10 * S), &cached), 104 * S, Pressure::Normal), State::Visible);
        assert_eq!(next_state(&inherit(away(10 * S), &cached), 115 * S, Pressure::Normal), State::Frozen);
        // Its own audio stream is still its own reason.
        assert_eq!(next_state(&inherit(Facts { reason: true, ..away(0) }, &cached), 999 * S, Pressure::Normal), State::Visible);
        // A child's Shield freeze is its own.
        assert!(inherit(Facts { shield: true, ..away(0) }, &front).shield);
        assert!(!inherit(away(0), &Facts { shield: true, ..away(0) }).shield);
    }

    #[test]
    fn root_is_the_oldest_running_ancestor() {
        // 0 started 1, 1 started 2; 3 has no parent; 4 and 5 point at each other.
        let parent = [None, Some(0), Some(1), None, Some(5), Some(4)];
        assert_eq!(root_of(&parent, 2), 0);
        assert_eq!(root_of(&parent, 1), 0);
        assert_eq!(root_of(&parent, 0), 0);
        assert_eq!(root_of(&parent, 3), 3);
        let r = root_of(&parent, 4);
        assert!(r == 4 || r == 5);
        assert_eq!(root_of(&[Some(0)], 0), 0);
        assert_eq!(root_of(&[Some(7)], 0), 0, "a parent outside the table is no parent");
    }

    #[test]
    fn a_background_fault_cannot_evict_visible_apps() {
        // The faulting app (protected) is a background app keeping itself
        // Visible with a TCP send and an audio fd; the others are the user's.
        let me = Some(Candidate { protected: true, audio: true, ..c(State::Visible, 99).unwrap() });
        let music = Some(Candidate { audio: true, ..c(State::Visible, 1).unwrap() });
        let settings = Some(Candidate { core: true, ..c(State::Cached, 2).unwrap() });
        let apps = [me, music, settings, c(State::Visible, 3), c(State::Cached, 4), c(State::Frozen, 5)];
        assert_eq!(fault_victim(&apps, false), Some(5));
        assert_eq!(fault_victim(&[me, music, settings, c(State::Visible, 3), c(State::Cached, 4)], false), Some(4));
        // Nothing frozen or cached left: it is closed itself, not Settings,
        // a Visible app or the music player.
        assert_eq!(fault_victim(&[me, music, settings, c(State::Visible, 3)], false), None);
        // The app in front (or Home, the agent) may close any of them.
        assert_eq!(fault_victim(&[me, music, settings, c(State::Visible, 3)], true), Some(2));
        assert_eq!(fault_victim(&[me, music, c(State::Visible, 3)], true), Some(2));
        assert_eq!(fault_victim(&[me, music], true), Some(1));
    }

    #[test]
    fn the_heap_hog_goes_first() {
        let hog = |state, heap| Some(Candidate { heap, ..c(state, 50).unwrap() });
        // A Visible app holding megabytes of pipe data, before an innocent cached one.
        let apps = [c(State::Cached, 1), hog(State::Visible, 3 << 20), hog(State::Visible, 1 << 20), c(State::Frozen, 2)];
        assert_eq!(heap_victim(&apps), Some(1));
        // Below HEAP_HOG nobody is a hog: the usual frozen-then-cached order.
        assert_eq!(heap_victim(&[c(State::Cached, 1), hog(State::Visible, HEAP_HOG - 1), c(State::Frozen, 2)]), Some(2));
        assert_eq!(heap_victim(&[hog(State::Visible, HEAP_HOG - 1)]), None);
        // Never the app in front, Home or a protected app, however much it holds.
        let fg = hog(State::Foreground, 8 << 20);
        let home = Some(Candidate { protected: true, ..hog(State::Visible, 8 << 20).unwrap() });
        assert_eq!(heap_victim(&[fg, home]), None);
        assert_eq!(heap_victim(&[fg, home, c(State::Cached, 1)]), Some(2));
    }

    #[test]
    fn pipes_are_bounded() {
        assert_eq!(pipe_room(0, 0, 10 << 20), PIPE_CAP, "a huge write takes what fits");
        assert_eq!(pipe_room(PIPE_CAP - 10, 0, 100), 0, "a small write goes whole or waits");
        assert_eq!(pipe_room(PIPE_CAP - 10, 0, 8192), 10);
        assert_eq!(pipe_room(PIPE_CAP, 0, 1), 0);
        assert_eq!(pipe_room(0, 0, 0), 0);
        // Past the soft limit a pipe holds one page; at the hard limit nothing.
        assert_eq!(pipe_room(0, APP_PIPE_SOFT, 1 << 20), PIPE_BUF);
        assert_eq!(pipe_room(100, APP_PIPE_SOFT, 1 << 20), PIPE_BUF - 100);
        assert_eq!(pipe_room(0, APP_PIPE_HARD - 100, 8192), 100);
        assert_eq!(pipe_room(0, APP_PIPE_HARD - 100, 200), 0);
        assert_eq!(pipe_room(0, APP_PIPE_HARD, 1), 0);
        assert_eq!(pipe_room(0, APP_PIPE_HARD + 5, 1), 0);
        // So one app holds at most APP_PIPE_HARD however many pipes it fills.
        let (mut total, mut pipes) = (0, 0);
        while pipes < 2000 {
            let n = pipe_room(0, total, 1 << 20);
            if n == 0 { break; }
            total += n;
            pipes += 1;
        }
        assert!(total <= APP_PIPE_HARD, "{}", total);
    }

    #[test]
    fn names_cannot_forge_report_fields() {
        assert_eq!(clean("music"), "music");
        assert_eq!(clean("a b=1:x,y"), "a_b_1_x_y");
        assert_eq!(clean(&"x".repeat(100)).len(), 32);
        let mut b = Book::default();
        b.note(Closed { name: alloc::format!("evil cache=1 x"), reason: "low memory", kib: 1, at_s: 0 });
        let mut out = String::new();
        b.report(&mut out);
        assert_eq!(out, " pressure=normal closed=1 last=evil_cache_1_x:low_memory:1@0");
    }

    #[test]
    fn a_frozen_app_is_held_until_it_thaws() {
        let mut life = Life::default();
        assert!(!held(false, &life));
        assert!(held(true, &life), "a Shield freeze holds it");
        // The lifecycle parks threads 0 and 2 (1 was blocked in a call).
        life = Life { state: State::Frozen, parked: alloc::vec![0, 2] };
        assert!(held(false, &life), "a timer's signal or a child's exit must not answer it");
        // A Shield freeze and thaw within one lifecycle second: the threads
        // the lifecycle parked stay parked; any other the Shield suspended runs.
        assert!(!shield_may_resume(&life, 0) && !shield_may_resume(&life, 2));
        assert!(shield_may_resume(&life, 1));
        // Once the lifecycle let it go (Cached, Visible, in front) the Shield may resume all.
        life.state = State::Cached;
        assert!(shield_may_resume(&life, 0) && !held(false, &life));
    }

    #[test]
    fn a_new_app_is_not_reported_in_front() {
        assert_eq!(Life::default().state, State::Visible);
    }

    /// One second of the runtime's tick: what the keeper says, with the agent
    /// `running` or not and `wanted` (paired, installed, no swap) or not.
    fn keep(k: &mut Keeper, at: u64, running: bool, wanted: bool) -> Keep {
        k.tick(at, running, 0, || wanted)
    }
    /// The first second from `from` on at which the keeper starts the agent (within `limit` s).
    fn next_start(k: &mut Keeper, from: u64, limit: u64) -> Option<u64> {
        (from..from + limit).find(|&s| keep(k, s * S, false, true) == Keep::Start)
    }

    /// Each fact alone keeps the agent down, and all of them together start it.
    #[test]
    fn the_agent_is_started_again_only_when_every_fact_allows_it() {
        let all = AgentFacts { home_tried: true, ui_opened: true, swapping: false, pressure: Pressure::Normal, heap_free: true, checking: false, installed: true, paired: true };
        assert!(agent_wanted(&all));
        let not: [(&str, AgentFacts); 9] = [
            ("before Home was started", AgentFacts { home_tried: false, ..all }),
            ("before the system's screens are open", AgentFacts { ui_opened: false, ..all }),
            ("in the middle of a swap of the agent", AgentFacts { swapping: true, ..all }),
            ("with app memory low", AgentFacts { pressure: Pressure::Low, ..all }),
            ("with app memory critical", AgentFacts { pressure: Pressure::Critical, ..all }),
            ("with the runtime's heap low", AgentFacts { heap_free: false, ..all }),
            ("while the store checks it", AgentFacts { checking: true, ..all }),
            ("when it is not installed", AgentFacts { installed: false, ..all }),
            ("when no Mac is paired", AgentFacts { paired: false, ..all }),
        ];
        for (when, facts) in &not {
            assert!(!agent_wanted(facts), "started {when}");
        }
        // A keeper asked with them starts the agent, or does not.
        let mut k = Keeper::default();
        k.ended(Some(139));
        assert!((0..30).all(|s| k.tick(s * S, false, 0, || agent_wanted(&not[2].1)) == Keep::Nothing));
        assert!((30..60).any(|s| k.tick(s * S, false, 0, || agent_wanted(&all)) == Keep::Start));
    }

    /// mod.rs is not built for a host, so what it does with the keeper is read from its
    /// source: every second's tick asks it, a reaped agent is told to it, the decision is
    /// `agent_wanted`'s with every fact filled in, and a command Home left for the agent that
    /// ended is gone before its successor starts (a stale "talk" would open the microphone).
    #[test]
    fn the_runtime_asks_the_keeper_and_decides_by_agent_wanted() {
        let source = include_str!("mod.rs");
        let from = |what: &str| &source[source.find(what).unwrap_or_else(|| panic!("mod.rs has no `{what}`"))..];
        let upto = |text: &'static str, what: &str| &text[..text.find(what).unwrap_or_else(|| panic!("no `{what}` after it"))];
        // (the tick: after pressure is known, once a second)
        let tick = upto(from("fn lifecycle_tick("), "\n    fn keep_agent(");
        assert!(tick.contains("self.keep_agent(now);"), "the tick no longer asks the keeper");
        // (reap: the agent's end is the keeper's to know)
        let reap = from("// The paired agent is started again behind Home (`keep_agent`).");
        assert!(upto(reap, "\n        }").contains("self.life.agent.ended(app.exit_code);"), "a reaped agent is not told to the keeper");
        let keep = upto(from("\n    fn keep_agent("), "\n    fn update_pressure(");
        let facts = upto(&keep[keep.find("lifecycle::agent_wanted(").expect("keep_agent decides by itself again")..], "self.life.agent = keep;");
        for fact in ["home_tried: self.home_tried", "ui_opened: trusted_ui::opened()", "swapping,", "pressure: self.life.pressure", "heap_free: heap::HEAP.stats().1 >= heap::LOW_BYTES",
            "checking: self.store.checking(\"agent\").is_some()", "installed: self.fs.stat(appstore::INSTALLER).is_some()", "paired: self.agent_paired()"] {
            assert!(facts.contains(fact), "keep_agent does not say `{fact}`");
        }
        for swap in ["self.hotswap.pending", "self.hotswap.probation", "self.overlay.pending", "self.overlay.probation"] {
            assert!(keep.contains(swap), "a swap through `{swap}` is not seen");
        }
        let start = &keep[keep.find("lifecycle::Keep::Start =>").expect("Start")..];
        let (forget, launch) = (start.find("self.ephemeral_settings.remove(\"agent.cmd\");"), start.find("self.launch(appstore::INSTALLER"));
        assert!(forget.is_some() && forget < launch, "the agent that starts hears a command left for the one that ended");
    }

    #[test]
    fn the_paired_agent_is_started_again_with_backoff() {
        let mut k = Keeper::default();
        assert_eq!(keep(&mut k, 0, true, true), Keep::Nothing);
        // It ends (an app fault, a clean exit): again after 2 s, then 5, 15 and 60.
        k.ended(Some(139));
        assert_eq!(next_start(&mut k, 10, 100), Some(12));
        for (died, wait) in [(13, 5), (20, 15), (40, 60)] {
            assert_eq!(keep(&mut k, (died - 1) * S, true, true), Keep::Nothing);
            k.ended(Some(0));
            assert_eq!(next_start(&mut k, died, 200), Some(died + wait), "after a death at {} s", died);
        }
    }

    /// A keeper that started the agent KEEP_STARTS times in its first two minutes.
    fn looping() -> Keeper {
        let mut k = Keeper::default();
        let mut at = 0;
        for _ in 0..KEEP_STARTS {
            k.ended(Some(139));
            at = next_start(&mut k, at, 100).expect("started again") + 1;
        }
        assert!(at < 120);
        k
    }

    #[test]
    fn a_crash_loop_is_left_down_until_the_agent_is_opened() {
        let mut k = Keeper::default();
        let mut at = 0;
        for _ in 0..KEEP_STARTS {
            k.ended(Some(139));
            at = next_start(&mut k, at, 100).expect("started again");
            at += 1;
        }
        // The fifth death within ten minutes: given up once, then nothing.
        k.ended(Some(139));
        let gave = (at..at + 100).find(|&s| keep(&mut k, s * S, false, true) != Keep::Nothing).expect("an answer");
        assert_eq!(keep(&mut k, gave * S, false, true), Keep::Nothing, "given up once");
        assert_eq!(next_start(&mut k, gave + 1, 3600), None, "started again after giving up");
        // The owner opens it within those ten minutes; it ends soon after: still down.
        let mut k = looping();
        assert_eq!(keep(&mut k, 200 * S, true, true), Keep::Nothing);
        k.ended(Some(139));
        assert!((201..400).all(|s| keep(&mut k, s * S, false, true) != Keep::Start));
        // Opened again once the ten minutes are over, it is looked after again.
        assert_eq!(keep(&mut k, 900 * S, true, true), Keep::Nothing);
        k.ended(Some(139));
        assert_eq!(next_start(&mut k, 901, 100), Some(903));
    }

    #[test]
    fn an_agent_that_stays_up_gets_its_tries_back() {
        let mut k = Keeper::default();
        let mut at = 0;
        for _ in 0..KEEP_STARTS {
            k.ended(Some(139));
            at = next_start(&mut k, at, 100).expect("started again") + 1;
        }
        // Up two minutes: the count starts over.
        for s in at..at + KEEP_STABLE_NS / S + 1 {
            assert_eq!(keep(&mut k, s * S, true, true), Keep::Nothing);
        }
        at += KEEP_STABLE_NS / S + 1;
        k.ended(Some(139));
        assert_eq!(next_start(&mut k, at, 100), Some(at + 2), "the backoff starts over too");
    }

    #[test]
    fn the_keeper_waits_out_the_supervisors_quiet_period_after_a_runtime_fault() {
        let mut k = Keeper::default();
        // Closed by a fault in the runtime (134): not within the supervisor's
        // 10 s, so a repeat fault does not count as one of three in a row.
        k.ended(Some(EXIT_RUNTIME_FAULT));
        let first = next_start(&mut k, 0, 100).expect("started again");
        assert!(first * S > 10 * S, "{} s", first);
        k.ended(Some(EXIT_RUNTIME_FAULT));
        let second = next_start(&mut k, first + 1, 100).expect("a second try");
        assert!((second - first - 1) * S > 10 * S);
        // A third runtime fault: two tries are enough, it stays down.
        k.ended(Some(EXIT_RUNTIME_FAULT));
        assert_eq!(next_start(&mut k, second + 1, 3600), None);
        // Nor after a fault when the boot's warm restarts are nearly used up.
        let mut k = Keeper::default();
        k.ended(Some(EXIT_RUNTIME_FAULT));
        assert!((0..100).all(|s| k.tick(s * S, false, KEEP_WARM_MAX, || true) != Keep::Start));
        // A clean exit is still started again then (it faulted nothing).
        let mut k = Keeper::default();
        k.ended(Some(0));
        assert!((0..100).any(|s| k.tick(s * S, false, KEEP_WARM_MAX, || true) == Keep::Start));
    }

    #[test]
    fn the_keeper_starts_nothing_unwanted_and_asks_only_when_due() {
        // Unpaired, not installed, or an agent swap pending: never started.
        let mut k = Keeper::default();
        k.ended(Some(0));
        assert!((0..600).all(|s| keep(&mut k, s * S, false, false) == Keep::Nothing));
        // Wanted again (the swap is over): started soon after.
        assert!(next_start(&mut k, 600, KEEP_RECHECK_NS / S + 1).is_some());
        // While it runs the question (a file bridge call for the pairing) is never asked.
        let mut asked = 0;
        for s in 700..800 {
            assert_eq!(k.tick(s * S, true, 0, || { asked += 1; true }), Keep::Nothing);
        }
        assert_eq!(asked, 0);
        // Down, it is asked once when the wait is over, not every second.
        k.ended(Some(0));
        for s in 800..860 {
            k.tick(s * S, false, 0, || { asked += 1; false });
        }
        assert!(asked >= 1 && asked <= 60 / (KEEP_RECHECK_NS / S) + 1, "asked {} times", asked);
    }

    #[test]
    fn page_map_catches_double_frees() {
        let mut m = PageMap::new(10..100);
        assert!(!m.is_free(9) && m.is_free(10) && m.is_free(99) && !m.is_free(100));
        assert!(m.take(50));
        assert!(!m.take(50), "taken twice");
        assert!(m.give(50));
        assert!(!m.give(50), "given back twice");
        assert!(!m.give(100) && !m.take(100) && !m.give(5000) && !m.take(5000));
        // A heap page was never the apps': giving it back is refused.
        assert!(!m.give(3) && !m.take(3));
        // The image's pages at the top leave for good.
        assert!(m.take(95));
        m.retire_top(10);
        assert!(!m.give(95) && !m.is_free(99) && m.is_free(89));
    }
}
