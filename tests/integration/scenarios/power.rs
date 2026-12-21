//! Wake locks and Power's governors: what targets/qemu/test_power.py checked
//! with the Power Test app and the emulated sensor, against the shipped
//! runtime/open/powerctl.rs and services/power/policy.rs joined over the
//! fake IPC endpoint. The fake board is the hardware edge: the temperature
//! sensor, the load counter, the regulator and clock, and the power switch.
//!
//! One test: powerctl.rs keeps its holders in a static, as the
//! single-threaded runtime does, so nothing else in this binary may use it.
use crate::kernel::clock;
use crate::power::{self, Board, DvfsStep, Manager, Opp, Reading, Snapshot, Zone, LEVEL_HOT, LEVEL_NORMAL, LEVEL_WARM};
use crate::protocol::*;
use crate::world::*;
use std::cell::RefCell;
use std::rc::Rc;

/// targets/qemu/power.rs
const OPPS: [Opp; 4] = [Opp { khz: 600_000, uv: 650_000 }, Opp { khz: 1_000_000, uv: 750_000 }, Opp { khz: 1_500_000, uv: 850_000 }, Opp { khz: 2_000_000, uv: 950_000 }];
const ZONE: Zone = Zone { warm: 60_000, hot: 75_000, critical: 95_000, hysteresis: 5_000 };

#[derive(Default)]
struct Hardware {
    temperature: Option<Reading>,
    charger: u32,
    load: Option<u32>,
    khz: u32,
    uv: u32,
    /// Every regulator and clock step, to check the order.
    steps: Vec<DvfsStep>,
    power: Vec<u32>,
    shown: Snapshot,
}
struct Fixture(Rc<RefCell<Hardware>>);
impl Board for Fixture {
    fn charge(&mut self, _: Option<i32>, _: u64) -> [u32; 2] {
        [self.0.borrow().charger, 0]
    }
    fn temperature(&mut self) -> Reading {
        self.0.borrow().temperature.unwrap_or(Reading::Absent)
    }
    fn load_percent(&mut self) -> Option<u32> {
        self.0.borrow().load
    }
    fn opps(&self) -> &'static [Opp] {
        &OPPS
    }
    fn apply(&mut self, step: DvfsStep) -> bool {
        let mut h = self.0.borrow_mut();
        match step {
            DvfsStep::Voltage(uv) => h.uv = uv,
            DvfsStep::Frequency(khz) => h.khz = khz,
        }
        // The safety property: never a frequency its voltage cannot carry.
        let need = OPPS.iter().find(|o| o.khz >= h.khz).map_or(u32::MAX, |o| o.uv);
        assert!(h.uv >= need || h.khz == 0, "{} kHz at {} uV", h.khz, h.uv);
        h.steps.push(step);
        true
    }
    fn power(&mut self, command: u32) -> bool {
        self.0.borrow_mut().power.push(command);
        true
    }
    fn screen_peripherals(&mut self, _: bool) {}
    fn publish(&mut self, s: &Snapshot) {
        self.0.borrow_mut().shown = *s;
    }
}

