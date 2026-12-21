//! PM6125 PON (SPMI v5), SE2 fuel gauges (CW2217B / RT9426A / SM5602) & speaker amps,
//! and SE1 battery chargers (SGM41542 / BQ25890 / SC89890H).
use crate::process::charger::{self, Charger, FOGONA_CANDIDATES};
use crate::process::motor;
use crate::process::policy::{AccelSample, Board, DvfsStep, Opp, Reading, Snapshot, Zone};
use crate::protocol::*;

#[path = "torch.rs"]
mod torch;

const PON: usize = 0x0900_0700;
const SUBTYPE: u8 = 0x05;
const RT_STS: u8 = 0x10;

fn observer_read(channel: usize, register: u8) -> Option<u8> {
    unsafe {
        let base = channel as *mut u32;
        base.write_volatile((1 << 27) | (u32::from(register) << 4)); // EXT_READL, one byte
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
        for _ in 0..2048 {
            let status = base.add(2).read_volatile();
            if status & 0xf != 0 {
                return (status & 0xf == 1).then(|| base.add(6).read_volatile() as u8);
            }
        }
        None
    }
}

fn pon_read(register: u8) -> Option<u8> { observer_read(PON, register) }

// PMIC arbiter v5 EXT_WRITEL, EE0's dedicated PON write channel.
fn pon_write(register: u8, byte: u8) -> bool {
    unsafe {
        let base = 0x0900_1000 as *mut u32;
        base.add(4).write_volatile(u32::from(byte));
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
        base.write_volatile(u32::from(register) << 4);
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
        for _ in 0..2048 {
            let status = base.add(2).read_volatile() & 15;
            if status != 0 {
                return status == 1 && pon_read(register) == Some(byte);
            }
        }
    }
    false
}

#[path = "restart.rs"]
mod restart;

pub fn prepare_bootloader() -> Message {
    if restart::prepare(pon_read, pon_write) { Message::result(1) } else { Message::error(OFFLINE) }
}

// ---------- The vibration motor: PM6125 GPIO9 switches its LDO ----------
// The decisions (the gate, the set-up, the level, the steps as this motor
// plays them) are services/power/motor.rs's. Once set up, the motor is
// switched by one write: GPIO9's level (DIG_OUT_SOURCE_CTL bit 7).

/// APID 0x80's observer channel; each APID's is 0x80 bytes on (PON 0x8e at
/// 0x0900_0700, GPIO5 0x98 at 0x0900_0c00), APIDs 0x80..=0x9f in this page.
const OBSERVER: usize = 0x0900_0000;
/// APID 0x20's observer channel, the same way: APIDs 0x20..=0x3f, PM6125
/// GPIO9 (motor::MOTOR, 0x2f) at 0x0901_d780 (phys 0x03e01000, read-only,
/// fogona_supervisor.h).
const OBSERVER_20: usize = 0x0901_d000;
/// EE0's write channel for motor::MOTOR, APID 0x2f (phys 0x01e00000 +
/// 0x10000 * 0x2f = 0x020f0000, fogona_supervisor.h).
const MOTOR_WRITE: usize = 0x0901_b000;
const _: () = assert!(motor::MOTOR == 0x2f, "the pages mapped (fogona_supervisor.h) are APID 0x2f's");
/// EE0's write channel for motor::DVDD, APID 0x95, PM6125 GPIO1: the front
/// camera's 1.2 V DVDD enable (phys 0x01e00000 + 0x10000 * 0x95 =
/// 0x02750000, fogona_supervisor.h). Its observer is in OBSERVER's page.
const DVDD_WRITE: usize = 0x0901_e000;
const _: () = assert!(motor::DVDD == 0x95, "the write channel mapped (fogona_supervisor.h) is APID 0x95's");
/// The SPMI arbiter's core page, mapped read-only (phys 0x01c40000,
/// fogona_supervisor.h): its version, its APID count and the APID-to-PPID
/// table (motor.rs `Arbiter`).
const ARBITER_CORE: usize = 0x0901_c000;

/// A word of the arbiter's core page (offsets in the page, whole words).
fn arbiter_read(offset: u16) -> Option<u32> {
    if offset >= 0x1000 || offset % 4 != 0 {
        return None;
    }
    Some(unsafe { ((ARBITER_CORE + usize::from(offset)) as *const u32).read_volatile() })
}

