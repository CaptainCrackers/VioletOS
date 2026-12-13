//! Bare-metal Qualcomm SM6225 (Khaje) FPC1520 fingerprint backend for Moto G Play 2024 (fogona).
//!
//! Runs inside the isolated EL0 FINGERPRINT seL4 service (ID 30), and carries its key service's
//! messages to keymaster64 (`Wire` below). Only an image built with --fp-service maps the GPIOs and
//! the TA; without them `init_sensor` is never called.
//!   - TLMM GPIOs (only Normal-World pins; never maps TZ GPIOs 14..17 or QUPv3 SE5):
//!       0x0900_0000 -> GPIO 83 (0x00553000, IRQ input, CTL=0x000)
//!       0x0900_1000 -> GPIO 104 (0x00968000, RST out, CTL=0x12c0, EGPIO_ENABLE bit 12)
//!       0x0900_2000 -> GPIO 108 (0x0096c000, LDO_EN out, CTL=0x1200, EGPIO_ENABLE bit 12)
//!   - RO signed TA staging:
//!       0x0a00_0000 (PA 0xf200_0000, 4 MiB RO cacheable) -> fpctzapp.fpta
//!   - Uncached 8 MiB SHMBridge:
//!       0x0b00_0000 (PA 0xf240_0000..0xf2bf_ffff, 8 MiB RW uncached)
//!   - Least-privilege badged seL4_CapSMC capabilities (slots 16..27, 6, 8).

use core::arch::asm;
use core::ptr::{read_volatile, write_volatile};
use core::sync::atomic::{fence as atomic_fence, Ordering};

use crate::process::keymint::Wire;
use crate::protocol::{delay_ms, Message, OK};

const STORAGE_SLOT: u32 = 5;
const STORAGE_WIN: *mut u8 = 0x0931_0000 as *mut u8;
const FP_RPMB_OP: u32 = 0x5250_4d42; // "RPMB" — Storage W-LUN 0xC4 courier (KEY_PROG blocked)

extern "C" {
    fn fogona_fp_smc(cap_slot: u32, regs: *mut u64) -> i32;
}

// Virtual addresses mapped by fogona_supervisor.h into FINGERPRINT.
const VA_GPIO_IRQ: usize = 0x0900_0000;
const VA_GPIO_RST: usize = 0x0900_1000;
const VA_GPIO_LDO: usize = 0x0900_2000;
const VA_TA_RO: usize = 0x0a00_0000;
const VA_SHM: usize = 0x0b00_0000;

// Fixed physical addresses matching fogona_supervisor.h.
const PA_SHM_BASE: u64 = 0xf240_0000;
const SHM_SIZE: u64 = 0x0080_0000; // 8 MiB

// Offsets inside the 8 MiB uncached SHMBridge (VA = VA_SHM + off, PA = PA_SHM_BASE + off).
const OFF_FW_BUF: usize = 0x0000_0000; // 4 MiB split-ELF load area
const FW_BUF_MAX: usize = 0x0040_0000;
const OFF_FPC_REQ: usize = 0x0040_0000; // 64 B
const OFF_FPC_RSP: usize = 0x0040_0040; // 64 B
const OFF_FPC_PAY: usize = 0x0041_0000; // 1 MiB (4 KiB-aligned payload buffer)
// What an earlier life of this process set up in the secure world, which keeps it until power-off.
// The loader zeroes this memory at every start of the phone; a rebuild of user space does not.
const OFF_MARK: usize = 0x0051_0000;
const MARK_LIFE: usize = OFF_MARK; // LIFE once any life has been here
const MARK_BRIDGE: usize = OFF_MARK + 4; // 1: the SHMBridge exists, its handle at +8
const MARK_HANDLE: usize = OFF_MARK + 8;
const MARK_LISTENERS: usize = OFF_MARK + 16; // lis_mask
const MARK_CONFIGURED: usize = OFF_MARK + 20; // 1: keymaster64 took its configuration
const LIFE: u32 = 0x314c_5356; // "VSL1"
const FPC_PAY_MAX: usize = 0x0010_0000;
const OFF_KM_REQ: usize = 0x0052_0000; // 4 KiB
const OFF_KM_RSP: usize = 0x0052_1000; // 4 KiB
const OFF_GK_REQ: usize = 0x0052_2000; // 4 KiB
const OFF_GK_RSP: usize = 0x0052_3000; // 4 KiB
// The key service's messages: one buffer as stock sends it, the request and then the reply
// (the sizes of loader/key_probe.c).
const OFF_KEY_REQ: usize = 0x0052_4000;
const KEY_REQ_LEN: usize = 0x4000;
const OFF_KEY_RSP: usize = OFF_KEY_REQ + KEY_REQ_LEN;
const KEY_RSP_LEN: usize = 0x6000;
const OFF_NAME: usize = 0x0053_0000; // 4 KiB
const OFF_EXT_ARGS: usize = 0x0053_1000; // 4 KiB
const OFF_SGLIST: usize = 0x0053_2000; // 4 KiB
const OFF_LIS_RPMB: usize = 0x0054_0000; // 20 KiB (listener 0x2000 zero-UFS stub)
const LIS_RPMB_LEN: usize = 0x0000_5000;
const OFF_LIS_TIME: usize = 0x0055_0000; // 20 KiB (listener 0x000B Time)
const LIS_TIME_LEN: usize = 0x0000_5000;
const OFF_LIS_GPFS: usize = 0x0058_0000; // 512 KiB (listener 0x7000 GPFS/SFS)
const LIS_GPFS_LEN: usize = 0x0008_0000;
const OFF_GPFS_VFS: usize = 0x0060_0000; // 8 x ~64 KiB in-RAM GPFS VFS (~528 KiB)
// OFF_FW_BUF (0x0000_0000..0x0040_0000, 4 MiB) is used once during init()
// to load fpctzapp.fpta into TrustZone, then reused as the 4 MiB encrypted
// template DB staging buffer (5 fingers = ~2.55–3.5 MiB with adaptive updates).
const OFF_DB_SCRATCH: usize = OFF_FW_BUF;
pub const DB_MAX_BYTES: usize = FW_BUF_MAX; // 4 MiB (4,194,304 B) max encrypted DB blob

// Badged seL4_CapSMC slots minted by fogona_supervisor.h (1 cap per function ID).
const CAP_SMC_INTR: u32 = 16; // 0x00000001 QCOM_SCM_INTERRUPTED
const CAP_SMC_SHM_EN: u32 = 17; // 0x42000c1c
const CAP_SMC_SHM_CR: u32 = 18; // 0x42000c1e
const CAP_SMC_SHM_DEL: u32 = 19; // 0x42000c1d
const CAP_SMC_WQ_RES: u32 = 20; // 0x42002402
const CAP_SMC_WQ_ACK: u32 = 21; // 0x42002403
const CAP_SMC_APP_START: u32 = 22; // 0x72000101
const CAP_SMC_APP_STOP: u32 = 23; // 0x72000102
const CAP_SMC_APP_LOOK: u32 = 24; // 0x72000103
const CAP_SMC_APP_SEND: u32 = 25; // 0x70000001
const CAP_SMC_APP_WL: u32 = 26; // 0x70000006
const CAP_SMC_LST_RSP: u32 = 27; // 0x72000203
const CAP_SMC_LST_REG: u32 = 6; // 0x72000201 (legacy synchronous 0xEE02; NEVER 0x72000206)
const CAP_SMC_LST_DEREG: u32 = 8; // 0x72000202

const SMC_INTR: u64 = 0x0000_0001;
const SMC_SHM_EN: u64 = 0x4200_0c1c;
const SMC_SHM_CR: u64 = 0x4200_0c1e;
const SMC_SHM_DEL: u64 = 0x4200_0c1d;
const SMC_WQ_RES: u64 = 0x4200_2402;
const SMC_WQ_ACK: u64 = 0x4200_2403;
const SMC_APP_START: u64 = 0x7200_0101;
const SMC_APP_STOP: u64 = 0x7200_0102;
const SMC_APP_LOOK: u64 = 0x7200_0103;
const SMC_APP_SEND: u64 = 0x7000_0001;
const SMC_APP_WL: u64 = 0x7000_0006;
const SMC_LST_RSP: u64 = 0x7200_0203;
const SMC_LST_REG: u64 = 0x7200_0201;
const SMC_LST_DEREG: u64 = 0x7200_0202;

