//! Waiting on core 0, where the Open Runtime and the services it calls run
//! at 150 (supervisor.c OPEN_EVENT_PRIORITY) above Storage, Radio, USB
//! Diagnostics, Runtime and the supervisor at 100. The handset (claude/
//! gaps3-bt, November 29, 2026) stopped answering USB for an hour after
//! request 0x6c timed out, while the Open Runtime's loop, through Display,
//! kept Touch kicking the SoC watchdog.
//!
//! - The Bluetooth service's seed (services/bluetooth/seed.rs) against a
//!   model of the kernel's fixed-priority scheduler: a yield reaches only
//!   threads of the yielder's priority, so a gather at 150 held the whole
//!   priority-100 tier off the core (and gathered no jitter from it), at
//!   start and again inside a request whenever the generator was unseeded.
//!   At 100 a thread that never blocks costs each yield a whole timeslice
//!   (the handset kernel is not MCS): a whole gather took minutes, with the
//!   Open Runtime waiting for it; now one part takes at most
//!   seed::BUDGET_MS and the parts' credit adds up.
//! - The watchdog's gate (platform/sel4/include/watchdog_gate.h) against a
//!   model of the watchdog chain: with the supervisor's loop stopped, the
//!   chain alone kept the phone from resetting; the supervisor's heartbeat
//!   gate turns that into a reset. And the first boot after userdata is
//!   claimed, when Storage takes minutes before it serves: the supervisor's
//!   loop no longer waits in a call to it (supervisor.c storage_call), so
//!   the gate never closes on a healthy start.
use crate::btservice::seed::{self, Cpu, Seeder};
use crate::open::entropy::{self, Drbg};
use crate::ota::Mark;

/// The handset kernel's scheduler (build/sel4/moto-aarch64/kernel
/// gen_config.h): not MCS, a 2 ms timer tick, timeslices of 5 ticks.
const TICK_NS: u64 = 2_000_000;
const TIMESLICE_TICKS: u64 = 5;

/// Core 0 as the kernel schedules it (fixed priorities, round robin within
/// one, no MCS): the thread under test yields at `priority`; each other
/// thread that is ready at that priority or above then runs one turn (one
/// above it would have preempted already), one below it does not run. A
/// thread that never blocks (`hog`) runs until its timeslice ends at a
/// timer tick, 5 ticks on; one that sometimes blocks (`jitter_ms`) runs
/// between 1 ms and a timeslice.
struct Core0 {
    now_ns: u64,
    priority: u32,
    refuse: bool,
    others: Vec<Other>,
    lcg: u64,
    /// Yields made, by the priority they were made at.
    yields: std::collections::BTreeMap<u32, u32>,
}
struct Other {
    name: &'static str,
    priority: u32,
    /// Always ready (a service with work queued, USB Diagnostics' spin
    /// after traffic), else ready with `pending` turns of work.
    busy: bool,
    /// Never blocks: each turn is a whole timeslice.
    hog: bool,
    /// Blocks after a turn of 1 ms up to a timeslice.
    jitter_ms: bool,
    pending: u32,
    turns: u32,
    /// When its last pending turn ran.
    done_ns: Option<u64>,
}
/// A seL4_Yield's cost; and a turn's, between these.
const YIELD_NS: u64 = 300;
const TURN_NS: (u64, u64) = (20_000, 120_000);

