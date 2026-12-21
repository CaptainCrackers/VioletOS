//! Touch backend for Moto G Play 2024 (fogona, Chipone ICNL9916C on QUPv3 SE0 SPI0).
//!
//! Exports `touch_initialize`, `touch_sample`, and `touch_sample_multi` called by
//! `services/touch/events.c`.
//! The loader enables QUPv3 SE0 SPI0 clocks, muxes GPIO 0..3 / GPIO 80 / GPIO 86,
//! calibrates the GENI SPI MISO sampling edge, uploads the ICNL9916C SRAM firmware,
//! and boots the touch controller into Normal TCS mode.
//!
//! At runtime this isolated EL0 service owns only:
//!   - `0x0900_3000`: TLMM GPIO 80 (touch interrupt, active-low on bit 0 of `+0x04`)
//!   - `0x0900_8000`: QUPv3 SE0 SPI0 registers (4 pages)
//!   - `0x0900_6000`: RAM mailbox shared with Supervisor USB diagnostics
//!       `+0x00`: atomic USB input (valid bit 31, down bit 30, y and x in 15 bits each)
//!       `+0x40..+0x60`: live hardware touch telemetry (fwid, fwver, ok, err, irq_lo, x, y, down)

#[cfg(not(test))]
use core::arch::asm;
#[cfg(not(test))]
use core::sync::atomic::{AtomicU32, Ordering};

#[cfg(not(test))]
const GPIO80_VA: usize = 0x0900_3000;
#[cfg(not(test))]
const GPIO80_INTR_CFG_MASKED: u32 = (3 << 5) | (1 << 4) | (2 << 2) | (1 << 1); // 0x7a: APPS_PROC | RAW_STATUS_EN | EDGE_FALLING | POLARITY=1
#[cfg(not(test))]
const GPIO80_INTR_CFG_ARMED: u32 = GPIO80_INTR_CFG_MASKED | 1;                 // 0x7b: + INTR_ENABLE
#[cfg(not(test))]
const GPIO80_INTR_CFG_OFF: u32 = 7 << 5;                                       // 0xe0: TARGET=NONE, INTR_ENABLE=0
#[cfg(not(test))]
const INJECT_VA: usize = 0x0900_6000;
#[cfg(not(test))]
const TELEM_VA: usize = INJECT_VA + 0x40;
#[cfg(not(test))]
const SPI_VA: usize = 0x0900_8000;

const X_MAX: u32 = 720;
const Y_MAX: u32 = 1600;

const TCS_RD_ADDR: u8 = 0xf1;
#[cfg(not(test))]
const CMD_INFO_CHIP_FW_ID_RO: u16 = 0x4003;
#[cfg(not(test))]
const CMD_INFO_FW_VER_RO: u16 = 0x4005;
#[cfg(not(test))]
const CMD_TP_DATA_COORDINATES_RO: u16 = 0x4103;
#[cfg(not(test))]
const CMD_TP_DATA_STATUS_RO: u16 = 0x4125;
const TOUCH_INFO_SIZE: usize = 112; // vkey(1) + num(1) + 10*msg(70) + debug(40)
const MAX_MT: usize = 6;
#[cfg(not(test))]
const TCS_TAIL_SIZE: usize = 5;     // ecode(1) + cmd(2) + crc16(2)

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct MtContact {
    id: u8,
    x: u16,
    y: u16,
    p: u8,
    ev: u8,
    down: bool,
}