const LID_TIME: u32 = 0x000b;
const LID_RPMB: u32 = 0x2000;
const LID_GPFS: u32 = 0x7000;

const GPFS_SLOTS: usize = 8;
const GPFS_MAX_FILE: usize = 65536;
const GPFS_SLOT_STRIDE: usize = 16 + 256 + GPFS_MAX_FILE; // 65808 B (8-byte aligned)

// FPC1520 verified command groups & IDs (#37).
const GRP_AUTH: u32 = 0x03;
const GRP_DB: u32 = 0x04;
const GRP_SENSOR: u32 = 0x0a;
const GRP_BIO: u32 = 0x0b;

const FPC_PAY_DEFAULT: usize = 0x1000;

#[inline(always)]
fn fence() {
    unsafe { asm!("dsb sy", options(nostack, preserves_flags)) };
}

#[inline(always)]
fn r32(va: usize) -> u32 {
    let v = unsafe { read_volatile(va as *const u32) };
    fence();
    v
}

#[inline(always)]
fn w32(va: usize, v: u32) {
    fence();
    unsafe { write_volatile(va as *mut u32, v) };
    fence();
}

#[inline(always)]
fn shm_va(off: usize) -> usize {
    VA_SHM + off
}

#[inline(always)]
fn shm_pa(off: usize) -> u64 {
    PA_SHM_BASE + off as u64
}

fn shm_zero(off: usize, len: usize) {
    let base = shm_va(off);
    let mut i = 0;
    if (base & 7) == 0 {
        while i + 8 <= len {
            unsafe { write_volatile((base + i) as *mut u64, 0) };
            i += 8;
        }
    }
    while i < len {
        unsafe { write_volatile((base + i) as *mut u8, 0) };
        i += 1;
    }
    fence();
}

fn shm_copy(dst_off: usize, src_off: usize, len: usize) {
    fence();
    let d = shm_va(dst_off);
    let s = shm_va(src_off);
    for i in 0..len {
        let b = unsafe { read_volatile((s + i) as *const u8) };
        unsafe { write_volatile((d + i) as *mut u8, b) };
    }
    fence();
}

fn shm_write(off: usize, src: &[u8]) {
    let base = shm_va(off);
    let len = src.len();
    for i in 0..len {
        unsafe { write_volatile((base + i) as *mut u8, src[i]) };
    }
    fence();
}

fn shm_read(off: usize, dst: &mut [u8]) {
    fence();
    let base = shm_va(off);
    for (i, b) in dst.iter_mut().enumerate() {
        *b = unsafe { read_volatile((base + i) as *const u8) };
    }
}

fn shm_r32(off: usize) -> u32 {
    r32(shm_va(off))
}

fn shm_w32(off: usize, v: u32) {
    w32(shm_va(off), v)
}

fn shm_r64(off: usize) -> u64 {
    let lo = shm_r32(off) as u64;
    let hi = shm_r32(off + 4) as u64;
    lo | (hi << 32)
}

fn shm_w64(off: usize, v: u64) {
    shm_w32(off, v as u32);
    shm_w32(off + 4, (v >> 32) as u32);
}

pub fn delay_us(us: u64) {
    let mut hz: u64;
    let mut start: u64;
    unsafe {
        asm!("mrs {}, cntfrq_el0", out(reg) hz, options(nostack, preserves_flags));
        asm!("mrs {}, cntvct_el0", out(reg) start, options(nostack, preserves_flags));
    }
    if hz == 0 {
        hz = 19_200_000;
    }
    let ticks = ((hz * us) / 1_000_000).max(1);
    loop {
        let mut now: u64;
        unsafe { asm!("mrs {}, cntvct_el0", out(reg) now, options(nostack, preserves_flags)) };
        if now.wrapping_sub(start) >= ticks {
            break;
        }
    }
}

pub fn now_ms() -> u32 {
    let mut hz: u64;
    let mut cnt: u64;
    unsafe {
        asm!("mrs {}, cntfrq_el0", out(reg) hz, options(nostack, preserves_flags));
        asm!("mrs {}, cntvct_el0", out(reg) cnt, options(nostack, preserves_flags));
    }
    if hz == 0 {
        hz = 19_200_000;
    }
    ((cnt * 1000) / hz) as u32
}

#[derive(Clone, Copy, Default)]
struct QseeRes {
    smc_ret: u64,
    result: u64,
    resp_type: u64,
    data: u64,
}

fn smc_cap_for(id: u64) -> Option<u32> {
    match id {
        SMC_INTR => Some(CAP_SMC_INTR),
        SMC_SHM_EN => Some(CAP_SMC_SHM_EN),
        SMC_SHM_CR => Some(CAP_SMC_SHM_CR),
        SMC_SHM_DEL => Some(CAP_SMC_SHM_DEL),
        SMC_WQ_RES => Some(CAP_SMC_WQ_RES),
        SMC_WQ_ACK => Some(CAP_SMC_WQ_ACK),
        SMC_APP_START => Some(CAP_SMC_APP_START),
        SMC_APP_STOP => Some(CAP_SMC_APP_STOP),
        SMC_APP_LOOK => Some(CAP_SMC_APP_LOOK),
        SMC_APP_SEND => Some(CAP_SMC_APP_SEND),
        SMC_APP_WL => Some(CAP_SMC_APP_WL),
        SMC_LST_RSP => Some(CAP_SMC_LST_RSP),
        SMC_LST_REG => Some(CAP_SMC_LST_REG),
        SMC_LST_DEREG => Some(CAP_SMC_LST_DEREG),
        _ => None,
    }
}

fn qsee_smc_raw(x0: u64, x1: u64, x2: u64, x3: u64, x4: u64, x5: u64) -> (i32, QseeRes) {
    let orig = [x0, x1, x2, x3, x4, x5];
    let mut out = QseeRes::default();

    for _busy in 0..20 {
        let mut cur = orig;
        let mut r = [0u64; 8];
        for _wq in 0..50 {
            let mut a0 = cur[0];
            let mut x6 = 0u64;
            for _intr in 0..200 {
                let Some(cap) = smc_cap_for(a0) else {
                    out.smc_ret = u64::MAX;
                    return (-2, out);
                };
                r = [a0, cur[1], cur[2], cur[3], cur[4], cur[5], x6, 0];
                let serr = unsafe { fogona_fp_smc(cap, r.as_mut_ptr()) };
                if serr != 0 {
                    out.smc_ret = serr as u64;
                    return (-3, out);
                }
                if (r[0] as i64) == 1 {
                    a0 = SMC_INTR;
                    x6 = r[6];
                    continue;
                }
                break;
            }
            if (r[0] as i64) == 2 {
                // QCOM_SCM_WAITQ_SLEEP
                delay_us(2000);
                cur = [SMC_WQ_RES, 1, r[2], 0, 0, 0];
                continue;
            }
            if (r[0] as i64) == 3 {
                // QCOM_SCM_WAITQ_WAKE -> ACK
                cur = [SMC_WQ_ACK, 1, r[2], 0, 0, 0];
                continue;
            }
            break;
        }
        out = QseeRes {
            smc_ret: r[0],
            result: r[1],
            resp_type: r[2],
            data: r[3],
        };
        if (r[0] as i64) == -12 || (r[0] == 0 && (r[1] as i32) == -315) {
            unsafe { delay_ms(30) };
            continue;
        }
        return (if r[0] == 0 { 0 } else { -1 }, out);
    }
    (-1, out)
}

// ---- In-RAM QSEE 5.10 Listeners (0x2000 RPMB zero-UFS stub, 0x7000 GPFS, 0x000B Time) ----

fn gpfs_slot_off(idx: usize) -> usize {
    OFF_GPFS_VFS + idx * GPFS_SLOT_STRIDE
}

fn gpfs_vfs_reset() {
    for i in 0..GPFS_SLOTS {
        let base = gpfs_slot_off(i);
        shm_w32(base, 0);      // used
        shm_w32(base + 4, 0);  // is_persist
        shm_w32(base + 8, 0);  // len
        shm_w32(base + 16, 0); // path[0..4]
    }
}

fn read_cpath(off: usize, dst: &mut [u8; 256]) -> usize {
    let mut n = 0usize;
    while n < 255 {
        let b = unsafe { read_volatile((shm_va(off) + n) as *const u8) };
        dst[n] = b;
        if b == 0 {
            return n;
        }
        n += 1;
    }
    dst[255] = 0;
    255
}