impl Core0 {
    fn new(others: Vec<Other>) -> Core0 {
        Core0 { now_ns: 1_000_000_000, priority: seed::SERVING, refuse: false, others, lcg: 0x2545_f491, yields: Default::default() }
    }
    fn other(&self, name: &str) -> &Other {
        self.others.iter().find(|o| o.name == name).unwrap()
    }
    fn at(&self, priority: u32) -> u32 {
        self.yields.get(&priority).copied().unwrap_or(0)
    }
}
fn service(name: &'static str, pending: u32) -> Other {
    Other { name, priority: 100, busy: false, hog: false, jitter_ms: false, pending, turns: 0, done_ns: None }
}
fn busy(name: &'static str) -> Other {
    Other { name, priority: 100, busy: true, hog: false, jitter_ms: false, pending: 0, turns: 0, done_ns: None }
}
/// A priority-100 thread that never blocks (a driver spinning on a register).
fn hog(name: &'static str) -> Other {
    Other { hog: true, ..busy(name) }
}
/// One that runs for a millisecond up to a timeslice, then waits.
fn worker(name: &'static str) -> Other {
    Other { jitter_ms: true, ..busy(name) }
}
impl Cpu for Core0 {
    fn set_priority(&mut self, priority: u32) -> bool {
        if self.refuse {
            return false;
        }
        self.priority = priority;
        true
    }
    fn yield_now(&mut self) {
        *self.yields.entry(self.priority).or_default() += 1;
        self.now_ns += YIELD_NS;
        for i in 0..self.others.len() {
            let o = &self.others[i];
            if o.priority < self.priority || !(o.busy || o.pending > 0) {
                continue;
            }
            let (hog, jitter) = (o.hog, o.jitter_ms);
            self.lcg = self.lcg.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let r = self.lcg >> 33;
            if hog {
                // To the end of its timeslice, at a timer tick.
                self.now_ns = (self.now_ns / TICK_NS + TIMESLICE_TICKS) * TICK_NS;
            } else if jitter {
                self.now_ns += 1_000_000 + r % (TIMESLICE_TICKS * TICK_NS - 1_000_000);
            } else {
                self.now_ns += TURN_NS.0 + r % (TURN_NS.1 - TURN_NS.0);
            }
            let now = self.now_ns;
            let o = &mut self.others[i];
            o.turns += 1;
            if o.pending > 0 {
                o.pending -= 1;
                if o.pending == 0 {
                    o.done_ns = Some(now);
                }
            }
        }
    }
    fn counter(&mut self) -> u32 {
        // The handset's generic timer: 13 MHz.
        (self.now_ns * 13 / 1000) as u32
    }
    fn now_ms(&mut self) -> u64 {
        self.now_ns / 1_000_000
    }
}

fn drbg() -> Drbg {
    Drbg::new(crate::open::sha256)
}

extern "C" {
    fn violet_fogona_usb_priority(timekeeper_ready: u32, polling_priority: u32) -> u32;
    fn violet_fogona_trial_watchdog(w: *mut TrialWatchdog, now: u64, second: u64, on_trial: bool, mark: u32) -> i32;
}

/// targets/moto-g-play-2024/trial_watchdog.h.
#[repr(C)]
#[derive(Default)]
struct TrialWatchdog {
    first: u64,
    trial: bool,
    late: bool,
}

/// One start of the Moto G Play as its AP watchdog sees it, second by
/// second: `alive` is whether the supervisor's health check runs then,
/// `on_trial` what Storage's page or the loader says, `mark` the last answer
/// to a mark request (0 none, 1 or 2 marked, 3 refused, 4 a try that is held). Returns when the phone resets (30 s after the last
/// service), and whether the watchdog was switched off.
pub fn fogona_start(seconds: u64, alive: impl Fn(u64) -> bool, on_trial: impl Fn(u64) -> bool, mark: impl Fn(u64) -> u32) -> (Option<u64>, bool) {
    const HZ: u64 = 19_200_000;
    let (mut w, mut served) = (TrialWatchdog::default(), 0);
    for s in 0..seconds {
        if s - served >= 30 {
            return (Some(s), false);
        }
        if alive(s) {
            match unsafe { violet_fogona_trial_watchdog(&mut w, (s + 1) * HZ, HZ, on_trial(s), mark(s)) } {
                0 => served = s,
                1 => return (None, true),
                2 => {}
                other => panic!("{other}"),
            }
        }
    }
    (None, false)
}