fn observer_apid(apid: u8, register: u8) -> Option<u8> {
    match apid {
        0x80..=0x9f => observer_read(OBSERVER + usize::from(apid - 0x80) * 0x80, register),
        0x20..=0x3f => observer_read(OBSERVER_20 + usize::from(apid - 0x20) * 0x80, register),
        _ => None,
    }
}

/// EXT_WRITEL of one byte on motor::MOTOR's channel (as `pon_write`): the
/// arbiter's status (1 done, 2 failed, 4 denied, 8 dropped; 0 no answer).
/// Only ever called through motor.rs `bring_up` (behind its gate) and,
/// once that found the motor ready, by `Motor::set`.
fn motor_write(register: u8, byte: u8) -> u8 {
    channel_write(MOTOR_WRITE, register, byte)
}

/// EXT_WRITEL of one byte on motor::DVDD's channel: only through motor.rs
/// `bring_up_pin` (behind its gate) and `switch`, once that found it ready.
fn dvdd_write(register: u8, byte: u8) -> u8 {
    channel_write(DVDD_WRITE, register, byte)
}

fn channel_write(channel: usize, register: u8, byte: u8) -> u8 {
    unsafe {
        let base = channel as *mut u32;
        base.add(4).write_volatile(u32::from(byte));
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
        base.write_volatile(u32::from(register) << 4);
        core::arch::asm!("dsb sy", options(nostack, preserves_flags));
        for _ in 0..2048 {
            let status = base.add(2).read_volatile() & 15;
            if status != 0 {
                return status as u8;
            }
        }
    }
    0
}

/// Passes of Power's loop (one every few ms, below) on which an off that the
/// arbiter refused is tried again before Power stops waking for it.
const OFF_RETRIES: u8 = 200;

struct Motor {
    survey: motor::Survey,
    refusal: Option<motor::Refusal>,
    state: u8,
    player: motor::Player,
    /// An off the arbiter refused: tried again on every pass (and Power
    /// wakes for it every 5 ms this many more times).
    stuck: u8,
}

impl Motor {
    /// Every boot: the reads (the arbiter's table among them), the gate, and
    /// only then GPIO9 set up as the
    /// stock kernel leaves it (level low, a digital output, enabled), each
    /// register read back before the next is written (motor.rs `bring_up`).
    fn start() -> Self {
        let s = motor::bring_up(observer_apid, arbiter_read, motor_write);
        Self { survey: s.survey, refusal: s.refusal, state: s.state, player: motor::Player::new(), stuck: 0 }
    }

    fn set(&mut self, on: bool) {
        if self.state != motor::STATE_READY {
            return;
        }
        let mut write = motor_write;
        if motor::apply(&motor::level_writes(on), &mut write).is_ok() {
            return;
        }
        // The bus refused: never leave it on, nor half on.
        self.player.stop();
        let mut refused = None;
        for _ in 0..3 {
            match motor::apply(&motor::level_writes(false), &mut write) {
                Ok(()) => return,
                Err(r) => refused = Some(r),
            }
        }
        // Off would not go through: no more patterns this boot, and off is
        // tried again on every pass until it does.
        self.state = motor::STATE_WRITE_FAILED;
        self.refusal = refused;
        self.stuck = OFF_RETRIES;
    }

    /// An off that was refused, tried again.
    fn unstick(&mut self) {
        if self.stuck > 0 {
            let mut write = motor_write;
            self.stuck = if motor::apply(&motor::level_writes(false), &mut write).is_ok() { 0 } else { self.stuck - 1 };
        }
    }

    fn report(&self, m: &mut Message) {
        let r = self.survey.report(self.state, self.refusal);
        m.data.copy_from_slice(&r[..32]);
        m.tail.copy_from_slice(&r[32..]);
    }
}

/// The front camera's DVDD enable (PM6125 GPIO1), switched for Camera
/// (protocol.rs CAMERA_DVDD). Set up on Camera's first request, from the
/// table the motor's bring-up read at boot; never written unless that table
/// gives GPIO1 APID 0x95 alone and 0x95 is an LV/MV GPIO.
struct Dvdd {
    /// STATE_UNKNOWN until Camera first asks.
    state: u8,
    survey: motor::Survey,
    refusal: Option<motor::Refusal>,
}

