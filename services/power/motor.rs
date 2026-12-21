//! The vibration motor's decisions: which PMIC peripheral may be driven, how
//! it is switched, and when a pattern's steps begin and end. Nothing here
//! touches hardware: the board (targets/moto-g-play-2024/power.rs) reads and
//! writes the registers and Power's loop (process.rs) asks for the next
//! deadline. Host-tested: `rustc --edition=2021 --test -O services/power/motor.rs`.
//!
//! The handset's motor (stock device tree, dtbo of U1TFS34.100-35-14-1-21:
//! `ldo_vib`, "moto,vibrator-ldo", `moto,vib-ldo-gpio = <&pm6125_gpios 9 0>`,
//! pinctrl `vib_ldo_en_default`: gpio9, function "normal", input-disable) is
//! an eccentric-mass motor whose LDO is enabled by PM6125 GPIO9, active high.
//! Motorola's driver for it (drivers/misc/ldo_vibrator_mmi/moto_ldo_vibrator.c)
//! does nothing but `gpio_direction_output(gpio, 1)` and `(gpio, 0)`, and
//! never plays less than 50 ms (MOTO_VIB_MIN_PLAY_MS). No voltage, current or
//! drive setting is declared for the pin, so none is written here: only the
//! three registers Linux's pinctrl-spmi-gpio writes to make an LV/MV GPIO a
//! push-pull output at a level (below), with the values it writes.
//!
//! Which pin a write reaches is the SPMI arbiter's business: a write on an
//! APID's channel goes to the peripheral (PPID) its APID-to-PPID table names
//! for that APID, and the APIDs are not in the order of the pins (on this
//! phone: 0x2d GPIO2, 0x2e GPIO6, 0x2f GPIO9, then 0x95..=0x9a GPIO1, 3, 4,
//! 5, 7, 8; the stock bootloader's SPMI channel table and the live table
//! agree). So before the first write, every boot, Power reads the whole
//! table in the arbiter's core (mapped read-only, fogona_supervisor.h),
//! finds the APIDs whose entry names PM6125 GPIO9 (PPID 0x0c8: SID 0,
//! peripheral 0xc8), and drives the motor only if there is exactly one and it
//! is MOTOR, the APID whose write channel and observer page the supervisor
//! maps into Power (`Arbiter`). Through that observer page it then reads
//! that APID's TYPE and SUBTYPE (an LV/MV GPIO, so its registers are where
//! these writes put them) and its registers. Anything else, and the motor is
//! never written; what was found (the APID of every PM6125 GPIO) is in
//! Power's second report (`Arbiter::report`) for the log.

/// A pattern has at most this many steps: ms on, off, on ... (the design's
/// longest, `error`, has five).
pub const MAX_STEPS: usize = 8;
/// No step lasts longer than this (a pattern from Runtime is clamped, and
/// so is a step as the motor plays it, `Render`).
pub const MAX_STEP_MS: u16 = 500;
/// The shortest on-step accepted from Runtime (a step of 0 ms would not be
/// a step). What the motor needs to be felt is `Render`'s.
pub const MIN_ON_MS: u16 = 4;
/// Where no timekeeper wakes Power (an older supervisor), a pattern is
/// played at once with busy waits, and cut to this many ms (ending off) so
/// Power, and the Open Runtime's next request on its lane, is not held
/// longer than a frame (16.7 ms). Every pattern is then its first pulse,
/// at most 16 ms; with the timekeeper (the handset) it plays whole.
pub const SYNC_MAX_MS: u32 = 16;

/// How a motor plays the design's steps. The design's patterns
/// (tokens::haptic) are written for a motor that starts and stops at once:
/// a 4 ms tick. An eccentric-mass motor on a switched supply has neither a
/// drive level nor a brake: it takes tens of milliseconds to spin up, and
/// coasts on after the supply is cut. So each on-step is played
/// `kick + scale * ms` (a start-up the motor spends before it can be felt,
/// and the design's differences between tick, press and commit made large
/// enough to feel), each off-step `coast + ms` (the motor running down, so
/// two pulses stay two). Every step at most MAX_STEP_MS.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Render {
    pub kick: u16,
    pub scale: u16,
    pub coast: u16,
}

/// The Moto G Play 2024's motor. Played: tick 26, press 34, commit 42 ms;
/// success 38 · 80 · 38; warning 58 · 100 · 58; error 78 · 80 · 78 · 80 · 78.
/// The stock system never runs it under 50 ms (Motorola's floor), so commit
/// is just under what Android's lightest touch feels like on this phone and
/// tick a little more than half of it. Too faint on the phone: raise `kick`
/// (every pulse alike); too heavy or buzzy: lower it or `scale`.
pub const ERM: Render = Render { kick: 18, scale: 2, coast: 40 };

impl Render {
    /// Played as given (a motor that starts and stops at once).
    pub const EXACT: Render = Render { kick: 0, scale: 1, coast: 0 };

    pub fn on(&self, ms: u16) -> u16 {
        self.kick.saturating_add(self.scale.saturating_mul(ms)).min(MAX_STEP_MS)
    }
    pub fn off(&self, ms: u16) -> u16 {
        self.coast.saturating_add(ms).min(MAX_STEP_MS)
    }
}

// The motor's APID, and its pages.
/// PM6125 GPIO9's APID: the one whose write channel (phys 0x01e00000 +
/// 0x10000 n: 0x020f0000) and observer page (phys 0x03e00000 + 0x80 n, in the
/// page 0x03e01000) are mapped into Power, read in the stock bootloader's
/// SPMI channel table (entry 0x2f: SID 0, peripheral 0xc8, owner EE0) and
/// confirmed in the live table every boot (`Arbiter::check`).
pub const MOTOR: u8 = 0x2f;

/// A PM6125 pin Power drives: its PPID, and the APID whose write channel the
/// supervisor maps into Power for it (its observer channel is in a page
/// Power has too). Every boot the live table must give the PPID that APID,
/// and only that one (`Arbiter::check_pin`).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Pin {
    pub ppid: u16,
    pub apid: u8,
}
/// The vibration motor's LDO enable: PM6125 GPIO9.
pub const MOTOR_PIN: Pin = Pin { ppid: PPID_GPIO9, apid: MOTOR };
/// PM6125 GPIO1's APID (the stock bootloader's table and the live table of
/// 9 December: 95>0c0): the enable of the front sensor's 1.2 V DVDD (stock
/// `camera_ldo_8m_dvdd`, regulator-fixed, `gpio = <&pm6125_gpios 1 0>`,
/// enable-active-high; pinctrl output, input-disable, function normal),
/// switched for Camera (protocol.rs CAMERA_DVDD). Write channel phys
/// 0x01e00000 + 0x10000 * 0x95 = 0x02750000; observer in Power's page of
/// APIDs 0x80..=0x9f.
pub const DVDD: u8 = 0x95;
pub const DVDD_PIN: Pin = Pin { ppid: PPID_GPIO1, apid: DVDD };
/// The pins the table is searched for, in `Arbiter::finds` order.
pub const FLASH_PIN: Pin = Pin { ppid: 0x0c7, apid: 0x9a };
pub const FLASH_PWM: Pin = Pin { ppid: 0x1b3, apid: 0x9b };
pub const PINS: [Pin; 4] = [MOTOR_PIN, DVDD_PIN, FLASH_PIN, FLASH_PWM];
// The registers, as Linux names them (drivers/pinctrl/qcom/pinctrl-spmi-gpio.c,
// PMIC_GPIO_REG_*); U-Boot's drivers/gpio/qcom_pmic_gpio.c agrees.
pub const REG_TYPE: u8 = 0x04;
pub const REG_SUBTYPE: u8 = 0x05;
pub const REG_MODE: u8 = 0x40;
pub const REG_VIN: u8 = 0x41;
/// DIG_PULL_CTL and DIG_OUT_CTL (output buffer and drive strength): read
/// for the report only, never written (the stock pinctrl declares neither,
/// and Linux writes back what it found). A strength of 0 drives nothing.
pub const REG_PULL: u8 = 0x42;
pub const REG_SOURCE: u8 = 0x44;
pub const REG_OUT: u8 = 0x45;
pub const REG_ENABLE: u8 = 0x46;
pub const TYPE_GPIO: u8 = 0x10;
/// MODE_CTL of an LV/MV GPIO: bits 1:0 are the direction (0 input, 1
/// output, 2 both, 3 analog pass-through; PMIC_GPIO_REG_LV_MV_MODE_DIR_MASK).
/// The stock pin ("input-disable", then `gpio_direction_output`) is a
/// digital output: 0x01, as Linux writes it. Nothing else is in this
/// register for LV/MV, and it is never written otherwise.
///
/// (Until 9 December this wrote 0x10 and 0x90, the older GPIO layout's
/// "output" in bits 6:4 with a level guessed in bit 7: on an LV/MV GPIO
/// both are direction 0, an INPUT, so the pin never drove the motor.)
pub const MODE_OUTPUT: u8 = 0x01;
pub const MODE_MASK: u8 = 0x03;
/// DIG_OUT_SOURCE_CTL of an LV/MV GPIO: bit 7 inverts the source, bits 3:0
/// select it (0, "normal": a constant low). The level of an output in
/// function "normal" is therefore bit 7: 0x80 high (the motor on), 0x00 low.
/// Linux writes `out_value << 7 | function` here and nothing else.
pub const SOURCE_OFF: u8 = 0x00;
pub const SOURCE_ON: u8 = 0x80;
pub const SOURCE_MASK: u8 = 0x8f;
/// EN_CTL: bit 7, the peripheral enabled (Linux: `is_enabled << 7`).
pub const ENABLE: u8 = 0x80;