#[test]
fn fogona_resets_a_start_that_stops_or_a_trial_that_never_becomes_healthy() {
    let (hour, always, never, unasked) = (3600, |_| true, |_| false, |_| 0);
    let after = |second: u64, answer: u32| move |s| if s >= second { answer } else { 0 };
    // A healthy start: asked after 20 s, marked (or marked before), off for good.
    for (trial, answer) in [(true, 2), (false, 1)] {
        assert_eq!(fogona_start(hour, always, |_| trial, after(20, answer)), (None, true));
    }
    // A try that has run as well is not marked, and has no limit either; before that it is a trial.
    assert_eq!(fogona_start(24 * hour, always, always, after(20, 4)), (None, true));
    assert_eq!(fogona_start(hour, |s| s < 12, always, after(20, 4)), (Some(41), false));
    // A refused mark leaves a RAM trial's image alone. A known trial has a
    // failed disk then: the timer stays on while the request is repeated,
    // and one that never succeeds ends at the limit.
    assert_eq!(fogona_start(hour, always, never, after(20, 3)), (None, true));
    assert_eq!(fogona_start(hour, always, always, |s| if s < 60 { after(20, 3)(s) } else { 2 }), (None, true));
    assert_eq!(fogona_start(hour, |s| s < 22, always, after(20, 3)), (Some(51), false));
    let (reset, off) = fogona_start(hour, always, always, after(20, 3));
    assert!(!off && reset.is_some_and(|s| (900..=931).contains(&s)), "{reset:?}");
    // The supervisor stops, from the first second or later, in any slot.
    assert_eq!(fogona_start(hour, never, never, unasked), (Some(30), false));
    assert_eq!(fogona_start(hour, |s| s < 12, never, unasked), (Some(41), false));
    // Storage busy for minutes before it serves: no reset on a trial, and a
    // proven slot or a RAM trial has no limit at all.
    assert_eq!(fogona_start(hour, always, |s| s >= 2, after(400, 2)), (None, true));
    assert_eq!(fogona_start(24 * hour, always, never, unasked), (None, false));
    // A trial that never gets there: 15 minutes, then the bite.
    let (reset, off) = fogona_start(hour, always, |s| s >= 2, unasked);
    assert!(!off && reset.is_some_and(|s| (900..=931).contains(&s)), "{reset:?}");
    // The same when its components start again every 25 s, each time with a
    // fresh Storage page that does not say "trial" for the first seconds.
    let (reset, off) = fogona_start(hour, always, |s| s % 25 >= 5, unasked);
    assert!(!off && reset.is_some_and(|s| (900..=931).contains(&s)), "{reset:?}");

    // The shipped sources: the loop serves it before anything that can wait,
    // and Storage says "trial" before its long work, in the agreed word.
    let sup = std::fs::read_to_string("system/supervisor/supervisor.c").unwrap();
    let check = &sup[sup.find("      if (!badge) {").unwrap()..];
    assert!(check.find("fogona_watchdog_tick();").unwrap() < check.find("stalled(limit)").unwrap());
    let storage = std::fs::read_to_string("services/storage/storage.rs").unwrap();
    let task = &storage[storage.find("pub extern \"C\" fn storage_task()").unwrap()..];
    let says = task.find("READY_PAGE.add(7).write_volatile(ON_TRIAL)").unwrap();
    assert!(task.find("Disk::open_checked()").unwrap() < says && says < task.find("adopt_userdata()").unwrap());
    let header = std::fs::read_to_string("targets/moto-g-play-2024/trial_watchdog.h").unwrap();
    assert!(header.contains("TRIAL_WORD = 7, TRIAL_MARK = 0x41495254") && storage.contains("const ON_TRIAL: u32 = 0x4149_5254;"));
}

#[test]
fn fogona_usb_without_the_timekeeper_lets_the_supervisor_and_services_run() {
    // Timer probe/resource failure and VIOLET_TIMEKEEPER=0 all leave USB
    // polling with seL4_Yield. A priority-160 poller would starve this tier.
    let mut core = Core0::new(vec![service("supervisor", 1), service("storage", 2), busy("runtime-lane")]);
    core.set_priority(unsafe { violet_fogona_usb_priority(0, 100) });
    for _ in 0..3 {
        core.yield_now();
    }
    for name in ["supervisor", "storage"] {
        assert!(core.other(name).done_ns.is_some(), "{name} starved by USB polling");
    }
    assert_eq!(core.other("runtime-lane").turns, 3);
}