impl Hardware {
    /// EXECUTE CAMERA_DVDD on/off from Camera: the level written and read
    /// back; the reply's value the state, the pin's report in data and tail.
    pub fn camera_dvdd(&mut self, on: bool) -> Message {
        if self.dvdd.state == motor::STATE_UNKNOWN {
            let s = motor::bring_up_pin(motor::DVDD_PIN, self.motor.survey.arbiter, observer_apid, dvdd_write);
            self.dvdd = Dvdd { state: s.state, survey: s.survey, refusal: s.refusal };
        }
        if self.dvdd.state == motor::STATE_READY {
            match motor::switch(motor::DVDD_PIN, on, observer_apid, dvdd_write) {
                Ok(level) => self.dvdd.survey.level = Some(level),
                Err(r) => {
                    // Not as asked (and, if it was on, set low again): no more this boot.
                    self.dvdd.state = motor::STATE_WRITE_FAILED;
                    self.dvdd.refusal = Some(r);
                    self.dvdd.survey.level = observer_apid(motor::DVDD, motor::REG_SOURCE);
                }
            }
        }
        let mut reply = Message::result(u32::from(self.dvdd.state));
        let r = self.dvdd.survey.report(self.dvdd.state, self.dvdd.refusal);
        reply.data.copy_from_slice(&r[..32]);
        reply.tail.copy_from_slice(&r[32..]);
        reply
    }
}

impl Hardware {
    /// EXECUTE POWER_HAPTIC|count (protocol.rs): the pattern starts before
    /// the reply, as this phone's eccentric-mass motor plays it (motor::ERM:
    /// each pulse long enough to spin it up, each pause long enough for it
    /// to run down). `live`: the timekeeper wakes Power for each step's end;
    /// without it the pattern is played here with busy waits, cut to
    /// motor::SYNC_MAX_MS. The reply is the power key's reading (`key`).
    pub fn haptic(&mut self, count: u32, data: &[u8], now_us: u64, live: bool) -> Message {
        if self.motor.state == motor::STATE_READY {
            if let Some(p) = motor::Pattern::decode(count, data).map(|p| p.rendered(motor::ERM)) {
                if live {
                    let on = self.motor.player.start(p, now_us);
                    self.motor.set(on);
                } else {
                    if self.motor.player.stop().is_some() {
                        self.motor.set(false);
                    }
                    for (i, &ms) in p.cut(motor::SYNC_MAX_MS).steps().iter().enumerate() {
                        self.motor.set(i % 2 == 0);
                        if self.motor.state != motor::STATE_READY {
                            break;
                        }
                        spin_us(u64::from(ms) * 1000);
                    }
                    self.motor.set(false);
                }
            }
        }
        let mut reply = key();
        self.motor.report(&mut reply);
        reply
    }

    /// GET POWER_HAPTIC: the motor's report.
    pub fn motor_status(&self) -> Message {
        let mut reply = Message::result(0);
        self.motor.report(&mut reply);
        reply
    }

    /// GET POWER_HAPTIC|1: the arbiter's table as the gate searched it (the
    /// version in value, the features word in arg, every APID of a PM6125
    /// GPIO in data and tail; motor.rs `Arbiter::report`).
    pub fn motor_table(&self) -> Message {
        let (version, features, r) = self.motor.survey.arbiter.report();
        let mut reply = Message::result(version).with_arg(features);
        reply.data.copy_from_slice(&r[..32]);
        reply.tail.copy_from_slice(&r[32..]);
        reply
    }

    /// Ends the step that is due (called on every pass of Power's loop).
    pub fn motor_tick(&mut self, now_us: u64) {
        if let Some(on) = self.motor.player.advance(now_us) {
            self.motor.set(on);
        }
        self.motor.unstick();
    }

    /// Milliseconds until the motor's step ends, while a pattern plays (or
    /// until a refused off is tried again).
    pub fn motor_wake_ms(&self, now_us: u64) -> Option<u64> {
        self.motor.player.wake_in_ms(now_us).or((self.motor.stuck > 0).then_some(5))
    }

    pub fn motor_playing(&self) -> bool {
        self.motor.player.playing()
    }
}

fn spin_us(us: u64) {
    let (frequency, start): (u64, u64);
    unsafe {
        core::arch::asm!("mrs {}, cntfrq_el0", out(reg) frequency);
        core::arch::asm!("isb", "mrs {}, cntvct_el0", out(reg) start);
    }
    let span = frequency * us / 1_000_000;
    loop {
        let now: u64;
        unsafe { core::arch::asm!("isb", "mrs {}, cntvct_el0", out(reg) now) };
        if now.wrapping_sub(start) >= span {
            break;
        }
    }
}