fn gpfs_find(is_persist: u32, path: &[u8; 256], plen: usize) -> Option<usize> {
    for i in 0..GPFS_SLOTS {
        let base = gpfs_slot_off(i);
        if shm_r32(base) == 0 || shm_r32(base + 4) != is_persist {
            continue;
        }
        let mut eq = true;
        for j in 0..=plen {
            let b = unsafe { read_volatile((shm_va(base + 16) + j) as *const u8) };
            if b != path[j] {
                eq = false;
                break;
            }
        }
        if eq {
            return Some(i);
        }
    }
    None
}

fn lis_handle_rpmb() -> u32 {
    // Copy ALL request fields out BEFORE overwriting the shared listener buffer (#51/#53).
    // FINGERPRINT never maps UFSHCI: all W-LUN 0xC4 transfers go via isolated STORAGE IPC
    // where LUN=0xC4, protocol=0xEC, and per-frame req_type allowlist (blocking KEY_PROG 0x0001)
    // are strictly enforced.
    let cmd = shm_r32(OFF_LIS_RPMB);
    let num_sectors = shm_r32(OFF_LIS_RPMB + 4) as usize;
    let req_len = shm_r32(OFF_LIS_RPMB + 8) as usize;
    let req_off = shm_r32(OFF_LIS_RPMB + 12) as usize;
    let version = shm_r32(OFF_LIS_RPMB + 16);
    let rel_wr_count = shm_r32(OFF_LIS_RPMB + 20) as usize;

    let win = unsafe { core::slice::from_raw_parts_mut(STORAGE_WIN, 65536) };
    let (rsp_half, req_half) = win.split_at_mut(32768);

    if cmd == 0x101 {
        let ver = num_sectors as u32; // +0x04 is version in tz_sd_device_init_req_t
        let r = Message::new(FP_RPMB_OP, 0, 1).call(STORAGE_SLOT);
        atomic_fence(Ordering::Acquire);
        shm_zero(OFF_LIS_RPMB, 64);
        shm_w32(OFF_LIS_RPMB, 0x101);
        shm_w32(OFF_LIS_RPMB + 4, if ver >= 2 { 2 } else { 1 });
        if r.op == OK {
            let nsec = u32::from_le_bytes(rsp_half[0..4].try_into().unwrap());
            let rwc = u32::from_le_bytes(rsp_half[4..8].try_into().unwrap());
            let dtype = u32::from_le_bytes(rsp_half[8..12].try_into().unwrap());
            shm_w32(OFF_LIS_RPMB + 8, 0);
            shm_w32(OFF_LIS_RPMB + 12, nsec);
            shm_w32(OFF_LIS_RPMB + 16, rwc);
            shm_w32(OFF_LIS_RPMB + 20, dtype);
        } else {
            shm_w32(OFF_LIS_RPMB + 8, (-1i32) as u32);
        }
        return 0;
    }

    if cmd == 0x102 {
        let ok_bounds = num_sectors >= 1
            && num_sectors <= 32
            && req_len >= 512
            && req_len <= req_half.len()
            && req_len % 512 == 0
            && req_off.checked_add(req_len).map_or(false, |e| e <= LIS_RPMB_LEN)
            && 20usize.saturating_add(num_sectors * 512) <= LIS_RPMB_LEN;
        if ok_bounds {
            shm_read(OFF_LIS_RPMB + req_off, &mut req_half[..req_len]);
            atomic_fence(Ordering::Release);
            let arg = ((num_sectors as u32) << 16) | (req_len as u32);
            let r = Message::new(FP_RPMB_OP, 0, 2).with_arg(arg).call(STORAGE_SLOT);
            atomic_fence(Ordering::Acquire);
            let want = (num_sectors * 512) as u32;
            if r.op == OK && r.value == want {
                shm_write(OFF_LIS_RPMB + 20, &rsp_half[..want as usize]);
                shm_w32(OFF_LIS_RPMB, 0x102);
                shm_w32(OFF_LIS_RPMB + 4, 0);
                shm_w32(OFF_LIS_RPMB + 8, want);
                shm_w32(OFF_LIS_RPMB + 12, 20);
                shm_w32(OFF_LIS_RPMB + 16, version);
                return 0;
            }
        }
        shm_zero(OFF_LIS_RPMB, 64);
        shm_w32(OFF_LIS_RPMB, 0x102);
        shm_w32(OFF_LIS_RPMB + 4, (-1i32) as u32);
        shm_w32(OFF_LIS_RPMB + 8, 0);
        shm_w32(OFF_LIS_RPMB + 12, 20);
        shm_w32(OFF_LIS_RPMB + 16, version);
        return 0;
    }

    if cmd == 0x103 {
        let ok_bounds = num_sectors >= 1
            && num_sectors <= 32
            && rel_wr_count >= 1
            && rel_wr_count <= 32
            && req_len == num_sectors * 512
            && req_len <= req_half.len()
            && req_off.checked_add(req_len).map_or(false, |e| e <= LIS_RPMB_LEN);
        if ok_bounds {
            shm_read(OFF_LIS_RPMB + req_off, &mut req_half[..req_len]);
            atomic_fence(Ordering::Release);
            let arg = ((num_sectors as u32) << 16) | (rel_wr_count as u32);
            let r = Message::new(FP_RPMB_OP, 0, 3).with_arg(arg).call(STORAGE_SLOT);
            atomic_fence(Ordering::Acquire);
            if r.op == OK && r.value == 512 {
                shm_write(OFF_LIS_RPMB + 20, &rsp_half[..512]);
                shm_w32(OFF_LIS_RPMB, 0x103);
                shm_w32(OFF_LIS_RPMB + 4, 0);
                shm_w32(OFF_LIS_RPMB + 8, 512);
                shm_w32(OFF_LIS_RPMB + 12, 20);
                shm_w32(OFF_LIS_RPMB + 16, version);
                return 0;
            }
        }
        shm_zero(OFF_LIS_RPMB, 64);
        shm_w32(OFF_LIS_RPMB, 0x103);
        shm_w32(OFF_LIS_RPMB + 4, (-1i32) as u32);
        shm_w32(OFF_LIS_RPMB + 8, 0);
        shm_w32(OFF_LIS_RPMB + 12, 20);
        shm_w32(OFF_LIS_RPMB + 16, version);
        return 0;
    }

    shm_zero(OFF_LIS_RPMB, 64);
    shm_w32(OFF_LIS_RPMB, cmd);
    shm_w32(OFF_LIS_RPMB + 4, (-1i32) as u32);
    if cmd == 0x104 {
        shm_w32(OFF_LIS_RPMB + 12, 16);
    }
    0
}