#[test]
fn fogona_usb_with_the_timekeeper_preempts_busy_services_until_it_blocks() {
    let mut core = Core0::new(vec![Other { priority: 150, ..hog("open-runtime") }]);
    core.set_priority(unsafe { violet_fogona_usb_priority(1, 100) });
    core.yield_now();
    assert_eq!(core.other("open-runtime").turns, 0, "USB must keep its low-latency priority when it can block");
    assert!(core.priority < 255, "the timekeeper must still preempt USB");
}

#[test]
fn the_bluetooth_seed_lets_the_services_on_its_core_run_and_gathers_their_jitter() {
    // At start: USB Diagnostics has the host's 0x6c to pass on, the
    // supervisor to answer it, Storage a request, Runtime's lane work queued.
    let mut core = Core0::new(vec![service("usb-diagnostics", 3), service("supervisor", 1), service("storage", 2), busy("runtime-lane")]);
    let start = core.now_ns;
    let mut d = drbg();
    let mut s = Seeder::new();
    assert!(s.ensure(&mut d, &mut core), "seeded from the services' timing");
    // Every yield at the services' priority, none at the one it serves at.
    assert_eq!(core.at(seed::SERVING), 0, "a yield at 150 reaches none of the services on core 0");
    assert!(core.at(seed::GATHERING) > 0);
    assert_eq!(core.priority, seed::SERVING, "back at its own priority to serve");
    // The services' work was done while it gathered, within a few of its
    // yields, not after it: the host's request is answered in time (moto_package.c: 3 s).
    for name in ["usb-diagnostics", "supervisor", "storage"] {
        let done = core.other(name).done_ns.unwrap_or_else(|| panic!("{name} never ran during the seed"));
        assert!(done - start < 1_000_000, "{name} waited {} us for the seed", (done - start) / 1000);
    }
    assert!(core.other("runtime-lane").turns > 0);
    // Seeded: no further gather, not even from a request.
    let yields = core.at(seed::GATHERING);
    let mut out = [0u8; 16];
    assert!(s.ensure(&mut d, &mut core) && d.fill(&mut out));
    assert_eq!(core.at(seed::GATHERING), yields);
    assert_eq!(s.gathers, 1);
    // The shipped process seeds through seed.rs, nowhere else.
    let process = std::fs::read_to_string("services/bluetooth/process.rs").unwrap();
    assert!(!process.contains("entropy::gather"), "process.rs gathers only through seed.rs");
    assert!(process.contains("(*core::ptr::addr_of_mut!(SEEDER)).ensure(drbg(), &mut Core)"));
    let sup = std::fs::read_to_string("system/supervisor/supervisor.c").unwrap();
    assert!(sup.contains("check(seL4_TCB_SetMCPriority(procs[BT].task.thread, seL4_CapInitThreadTCB, OPEN_EVENT_PRIORITY));"));
    assert!(sup.contains("check(seL4_CNode_Copy(procs[BT].task.caps, BT_SLOT_TCB, CAP_BITS, seL4_CapInitThreadCNode,"));
}

#[test]
fn an_unseeded_bluetooth_service_gathers_at_most_every_retry_ms() {
    // Nothing else to run: every yield returns at once, a constant step,
    // which entropy.rs credits with nothing. The generator stays unseeded.
    let mut core = Core0::new(vec![]);
    let mut d = drbg();
    let mut s = Seeder::new();
    assert!(!s.ensure(&mut d, &mut core));
    let first = core.at(seed::GATHERING);
    assert_eq!(first, entropy::MAX_SAMPLES, "one bounded gather");
    assert_eq!(core.at(seed::SERVING), 0);
    // The Open Runtime calls the service on every pass it ticks
    // (runtime/open/bluetooth.rs `poll`): 16 ms apart for a few seconds,
    // and the service tries after each answer (process.rs). Each try
    // returns at once within RETRY_MS of the last part.
    for _ in 0..(seed::RETRY_MS / 16 - 1) {
        core.now_ns += 16_000_000;
        assert!(!s.ensure(&mut d, &mut core));
    }
    assert_eq!(core.at(seed::GATHERING), first, "no gather within RETRY_MS");
    // Then one more try, below the services again.
    core.now_ns += 32_000_000;
    assert!(!s.ensure(&mut d, &mut core));
    assert_eq!((core.at(seed::GATHERING), core.at(seed::SERVING), s.gathers), (2 * first, 0, 2));
}