#[test]
fn wake_locks_and_governors() {
    let mut w = World::boot(Image::new().app("powertest", "").app("other", ""));
    let hw = Rc::new(RefCell::new(Hardware { khz: 2_000_000, uv: 950_000, ..Hardware::default() }));
    let service = Rc::new(RefCell::new((Manager::new(ZONE, 3), Fixture(hw.clone()))));
    // Power behind Runtime's endpoint: the lock request, as
    // services/power/process.rs `lock` answers it (LockError::reply).
    let served = service.clone();
    serve_through_runtime(move |m: Message| {
        let now = clock::now_ns() / 1_000_000;
        // The governor's mode, as services/power/process.rs answers POWER_DVFS.
        if (m.op, m.key) == (EXECUTE, POWER) && m.value & !0xff == POWER_DVFS {
            let (manager, board) = &mut *served.borrow_mut();
            return match power::DvfsMode::from_code(m.value & 0xff) {
                Some(mode) if manager.set_dvfs(board, mode, now) => Message::result(manager.dvfs.current as u32),
                _ => Message::error(INVALID),
            };
        }
        if (m.op, m.key) != (EXECUTE, POWER) || m.value & !0xff != POWER_LOCK {
            return Message::error(DENIED);
        }
        let (manager, board) = &mut *served.borrow_mut();
        let owner = power::APP_OWNER.saturating_add(m.arg);
        let (action, kind) = ((m.value >> 4) & 0xf, (m.value & 0xf) as u8);
        let result = match action {
            0 | 1 => manager.lock(board, owner, kind, action == 1, now),
            2 => {
                manager.owner_gone(board, owner, now);
                Ok(())
            }
            _ => Err(power::LockError::BadKind),
        };
        match result {
            Ok(()) => Message::result(manager.locks.blockers(now)).with_arg(if action == 1 { manager.locks.remaining(owner, kind, now) } else { 0 }),
            Err(e) => {
                let (op, arg) = e.reply();
                Message::error(op).with_arg(arg)
            }
        }
    });
    let tick = |w: &mut World, ms: u64| {
        // Power runs its governors when a request arrives; here, every 250 ms.
        for _ in 0..ms / 250 {
            w.advance_ms(250);
            let (manager, board) = &mut *service.borrow_mut();
            manager.tick(board, clock::now_ns() / 1_000_000);
        }
        hw.borrow().shown
    };
    let locks = || service.borrow().0.locks.count();

    // ---- wake locks: accounted to the app, renewed, ended with it ----
    assert_eq!(locks(), 0, "the fixture starts with no locks");
    let app = w.open_app("powertest");
    let pid = w.app(app).pid();
    assert_eq!(w.app(app).sys("wakelock 1"), "ok");
    assert_eq!(w.app(app).sys("wakelock 1"), "ok", "a renewal");
    assert_eq!(w.app(app).sys("wakelock 2"), "error", "a bad argument");
    assert_eq!(locks(), 1);
    assert_eq!(w.logged(&format!("wakelock: pid {pid} powertest took a lock")), 1, "{}", w.log());
    assert_eq!(tick(&mut w, 1000).locks, 1);
    // Another app's lock is its own.
    let other = w.open_app("other");
    assert_eq!(w.app(other).sys("wakelock 1"), "ok");
    assert_eq!(locks(), 2);
    assert_eq!(w.app(other).sys("wakelock 0"), "ok");
    assert_eq!(locks(), 1);

    // ---- no sensor: reported as absent, never as cool; no load figure: full speed ----
    let s = tick(&mut w, 1000);
    assert!(!s.sensor && s.level == LEVEL_NORMAL);
    assert_eq!((s.opp, s.khz, s.uv), (3, 2_000_000, 950_000));

    // ---- the operating point follows the load ----
    hw.borrow_mut().load = Some(0);
    let s = tick(&mut w, 2000);
    assert_eq!((s.opp, s.khz, s.uv), (0, 600_000, 650_000), "idle");
    hw.borrow_mut().load = Some(50);
    assert_eq!(tick(&mut w, 2000).khz, 1_500_000, "half load");
    hw.borrow_mut().load = Some(100);
    let s = tick(&mut w, 2000);
    assert_eq!((s.opp, s.uv), (3, 950_000), "full load");
    assert_eq!((hw.borrow().khz, hw.borrow().uv), (2_000_000, 950_000), "the board is where Power says");

    // ---- the governor's mode: only the cable or a system app may set it ----
    assert_eq!(w.app(app).sys("power dvfs 1"), "error not allowed");
    assert_eq!(w.app(app).sys("power hw"), "error not allowed", "the raw hardware too");
    // Suspend to RAM's commands (the handset): each can put the SoC down.
    for line in ["power suspend 5 1", "power suspend auto on", "power suspend stop", "power spm", "power spm 9", "power spm-firmware 1", "power spm-start", "power spm-park", "power spm-park mcdi", "power spm-park linux", "power spm-park sram", "power spm-mcdi 0"] {
        assert_eq!(w.app(app).sys(line), "error not allowed", "{line}");
    }
    let home = w.open_app("home");
    assert_eq!(w.app(home).sys("power dvfs 1"), "ok opp=1", "Home has the system capability");
    hw.borrow_mut().load = Some(100);
    assert_eq!(tick(&mut w, 1000).opp, 1, "pinned, whatever the load");
    assert_eq!(w.app(home).sys("power dvfs 9"), "error", "no such point");
    assert_eq!(w.app(home).sys("power dvfs auto"), "ok opp=3");
    w.front(Some(app));

    // ---- heat caps it at once and lets go slowly ----
    hw.borrow_mut().temperature = Some(Reading::Ok(40_000));
    let s = tick(&mut w, 1500);
    assert!(s.sensor && s.temperature_mc == 40_000 && s.level == LEVEL_NORMAL);
    hw.borrow_mut().temperature = Some(Reading::Ok(65_000));
    let s = tick(&mut w, 1500);
    assert_eq!((s.level, s.opp), (LEVEL_WARM, 2));
    hw.borrow_mut().temperature = Some(Reading::Ok(80_000));
    let s = tick(&mut w, 1500);
    assert_eq!((s.level, s.opp, s.khz), (LEVEL_HOT, 1, 1_000_000));
    hw.borrow_mut().temperature = Some(Reading::Ok(40_000));
    let cooled = clock::now_ns();
    let mut s = tick(&mut w, 250);
    while s.level != LEVEL_NORMAL {
        assert!(clock::now_ns() - cooled < 20_000_000_000, "the level never fell");
        s = tick(&mut w, 250);
    }
    let took = (clock::now_ns() - cooled) / 1_000_000;
    assert!(took >= 2 * power::DWELL_MS - 1500, "the level fell from hot to normal in {took} ms (two dwells of 5 s expected)");
    assert_eq!(tick(&mut w, 1000).opp, 3);

    // ---- a sensor that stops answering is treated as hot, says so, and powers nothing off ----
    hw.borrow_mut().temperature = Some(Reading::Failed);
    let s = tick(&mut w, 5000);
    assert!(s.sensor_failed && s.level == LEVEL_HOT && s.opp == 1);
    assert!(hw.borrow().power.is_empty(), "a failing sensor powered the machine off");
    hw.borrow_mut().temperature = Some(Reading::Ok(40_000));
    let s = tick(&mut w, 12_000);
    assert!(!s.sensor_failed && s.level < LEVEL_HOT);

    // ---- the lock ends with its app ----
    assert_eq!(locks(), 1);
    assert_eq!(w.app(app).syscall(248, [0; 6]), 0);
    assert_eq!(locks(), 0, "the lock outlived its app");
    assert_eq!(w.logged(&format!("wakelock: pid {pid} ended holding its lock")), 1);

    // ---- live voice keepalive across screen-off, hangup release, and idle suspend ----
    let agent = w.open_app("agent");
    let agent_pid = w.app(agent).pid();
    assert_eq!(w.app(agent).sys("wakelock 1"), "ok");
    {
        let now = clock::now_ns() / 1_000_000;
        let (manager, board) = &mut *service.borrow_mut();
        manager.lock(board, AUDIO_COMPONENT, power::KIND_AUDIO, true, now).unwrap();
        assert_eq!(
            manager.sleep(board, now + 10),
            Ok((1 << power::KIND_CPU) | (1 << power::KIND_AUDIO)),
            "screen-off defers suspend while voice app + Audio locks are held"
        );
    }
    assert!(hw.borrow().power.is_empty(), "active voice must not suspend on screen-off");
    assert!(crate::open::powerctl::holds(agent_pid, clock::now_ns()));
    // Explicit hangup / disconnect while screen is off releases Agent's lock and
    // Audio's KIND_AUDIO lock, immediately allowing the deferred suspend to run.
    assert_eq!(w.app(agent).sys("wakelock 0"), "ok");
    assert!(!crate::open::powerctl::holds(agent_pid, clock::now_ns()));
    assert!(hw.borrow().power.is_empty(), "Audio service lock still defers suspend until mic/playback stop");
    {
        let now = clock::now_ns() / 1_000_000;
        let (manager, board) = &mut *service.borrow_mut();
        manager.lock(board, AUDIO_COMPONENT, power::KIND_AUDIO, false, now + 20).unwrap();
        assert_eq!(hw.borrow().power, [1], "deferred suspend fires once both voice locks release");
        assert!(manager.wake(board));
        // Idle after hangup: zero wake locks -> next screen-off suspends immediately.
        assert_eq!(manager.locks.count(), 0);
        assert_eq!(manager.sleep(board, now + 100), Ok(0));
        assert_eq!(hw.borrow().power, [1, 0, 1]);
        assert!(manager.wake(board));
    }
    hw.borrow_mut().power.clear();

    // ---- a critical temperature powers the machine off, once ----
    hw.borrow_mut().temperature = Some(Reading::Ok(96_000));
    tick(&mut w, 3000);
    assert_eq!(hw.borrow().power, [2]);
    assert!(service.borrow().0.powering_off());
    // Every change raised the supply before the clock and lowered the clock
    // before the supply (checked at each step by the fixture).
    assert!(hw.borrow().steps.len() >= 8);
}

