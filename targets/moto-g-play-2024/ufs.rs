//! One synchronous UFSHCI 3.0 transfer slot. Firmware leaves the link active.
//! Only Storage maps the controller and its uncached DMA pages: the
//! descriptors, one 4 KiB block for single sectors (kept as a one-block
//! cache), and 64 KiB for runs of whole blocks (`read_blocks`,
//! `write_blocks`: one READ(10)/WRITE(10) of up to RUN_BLOCKS blocks).
use crate::journal::Sector;
use core::ptr::{read_volatile, write_volatile};

#[cfg(not(fogona_backup))]
const HCI: usize = 0x0a004000;
#[cfg(fogona_backup)]
const HCI: usize = 0x04804000;
#[cfg(not(fogona_backup))]
const DMA: usize = 0x0a008000;
#[cfg(fogona_backup)]
const DMA: usize = DMA_PA as usize;
const DMA_PA: u32 = 0xc5008000;
const BLOCK: usize = 4096;
const UCD: usize = DMA + 1024;
const RESPONSE: usize = UCD + 512;
const PRDT: usize = UCD + 1024;
const BUF: usize = DMA + BLOCK;
/// The run buffer: 64 KiB at RUN_PA (fogona_supervisor.h), cacheable in the
/// daily system: every access goes through copy_to_device / copy_from_device.
#[cfg(not(fogona_backup))]
const RUN: usize = 0x0a010000;
#[cfg(fogona_backup)]
const RUN: usize = RUN_PA as usize;
const RUN_PA: u32 = 0xc5100000;
pub const RUN_BLOCKS: usize = 16;

fn read(address: usize) -> u32 {
    unsafe { read_volatile(address as *const u32) }
}
fn write(address: usize, value: u32) {
    unsafe { write_volatile(address as *mut u32, value) }
}
fn barrier() {
    unsafe { core::arch::asm!("dsb sy", options(nostack, preserves_flags)) }
}
fn counter() -> u64 {
    // Cortex-A73 Erratum 858921 (SM6225 BIG core 2): dual-read guard against
    // ±2^32 tick glitch on 32-bit rollover (every 223.7s at 19.2 MHz).
    let (a, b): (u64, u64);
    unsafe {
        core::arch::asm!(
            "mrs {a}, cntvct_el0",
            "mrs {b}, cntvct_el0",
            a = out(reg) a,
            b = out(reg) b,
            options(nostack, preserves_flags)
        )
    }
    if ((a ^ b) >> 32) & 1 != 0 { a } else { b }
}

/// One UniPro attribute by a UIC DME_GET (UFSHCI 3.0 5.6): issued only
/// while no transfer runs (at open), and only read, so the link is left as
/// the bootloader set it. None: the controller did not take or answer it.
fn dme_get(attr: u16) -> Option<u32> {
    const IS: usize = HCI + 0x20;
    const UCCS: u32 = 1 << 10;
    let start = counter();
    while read(HCI + 0x30) & (1 << 3) == 0 {
        if counter().wrapping_sub(start) > 19_200 { return None; }
    }
    write(IS, UCCS);
    write(HCI + 0x94, u32::from(attr) << 16);
    write(HCI + 0x98, 0);
    write(HCI + 0x9c, 0);
    barrier();
    write(HCI + 0x90, 0x01);
    while read(IS) & UCCS == 0 {
        if counter().wrapping_sub(start) > 19_200 { return None; }
    }
    write(IS, UCCS);
    (read(HCI + 0x98) & 0xff == 0).then(|| read(HCI + 0x9c))
}

pub struct Host {
    lun: u8,
    usable: bool,
    cached: Option<u32>,
    capacity: u32,
    #[cfg(fogona_fp_rpmb)]
    rpmb_info: Option<(u32, u32)>,
    link: [u8; 8],
}

