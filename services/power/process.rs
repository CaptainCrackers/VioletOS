//! Power: the battery, sleep and shutdown, wake locks, the thermal and
//! frequency governors and the supplies other services share. The decisions
//! are in policy.rs (host-tested); the board's registers are in
//! targets/*/power.rs.
#[path = "policy.rs"]
pub mod policy;
#[cfg_attr(not(any(moto_board, fogona_power)), allow(dead_code))]
#[path = "charger.rs"]
pub mod charger;
/// Suspend to RAM's decisions (the handset's sleeps; host-tested).
#[path = "suspend.rs"]
pub mod suspend;
/// The vibration motor's gate and pattern steps (the handset; host-tested).
#[cfg_attr(not(fogona_power), allow(dead_code))]
#[path = "motor.rs"]
pub mod motor;
#[cfg_attr(moto_board, allow(dead_code))]
pub mod torch;

use crate::{power_backend, protocol::*};
use policy::{Edge, LockError, Manager};

/// The shared-supply table (policy::Gates): the Wi-Fi rails are resource 0.
const RADIO_RAILS_RESOURCE: usize = 0;
/// The badge of Radio's lane worker.
const RADIO_BADGE: u32 = 7;

/// Milliseconds since boot from the 64-bit virtual counter (`ticks()` is its
/// low half, which wraps in about a minute in QEMU).
pub fn now_ms() -> u64 {
    counter() / u64::from(unsafe { ticks_per_ms }.max(1))
}

/// Microseconds since boot (the motor's steps are a few milliseconds).
#[cfg_attr(not(fogona_power), allow(dead_code))]
pub fn now_us() -> u64 {
    (u128::from(counter()) * 1000 / u128::from(unsafe { ticks_per_ms }.max(1))) as u64
}

/// The 64-bit virtual counter: CP15 on AArch32, CNTVCT_EL0 on AArch64.
#[cfg(target_arch = "arm")]
pub fn counter() -> u64 {
    let (lo, hi): (u32, u32);
    unsafe {
        core::arch::asm!("isb", "mrrc p15, 1, {lo}, {hi}, c14", lo = out(reg) lo, hi = out(reg) hi,
            options(nomem, nostack, preserves_flags));
    }
    u64::from(hi) << 32 | u64::from(lo)
}
#[cfg(target_arch = "aarch64")]
pub fn counter() -> u64 {
    let count: u64;
    unsafe {
        core::arch::asm!("isb", "mrs {c}, cntvct_el0", c = out(reg) count, options(nomem, nostack, preserves_flags));
    }
    count
}

fn put(m: &mut Message, at: usize, value: u32) {
    m.data[at * 4..at * 4 + 4].copy_from_slice(&value.to_le_bytes());
}

/// The Wi-Fi rails through the user table: the hardware changes on the first
/// request and the last release. With Radio as the only user this is what the
/// backend did alone: a repeated enable is refused and the rails restored.
fn radio_rails(m: &mut Manager, on: bool) -> Message {
    let edge = if on { m.gates.request(RADIO_RAILS_RESOURCE, RADIO_BADGE) } else { m.gates.release(RADIO_RAILS_RESOURCE, RADIO_BADGE) };
    if edge == Ok(Edge::None) {
        return Message::result(u32::from(on));
    }
    let reply = power_backend::radio_rails(on);
    if on && reply.op != OK {
        // The backend restored the rails.
        let _ = m.gates.release(RADIO_RAILS_RESOURCE, RADIO_BADGE);
    }
    reply
}

fn accel(board: &mut power_backend::Hardware) -> Message {
    let Some(s) = policy::Board::accel_sample(board) else {
        return Message::error(OFFLINE);
    };
    let mut r = Message::result(s.state);
    r.arg = (u32::from(s.chip) << 8) | u32::from(s.id);
    for (i, w) in [s.seq, s.x_um_s2 as u32, s.y_um_s2 as u32, s.z_um_s2 as u32]
        .into_iter()
        .enumerate()
    {
        put(&mut r, i, w);
    }
    r
}