impl MtContact {
    #[cfg(not(test))]
    #[inline(always)]
    fn words(self) -> [u32; 2] {
        let w0 = (self.x as u32) | ((self.y as u32) << 16);
        let w1 = (self.id as u32)
            | ((self.down as u32) << 8)
            | ((self.ev as u32) << 16)
            | ((self.p as u32) << 24);
        [w0, w1]
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct TouchFrame {
    x: u32,
    y: u32,
    down: bool,
    any_down: bool,
    primary_id: u8,
    handoff_up: Option<(u32, u32)>,
    count: usize,
    slots: [MtContact; MAX_MT],
}

#[derive(Clone, Copy)]
struct TouchState {
    last_x: u32,
    last_y: u32,
    active_origin: (u32, u32),
    last_down: bool,
    any_down: bool,
    active_id: Option<u8>,
    suppressed: u16,
    slot_xy: [Option<(u16, u16)>; 16],
    slots: [MtContact; MAX_MT],
    slot_count: usize,
}

impl TouchState {
    const fn new() -> Self {
        Self {
            last_x: 0,
            last_y: 0,
            active_origin: (0, 0),
            last_down: false,
            any_down: false,
            active_id: None,
            suppressed: 0,
            slot_xy: [None; 16],
            slots: [MtContact { id: 0, x: 0, y: 0, p: 0, ev: 0, down: false }; MAX_MT],
            slot_count: 0,
        }
    }

    #[inline(always)]
    fn id_bit(id: u8) -> u16 {
        if id < 16 { 1u16 << id } else { 0 }
    }

    #[inline(always)]
    fn clamp_xy(x: u32, y: u32) -> (u32, u32) {
        (x.min(X_MAX - 1), y.min(Y_MAX - 1))
    }

    #[inline(always)]
    fn slot(info: &[u8; TOUCH_INFO_SIZE], i: usize) -> (u8, u32, u32, u8, u8) {
        let base = 2 + i * 7;
        let x = u16::from_le_bytes([info[base + 1], info[base + 2]]) as u32;
        let y = u16::from_le_bytes([info[base + 3], info[base + 4]]) as u32;
        (info[base], x, y, info[base + 5], info[base + 6])
    }

    #[cfg_attr(not(test), allow(dead_code))]
    fn apply(&mut self, info: &[u8; TOUCH_INFO_SIZE]) -> (u32, u32, bool) {
        let f = self.apply_multi(info);
        (f.x, f.y, f.down)
    }

    /// Update primary single-pointer and up to `MAX_MT` active multi-touch contacts
    /// from one 112-byte ICNL9916C packet.
    ///
    /// Preserves lift (`ev == 4`) coordinates and avoids letting a stationary
    /// resting finger (`ev == 3`) shadow a new `DOWN` (`ev == 1`) or hijack
    /// pointer focus after the swiping finger releases.
    fn apply_multi(&mut self, info: &[u8; TOUCH_INFO_SIZE]) -> TouchFrame {
        let num = (info[1] as usize).min(10);
        let mut active_mask = 0u16;
        let mut present_mask = 0u16;
        for i in 0..num {
            let (id, _, _, _, ev) = Self::slot(info, i);
            // Only continuous non-UP, non-DOWN contacts keep an old suppression alive;
            // lifting (`ev == 4`), vanishing, or a fresh `DOWN` (`ev == 1`) clears it.
            if ev == 2 || ev == 3 {
                active_mask |= Self::id_bit(id);
            }
            if matches!(ev, 1..=4) {
                present_mask |= Self::id_bit(id);
            }
        }
        self.suppressed &= active_mask;
        for id in 0..16usize {
            if (present_mask & (1u16 << id)) == 0 {
                self.slot_xy[id] = None;
            }
        }

        // Extract active slots (`ev in 1..=3`) first, then `ev == 4` lifts if room remains,
        // deduplicating by tracking id and preserving per-slot lift coordinates.
        let mut slots = [MtContact { id: 0, x: 0, y: 0, p: 0, ev: 0, down: false }; MAX_MT];
        let mut count = 0usize;
        let mut any_down = false;
        let mut seen = [false; 16];
        for pass_down in [true, false] {
            for i in 0..num {
                let (id, x, y, p, ev) = Self::slot(info, i);
                let is_down = matches!(ev, 1..=3);
                if (pass_down && !is_down) || (!pass_down && ev != 4) {
                    continue;
                }
                if (id as usize) < 16 {
                    if seen[id as usize] {
                        continue;
                    }
                    seen[id as usize] = true;
                } else if slots[..count].iter().any(|s| s.id == id) {
                    continue;
                }
                let (cx, cy) = if is_down {
                    any_down = true;
                    let c = Self::clamp_xy(x, y);
                    if (id as usize) < 16 {
                        self.slot_xy[id as usize] = Some((c.0 as u16, c.1 as u16));
                    }
                    c
                } else {
                    let c = if x != 0 || y != 0 {
                        Self::clamp_xy(x, y)
                    } else if (id as usize) < 16 {
                        self.slot_xy[id as usize].map_or((0, 0), |(lx, ly)| (lx as u32, ly as u32))
                    } else {
                        (0, 0)
                    };
                    if (id as usize) < 16 {
                        self.slot_xy[id as usize] = None;
                    }
                    c
                };
                if count < MAX_MT {
                    slots[count] = MtContact { id, x: cx as u16, y: cy as u16, p, ev, down: is_down };
                    count += 1;
                }
            }
        }

        let old_id = self.active_id;
        let (px, py, pdown, handoff_up) = self.apply_primary(info, num, active_mask);
        self.any_down = any_down;
        self.slots = slots;
        self.slot_count = count;
        TouchFrame {
            x: px,
            y: py,
            down: pdown,
            any_down,
            primary_id: self.active_id.or(old_id).unwrap_or(0),
            handoff_up,
            count,
            slots,
        }
    }

    fn apply_primary(
        &mut self,
        info: &[u8; TOUCH_INFO_SIZE],
        num: usize,
        active_mask: u16,
    ) -> (u32, u32, bool, Option<(u32, u32)>) {
        if let Some(aid) = self.active_id.filter(|_| self.last_down) {
            let mut found: Option<(u32, u32, u8)> = None;
            let mut other_down: Option<(u8, u32, u32)> = None;
            for i in 0..num {
                let (id, x, y, _, ev) = Self::slot(info, i);
                if id == aid && found.is_none() {
                    found = Some((x, y, ev));
                } else if id != aid && ev == 1 && other_down.is_none() {
                    other_down = Some((id, x, y));
                }
            }
            match found {
                Some((x, y, ev)) if ev == 1 || ev == 2 || ev == 3 => {
                    let (cx, cy) = Self::clamp_xy(x, y);
                    // A resting finger (`STAY`, or `MOVE` with small capacitive jitter <= 4 px/step
                    // and < 16 px total drift from touch origin) yields atomically to a new `DOWN`
                    // on another slot: emit the old slot's `UP` in `handoff_up` and activate `new_id`
                    // immediately in this same packet so a quick tap (`ev=1` then `ev=4`) is
                    // never dropped between IRQs.
                    let step_delta = cx.abs_diff(self.last_x).max(cy.abs_diff(self.last_y));
                    let total_drift = cx.abs_diff(self.active_origin.0).max(cy.abs_diff(self.active_origin.1));
                    let resting = ev == 3 || (ev == 2 && step_delta <= 4 && total_drift < 16);
                    // Only the edge-palm heuristic may yield the legacy pointer.
                    // A stationary pinch anchor is still an intentional contact.
                    if resting && (cx < 24 || cx >= 720 - 24) {
                        if let Some((new_id, nx, ny)) = other_down {
                            let prev_xy = (self.last_x, self.last_y);
                            self.suppressed |= Self::id_bit(aid);
                            let (nx, ny) = Self::clamp_xy(nx, ny);
                            self.last_x = nx;
                            self.last_y = ny;
                            self.active_origin = (nx, ny);
                            self.last_down = true;
                            self.active_id = Some(new_id);
                            return (nx, ny, true, Some(prev_xy));
                        }
                    }
                    self.last_x = cx;
                    self.last_y = cy;
                    self.last_down = true;
                    return (cx, cy, true, None);
                }
                Some((x, y, 4)) => {
                    if x != 0 || y != 0 {
                        let (cx, cy) = Self::clamp_xy(x, y);
                        self.last_x = cx;
                        self.last_y = cy;
                    }
                    self.suppressed |= active_mask & !Self::id_bit(aid);
                    self.active_id = None;
                    self.last_down = false;
                    return (self.last_x, self.last_y, false, None);
                }
                _ => {
                    self.suppressed |= active_mask;
                    self.active_id = None;
                    self.last_down = false;
                    return (self.last_x, self.last_y, false, None);
                }
            }
        }
        self.last_down = false;

        let mut picked: Option<(u8, u32, u32, u8)> = None;
        for i in 0..num {
            let (id, x, y, _, ev) = Self::slot(info, i);
            if (Self::id_bit(id) & self.suppressed) != 0 {
                continue;
            }
            let rank = match ev {
                1 => 1u8, // DOWN
                2 => 2u8, // MOVE
                3 => 3u8, // STAY
                _ => continue,
            };
            if picked.map_or(true, |(_, _, _, best)| rank < best) {
                picked = Some((id, x, y, rank));
            }
        }

        if let Some((id, x, y, _)) = picked {
            let (cx, cy) = Self::clamp_xy(x, y);
            self.last_x = cx;
            self.last_y = cy;
            self.active_origin = (cx, cy);
            self.last_down = true;
            self.active_id = Some(id);
            (cx, cy, true, None)
        } else {
            self.active_id = None;
            self.last_down = false;
            (self.last_x, self.last_y, false, None)
        }
    }
}

#[cfg(not(test))]
static mut READY: bool = false;
#[cfg(not(test))]
static mut STATE: TouchState = TouchState::new();
#[cfg(not(test))]
static mut OK_READS: u32 = 0;
#[cfg(not(test))]
static mut ERR_READS: u32 = 0;
#[cfg(not(test))]
static mut IRQ_LO_COUNT: u32 = 0;

#[cfg(not(test))]
#[inline(always)]
fn rd32(addr: usize) -> u32 {
    // QUPv3 SPI0 and TLMM GPIO80 are mapped Device-nGnRnE (`device_attrs = 0`),
    // so volatile loads preserve peripheral order without per-poll `dsb sy`.
    unsafe { (addr as *const u32).read_volatile() }
}

#[cfg(not(test))]
#[inline(always)]
fn wr32(addr: usize, val: u32) {
    unsafe {
        asm!("dsb sy", options(nostack, preserves_flags));
        (addr as *mut u32).write_volatile(val);
        asm!("dsb sy", options(nostack, preserves_flags));
    }
}

#[cfg(not(test))]
#[inline(always)]
fn telem_set(slot: usize, val: u32) {
    unsafe {
        (TELEM_VA as *mut u32).add(slot).write_volatile(val);
    }
}

#[cfg(not(test))]
fn delay_us(us: u64) {
    let freq: u64;
    let start: u64;
    unsafe {
        asm!("mrs {}, cntfrq_el0", out(reg) freq, options(nomem, nostack));
        asm!("isb; mrs {}, cntvct_el0", out(reg) start, options(nomem, nostack));
    }
    let ticks = (freq.saturating_mul(us)) / 1_000_000;
    let target = start.wrapping_add(if ticks > 0 { ticks } else { 1 });
    loop {
        let now: u64;
        unsafe {
            asm!("mrs {}, cntvct_el0", out(reg) now, options(nomem, nostack));
        }
        if now.wrapping_sub(target) < (1u64 << 63) {
            break;
        }
    }
}

fn cts_crc16(data: &[u8]) -> u16 {
    let mut crc: u16 = 0;
    for &b in data {
        crc ^= (b as u16) << 8;
        for _ in 0..8 {
            if (crc & 0x8000) != 0 {
                crc = (crc << 1) ^ 0x8005;
            } else {
                crc <<= 1;
            }
        }
    }
    crc
}

#[cfg(not(test))]
fn geni_spi_xfer(tx: &[u8], rx: &mut [u8]) -> bool {
    let txlen = tx.len();
    let rxlen = rx.len();
    wr32(SPI_VA + 0x250, 0); // SE_SPI_DEMUX_SEL = CS0
    wr32(SPI_VA + 0x618, 0xffff_ffff); // SE_GENI_M_IRQ_CLEAR

    let op: u32 = if txlen > 0 && rxlen > 0 {
        wr32(SPI_VA + 0x26c, txlen as u32);
        wr32(SPI_VA + 0x270, rxlen as u32);
        3 // SPI_TX_RX on Khaje GENI FW 0x102
    } else if txlen > 0 {
        wr32(SPI_VA + 0x26c, txlen as u32);
        1 // SPI_TX_ONLY
    } else if rxlen > 0 {
        wr32(SPI_VA + 0x270, rxlen as u32);
        2 // SPI_RX_ONLY
    } else {
        return true;
    };

    wr32(SPI_VA + 0x25c, 0); // SE_SPI_TRANS_CFG: CS_TOGGLE = 0
    wr32(SPI_VA + 0x600, op << 27); // SE_GENI_M_CMD0

    let mut ti = 0usize;
    let mut ri = 0usize;
    for _ in 0..100_000u32 {
        while ti < txlen {
            let cnt = rd32(SPI_VA + 0x800) & 0x0fff_ffff;
            if cnt >= 14 {
                break;
            }
            wr32(SPI_VA + 0x700, tx[ti] as u32);
            ti += 1;
        }
        while ri < rxlen {
            let cnt = rd32(SPI_VA + 0x804) & 0x01ff_ffff;
            if cnt == 0 {
                break;
            }
            rx[ri] = (rd32(SPI_VA + 0x780) & 0xff) as u8;
            ri += 1;
        }
        let irq = rd32(SPI_VA + 0x610);
        if (irq & 1) != 0 && ti == txlen {
            while ri < rxlen && (rd32(SPI_VA + 0x804) & 0x01ff_ffff) != 0 {
                rx[ri] = (rd32(SPI_VA + 0x780) & 0xff) as u8;
                ri += 1;
            }
            if ri == rxlen {
                wr32(SPI_VA + 0x618, irq);
                return true;
            }
        }
    }
    wr32(SPI_VA + 0x604, 1); // M_CMD_CANCEL
    delay_us(200);
    wr32(SPI_VA + 0x618, 0xffff_ffff);
    false
}

fn pack_tcs_read(cmd: u16, rdatalen: u16) -> [u8; 7] {
    let mut tx = [0u8; 7];
    tx[0] = TCS_RD_ADDR;
    tx[1] = (cmd & 0xff) as u8;
    tx[2] = (cmd >> 8) as u8;
    tx[3] = (rdatalen & 0xff) as u8;
    tx[4] = (rdatalen >> 8) as u8;
    let crc = cts_crc16(&tx[..5]);
    tx[5] = (crc & 0xff) as u8;
    tx[6] = (crc >> 8) as u8;
    tx
}

#[cfg(not(test))]
fn tcs_read_2cs(cmd: u16, out: &mut [u8]) -> bool {
    let rlen = out.len();
    if rlen + TCS_TAIL_SIZE > 128 {
        return false;
    }
    let tx = pack_tcs_read(cmd, rlen as u16);
    if !geni_spi_xfer(&tx, &mut []) {
        return false;
    }
    delay_us(120);
    let mut rx = [0u8; 128];
    let total = rlen + TCS_TAIL_SIZE;
    if !geni_spi_xfer(&[], &mut rx[..total]) {
        return false;
    }
    let crc_got = u16::from_le_bytes([rx[total - 2], rx[total - 1]]);
    let crc_exp = cts_crc16(&rx[..total - 2]);
    if crc_got != crc_exp || rx[total - 5] != 0 {
        return false;
    }
    out.copy_from_slice(&rx[..rlen]);
    true
}

#[cfg(not(test))]
fn read_touch_packet(force_coords: bool) -> Option<TouchFrame> {
    let mut info = [0u8; TOUCH_INFO_SIZE];
    let active_down = unsafe { (*(&raw const STATE)).any_down };
    // Use the proven 2-CS protocol (matching loader.c cts_tcs_read) rather than
    // single-CS TX_RX, retrying coordinates (0x4103) once after a brief turnaround
    // settle before falling back to status (0x4125).
    let ok = if force_coords || active_down {
        tcs_read_2cs(CMD_TP_DATA_COORDINATES_RO, &mut info)
            || {
                delay_us(150);
                tcs_read_2cs(CMD_TP_DATA_COORDINATES_RO, &mut info)
            }
            || tcs_read_2cs(CMD_TP_DATA_STATUS_RO, &mut info)
    } else {
        tcs_read_2cs(CMD_TP_DATA_STATUS_RO, &mut info)
    };
    if !ok {
        unsafe {
            ERR_READS = ERR_READS.wrapping_add(1);
            telem_set(3, ERR_READS);
        }
        return None;
    }
    unsafe {
        OK_READS = OK_READS.wrapping_add(1);
        telem_set(2, OK_READS);
        let frame = (*(&raw mut STATE)).apply_multi(&info);
        telem_set(5, frame.x);
        telem_set(6, frame.y);
        telem_set(7, if frame.down { 1 } else { 0 });
        Some(frame)
    }
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_irq_start() -> bool {
    if !unsafe { READY } {
        return false;
    }
    // Configure SM6225 TLMM GPIO80 falling-edge + RAW_STATUS_EN + APPS_PROC (masked
    // first), clear any stale latch raised when RAW_STATUS_EN transitions 0->1, then
    // enable INTR_ENABLE. (SM6225 pinctrl-msm.c: intr_detection_width=2 requires
    // POLARITY=1 for EDGE_FALLING and intr_ack_high=0 so write 0 clears INTR_STATUS.)
    wr32(GPIO80_VA + 0x08, GPIO80_INTR_CFG_MASKED);
    wr32(GPIO80_VA + 0x0c, 0);
    wr32(GPIO80_VA + 0x08, GPIO80_INTR_CFG_ARMED);
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_irq_take() -> bool {
    if (rd32(GPIO80_VA + 0x0c) & 1) == 0 {
        return false;
    }
    // Clear INTR_STATUS BEFORE reading SPI so any fresh falling edge arriving during
    // the ~550 us SPI transaction re-latches cleanly.
    wr32(GPIO80_VA + 0x0c, 0);
    unsafe {
        IRQ_LO_COUNT = IRQ_LO_COUNT.wrapping_add(1);
        telem_set(4, IRQ_LO_COUNT);
    }
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_irq_still_low() -> bool {
    // Brief settle so an INT pin deasserting right after SPI CS rises does not
    // cause a spurious extra read, while catching back-to-back reports where
    // active-low INT stays LOW without producing a second falling edge.
    delay_us(30);
    if (rd32(GPIO80_VA + 0x0c) & 1) == 0 && (rd32(GPIO80_VA + 0x04) & 1) != 0 {
        return false;
    }
    wr32(GPIO80_VA + 0x0c, 0);
    unsafe {
        IRQ_LO_COUNT = IRQ_LO_COUNT.wrapping_add(1);
        telem_set(4, IRQ_LO_COUNT);
    }
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_irq_stop() {
    wr32(GPIO80_VA + 0x08, GPIO80_INTR_CFG_OFF);
    wr32(GPIO80_VA + 0x0c, 0);
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_initialize(error: *mut u8) {
    unsafe {
        if !error.is_null() {
            *error = 0;
        }
    }
    let fwrev = rd32(SPI_VA + 0x068);
    if ((fwrev >> 8) & 0xff) != 1 {
        telem_set(0, 0xdead_0001);
        return;
    }
    let mut idb = [0u8; 2];
    let mut verb = [0u8; 2];
    let id_ok = tcs_read_2cs(CMD_INFO_CHIP_FW_ID_RO, &mut idb);
    let ver_ok = tcs_read_2cs(CMD_INFO_FW_VER_RO, &mut verb);
    let fwid = u16::from_le_bytes(idb) as u32;
    let fwver = u16::from_le_bytes(verb) as u32;
    telem_set(0, if id_ok { fwid } else { 0xeeee_0000 | fwid });
    telem_set(1, if ver_ok { fwver } else { 0xeeee_0000 | fwver });
    if id_ok && fwid != 0 && fwid != 0xffff {
        unsafe {
            READY = true;
        }
    }
}

#[cfg_attr(test, allow(dead_code))]
fn mbox_frame(sample: u32) -> TouchFrame {
    let held = sample & (1 << 30) != 0;
    let sx = sample & 0x7fff;
    let sy = (sample >> 15) & 0x7fff;
    let mut slots = [MtContact { id: 0, x: 0, y: 0, p: 0, ev: 0, down: false }; MAX_MT];
    slots[0] = MtContact {
        id: 0,
        x: sx as u16,
        y: sy as u16,
        p: 0,
        ev: if held { 2 } else { 4 },
        down: held,
    };
    TouchFrame {
        x: sx,
        y: sy,
        down: held,
        any_down: held,
        primary_id: 0,
        handoff_up: None,
        count: 1,
        slots,
    }
}

#[cfg(not(test))]
fn sample_inject_frame() -> Option<TouchFrame> {
    let mailbox = unsafe { &*(INJECT_VA as *const AtomicU32) };
    let sample = mailbox.load(Ordering::Acquire);
    if sample & (1 << 31) != 0 {
        let f = mbox_frame(sample);
        if !f.down {
            let _ = mailbox.compare_exchange(sample, 0, Ordering::AcqRel, Ordering::Acquire);
        }
        return Some(f);
    }
    None
}

#[cfg(not(test))]
fn cached_state_frame() -> TouchFrame {
    let s = unsafe { *(&raw const STATE) };
    TouchFrame {
        x: s.last_x,
        y: s.last_y,
        down: s.last_down,
        any_down: s.any_down,
        primary_id: s.active_id.unwrap_or(0),
        handoff_up: None,
        count: s.slot_count,
        slots: s.slots,
    }
}

#[cfg(not(test))]
fn sample_frame(liveness_irq: bool) -> Option<TouchFrame> {
    // 1. A held USB contact persists between polls. Deliver its release once,
    //    then resume sampling the panel. A concurrent new press stays pending.
    if let Some(f) = sample_inject_frame() {
        return Some(f);
    }

    // 2. When IRQ mode is active and the panel is idle (no finger down, INT high,
    //    no latched TLMM edge), answer Display's 500 ms liveness poll from cached
    //    state with zero idle SPI transactions. If a finger is held or INT is low,
    //    read hardware as a stuck-down recovery safety net.
    if unsafe { READY } {
        let irq_low = (rd32(GPIO80_VA + 0x04) & 1) == 0;
        let irq_latched = (rd32(GPIO80_VA + 0x0c) & 1) != 0;
        if liveness_irq && !unsafe { (*(&raw const STATE)).any_down } && !irq_low && !irq_latched {
            return Some(cached_state_frame());
        }
        if irq_low {
            unsafe {
                IRQ_LO_COUNT = IRQ_LO_COUNT.wrapping_add(1);
                telem_set(4, IRQ_LO_COUNT);
            }
        }
        return read_touch_packet(irq_low || irq_latched);
    }

    Some(TouchFrame {
        x: 0,
        y: 0,
        down: false,
        any_down: false,
        primary_id: 0,
        handoff_up: None,
        count: 0,
        slots: [MtContact { id: 0, x: 0, y: 0, p: 0, ev: 0, down: false }; MAX_MT],
    })
}

#[cfg(not(test))]
unsafe fn write_multi_out(
    frame: &TouchFrame,
    x: *mut u32,
    y: *mut u32,
    down: *mut bool,
    any_down: *mut bool,
    primary_id: *mut u32,
    slot_count: *mut u32,
    slot_words: *mut u32,
    max_slots: u32,
) {
    let cap = frame.count.min(max_slots as usize).min(MAX_MT);
    if !x.is_null() { *x = frame.x; }
    if !y.is_null() { *y = frame.y; }
    if !down.is_null() { *down = frame.down; }
    if !any_down.is_null() { *any_down = frame.any_down; }
    if !primary_id.is_null() { *primary_id = frame.primary_id as u32; }
    if !slot_count.is_null() { *slot_count = cap as u32; }
    if !slot_words.is_null() {
        for i in 0..cap {
            let w = frame.slots[i].words();
            *slot_words.add(2 * i) = w[0];
            *slot_words.add(2 * i + 1) = w[1];
        }
    }
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_sample(x: *mut u32, y: *mut u32, down: *mut bool) -> bool {
    let Some(frame) = sample_frame(false) else {
        return false;
    };
    unsafe {
        *x = frame.x;
        *y = frame.y;
        *down = frame.down;
    }
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_sample_multi(
    x: *mut u32,
    y: *mut u32,
    down: *mut bool,
    any_down: *mut bool,
    primary_id: *mut u32,
    slot_count: *mut u32,
    slot_words: *mut u32,
    max_slots: u32,
) -> bool {
    let Some(frame) = sample_frame(false) else {
        return false;
    };
    unsafe {
        write_multi_out(&frame, x, y, down, any_down, primary_id, slot_count, slot_words, max_slots);
    }
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_sample_multi_liveness(
    x: *mut u32,
    y: *mut u32,
    down: *mut bool,
    any_down: *mut bool,
    primary_id: *mut u32,
    slot_count: *mut u32,
    slot_words: *mut u32,
    max_slots: u32,
) -> bool {
    let Some(frame) = sample_frame(true) else {
        return false;
    };
    unsafe {
        write_multi_out(&frame, x, y, down, any_down, primary_id, slot_count, slot_words, max_slots);
    }
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_sample_multi_irq(
    x: *mut u32,
    y: *mut u32,
    down: *mut bool,
    any_down: *mut bool,
    primary_id: *mut u32,
    handoff_up: *mut bool,
    handoff_x: *mut u32,
    handoff_y: *mut u32,
    slot_count: *mut u32,
    slot_words: *mut u32,
    max_slots: u32,
) -> bool {
    if !unsafe { READY } {
        return false;
    }
    let Some(frame) = read_touch_packet(true) else {
        return false;
    };
    unsafe {
        if let Some((hx, hy)) = frame.handoff_up {
            if !handoff_up.is_null() { *handoff_up = true; }
            if !handoff_x.is_null() { *handoff_x = hx; }
            if !handoff_y.is_null() { *handoff_y = hy; }
        } else if !handoff_up.is_null() {
            *handoff_up = false;
        }
        write_multi_out(&frame, x, y, down, any_down, primary_id, slot_count, slot_words, max_slots);
    }
    true
}

#[cfg(not(test))]
#[no_mangle]
pub extern "C" fn touch_sample_inject(
    x: *mut u32,
    y: *mut u32,
    down: *mut bool,
    any_down: *mut bool,
    primary_id: *mut u32,
    slot_count: *mut u32,
    slot_words: *mut u32,
    max_slots: u32,
) -> bool {
    let Some(frame) = sample_inject_frame() else {
        return false;
    };
    unsafe {
        write_multi_out(&frame, x, y, down, any_down, primary_id, slot_count, slot_words, max_slots);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet(slots: &[(u8, u16, u16, u8)]) -> [u8; TOUCH_INFO_SIZE] {
        let mut info = [0u8; TOUCH_INFO_SIZE];
        info[1] = slots.len() as u8;
        for (i, &(id, x, y, ev)) in slots.iter().take(10).enumerate() {
            let base = 2 + i * 7;
            info[base] = id;
            info[base + 1..base + 3].copy_from_slice(&x.to_le_bytes());
            info[base + 3..base + 5].copy_from_slice(&y.to_le_bytes());
            info[base + 6] = ev;
        }
        info
    }

    #[test]
    fn preserves_lift_coordinates_and_clamps_panel_bounds() {
        let mut s = TouchState::new();
        assert_eq!(s.apply(&packet(&[(0, 900, 1700, 1)])), (719, 1599, true));
        assert_eq!(s.apply(&packet(&[(0, 360, 1495, 4)])), (360, 1495, false));
        assert_eq!(s.apply(&packet(&[])), (360, 1495, false));
    }

    #[test]
    fn resting_slot_does_not_shadow_new_swipe_or_phantom_tap_on_lift() {
        let mut s = TouchState::new();
        // Palm rests on slot 0 and becomes stationary (`STAY`).
        assert_eq!(s.apply(&packet(&[(0, 20, 900, 1)])), (20, 900, true));
        assert_eq!(s.apply(&packet(&[(0, 20, 900, 3)])), (20, 900, true));
        // Swiping thumb presses on slot 1 while palm remains on slot 0: emit atomic
        // `handoff_up` for slot 0 AND activate slot 1 immediately in the same packet.
        let h = s.apply_multi(&packet(&[(0, 20, 900, 3), (1, 360, 1570, 1)]));
        assert_eq!(h.handoff_up, Some((20, 900)));
        assert_eq!((h.x, h.y, h.down, h.primary_id), (360, 1570, true, 1));
        // Track slot 1 upward.
        assert_eq!(s.apply(&packet(&[(0, 20, 900, 3), (1, 360, 1520, 2)])), (360, 1520, true));
        // Thumb lifts while palm is still resting: preserve lift XY and suppress palm.
        assert_eq!(s.apply(&packet(&[(0, 20, 900, 3), (1, 360, 1460, 4)])), (360, 1460, false));
        assert_eq!(s.apply(&packet(&[(0, 20, 900, 3)])), (360, 1460, false));
        // Once palm lifts and re-taps, slot 0 works normally again.
        assert_eq!(s.apply(&packet(&[])), (360, 1460, false));
        assert_eq!(s.apply(&packet(&[(0, 40, 800, 1)])), (40, 800, true));
    }

    #[test]
    fn quick_tap_on_second_slot_while_palm_stays_is_not_swallowed() {
        let mut s = TouchState::new();
        // Palm rests on slot 0 and enters STAY.
        let _ = s.apply_multi(&packet(&[(0, 18, 950, 1)]));
        let _ = s.apply_multi(&packet(&[(0, 18, 950, 3)]));
        // Quick tap on slot 1 (DOWN in one IRQ packet, immediate UP in the very next):
        let f_down = s.apply_multi(&packet(&[(0, 18, 950, 3), (1, 360, 1530, 1)]));
        assert_eq!(f_down.handoff_up, Some((18, 950)));
        assert_eq!((f_down.x, f_down.y, f_down.down, f_down.primary_id), (360, 1530, true, 1));
        let f_up = s.apply_multi(&packet(&[(0, 18, 950, 3), (1, 360, 1530, 4)]));
        assert_eq!(f_up.handoff_up, None);
        assert_eq!((f_up.x, f_up.y, f_up.down), (360, 1530, false));
    }

    #[test]
    fn moving_primary_finger_ignores_incidental_second_touch() {
        let mut s = TouchState::new();
        assert_eq!(s.apply(&packet(&[(0, 360, 1560, 1)])), (360, 1560, true));
        assert_eq!(
            s.apply(&packet(&[(0, 360, 1510, 2), (1, 15, 1100, 1)])),
            (360, 1510, true)
        );
    }

    #[test]
    fn jittering_resting_finger_hands_off_to_new_tap_but_drifted_drag_does_not() {
        // Resting edge finger with 2 px capacitive `ev == 2` jitter hands off atomically
        // to a fresh tap on slot 1.
        let mut s = TouchState::new();
        let _ = s.apply_multi(&packet(&[(0, 16, 940, 1)]));
        let _ = s.apply_multi(&packet(&[(0, 18, 941, 2)]));
        let h = s.apply_multi(&packet(&[(0, 17, 942, 2), (1, 360, 820, 1)]));
        assert_eq!(h.handoff_up, Some((18, 941)));
        assert_eq!((h.x, h.y, h.down, h.primary_id), (360, 820, true, 1));
        let lift = s.apply_multi(&packet(&[(0, 18, 941, 2), (1, 360, 820, 4)]));
        assert_eq!((lift.x, lift.y, lift.down), (360, 820, false));
        // Resting edge finger remains suppressed after slot 1 lifts.
        assert_eq!(s.apply(&packet(&[(0, 19, 942, 2)])), (360, 820, false));

        // Slow active drag (>= 16 px cumulative drift from origin, even with <= 4 px/step)
        // keeps primary focus and ignores an incidental second touch.
        let mut d = TouchState::new();
        let _ = d.apply_multi(&packet(&[(0, 360, 1200, 1)]));
        for step in 1..=4u16 {
            let _ = d.apply_multi(&packet(&[(0, 360, 1200 - step * 4, 2)]));
        }
        let keep = d.apply_multi(&packet(&[(0, 360, 1180, 2), (1, 20, 900, 1)]));
        assert_eq!(keep.handoff_up, None);
        assert_eq!((keep.x, keep.y, keep.down, keep.primary_id), (360, 1180, true, 0));
    }

    #[test]
    fn pack_tcs_read_computes_little_endian_crc() {
        let p = pack_tcs_read(0x4103, 112);
        assert_eq!(p[0], 0xf1);
        assert_eq!(u16::from_le_bytes([p[1], p[2]]), 0x4103);
        assert_eq!(u16::from_le_bytes([p[3], p[4]]), 112);
        assert_eq!(u16::from_le_bytes([p[5], p[6]]), cts_crc16(&p[..5]));
    }

    fn packet_p(slots: &[(u8, u16, u16, u8, u8)]) -> [u8; TOUCH_INFO_SIZE] {
        let mut info = [0u8; TOUCH_INFO_SIZE];
        info[1] = slots.len() as u8;
        for (i, &(id, x, y, p, ev)) in slots.iter().take(10).enumerate() {
            let base = 2 + i * 7;
            info[base] = id;
            info[base + 1..base + 3].copy_from_slice(&x.to_le_bytes());
            info[base + 3..base + 5].copy_from_slice(&y.to_le_bytes());
            info[base + 5] = p;
            info[base + 6] = ev;
        }
        info
    }

    #[test]
    fn multi_touch_pinch_start_keeps_stay_and_down_contacts_and_any_down() {
        let mut s = TouchState::new();
        // Finger 0 lands and settles into STAY (ev=3).
        let f0 = s.apply_multi(&packet_p(&[(0, 200, 600, 22, 1)]));
        assert!(f0.down && f0.any_down && f0.count == 1);
        assert_eq!(f0.slots[0], MtContact { id: 0, x: 200, y: 600, p: 22, ev: 1, down: true });
        let f1 = s.apply_multi(&packet_p(&[(0, 200, 600, 22, 3)]));
        assert!(f1.down && f1.any_down);

        // Finger 1 lands while finger 0 is STAY:
        // A resting pinch anchor stays primary while the other finger lands.
        let f2 = s.apply_multi(&packet_p(&[(0, 200, 600, 22, 3), (1, 500, 1000, 28, 1)]));
        assert_eq!(f2.handoff_up, None);
        assert!(f2.down);
        assert_eq!((f2.x, f2.y, f2.primary_id), (200, 600, 0));
        assert!(f2.any_down);
        assert!(s.any_down);
        assert_eq!(f2.count, 2);
        assert_eq!(f2.slots[0], MtContact { id: 0, x: 200, y: 600, p: 22, ev: 3, down: true });
        assert_eq!(f2.slots[1], MtContact { id: 1, x: 500, y: 1000, p: 28, ev: 1, down: true });

        // Both fingers move simultaneously with bounds clamping.
        let f3 = s.apply_multi(&packet_p(&[(0, 160, 560, 24, 2), (1, 900, 1700, 30, 2)]));
        assert!(f3.down && f3.any_down);
        assert_eq!(f3.primary_id, 0);
        assert_eq!(f3.count, 2);
        assert_eq!(f3.slots[0], MtContact { id: 0, x: 160, y: 560, p: 24, ev: 2, down: true });
        assert_eq!(f3.slots[1], MtContact { id: 1, x: 719, y: 1599, p: 30, ev: 2, down: true });
    }

    #[test]
    fn multi_touch_primary_or_secondary_lift_keeps_remaining_slot_and_preserves_xy() {
        let mut s = TouchState::new();
        let _ = s.apply_multi(&packet_p(&[(0, 200, 500, 18, 1), (1, 500, 900, 20, 1)]));
        // Primary (0) lifts while secondary (1) keeps moving; primary lifts with preserved XY,
        // slot 1 stays down (`any_down = true`).
        let f1 = s.apply_multi(&packet_p(&[(0, 0, 0, 0, 4), (1, 520, 920, 21, 2)]));
        assert!(!f1.down);
        assert!(f1.any_down);
        assert_eq!(f1.count, 2);
        assert_eq!(f1.slots[0], MtContact { id: 1, x: 520, y: 920, p: 21, ev: 2, down: true });
        assert_eq!(f1.slots[1], MtContact { id: 0, x: 200, y: 500, p: 0, ev: 4, down: false });

        // Secondary lifts (ev=4) -> both `down` and `any_down` become false.
        let f2 = s.apply_multi(&packet_p(&[(1, 525, 930, 0, 4)]));
        assert!(!f2.down && !f2.any_down);
        assert_eq!(f2.count, 1);
        assert_eq!(f2.slots[0], MtContact { id: 1, x: 525, y: 930, p: 0, ev: 4, down: false });

        // Empty packet clears all contacts.
        let f3 = s.apply_multi(&packet(&[]));
        assert!(!f3.down && !f3.any_down && f3.count == 0);
    }

    #[test]
    fn multi_touch_secondary_lift_while_primary_stays_down() {
        let mut s = TouchState::new();
        let _ = s.apply_multi(&packet_p(&[(0, 300, 700, 19, 1)]));
        let _ = s.apply_multi(&packet_p(&[(0, 310, 710, 19, 2), (2, 600, 1100, 25, 1)]));
        // Secondary slot 2 lifts while primary slot 0 stays active.
        let f = s.apply_multi(&packet_p(&[(0, 320, 720, 19, 2), (2, 605, 1105, 0, 4)]));
        assert!(f.down && f.any_down);
        assert_eq!((f.x, f.y, f.primary_id), (320, 720, 0));
        assert_eq!(f.count, 2);
        assert_eq!(f.slots[0], MtContact { id: 0, x: 320, y: 720, p: 19, ev: 2, down: true });
        assert_eq!(f.slots[1], MtContact { id: 2, x: 605, y: 1105, p: 0, ev: 4, down: false });
    }

    #[test]
    fn usb_mbox_frame_populates_single_slot() {
        let down = (1u32 << 31) | (1u32 << 30) | (1200u32 << 15) | 360u32;
        let fd = mbox_frame(down);
        assert!(fd.down && fd.any_down && fd.count == 1 && fd.primary_id == 0);
        assert_eq!(fd.slots[0], MtContact { id: 0, x: 360, y: 1200, p: 0, ev: 2, down: true });

        let up = (1u32 << 31) | (1200u32 << 15) | 360u32;
        let fu = mbox_frame(up);
        assert!(!fu.down && !fu.any_down && fu.count == 1);
        assert_eq!(fu.slots[0], MtContact { id: 0, x: 360, y: 1200, p: 0, ev: 4, down: false });
    }
}