/// An LV/MV GPIO (GPIO_LV, GPIO_MV, GPIO_LV_VIN2, GPIO_MV_VIN3 and their
/// _CLK kinds, 0x10..=0x15, as Linux's `lv_mv_type`): the register layout
/// above. The older subtypes keep the direction and level in MODE_CTL.
pub fn lv_mv(subtype: u8) -> bool {
    (0x10..=0x15).contains(&subtype)
}

// The motor's state, as Power reports it (protocol.rs POWER_HAPTIC).
/// Not looked at (a board without a motor).
pub const STATE_UNKNOWN: u8 = 0;
/// Verified and set off: patterns are played.
pub const STATE_READY: u8 = 1;
/// The reads did not match: never written.
pub const STATE_NO_MOTOR: u8 = 2;
/// Verified, but a write to it failed or did not read back: not driven.
pub const STATE_WRITE_FAILED: u8 = 3;

/// Why the reads did not match (the report's `why` byte, with the APID and
/// the value read).
pub const WHY_NONE: u8 = 0;
/// A register could not be read (`value` is the register).
pub const WHY_UNREAD: u8 = 1;
/// Not a GPIO (`value` is its TYPE).
pub const WHY_NOT_GPIO: u8 = 2;
/// A GPIO, but not an LV/MV one (`value` is its SUBTYPE).
pub const WHY_SUBTYPE: u8 = 3;
/// State 3: the arbiter did not complete a write to MOTOR (`apid` holds
/// the register, `value` the arbiter's status: 0 no answer, 2 failed, 4
/// denied, 8 dropped).
pub const WHY_WRITE: u8 = 4;
/// State 3: a register read back otherwise than written (`apid` holds the
/// register, `value` the byte read, 0xff unread).
pub const WHY_READBACK: u8 = 5;
/// State 2: the arbiter or its table is not as this reads it: `apid` 0 its
/// version (`value` the version's top byte, 0xff unread), 1 its APID count
/// (`value` the count, at most 0xff: none, or more than the mapped page
/// holds), 2 an entry not read (`value` the APID's low byte).
pub const WHY_ARBITER: u8 = 6;
/// State 2: no APID's entry names PM6125 GPIO9.
pub const WHY_ABSENT: u8 = 7;
/// State 2: more than one does (`apid` the first one's low byte, `value` how
/// many, at most 0xff).
pub const WHY_TWICE: u8 = 8;
/// State 2: exactly one does, but not MOTOR, the APID whose pages are mapped
/// (`apid` and `value` its low and high byte).
pub const WHY_ELSEWHERE: u8 = 9;

// The SPMI arbiter's core (v5; stock dt "core", 0x1c40000 + 0x1100), as
// Linux reads it at probe (drivers/spmi/spmi-pmic-arb.c): PMIC_ARB_VERSION,
// PMIC_ARB_FEATURES (its APID count in bits 10:0) and the APID-to-PPID table
// (pmic_arb_apid_map_offset_v5: 0x900 + 4 n; the PPID in bits 19:8, 0 an
// unused APID). Offsets in the core page.
pub const ARB_VERSION: u16 = 0x000;
pub const ARB_FEATURES: u16 = 0x004;
pub const ARB_APID_MAP: u16 = 0x900;
/// Versions 5 and 6 keep the table there (PMIC_ARB_VERSION_V5_MIN; from
/// PMIC_ARB_VERSION_V7_MIN it moves).
pub const ARB_V5_MIN: u32 = 0x5000_0000;
pub const ARB_V7_MIN: u32 = 0x7000_0000;
pub const ARB_APIDS: u32 = 0x7ff;
/// The entries one page holds after 0x900 (the core region is 0x1100: a v5
/// may have up to 512, this phone has 256). A longer table is refused: an
/// entry for GPIO9 could hide beyond the page.
pub const TABLE_MAX: u16 = (0x1000 - ARB_APID_MAP) / 4;
/// PM6125 GPIO9's PPID: SID 0 (pm6125@0), peripheral 0xc8 (pinctrl@c000, a
/// GPIO every 0x100 from GPIO1; GPIO5 is 0xc4, the volume-up key).
pub const PPID_GPIO9: u16 = 0x0c8;
/// PM6125 GPIO1's PPID: SID 0, peripheral 0xc0.
pub const PPID_GPIO1: u16 = 0x0c0;
/// The PM6125's GPIOs, for the log: GPIO1 0x0c0 to GPIO9 0x0c8.
pub const PPID_GPIOS: core::ops::RangeInclusive<u16> = 0x0c0..=0x0c8;
/// How many APIDs of the GPIOs Power keeps for the report.
pub const BLOCK: usize = 12;

/// The PPID in an APID's table entry.
pub fn ppid(entry: u32) -> u16 {
    ((entry >> 8) & 0xfff) as u16
}

/// The APIDs whose entry names a pin's PPID: how many, the first, and the
/// entry of the APID mapped for it, as read.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Find {
    pub matches: u16,
    pub first: Option<u16>,
    pub entry: Option<u32>,
}

/// What the arbiter's core says. `None`: not read (no core page).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Arbiter {
    pub version: Option<u32>,
    pub features: Option<u32>,
    /// The APIDs searched (the count, when it was usable).
    pub searched: u16,
    /// The first APID whose entry could not be read.
    pub unread: Option<u16>,
    /// For each of PINS: the APIDs whose entry names its PPID.
    pub finds: [Find; PINS.len()],
    /// Every APID of a PM6125 GPIO, in APID order: (APID, PPID), the first
    /// BLOCK of them, and how many there were.
    pub block: [(u16, u16); BLOCK],
    pub block_len: u8,
    pub block_total: u16,
}

impl Arbiter {
    /// Reads only: `read(offset)` of a 32-bit word in the core page. The
    /// whole table is searched when its count is usable (a v5, 1..=TABLE_MAX).
    pub fn take(mut read: impl FnMut(u16) -> Option<u32>) -> Self {
        let mut a = Arbiter { version: read(ARB_VERSION), features: read(ARB_FEATURES), ..Arbiter::default() };
        let count = a.features.map_or(0, |f| f & ARB_APIDS);
        if !a.version.is_some_and(|v| (ARB_V5_MIN..ARB_V7_MIN).contains(&v)) || count == 0 || count > u32::from(TABLE_MAX) {
            return a;
        }
        a.searched = count as u16;
        for n in 0..a.searched {
            let Some(e) = read(ARB_APID_MAP + 4 * n) else {
                a.unread.get_or_insert(n);
                continue;
            };
            for (f, pin) in a.finds.iter_mut().zip(PINS) {
                if n == u16::from(pin.apid) {
                    f.entry = Some(e);
                }
            }
            if e == 0 {
                continue;
            }
            let p = ppid(e);
            for (f, pin) in a.finds.iter_mut().zip(PINS) {
                if p == pin.ppid {
                    f.matches += 1;
                    f.first.get_or_insert(n);
                }
            }
            if PPID_GPIOS.contains(&p) {
                if usize::from(a.block_len) < BLOCK {
                    a.block[usize::from(a.block_len)] = (n, p);
                    a.block_len += 1;
                }
                a.block_total += 1;
            }
        }
        a
    }

    /// What the search found for `pin` (nothing for a pin not in PINS).
    pub fn find(&self, pin: Pin) -> Find {
        PINS.iter().position(|&p| p == pin).map_or(Find::default(), |i| self.finds[i])
    }

    /// The motor's gate: `check_pin(MOTOR_PIN)`.
    pub fn check(&self) -> Result<(), Refusal> {
        self.check_pin(MOTOR_PIN)
    }