#[path = "../../../targets/moto-g-play-2024/restart.rs"]
mod fogona_restart;

#[test]
fn fogona_bootloader_reason_preserves_neighbor_bits_and_restores_on_failure() {
    let read = |reg| match reg { 5 => Some(4), 0x8d => Some(0xa1), 0x8f => Some(0x19), _ => None };
    let mut writes = Vec::new();
    assert!(fogona_restart::prepare(read, |r, v| { writes.push((r, v)); true }));
    assert_eq!(writes, [(0x8f, 5), (0x8d, 0xa5)]);
    writes.clear();
    assert!(!fogona_restart::prepare(read, |r, v| { writes.push((r, v)); writes.len() != 2 }));
    assert_eq!(writes, [(0x8f, 5), (0x8d, 0xa5), (0x8d, 0xa1), (0x8f, 0x19)]);
    assert!(!fogona_restart::prepare(|_| None, |_, _| panic!("unexpected PMIC write")));
}

#[test]
fn fogona_power_off_sets_ps_hold_and_restores_it_if_firmware_returns() {
    let mut writes = Vec::new();
    let mut called = false;
    fogona_restart::shutdown(|reg| match reg {
        5 => Some(4), 0x5a => Some(0x57), 0x5b => Some(0x81), _ => None,
    }, |r,v| { writes.push((r,v)); true }, || {}, || called = true);
    assert!(called);
    assert_eq!(writes, [(0x5b,1), (0x5a,0x54), (0x5b,0x81), (0x5b,1), (0x5a,0x57), (0x5b,0x81)]);
}