pub fn key() -> Message {
    let keys = pon_read(RT_STS);
    #[cfg(daily_audio)]
    {
        // PM6125 GPIO5 is active low (PPID 0xc4, APID 0x98).
        // RESIN is volume-down on PON Gen2, bit 1 of RT_STS.
        let up = observer_read(0x0900_0c00, RT_STS);
        let sample = match (up, keys) {
            (Some(gpio), Some(pon)) => 4 | u32::from(gpio & 1 == 0) | u32::from(pon & 2),
            _ => 0,
        };
        unsafe { (0x0901_5004 as *mut u32).write_volatile(sample) };
    }
    match (pon_read(SUBTYPE), keys) {
        (Some(4), Some(keys)) => Message::result(u32::from(keys & 1)),
        _ => Message::error(OFFLINE),
    }
}

pub fn command(value: u32) -> Message {
    match value {
        0 | 1 => Message::result(value), // The Open Runtime handles scanout and the lock screen.
        2 => {
            extern "C" {
                fn fogona_power_off();
            }
            restart::shutdown(pon_read, pon_write, || {
                let frequency: u64;
                let start: u64;
                unsafe {
                    core::arch::asm!("mrs {}, cntfrq_el0", out(reg) frequency);
                    core::arch::asm!("mrs {}, cntvct_el0", out(reg) start);
                }
                loop {
                    let now: u64;
                    unsafe { core::arch::asm!("mrs {}, cntvct_el0", out(reg) now) };
                    if now.wrapping_sub(start) >= frequency.div_ceil(10_000) { break; }
                }
            }, || unsafe { fogona_power_off() });
            Message::error(OFFLINE) // A successful power-off never returns.
        }
        3 => {
            extern "C" {
                fn fogona_reboot();
            }
            unsafe { fogona_reboot() };
            Message::error(OFFLINE) // A successful warm reboot never returns.
        }
        _ => Message::error(INVALID),
    }
}

#[path = "gauge.rs"]
mod gauge;

struct Se1Bus {
    configured: bool,
    last_irq: u32,
}

impl Se1Bus {
    fn new() -> Self {
        Self { configured: false, last_irq: 0 }
    }
    fn ready(&mut self) -> bool {
        if !self.configured {
            // SE1 vote mask: M/S AHB + CORE + CORE_2X + S1 (bit 11) = 0x0bc0.
            self.configured = gauge::CHARGER_BUS.configure_with(0x0bc0);
        }
        self.configured
    }
    fn publish_diag(&self) {
        let base = gauge::TELEMETRY_BASE as *mut u32;
        let branch = gauge::CHARGER_BUS.raw_branch();
        let proto = if branch & (1 << 31) == 0 {
            gauge::CHARGER_BUS.raw_reg(0x68)
        } else {
            0xdead_0001
        };
        let ios = if branch & (1 << 31) == 0 {
            (gauge::CHARGER_BUS.raw_reg(0x908) & 0xffff)
                | ((gauge::CHARGER_BUS.raw_reg(0x40) & 0xffff) << 16)
        } else {
            0
        };
        let gpio = gauge::CHARGER_BUS.raw_gpio();
        unsafe {
            base.add(8).write_volatile(branch);
            base.add(9).write_volatile(proto);
            base.add(10).write_volatile(ios);
            base.add(11).write_volatile(gpio);
            base.add(12).write_volatile(self.last_irq);
        }
    }
}

impl charger::Bus for Se1Bus {
    fn read(&mut self, addr: u8, reg: u8) -> Option<u8> {
        if !self.ready() {
            return None;
        }
        let (v, irq) = gauge::CHARGER_BUS.byte_with_irq(addr, reg);
        self.last_irq = irq;
        if v.is_none() {
            self.configured = false;
        }
        v
    }
    fn write(&mut self, addr: u8, reg: u8, value: u8) -> Option<()> {
        if !self.ready() {
            return None;
        }
        if gauge::CHARGER_BUS.write_byte(addr, reg, value) {
            Some(())
        } else {
            self.configured = false;
            None
        }
    }
}

pub fn battery_percent() -> i32 {
    gauge::sample().map_or(-1, |r| i32::from(r.soc))
}
pub fn read() -> Message {
    gauge::sample().map_or_else(|| Message::error(OFFLINE), |r| Message::result(r.soc.into()).with_arg(r.mv.into()))
}
pub fn radio_rails(_: bool) -> Message {
    Message::error(OFFLINE)
}