fn lis_handle_gpfs() -> u32 {
    let cmd = shm_r32(OFF_LIS_GPFS);
    if cmd == 12 {
        shm_w32(OFF_LIS_GPFS, 12);
        shm_w32(OFF_LIS_GPFS + 4, 2); // version = 2
        shm_w32(OFF_LIS_GPFS + 8, 0); // err = 0
        return 0;
    }
    let is_persist = if (8..=11).contains(&cmd) { 1u32 } else { 0u32 };
    match cmd {
        4 | 8 => {
            let mut path = [0u8; 256];
            let plen = read_cpath(OFF_LIS_GPFS + 4, &mut path);
            let off = shm_r32(OFF_LIS_GPFS + 0x104) as i32;
            let count = shm_r32(OFF_LIS_GPFS + 0x108) as usize;
            let Some(idx) = gpfs_find(is_persist, &path, plen) else {
                shm_w32(OFF_LIS_GPFS, cmd);
                shm_w32(OFF_LIS_GPFS + 4, 2); // positive ENOENT
                shm_w32(OFF_LIS_GPFS + 8, 0);
                return 0;
            };
            if off < 0 {
                shm_w32(OFF_LIS_GPFS, cmd);
                shm_w32(OFF_LIS_GPFS + 4, 22); // EINVAL
                shm_w32(OFF_LIS_GPFS + 8, 0);
                return 0;
            }
            let base = gpfs_slot_off(idx);
            let uoff = off as usize;
            let flen = shm_r32(base + 8) as usize;
            let n = if uoff < flen {
                (flen - uoff).min(count).min(500 * 1024)
            } else {
                0
            };
            if n > 0 {
                shm_copy(OFF_LIS_GPFS + 12, base + 16 + 256 + uoff, n);
            }
            shm_w32(OFF_LIS_GPFS, cmd);
            shm_w32(OFF_LIS_GPFS + 4, 0);
            shm_w32(OFF_LIS_GPFS + 8, n as u32);
        }
        5 | 9 => {
            let mut path = [0u8; 256];
            let plen = read_cpath(OFF_LIS_GPFS + 4, &mut path);
            let off = shm_r32(OFF_LIS_GPFS + 0x104) as i32;
            let count = shm_r32(OFF_LIS_GPFS + 0x108) as usize;
            if off < 0
                || (off as usize).saturating_add(count) > GPFS_MAX_FILE
                || count > LIS_GPFS_LEN - 0x110
            {
                shm_w32(OFF_LIS_GPFS, cmd);
                shm_w32(OFF_LIS_GPFS + 4, 28); // ENOSPC
                shm_w32(OFF_LIS_GPFS + 8, 0);
                return 0;
            }
            let idx = match gpfs_find(is_persist, &path, plen) {
                Some(i) => i,
                None => {
                    let mut free = None;
                    for i in 0..GPFS_SLOTS {
                        if shm_r32(gpfs_slot_off(i)) == 0 {
                            free = Some(i);
                            break;
                        }
                    }
                    let Some(i) = free else {
                        shm_w32(OFF_LIS_GPFS, cmd);
                        shm_w32(OFF_LIS_GPFS + 4, 28);
                        shm_w32(OFF_LIS_GPFS + 8, 0);
                        return 0;
                    };
                    let base = gpfs_slot_off(i);
                    shm_w32(base, 1);
                    shm_w32(base + 4, is_persist);
                    shm_w32(base + 8, 0);
                    shm_write(base + 16, &path[..=plen]);
                    i
                }
            };
            let base = gpfs_slot_off(idx);
            let uoff = off as usize;
            let cur_len = shm_r32(base + 8) as usize;
            if uoff > cur_len {
                shm_zero(base + 16 + 256 + cur_len, uoff - cur_len);
            }
            if count > 0 {
                shm_copy(base + 16 + 256 + uoff, OFF_LIS_GPFS + 0x110, count);
            }
            if uoff + count > cur_len {
                shm_w32(base + 8, (uoff + count) as u32);
            }
            shm_w32(OFF_LIS_GPFS, cmd);
            shm_w32(OFF_LIS_GPFS + 4, 0);
            shm_w32(OFF_LIS_GPFS + 8, count as u32);
        }
        6 | 10 => {
            let mut path = [0u8; 256];
            let plen = read_cpath(OFF_LIS_GPFS + 4, &mut path);
            let err = if let Some(idx) = gpfs_find(is_persist, &path, plen) {
                shm_w32(gpfs_slot_off(idx), 0);
                0
            } else {
                2 // ENOENT
            };
            shm_w32(OFF_LIS_GPFS, cmd);
            shm_w32(OFF_LIS_GPFS + 4, err);
        }
        7 | 11 => {
            let mut from = [0u8; 256];
            let mut to = [0u8; 256];
            let flen = read_cpath(OFF_LIS_GPFS + 4, &mut from);
            let tlen = read_cpath(OFF_LIS_GPFS + 0x104, &mut to);
            let err = if let Some(src_idx) = gpfs_find(is_persist, &from, flen) {
                if let Some(dst_idx) = gpfs_find(is_persist, &to, tlen) {
                    if dst_idx != src_idx {
                        shm_w32(gpfs_slot_off(dst_idx), 0);
                    }
                }
                shm_write(gpfs_slot_off(src_idx) + 16, &to[..=tlen]);
                0
            } else {
                2 // ENOENT
            };
            shm_w32(OFF_LIS_GPFS, cmd);
            shm_w32(OFF_LIS_GPFS + 4, err);
        }
        _ => {
            shm_w32(OFF_LIS_GPFS, cmd);
            shm_w32(OFF_LIS_GPFS + 4, 22); // EINVAL
        }
    }
    0
}

fn lis_handle_time() -> u32 {
    let cmd = shm_r32(OFF_LIS_TIME);
    if cmd == 0x302 {
        shm_w32(OFF_LIS_TIME, 0x302);
        shm_w32(OFF_LIS_TIME + 4, 1_764_600_000);
        shm_w32(OFF_LIS_TIME + 8, 0);
        shm_w32(OFF_LIS_TIME + 12, 0);
    } else if cmd == 0x304 {
        let ms = now_ms() as u64;
        shm_w32(OFF_LIS_TIME, 0x304);
        shm_w32(OFF_LIS_TIME + 4, ms as u32);
        shm_w32(OFF_LIS_TIME + 8, (ms >> 32) as u32);
    } else {
        shm_w32(OFF_LIS_TIME, cmd);
        shm_w32(OFF_LIS_TIME + 4, 0);
    }
    0
}

fn qsee_handle_incomplete(res: &mut QseeRes, lis_mask: u32) {
    for _ in 0..64 {
        if res.smc_ret != 0 || res.result != 1 || res.resp_type != 0xee02 {
            break;
        }
        let lid = res.data as u32;
        fence();
        let status = match lid {
            LID_RPMB if (lis_mask & 1) != 0 => lis_handle_rpmb(),
            LID_GPFS if (lis_mask & 2) != 0 => lis_handle_gpfs(),
            LID_TIME if (lis_mask & 4) != 0 => lis_handle_time(),
            _ => 0xffff_ffffu32,
        };
        fence();
        let (rc, next) = qsee_smc_raw(SMC_LST_RSP, 0x02, lid as u64, status as u64, 0, 0);
        *res = next;
        if rc != 0 {
            break;
        }
    }
}

// ---- Minimal CBOR decoder for keymaster64 Gatekeeper responses ----

fn cbor_read_head(buf: &[u8], pos: &mut usize) -> Option<(u8, u64)> {
    if *pos >= buf.len() {
        return None;
    }
    let b = buf[*pos];
    *pos += 1;
    let maj = b >> 5;
    let ai = b & 0x1f;
    let v = if ai < 24 {
        ai as u64
    } else if ai == 24 {
        if *pos + 1 > buf.len() { return None; }
        let x = buf[*pos] as u64;
        *pos += 1;
        x
    } else if ai == 25 {
        if *pos + 2 > buf.len() { return None; }
        let x = u16::from_be_bytes([buf[*pos], buf[*pos + 1]]) as u64;
        *pos += 2;
        x
    } else if ai == 26 {
        if *pos + 4 > buf.len() { return None; }
        let x = u32::from_be_bytes([buf[*pos], buf[*pos + 1], buf[*pos + 2], buf[*pos + 3]]) as u64;
        *pos += 4;
        x
    } else if ai == 27 {
        if *pos + 8 > buf.len() { return None; }
        let x = u64::from_be_bytes([
            buf[*pos], buf[*pos + 1], buf[*pos + 2], buf[*pos + 3],
            buf[*pos + 4], buf[*pos + 5], buf[*pos + 6], buf[*pos + 7],
        ]);
        *pos += 8;
        x
    } else {
        return None;
    };
    Some((maj, v))
}

fn cbor_skip(buf: &[u8], pos: &mut usize, depth: u32) -> bool {
    if depth > 4 {
        return false;
    }
    let Some((maj, v)) = cbor_read_head(buf, pos) else {
        return false;
    };
    match maj {
        0 | 1 | 7 => true,
        2 | 3 => {
            if v > (buf.len() - *pos) as u64 { return false; }
            *pos += v as usize;
            true
        }
        4 => {
            if v > 64 { return false; }
            for _ in 0..v {
                if !cbor_skip(buf, pos, depth + 1) { return false; }
            }
            true
        }
        5 => {
            if v > 64 { return false; }
            for _ in 0..(v * 2) {
                if !cbor_skip(buf, pos, depth + 1) { return false; }
            }
            true
        }
        6 => cbor_skip(buf, pos, depth + 1),
        _ => false,
    }
}

pub struct Board {
    shm_handle: u64,
    have_shm: bool,
    lis_mask: u32,
    gk_handle: [u8; 128],
    gk_handle_len: usize,
    pub app_id: u32,
    pub km_app_id: u32,
    pub hwid: u32,
    pub km_key_set: bool,
    pub hat_ready: bool,
    pub last_err: u32,
    use_wl: bool,
}