    /// Ok only when the whole table was read, exactly one APID names the
    /// pin's PPID, and it is the pin's APID (the one whose pages are mapped).
    pub fn check_pin(&self, pin: Pin) -> Result<(), Refusal> {
        let version = self.version.ok_or(Refusal { why: WHY_ARBITER, apid: 0, value: 0xff })?;
        if !(ARB_V5_MIN..ARB_V7_MIN).contains(&version) {
            return Err(Refusal { why: WHY_ARBITER, apid: 0, value: (version >> 24) as u8 });
        }
        let count = self.features.ok_or(Refusal { why: WHY_ARBITER, apid: 1, value: 0xff })? & ARB_APIDS;
        if count == 0 || count > u32::from(TABLE_MAX) || u32::from(self.searched) != count {
            return Err(Refusal { why: WHY_ARBITER, apid: 1, value: count.min(0xff) as u8 });
        }
        if let Some(n) = self.unread {
            return Err(Refusal { why: WHY_ARBITER, apid: 2, value: n as u8 });
        }
        if !PINS.contains(&pin) {
            return Err(Refusal { why: WHY_ABSENT, apid: 0, value: 0 });
        }
        let f = self.find(pin);
        match (f.matches, f.first) {
            (1, Some(n)) if n == u16::from(pin.apid) => Ok(()),
            (1, Some(n)) => Err(Refusal { why: WHY_ELSEWHERE, apid: n as u8, value: (n >> 8) as u8 }),
            (0, _) | (_, None) => Err(Refusal { why: WHY_ABSENT, apid: 0, value: 0 }),
            (m, Some(n)) => Err(Refusal { why: WHY_TWICE, apid: n as u8, value: m.min(0xff) as u8 }),
        }
    }

    /// Power's second report (protocol.rs GET POWER_HAPTIC|1): the version
    /// and the features word (value and arg; 0xffffffff not read), then in
    /// data and tail: 0 how many APIDs name a PM6125 GPIO (at most 0xff),
    /// 1 how many follow, 2..38 that many (APID low, APID high, PPID low
    /// byte: 0xc0 GPIO1 .. 0xc8 GPIO9), 38..40 the APIDs searched.
    pub fn report(&self) -> (u32, u32, [u8; 40]) {
        let mut r = [0xffu8; 40];
        r[0] = self.block_total.min(0xff) as u8;
        r[1] = self.block_len;
        for (i, &(n, p)) in self.block[..usize::from(self.block_len)].iter().enumerate() {
            r[2 + 3 * i..5 + 3 * i].copy_from_slice(&[n as u8, (n >> 8) as u8, p as u8]);
        }
        r[38..40].copy_from_slice(&self.searched.to_le_bytes());
        (self.version.unwrap_or(u32::MAX), self.features.unwrap_or(u32::MAX), r)
    }
}

/// The one write that switches the motor once it is set up: the output's
/// level (on MOTOR's channel). The pin's direction stays an output.
pub fn level_writes(on: bool) -> [(u8, u8); 1] {
    [(REG_SOURCE, if on { SOURCE_ON } else { SOURCE_OFF })]
}

/// The set-up, in order, each with the bits read back: the level low first,
/// then the pin an output, then the peripheral enabled. So the pin is never
/// an output at a level it had before (Linux writes MODE_CTL before the
/// level: a pin found high would be driven high for a moment).
pub const SET_UP: [(u8, u8, u8); 3] = [
    (REG_SOURCE, SOURCE_OFF, SOURCE_MASK),
    (REG_MODE, MODE_OUTPUT, MODE_MASK),
    (REG_ENABLE, ENABLE, ENABLE),
];

/// Make every write (each is tried whatever the others did): the first one
/// the arbiter did not complete, if any. `write(register, byte)` returns
/// the arbiter's status (1 done).
pub fn apply(writes: &[(u8, u8)], write: &mut impl FnMut(u8, u8) -> u8) -> Result<(), Refusal> {
    let mut first = Ok(());
    for &(reg, byte) in writes {
        let status = write(reg, byte);
        if status != 1 && first.is_ok() {
            first = Err(Refusal { why: WHY_WRITE, apid: reg, value: status });
        }
    }
    first
}

/// What a boot found and did.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Start {
    pub survey: Survey,
    pub state: u8,
    /// Why the motor is not driven (state 2 or 3).
    pub refusal: Option<Refusal>,
}

/// Every boot: the reads, the gate, and only once it passed the set-up
/// (SET_UP), one register at a time, each read back before the next is
/// written. `read(apid, register)` is the observer; `table(offset)` a word
/// of the arbiter's core; `write(register, byte)` is MOTOR's write channel
/// and is never called unless the gate passed.
/// A write or read-back that fails stops the set-up there (the pin is not
/// made an output unless its level reads back low) and leaves the motor not
/// driven (state 3), with the level set low again.
pub fn bring_up(
    read: impl FnMut(u8, u8) -> Option<u8>,
    table: impl FnMut(u16) -> Option<u32>,
    write: impl FnMut(u8, u8) -> u8,
) -> Start {
    bring_up_pin(MOTOR_PIN, Arbiter::take(table), read, write)
}

/// The same for any of PINS, with the table already read (`arbiter`):
/// `write(register, byte)` is that pin's write channel.
pub fn bring_up_pin(
    pin: Pin,
    arbiter: Arbiter,
    mut read: impl FnMut(u8, u8) -> Option<u8>,
    mut write: impl FnMut(u8, u8) -> u8,
) -> Start {
    let mut survey = Survey::take_pin(pin, &mut read);
    survey.arbiter = arbiter;
    if let Err(refusal) = survey.check() {
        return Start { survey, state: STATE_NO_MOTOR, refusal: Some(refusal) };
    }
    let mut failed = None;
    for (reg, byte, mask) in SET_UP {
        let status = write(reg, byte);
        if status != 1 {
            failed = Some(Refusal { why: WHY_WRITE, apid: reg, value: status });
            break;
        }
        let got = read(pin.apid, reg);
        if got.map(|g| g & mask) != Some(byte & mask) {
            failed = Some(Refusal { why: WHY_READBACK, apid: reg, value: got.unwrap_or(0xff) });
            break;
        }
    }
    match failed {
        None => Start { survey, state: STATE_READY, refusal: None },
        Some(refusal) => {
            let _ = apply(&level_writes(false), &mut write);
            Start { survey, state: STATE_WRITE_FAILED, refusal: Some(refusal) }
        }
    }
}

/// Set a pin that came up (STATE_READY) high or low, and read the level
/// back: the byte read, or why not (WHY_WRITE with the arbiter's status,
/// WHY_READBACK with the byte read). A level that does not read back as
/// asked is set low again. For a pin switched now and then (the camera's
/// supply); the motor's steps are not read back (each would wait on the bus).
pub fn switch(
    pin: Pin,
    on: bool,
    mut read: impl FnMut(u8, u8) -> Option<u8>,
    mut write: impl FnMut(u8, u8) -> u8,
) -> Result<u8, Refusal> {
    let [(reg, byte)] = level_writes(on);
    let status = write(reg, byte);
    let result = if status != 1 {
        Err(Refusal { why: WHY_WRITE, apid: reg, value: status })
    } else {
        match read(pin.apid, reg) {
            Some(g) if g & SOURCE_MASK == byte & SOURCE_MASK => Ok(g),
            got => Err(Refusal { why: WHY_READBACK, apid: reg, value: got.unwrap_or(0xff) }),
        }
    };
    if result.is_err() && on {
        let _ = apply(&level_writes(false), &mut write);
    }
    result
}

/// What the reads found. `None`: the observer did not answer.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Survey {
    /// The pin surveyed.
    pub pin: Pin,
    /// Its TYPE and SUBTYPE.
    pub kind: Option<u8>,
    pub subtype: Option<u8>,
    /// Its MODE_CTL, DIG_VIN_CTL, DIG_OUT_SOURCE_CTL and EN_CTL as found.
    pub mode: Option<u8>,
    pub vin: Option<u8>,
    pub source: Option<u8>,
    pub enable: Option<u8>,
    /// Its DIG_OUT_CTL and DIG_PULL_CTL as found (the report only).
    pub out: Option<u8>,
    pub pull: Option<u8>,
    /// The arbiter's table (`bring_up` reads it; `take` leaves it unread).
    pub arbiter: Arbiter,
    /// The level last read back after a `switch` (the report only).
    pub level: Option<u8>,
}

/// A failed check: why, which APID, the value read.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Refusal {
    pub why: u8,
    pub apid: u8,
    pub value: u8,
}

impl Survey {
    /// MOTOR's registers through its observer, reads only: `read(apid, register)`.
    pub fn take(read: impl FnMut(u8, u8) -> Option<u8>) -> Self {
        Self::take_pin(MOTOR_PIN, read)
    }

    /// The same for `pin`.
    pub fn take_pin(pin: Pin, mut read: impl FnMut(u8, u8) -> Option<u8>) -> Self {
        let a = pin.apid;
        Survey {
            pin,
            kind: read(a, REG_TYPE),
            subtype: read(a, REG_SUBTYPE),
            mode: read(a, REG_MODE),
            vin: read(a, REG_VIN),
            source: read(a, REG_SOURCE),
            enable: read(a, REG_ENABLE),
            out: read(a, REG_OUT),
            pull: read(a, REG_PULL),
            arbiter: Arbiter::default(),
            level: None,
        }
    }