#[test]
fn a_bluetooth_service_that_cannot_step_down_does_not_gather_at_150() {
    let mut core = Core0::new(vec![service("usb-diagnostics", 3)]);
    core.refuse = true;
    let mut d = drbg();
    assert!(!Seeder::new().ensure(&mut d, &mut core));
    assert!(core.yields.is_empty(), "no yield at all: {:?}", core.yields);
    assert!(!d.seeded());
}

/// The service's loop as process.rs runs it: the Open Runtime calls every
/// 16 ms (its pass); the service answers, then tries its seed (seed.rs).
/// The Open Runtime's next call waits for that try. For `seconds`: the
/// longest the Open Runtime waited for one call (ms), and the tries' lengths.
fn serve(core: &mut Core0, d: &mut Drbg, s: &mut Seeder, seconds: u64) -> (u64, Vec<u64>) {
    let end = core.now_ns + seconds * 1_000_000_000;
    let (mut longest, mut parts) = (0, Vec::new());
    let mut call_ns = core.now_ns;
    loop {
        // The call is taken once the service is back in its receive.
        longest = longest.max(core.now_ns.saturating_sub(call_ns) / 1_000_000);
        core.now_ns = core.now_ns.max(call_ns);
        let answered = core.now_ns;
        if answered >= end {
            break;
        }
        let gathers = s.gathers;
        s.ensure(d, core);
        if s.gathers != gathers {
            parts.push((core.now_ns - answered) / 1_000_000);
        }
        call_ns = answered + 16_000_000;
    }
    (longest, parts)
}

#[test]
fn a_thread_that_never_blocks_holds_the_open_runtime_for_one_part_at_most() {
    // At 100, beside the service: Radio's worker spinning on a register
    // (never blocks), and the usual services. Not MCS: every yield gives the
    // spinner its whole 10 ms timeslice, a step the same every time, which
    // entropy.rs credits with nothing. Before, the gather ran its 32768
    // samples in one go: 330 s at the services' priority, the Open Runtime
    // waiting in btlink::boot() (or in its request) all that time, and with
    // it the watchdog's kicks through Display and Touch.
    let mut core = Core0::new(vec![hog("radio-spin"), service("usb-diagnostics", 3), service("storage", 2)]);
    let mut d = drbg();
    let mut s = Seeder::new();
    let (longest, parts) = serve(&mut core, &mut d, &mut s, 60);
    let slice_ms = TIMESLICE_TICKS * TICK_NS / 1_000_000;
    assert!(longest <= seed::BUDGET_MS + slice_ms + 1, "the Open Runtime waited {longest} ms for one call");
    assert!(parts.iter().all(|&p| p <= seed::BUDGET_MS + slice_ms), "{parts:?}");
    // A part every RETRY_MS, no more: the Open Runtime's loop is held at
    // most BUDGET_MS in every RETRY_MS while unseeded.
    assert_eq!(parts.len() as u64, 60_000 / seed::RETRY_MS, "{parts:?}");
    assert_eq!(core.at(seed::SERVING), 0);
    assert!(!d.seeded(), "no credit for a constant step: still unseeded, and pairing waits");
    // The shipped loop: answer first, then the seed; never inside a request.
    let process = std::fs::read_to_string("services/bluetooth/process.rs").unwrap();
    let random = &process[process.find("fn random(&mut self, out: &mut [u8]) -> bool {").unwrap()..];
    let random = &random[..random.find("\n    }").unwrap()];
    assert!(!random.contains("seed()"), "random() never gathers: {random}");
    let run = &process[process.find("pub fn run() -> ! {").unwrap()..];
    let (before, inside) = run.split_at(run.find("loop {").unwrap());
    assert!(!before.contains("seed();"), "no gather before the service serves");
    let answered = inside.find("server.handle(&m, window()).reply();").unwrap();
    assert!(inside[answered..].contains("seed();"), "the seed after the answer");
}