impl Host {
    pub fn open() -> Result<Self, &'static [u8]> {
        // A trial image that must leave the phone's storage as it found it
        // (build.py --key-probe): without a Host nothing reads or writes.
        if cfg!(no_disk) {
            return Err(b"NO DISK (TRIAL IMAGE)");
        }
        if read(HCI + 8) != 0x300
            || read(HCI + 0x34) & 1 == 0
            || read(HCI + 0x30) & 3 != 3
            || read(HCI + 0x58) != 0
        {
            return Err(b"UFS HOST STATE");
        }
        write(HCI + 0x60, 0);
        barrier();
        if read(HCI + 0x60) & 1 != 0 {
            return Err(b"UFS BUSY");
        }
        write(HCI + 0x50, DMA_PA);
        write(HCI + 0x54, 0);
        barrier();
        write(HCI + 0x60, 1);
        let mut host = Self {
            lun: 4,
            usable: true,
            cached: None,
            capacity: 0,
            #[cfg(fogona_fp_rpmb)]
            rpmb_info: None,
            link: [0xff; 8],
        };
        let mut inquiry = [0u8; 16];
        inquiry[0] = 0x12;
        inquiry[4] = 36;
        host.command(&inquiry, 36, false)
            .map_err(|_| b"UFS INQUIRY" as &[u8])?;
        host.capacity = host.read_capacity().map_err(|_| b"UFS CAPACITY" as &[u8])?;
        host.link = host.measure_link();
        Ok(host)
    }

    /// The link as the bootloader left it and what one read costs, for the
    /// runtime's storage line (storage.rs `card_info`): RX and TX gear,
    /// active RX and TX lanes, power mode ((RX << 4) | TX: 1 fast, 2 slow,
    /// 4 fast auto, 5 slow auto), HS series (1 A, 2 B), then one 4 KiB and
    /// one 64 KiB read of LBA 0 in units of 10 µs. 0xff: not read.
    fn measure_link(&mut self) -> [u8; 8] {
        let mut l = [0xffu8; 8];
        for (k, attr) in [0x1583u16, 0x1568, 0x1580, 0x1560, 0x1571, 0x156a].into_iter().enumerate() {
            if let Some(v) = dme_get(attr) {
                l[k] = v.min(0xfe) as u8;
            }
        }
        let tens_of_us = |t: u64| (t / 192).min(0xfe) as u8; // 19.2 MHz
        let t = counter();
        if self.transfer(0, false).is_ok() {
            l[6] = tens_of_us(counter() - t);
        }
        self.cached = None;
        let t = counter();
        if self.run_command(0, RUN_BLOCKS as u32, false).is_ok() {
            l[7] = tens_of_us(counter() - t);
        }
        l
    }

    pub fn link(&self) -> [u8; 8] {
        self.link
    }

    fn read_capacity(&mut self) -> Result<u32, ()> {
        let mut cdb = [0u8; 16];
        cdb[0] = 0x25; // READ CAPACITY(10)
        self.command(&cdb, 8, false)?;
        if read(BUF + 4).swap_bytes() != BLOCK as u32 {
            return Err(());
        }
        read(BUF)
            .swap_bytes()
            .checked_add(1)
            .ok_or(())
    }

    pub fn on_boot_lun<T>(&mut self, lun: u8, operation: impl FnOnce(&mut Self) -> Result<T, ()>) -> Result<T, ()> {
        let capacity = self.capacity;
        self.cached = None;
        self.lun = lun;
        // Untouched UFS LUNs (e.g. LUN 1/2 XBL) may answer their first SCSI command
        // with CHECK CONDITION (UNIT ATTENTION: Power-On Reset); a single retry
        // clears UA cleanly without mutating device state.
        let cap = self.read_capacity().or_else(|_| self.read_capacity());
        let result = cap.and_then(|n| {
            self.capacity = n;
            operation(self)
        });
        self.lun = 4;
        self.capacity = capacity;
        self.cached = None;
        result
    }

    pub fn save_verified(&mut self, index: u64, sector: &Sector) -> Result<(), ()> {
        self.put_sector(index, sector)?;
        self.flush()?;
        self.cached = None;
        if self.sector(index)? != *sector { return Err(()); }
        Ok(())
    }

    pub fn capacity(&self) -> u32 {
        self.capacity
    }

    fn command(&mut self, cdb: &[u8; 16], bytes: usize, to_device: bool) -> Result<(), ()> {
        self.command_at(cdb, bytes, to_device, DMA_PA + BLOCK as u32, BLOCK)
    }

    /// `cdb` with `bytes` of data at `buf_pa` (at most `limit`), one PRDT entry.
    fn command_at(&mut self, cdb: &[u8; 16], bytes: usize, to_device: bool, buf_pa: u32, limit: usize) -> Result<(), ()> {
        if !self.usable || bytes > limit || read(HCI + 0x58) != 0 {
            return Err(());
        }
        let direction = if bytes == 0 {
            0
        } else if to_device {
            1
        } else {
            2
        };
        let flags = [0, 0x20, 0x40][direction as usize];
        let req = UCD as *mut u8;
        for off in (0..32).step_by(4) {
            write(DMA + off, 0);
            write(UCD + off, 0);
        }
        write(RESPONSE, 0);
        write(RESPONSE + 4, 0);
        write(RESPONSE + 12, 0);
        write(DMA, (1 << 28) | (direction << 25) | (1 << 24));
        write(DMA + 8, 15);
        write(DMA + 16, DMA_PA + 1024);
        write(DMA + 24, (128 << 16) | 128);
        write(DMA + 28, (256 << 16) | u32::from(bytes != 0));
        unsafe {
            req.write_volatile(1); // COMMAND UPIU
            req.add(1).write_volatile(flags);
            req.add(2).write_volatile(self.lun);
            for (i, byte) in cdb.iter().enumerate() {
                req.add(16 + i).write_volatile(*byte);
            }
        }
        write(UCD + 12, (bytes as u32).to_be());
        if bytes != 0 {
            write(PRDT, buf_pa);
            write(PRDT + 4, 0);
            write(PRDT + 8, 0);
            write(PRDT + 12, bytes as u32 - 1);
        }
        barrier();
        write(HCI + 0x58, 1);
        let start = counter();
        while read(HCI + 0x58) & 1 != 0 {
            if counter().wrapping_sub(start) > 2 * 19_200_000 {
                self.usable = false; // The controller can still own the descriptors.
                self.cached = None;
                return Err(());
            }
        }
        barrier();
        if (read(DMA + 8) & 15) != 0
            || read(RESPONSE) & 0xff != 0x21
            || read(RESPONSE + 4) & 0xffff0000 != 0
            || read(RESPONSE + 12) != 0 // residual byte count
        {
            self.cached = None;
            return Err(());
        }
        Ok(())
    }

    fn transfer(&mut self, lba: u32, write_block: bool) -> Result<(), ()> {
        if lba >= self.capacity {
            return Err(());
        }
        let mut cdb = [0; 16];
        cdb[0] = if write_block { 0x2a } else { 0x28 };
        cdb[2..6].copy_from_slice(&lba.to_be_bytes());
        cdb[8] = 1;
        self.command(&cdb, BLOCK, write_block)?;
        self.cached = Some(lba);
        Ok(())
    }

    fn load(&mut self, lba: u32) -> Result<(), ()> {
        if !self.usable {
            return Err(());
        }
        if self.cached != Some(lba) {
            self.transfer(lba, false)?;
        }
        Ok(())
    }

    pub fn sector(&mut self, index: u64) -> Result<Sector, ()> {
        self.load(u32::try_from(index / 8).map_err(|_| ())?)?;
        let offset = BUF + (index % 8) as usize * 512;
        let mut sector = [0; 512];
        for (i, word) in sector.chunks_exact_mut(4).enumerate() {
            word.copy_from_slice(&read(offset + i * 4).to_le_bytes());
        }
        Ok(sector)
    }

    pub fn put_sector(&mut self, index: u64, sector: &Sector) -> Result<(), ()> {
        let lba = u32::try_from(index / 8).map_err(|_| ())?;
        self.load(lba)?;
        self.cached = None; // A failed write must force a fresh read.
        let offset = BUF + (index % 8) as usize * 512;
        for (i, word) in sector.chunks_exact(4).enumerate() {
            write(offset + i * 4, u32::from_le_bytes(word.try_into().unwrap()));
        }
        self.transfer(lba, true)
    }

    /// `out.len() / 4096` blocks (1..=RUN_BLOCKS) from block `lba`, in one command.
    pub fn read_blocks(&mut self, lba: u32, out: &mut [u8]) -> Result<(), ()> {
        let n = self.run_check(lba, out.len())?;
        before_read(RUN, out.len());
        self.run_command(lba, n, false)?;
        copy_from_device(RUN, out);
        Ok(())
    }

    /// `data.len() / 4096` whole blocks (1..=RUN_BLOCKS) to block `lba`, in
    /// one command: no block is read first.
    pub fn write_blocks(&mut self, lba: u32, data: &[u8]) -> Result<(), ()> {
        let n = self.run_check(lba, data.len())?;
        if let Some(c) = self.cached {
            if c >= lba && c < lba + n {
                self.cached = None;
            }
        }
        copy_to_device(data, RUN);
        self.run_command(lba, n, true)
    }

    fn run_check(&self, lba: u32, bytes: usize) -> Result<u32, ()> {
        let n = bytes / BLOCK;
        if !self.usable || bytes % BLOCK != 0 || n == 0 || n > RUN_BLOCKS
            || lba.checked_add(n as u32).map_or(true, |end| end > self.capacity)
        {
            return Err(());
        }
        Ok(n as u32)
    }

    fn run_command(&mut self, lba: u32, n: u32, write_blocks: bool) -> Result<(), ()> {
        let mut cdb = [0; 16];
        cdb[0] = if write_blocks { 0x2a } else { 0x28 };
        cdb[2..6].copy_from_slice(&lba.to_be_bytes());
        cdb[7..9].copy_from_slice(&(n as u16).to_be_bytes());
        self.command_at(&cdb, n as usize * BLOCK, write_blocks, RUN_PA, RUN_BLOCKS * BLOCK)
    }

    pub fn flush(&mut self) -> Result<(), ()> {
        let mut cdb = [0; 16];
        cdb[0] = 0x35; // SYNCHRONIZE CACHE(10)
        self.command(&cdb, 0, false)
    }

    /// JEDEC UFS 3.0 Query Attribute UPIU (`OP_READ_ATTR = 0x03`, `OP_WRITE_ATTR = 0x04`).
    fn query_attr(&mut self, write_attr: bool, idn: u8, value: u32) -> Result<u32, ()> {
        if !self.usable || read(HCI + 0x58) != 0 {
            return Err(());
        }
        let req = UCD as *mut u8;
        for off in (0..32).step_by(4) {
            write(DMA + off, 0);
            write(UCD + off, 0);
            write(RESPONSE + off, 0);
        }
        write(DMA, (1 << 28) | (1 << 24)); // CT=1 (UFS), DD=0, INT=1
        write(DMA + 8, 15);
        write(DMA + 16, DMA_PA + 1024);
        write(DMA + 24, (128 << 16) | 128);
        write(DMA + 28, 256 << 16); // prdt_len = 0
        let val_be = value.to_be_bytes();
        unsafe {
            req.write_volatile(0x16); // UPIU_TRANSACTION_QUERY_REQ
            req.add(5).write_volatile(if write_attr { 0x81 } else { 0x01 }); // STD_WRITE / STD_READ
            req.add(12).write_volatile(if write_attr { 0x04 } else { 0x03 }); // OP_WRITE_ATTR / OP_READ_ATTR
            req.add(13).write_volatile(idn);
            req.add(14).write_volatile(0); // index
            req.add(15).write_volatile(0); // selector
            if write_attr {
                req.add(20).write_volatile(val_be[0]);
                req.add(21).write_volatile(val_be[1]);
                req.add(22).write_volatile(val_be[2]);
                req.add(23).write_volatile(val_be[3]);
            }
        }
        barrier();
        write(HCI + 0x58, 1);
        let start = counter();
        while read(HCI + 0x58) & 1 != 0 {
            if counter().wrapping_sub(start) > 2 * 19_200_000 {
                self.usable = false;
                self.cached = None;
                return Err(());
            }
        }
        barrier();
        if (read(DMA + 8) & 15) != 0
            || (read(RESPONSE) & 0xff) != 0x36
            || ((read(RESPONSE + 4) >> 16) & 0xff) != 0
        {
            return Err(());
        }
        Ok(read(RESPONSE + 20).swap_bytes())
    }

    /// Read UFS `bBootLunEn` (attribute IDN `0x00`): `1` = Boot LUN A (LUN 1), `2` = Boot LUN B (LUN 2).
    pub fn read_boot_lun_en(&mut self) -> Result<u8, ()> {
        let v = self.query_attr(false, 0x00, 0)?;
        u8::try_from(v).map_err(|_| ())
    }

    /// Switch UFS `bBootLunEn` (attribute IDN `0x00`) to `1` (Boot LUN A / LUN 1) or
    /// `2` (Boot LUN B / LUN 2) and read back to verify. Hard-rejects `0` (boot disabled)
    /// or any other value.
    pub fn set_boot_lun_en(&mut self, boot_lun_en: u8) -> Result<(), ()> {
        if boot_lun_en != 1 && boot_lun_en != 2 {
            return Err(());
        }
        self.query_attr(true, 0x00, u32::from(boot_lun_en))?;
        if self.read_boot_lun_en()? != boot_lun_en {
            return Err(());
        }
        Ok(())
    }

    // ---- Isolated UFS W-LUN 0xC4 RPMB courier (strictly KEY_PROG-blocked) ----
    #[cfg(fogona_fp_rpmb)]
    fn query_read_desc(&mut self, idn: u8, index: u8, out: &mut [u8]) -> Result<usize, ()> {
        if !self.usable || out.is_empty() || out.len() > 256 || read(HCI + 0x58) != 0 {
            return Err(());
        }
        let req = UCD as *mut u8;
        for off in (0..32).step_by(4) {
            write(DMA + off, 0);
            write(UCD + off, 0);
        }
        for off in (0..((32 + out.len() + 3) & !3)).step_by(4) {
            write(RESPONSE + off, 0);
        }
        write(DMA, (1 << 28) | (1 << 24)); // CT=1 (UFS), DD=0, INT=1
        write(DMA + 8, 15);
        write(DMA + 16, DMA_PA + 1024);
        write(DMA + 24, (128 << 16) | 128);
        write(DMA + 28, 256 << 16); // prdt_len = 0
        unsafe {
            req.write_volatile(0x16); // UPIU_TRANSACTION_QUERY_REQ
            req.add(5).write_volatile(0x01); // STD_READ
            req.add(12).write_volatile(0x01); // OP_READ_DESC
            req.add(13).write_volatile(idn);
            req.add(14).write_volatile(index);
            req.add(15).write_volatile(0);
            let len_be = (out.len() as u16).to_be_bytes();
            req.add(18).write_volatile(len_be[0]);
            req.add(19).write_volatile(len_be[1]);
        }
        barrier();
        write(HCI + 0x58, 1);
        let start = counter();
        while read(HCI + 0x58) & 1 != 0 {
            if counter().wrapping_sub(start) > 2 * 19_200_000 {
                self.usable = false;
                self.cached = None;
                return Err(());
            }
        }
        barrier();
        if (read(DMA + 8) & 15) != 0
            || (read(RESPONSE) & 0xff) != 0x36
            || ((read(RESPONSE + 4) >> 16) & 0xff) != 0
        {
            return Err(());
        }
        let rsp = (RESPONSE + 32) as *const u8;
        for (i, b) in out.iter_mut().enumerate() {
            *b = unsafe { read_volatile(rsp.add(i)) };
        }
        Ok((out[0] as usize).min(out.len()))
    }

    /// Execute one SCSI command strictly on UFS W-LUN 0xC4 (RPMB) using `buf_pa`.
    /// Returns Ok(scsi_status) (`0x00` GOOD, `0x02` CHECK CONDITION).
    #[cfg(fogona_fp_rpmb)]
    fn rpmb_scsi(
        &mut self,
        cdb: &[u8; 16],
        bytes: usize,
        to_device: bool,
        buf_pa: u32,
        allow_residual: bool,
    ) -> Result<u8, ()> {
        if !self.usable || bytes > 32768 || read(HCI + 0x58) != 0 {
            return Err(());
        }
        let saved_lun = self.lun;
        let direction = if bytes == 0 { 0 } else if to_device { 1 } else { 2 };
        let flags = [0u8, 0x20, 0x40][direction as usize];
        let req = UCD as *mut u8;
        for off in (0..32).step_by(4) {
            write(DMA + off, 0);
            write(UCD + off, 0);
        }
        write(RESPONSE, 0);
        write(RESPONSE + 4, 0);
        write(RESPONSE + 12, 0);
        write(DMA, (1 << 28) | (direction << 25) | (1 << 24));
        write(DMA + 8, 15);
        write(DMA + 16, DMA_PA + 1024);
        write(DMA + 24, (128 << 16) | 128);
        write(DMA + 28, (256 << 16) | u32::from(bytes != 0));
        unsafe {
            req.write_volatile(1); // COMMAND UPIU
            req.add(1).write_volatile(flags);
            req.add(2).write_volatile(0xC4); // HARDCODED UFS W-LUN 0xC4 (RPMB ONLY!)
            for (i, byte) in cdb.iter().enumerate() {
                req.add(16 + i).write_volatile(*byte);
            }
        }
        write(UCD + 12, (bytes as u32).to_be());
        if bytes != 0 {
            write(PRDT, buf_pa);
            write(PRDT + 4, 0);
            write(PRDT + 8, 0);
            write(PRDT + 12, bytes as u32 - 1);
        }
        barrier();
        write(HCI + 0x58, 1);
        let start = counter();
        while read(HCI + 0x58) & 1 != 0 {
            if counter().wrapping_sub(start) > 2 * 19_200_000 {
                self.lun = saved_lun;
                self.usable = false;
                self.cached = None;
                return Err(());
            }
        }
        barrier();
        self.lun = saved_lun;
        if (read(DMA + 8) & 15) != 0
            || (read(RESPONSE) & 0xff) != 0x21
            || ((read(RESPONSE + 4) >> 16) & 0xff) != 0
        {
            return Err(());
        }
        let scsi_st = ((read(RESPONSE + 4) >> 24) & 0xff) as u8;
        if scsi_st == 0 && !allow_residual && read(RESPONSE + 12) != 0 {
            return Err(());
        }
        Ok(scsi_st)
    }

    #[cfg(fogona_fp_rpmb)]
    fn rpmb_request_sense(&mut self) {
        let mut cdb = [0u8; 16];
        cdb[0] = 0x03; // SCSI REQUEST SENSE
        cdb[4] = 18;
        // Write discarded sense data into upper half of 64 KiB RUN_PA so outgoing SPO frames
        // in RUN_PA+0..16384 are never clobbered during a CHECK CONDITION retry!
        let _ = self.rpmb_scsi(&cdb, 18, false, RUN_PA + 32768, true);
    }

    #[cfg(fogona_fp_rpmb)]
    fn rpmb_scsi_retry(&mut self, cdb: &[u8; 16], bytes: usize, to_device: bool) -> Result<(), ()> {
        match self.rpmb_scsi(cdb, bytes, to_device, RUN_PA, false)? {
            0x00 => Ok(()),
            0x02 => {
                // Clear JEDEC UFS W-LUN 0xC4 UNIT ATTENTION and retry once.
                self.rpmb_request_sense();
                match self.rpmb_scsi(cdb, bytes, to_device, RUN_PA, false)? {
                    0x00 => Ok(()),
                    _ => Err(()),
                }
            }
            _ => Err(()),
        }
    }

    #[cfg(fogona_fp_rpmb)]
    fn rpmb_cdb(opcode: u8, bytes: usize) -> [u8; 16] {
        let mut cdb = [0u8; 16];
        cdb[0] = opcode; // 0xB5 SPO or 0xA2 SPI
        cdb[1] = 0xEC; // JEDEC UFS RPMB security protocol
        cdb[2] = 0x00;
        cdb[3] = 0x01; // protocol specific 0x0001
        cdb[6..10].copy_from_slice(&(bytes as u32).to_be_bytes());
        cdb
    }

    /// Query UFS Device/Geometry/RPMB Unit descriptors and clear power-on UNIT ATTENTION.
    /// Returns `(num_sectors_512b, rel_wr_count)`.
    #[cfg(fogona_fp_rpmb)]
    pub fn rpmb_init(&mut self) -> Result<(u32, u32), ()> {
        if let Some(info) = self.rpmb_info {
            return Ok(info);
        }
        self.rpmb_request_sense();
        let mut dev = [0u8; 0x40];
        self.query_read_desc(0x00, 0x00, &mut dev)?;
        let w_spec = u16::from_be_bytes([dev[16], dev[17]]);

        let mut geo = [0u8; 0x48];
        self.query_read_desc(0x07, 0x00, &mut geo)?;
        let rel_wr = geo[23] as u32;
        if rel_wr == 0 {
            return Err(());
        }

        let mut unit = [0u8; 0x23];
        self.query_read_desc(0x02, 0xC4, &mut unit)?;
        let num_sectors = if w_spec < 0x0300 {
            u32::from_be_bytes([unit[15], unit[16], unit[17], unit[18]]) / 2
        } else {
            (unit[19] as u32) * 256
        };
        if num_sectors == 0 {
            return Err(());
        }
        self.rpmb_info = Some((num_sectors, rel_wr));
        Ok((num_sectors, rel_wr))
    }

    /// Execute QSEE 0x102 RPMB_READ strictly on W-LUN 0xC4.
    /// Hard-allowlists ONLY request types 0x0002 (GET_WRITE_COUNTER) and 0x0004 (AUTH_READ).
    #[cfg(fogona_fp_rpmb)]
    pub fn rpmb_read(&mut self, blk_cnt: usize, req_frames: &[u8], rsp_out: &mut [u8]) -> Result<usize, ()> {
        let (_, rel_wr) = self.rpmb_init()?;
        let rel_wr = rel_wr as usize;
        if blk_cnt == 0 || blk_cnt > 32 || req_frames.is_empty() || req_frames.len() % 512 != 0 {
            return Err(());
        }
        let num_trans = (blk_cnt + rel_wr - 1) / rel_wr;
        if req_frames.len() != num_trans * 512 || rsp_out.len() < blk_cnt * 512 {
            return Err(());
        }
        for f in req_frames.chunks_exact(512) {
            let rt = u16::from_be_bytes([f[510], f[511]]);
            if rt != 0x0002 && rt != 0x0004 {
                return Err(());
            }
        }
        let mut rem = blk_cnt;
        let mut out_off = 0usize;
        for i in 0..num_trans {
            let chunk = rem.min(rel_wr);
            let chunk_bytes = chunk * 512;
            copy_to_device(&req_frames[i * 512..(i + 1) * 512], RUN);
            self.rpmb_scsi_retry(&Self::rpmb_cdb(0xB5, 512), 512, true)?;
            self.rpmb_scsi_retry(&Self::rpmb_cdb(0xA2, chunk_bytes), chunk_bytes, false)?;
            copy_from_device(RUN, &mut rsp_out[out_off..out_off + chunk_bytes]);
            out_off += chunk_bytes;
            rem -= chunk;
        }
        Ok(blk_cnt * 512)
    }

    /// Execute QSEE 0x103 RPMB_WRITE strictly on W-LUN 0xC4.
    /// Hard-allowlists ONLY request type 0x0003 (AUTH_DATA_WRITE); permanently blocks 0x0001 KEY_PROG.
    #[cfg(fogona_fp_rpmb)]
    pub fn rpmb_write(
        &mut self,
        blk_cnt: usize,
        frames_per_op: usize,
        req_frames: &[u8],
        rsp_out: &mut [u8; 512],
    ) -> Result<usize, ()> {
        let (_, rel_wr) = self.rpmb_init()?;
        let rel_wr = rel_wr as usize;
        if blk_cnt == 0
            || blk_cnt > 32
            || frames_per_op == 0
            || frames_per_op > rel_wr
            || blk_cnt % frames_per_op != 0
            || req_frames.len() != blk_cnt * 512
        {
            return Err(());
        }
        for f in req_frames.chunks_exact(512) {
            let rt = u16::from_be_bytes([f[510], f[511]]);
            if rt != 0x0003 {
                return Err(());
            }
        }
        let mut res_req = [0u8; 512];
        res_req[510] = 0x00;
        res_req[511] = 0x05; // READ_RESULT_REG (listener-generated per #51/#53)

        let num_trans = blk_cnt / frames_per_op;
        let batch_bytes = frames_per_op * 512;
        for i in 0..num_trans {
            copy_to_device(&req_frames[i * batch_bytes..(i + 1) * batch_bytes], RUN);
            self.rpmb_scsi_retry(&Self::rpmb_cdb(0xB5, batch_bytes), batch_bytes, true)?;
            copy_to_device(&res_req, RUN);
            self.rpmb_scsi_retry(&Self::rpmb_cdb(0xB5, 512), 512, true)?;
            self.rpmb_scsi_retry(&Self::rpmb_cdb(0xA2, 512), 512, false)?;
            copy_from_device(RUN, rsp_out);
            // If card returned a non-zero RPMB result, stop early and return frame to TZ (#53).
            if u16::from_be_bytes([rsp_out[508], rsp_out[509]]) != 0 {
                break;
            }
        }
        Ok(512)
    }
}