    /// The gate: the arbiter's table says the pin's APID, and only that
    /// APID, is its PPID; it is an LV/MV GPIO; its registers are readable.
    /// Ok means the pin's APID may be written.
    pub fn check(&self) -> Result<(), Refusal> {
        self.arbiter.check_pin(self.pin)?;
        let apid = self.pin.apid;
        let t = self.kind.ok_or(Refusal { why: WHY_UNREAD, apid, value: REG_TYPE })?;
        if t != TYPE_GPIO {
            return Err(Refusal { why: WHY_NOT_GPIO, apid, value: t });
        }
        let s = self.subtype.ok_or(Refusal { why: WHY_UNREAD, apid, value: REG_SUBTYPE })?;
        if !lv_mv(s) {
            return Err(Refusal { why: WHY_SUBTYPE, apid, value: s });
        }
        for (reg, v) in [(REG_MODE, self.mode), (REG_SOURCE, self.source), (REG_ENABLE, self.enable)] {
            if v.is_none() {
                return Err(Refusal { why: WHY_UNREAD, apid, value: reg });
            }
        }
        Ok(())
    }

    /// The report Power sends (protocol.rs POWER_HAPTIC): 40 bytes, data
    /// then tail. 0xff stands for a byte that could not be read.
    ///   0..4   magic b"VIB2"     4 state   5 why   6 why's APID   7 why's value
    ///   8 the pin's APID (the one driven)   9..11 the first APID the table
    ///   gives its PPID (0xffff none)   11..13 how many APIDs it gives it
    ///   13..17 the pin's APID's table entry (0xffffffff not read)
    ///   17 its TYPE  18 SUBTYPE  19 MODE_CTL  20 DIG_VIN_CTL
    ///   21 DIG_PULL_CTL  22 DIG_OUT_SOURCE_CTL  23 DIG_OUT_CTL  24 EN_CTL
    ///   25..27 the pin's PPID   27 the level last read back (`switch`)
    /// The registers as found, before any write. For state 3, `why` is
    /// WHY_WRITE or WHY_READBACK with the register in 6 and the arbiter's
    /// status or the byte read back in 7.
    pub fn report(&self, state: u8, refusal: Option<Refusal>) -> [u8; 40] {
        let b = |v: Option<u8>| v.unwrap_or(0xff);
        let a = &self.arbiter;
        let mut r = [0xffu8; 40];
        r[..4].copy_from_slice(&REPORT_MAGIC);
        r[4] = state;
        let f = refusal.unwrap_or(Refusal { why: WHY_NONE, apid: 0, value: 0 });
        r[5] = f.why;
        r[6] = f.apid;
        r[7] = f.value;
        let found = a.find(self.pin);
        r[8] = self.pin.apid;
        r[9..11].copy_from_slice(&found.first.unwrap_or(u16::MAX).to_le_bytes());
        r[11..13].copy_from_slice(&found.matches.to_le_bytes());
        r[13..17].copy_from_slice(&found.entry.unwrap_or(u32::MAX).to_le_bytes());
        for (i, v) in [self.kind, self.subtype, self.mode, self.vin, self.pull, self.source, self.out, self.enable].into_iter().enumerate() {
            r[17 + i] = b(v);
        }
        r[25..27].copy_from_slice(&self.pin.ppid.to_le_bytes());
        r[27] = b(self.level);
        r
    }
}

pub const REPORT_MAGIC: [u8; 4] = *b"VIB2";

/// A pattern: ms on, off, on ..., always starting on.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Pattern {
    steps: [u16; MAX_STEPS],
    len: u8,
}

impl Pattern {
    /// From a request: `count` steps as little-endian u16 ms in `data`.
    /// Steps are clamped to MAX_STEP_MS, on-steps raised to MIN_ON_MS, and
    /// a trailing off-step (which only waits) dropped. None for no steps,
    /// too many, or a first step of 0 ms.
    pub fn decode(count: u32, data: &[u8]) -> Option<Self> {
        let n = count as usize;
        if n == 0 || n > MAX_STEPS || data.len() < 2 * n {
            return None;
        }
        let mut p = Pattern::default();
        for i in 0..n {
            let ms = u16::from_le_bytes([data[2 * i], data[2 * i + 1]]).min(MAX_STEP_MS);
            if i == 0 && ms == 0 {
                return None;
            }
            p.steps[i] = if i % 2 == 0 { ms.max(MIN_ON_MS) } else { ms };
        }
        p.len = if n % 2 == 0 { n as u8 - 1 } else { n as u8 };
        Some(p)
    }

    pub fn steps(&self) -> &[u16] {
        &self.steps[..usize::from(self.len)]
    }

    /// The pattern as motor `r` plays it: on-steps (even) and off-steps
    /// (odd) each lengthened by its rule. The number of steps is kept.
    pub fn rendered(&self, r: Render) -> Self {
        let mut p = *self;
        let len = usize::from(p.len);
        for (i, ms) in p.steps[..len].iter_mut().enumerate() {
            *ms = if i % 2 == 0 { r.on(*ms) } else { r.off(*ms) };
        }
        p
    }

    /// The first steps that fit in `max_ms`, ending on an on-step (the
    /// motor goes off after it): for playing without the timekeeper.
    pub fn cut(&self, max_ms: u32) -> Self {
        let mut p = Pattern::default();
        let mut total = 0u32;
        for (i, &ms) in self.steps().iter().enumerate() {
            let take = (u32::from(ms)).min(max_ms.saturating_sub(total));
            if take == 0 {
                break;
            }
            p.steps[i] = take as u16;
            p.len = i as u8 + 1;
            total += take;
        }
        if p.len % 2 == 0 && p.len > 0 {
            p.len -= 1;
        }
        p
    }
}

/// Plays one pattern at a time; a new one replaces the one playing. Time in
/// microseconds. Each step lasts its full length from when it began: if
/// Power comes late to a step's end, the step it ends ran long, and the next
/// still gets its own length (a pulse is never cut short or skipped).
#[derive(Clone, Copy, Debug, Default)]
pub struct Player {
    pattern: Pattern,
    /// The step running, while `playing`.
    index: u8,
    end_us: u64,
    playing: bool,
}

impl Player {
    pub const fn new() -> Self {
        Player { pattern: Pattern { steps: [0; MAX_STEPS], len: 0 }, index: 0, end_us: 0, playing: false }
    }

    /// Begin `p` now: the motor goes on (true is returned: the level to set).
    pub fn start(&mut self, p: Pattern, now_us: u64) -> bool {
        self.pattern = p;
        self.index = 0;
        self.playing = p.len > 0;
        self.end_us = now_us + 1000 * u64::from(p.steps.first().copied().unwrap_or(0));
        self.playing
    }

    /// Whether a pattern is playing (the motor may be on).
    pub fn playing(&self) -> bool {
        self.playing
    }

    /// The level the motor must change to now, if any. At the end of the
    /// last step: Some(false), once.
    pub fn advance(&mut self, now_us: u64) -> Option<bool> {
        if !self.playing || now_us < self.end_us {
            return None;
        }
        self.index += 1;
        if self.index >= self.pattern.len {
            self.playing = false;
            return Some(false);
        }
        self.end_us = now_us + 1000 * u64::from(self.pattern.steps[usize::from(self.index)]);
        Some(self.index % 2 == 0)
    }

    /// Milliseconds until the current step ends (at least 1), while playing.
    pub fn wake_in_ms(&self, now_us: u64) -> Option<u64> {
        self.playing.then(|| self.end_us.saturating_sub(now_us).div_ceil(1000).max(1))
    }