/// Battery thermal protection thresholds (milli-degrees C): warm 42 °C, hot 47 °C, critical 60 °C.
pub const ZONE: Zone = Zone {
    warm: 42_000,
    hot: 47_000,
    critical: 60_000,
    hysteresis: 3_000,
};
pub struct Hardware {
    pub charger: Charger,
    se1: Se1Bus,
    motor: Motor,
    torch: torch::Light,
    dvdd: Dvdd,
}

#[cfg(daily_audio)]
const ACCEL_MAGIC: u32 = 0x4343_4156;
#[cfg(daily_audio)]
const ACCEL_PAGE: usize = 0x0901_a000;

// No programmable operating points on this board yet. Keep the boot clocks.
impl Hardware {
    pub fn start() -> Self {
        Self {
            charger: Charger::new(),
            se1: Se1Bus::new(),
            motor: Motor::start(),
            torch: torch::Light::probe(),
            dvdd: Dvdd { state: motor::STATE_UNKNOWN, survey: motor::Survey::default(), refusal: None },
        }
    }
    pub fn start_point(&self) -> usize { 0 }
}

impl Board for Hardware {
    fn temperature(&mut self) -> Reading {
        match gauge::sample() {
            Some(r) => match r.temp_mc {
                Some(mc) => Reading::Ok(mc),
                None => Reading::Failed,
            },
            None => Reading::Absent,
        }
    }
    fn charge(&mut self, battery_mc: Option<i32>, now: u64) -> [u32; 2] {
        // Bootstrap writes 1 to telemetry word 16 on USB SET_CONFIGURATION, 0 on disconnect/reset.
        let usb_host = unsafe { (gauge::TELEMETRY_BASE as *const u32).add(16).read_volatile() != 0 };
        self.charger.usb_host(usb_host);
        let report = self.charger.tick(&mut self.se1, &FOGONA_CANDIDATES, battery_mc, now);
        self.se1.publish_diag();
        let words = report.words();
        unsafe {
            let base = gauge::TELEMETRY_BASE as *mut u32;
            base.add(5).write_volatile(words[0]);
            base.add(6).write_volatile(words[1]);
            base.add(7).write_volatile(self.charger.raw_id());
            base.add(13).write_volatile(self.charger.raw_typec_id());
            base.add(14).write_volatile(self.charger.typec_ma());
        }
        words
    }
    fn load_percent(&mut self) -> Option<u32> {
        None
    }
    fn opps(&self) -> &'static [Opp] {
        &[]
    }
    fn apply(&mut self, _: DvfsStep) -> bool {
        false
    }
    fn power(&mut self, value: u32) -> bool {
        command(value).op == OK
    }
    fn screen_peripherals(&mut self, _: bool) {}
    fn publish(&mut self, _: &Snapshot) {}
    fn accel_sample(&mut self) -> Option<AccelSample> {
        #[cfg(daily_audio)]
        {
            let base = ACCEL_PAGE as *const u32;
            let magic = unsafe { base.read_volatile() };
            if magic != ACCEL_MAGIC {
                return None;
            }
            // Radio (core 3 under SMP) writes x/y/z/chip_id, fences, then increments seq.
            // Retry briefly if a sample update races with our read on core 0.
            for _ in 0..4 {
                let seq1 = unsafe { base.add(3).read_volatile() };
                unsafe { core::arch::asm!("dmb ishld", options(nostack, preserves_flags)) };
                let state = unsafe { base.add(1).read_volatile() };
                let chip_id = unsafe { base.add(2).read_volatile() };
                let x = unsafe { base.add(4).read_volatile() } as i32;
                let y = unsafe { base.add(5).read_volatile() } as i32;
                let z = unsafe { base.add(6).read_volatile() } as i32;
                unsafe { core::arch::asm!("dmb ishld", options(nostack, preserves_flags)) };
                let seq2 = unsafe { base.add(3).read_volatile() };
                if seq1 == seq2 {
                    return Some(AccelSample {
                        state,
                        chip: (chip_id >> 8) as u8,
                        id: chip_id as u8,
                        seq: seq1,
                        x_um_s2: x,
                        y_um_s2: y,
                        z_um_s2: z,
                    });
                }
            }
            return None;
        }
        #[cfg(not(daily_audio))]
        None
    }
}

#[cfg(daily_audio)]
pub fn speakers(enable: bool) -> Message {
    if gauge::speakers(enable) { Message::result(1) } else { Message::error(OFFLINE) }
}