/// The A53's and A73's data cache line.
#[allow(dead_code)]
const LINE: usize = 64;

/// Cleans and invalidates `len` bytes at `va` to the point of coherency
/// (the UFS controller does not snoop the CPU caches). EL0 may do this:
/// seL4 sets SCTLR_EL1.UCI, as the G Pure's eMMC DMA relies on too.
#[allow(dead_code)]
fn civac(va: usize, len: usize) {
    #[cfg(target_arch = "aarch64")]
    {
        let mut a = va & !(LINE - 1);
        while a < va + len {
            unsafe { core::arch::asm!("dc civac, {}", in(reg) a, options(nostack, preserves_flags)) };
            a += LINE;
        }
    }
    let _ = (va, len);
    barrier();
}

/// In the daily system the run buffer is cacheable (fogona_supervisor.h maps
/// it so). Before a read the buffer's lines are cleaned and invalidated, so
/// no dirty line can be written over the controller's data; after it,
/// invalidated again, so no line the CPU fetched meanwhile hides what came
/// in. Then a plain memory copy, at memory speed: the old aligned 8-byte
/// device loads held reads to about 29 MB/s.
#[cfg(not(fogona_backup))]
fn copy_from_device(from: usize, out: &mut [u8]) {
    civac(from, out.len());
    let run = unsafe { core::slice::from_raw_parts(from as *const u8, out.len()) };
    out.copy_from_slice(run);
}
#[cfg(not(fogona_backup))]
fn before_read(at: usize, len: usize) {
    civac(at, len);
}
/// A write's data is cleaned to memory before the controller reads it.
#[cfg(not(fogona_backup))]
fn copy_to_device(data: &[u8], to: usize) {
    let run = unsafe { core::slice::from_raw_parts_mut(to as *mut u8, data.len()) };
    run.copy_from_slice(data);
    civac(to, data.len());
}

/// The backup tool reaches the buffer by its physical address, possibly as
/// device memory: aligned 8-byte accesses only, no gathering by memcpy.
#[cfg(fogona_backup)]
fn copy_from_device(from: usize, out: &mut [u8]) {
    for (k, chunk) in out.chunks_exact_mut(8).enumerate() {
        let v = unsafe { read_volatile((from + 8 * k) as *const u64) };
        chunk.copy_from_slice(&v.to_le_bytes());
    }
    barrier();
}
#[cfg(fogona_backup)]
fn before_read(_: usize, _: usize) {}
#[cfg(fogona_backup)]
fn copy_to_device(data: &[u8], to: usize) {
    for (k, chunk) in data.chunks_exact(8).enumerate() {
        let v = u64::from_le_bytes(chunk.try_into().unwrap());
        unsafe { write_volatile((to + 8 * k) as *mut u64, v) };
    }
    barrier();
}