#[test]
fn the_seed_keeps_its_credit_from_part_to_part() {
    // A thread that runs a millisecond up to a timeslice and then waits:
    // each yield costs milliseconds, so one part of BUDGET_MS takes a few
    // dozen samples, far from the 512 that count for 256 bits. The parts'
    // credit adds up until the generator is seeded.
    let mut core = Core0::new(vec![worker("radio"), service("storage", 2)]);
    let mut d = drbg();
    let mut s = Seeder::new();
    let (longest, parts) = serve(&mut core, &mut d, &mut s, 600);
    assert!(d.seeded(), "seeded after {} parts, {} bits", s.gathers, s.bits());
    assert!(parts.len() > 3, "more than one part's credit was needed: {parts:?}");
    assert!(longest <= seed::BUDGET_MS + 11, "the Open Runtime waited {longest} ms");
    // Seeded: no more parts.
    let n = s.gathers;
    serve(&mut core, &mut d, &mut s, 30);
    assert_eq!(s.gathers, n);
    let mut out = [0u8; 32];
    assert!(d.fill(&mut out) && out != [0; 32]);
}

// ---- The watchdog chain ----

#[repr(C)]
#[derive(Default)]
struct Gate {
    seen: u32,
    since: u32,
}
extern "C" {
    fn violet_watchdog_gate_open(g: *mut Gate, beat: u32, now: u32, limit: u32) -> i32;
    fn violet_watchdog_gate_ms() -> u32;
}

/// What the supervisor's loop is doing at a time (ms).
#[derive(Clone, Copy, PartialEq)]
enum Sup {
    /// Its health tick every 100 ms (500 ms while frozen to idle).
    Running { tick_ms: u64 },
    /// Stopped: blocked in a call that never returns, parked in stop(), or
    /// kept off core 0.
    Stopped,
    /// Suspended to RAM: nothing runs; it kicks the watchdog itself after.
    Asleep,
}

/// TOPRGU's length as LK leaves it: 0xf000 in WDT_LENGTH, bits 15:5 in
/// 1/64 s, 30 s (the handset's tries that hung reset about 34 s in,
/// targets/moto-g-pure/README.md). In dual mode the first timeout only
/// raises an interrupt and the second resets: 60 s. Both are checked.
const LK_TOPRGU_MS: u64 = (0xf000 >> 5) * 1000 / 64;
const DUAL_TOPRGU_MS: u64 = 2 * LK_TOPRGU_MS;
const TOPRGU: [u64; 2] = [LK_TOPRGU_MS, DUAL_TOPRGU_MS];

/// The handset's chain, in 10 ms steps: the supervisor counts its
/// heartbeat (supervisor.c TOUCH_HEARTBEAT); the Open Runtime's loop asks
/// Display, which asks Touch, every 500 ms (runtime/open/mod.rs
/// `liveness`); Touch kicks TOPRGU at most every 100 ms (watchdog.c),
/// through the gate when `gated`; TOPRGU resets the phone `toprgu_ms`
/// after its last kick. USB Diagnostics hands request 0x6c to the
/// supervisor at `usb_ms` and waits for its answer. Returns when the phone
/// reset (ms), if it did, and whether 0x6c was answered.
fn chain(total_ms: u64, sup: &dyn Fn(u64) -> Sup, gated: bool, usb_ms: u64, toprgu_ms: u64) -> (Option<u64>, bool) {
    const TICKS_PER_MS: u32 = 13_000;
    let ticks = |ms: u64| (ms * TICKS_PER_MS as u64) as u32; // the 32-bit counter, wrapping
    let limit = unsafe { violet_watchdog_gate_ms() } * TICKS_PER_MS;
    let (mut gate, mut beat) = (Gate::default(), 0u32);
    let (mut last_kick, mut last_reload, mut answered) = (0u64, 0u32, false);
    let mut last_tick = 0u64;
    let mut was_asleep = false;
    for ms in (0..total_ms).step_by(10) {
        let state = sup(ms);
        match state {
            Sup::Running { tick_ms } => {
                if was_asleep {
                    // suspend.h: put back as it was, and kicked.
                    last_kick = ms;
                    was_asleep = false;
                }
                if ms - last_tick >= tick_ms {
                    last_tick = ms;
                    beat = beat.wrapping_add(1).max(1);
                }
                if ms >= usb_ms {
                    answered = true;
                }
            }
            Sup::Asleep => {
                was_asleep = true;
                // The sleep's own watchdog (31 s, suspend.h) covers it.
                last_kick = ms;
                continue;
            }
            Sup::Stopped => {}
        }
        if ms % 500 == 0 {
            // Touch serves the sample: watchdog_progress.
            let now = ticks(ms);
            let open = !gated || unsafe { violet_watchdog_gate_open(&mut gate, beat, now, limit) } != 0;
            if open && now.wrapping_sub(last_reload) >= 100 * TICKS_PER_MS {
                last_reload = now;
                last_kick = ms;
            }
        }
        if ms - last_kick > toprgu_ms {
            return (Some(ms), answered);
        }
    }
    (None, answered)
}

