//! Offline, read-only Fogona audit. Endpoint 0 can only read a report and
//! allowlisted slotted partitions, plus the partition tables of the four slot
//! LUNs and the UFS device and unit descriptors. No raw LBA or data-LUN read.
#![no_std]
#![allow(dead_code)]
#[path = "../../services/storage/journal.rs"]
mod journal;
mod probe_restart;
mod restart;
mod slot_health;
mod storage_layout;
mod ufs;

use core::{cell::UnsafeCell, fmt::{self, Write}};
use slot_health::{BootSlot, FirmwarePart, EXTRA_BOOT_LUN_PARTS, REQUIRED_BOOT_LUN_PARTS, REQUIRED_XBL_PARTS};

const COUNT: usize = 2 * (REQUIRED_XBL_PARTS.len() + REQUIRED_BOOT_LUN_PARTS.len() + 1);
const EXTRA: usize = 2 * EXTRA_BOOT_LUN_PARTS.len();
const BLOCK: usize = 4096;
// Report IDs below the first partition: GPT blocks, then the descriptor page.
const GPT_LUNS: [u8; 4] = [1, 2, 3, 5];
const GPT_HEAD: u32 = 6; // protective MBR, header and 128 entries
const GPT_TAIL: u32 = 8; // backup entries and header
const DESCRIPTORS: u32 = 128;
const DESC_BYTES: usize = 64;

impl slot_health::Media for ufs::Host {
    fn get(&mut self, s: u64) -> Result<journal::Sector, ()> { self.sector(s) }
    fn save(&mut self, _: u64, _: &journal::Sector) -> Result<(), ()> { Err(()) }
}

struct Report {
    bytes: [u8; BLOCK],
    len: usize,
}

impl Write for Report {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        let end = self.len + text.len();
        if end >= BLOCK { return Err(fmt::Error); }
        self.bytes[self.len..end].copy_from_slice(text.as_bytes());
        self.len = end;
        Ok(())
    }
}

struct Audit {
    host: ufs::Host,
    report: Report,
    parts: [Option<(u8, FirmwarePart)>; COUNT + EXTRA],
    descriptors: [u8; BLOCK],
}

impl Audit {
    fn open() -> Result<Self, ()> {
        let mut host = ufs::Host::open().map_err(|_| ())?;
        let cap = host.capacity();
        let storage = match storage_layout::find_daily(|s| host.sector(s), cap) {
            Ok(m) if m.userdata().is_some()
                && m.data_offset() == storage_layout::APP_FIRST + storage_layout::APP_SECTORS => "dedicated",
            Ok(_) => "legacy",
            Err(b"NO VIOLETDATA") => "missing-logical",
            Err(b"UFS READ") => "read-failed",
            Err(_) => "invalid-map",
        };
        let ownership = match storage_layout::unclaimed_userdata(|s| host.sector(s), cap) {
            Ok(true) => "unclaimed",
            Ok(false) => "violet",
            Err(_) => "unknown",
        };
        let mut report = Report { bytes: [0; BLOCK], len: 0 };
        writeln!(report, "ownership\t{ownership}").map_err(|_| ())?;
        writeln!(report, "storage\t{storage}").map_err(|_| ())?;
        writeln!(report, "boot_lun\t{}", host.read_boot_lun_en()?).map_err(|_| ())?;
        let mut parts = [None; COUNT + EXTRA];
        let mut index = 0;
        for (slot, suffix) in [(BootSlot::A, 'a'), (BootSlot::B, 'b')] {
            for (lun, xbl) in [(slot.xbl_lun(), true), (slot.boot_lun(), false)] {
                let map = host.on_boot_lun(lun, |h| {
                    slot_health::firmware_map(h, h.capacity(), slot, xbl).map_err(|_| ())
                })?;
                for p in map.into_iter().flatten() {
                    if p.blocks > 65536 { return Err(()); }
                    writeln!(report, "part\t{index}\t{}_{suffix}\t{}\t{}", p.name, p.blocks, p.attr)
                        .map_err(|_| ())?;
                    parts[index] = Some((lun, p));
                    index += 1;
                }
            }
        }
        if index != COUNT { return Err(()); }
        for (slot, suffix) in [(BootSlot::A, 'a'), (BootSlot::B, 'b')] {
            let map = host.on_boot_lun(slot.boot_lun(), |h| slot_health::extra_map(h, h.capacity(), slot))?;
            for p in map.into_iter().flatten() {
                if p.blocks > 65536 { return Err(()); }
                writeln!(report, "extra\t{index}\t{}_{suffix}\t{}\t{}", p.name, p.blocks, p.attr)
                    .map_err(|_| ())?;
                parts[index] = Some((slot.boot_lun(), p));
                index += 1;
            }
        }
        // Device descriptor, then units 0..=7. A refused query leaves zeroes.
        let mut descriptors = [0; BLOCK];
        for (i, out) in descriptors.chunks_exact_mut(DESC_BYTES).take(9).enumerate() {
            let (idn, unit) = if i == 0 { (0, 0) } else { (2, i as u8 - 1) };
            if host.query_read_desc(idn, unit, out).is_err() { out.fill(0); }
        }
        Ok(Self { host, report, parts, descriptors })
    }

    fn read(&mut self, id: u32, out: &mut [u8]) -> Result<(), ()> {
        if id == 0 {
            out.copy_from_slice(&self.report.bytes);
            return Ok(());
        }
        if id == DESCRIPTORS {
            out.copy_from_slice(&self.descriptors);
            return Ok(());
        }
        if id < DESCRIPTORS {
            let (lun, n) = ((id - 1) / 16, (id - 1) % 16);
            let lun = *GPT_LUNS.get(lun as usize).ok_or(())?;
            return self.host.on_boot_lun(lun, |h| {
                let block = match n {
                    0..GPT_HEAD => n,
                    _ => h.capacity().checked_sub(GPT_TAIL).ok_or(())? + n - GPT_HEAD,
                };
                if n >= GPT_HEAD + GPT_TAIL { return Err(()); }
                h.read_blocks(block, out)
            });
        }
        let index = (id >> 16).checked_sub(1).ok_or(())? as usize;
        let (lun, p) = self.parts.get(index).copied().flatten().ok_or(())?;
        let offset = id & 0xffff;
        if offset >= p.blocks { return Err(()); }
        self.host.on_boot_lun(lun, |h| h.read_blocks(p.first + offset, out))
    }
}

// One CPU polls control transfers with interrupts masked, after initialization.
struct Reader(UnsafeCell<Option<Audit>>);
unsafe impl Sync for Reader {}
static READER: Reader = Reader(UnsafeCell::new(None));

#[no_mangle]
pub extern "C" fn backup_open() -> i32 {
    let Ok(audit) = Audit::open() else { return 0 };
    unsafe { *READER.0.get() = Some(audit); }
    1
}

#[no_mangle]
pub unsafe extern "C" fn backup_read(id: u32, out: *mut u8) -> i32 {
    let bytes = core::slice::from_raw_parts_mut(out, BLOCK);
    if let Some(audit) = (*READER.0.get()).as_mut() {
        return i32::from(audit.read(id, bytes).is_ok());
    }
    // Report initialization failure without stalling USB. Expose no blocks.
    if id != 0 { return 0; }
    let reason = b"error\tUFS or boot partition map unavailable\n";
    bytes.fill(0);
    bytes[..reason.len()].copy_from_slice(reason);
    1
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    loop { core::hint::spin_loop() }
}