#[test]
fn charger_reports_distinguish_a_connection_from_a_bolt_and_a_missing_sample() {
    let mut manager = Manager::new(ZONE, 3);
    let mut board = Fixture(Rc::new(RefCell::new(Hardware { khz: 2_000_000, uv: 950_000, ..Hardware::default() })));
    let mut now = 0;
    let mut state = 0;
    let mut plugs = 0;
    let mut unplugs = 0;
    // Key replies include the source. A motor reply has no charge sample.
    for (report, expected) in [
        (0, 0), (1, CABLE_OUT), (0x38, CABLE_IDLE), (0x32, CABLE_CHARGING),
        (0x12, CABLE_CHARGING), (0, CABLE_CHARGING), (7, CABLE_CHARGING),
        (0x13, CABLE_FULL), (0x14, CABLE_IDLE), (0x15, CABLE_IDLE),
        (0x16, CABLE_IDLE), (0x17, CABLE_IDLE), (1, CABLE_OUT), (1, CABLE_OUT),
    ] {
        board.0.borrow_mut().charger = report;
        manager.tick(&mut board, now);
        assert_eq!(manager.charge_report(), report);
        assert_eq!(board.0.borrow().shown.charge[0], report);
        let next = cable_state(manager.charge_report() as u8, state);
        assert_eq!(next, expected);
        plugs += usize::from(state == CABLE_OUT && next != state);
        unplugs += usize::from(state > CABLE_OUT && next == CABLE_OUT);
        state = next;
        // The key poll can run many times before the next governor sample.
        board.0.borrow_mut().charger = 0;
        manager.tick(&mut board, now + 40);
        assert_eq!(manager.charge_report(), report);
        now += power::SAMPLE_MS;
    }
    assert_eq!((plugs, unplugs), (1, 1));
}