#[test]
fn a_stopped_supervisor_loop_ends_in_a_reset_not_an_hour_of_silence() {
    // As on the phone: healthy for 40 s after start (Home shown, the
    // Wi-Fi profile sent), then the loop stops; the host's 0x6c at 45 s.
    let sup = |ms: u64| if ms < 40_000 { Sup::Running { tick_ms: 100 } } else { Sup::Stopped };
    let hour = 3_600_000;
    assert_eq!(LK_TOPRGU_MS, 30_000);
    for toprgu in TOPRGU {
        // Before: the chain alone kept the watchdog fed. An hour later the
        // phone had neither answered nor reset.
        assert_eq!(chain(hour, &sup, false, 45_000, toprgu), (None, false));
        // Now: Touch stops kicking once the heartbeat has not moved for
        // WATCHDOG_GATE_MS, and the watchdog resets the phone.
        let gate = unsafe { violet_watchdog_gate_ms() } as u64;
        let (reset, answered) = chain(hour, &sup, true, 45_000, toprgu);
        let reset = reset.expect("the phone resets");
        assert!(!answered);
        assert!(reset > 40_000 + gate && reset <= 40_000 + gate + toprgu + 600, "reset at {reset} ms ({toprgu} ms watchdog)");
    }
}

#[test]
fn a_healthy_supervisor_is_never_reset_by_its_gate() {
    let gate = unsafe { violet_watchdog_gate_ms() } as u64;
    // Two hours (the 13 MHz counter wraps every 330 s): frozen to idle for
    // ten minutes (its tick every 500 ms), a slow call of its own (an
    // update's digest, a catalog commit) of 20 s, a minute asleep in RAM.
    let sup = move |ms: u64| match ms {
        600_000..=1_200_000 => Sup::Running { tick_ms: 500 },
        2_000_000..=2_020_000 => Sup::Stopped,
        3_000_000..=3_060_000 => Sup::Asleep,
        _ => Sup::Running { tick_ms: 100 },
    };
    assert!(gate > 20_000);
    for toprgu in TOPRGU {
        assert_eq!(chain(7_200_000, &sup, true, 0, toprgu), (None, true));
        // A supervisor that never counted (its boot, an older image) is kicked as before.
        assert_eq!(chain(600_000, &|_| Sup::Stopped, true, 0, toprgu), (None, false));
    }
}