impl Board {
    pub const fn new() -> Self {
        Self {
            shm_handle: 0,
            have_shm: false,
            lis_mask: 0,
            gk_handle: [0; 128],
            gk_handle_len: 0,
            app_id: 0,
            km_app_id: 0,
            hwid: 0,
            km_key_set: false,
            hat_ready: false,
            last_err: 0,
            use_wl: false,
        }
    }

    pub fn gpio83(&self) -> u32 {
        r32(VA_GPIO_IRQ + 4) & 1
    }

    pub fn power_reset(&self) {
        // GPIO 83: input, func 0, 2mA, no pull (no EGPIO on GPIO 83).
        w32(VA_GPIO_IRQ, 0x000);

        // GPIO 104 (RST): bit 12 EGPIO_ENABLE | OE | 8mA, held low before power-up.
        w32(VA_GPIO_RST + 4, 0);
        w32(VA_GPIO_RST, 0x12c0);
        w32(VA_GPIO_RST + 4, 0);

        // GPIO 108 (LDO_EN): bit 12 EGPIO_ENABLE | OE | 2mA, high + 12 ms settle.
        w32(VA_GPIO_LDO + 4, 2);
        w32(VA_GPIO_LDO, 0x1200);
        w32(VA_GPIO_LDO + 4, 2);
        unsafe { delay_ms(12) };

        // Stock fpc1020_mmi.ko hw_reset_set: RST=1 (200 us) -> RST=0 (5 ms) -> RST=1 (5 ms).
        w32(VA_GPIO_RST + 4, 2);
        delay_us(200);
        w32(VA_GPIO_RST + 4, 0);
        unsafe { delay_ms(5) };
        w32(VA_GPIO_RST + 4, 2);
        unsafe { delay_ms(5) };
    }

    pub fn power_down(&self) {
        w32(VA_GPIO_RST, 0x12c0);
        w32(VA_GPIO_RST + 4, 0);
        unsafe { delay_ms(1) };
        w32(VA_GPIO_LDO, 0x1200);
        w32(VA_GPIO_LDO + 4, 0);
    }

    fn app_lookup(&self, name: &[u8]) -> u32 {
        let n = name.len().min(63);
        shm_zero(OFF_NAME, 64);
        shm_write(OFF_NAME, &name[..n]);
        let (_, res) = qsee_smc_raw(SMC_APP_LOOK, 0x22, shm_pa(OFF_NAME), n as u64, 0, 0);
        if res.smc_ret == 0 && res.result == 0 && res.resp_type == 0xee01 {
            res.data as u32
        } else {
            0
        }
    }

    fn app_start_from_ro(&mut self) -> u32 {
        // Read FPTA header from RO staging area at VA_TA_RO (PA 0xf200_0000).
        let magic = r32(VA_TA_RO);
        if magic != 0x4154_5046 {
            // "FPTA"
            self.last_err = 0xbad0_0001;
            return 0;
        }
        let mdt_len = r32(VA_TA_RO + 4) as usize;
        let total_len = r32(VA_TA_RO + 8) as usize;
        if mdt_len == 0 || total_len < mdt_len || total_len > FW_BUF_MAX {
            self.last_err = 0xbad0_0002;
            return 0;
        }
        // Copy split-ELF [mdt][b00..b07] into uncached SHMBridge FW_BUF.
        let src = (VA_TA_RO + 16) as *const u8;
        let dst = shm_va(OFF_FW_BUF) as *mut u8;
        let mut i = 0;
        while i + 8 <= total_len {
            unsafe {
                let w = read_volatile(src.add(i) as *const u64);
                write_volatile(dst.add(i) as *mut u64, w);
            }
            i += 8;
        }
        while i < total_len {
            unsafe { write_volatile(dst.add(i), read_volatile(src.add(i))) };
            i += 1;
        }
        fence();

        let (_, mut res) = qsee_smc_raw(
            SMC_APP_START,
            0x03,
            mdt_len as u64,
            total_len as u64,
            shm_pa(OFF_FW_BUF),
            0,
        );
        qsee_handle_incomplete(&mut res, self.lis_mask);
        if res.smc_ret == 0 && res.result == 0 && res.resp_type == 0xee01 {
            res.data as u32
        } else {
            self.last_err = if res.result != 0 { res.result as u32 } else { res.smc_ret as u32 };
            0
        }
    }

    fn app_send_buf(
        &self,
        app_id: u32,
        req_off: usize,
        req_len: usize,
        rsp_off: usize,
        rsp_len: usize,
        use_wl: bool,
        sg_flags: u32,
        sg_size: u32,
    ) -> QseeRes {
        shm_zero(OFF_EXT_ARGS, 64);
        shm_w64(OFF_EXT_ARGS, shm_pa(rsp_off));
        shm_w64(OFF_EXT_ARGS + 8, rsp_len as u64);
        if use_wl {
            shm_zero(OFF_SGLIST, 64);
            shm_w32(OFF_SGLIST, sg_flags);
            shm_w32(OFF_SGLIST + 4, sg_size);
            shm_w64(OFF_EXT_ARGS + 16, shm_pa(OFF_SGLIST));
            shm_w64(OFF_EXT_ARGS + 24, 32);
        }
        fence();
        let (smc_id, arginfo) = if use_wl {
            (SMC_APP_WL, 0x8887u64)
        } else {
            (SMC_APP_SEND, 0x0885u64)
        };
        let (_, mut res) = qsee_smc_raw(
            smc_id,
            arginfo,
            app_id as u64,
            shm_pa(req_off),
            req_len as u64,
            shm_pa(OFF_EXT_ARGS),
        );
        qsee_handle_incomplete(&mut res, self.lis_mask);
        res
    }

    /// Execute one FPC1520 command with caller-populated payload in `OFF_FPC_PAY..+pay_len`.
    /// Returns raw i32 `fpc_rsp.status` (`0` = ok, `>0` = FPC_STATUS_*, `<0` = error).
    fn fpc_call(&mut self, group: u32, cmd: u32, pay_len: usize) -> i32 {
        let plen = pay_len.clamp(FPC_PAY_DEFAULT, FPC_PAY_MAX);
        shm_w32(OFF_FPC_PAY, group);
        shm_w32(OFF_FPC_PAY + 4, cmd);

        shm_zero(OFF_FPC_REQ, 128);
        shm_w32(OFF_FPC_REQ, plen as u32);
        shm_w64(OFF_FPC_REQ + 4, shm_pa(OFF_FPC_PAY));
        fence();

        let sg_flags = (1u32 << 31) | 4u32;
        let mut res = self.app_send_buf(
            self.app_id,
            OFF_FPC_REQ,
            64,
            OFF_FPC_RSP,
            64,
            self.use_wl,
            sg_flags,
            plen as u32,
        );
        if !self.use_wl && (res.smc_ret != 0 || res.result != 0) {
            shm_zero(OFF_FPC_RSP, 64);
            res = self.app_send_buf(
                self.app_id,
                OFF_FPC_REQ,
                64,
                OFF_FPC_RSP,
                64,
                true,
                sg_flags,
                plen as u32,
            );
            if res.smc_ret == 0 && res.result == 0 {
                self.use_wl = true;
            }
        }
        if res.smc_ret != 0 || res.result != 0 {
            self.last_err = if res.result != 0 { res.result as u32 } else { res.smc_ret as u32 };
            return -1000;
        }
        let st = shm_r32(OFF_FPC_RSP) as i32;
        if st < 0 {
            self.last_err = st as u32;
        }
        st
    }

    fn fpc_simple(&mut self, group: u32, cmd: u32) -> i32 {
        shm_zero(OFF_FPC_PAY, 256);
        self.fpc_call(group, cmd, FPC_PAY_DEFAULT)
    }

    fn register_one_listener(&mut self, lid: u32, off: usize, len: usize, bit: u32) {
        if (self.lis_mask & bit) != 0 {
            return; // registered by an earlier life, on this same memory
        }
        shm_zero(off, len);
        // MUST use legacy 0x72000201 (is_smcinvoke=0) for synchronous 0xEE02 dispatch (#44).
        let (_, res) = qsee_smc_raw(SMC_LST_REG, 0x83, lid as u64, shm_pa(off), len as u64, 0);
        if res.smc_ret == 0 && res.result == 0 {
            self.lis_mask |= bit;
            shm_w32(MARK_LISTENERS, self.lis_mask);
        }
    }