/// GET POWER POWER_INFO: value is the thermal level (0 normal, 1 warm, 2 hot,
/// 3 critical), arg the POWER_INFO_* flags, then eight words: temperature in
/// milli-degrees C, operating point, its kHz, the wake-lock kinds held (one
/// bit each), the number of locks, the battery percentage (-1 unknown),
/// milliseconds since boot (low half), and the last wake's sources (policy
/// WAKE_* bits, low byte) with the number of suspends above them.
fn info(m: &mut Manager, board: &power_backend::Hardware, now: u64) -> Message {
    let s = m.snapshot(board, now);
    let mut r = Message::result(u32::from(s.level));
    r.arg = u32::from(s.sensor) * POWER_INFO_SENSOR
        | u32::from(s.sensor_failed) * POWER_INFO_SENSOR_FAILED
        | u32::from(s.dvfs) * POWER_INFO_DVFS
        | u32::from(s.sleep_deferred) * POWER_INFO_SLEEP_DEFERRED
        | u32::from(!s.screen_on) * POWER_INFO_SCREEN_OFF
        | u32::from(s.suspended) * POWER_INFO_SUSPENDED
        | u32::from(s.want == policy::WANT_WAKE) * POWER_INFO_WANT_WAKE
        | u32::from(s.want == policy::WANT_SLEEP) * POWER_INFO_WANT_SLEEP;
    let wake = s.last_wake & 0xff | s.suspends << 8;
    let words = [s.temperature_mc as u32, s.opp, s.khz, s.blockers, s.locks, power_backend::battery_percent() as u32, now as u32, wake];
    for (i, w) in words.into_iter().enumerate() {
        put(&mut r, i, w);
    }
    r.tail[..4].copy_from_slice(&s.charge[0].to_le_bytes());
    r.tail[4..].copy_from_slice(&s.charge[1].to_le_bytes());
    r
}

/// GET POWER POWER_LOCKS|index. arg 0: the index'th held lock (value owner,
/// arg kind, then milliseconds held as a u64). arg 1: the index'th owner's
/// accounting (value owner, arg locks held now, then total and longest
/// milliseconds as u64s, locks taken and locks that lapsed as u32s).
fn locks(m: &Manager, index: usize, stats: bool, now: u64) -> Message {
    if stats {
        let Some(s) = m.locks.owner_stat(index, now) else { return Message::error(EMPTY) };
        let mut r = Message::result(s.owner);
        r.arg = u32::from(s.holding);
        r.data[..8].copy_from_slice(&s.total_ms.to_le_bytes());
        r.data[8..16].copy_from_slice(&s.longest_ms.to_le_bytes());
        put(&mut r, 4, s.acquired);
        put(&mut r, 5, s.timeouts);
        r
    } else {
        let Some(h) = m.locks.held(index, now) else { return Message::error(EMPTY) };
        let mut r = Message::result(h.owner);
        r.arg = u32::from(h.kind);
        r.data[..8].copy_from_slice(&h.held_ms.to_le_bytes());
        r
    }
}

/// EXECUTE POWER POWER_LOCK|action<<4|kind with the owner in arg. Actions:
/// 0 release, 1 take (or renew), 2 the owner is gone. The reply's value is
/// the lock kinds still held by anyone; for a take, arg is the milliseconds
/// until the lock lapses (policy `remaining`; 0: no expiry). A refusal is DENIED with the reason
/// in arg (POWER_LOCK_FULL, POWER_LOCK_SCREEN_OFF), EMPTY for a lock not
/// held, INVALID for a bad request.
fn lock(m: &mut Manager, board: &mut power_backend::Hardware, owner: u32, request: u32, now: u64) -> Message {
    let (action, kind) = ((request >> 4) & 0xf, (request & 0xf) as u8);
    let result = match action {
        0 | 1 => m.lock(board, owner, kind, action == 1, now),
        2 => {
            m.owner_gone(board, owner, now);
            Ok(())
        }
        _ => Err(LockError::BadKind),
    };
    match result {
        Ok(()) => Message::result(m.locks.blockers(now)).with_arg(if action == 1 { m.locks.remaining(owner, kind, now) } else { 0 }),
        Err(e) => {
            let (op, arg) = e.reply();
            Message::error(op).with_arg(arg)
        }
    }
}

