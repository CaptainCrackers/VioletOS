//! Fogona RETUS -21: camera-flash@0 (GPIO85) and pm6125_flash_gpio
//! (GPIO8 func1, PWM0 at SID 1, b300). Never assert GPIO85: that selects
//! photographic flash. cam_flash_low caps its request at 130 and uses
//! duty = current / 253. These four PWM codes stay below 100/253.
//! No charging LED takeover: decline an already enabled generator.
use super::{arbiter_read, channel_write, motor, observer_apid, Hardware};
use crate::process::torch::Lamp;
use motor::{FLASH_PIN, FLASH_PWM};

const STROBE: *mut u32 = 0x0901_f000 as *mut u32;
const GPIO: usize = 0x0902_0000;
const PWM: usize = 0x0902_1000;
const DUTY: [u8; 5] = [0, 48, 96, 144, 192];
const ENABLE: u8 = 0x46;
const SOURCE: u8 = 0x44;
const FUNC1: u8 = 2;

pub struct Light {
    clock: Option<u8>,
    owned: bool,
}

fn pin(reg: u8) -> Option<u8> {
    observer_apid(FLASH_PIN.apid, reg)
}
fn pwm(reg: u8) -> Option<u8> {
    observer_apid(FLASH_PWM.apid, reg)
}

fn strobe_low() -> bool {
    unsafe { STROBE.read_volatile() & 0x3ff == 0x200 && STROBE.add(1).read_volatile() & 3 == 0 }
}

impl Light {
    pub fn probe() -> Self {
        let arb = motor::Arbiter::take(arbiter_read);
        let mut gpio = motor::Survey::take_pin(FLASH_PIN, observer_apid);
        gpio.arbiter = arb;
        let clock = if gpio.check().is_ok()
            && arb.check_pin(FLASH_PWM).is_ok()
            && pwm(ENABLE).is_some_and(|v| v & 0x80 == 0)
            && pin(SOURCE).is_some_and(|v| v & 0x8f == 0 || v == FUNC1)
        {
            // 19.2 MHz, 9 bits, predivider 1, exponent 1 (53.33 us).
            match pwm(5) {
                Some(0x0b) => Some(0x07), // PWM
                Some(0x11) => Some(0x13), // LPG lite
                Some(0x0c) => Some(0x13), // high-resolution PWM, 9 bits
                _ => None,
            }
        } else {
            None
        };
        Self {
            clock,
            owned: false,
        }
    }

    fn level(&self) -> Option<u8> {
        let source = pin(SOURCE)? & 0x8f;
        let enabled = pwm(ENABLE)?;
        if enabled & 0x80 == 0 && (source == 0 || (!self.owned && source == FUNC1)) {
            return Some(0);
        }
        if !self.owned
            || !strobe_low()
            || source != FUNC1
            || pin(ENABLE)? & 0x80 == 0
            || pin(0x40)? & 3 != 1
            || enabled & 0x86 != 0x84
            || pwm(0x41)? != self.clock?
            || pwm(0x42)? != 1
            || pwm(0x45)? & 1 != 0
        {
            return None;
        }
        let code = pwm(0x44)?;
        DUTY.iter()
            .position(|&v| v == code && v != 0)
            .map(|n| n as u8)
    }

    fn off(&mut self) {
        // Independent cutoffs; a failed first write must not skip the second.
        if self.owned {
            channel_write(GPIO, SOURCE, 0);
            channel_write(PWM, ENABLE, 0x24);
            if self.level() == Some(0) {
                self.owned = false;
            }
        }
    }

    fn set(&mut self, level: u8) -> Option<()> {
        let code = *DUTY.get(level as usize)?;
        let clock = self.clock?;
        let write = |base, reg, byte| (channel_write(base, reg, byte) == 1).then_some(());
        if !self.owned {
            if self.level() != Some(0) {
                return None;
            }
            unsafe {
                STROBE.add(1).write_volatile(0);
                STROBE.write_volatile(0x200);
                core::arch::asm!("dsb sy", options(nostack, preserves_flags));
            }
            if !strobe_low() {
                return None;
            }
            self.owned = true;
            for (reg, value) in [
                (SOURCE, 0),
                (0x41, 0),
                (0x42, 5),
                (0x45, 3),
                (0x40, 1),
                (ENABLE, 0x80),
            ] {
                write(GPIO, reg, value)?;
            }
            write(PWM, 0x41, clock)?;
            write(PWM, 0x42, 1)?;
        }
        if !strobe_low() {
            return None;
        }
        // Latch once before and again after enable (LPG PWM erratum).
        for (reg, byte) in [
            (0x44, code),
            (0x45, 0),
            (ENABLE, 0xa4),
            (0x44, code),
            (0x45, 0),
            (0x47, 1),
        ] {
            write(PWM, reg, byte)?;
        }
        if pwm(0x44)? != code || pwm(0x45)? & 1 != 0 || pwm(0x41)? != clock || pwm(0x42)? != 1 {
            return None;
        }
        write(GPIO, SOURCE, FUNC1)
    }
}

impl Lamp for Hardware {
    fn available(&self) -> bool {
        self.torch.clock.is_some()
    }
    fn read(&mut self) -> Option<u8> {
        self.torch.level()
    }
    fn drive(&mut self, level: u8) {
        if level == 0 || self.torch.set(level).is_none() {
            self.torch.off();
        }
    }
    fn commit(&mut self, detent: bool) {
        let ms: u16 = if detent { 4 } else { 12 };
        self.haptic(1, &ms.to_le_bytes(), crate::process::now_us(), true);
    }
}