    fn register_listeners(&mut self) {
        self.lis_mask = shm_r32(MARK_LISTENERS);
        if self.lis_mask == 0 {
            gpfs_vfs_reset();
        }
        self.register_one_listener(LID_RPMB, OFF_LIS_RPMB, LIS_RPMB_LEN, 1);
        self.register_one_listener(LID_GPFS, OFF_LIS_GPFS, LIS_GPFS_LEN, 2);
        self.register_one_listener(LID_TIME, OFF_LIS_TIME, LIS_TIME_LEN, 4);
    }

    /// Install keymaster64 encapsulated auth token key into fpctzapp (0x205 -> 0x3/0x05).
    fn install_km_shared_key(&mut self) -> bool {
        if self.km_app_id == 0 {
            return false;
        }
        shm_zero(OFF_KM_REQ, 64);
        shm_zero(OFF_KM_RSP, 0x3c0);
        shm_w32(OFF_KM_REQ, 0x205); // KM_GET_AUTH_TOKEN_KEY
        shm_w32(OFF_KM_REQ + 4, 0x02);
        let res = self.app_send_buf(self.km_app_id, OFF_KM_REQ, 64, OFF_KM_RSP, 0x3c0, false, 0, 0);
        let st = shm_r32(OFF_KM_RSP) as i32;
        let off = shm_r32(OFF_KM_RSP + 4) as usize;
        let len = shm_r32(OFF_KM_RSP + 8) as usize;
        if res.smc_ret != 0 || res.result != 0 || st != 0 || len == 0 || len > 0x380 || off + len > 0x3c0 {
            return false;
        }
        shm_zero(OFF_FPC_PAY, 0x400);
        shm_w32(OFF_FPC_PAY + 8, len as u32);
        shm_copy(OFF_FPC_PAY + 12, OFF_KM_RSP + off, len);
        let rc = self.fpc_call(GRP_AUTH, 0x05, FPC_PAY_DEFAULT);
        self.km_key_set = rc == 0;
        self.km_key_set
    }

    fn km_send_cbor(&self, req: &[u8], cbor_out: &mut [u8; 512]) -> Option<(i32, usize)> {
        shm_zero(OFF_GK_REQ, 256);
        shm_zero(OFF_GK_RSP, 512);
        shm_write(OFF_GK_REQ, req);
        let mut res = self.app_send_buf(self.km_app_id, OFF_GK_REQ, req.len(), OFF_GK_RSP, 512, false, 0, 0);
        if res.smc_ret != 0 || res.result != 0 {
            shm_zero(OFF_GK_RSP, 512);
            res = self.app_send_buf(self.km_app_id, OFF_GK_REQ, req.len(), OFF_GK_RSP, 512, true, 0, 0);
        }
        if res.smc_ret != 0 || res.result != 0 {
            return None;
        }
        let st = shm_r32(OFF_GK_RSP) as i32;
        let clen = (shm_r32(OFF_GK_RSP + 4) as usize).min(504);
        shm_read(OFF_GK_RSP + 8, &mut cbor_out[..clen]);
        Some((st, clen))
    }

    /// Obtain a fresh 69-byte TrustZone-signed Gatekeeper HAT for the current FPC enrollment
    /// challenge (0x3/0x02 -> GK_NEW_ENROLL/GK_NEW_VERIFY -> 0x3/0x03). Zero hardware RPMB writes.
    pub fn authorize_enrol_via_gatekeeper(&mut self) -> i32 {
        if self.km_app_id == 0 {
            self.last_err = 0xbad1_0001;
            return -1;
        }
        if !self.km_key_set {
            let _ = self.install_km_shared_key();
        }
        let Some(challenge) = self.get_enrol_challenge() else {
            self.last_err = 0xbad1_0002;
            return -2;
        };

        let mut cbor = [0u8; 512];
        if self.gk_handle_len == 0 {
            // Exact 17-byte GK_NEW_ENROLL (0x00021001, dedicated VioletOS uid=9999 (0x270f),
            // NEVER uid=0 so stock Android lockscreen record is never touched; pw="violet").
            const ENR_REQ: [u8; 17] = [
                0x01, 0x10, 0x02, 0x00, 0xa2, 0x03, 0x19, 0x27, 0x0f, 0x08, 0x46,
                b'v', b'i', b'o', b'l', b'e', b't',
            ];
            let Some((st, clen)) = self.km_send_cbor(&ENR_REQ, &mut cbor) else {
                self.last_err = 0xbad1_0003;
                return -3;
            };
            if st != 0 {
                self.last_err = st as u32;
                return st;
            }
            let mut pos = 0usize;
            if let Some((5, npairs)) = cbor_read_head(&cbor[..clen], &mut pos) {
                for _ in 0..npairs.min(32) {
                    let Some((kmaj, key)) = cbor_read_head(&cbor[..clen], &mut pos) else { break };
                    if kmaj == 0 && key == 6 {
                        if let Some((2, vlen)) = cbor_read_head(&cbor[..clen], &mut pos) {
                            let n = vlen as usize;
                            if n > 0 && n <= self.gk_handle.len() && pos + n <= clen {
                                self.gk_handle[..n].copy_from_slice(&cbor[pos..pos + n]);
                                self.gk_handle_len = n;
                            }
                        }
                        break;
                    } else if !cbor_skip(&cbor[..clen], &mut pos, 0) {
                        break;
                    }
                }
            }
            if self.gk_handle_len == 0 {
                self.last_err = 0xbad1_0004;
                return -4;
            }
        }

        // Exact dynamic-length GK_NEW_VERIFY (0x00021002, keys 3, 4, 6, 9; dedicated uid=9999).
        let mut vreq = [0u8; 256];
        let mut p = 0usize;
        vreq[p..p + 4].copy_from_slice(&0x0002_1002u32.to_le_bytes());
        p += 4;
        vreq[p] = 0xa4; p += 1;
        vreq[p] = 0x03; p += 1;
        vreq[p] = 0x19; vreq[p + 1] = 0x27; vreq[p + 2] = 0x0f; p += 3; // uid = 9999
        vreq[p] = 0x04; p += 1;
        vreq[p] = 0x1b; p += 1;
        vreq[p..p + 8].copy_from_slice(&challenge.to_be_bytes());
        p += 8;
        vreq[p] = 0x06; p += 1;
        let hlen = self.gk_handle_len;
        if hlen < 24 {
            vreq[p] = 0x40 | (hlen as u8);
            p += 1;
        } else {
            vreq[p] = 0x58;
            vreq[p + 1] = hlen as u8;
            p += 2;
        }
        vreq[p..p + hlen].copy_from_slice(&self.gk_handle[..hlen]);
        p += hlen;
        vreq[p..p + 8].copy_from_slice(&[0x09, 0x46, b'v', b'i', b'o', b'l', b'e', b't']);
        p += 8;

        let Some((st, clen)) = self.km_send_cbor(&vreq[..p], &mut cbor) else {
            self.last_err = 0xbad1_0005;
            return -5;
        };
        if st != 0 {
            self.last_err = st as u32;
            return st;
        }

        let (mut k11, mut k4, mut k12, mut k13, mut k14, mut k15) = (0u64, 0u64, 0u64, 0u64, 0u64, 0u64);
        let mut k16 = [0u8; 32];
        let mut seen = 0u32;
        let mut pos = 0usize;
        if let Some((5, npairs)) = cbor_read_head(&cbor[..clen], &mut pos) {
            for _ in 0..npairs.min(32) {
                let Some((kmaj, key)) = cbor_read_head(&cbor[..clen], &mut pos) else { break };
                if kmaj == 0 && matches!(key, 11 | 4 | 12 | 13 | 14 | 15) {
                    let Some((0, v)) = cbor_read_head(&cbor[..clen], &mut pos) else { break };
                    match key {
                        11 => { k11 = v; seen |= 0x01; }
                        4  => { k4  = v; seen |= 0x02; }
                        12 => { k12 = v; seen |= 0x04; }
                        13 => { k13 = v; seen |= 0x08; }
                        14 => { k14 = v; seen |= 0x10; }
                        15 => { k15 = v; seen |= 0x20; }
                        _ => {}
                    }
                } else if kmaj == 0 && key == 16 {
                    if let Some((2, 32)) = cbor_read_head(&cbor[..clen], &mut pos) {
                        if pos + 32 <= clen {
                            k16.copy_from_slice(&cbor[pos..pos + 32]);
                            pos += 32;
                            seen |= 0x40;
                        }
                    }
                } else if !cbor_skip(&cbor[..clen], &mut pos, 0) {
                    break;
                }
            }
        }
        if seen != 0x7f {
            self.last_err = 0xbad1_0006;
            return -6;
        }

        // Reconstruct 69-byte HAT in native little-endian (NO extra bswap per #41).
        let mut hat = [0u8; 69];
        hat[0] = k11 as u8;
        hat[1..9].copy_from_slice(&k4.to_le_bytes());
        hat[9..17].copy_from_slice(&k12.to_le_bytes());
        hat[17..25].copy_from_slice(&k13.to_le_bytes());
        hat[25..29].copy_from_slice(&(k14 as u32).to_le_bytes());
        hat[29..37].copy_from_slice(&k15.to_le_bytes());
        hat[37..69].copy_from_slice(&k16);

        self.authorize_enrol(&hat)
    }