// policy.rs numbers the refusals itself (it is built alone for the host
// tests): they must be protocol.rs's. A refusal is never BUSY, which a
// client of Runtime reads as "still running, ask again".
const _: () = assert!(
    suspend::WAKE_KEY == policy::WAKE_KEY
        && suspend::WAKE_TIMER == policy::WAKE_TIMER
        && suspend::WAKE_NETWORK == policy::WAKE_NETWORK
        && policy::REPLY_DENIED == DENIED
        && policy::REPLY_INVALID == INVALID
        && policy::REPLY_EMPTY == EMPTY
        && policy::REPLY_PENDING == BUSY
        && policy::REFUSED_FULL == POWER_LOCK_FULL
        && policy::REFUSED_SCREEN_OFF == POWER_LOCK_SCREEN_OFF
        && charger::STATE_NONE == POWER_CHARGE_NONE
        && charger::STATE_UNPLUGGED == POWER_CHARGE_UNPLUGGED
        && charger::STATE_CHARGING == POWER_CHARGE_CHARGING
        && charger::STATE_FULL == POWER_CHARGE_FULL
        && charger::STATE_HOT == POWER_CHARGE_HOT
        && charger::STATE_COLD == POWER_CHARGE_COLD
        && charger::STATE_NO_TEMPERATURE == POWER_CHARGE_NO_TEMPERATURE
        && charger::STATE_FAULT == POWER_CHARGE_FAULT
        && charger::STATE_IDLE == POWER_CHARGE_IDLE
);

static mut MANAGER: Manager = Manager::new(power_backend::ZONE, 0);

extern "C" {
    /// The supervisor's timekeeper (runtime/transport.c): whether it serves
    /// this process, and a signal `ms` from now. Power's notification is
    /// bound to its thread, so the signal ends `receive` with TIMER_BADGE.
    pub fn timekeeper_live() -> u32;
    fn timekeeper_arm_ms(ms: u32);
}