/// The supervisor's loop on a boot whose Storage serves from `serves_ms`
/// (storage.rs: after adopt_userdata and the volume's open): its health
/// tick every 100 ms, and once it has run healthy for 20 s (supervisor.c
/// `limit`), the running slot's mark (the shipped ota.rs `Mark`) asked of
/// Storage, a read and a write once it serves. `checks`: the loop calls
/// only once Storage serves (supervisor.c storage_serving); before, it
/// called as soon as the mark was due and waited in seL4_Call until
/// Storage read the request. The spans it was stopped in that call (ms).
fn first_boot(serves_ms: u64, checks: bool) -> Vec<(u64, u64)> {
    let ticks = |ms: u64| (ms * 13_000) as u32;
    let mut mark = Mark::new();
    mark.restart();
    let mut stopped = Vec::new();
    let mut ms = 0;
    while ms < 600_000 {
        let settled = ms > 20_000;
        if settled && (!checks || ms >= serves_ms) && mark.due(settled, ticks(ms)) {
            let back = ms.max(serves_ms) + 50;
            stopped.push((ms, back));
            mark.result(true, ticks(back), 13_000_000);
            ms = back;
        }
        ms += 100;
    }
    stopped
}
fn timeline(stopped: Vec<(u64, u64)>) -> impl Fn(u64) -> Sup {
    move |ms| if stopped.iter().any(|&(a, b)| ms >= a && ms < b) { Sup::Stopped } else { Sup::Running { tick_ms: 100 } }
}

#[test]
fn a_storage_still_starting_never_stops_the_supervisors_heartbeat() {
    // The first boot after moto-flash --take-userdata: Storage copies the
    // installed apps from boot_b to userdata (12 MiB at about 100 KiB/s,
    // emmc.rs adopt_userdata) and makes the volume before it reads its
    // first request, and serves 20 s to 140 s after the supervisor's loop
    // starts. Before: at 20 s the loop asked Storage to mark the slot and
    // waited in that call; its heartbeat stopped, the gate closed 30 s
    // later and TOPRGU reset the phone before the copy ended, which the
    // next boot starts again from nothing: a reset loop.
    let (reset, _) = chain(600_000, &timeline(first_boot(140_000, false)), true, 0, DUAL_TOPRGU_MS);
    assert!(reset.is_some_and(|r| r < 140_000), "before: reset at {reset:?}, ahead of the copy's end");
    for serves in [20_000, 45_000, 80_000, 140_000, 400_000] {
        let stopped = first_boot(serves, true);
        // The slot is still marked, once Storage serves, in one short call.
        assert_eq!(stopped.len(), 1, "{stopped:?}");
        assert!(stopped[0].0 >= serves && stopped[0].1 - stopped[0].0 < 1_000, "{stopped:?}");
        for toprgu in TOPRGU {
            assert_eq!(chain(600_000, &timeline(stopped.clone()), true, 0, toprgu), (None, true), "Storage serving at {serves} ms");
        }
    }
    // The shipped sources: Storage says it serves only once everything
    // before its first request is done, and the supervisor makes no call
    // to Storage but through storage_call, which makes none before that.
    let storage = std::fs::read_to_string("services/storage/storage.rs").unwrap();
    let task = &storage[storage.find("pub extern \"C\" fn storage_task()").unwrap()..];
    let ready = task.find("READY_PAGE.write_volatile(SERVING)").expect("Storage writes its serving word");
    assert!(task.find("adopt_userdata()").unwrap() < ready && task.find("data().open(device)").unwrap() < ready);
    assert!(ready < task.find("Message::receive(2)").unwrap());
    let sup = std::fs::read_to_string("system/supervisor/supervisor.c").unwrap();
    assert_eq!(sup.matches("seL4_Call(procs[STORAGE].ep").count(), 1, "one call site, in storage_call");
    let call = &sup[sup.find("static seL4_MessageInfo_t storage_call(unsigned words) {").unwrap()..];
    let guard = call.find("if (!storage_serving()) return seL4_MessageInfo_new(0, 0, 0, 0);").unwrap();
    assert!(guard < call.find("seL4_Call(procs[STORAGE].ep").unwrap());
    // The mark is not even counted as a try before Storage serves.
    assert_eq!(sup.matches("procs[STORAGE].package && storage_serving() && ota_mark_due(settled && !open_stopped, ticks())").count(), 2);
    // Every other call of the loop's that a start-up can make long: the
    // flush before a reset is refused (nothing suspended) until Storage serves.
    assert!(sup.contains("} else if (key == 0x65 && storage_serving()) {"));
}