    /// The way into the secure world, which the key service and the sensor share: SHMBridge,
    /// in-RAM listeners, keymaster64. Returns whether this is the first life of the process
    /// since the phone started. A later one takes over the bridge and the listeners instead of
    /// asking for them twice: the secure world still has them, at these same addresses.
    pub fn open_world(&mut self) -> bool {
        let cold = shm_r32(MARK_LIFE) != LIFE;
        if cold {
            shm_zero(OFF_MARK, 64);
            shm_w32(MARK_LIFE, LIFE);
        }
        if shm_r32(MARK_BRIDGE) == 1 {
            self.have_shm = true;
            self.shm_handle = shm_r64(MARK_HANDLE);
        } else {
            let _ = qsee_smc_raw(SMC_SHM_EN, 0, 0, 0, 0, 0);
            let (_, cr) = qsee_smc_raw(
                SMC_SHM_CR,
                0x04,
                PA_SHM_BASE | 0x6,
                PA_SHM_BASE | 0x6,
                SHM_SIZE | (1u64 << 9),
                3, // VMID_HLOS
            );
            if cr.smc_ret == 0 && cr.result == 0 {
                self.have_shm = true;
                self.shm_handle = cr.resp_type;
                shm_w64(MARK_HANDLE, self.shm_handle);
                shm_w32(MARK_BRIDGE, 1);
            }
        }
        if self.have_shm {
            self.register_listeners();
        }
        self.km_app_id = self.app_lookup(b"keymaster64");
        cold
    }

    /// Whether keymaster64 took its configuration since the phone started.
    pub fn configured(&self) -> bool {
        self.km_app_id != 0 && shm_r32(MARK_CONFIGURED) == 1
    }
    pub fn set_configured(&self) {
        shm_w32(MARK_CONFIGURED, 1)
    }

    /// Bring up sensor power/reset, fpctzapp, sensor INIT, OTP HWID, BIO_INIT, active group 0,
    /// and keymaster64 shared key, after `open_world`. `between` runs between the slow steps.
    pub fn init_sensor(&mut self, between: &mut dyn FnMut(&mut Board)) -> bool {
        self.power_reset();
        // Display may have asked for a key already: before the load, not after it.
        between(self);

        let existing = self.app_lookup(b"fpctzapp");
        self.app_id = if existing != 0 {
            existing
        } else {
            self.app_start_from_ro()
        };
        if self.app_id == 0 {
            return false;
        }
        between(self);

        // 1. Sensor INIT (0xa/0x0), retry once after 10 ms.
        let mut rc = self.fpc_simple(GRP_SENSOR, 0x00);
        if rc != 0 {
            unsafe { delay_ms(10) };
            rc = self.fpc_simple(GRP_SENSOR, 0x00);
        }
        if rc != 0 {
            return false;
        }

        // 2. OTP HWID (0xa/0x6).
        if self.fpc_simple(GRP_SENSOR, 0x06) == 0 {
            self.hwid = shm_r32(OFF_FPC_PAY + 8) & 0xffff;
        }

        between(self);

        // 3. BIO_INIT (0xb/0x0) + SET_ACTIVE_GROUP(0) (0xb/0xa) + LOAD_EMPTY_DB (0xb/0x7).
        if self.fpc_simple(GRP_BIO, 0x00) != 0 {
            return false;
        }
        shm_zero(OFF_FPC_PAY, 64);
        shm_w32(OFF_FPC_PAY + 8, 0);
        let _ = self.fpc_call(GRP_BIO, 0x0a, FPC_PAY_DEFAULT);
        let _ = self.fpc_simple(GRP_BIO, 0x07);

        between(self);

        // 4. Install keymaster64 shared HMAC key into fpctzapp (0x205 -> 0x3/0x05).
        let _ = self.install_km_shared_key();
        true
    }

    // ---- Level 1: Capacitive Finger-ID Button (Group 0xa) ----

    pub fn wakeup_setup(&mut self) -> i32 {
        self.fpc_simple(GRP_SENSOR, 0x03)
    }

    /// Returns 1 = real finger down, 0 = spurious wakeup, <0 = error.
    pub fn qualify_finger_down(&mut self) -> i32 {
        self.fpc_simple(GRP_SENSOR, 0x0b)
    }

    pub fn finger_lost_wakeup_setup(&mut self) -> i32 {
        self.fpc_simple(GRP_SENSOR, 0x02)
    }

    /// Returns 1 = finger lifted, 0 = still present, <0 = error.
    pub fn check_finger_lost(&mut self) -> i32 {
        self.fpc_simple(GRP_SENSOR, 0x01)
    }

    pub fn deep_sleep(&mut self) -> i32 {
        self.fpc_simple(GRP_SENSOR, 0x05)
    }

    /// Capture image into TZ internal buffer (0xa/0x4).
    /// Returns 0 = captured, 1 = false wake, 3 = 0 zones, <0 = error.
    pub fn capture_image(&mut self, wait_finger: bool) -> i32 {
        shm_zero(OFF_FPC_PAY, 64);
        unsafe { write_volatile((shm_va(OFF_FPC_PAY) + 8) as *mut u8, wait_finger as u8) };
        shm_w32(OFF_FPC_PAY + 12, 0); // mode = 0
        shm_w32(OFF_FPC_PAY + 20, if wait_finger { 0 } else { 1 }); // flags
        self.fpc_call(GRP_SENSOR, 0x04, FPC_PAY_DEFAULT)
    }

    // ---- Level 2: Biometrics (Group 0xb & 0x3) ----

    pub fn get_enrol_challenge(&mut self) -> Option<u64> {
        if self.fpc_simple(GRP_AUTH, 0x02) == 0 {
            Some(shm_r64(OFF_FPC_PAY + 8))
        } else {
            None
        }
    }

    pub fn authorize_enrol(&mut self, hat: &[u8; 69]) -> i32 {
        shm_zero(OFF_FPC_PAY, 128);
        shm_w32(OFF_FPC_PAY + 8, 69);
        shm_write(OFF_FPC_PAY + 12, hat);
        let rc = self.fpc_call(GRP_AUTH, 0x03, FPC_PAY_DEFAULT);
        self.hat_ready = rc == 0;
        rc
    }

    pub fn begin_enrol(&mut self) -> i32 {
        self.fpc_simple(GRP_BIO, 0x01)
    }

    /// Returns (status, remaining). status==0 means complete (remaining==0).
    pub fn enrol_step(&mut self) -> (i32, u32) {
        let st = self.fpc_simple(GRP_BIO, 0x02);
        let rem = shm_r32(OFF_FPC_PAY + 8);
        (st, rem)
    }

    /// Returns (status, new_finger_id).
    pub fn end_enrol(&mut self) -> (i32, u32) {
        let st = self.fpc_simple(GRP_BIO, 0x03);
        let id = shm_r32(OFF_FPC_PAY + 8);
        (st, id)
    }