pub fn run() -> ! {
    // Only this thread uses the manager.
    let manager = unsafe { &mut *core::ptr::addr_of_mut!(MANAGER) };
    // The handset reads what its bootloader left and may take the clocks to
    // its slowest point here (targets/moto-g-pure/power.rs).
    let mut board = power_backend::Hardware::start();
    manager.dvfs.current = board.start_point();
    #[cfg(fogona_power)]
    manager.tick(&mut board, now_ms());
    // When the governors last ran (they wait while the motor plays).
    #[cfg(not(moto_board))]
    let mut light = torch::Torch::default();
    let mut governed = now_ms();
    loop {
        // The motor's step that is due ends first (a pattern's steps are
        // milliseconds long).
        #[cfg(fogona_power)]
        board.motor_tick(now_us());
        // The governors, the lapse of locks and the wake sources run on every
        // request and, with the timekeeper, on Power's own deadlines while
        // something is pending (policy `next_tick`). Without it they run when
        // a request arrives, as before.
        if unsafe { timekeeper_live() } != 0 {
            let next = manager.next_tick(&board, now_ms());
            // Sleeps to RAM (the handset): the cable's run, or an automatic
            // one while policy suspends (the screen off and no lock held),
            // which ends by Power's wake alarm (the supervisor ends it by
            // every other process's deadline). Power's once-a-second
            // housekeeping (the battery's temperature) waits for the wake:
            // with the SoC asleep nothing heats it.
            #[cfg(moto_board)]
            let asleep = manager.snapshot(&board, now_ms()).suspended;
            #[cfg(moto_board)]
            let alarm = manager.alarm();
            #[cfg(moto_board)]
            let next = match (next, power_backend::suspend_tick(now_ms(), now_ms, asleep, alarm)) {
                (Some(a), Some(b)) => Some(a.min(b)),
                (a, b) => a.or(b),
            };
            // While a pattern plays, only its next step (the governors wait
            // for its end, below: their deadline would only wake Power for
            // nothing, again and again once it is due).
            #[cfg(fogona_power)]
            let next = board.motor_wake_ms(now_us()).or(next);
            #[cfg(not(moto_board))]
            let next = match light.wake_ms() {
                Some(t) => Some(next.unwrap_or(t).min(t)),
                None => next,
            };
            if let Some(ms) = next {
                unsafe { timekeeper_arm_ms(ms.min(60_000) as u32) };
            }
        }
        let (caller,m) = Message::receive(SERVER);
        // The motor before anything else: a haptic starts at once, and a
        // step that is due ends at once (the governors below may read the
        // battery over I2C). The haptic's answer is also the power key's
        // reading (protocol.rs POWER_HAPTIC).
        #[cfg(fogona_power)]
        let mut haptic = if caller == 3 && m.key == POWER && m.op == EXECUTE && m.value & !0xff == POWER_HAPTIC {
            Some(board.haptic(m.value & 0xff, &m.data, now_us(), unsafe { timekeeper_live() } != 0))
        } else {
            board.motor_tick(now_us());
            None
        };
        // While a pattern plays the governors wait for its end (a pattern is
        // at most a few hundred ms): their work would hold a step's end. A
        // stream of patterns holds them a quarter of a second at most.
        #[cfg(fogona_power)]
        let playing = board.motor_playing();
        #[cfg(not(fogona_power))]
        let playing = false;
        let now = now_ms();
        if !playing || now.saturating_sub(governed) >= 250 {
            manager.tick(&mut board, now);
            governed = now;
        }
        #[cfg(not(moto_board))]
        if light.wake_ms().is_some() || (caller == DISPLAY_COMPONENT && m.key == POWER_TORCH)
            || (caller == CAMERA_COMPONENT && m.key == CAMERA_RESERVE) {
            let reserve = caller == CAMERA_COMPONENT && m.key == CAMERA_RESERVE && m.op == EXECUTE && m.value <= 1;
            let control = caller == DISPLAY_COMPONENT && m.key == POWER_TORCH && m.op == EXECUTE && m.value <= TORCH_QUERY;
            if reserve { light.camera(m.value == 1); }
            let s = manager.snapshot(&board, now);
            let warm = s.level != 0 || s.sensor_failed || (cfg!(fogona_power) && !s.sensor);
            let requested = (control && m.value < TORCH_QUERY).then_some(m.value as u8);
            // Blanking the display must not freeze our safety timer. Hold a
            // CPU lock until off is confirmed, including during failed writes.
            let was_live = light.wake_ms().is_some();
            let acquire = !was_live && requested.is_some_and(|v| v > 0);
            let denied = acquire && manager.lock(&mut board, DISPLAY_COMPONENT, policy::KIND_CPU, true, now).is_err();
            let shutdown = m.op == EXECUTE && ((caller == 3 && m.key == POWER && matches!(m.value, 2 | 3))
                || (caller == 0 && m.key == 0x4062 && m.value == 1));
            let state = light.update(
                &mut board, now, power_backend::battery_percent(),
                warm || shutdown || denied || unsafe { timekeeper_live() } == 0,
                requested, control && m.arg == 1,
            );
            if (was_live || acquire) && light.wake_ms().is_none() {
                let _ = manager.lock(&mut board, DISPLAY_COMPONENT, policy::KIND_CPU, false, now);
            }
            if reserve || control {
                let failed = reserve && m.value == 1 && state == TORCH_UNKNOWN;
                if failed { light.camera(false); }
                let reply = if failed { Message::error(BUSY) } else { Message::result(state as u32) };
                manager.publish(&mut board, now);
                reply.reply();
                continue;
            }
        }
        if caller & TIMER_BADGE != 0 {
            // A deadline, not a message: nobody is waiting for a reply.
            continue;
        }
        let reply = match (caller,m.key,m.op) {
            #[cfg(fogona_power)]
            (3,POWER,EXECUTE) if haptic.is_some() => haptic.take().unwrap_or_default(),
            #[cfg(fogona_power)]
            (3,POWER,GET) if m.value == POWER_HAPTIC => board.motor_status(),
            #[cfg(fogona_power)]
            (3,POWER,GET) if m.value == POWER_HAPTIC | 1 => board.motor_table(),
            // The front camera's DVDD (PM6125 GPIO1), for Camera alone.
            #[cfg(fogona_power)]
            (CAMERA_COMPONENT,CAMERA_DVDD,EXECUTE) if m.value <= 1 => board.camera_dvdd(m.value == 1),
            #[cfg(fogona_power)]
            (0,0x4062,EXECUTE) if m.value == 1 => power_backend::prepare_bootloader(),
            #[cfg(moto_board)]
            (21,0x4057,EXECUTE) => power_backend::usb_supply(),
            #[cfg(moto_board)]
            (21,0x4062,EXECUTE) if m.value <= 1 => power_backend::fastboot_mark(m.value != 0),
            #[cfg(moto_board)]
            (AUDIO_COMPONENT,PMIC_ACCESS,GET|EXECUTE) => power_backend::audio_pmic(m.op,m.value,m.arg),
            #[cfg(moto_board)]
            (CAMERA_COMPONENT,PMIC_ACCESS,GET|EXECUTE) => power_backend::camera_pmic(m.op,m.value,m.arg),
            (RADIO_BADGE,RADIO_RAILS,EXECUTE) if m.value <= 1 => radio_rails(manager, m.value != 0),
            (3,POWER,GET) if m.value == POWER_INFO => info(manager, &board, now),
            (3,POWER,GET) if m.value == POWER_ACCEL => accel(&mut board),
            (3,POWER,GET) if m.value & !0xff == POWER_LOCKS => locks(manager, (m.value & 0xff) as usize, m.arg != 0, now),
            #[cfg(moto_board)]
            (3,POWER,GET) if m.value & !0xff == POWER_HW => power_backend::hw_page(&mut board, m.value & 0xff),
            // The governor's mode (`power dvfs` in /dev/violet/sys): 0 by the
            // load, 1 off (back to the boot point), 0x10|n pinned at point n.
            (3,POWER,EXECUTE) if m.value & !0xff == POWER_DVFS => {
                match policy::DvfsMode::from_code(m.value & 0xff) {
                    Some(mode) if manager.set_dvfs(&mut board, mode, now) => Message::result(manager.dvfs.current as u32),
                    _ => Message::error(INVALID),
                }
            }
            #[cfg(moto_board)]
            (3,POWER,GET) if m.value & !0xff == POWER_SUSPEND => power_backend::suspend_page(m.value & 0xff),
            #[cfg(moto_board)]
            (3,POWER,EXECUTE) if matches!(m.value & !0xff, POWER_SUSPEND | POWER_SUSPEND_FIRMWARE | POWER_SUSPEND_AUTO) =>
                power_backend::suspend_execute(m.value, m.arg, now),
            (3,POWER,GET) => power_backend::read(),
            (3,POWER_KEY,GET) => power_backend::key(),
            // Runtime has blanked the screen. With a wake lock held the
            // screen stays off and the suspend waits: arg names the kinds.
            // Sleep and wake are refused (OFFLINE) once Power has commanded a
            // power-off for heat, so they cannot replace it.
            (3,POWER,EXECUTE) if m.value == 1 => match manager.sleep(&mut board, now) {
                Ok(blockers) => Message::result(1).with_arg(blockers),
                Err(()) => Message::error(OFFLINE),
            },
            (3,POWER,EXECUTE) if m.value == 0 => {
                if manager.wake(&mut board) { Message::result(0) } else { Message::error(OFFLINE) }
            }
            (3,POWER,EXECUTE) if matches!(m.value, 2 | 3) => power_backend::command(m.value),
            // Open apps' locks, through Runtime, which accepts them only from
            // the Open Runtime; their owner IDs never collide with a service's.
            (3,POWER,EXECUTE) if m.value & !0xff == POWER_LOCK =>
                lock(manager, &mut board, policy::APP_OWNER.saturating_add(m.arg), m.value, now),
            // A service's own lock, under its component ID. Nothing sends
            // this yet. Radio has no endpoint here of its own (badge 7 is
            // Runtime's worker for Radio's requests), so it cannot.
            #[cfg(daily_audio)]
            (AUDIO_COMPONENT,AUDIO_SPEAKERS,EXECUTE) if m.value <= 1 => power_backend::speakers(m.value == 1),
            (AUDIO_COMPONENT|CAMERA_COMPONENT,POWER,EXECUTE) if m.value & !0xff == POWER_LOCK =>
                lock(manager, &mut board, caller, m.value, now),
            _ => Message::error(DENIED),
        };
        manager.publish(&mut board, now);
        reply.reply();
    }
}