    /// Stop: Some(false) if the motor may be on.
    pub fn stop(&mut self) -> Option<bool> {
        core::mem::replace(&mut self.playing, false).then_some(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn le(steps: &[u16]) -> Vec<u8> {
        steps.iter().flat_map(|s| s.to_le_bytes()).collect()
    }

    /// The design's six (tokens/motion.json › haptic), as Runtime sends them.
    const DESIGN: [(&str, &[u16]); 6] = [
        ("tick", &[4]),
        ("press", &[8]),
        ("commit", &[12]),
        ("success", &[10, 40, 10]),
        ("warning", &[20, 60, 20]),
        ("error", &[30, 40, 30, 40, 30]),
    ];

    #[test]
    fn the_design_patterns_decode_unchanged() {
        for (name, steps) in DESIGN {
            let p = Pattern::decode(steps.len() as u32, &le(steps)).unwrap();
            assert_eq!(p.steps(), steps, "{name}");
        }
    }

    #[test]
    fn the_handset_plays_them_long_enough_to_feel() {
        let played: Vec<Vec<u16>> = DESIGN
            .iter()
            .map(|(_, s)| Pattern::decode(s.len() as u32, &le(s)).unwrap().rendered(ERM).steps().to_vec())
            .collect();
        assert_eq!(
            played,
            [vec![26], vec![34], vec![42], vec![38, 80, 38], vec![58, 100, 58], vec![78, 80, 78, 80, 78]]
        );
        // Three strengths, each clearly more than the last, commit near Motorola's 50 ms
        // floor and not over it; every pause long enough for the motor to run down; the
        // longest (error) under 400 ms.
        assert!(played[0][0] < played[1][0] && played[1][0] < played[2][0]);
        assert!(played[2][0] <= 50 && played[2][0] >= 40);
        for p in &played {
            assert!(p.iter().skip(1).step_by(2).all(|&off| off >= 80), "{p:?}");
            assert!(p.iter().map(|&m| u32::from(m)).sum::<u32>() < 400, "{p:?}");
        }
        // Played exactly where the motor needs nothing (EXACT), and never past a step's limit.
        let e = Pattern::decode(5, &le(&[30, 40, 30, 40, 30])).unwrap();
        assert_eq!(e.rendered(Render::EXACT), e);
        let long = Pattern::decode(3, &le(&[400, 490, 400])).unwrap().rendered(ERM);
        assert_eq!(long.steps(), [MAX_STEP_MS; 3]);
    }

    #[test]
    fn decode_refuses_and_clamps() {
        assert_eq!(Pattern::decode(0, &[]), None, "no steps: a status question, not a pattern");
        assert_eq!(Pattern::decode(9, &le(&[1; 9])), None, "more than eight steps");
        assert_eq!(Pattern::decode(2, &le(&[4])), None, "fewer bytes than steps");
        assert_eq!(Pattern::decode(1, &le(&[0])), None, "a first step of nothing");
        let p = Pattern::decode(3, &le(&[60_000, 1, 1])).unwrap();
        assert_eq!(p.steps(), [MAX_STEP_MS, 1, MIN_ON_MS.max(1)]);
        // A trailing off-step only waits: dropped, so the pattern ends on.
        assert_eq!(Pattern::decode(2, &le(&[8, 100])).unwrap().steps(), [8]);
    }

    fn run(p: Pattern) -> Vec<(u64, bool)> {
        // The loop wakes exactly when asked: the motor's level over time (ms).
        let mut player = Player::new();
        let mut t = 0u64;
        let mut changes = vec![(0, player.start(p, 0))];
        while let Some(ms) = player.wake_in_ms(t * 1000) {
            t += ms;
            if let Some(level) = player.advance(t * 1000) {
                changes.push((t, level));
            }
        }
        changes
    }

    #[test]
    fn steps_alternate_and_always_end_off() {
        let p = |s: &[u16]| Pattern::decode(s.len() as u32, &le(s)).unwrap();
        assert_eq!(run(p(&[4])), [(0, true), (4, false)]);
        assert_eq!(run(p(&[10, 40, 10])), [(0, true), (10, false), (50, true), (60, false)]);
        assert_eq!(run(p(&[30, 40, 30, 40, 30])), [(0, true), (30, false), (70, true), (100, false), (140, true), (170, false)]);
    }

    #[test]
    fn a_late_wake_lengthens_that_step_only() {
        let p = Pattern::decode(3, &le(&[10, 40, 10])).unwrap();
        let mut player = Player::new();
        assert!(player.start(p, 0));
        assert_eq!(player.advance(9_999), None, "not yet");
        // Power comes 3 ms late: the pulse ran 13 ms; the gap still gets its 40.
        assert_eq!(player.advance(13_000), Some(false));
        assert_eq!(player.wake_in_ms(13_000), Some(40));
        assert_eq!(player.advance(52_999), None);
        assert_eq!(player.advance(53_000), Some(true));
        assert_eq!(player.advance(63_000), Some(false));
        assert!(!player.playing());
        assert_eq!(player.advance(100_000), None, "off once");
        assert_eq!(player.wake_in_ms(100_000), None);
    }

    #[test]
    fn a_new_pattern_replaces_the_one_playing() {
        let mut player = Player::new();
        player.start(Pattern::decode(5, &le(&[30, 40, 30, 40, 30])).unwrap(), 0);
        assert_eq!(player.advance(30_000), Some(false));
        // A press 5 ms into the gap: on at once, for its own 8 ms, then done.
        assert!(player.start(Pattern::decode(1, &le(&[8])).unwrap(), 35_000));
        assert_eq!(player.wake_in_ms(35_000), Some(8));
        assert_eq!(player.advance(43_000), Some(false));
        assert!(!player.playing());
        assert_eq!(player.stop(), None, "already off");
        player.start(Pattern::decode(1, &le(&[8])).unwrap(), 50_000);
        assert_eq!(player.stop(), Some(false));
    }

    #[test]
    fn wake_rounds_up_to_whole_milliseconds() {
        let mut player = Player::new();
        player.start(Pattern::decode(1, &le(&[4])).unwrap(), 0);
        assert_eq!(player.wake_in_ms(0), Some(4));
        assert_eq!(player.wake_in_ms(3_100), Some(1));
        assert_eq!(player.wake_in_ms(4_000), Some(1), "due: soon, never 0 (no timer)");
    }

    #[test]
    fn cut_keeps_whole_pulses_and_ends_off() {
        let p = |s: &[u16]| Pattern::decode(s.len() as u32, &le(s)).unwrap();
        assert_eq!(p(&[8]).cut(SYNC_MAX_MS).steps(), [8]);
        assert_eq!(p(&[12]).cut(SYNC_MAX_MS).steps(), [12], "commit whole");
        assert_eq!(p(&[10, 40, 10]).cut(SYNC_MAX_MS).steps(), [10], "the gap would end the time: one pulse");
        assert_eq!(p(&[4, 4, 4]).cut(SYNC_MAX_MS).steps(), [4, 4, 4]);
        assert_eq!(p(&[30, 40, 30, 40, 30]).cut(SYNC_MAX_MS).steps(), [16]);
        assert_eq!(p(&[100]).cut(40).steps(), [40]);
        // Never longer than a frame: Power, and the lane behind it, held 16 ms at most.
        for s in [&[4][..], &[8], &[12], &[10, 40, 10], &[20, 60, 20], &[30, 40, 30, 40, 30]] {
            let total: u32 = p(s).cut(SYNC_MAX_MS).steps().iter().map(|&m| u32::from(m)).sum();
            assert!(total <= 16 && p(s).cut(SYNC_MAX_MS).steps().len() % 2 == 1, "{s:?}");
        }
    }

    /// GPIO9's registers through its observer as they might be found: an LV GPIO,
    /// an input (MODE_CTL 0), level low, enabled.
    fn pm6125(apid: u8, reg: u8) -> Option<u8> {
        match (apid, reg) {
            (MOTOR, REG_TYPE) => Some(TYPE_GPIO),
            (MOTOR, REG_SUBTYPE) => Some(0x10),
            (MOTOR, REG_MODE) => Some(0x00),
            (MOTOR, REG_VIN) => Some(0x01),
            (MOTOR, REG_SOURCE) => Some(0x00),
            (MOTOR, REG_ENABLE) => Some(0x80),
            (MOTOR, REG_OUT) => Some(0x01),
            (MOTOR, REG_PULL) => Some(0x05),
            _ => None,
        }
    }

    /// The phone's table (the stock bootloader's SPMI channel table; the live
    /// table logged on the phone, 9 December, agrees at 0x93..=0x9c: "93>061
    /// 94>062 95>0c0 96>0c2 97>0c3 98>0c4 99>0c6 9a>0c7 9b>1b3 9c>204; 9c entry
    /// 0x00020400"), with every other APID some peripheral that is not a GPIO.
    fn table(n: u16) -> u16 {
        match n {
            0x2d => 0x0c1,
            0x2e => 0x0c5,
            0x2f => 0x0c8,
            0x8a => 0x0c6,
            0x8e => 0x008,
            0x93 => 0x061,
            0x94 => 0x062,
            0x95 => 0x0c0,
            0x96 => 0x0c2,
            0x97 => 0x0c3,
            0x98 => 0x0c4,
            0x99 => 0x0c6,
            0x9a => 0x0c7,
            0x9b => 0x1b3,
            0x9c => 0x204,
            n => 0x400 | n,
        }
    }
    fn khaje(offset: u16) -> Option<u32> {
        match offset {
            ARB_VERSION => Some(0x5001_0000),
            ARB_FEATURES => Some(0x0000_0100),
            o if o >= ARB_APID_MAP && o < 0x1000 && o % 4 == 0 => Some(u32::from(table((o - ARB_APID_MAP) / 4)) << 8),
            _ => None,
        }
    }
    /// The same, one APID's PPID changed.
    fn khaje_with(apid: u16, ppid: u16) -> impl Fn(u16) -> Option<u32> {
        move |o| if o == ARB_APID_MAP + 4 * apid { Some(u32::from(ppid) << 8) } else { khaje(o) }
    }

    /// The reads `bring_up` makes: the observer's, and the arbiter's table.
    fn surveyed(read: impl FnMut(u8, u8) -> Option<u8>) -> Survey {
        let mut s = Survey::take(read);
        s.arbiter = Arbiter::take(khaje);
        s
    }

    #[test]
    fn the_table_gives_gpio9_apid_0x2f_alone() {
        assert_eq!(khaje(ARB_APID_MAP + 4 * 0x9c), Some(0x0002_0400), "the entry the phone logged");
        let a = Arbiter::take(khaje);
        assert_eq!((a.searched, a.unread), (256, None));
        assert_eq!(a.find(MOTOR_PIN), Find { matches: 1, first: Some(0x2f), entry: Some(0x0000_c800) });
        assert_eq!(a.find(DVDD_PIN), Find { matches: 1, first: Some(0x95), entry: Some(0x0000_c000) });
        assert_eq!(
            a.block[..usize::from(a.block_len)],
            [(0x2d, 0x0c1), (0x2e, 0x0c5), (0x2f, 0x0c8), (0x8a, 0x0c6), (0x95, 0x0c0), (0x96, 0x0c2), (0x97, 0x0c3), (0x98, 0x0c4), (0x99, 0x0c6), (0x9a, 0x0c7)]
        );
        assert_eq!(a.block_total, 10);
        assert_eq!(a.check(), Ok(()));
        assert_eq!(surveyed(pm6125).check(), Ok(()));
        // Without the table read, never.
        assert_eq!(Survey::take(pm6125).check(), Err(Refusal { why: WHY_ARBITER, apid: 0, value: 0xff }));
    }

    #[test]
    fn the_table_refuses_gpio9_absent_twice_or_elsewhere() {
        let check = |read: &dyn Fn(u16) -> Option<u32>| Arbiter::take(read).check();
        // Absent: 0x2f another GPIO, or GPIO9's peripheral on another SID.
        assert_eq!(check(&khaje_with(0x2f, 0x0c7)), Err(Refusal { why: WHY_ABSENT, apid: 0, value: 0 }));
        assert_eq!(check(&khaje_with(0x2f, 0x1c8)), Err(Refusal { why: WHY_ABSENT, apid: 0, value: 0 }));
        assert_eq!(check(&khaje_with(0x2f, 0)), Err(Refusal { why: WHY_ABSENT, apid: 0, value: 0 }));
        // Twice: another APID (anywhere in the table, the last one too) names it as well.
        assert_eq!(check(&khaje_with(0x50, 0x0c8)), Err(Refusal { why: WHY_TWICE, apid: 0x2f, value: 2 }));
        assert_eq!(check(&khaje_with(0xff, 0x0c8)), Err(Refusal { why: WHY_TWICE, apid: 0x2f, value: 2 }));
        assert_eq!(check(&khaje_with(0x00, 0x0c8)), Err(Refusal { why: WHY_TWICE, apid: 0x00, value: 2 }));
        // Elsewhere: one APID, but not the one whose pages are mapped.
        let moved = |o| if o == ARB_APID_MAP + 4 * 0x2f { Some(0x0000_c100) } else if o == ARB_APID_MAP + 4 * 0x9c { Some(0x0000_c800) } else { khaje(o) };
        assert_eq!(check(&moved), Err(Refusal { why: WHY_ELSEWHERE, apid: 0x9c, value: 0 }));
        // Only the PPID's bits count (bit 24, the interrupt owner, is not ours to judge).
        assert_eq!(check(&|o| if o == ARB_APID_MAP + 4 * 0x2f { Some(0x0100_c800) } else { khaje(o) }), Ok(()));
        // An entry not read: the table is not known whole.
        assert_eq!(check(&|o| if o == ARB_APID_MAP + 4 * 0x10 { None } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 2, value: 0x10 }));
        // Another arbiter: its table elsewhere or laid out otherwise (v1-v3, v7, v8), or unread.
        assert_eq!(check(&|o| if o == ARB_VERSION { Some(0x3000_0000) } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 0, value: 0x30 }));
        assert_eq!(check(&|o| if o == ARB_VERSION { Some(0x7000_0000) } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 0, value: 0x70 }));
        assert_eq!(check(&|o| if o == ARB_VERSION { None } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 0, value: 0xff }));
        // No APIDs, or more than the mapped page holds (GPIO9 could hide beyond it).
        assert_eq!(check(&|o| if o == ARB_FEATURES { Some(0) } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 1, value: 0 }));
        assert_eq!(check(&|o| if o == ARB_FEATURES { Some(u32::from(TABLE_MAX) + 1) } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 1, value: 0xff }));
        assert_eq!(check(&|o| if o == ARB_FEATURES { Some(u32::from(TABLE_MAX)) } else { khaje(o) }), Ok(()));
        assert_eq!(check(&|o| if o == ARB_FEATURES { None } else { khaje(o) }), Err(Refusal { why: WHY_ARBITER, apid: 1, value: 0xff }));
        // A short table that ends before GPIO9's APID.
        assert_eq!(check(&|o| if o == ARB_FEATURES { Some(0x2f) } else { khaje(o) }), Err(Refusal { why: WHY_ABSENT, apid: 0, value: 0 }));
        // The table is checked before the observer's reads: its reason is the one given.
        let mut s = Survey::take(|_, _| None);
        s.arbiter = Arbiter::take(khaje_with(0x50, 0x0c8));
        assert_eq!(s.check(), Err(Refusal { why: WHY_TWICE, apid: 0x2f, value: 2 }));
    }

    #[test]
    fn the_table_reads_stay_in_the_core_page() {
        let mut seen = Vec::new();
        Arbiter::take(|o| {
            seen.push(o);
            khaje(o)
        });
        let mut want = vec![ARB_VERSION, ARB_FEATURES];
        want.extend((0..256u16).map(|n| ARB_APID_MAP + 4 * n));
        assert_eq!(seen, want, "the version, the count, then every entry once");
        // The longest table searched still ends inside the page; a longer one is not searched.
        assert_eq!(ARB_APID_MAP + 4 * (TABLE_MAX - 1), 0xffc);
        let mut seen = Vec::new();
        Arbiter::take(|o| {
            seen.push(o);
            if o == ARB_FEATURES { Some(u32::from(TABLE_MAX) + 1) } else { khaje(o) }
        });
        assert_eq!(seen, [ARB_VERSION, ARB_FEATURES]);
        // Another version: nothing but the version and the count.
        let mut seen = Vec::new();
        Arbiter::take(|o| {
            seen.push(o);
            if o == ARB_VERSION { Some(0x7000_0000) } else { khaje(o) }
        });
        assert_eq!(seen, [ARB_VERSION, ARB_FEATURES]);
        assert_eq!(ppid(0x0100_c800), PPID_GPIO9);
    }

    #[test]
    fn the_table_report() {
        let (version, features, r) = Arbiter::take(khaje).report();
        assert_eq!((version, features), (0x5001_0000, 0x100));
        assert_eq!(&r[..2], &[10, 10]);
        assert_eq!(&r[2..8], &[0x2d, 0, 0xc1, 0x2e, 0, 0xc5]);
        assert_eq!(&r[8..11], &[0x2f, 0, 0xc8]);
        assert_eq!(&r[29..32], &[0x9a, 0, 0xc7], "the tenth");
        assert_eq!(&r[32..38], &[0xff; 6], "none after");
        assert_eq!(&r[38..40], &256u16.to_le_bytes());
        // More GPIO APIDs than the report holds: the first twelve, and how many there were.
        let many = |o| if o >= ARB_APID_MAP && o < ARB_APID_MAP + 4 * 20 { Some(0x0000_c000) } else { khaje(o) };
        let (_, _, r) = Arbiter::take(many).report();
        assert_eq!((r[0], r[1]), (30, 12));
        let (version, features, r) = Arbiter::default().report();
        assert_eq!((version, features), (u32::MAX, u32::MAX));
        assert_eq!(&r[..2], &[0, 0]);
    }

    #[test]
    fn the_gate_refuses_anything_else() {
        let with = |reg: u8, v: Option<u8>| surveyed(move |a, r| if (a, r) == (MOTOR, reg) { v } else { pm6125(a, r) }).check();
        assert_eq!(with(REG_TYPE, Some(0x01)), Err(Refusal { why: WHY_NOT_GPIO, apid: MOTOR, value: 0x01 }));
        // A GPIO of another layout: its level is not where these writes put it.
        assert_eq!(with(REG_SUBTYPE, Some(0x09)), Err(Refusal { why: WHY_SUBTYPE, apid: MOTOR, value: 0x09 }));
        assert_eq!(with(REG_SUBTYPE, Some(0x16)), Err(Refusal { why: WHY_SUBTYPE, apid: MOTOR, value: 0x16 }));
        // Every LV/MV kind Linux knows passes (the _CLK ones too).
        for sub in 0x10..=0x15 {
            assert_eq!(with(REG_SUBTYPE, Some(sub)), Ok(()), "{sub:#x}");
        }
        // The observer silent.
        assert_eq!(with(REG_TYPE, None), Err(Refusal { why: WHY_UNREAD, apid: MOTOR, value: REG_TYPE }));
        assert_eq!(with(REG_SUBTYPE, None), Err(Refusal { why: WHY_UNREAD, apid: MOTOR, value: REG_SUBTYPE }));
        assert_eq!(with(REG_ENABLE, None), Err(Refusal { why: WHY_UNREAD, apid: MOTOR, value: REG_ENABLE }));
        assert_eq!(surveyed(|_, _| None).check(), Err(Refusal { why: WHY_UNREAD, apid: MOTOR, value: REG_TYPE }));
    }

    #[test]
    fn the_survey_reads_only_the_motor() {
        let mut seen = Vec::new();
        Survey::take(|a, r| {
            seen.push((a, r));
            pm6125(a, r)
        });
        assert!(seen.iter().all(|&(a, _)| a == MOTOR));
        assert_eq!(seen.len(), 8);
    }

    /// A PMIC with GPIO9's three registers behind a write channel: what was
    /// written, in order, and what the observer reads back.
    struct Pmic {
        regs: std::collections::BTreeMap<u8, u8>,
        writes: Vec<(u8, u8)>,
        /// The arbiter's status for a write to this register (else 1).
        refuse: Option<(u8, u8)>,
        /// A register that does not keep what is written to it.
        sticky: Option<u8>,
        /// Bits a register reads with beyond those written (reserved bits).
        extra: Option<(u8, u8)>,
        /// The arbiter's core.
        table: fn(u16) -> Option<u32>,
    }

    impl Pmic {
        /// GPIO9 as it might be found: an output at a high level, disabled.
        fn new() -> Self {
            Pmic { regs: [(REG_MODE, 0x01), (REG_SOURCE, 0x80), (REG_ENABLE, 0x00)].into(), writes: Vec::new(), refuse: None, sticky: None, extra: None, table: khaje }
        }
        fn start(&mut self, survey: impl Fn(u8, u8) -> Option<u8>) -> Start {
            let table = self.table;
            let regs = std::cell::RefCell::new(&mut *self);
            bring_up(
                |a, r| {
                    if a == MOTOR && matches!(r, REG_MODE | REG_SOURCE | REG_ENABLE) {
                        let p = regs.borrow();
                        let extra = p.extra.filter(|&(reg, _)| reg == r).map_or(0, |(_, bits)| bits);
                        p.regs.get(&r).map(|v| v | extra)
                    } else {
                        survey(a, r)
                    }
                },
                table,
                |r, b| {
                    let mut p = regs.borrow_mut();
                    p.writes.push((r, b));
                    match p.refuse {
                        Some((reg, status)) if reg == r => status,
                        _ => {
                            if p.sticky != Some(r) {
                                p.regs.insert(r, b);
                            }
                            1
                        }
                    }
                },
            )
        }
    }

    #[test]
    fn nothing_is_written_unless_the_gate_passed() {
        // GPIO9's own reads refusing (not a GPIO, another layout, silent).
        for survey in [
            (|_, _| None) as fn(u8, u8) -> Option<u8>,
            |a, r| if (a, r) == (MOTOR, REG_TYPE) { Some(0x21) } else { pm6125(a, r) },
            |a, r| if (a, r) == (MOTOR, REG_SUBTYPE) { Some(0x09) } else { pm6125(a, r) },
        ] {
            let mut p = Pmic::new();
            let s = p.start(survey);
            assert_eq!(s.state, STATE_NO_MOTOR);
            assert_eq!(s.refusal, surveyed(survey).check().err());
            assert!(p.writes.is_empty(), "written without the gate: {:?}", p.writes);
        }
        // The table refusing: GPIO9 elsewhere (0x9c, the old guess, as PM6125 GPIO9 and 0x2f
        // as GPIO2, the panel's bias), twice, absent, another arbiter, nothing read.
        for table in [
            (|o| if o == ARB_APID_MAP + 4 * 0x2f { Some(0x0000_c100) } else if o == ARB_APID_MAP + 4 * 0x9c { Some(0x0000_c800) } else { khaje(o) }) as fn(u16) -> Option<u32>,
            |o| if o == ARB_APID_MAP + 4 * 0x50 { Some(0x0000_c800) } else { khaje(o) },
            |o| if o == ARB_APID_MAP + 4 * 0x2f { Some(0x0000_c700) } else { khaje(o) },
            |o| if o == ARB_VERSION { Some(0x7000_0000) } else { khaje(o) },
            |_| None,
        ] {
            let mut p = Pmic::new();
            p.table = table;
            let s = p.start(pm6125);
            assert_eq!(s.state, STATE_NO_MOTOR);
            assert!(matches!(s.refusal, Some(Refusal { why: WHY_ELSEWHERE | WHY_TWICE | WHY_ABSENT | WHY_ARBITER, .. })), "{:?}", s.refusal);
            assert!(p.writes.is_empty(), "written with the table refusing: {:?}", p.writes);
            assert_eq!(s.survey.arbiter, Arbiter::take(table), "what was read is kept for the report");
        }
    }

    #[test]
    fn bring_up_is_what_linux_writes_for_the_stock_pin() {
        let mut p = Pmic::new();
        let s = p.start(pm6125);
        assert_eq!((s.state, s.refusal), (STATE_READY, None));
        // pinctrl-spmi-gpio for `gpio_direction_output(gpio, 0)` on an LV/MV pin in function
        // "normal": DIG_OUT_SOURCE_CTL 0 << 7 | 0, MODE_CTL DIGITAL_OUTPUT (1), EN_CTL 1 << 7.
        // The level low before the pin is an output.
        assert_eq!(p.writes, [(REG_SOURCE, 0x00), (REG_MODE, 0x01), (REG_ENABLE, 0x80)]);
        assert_eq!(p.regs, [(REG_MODE, 0x01), (REG_SOURCE, 0x00), (REG_ENABLE, 0x80)].into());
        // The report keeps what was found before the writes.
        assert_eq!((s.survey.mode, s.survey.source, s.survey.enable), (Some(0x01), Some(0x80), Some(0x00)));
        // Never anything but these three registers, and never MODE_CTL's other bits.
        for (r, b) in &p.writes {
            assert!(matches!(*r, REG_SOURCE | REG_MODE | REG_ENABLE));
            if *r == REG_MODE {
                assert_eq!(b & !MODE_MASK, 0);
            }
        }
        // Reserved bits that read back set are not a failure: only the bits Linux reads count.
        let mut p = Pmic::new();
        p.extra = Some((REG_MODE, 0x30));
        assert_eq!(p.start(pm6125).state, STATE_READY);
    }

    #[test]
    fn the_old_mode_values_were_an_input() {
        // 0x10 and 0x90 (written until 9 December) on an LV/MV GPIO: direction 0, an input.
        assert_eq!(0x10 & MODE_MASK, 0);
        assert_eq!(0x90 & MODE_MASK, 0);
        assert_eq!(MODE_OUTPUT & MODE_MASK, 1);
    }

    #[test]
    fn a_failed_write_or_read_back_stops_there_and_leaves_it_off() {
        // The arbiter denies EE0 this channel (status 4): nothing more, the level tried low again.
        let mut p = Pmic::new();
        p.refuse = Some((REG_SOURCE, 4));
        let s = p.start(pm6125);
        assert_eq!((s.state, s.refusal), (STATE_WRITE_FAILED, Some(Refusal { why: WHY_WRITE, apid: REG_SOURCE, value: 4 })));
        assert_eq!(p.writes, [(REG_SOURCE, SOURCE_OFF), (REG_SOURCE, SOURCE_OFF)]);
        // The level does not read back low (found high): the pin is never made an output.
        let mut p = Pmic::new();
        p.sticky = Some(REG_SOURCE);
        let s = p.start(pm6125);
        assert_eq!((s.state, s.refusal), (STATE_WRITE_FAILED, Some(Refusal { why: WHY_READBACK, apid: REG_SOURCE, value: 0x80 })));
        assert!(!p.writes.iter().any(|&(r, _)| r == REG_MODE), "never an output at a level that is not low: {:?}", p.writes);
        // MODE_CTL does not keep the output (found an input): not driven, not enabled.
        let mut p = Pmic::new();
        p.regs.insert(REG_MODE, 0x00);
        p.sticky = Some(REG_MODE);
        let s = p.start(pm6125);
        assert_eq!((s.state, s.refusal), (STATE_WRITE_FAILED, Some(Refusal { why: WHY_READBACK, apid: REG_MODE, value: 0x00 })));
        assert_eq!(p.writes, [(REG_SOURCE, SOURCE_OFF), (REG_MODE, MODE_OUTPUT), (REG_SOURCE, SOURCE_OFF)]);
        // No answer from the arbiter at all (status 0) for the enable.
        let mut p = Pmic::new();
        p.refuse = Some((REG_ENABLE, 0));
        assert_eq!(p.start(pm6125).refusal, Some(Refusal { why: WHY_WRITE, apid: REG_ENABLE, value: 0 }));
        // In none of them is the motor ever switched on.
        for refuse in [None, Some((REG_SOURCE, 2)), Some((REG_MODE, 8)), Some((REG_ENABLE, 4))] {
            let mut p = Pmic::new();
            p.refuse = refuse;
            p.start(pm6125);
            assert!(!p.writes.contains(&(REG_SOURCE, SOURCE_ON)), "on at bring-up: {:?}", p.writes);
        }
    }

    #[test]
    fn the_motor_is_switched_by_its_level_alone() {
        assert_eq!(level_writes(true), [(REG_SOURCE, 0x80)]);
        assert_eq!(level_writes(false), [(REG_SOURCE, 0x00)]);
        // apply names the first write refused.
        let mut seen = Vec::new();
        let r = apply(&[(REG_SOURCE, 0), (REG_MODE, 1)], &mut |r, b| {
            seen.push((r, b));
            if r == REG_SOURCE { 2 } else { 1 }
        });
        assert_eq!(r, Err(Refusal { why: WHY_WRITE, apid: REG_SOURCE, value: 2 }));
        assert_eq!(seen.len(), 2, "the others tried even so");
    }

    #[test]
    fn the_report_carries_every_byte_read() {
        let s = surveyed(pm6125);
        let r = s.report(STATE_READY, None);
        assert_eq!(&r[..8], b"VIB2\x01\x00\x00\x00");
        assert_eq!(r[8], 0x2f, "the APID driven");
        assert_eq!(&r[9..13], &[0x2f, 0, 1, 0], "the APID the table gives GPIO9, once");
        assert_eq!(&r[13..17], &0x0000_c800u32.to_le_bytes(), "its entry");
        assert_eq!(&r[17..25], &[TYPE_GPIO, 0x10, 0x00, 0x01, 0x05, 0x00, 0x01, 0x80], "type subtype mode vin pull source out en");
        assert_eq!(&r[25..28], &[0xc8, 0x00, 0xff], "the pin's PPID; no level read back");
        assert_eq!(&r[28..], &[0xff; 12]);
        let r = s.report(STATE_WRITE_FAILED, Some(Refusal { why: WHY_READBACK, apid: REG_MODE, value: 0x01 }));
        assert_eq!(&r[4..8], &[STATE_WRITE_FAILED, WHY_READBACK, REG_MODE, 0x01]);
        let none = Survey::take(|_, _| None);
        let r = none.report(STATE_NO_MOTOR, none.check().err());
        assert_eq!(&r[4..8], &[STATE_NO_MOTOR, WHY_ARBITER, 0, 0xff]);
        assert_eq!(&r[9..17], &[0xff, 0xff, 0, 0, 0xff, 0xff, 0xff, 0xff]);
        assert!(r[17..25].iter().all(|&b| b == 0xff));
    }

    /// GPIO1's registers through its observer, as the camera's might be found.
    fn gpio1(apid: u8, reg: u8) -> Option<u8> {
        match (apid, reg) {
            (DVDD, REG_TYPE) => Some(TYPE_GPIO),
            (DVDD, REG_SUBTYPE) => Some(0x11),
            (DVDD, REG_MODE) => Some(0x00),
            (DVDD, REG_VIN) => Some(0x01),
            (DVDD, REG_SOURCE) => Some(0x00),
            (DVDD, REG_ENABLE) => Some(0x00),
            (DVDD, REG_OUT) => Some(0x01),
            (DVDD, REG_PULL) => Some(0x04),
            _ => None,
        }
    }

    /// GPIO1's write channel and its observer: what was written, in order.
    struct Pin1 {
        regs: std::collections::BTreeMap<u8, u8>,
        writes: Vec<(u8, u8)>,
        refuse: Option<(u8, u8)>,
        sticky: Option<u8>,
    }
    impl Pin1 {
        fn new() -> Self {
            Pin1 { regs: [(REG_MODE, 0x00), (REG_SOURCE, 0x00), (REG_ENABLE, 0x00)].into(), writes: Vec::new(), refuse: None, sticky: None }
        }
        fn read(&self, a: u8, r: u8) -> Option<u8> {
            if a == DVDD && matches!(r, REG_MODE | REG_SOURCE | REG_ENABLE) { self.regs.get(&r).copied() } else { gpio1(a, r) }
        }
        fn write(&mut self, r: u8, b: u8) -> u8 {
            self.writes.push((r, b));
            match self.refuse {
                Some((reg, status)) if reg == r => status,
                _ => {
                    if self.sticky != Some(r) {
                        self.regs.insert(r, b);
                    }
                    1
                }
            }
        }
        fn start(&mut self, table: impl Fn(u16) -> Option<u32>) -> Start {
            let p = std::cell::RefCell::new(&mut *self);
            bring_up_pin(DVDD_PIN, Arbiter::take(table), |a, r| p.borrow().read(a, r), |r, b| p.borrow_mut().write(r, b))
        }
        fn switch(&mut self, on: bool) -> Result<u8, Refusal> {
            let p = std::cell::RefCell::new(&mut *self);
            switch(DVDD_PIN, on, |a, r| p.borrow().read(a, r), |r, b| p.borrow_mut().write(r, b))
        }
    }

    #[test]
    fn the_cameras_dvdd_is_gpio1_at_0x95_and_only_there() {
        // The table and GPIO1's reads as on the phone: set up as Linux would, then switched.
        let mut p = Pin1::new();
        let s = p.start(khaje);
        assert_eq!((s.state, s.refusal), (STATE_READY, None));
        assert_eq!(p.writes, [(REG_SOURCE, 0x00), (REG_MODE, 0x01), (REG_ENABLE, 0x80)]);
        assert_eq!(p.switch(true), Ok(0x80));
        assert_eq!(p.switch(false), Ok(0x00));
        assert_eq!(&p.writes[3..], [(REG_SOURCE, 0x80), (REG_SOURCE, 0x00)], "the level alone");
        assert!(p.writes.iter().all(|&(r, _)| matches!(r, REG_SOURCE | REG_MODE | REG_ENABLE)));
        // The table disagreeing: GPIO1 at 0x94 (where the camera used to write: PPID 0x062 there),
        // twice, absent; another arbiter. Nothing written.
        for (table, why) in [
            (khaje_with(0x95, 0x0c2), WHY_ABSENT),
            (khaje_with(0x94, 0x0c0), WHY_TWICE),
            (khaje_with(0x10, 0x0c0), WHY_TWICE),
        ] {
            let mut p = Pin1::new();
            let s = p.start(table);
            assert_eq!(s.state, STATE_NO_MOTOR);
            assert_eq!(s.refusal.map(|r| r.why), Some(why));
            assert!(p.writes.is_empty(), "{:?}", p.writes);
        }
        let moved = |o| if o == ARB_APID_MAP + 4 * 0x95 { Some(0x0000_c200) } else if o == ARB_APID_MAP + 4 * 0x94 { Some(0x0000_c000) } else { khaje(o) };
        let mut p = Pin1::new();
        assert_eq!(p.start(moved).refusal, Some(Refusal { why: WHY_ELSEWHERE, apid: 0x94, value: 0 }));
        assert!(p.writes.is_empty());
        // GPIO1 not an LV/MV GPIO at 0x95: nothing written.
        let mut s = Survey::take_pin(DVDD_PIN, |a, r| if (a, r) == (DVDD, REG_SUBTYPE) { Some(0x01) } else { gpio1(a, r) });
        s.arbiter = Arbiter::take(khaje);
        assert_eq!(s.check(), Err(Refusal { why: WHY_SUBTYPE, apid: DVDD, value: 0x01 }));
        // The motor's gate and the camera's are each their own pin's.
        let a = Arbiter::take(khaje_with(0x95, 0x0c2));
        assert_eq!(a.check(), Ok(()), "GPIO1 missing does not stop the motor");
        assert!(a.check_pin(DVDD_PIN).is_err());
        let a = Arbiter::take(khaje_with(0x2f, 0x0c7));
        assert!(a.check().is_err());
        assert_eq!(a.check_pin(DVDD_PIN), Ok(()), "GPIO9 missing does not stop the camera");
        assert!(Arbiter::take(khaje).check_pin(Pin { ppid: 0x0c3, apid: 0x97 }).is_err(), "only PINS");
    }

    #[test]
    fn a_switch_reads_its_level_back() {
        // Refused by the arbiter: nothing more for off; for on, the level set low again.
        let mut p = Pin1::new();
        p.start(khaje);
        p.refuse = Some((REG_SOURCE, 4));
        let before = p.writes.len();
        assert_eq!(p.switch(true), Err(Refusal { why: WHY_WRITE, apid: REG_SOURCE, value: 4 }));
        assert_eq!(&p.writes[before..], [(REG_SOURCE, 0x80), (REG_SOURCE, 0x00)]);
        // The level does not read back as written.
        let mut p = Pin1::new();
        p.start(khaje);
        p.sticky = Some(REG_SOURCE);
        assert_eq!(p.switch(true), Err(Refusal { why: WHY_READBACK, apid: REG_SOURCE, value: 0x00 }));
        // Reserved bits (6:4) are not the level: they do not fail the read-back.
        let ok = switch(DVDD_PIN, true, |_, _| Some(0xb0), |_, _| 1);
        assert_eq!(ok, Ok(0xb0));
        let mut p = Pin1::new();
        p.start(khaje);
        // The report carries the pin, its PPID and the level read back.
        let mut s = p.start(khaje).survey;
        s.level = Some(0x80);
        let r = s.report(STATE_READY, None);
        assert_eq!((r[8], &r[9..13], &r[25..28]), (0x95, &[0x95, 0, 1, 0][..], &[0xc0, 0x00, 0x80][..]));
        assert_eq!(&r[13..17], &0x0000_c000u32.to_le_bytes());
    }
}