    /// Returns `(status, bio_result, finger_id, score)`.
    /// `bio_result` (`+0x18`): `1` = MATCH, `2` = NO_MATCH, `0` = REJECT/LOW_QUALITY.
    /// Whenever `status == 0`, the TA bio engine remains in `WAIT_UPDATE` (state 2)
    /// regardless of match vs no-match; caller MUST call `update_template()` (`0xb/0x05`)
    /// unconditionally to transition back to `IDLE` (state 1) before the next identify.
    pub fn identify(&mut self) -> (i32, u32, u32, u32) {
        let st = self.fpc_simple(GRP_BIO, 0x04);
        let id = shm_r32(OFF_FPC_PAY + 8);
        let score = shm_r32(OFF_FPC_PAY + 20);
        let bio_result = shm_r32(OFF_FPC_PAY + 24);
        (st, bio_result, id, score)
    }

    pub fn update_template(&mut self) -> bool {
        self.fpc_simple(GRP_BIO, 0x05) == 0 && shm_r32(OFF_FPC_PAY + 8) != 0
    }

    pub fn get_ids(&mut self, out: &mut [u32; 5]) -> usize {
        *out = [0; 5];
        shm_zero(OFF_FPC_PAY, 64);
        shm_w32(OFF_FPC_PAY + 8, 5);
        if self.fpc_call(GRP_BIO, 0x08, FPC_PAY_DEFAULT) != 0 {
            return 0;
        }
        let cnt = (shm_r32(OFF_FPC_PAY + 8) as usize).min(5);
        for i in 0..cnt {
            out[i] = shm_r32(OFF_FPC_PAY + 12 + i * 4);
        }
        cnt
    }

    pub fn delete_template(&mut self, finger_id: u32) -> i32 {
        if finger_id == 0 {
            return -1;
        }
        shm_zero(OFF_FPC_PAY, 64);
        shm_w32(OFF_FPC_PAY + 8, finger_id);
        self.fpc_call(GRP_BIO, 0x09, FPC_PAY_DEFAULT)
    }

    pub fn load_empty_db(&mut self) -> i32 {
        self.fpc_simple(GRP_BIO, 0x07)
    }

    // ---- Encrypted Template DB Blob Export / Import (Group 0x4, zero QSEE listener) ----
    // Byte-wise volatile helpers avoid unaligned STP/LDP traps on Device-nGnRnE uncached memory.

    pub fn db_scratch_read(&self, off: usize, dst: &mut [u8]) {
        let end = off.saturating_add(dst.len()).min(DB_MAX_BYTES);
        if off >= end {
            return;
        }
        shm_read(OFF_DB_SCRATCH + off, &mut dst[..(end - off)]);
    }

    pub fn db_scratch_write(&self, off: usize, src: &[u8]) {
        let end = off.saturating_add(src.len()).min(DB_MAX_BYTES);
        if off >= end {
            return;
        }
        shm_write(OFF_DB_SCRATCH + off, &src[..(end - off)]);
    }

    /// Export TZ-encrypted DB blob into `OFF_DB_SCRATCH`, returning its byte size.
    pub fn export_db_blob(&mut self) -> Option<usize> {
        if self.fpc_simple(GRP_DB, 0x06) != 0 {
            return None;
        }
        let total = shm_r32(OFF_FPC_PAY + 8) as usize;
        if total == 0 || total > DB_MAX_BYTES {
            self.last_err = if total > DB_MAX_BYTES { 0xbad2_0001 } else { 0xbad2_0002 };
            return None;
        }
        shm_zero(OFF_FPC_PAY, 64);
        shm_w32(OFF_FPC_PAY + 12, 0); // dir = 0 (store/export)
        shm_w32(OFF_FPC_PAY + 16, total as u32);
        if self.fpc_call(GRP_DB, 0x0e, FPC_PAY_DEFAULT) != 0 {
            return None;
        }
        let mut pos = 0usize;
        let mut ok = true;
        while pos < total {
            let chunk = (total - pos).min(0xf000);
            shm_zero(OFF_FPC_PAY, 64);
            shm_w32(OFF_FPC_PAY + 8, chunk as u32);
            let pay_sz = (chunk + 12 + 4095) & !4095;
            let rem = self.fpc_call(GRP_DB, 0x10, pay_sz);
            if rem < 0 {
                ok = false;
                break;
            }
            shm_copy(OFF_DB_SCRATCH + pos, OFF_FPC_PAY + 12, chunk);
            pos += chunk;
            if rem == 0 {
                break;
            }
        }
        let _ = self.fpc_simple(GRP_DB, 0x0f);
        if ok && pos == total { Some(total) } else { None }
    }

    /// Import TZ-encrypted DB blob of length `total` from `OFF_DB_SCRATCH` into fpctzapp.
    pub fn import_db_blob(&mut self, total: usize) -> bool {
        if total == 0 || total > DB_MAX_BYTES {
            return false;
        }
        shm_zero(OFF_FPC_PAY, 64);
        shm_w32(OFF_FPC_PAY + 12, 1); // dir = 1 (load/import)
        shm_w32(OFF_FPC_PAY + 16, total as u32);
        if self.fpc_call(GRP_DB, 0x0e, FPC_PAY_DEFAULT) != 0 {
            return false;
        }
        let mut pos = 0usize;
        let mut ok = true;
        while pos < total {
            let chunk = (total - pos).min(0xf000);
            shm_zero(OFF_FPC_PAY, 64);
            shm_w32(OFF_FPC_PAY + 8, chunk as u32);
            shm_copy(OFF_FPC_PAY + 12, OFF_DB_SCRATCH + pos, chunk);
            let pay_sz = (chunk + 12 + 4095) & !4095;
            let rem = self.fpc_call(GRP_DB, 0x11, pay_sz);
            if rem < 0 {
                ok = false;
                break;
            }
            pos += chunk;
            if rem == 0 {
                break;
            }
        }
        let _ = self.fpc_simple(GRP_DB, 0x0f);
        if ok && pos == total {
            self.fpc_simple(GRP_BIO, 0x13) == 0
        } else {
            false
        }
    }

    #[allow(dead_code)]
    pub fn shutdown(&mut self) {
        if self.app_id != 0 {
            let _ = self.deep_sleep();
            let _ = qsee_smc_raw(SMC_APP_STOP, 0x01, self.app_id as u64, 0, 0, 0);
            self.app_id = 0;
        }
        if (self.lis_mask & 4) != 0 {
            let _ = qsee_smc_raw(SMC_LST_DEREG, 0x01, LID_TIME as u64, 0, 0, 0);
        }
        if (self.lis_mask & 2) != 0 {
            let _ = qsee_smc_raw(SMC_LST_DEREG, 0x01, LID_GPFS as u64, 0, 0, 0);
        }
        if (self.lis_mask & 1) != 0 {
            let _ = qsee_smc_raw(SMC_LST_DEREG, 0x01, LID_RPMB as u64, 0, 0, 0);
        }
        self.lis_mask = 0;
        shm_zero(MARK_BRIDGE, MARK_CONFIGURED - MARK_BRIDGE);
        self.power_down();
        if self.have_shm {
            let _ = qsee_smc_raw(SMC_SHM_DEL, 0x01, self.shm_handle, 0, 0, 0);
            self.have_shm = false;
        }
    }
}

impl Wire for Board {
    /// One message to keymaster64. Unlike `km_send_cbor` it is never sent again after a failed
    /// call: a begin that got there has used the key. (`qsee_smc_raw` repeats only a call the
    /// secure world turned away as busy, which no application saw.)
    fn send(&mut self, req: &[u8], rsp: &mut [u8]) -> Result<usize, ()> {
        if self.km_app_id == 0 || req.len() > KEY_REQ_LEN {
            return Err(());
        }
        shm_zero(OFF_KEY_REQ, KEY_REQ_LEN + KEY_RSP_LEN);
        shm_write(OFF_KEY_REQ, req);
        let res = self.app_send_buf(self.km_app_id, OFF_KEY_REQ, req.len(), OFF_KEY_RSP, KEY_RSP_LEN, false, 0, 0);
        let len = (shm_r32(OFF_KEY_RSP + 4) as usize).saturating_add(8).min(KEY_RSP_LEN);
        let n = len.min(rsp.len());
        shm_read(OFF_KEY_RSP, &mut rsp[..n]);
        shm_zero(OFF_KEY_REQ, KEY_REQ_LEN + KEY_RSP_LEN);
        if res.smc_ret != 0 || res.result != 0 {
            return Err(());
        }
        Ok(len)
    }
    fn now_ms(&mut self) -> u32 {
        now_ms()
    }
}
