//! Exercise the production slot marker at each persistent write boundary.
#[path = "../../../targets/moto-g-play-2024/slot_health.rs"]
mod slot_health;
pub use slot_health::BootSlot;
use crate::journal::{crc32, Sector};
use std::collections::BTreeMap;

#[derive(Clone, Default)]
struct Disk {
    sectors: BTreeMap<u64, Sector>,
    writes: Vec<u64>,
    budget: usize,
}
impl slot_health::Media for Disk {
    fn get(&mut self, sector: u64) -> Result<Sector, ()> {
        self.sectors.get(&sector).copied().ok_or(())
    }
    fn save(&mut self, sector: u64, data: &Sector) -> Result<(), ()> {
        self.budget = self.budget.checked_sub(1).ok_or(())?;
        self.sectors.insert(sector, *data);
        self.writes.push(sector);
        Ok(())
    }
}
fn fixture() -> (Disk, [u8; 40]) {
    let mut disk = Disk {
        budget: 4,
        ..Disk::default()
    };
    let mut entry = [0; 512];
    entry[..16].fill(1);
    entry[32..40].copy_from_slice(&8u64.to_le_bytes());
    entry[40..48].copy_from_slice(&20u64.to_le_bytes());
    entry[54] = 4;
    entry[56..68].copy_from_slice(b"b\0o\0o\0t\0_\0b\0");
    for (at, peer, table) in [(1u64, 63u64, 2u64), (63, 1, 62)] {
        let mut h = [0; 512];
        h[..8].copy_from_slice(b"EFI PART");
        for (off, value) in [
            (8, 0x10000u32),
            (12, 92),
            (80, 4),
            (84, 128),
            (88, crc32(&entry)),
        ] {
            h[off..off + 4].copy_from_slice(&value.to_le_bytes());
        }
        for (off, value) in [(24, at), (32, peer), (40, 3), (48, 61), (72, table)] {
            h[off..off + 8].copy_from_slice(&value.to_le_bytes());
        }
        h[56..72].fill(3);
        let crc = crc32(&h[..92]);
        h[16..20].copy_from_slice(&crc.to_le_bytes());
        disk.sectors.insert(at * 8, h);
        disk.sectors.insert(table * 8, entry);
    }
    let mut android = [0; 512];
    android[..8].copy_from_slice(b"ANDROID!");
    android[40] = 4;
    disk.sectors.insert(64, android);
    let mut image = [0; 512];
    let mut stamp = [7; 40];
    stamp[..8].copy_from_slice(b"FGIMAGE1");
    image[56..60].copy_from_slice(b"ARM\x64");
    image[64..104].copy_from_slice(&stamp);
    disk.sectors.insert(72, image);
    (disk, stamp)
}
#[test]
fn interrupted_mark_repairs_both_copies_and_stops_writing() {
    let (disk, stamp) = fixture();
    let mut complete = disk.clone();
    assert_eq!(slot_health::mark(&mut complete, 64, &stamp), Ok(true));
    assert_eq!(complete.writes, [62 * 8, 63 * 8, 2 * 8, 8]);
    assert_eq!(slot_health::mark(&mut complete, 64, &stamp), Ok(false));
    for cut in 0..4 {
        let mut interrupted = disk.clone();
        interrupted.budget = cut;
        assert_eq!(slot_health::mark(&mut interrupted, 64, &stamp), Err(()));
        interrupted.budget = 4;
        assert_eq!(slot_health::mark(&mut interrupted, 64, &stamp), Ok(true));
        assert_eq!(interrupted.sectors, complete.sectors);
    }
}
#[test]
fn refuse_a_different_image_or_divergent_metadata() {
    let (mut disk, stamp) = fixture();
    let mut other = stamp;
    other[8] ^= 1;
    assert_eq!(slot_health::mark(&mut disk, 64, &other), Err(()));
    disk.sectors.get_mut(&16).unwrap()[0] ^= 1;
    assert_eq!(slot_health::mark(&mut disk, 64, &stamp), Err(()));
    assert!(disk.writes.is_empty());
}

/// Build a valid Android boot v4 + ARM64 + FGIMAGE1 image head (`sector0` and `kernel_head` at sector 8).
fn v4_head(kernel_size: u32, stamp_seed: u8) -> (Sector, Sector, [u8; 40]) {
    let mut s0 = [0u8; 512];
    s0[..8].copy_from_slice(b"ANDROID!");
    s0[8..12].copy_from_slice(&kernel_size.to_le_bytes());
    s0[12..16].copy_from_slice(&0u32.to_le_bytes());
    s0[20..24].copy_from_slice(&1584u32.to_le_bytes());
    s0[40..44].copy_from_slice(&4u32.to_le_bytes());
    let mut s8 = [0u8; 512];
    let mut stamp = [stamp_seed; 40];
    stamp[..8].copy_from_slice(b"FGIMAGE1");
    s8[56..60].copy_from_slice(b"ARM\x64");
    s8[64..104].copy_from_slice(&stamp);
    (s0, s8, stamp)
}

fn make_v4_image(sectors: usize, stamp_seed: u8) -> (Vec<u8>, [u8; 40]) {
    assert!(sectors >= 10);
    let kernel_size = ((sectors - 8) * 512) as u32;
    let (s0, s8, stamp) = v4_head(kernel_size, stamp_seed);
    let mut img = vec![0u8; sectors * 512];
    img[..512].copy_from_slice(&s0);
    img[8 * 512..9 * 512].copy_from_slice(&s8);
    for (i, b) in img[9 * 512..].iter_mut().enumerate() {
        *b = stamp_seed.wrapping_add(i as u8);
    }
    (img, stamp)
}

fn magic_sector(magic: slot_health::PartMagic) -> Sector {
    let mut s = [0u8; 512];
    match magic {
        slot_health::PartMagic::Elf => s[..4].copy_from_slice(b"\x7fELF"),
        slot_health::PartMagic::Dtbo => s[..4].copy_from_slice(b"\xd7\xb7\xab\x1e"),
        slot_health::PartMagic::VendorBoot => s[..8].copy_from_slice(b"VNDRBOOT"),
        slot_health::PartMagic::Android => s[..8].copy_from_slice(b"ANDROID!"),
        slot_health::PartMagic::Vbmeta => s[..4].copy_from_slice(b"AVB0"),
    }
    s
}

fn active_guid_for(index: usize) -> [u8; 16] {
    let mut g = [0x20u8; 16];
    g[0] = 0x10 + (index as u8);
    g[15] = 0xa0 + (index as u8);
    g
}

fn encode_utf16_name(dst: &mut [u8], name: &str) {
    dst.fill(0);
    for (i, b) in name.bytes().enumerate() {
        dst[i * 2] = b;
        dst[i * 2 + 1] = 0;
    }
}

/// Partition descriptor for building realistic multi-entry GPT LUN fixtures.
struct PartSpec<'a> {
    name: &'a str,
    guid: [u8; 16],
    first_blk: u64,
    last_blk: u64,
    attr: u8,
}

/// Build a 4 KiB-block UFS LUN with primary & backup GPT (supporting up to 32 entries across 8 sectors).
fn build_gpt_lun(capacity: u32, parts: &[PartSpec<'_>]) -> Disk {
    let mut disk = Disk {
        budget: 100_000,
        ..Disk::default()
    };
    let count: u32 = 32; // 32 * 128 = 4096 bytes = 1 UFS block = 8 sectors
    assert!(parts.len() <= count as usize);
    let mut entries = [0u8; 4096];
    for (idx, p) in parts.iter().enumerate() {
        let e = &mut entries[idx * 128..(idx + 1) * 128];
        e[..16].copy_from_slice(&p.guid);
        e[16] = 0x80 + idx as u8;
        e[32..40].copy_from_slice(&p.first_blk.to_le_bytes());
        e[40..48].copy_from_slice(&p.last_blk.to_le_bytes());
        e[54] = p.attr;
        encode_utf16_name(&mut e[56..128], p.name);
    }
    let e_crc = crc32(&entries);
    let last = u64::from(capacity - 1);
    let first_usable = 3u64;
    let last_usable = last - 2;
    for (at, peer, table) in [(1u64, last, 2u64), (last, 1, last - 1)] {
        let mut h = [0u8; 512];
        h[..8].copy_from_slice(b"EFI PART");
        for (off, value) in [
            (8, 0x10000u32),
            (12, 92),
            (80, count),
            (84, 128),
            (88, e_crc),
        ] {
            h[off..off + 4].copy_from_slice(&value.to_le_bytes());
        }
        for (off, value) in [
            (24, at),
            (32, peer),
            (40, first_usable),
            (48, last_usable),
            (72, table),
        ] {
            h[off..off + 8].copy_from_slice(&value.to_le_bytes());
        }
        h[56..72].fill(3);
        let h_crc = crc32(&h[..92]);
        h[16..20].copy_from_slice(&h_crc.to_le_bytes());
        disk.sectors.insert(at * 8, h);
        for (sec_i, chunk) in entries.chunks_exact(512).enumerate() {
            disk.sectors.insert(table * 8 + sec_i as u64, chunk.try_into().unwrap());
        }
    }
    disk
}

/// Build an XBL LUN (LUN 1 for A, LUN 2 for B) with `xbl_{a,b}` and `xbl_config_{a,b}`.
fn build_xbl_lun(slot: slot_health::BootSlot, populated: bool) -> (Disk, u32) {
    let suf = match slot {
        slot_health::BootSlot::A => "a",
        slot_health::BootSlot::B => "b",
    };
    let cap = 32u32;
    let names: Vec<String> = slot_health::REQUIRED_XBL_PARTS
        .iter()
        .map(|(base, _)| format!("{base}_{suf}"))
        .collect();
    let specs: Vec<PartSpec<'_>> = names
        .iter()
        .enumerate()
        .map(|(i, n)| PartSpec {
            name: n,
            guid: active_guid_for(i),
            first_blk: 4 + (i as u64) * 4,
            last_blk: 7 + (i as u64) * 4,
            attr: 0,
        })
        .collect();
    let mut disk = build_gpt_lun(cap, &specs);
    for (i, &(_, magic)) in slot_health::REQUIRED_XBL_PARTS.iter().enumerate() {
        let blk = 4 + (i as u64) * 4;
        disk.sectors.insert(blk * 8, if populated { magic_sector(magic) } else { [0u8; 512] });
    }
    (disk, cap)
}

/// Build a Boot LUN (LUN 3 for A, LUN 5 for B) with all required firmware partitions + `boot_{a,b}`.
fn build_boot_lun(
    slot: slot_health::BootSlot,
    boot_attr: u8,
    use_inactive_guids: bool,
    firmware_populated: bool,
    stamp_seed: u8,
) -> (Disk, u32, [u8; 40], u64) {
    let suf = match slot {
        slot_health::BootSlot::A => "a",
        slot_health::BootSlot::B => "b",
    };
    let cap = 128u32;
    let mut names: Vec<String> = slot_health::REQUIRED_BOOT_LUN_PARTS
        .iter()
        .map(|(base, _)| format!("{base}_{suf}"))
        .collect();
    names.push(format!("boot_{suf}"));

    let mut specs = Vec::new();
    let mut next_blk = 4u64;
    for (i, n) in names.iter().enumerate() {
        let is_boot = i == names.len() - 1;
        let len_blks = if is_boot { 32u64 } else { 2u64 }; // 32 * 8 = 256 sectors for boot_{a,b}
        let guid = if use_inactive_guids {
            slot_health::INACTIVE_TYPE_GUID
        } else {
            active_guid_for(i)
        };
        specs.push(PartSpec {
            name: n,
            guid,
            first_blk: next_blk,
            last_blk: next_blk + len_blks - 1,
            attr: if is_boot { boot_attr } else { 0 },
        });
        next_blk += len_blks;
    }
    let boot_start_blk = specs.last().unwrap().first_blk;
    let mut disk = build_gpt_lun(cap, &specs);
    for (i, &(_, magic)) in slot_health::REQUIRED_BOOT_LUN_PARTS.iter().enumerate() {
        let blk = specs[i].first_blk;
        disk.sectors.insert(blk * 8, if firmware_populated { magic_sector(magic) } else { [0u8; 512] });
    }
    let (s0, s8, stamp) = v4_head(4096, stamp_seed);
    disk.sectors.insert(boot_start_blk * 8, s0);
    disk.sectors.insert(boot_start_blk * 8 + 8, s8);
    (disk, cap, stamp, boot_start_blk * 8)
}

/// Complete multi-LUN Fogona UFS test device (LUNs 1, 2, 3, 5 + `bBootLunEn`).
#[derive(Clone)]
pub struct FogonaUfs {
    lun1: Disk,
    cap1: u32,
    lun2: Disk,
    cap2: u32,
    lun3: Disk,
    cap3: u32,
    lun5: Disk,
    cap5: u32,
    boot_lun_en: u8,
    flushes: u32,
    pub running: slot_health::BootSlot,
    target_first_sector: u64,
    /// The running image's, as the loader hands it to Storage.
    stamp: [u8; 40],
    /// `set_boot_lun_en` fails.
    lun_stuck: bool,
    /// The power goes after so many writes, to whatever LUN and to `bBootLunEn` too.
    power: usize,
    /// Nothing can be read of this slot's LUN just now.
    pub blind: Option<slot_health::BootSlot>,
}

impl FogonaUfs {
    pub fn new(running: slot_health::BootSlot, stamp_a: u8, stamp_b: u8) -> (Self, [u8; 40], [u8; 40]) {
        let (lun1, cap1) = build_xbl_lun(slot_health::BootSlot::A, true);
        let (lun2, cap2) = build_xbl_lun(slot_health::BootSlot::B, true);
        let (a_attr, a_inact, b_attr, b_inact) = match running {
            slot_health::BootSlot::A => (0x47u8, false, 0x42u8, true),
            slot_health::BootSlot::B => (0x42u8, true, 0x47u8, false),
        };
        let (lun3, cap3, sa, first_a) = build_boot_lun(slot_health::BootSlot::A, a_attr, a_inact, true, stamp_a);
        let (lun5, cap5, sb, first_b) = build_boot_lun(slot_health::BootSlot::B, b_attr, b_inact, true, stamp_b);
        let target_first = match running {
            slot_health::BootSlot::A => first_b,
            slot_health::BootSlot::B => first_a,
        };
        let dev = Self {
            lun1,
            cap1,
            lun2,
            cap2,
            lun3,
            cap3,
            lun5,
            cap5,
            boot_lun_en: running.ufs_boot_lun_en(),
            flushes: 0,
            running,
            target_first_sector: target_first,
            stamp: if running == slot_health::BootSlot::A { sa } else { sb },
            lun_stuck: false,
            power: usize::MAX,
            blind: None,
        };
        (dev, sa, sb)
    }
    fn lun_mut(&mut self, lun: u8) -> Option<(&mut Disk, u32)> {
        match lun {
            slot_health::XBL_A_LUN => Some((&mut self.lun1, self.cap1)),
            slot_health::XBL_B_LUN => Some((&mut self.lun2, self.cap2)),
            slot_health::BOOT_A_LUN => Some((&mut self.lun3, self.cap3)),
            slot_health::BOOT_B_LUN => Some((&mut self.lun5, self.cap5)),
            _ => None,
        }
    }
    fn boot_guid(&self, slot: slot_health::BootSlot) -> [u8; 16] {
        let disk = match slot {
            slot_health::BootSlot::A => &self.lun3,
            slot_health::BootSlot::B => &self.lun5,
        };
        let idx = slot_health::REQUIRED_BOOT_LUN_PARTS.len();
        let sector = &disk.sectors[&(16 + (idx / 4) as u64)];
        let offset = (idx % 4) * 128;
        sector[offset..offset + 16].try_into().unwrap()
    }
    pub fn open_ab(&mut self, stamp: &[u8; 40]) -> Result<slot_health::AbSlotInfo, ()> {
        let info = slot_health::detect_running_slot_luns(self, stamp)?;
        slot_health::verify_slot_firmware_luns(self, info.target.slot).map_err(|_| ())?;
        self.running = info.running.slot;
        self.target_first_sector = info.target.first_sector;
        self.stamp = *stamp;
        Ok(info)
    }
    fn clear_writes(&mut self) {
        self.lun1.writes.clear();
        self.lun2.writes.clear();
        self.lun3.writes.clear();
        self.lun5.writes.clear();
    }
}

impl slot_health::LunMedia for FogonaUfs {
    fn with_lun<T>(&mut self, lun: u8, f: impl FnOnce(&mut dyn slot_health::Media, u32) -> Result<T, ()>) -> Result<T, ()> {
        if self.blind.is_some_and(|slot| slot.boot_lun() == lun) {
            return Err(());
        }
        let mut power = self.power;
        let (d, cap) = self.lun_mut(lun).ok_or(())?;
        let done = f(&mut Powered(d, &mut power), cap);
        self.power = power;
        done
    }
}

struct Powered<'a>(&'a mut Disk, &'a mut usize);
impl slot_health::Media for Powered<'_> {
    fn get(&mut self, sector: u64) -> Result<Sector, ()> {
        self.0.get(sector)
    }
    fn save(&mut self, sector: u64, data: &Sector) -> Result<(), ()> {
        *self.1 = self.1.checked_sub(1).ok_or(())?;
        self.0.save(sector, data)
    }
}

impl slot_health::BootLun for FogonaUfs {
    fn set_boot_lun_en(&mut self, value: u8) -> Result<(), ()> {
        if self.lun_stuck {
            return Err(());
        }
        self.power = self.power.checked_sub(1).ok_or(())?;
        self.boot_lun_en = value;
        Ok(())
    }
}

impl super::slotwrite::FogonaSlotMedium for FogonaUfs {
    fn running_proven(&mut self) -> Result<bool, ()> {
        let running = self.running;
        let info = slot_health::LunMedia::with_lun(self, running.boot_lun(), |d, cap| slot_health::read_slot_state(d, cap, running))?;
        Ok(info.active && info.successful)
    }
    fn target_proven(&mut self) -> Result<bool, ()> {
        let target = self.running.other();
        let (d, cap) = self.lun_mut(target.boot_lun()).ok_or(())?;
        let info = slot_health::read_slot_state(d, cap, target)?;
        Ok(info.successful && !info.unbootable)
    }
    fn guard_target_unbootable(&mut self) -> Result<(), ()> {
        let target = self.running.other();
        let (d, cap) = self.lun_mut(target.boot_lun()).ok_or(())?;
        slot_health::guard_slot_unbootable(d, cap, target).map(|_| ())
    }
    fn switch_to_target(&mut self, as_try: bool) -> Result<(), ()> {
        let running = self.running;
        slot_health::switch_to_target(self, running, as_try)
    }
    fn running_try(&mut self) -> Result<bool, ()> {
        let (running, stamp) = (self.running, self.stamp);
        slot_health::is_try(self, running, &stamp)
    }
    fn keep_running(&mut self) -> Result<(), ()> {
        let (running, stamp) = (self.running, self.stamp);
        slot_health::mark_kept(self, running, &stamp)
    }
    fn write_target_run(&mut self, first: u32, buf: &[u8]) -> Result<(), ()> {
        let target = self.running.other();
        let base = self.target_first_sector + u64::from(first);
        let (d, _) = self.lun_mut(target.boot_lun()).ok_or(())?;
        for (k, chunk) in buf.chunks_exact(512).enumerate() {
            let s: Sector = chunk.try_into().unwrap();
            slot_health::Media::save(d, base + k as u64, &s)?;
        }
        Ok(())
    }
    fn read_target_run(&mut self, first: u32, buf: &mut [u8]) -> Result<(), ()> {
        let target = self.running.other();
        let base = self.target_first_sector + u64::from(first);
        let (d, _) = self.lun_mut(target.boot_lun()).ok_or(())?;
        for (k, chunk) in buf.chunks_exact_mut(512).enumerate() {
            let s = d.sectors.get(&(base + k as u64)).copied().unwrap_or([0; 512]);
            chunk.copy_from_slice(&s);
        }
        Ok(())
    }
    fn flush_target(&mut self) -> Result<(), ()> {
        self.flushes += 1;
        Ok(())
    }
    fn validate_head(&self, sector0: &Sector, kernel_head: &Sector) -> Result<(), ()> {
        slot_health::validate_v4_image_head(sector0, kernel_head).map(|_| ())
    }
}

#[test]
fn detect_running_slot_identifies_a_or_b_and_refuses_ram_trial_or_dual_active() {
    use slot_health::{detect_running_slot, validate_v4_image_head, BootSlot};

    // 1. Active A on LUN 3 with matching FGIMAGE1 stamp -> running=A, target=B.
    let (mut dev_a, stamp_a, stamp_b) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    let ab = detect_running_slot(&mut dev_a.lun3, dev_a.cap3, &mut dev_a.lun5, dev_a.cap5, &stamp_a)
        .expect("detects active A");
    assert_eq!((ab.running.slot, ab.target.slot), (BootSlot::A, BootSlot::B));
    assert!(ab.running.active && ab.running.successful && !ab.running.trial);
    assert_eq!(ab.target.sectors, 32 * 8);

    // 2. Active B on LUN 5 with matching FGIMAGE1 stamp -> running=B, target=A.
    let (mut dev_b, _, stamp_b2) = FogonaUfs::new(BootSlot::B, 0x11, 0x33);
    let ba = detect_running_slot(&mut dev_b.lun3, dev_b.cap3, &mut dev_b.lun5, dev_b.cap5, &stamp_b2)
        .expect("detects active B");
    assert_eq!((ba.running.slot, ba.target.slot), (BootSlot::B, BootSlot::A));
    assert!(ba.running.active && ba.running.successful && !ba.running.trial);

    // The slot an update switched to is on trial until it is marked; an image
    // that is not the one in the active slot is never said to be.
    let (mut dev_t, t_a, t_b) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    slot_health::switch_active_slot_luns(&mut dev_t, BootSlot::A, false).unwrap();
    let trial = |d: &mut FogonaUfs, stamp: &[u8; 40]| slot_health::detect_running_slot_luns(d, stamp).map(|s| s.running.trial);
    assert_eq!(trial(&mut dev_t, &t_b), Ok(true));
    assert_eq!(trial(&mut dev_t, &t_a), Err(()));
    let cap = dev_t.cap5;
    slot_health::mark(&mut dev_t.lun5, cap, &t_b).unwrap();
    assert_eq!(trial(&mut dev_t, &t_b), Ok(false));

    // 3. RAM `fastboot boot` trial (mismatched stamp or stamp of inactive slot) -> refused with 0 writes.
    let mut ram_stamp = stamp_a;
    ram_stamp[8] ^= 0xff;
    dev_a.clear_writes();
    assert_eq!(detect_running_slot(&mut dev_a.lun3, dev_a.cap3, &mut dev_a.lun5, dev_a.cap5, &ram_stamp), Err(()));
    assert_eq!(detect_running_slot(&mut dev_a.lun3, dev_a.cap3, &mut dev_a.lun5, dev_a.cap5, &stamp_b), Err(()));
    assert!(dev_a.lun3.writes.is_empty() && dev_a.lun5.writes.is_empty());

    // 4. Ambiguous dual-active GPT state (both A and B marked active) -> refused!
    let (mut lun3_both, cap3, sa_both, _) = build_boot_lun(BootSlot::A, 0x47, false, true, 0x44);
    let (mut lun5_both, cap5, _, _) = build_boot_lun(BootSlot::B, 0x47, false, true, 0x55);
    assert_eq!(detect_running_slot(&mut lun3_both, cap3, &mut lun5_both, cap5, &sa_both), Err(()));

    // 5. validate_v4_image_head checks Android boot v4 + ARM64 + FGIMAGE1 exact fields.
    let (s0, s8, _) = v4_head(4096, 0x7a);
    assert_eq!(validate_v4_image_head(&s0, &s8), Ok(4096));
    let mut bad_magic = s0;
    bad_magic[7] = b'?';
    assert_eq!(validate_v4_image_head(&bad_magic, &s8), Err(()));
    let mut v2 = s0;
    v2[40..44].copy_from_slice(&2u32.to_le_bytes());
    assert_eq!(validate_v4_image_head(&v2, &s8), Err(()));
    let mut bad_hsz = s0;
    bad_hsz[20..24].copy_from_slice(&1660u32.to_le_bytes());
    assert_eq!(validate_v4_image_head(&bad_hsz, &s8), Err(()));
    let mut ramdisk = s0;
    ramdisk[12..16].copy_from_slice(&4096u32.to_le_bytes());
    assert_eq!(validate_v4_image_head(&ramdisk, &s8), Ok(4096));
    let mut ramdisk_max = s0;
    ramdisk_max[12..16].copy_from_slice(&((96 * 1024 * 1024) - 12288u32).to_le_bytes());
    assert_eq!(validate_v4_image_head(&ramdisk_max, &s8), Ok(4096));
    let mut ramdisk_over = s0;
    ramdisk_over[12..16].copy_from_slice(&((96 * 1024 * 1024) - 8192u32).to_le_bytes());
    assert_eq!(validate_v4_image_head(&ramdisk_over, &s8), Err(()));
    let mut ramdisk_wrap = s0;
    ramdisk_wrap[12..16].copy_from_slice(&u32::MAX.to_le_bytes());
    assert_eq!(validate_v4_image_head(&ramdisk_wrap, &s8), Err(()));
    let mut tiny = s0;
    tiny[8..12].copy_from_slice(&100u32.to_le_bytes());
    assert_eq!(validate_v4_image_head(&tiny, &s8), Err(()));
    let mut no_arm64 = s8;
    no_arm64[56..60].copy_from_slice(b"ARM\x32");
    assert_eq!(validate_v4_image_head(&s0, &no_arm64), Err(()));
    let mut no_fg = s8;
    no_fg[64..72].copy_from_slice(b"NOTIMAGE");
    assert_eq!(validate_v4_image_head(&s0, &no_fg), Err(()));
    let mut zero_digest = s8;
    zero_digest[72..104].fill(0);
    assert_eq!(validate_v4_image_head(&s0, &zero_digest), Err(()));
}

#[test]
fn verify_slot_firmware_gate_blocks_missing_zeroed_or_corrupt_firmware_both_directions() {
    use slot_health::{
        verify_slot_firmware, verify_slot_firmware_luns, BootSlot, FirmwareCheckError,
        REQUIRED_BOOT_LUN_PARTS, REQUIRED_XBL_PARTS,
    };

    for target in [BootSlot::B, BootSlot::A] {
        // Populated target passes both direct and multi-LUN verification.
        let (mut dev, _, _) = FogonaUfs::new(target.other(), 0x11, 0x22);
        assert_eq!(verify_slot_firmware_luns(&mut dev, target), Ok(()));

        // Zeroed/bad magic on EACH of the 2 XBL partitions is deterministically rejected.
        for (idx, &(base_name, _)) in REQUIRED_XBL_PARTS.iter().enumerate() {
            let (mut xbl, xcap) = build_xbl_lun(target, true);
            let (mut boot, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
            let first_sec = (4 + (idx as u64) * 4) * 8;
            xbl.sectors.insert(first_sec, [0u8; 512]);
            assert_eq!(
                verify_slot_firmware(&mut xbl, xcap, &mut boot, bcap, target),
                Err(FirmwareCheckError::BadMagic(base_name)),
                "target={target:?} xbl part={base_name}"
            );
        }

        // Zeroed/bad magic on EACH of the Boot LUN firmware/ABL-chain partitions is rejected.
        for (idx, &(base_name, _)) in REQUIRED_BOOT_LUN_PARTS.iter().enumerate() {
            let (mut xbl, xcap) = build_xbl_lun(target, true);
            let (mut boot, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
            let first_sec = (4 + (idx as u64) * 2) * 8;
            boot.sectors.insert(first_sec, [0u8; 512]);
            assert_eq!(
                verify_slot_firmware(&mut xbl, xcap, &mut boot, bcap, target),
                Err(FirmwareCheckError::BadMagic(base_name)),
                "target={target:?} boot-lun part={base_name}"
            );
        }

        // Factory-unpopulated slot (all firmware zeroed) fails immediately at xbl.
        let (mut xbl_empty, xcap) = build_xbl_lun(target, false);
        let (mut boot_empty, bcap, _, _) = build_boot_lun(target, 0x80, true, false, 0x22);
        assert_eq!(
            verify_slot_firmware(&mut xbl_empty, xcap, &mut boot_empty, bcap, target),
            Err(FirmwareCheckError::BadMagic("xbl"))
        );
        // Unreadable partition sector fails closed with ReadFailed("xbl").
        xbl_empty.sectors.remove(&(4 * 8));
        assert_eq!(
            verify_slot_firmware(&mut xbl_empty, xcap, &mut boot_empty, bcap, target),
            Err(FirmwareCheckError::ReadFailed("xbl"))
        );

        // Missing partition in XBL GPT -> MissingPartition("xbl_config").
        let suf = if target == BootSlot::A { "a" } else { "b" };
        let only_xbl_name = format!("xbl_{suf}");
        let mut xbl_missing = build_gpt_lun(
            32,
            &[PartSpec { name: &only_xbl_name, guid: active_guid_for(0), first_blk: 4, last_blk: 7, attr: 0 }],
        );
        xbl_missing.sectors.insert(4 * 8, magic_sector(slot_health::PartMagic::Elf));
        let (mut boot_ok, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
        assert_eq!(
            verify_slot_firmware(&mut xbl_missing, 32, &mut boot_ok, bcap, target),
            Err(FirmwareCheckError::MissingPartition("xbl_config"))
        );

        // Missing partition in Boot LUN GPT -> MissingPartition("tz").
        let boot_only_name = format!("boot_{suf}");
        let mut boot_missing = build_gpt_lun(
            128,
            &[PartSpec { name: &boot_only_name, guid: active_guid_for(0), first_blk: 4, last_blk: 35, attr: 0x80 }],
        );
        let (mut xbl_ok, xcap) = build_xbl_lun(target, true);
        assert_eq!(
            verify_slot_firmware(&mut xbl_ok, xcap, &mut boot_missing, 128, target),
            Err(FirmwareCheckError::MissingPartition("tz"))
        );

        // Corrupt XBL GPT or Boot LUN GPT header -> XblGptInvalid / BootGptInvalid.
        let (mut xbl_bad, xcap) = build_xbl_lun(target, true);
        let (mut boot_ok, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
        xbl_bad.sectors.get_mut(&8).unwrap()[0] = b'X';
        assert_eq!(
            verify_slot_firmware(&mut xbl_bad, xcap, &mut boot_ok, bcap, target),
            Err(FirmwareCheckError::XblGptInvalid)
        );
        let (mut xbl_ok, xcap) = build_xbl_lun(target, true);
        let (mut boot_bad, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
        boot_bad.sectors.get_mut(&8).unwrap()[0] = b'X';
        assert_eq!(
            verify_slot_firmware(&mut xbl_ok, xcap, &mut boot_bad, bcap, target),
            Err(FirmwareCheckError::BootGptInvalid)
        );
    }
}

/// Change both GPT tables and their CRCs so these cases test partition semantics,
/// independently of the table-corruption gate.
fn edit_boot_gpt_entry(disk: &mut Disk, capacity: u32, index: usize, edit: impl Fn(&mut [u8])) {
    for (table, header) in [(16u64, 8u64), ((u64::from(capacity) - 2) * 8, (u64::from(capacity) - 1) * 8)] {
        let mut entries = [0u8; 4096];
        for i in 0..8usize {
            entries[i * 512..(i + 1) * 512].copy_from_slice(&disk.sectors[&(table + i as u64)]);
        }
        edit(&mut entries[index * 128..(index + 1) * 128]);
        for (i, sector) in entries.chunks_exact(512).enumerate() {
            disk.sectors.insert(table + i as u64, sector.try_into().unwrap());
        }
        let h = disk.sectors.get_mut(&header).unwrap();
        h[88..92].copy_from_slice(&crc32(&entries).to_le_bytes());
        h[16..20].fill(0);
        let checksum = crc32(&h[..92]);
        h[16..20].copy_from_slice(&checksum.to_le_bytes());
    }
}

#[test]
fn fogona_incident_headers_fail_closed_individually_without_writes() {
    use slot_health::{verify_slot_firmware, BootSlot, FirmwareCheckError};
    // Explicit names preserve the regression if the production requirement list changes.
    for target in [BootSlot::A, BootSlot::B] {
        for name in ["vbmeta_system", "recovery", "init_boot"] {
            let index = slot_health::REQUIRED_BOOT_LUN_PARTS.iter()
                .position(|(required, _)| *required == name).expect("incident header must remain required");
            let first_sector = (4 + index as u64 * 2) * 8;
            for fault in ["absent", "unreadable", "partial", "wrong-slot", "out-of-bounds"] {
                let (mut xbl, xcap) = build_xbl_lun(target, true);
                let (mut boot, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
                let expected = match fault {
                    "absent" => {
                        edit_boot_gpt_entry(&mut boot, bcap, index, |entry| entry.fill(0));
                        FirmwareCheckError::MissingPartition(name)
                    }
                    "unreadable" => {
                        boot.sectors.remove(&first_sector);
                        FirmwareCheckError::ReadFailed(name)
                    }
                    "partial" => {
                        // A prefix of an interrupted first-sector write must not count as a header.
                        boot.sectors.get_mut(&first_sector).unwrap()[3..].fill(0);
                        FirmwareCheckError::BadMagic(name)
                    }
                    "wrong-slot" => {
                        let wrong = format!("{name}_{}", if target == BootSlot::A { "b" } else { "a" });
                        edit_boot_gpt_entry(&mut boot, bcap, index, |entry| encode_utf16_name(&mut entry[56..128], &wrong));
                        FirmwareCheckError::MissingPartition(name)
                    }
                    "out-of-bounds" => {
                        edit_boot_gpt_entry(&mut boot, bcap, index, |entry| {
                            entry[32..40].copy_from_slice(&u64::from(bcap).to_le_bytes());
                            entry[40..48].copy_from_slice(&u64::from(bcap).to_le_bytes());
                        });
                        FirmwareCheckError::MissingPartition(name)
                    }
                    _ => unreachable!(),
                };
                let xbl_before = xbl.sectors.clone();
                let boot_before = boot.sectors.clone();
                assert_eq!(verify_slot_firmware(&mut xbl, xcap, &mut boot, bcap, target), Err(expected),
                    "target={target:?} partition={name} fault={fault}");
                assert!(xbl.writes.is_empty() && boot.writes.is_empty());
                assert_eq!(xbl.sectors, xbl_before);
                assert_eq!(boot.sectors, boot_before);
            }
        }
    }
}

#[test]
fn fogona_firmware_gate_refuses_crc_valid_overlapping_partitions_without_writes() {
    use slot_health::{verify_slot_firmware, BootSlot};
    for target in [BootSlot::A, BootSlot::B] {
        // Aliasing matching header types used to bypass first-sector verification.
        for (moved_name, alias_name) in [("rpm", "tz"), ("init_boot", "recovery")] {
            let index = |name| slot_health::REQUIRED_BOOT_LUN_PARTS.iter()
                .position(|(required, _)| *required == name).unwrap();
            let (mut xbl, xcap) = build_xbl_lun(target, true);
            let (mut boot, bcap, _, _) = build_boot_lun(target, 0x80, true, true, 0x22);
            let aliased_start = 4 + index(alias_name) as u64 * 2;
            edit_boot_gpt_entry(&mut boot, bcap, index(moved_name), |entry| {
                entry[32..40].copy_from_slice(&aliased_start.to_le_bytes());
                entry[40..48].copy_from_slice(&(aliased_start + 1).to_le_bytes());
            });
            let before = boot.sectors.clone();
            assert!(verify_slot_firmware(&mut xbl, xcap, &mut boot, bcap, target).is_err(),
                "target={target:?} {moved_name} aliases {alias_name}");
            assert!(xbl.writes.is_empty() && boot.writes.is_empty());
            assert_eq!(boot.sectors, before);
        }
    }
}

#[test]
fn fogona_firmware_map_requires_matching_gpt_copies_and_reports_native_blocks() {
    use slot_health::{firmware_map, BootSlot};
    for target in [BootSlot::A, BootSlot::B] {
        let (disk, cap, _, boot_sector) = build_boot_lun(target, 0x80, true, true, 0x22);
        let mut healthy = disk.clone();
        let map = firmware_map(&mut healthy, cap, target, false).unwrap();
        let boot = map.iter().flatten().find(|p| p.name == "boot").unwrap();
        assert_eq!(u64::from(boot.first) * 8, boot_sector);
        assert_eq!(boot.blocks, 32);
        assert_eq!(boot.attr, 0x80);
        let init = map.iter().flatten().find(|p| p.name == "init_boot").unwrap();
        assert_eq!(init.blocks, 2);
        assert_eq!(init.attr, 0);
        assert!(healthy.writes.is_empty());

        // Both headers remain CRC valid while one table points to a different extent.
        let index = slot_health::REQUIRED_BOOT_LUN_PARTS.len() - 1;
        for altered_copy in ["primary", "backup"] {
            let mut changed = disk.clone();
            edit_boot_gpt_entry(&mut changed, cap, index, |entry| {
                entry[32..40].copy_from_slice(&90u64.to_le_bytes());
                entry[40..48].copy_from_slice(&91u64.to_le_bytes());
            });
            let (table, header) = if altered_copy == "backup" { (16, 8) }
                else { ((u64::from(cap) - 2) * 8, (u64::from(cap) - 1) * 8) };
            for sector in table..table + 8 { changed.sectors.insert(sector, disk.sectors[&sector]); }
            changed.sectors.insert(header, disk.sectors[&header]);
            assert!(firmware_map(&mut changed, cap, target, false).is_err(), "{altered_copy} disagreement");
            assert!(changed.writes.is_empty());
        }
        // Matching table bytes with either stale table CRC must also fail closed.
        for header in [8, (u64::from(cap) - 1) * 8] {
            let mut stale_crc = disk.clone();
            let h = stale_crc.sectors.get_mut(&header).unwrap();
            h[88] ^= 1;
            h[16..20].fill(0);
            let checksum = crc32(&h[..92]);
            h[16..20].copy_from_slice(&checksum.to_le_bytes());
            assert!(firmware_map(&mut stale_crc, cap, target, false).is_err());
            assert!(stale_crc.writes.is_empty());
        }
        for (first, last) in [(0u64, 1u64), (100, 99), (u64::from(cap) - 2, u64::from(cap) - 2), (u64::MAX, u64::MAX)] {
            let mut bad = disk.clone();
            edit_boot_gpt_entry(&mut bad, cap, index, |entry| {
                entry[32..40].copy_from_slice(&first.to_le_bytes());
                entry[40..48].copy_from_slice(&last.to_le_bytes());
            });
            assert!(firmware_map(&mut bad, cap, target, false).is_err(), "bounds={first}..={last}");
            assert!(bad.writes.is_empty());
        }
    }
}

#[test]
fn fogona_ab_full_ping_pong_a_to_b_to_a_with_guid_swap_and_trial_lock() {
    use super::slotwrite::{sha256::Sha256, Error, FogonaAbUpdater};
    use slot_health::{
        mark, read_slot_attr, BootSlot, GptBootModel, FALLBACK_PRIORITY, INACTIVE_TYPE_GUID,
        TRIAL_ATTR, TRIAL_TRIES, UNBOOTABLE_ATTR,
    };

    let (mut dev, stamp_v1, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x09);
    let active_boot_guid = dev.boot_guid(BootSlot::A);
    assert_ne!(active_boot_guid, INACTIVE_TYPE_GUID);
    assert_eq!(dev.boot_guid(BootSlot::B), INACTIVE_TYPE_GUID);

    // RAM trial (`FogonaAbUpdater::new(None)`) refuses all writes and switches.
    let mut ram_u = FogonaAbUpdater::new(None);
    assert_eq!(ram_u.capacity(), 0);
    assert_eq!(ram_u.write_bytes(&mut dev, 0, &[0u8; 512]), Err(Error::Unavailable));

    // ---- Cycle 1: Proven Slot A (v1) -> Inactive Slot B (v2) ----
    let ab = dev.open_ab(&stamp_v1).expect("proven A opens A->B OTA");
    let mut u = FogonaAbUpdater::new(Some((ab.running.slot.index(), ab.target.sectors)));
    assert_eq!((u.running(), u.target(), u.capacity()), (Some(0), Some(1), ab.target.sectors));
    assert_eq!(u.proven(&mut dev), Ok(true));

    // Bad v4 head rejected BEFORE guarding B unbootable (0 writes on either LUN).
    dev.clear_writes();
    assert_eq!(
        u.write_bytes(&mut dev, 0, &[0xde; 10 * 512]),
        Err(Error::Metadata(super::slotwrite::slot::Error::Magic))
    );
    assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty());

    // Manifest is held in RAM until switch (0 LUN writes).
    let manifest_v2 = [0x4du8; 512];
    u.write_bytes(&mut dev, ab.target.sectors - 1, &manifest_v2).unwrap();
    assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty());
    assert_eq!(u.manifest(&mut dev), Ok(manifest_v2));

    // Stage v2 image into inactive B: B marked unbootable first; running A (LUN 3) has ZERO writes!
    let (v2_img, stamp_v2) = make_v4_image(16, 0x22);
    u.write_bytes(&mut dev, 0, &v2_img).unwrap();
    assert!(dev.lun3.writes.is_empty(), "running slot A must never be written during staging");
    assert_eq!(read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap().0, UNBOOTABLE_ATTR);

    // Read-back SHA-256 hash on B; wrong digest refused without switching.
    assert_eq!(u.hash(&mut dev, 0, 16), Ok(16));
    assert!(dev.lun3.writes.is_empty());
    let mut h = Sha256::new();
    h.update(&v2_img);
    let digest_v2 = h.finish();
    let mut wrong_d = digest_v2;
    wrong_d[0] ^= 1;
    assert_eq!(u.switch(&mut dev, 16, &wrong_d), Err(Error::Digest));
    assert_eq!(read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap().0, UNBOOTABLE_ATTR);

    // Switch A -> B: B armed as counted trial (`0x37`) + active Type GUIDs; A demoted to proven fallback + INACTIVE_TYPE_GUID; bBootLunEn=2.
    u.switch(&mut dev, 16, &digest_v2).unwrap();
    assert_eq!(dev.boot_lun_en, 2);
    let attr_b = read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap();
    let attr_a = read_slot_attr(&mut dev.lun3, dev.cap3, BootSlot::A).unwrap();
    assert_eq!(attr_b.0, TRIAL_ATTR);
    assert!(attr_a.successful() && !attr_a.active() && !attr_a.unbootable() && attr_a.priority() == FALLBACK_PRIORITY);
    assert_eq!(dev.boot_guid(BootSlot::B), active_boot_guid);
    assert_eq!(dev.boot_guid(BootSlot::A), INACTIVE_TYPE_GUID);
    assert_eq!(dev.lun5.sectors.get(&(ab.target.first_sector + u64::from(ab.target.sectors) - 1)), Some(&manifest_v2));

    // ABL boots trial B (tries 6 -> 5); during trial, writes & switch return Error::Trial!
    assert_eq!(GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5), Ok(Some(BootSlot::B)));
    assert_eq!(read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap().tries(), TRIAL_TRIES - 1);
    let trial_b = dev.open_ab(&stamp_v2).expect("trial B detected");
    assert_eq!(trial_b.running.slot, BootSlot::B);
    assert!(trial_b.running.trial && !trial_b.running.successful);
    let mut trial_u = FogonaAbUpdater::new(Some((trial_b.running.slot.index(), trial_b.target.sectors)));
    assert_eq!(trial_u.write_bytes(&mut dev, 0, &v2_img), Err(Error::Trial));

    // Healthy boot marks B successful; subsequent boots stay on B without spending tries.
    assert_eq!(mark(&mut dev.lun5, dev.cap5, &stamp_v2), Ok(true));
    assert_eq!(mark(&mut dev.lun5, dev.cap5, &stamp_v2), Ok(false));
    let tries_b = read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap().tries();
    for _ in 0..5 {
        assert_eq!(GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5), Ok(Some(BootSlot::B)));
    }
    assert_eq!(read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap().tries(), tries_b);

    // ---- Cycle 2 (Ping-Pong Return): Proven Slot B (v2) -> Inactive Slot A (v3) ----
    let ba = dev.open_ab(&stamp_v2).expect("proven B opens B->A OTA");
    assert_eq!((ba.running.slot, ba.target.slot), (BootSlot::B, BootSlot::A));
    let mut u2 = FogonaAbUpdater::new(Some((ba.running.slot.index(), ba.target.sectors)));
    assert_eq!((u2.running(), u2.target()), (Some(1), Some(0)));

    let (v3_img, stamp_v3) = make_v4_image(16, 0x33);
    let manifest_v3 = [0x5eu8; 512];
    dev.clear_writes();
    u2.write_bytes(&mut dev, ba.target.sectors - 1, &manifest_v3).unwrap();
    u2.write_bytes(&mut dev, 0, &v3_img).unwrap();
    assert!(dev.lun5.writes.is_empty(), "running slot B must never be written during B->A staging");
    assert_eq!(read_slot_attr(&mut dev.lun3, dev.cap3, BootSlot::A).unwrap().0, UNBOOTABLE_ATTR);
    assert_eq!(u2.hash(&mut dev, 0, 16), Ok(16));
    let mut h3 = Sha256::new();
    h3.update(&v3_img);
    let digest_v3 = h3.finish();
    u2.switch(&mut dev, 16, &digest_v3).unwrap();

    // A armed as trial with active GUIDs restored; B demoted to proven fallback + INACTIVE_TYPE_GUID; bBootLunEn=1.
    assert_eq!(dev.boot_lun_en, 1);
    assert_eq!(read_slot_attr(&mut dev.lun3, dev.cap3, BootSlot::A).unwrap().0, TRIAL_ATTR);
    let attr_b2 = read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap();
    assert!(attr_b2.successful() && !attr_b2.active() && attr_b2.priority() == FALLBACK_PRIORITY);
    assert_eq!(dev.boot_guid(BootSlot::A), active_boot_guid);
    assert_eq!(dev.boot_guid(BootSlot::B), INACTIVE_TYPE_GUID);

    assert_eq!(GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5), Ok(Some(BootSlot::A)));
    assert_eq!(mark(&mut dev.lun3, dev.cap3, &stamp_v3), Ok(true));
    for _ in 0..5 {
        assert_eq!(GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5), Ok(Some(BootSlot::A)));
    }
}

#[test]
fn fogona_interrupted_write_recovery_both_directions_preserves_running_slot() {
    use super::slotwrite::{sha256::Sha256, FogonaAbUpdater};
    use slot_health::{mark, read_slot_attr, BootSlot, GptBootModel, UNBOOTABLE_ATTR};

    for start_slot in [BootSlot::A, BootSlot::B] {
        let (mut dev, stamp_a, stamp_b) = FogonaUfs::new(start_slot, 0x11, 0x22);
        let run_stamp = if start_slot == BootSlot::A { stamp_a } else { stamp_b };
        let run_lun_before = if start_slot == BootSlot::A { dev.lun3.sectors.clone() } else { dev.lun5.sectors.clone() };

        let info = dev.open_ab(&run_stamp).unwrap();
        let mut u = FogonaAbUpdater::new(Some((info.running.slot.index(), info.target.sectors)));
        let (new_img, new_stamp) = make_v4_image(16, 0x66);
        let manifest = [0x77u8; 512];

        // Interrupt mid-write after 10 of 16 sectors (no hash, no switch).
        u.write_bytes(&mut dev, info.target.sectors - 1, &manifest).unwrap();
        u.write_bytes(&mut dev, 0, &new_img[..10 * 512]).unwrap();

        // Running slot is 100% bit-for-bit untouched & proven; inactive slot is unbootable (`0x80`).
        let run_lun_now = if start_slot == BootSlot::A { &dev.lun3.sectors } else { &dev.lun5.sectors };
        assert_eq!(run_lun_now, &run_lun_before, "{start_slot:?}: running slot modified mid-write");
        let target_attr = {
            let (d, cap) = dev.lun_mut(start_slot.other().boot_lun()).unwrap();
            read_slot_attr(d, cap, start_slot.other()).unwrap()
        };
        assert_eq!(target_attr.0, UNBOOTABLE_ATTR);

        // If power drops and device reboots now, ABL cleanly boots the untouched running slot!
        assert_eq!(GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5), Ok(Some(start_slot)));

        // Clean retry from sector 0 on a fresh updater after reboot succeeds end-to-end.
        let info2 = dev.open_ab(&run_stamp).unwrap();
        let mut u2 = FogonaAbUpdater::new(Some((info2.running.slot.index(), info2.target.sectors)));
        u2.write_bytes(&mut dev, info2.target.sectors - 1, &manifest).unwrap();
        u2.write_bytes(&mut dev, 0, &new_img).unwrap();
        assert_eq!(u2.hash(&mut dev, 0, 16), Ok(16));
        let mut h = Sha256::new();
        h.update(&new_img);
        let d = h.finish();
        u2.switch(&mut dev, 16, &d).unwrap();
        assert_eq!(
            GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5),
            Ok(Some(start_slot.other()))
        );
        let (td, tcap) = dev.lun_mut(start_slot.other().boot_lun()).unwrap();
        assert_eq!(mark(td, tcap, &new_stamp), Ok(true));
    }
}

#[test]
fn fogona_bidirectional_rollback_a_b_a_and_b_a_b_restores_proven_slot_and_guids() {
    use super::slotwrite::{sha256::Sha256, FogonaAbUpdater};
    use slot_health::{
        mark, read_slot_attr, BootSlot, GptBootModel, INACTIVE_TYPE_GUID, TRIAL_ATTR, TRIAL_TRIES, UNBOOTABLE_ATTR,
    };

    for start_slot in [BootSlot::A, BootSlot::B] {
        let target_slot = start_slot.other();
        let (mut dev, stamp_a, stamp_b) = FogonaUfs::new(start_slot, 0x11, 0x22);
        let run_stamp = if start_slot == BootSlot::A { stamp_a } else { stamp_b };
        let active_boot_guid = dev.boot_guid(start_slot);

        // Stage & switch to broken trial image on `target_slot`.
        let info = dev.open_ab(&run_stamp).unwrap();
        let mut u = FogonaAbUpdater::new(Some((info.running.slot.index(), info.target.sectors)));
        let (bad_img, _) = make_v4_image(16, 0x99);
        u.write_bytes(&mut dev, info.target.sectors - 1, &[0x4du8; 512]).unwrap();
        u.write_bytes(&mut dev, 0, &bad_img).unwrap();
        assert_eq!(u.hash(&mut dev, 0, 16), Ok(16));
        let mut h = Sha256::new();
        h.update(&bad_img);
        u.switch(&mut dev, 16, &h.finish()).unwrap();

        // Active Type GUIDs are now on `target_slot`, `INACTIVE_TYPE_GUID` on `start_slot`.
        assert_eq!(dev.boot_guid(target_slot), active_boot_guid);
        assert_eq!(dev.boot_guid(start_slot), INACTIVE_TYPE_GUID);

        // Six unconfirmed trial boots decrement tries on `target_slot` without writing `start_slot`'s LUN.
        dev.clear_writes();
        for attempt in 1..=TRIAL_TRIES {
            assert_eq!(
                GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5),
                Ok(Some(target_slot)),
                "{start_slot:?}->{target_slot:?} attempt {attempt}"
            );
            let t_attr = {
                let (d, cap) = dev.lun_mut(target_slot.boot_lun()).unwrap();
                read_slot_attr(d, cap, target_slot).unwrap()
            };
            assert!(!t_attr.successful() && t_attr.tries() == TRIAL_TRIES - attempt);
            let run_writes = if start_slot == BootSlot::A { &dev.lun3.writes } else { &dev.lun5.writes };
            assert!(run_writes.is_empty());
        }

        // Boot 7: tries exhausted -> `target_slot` marked unbootable (`0x80`), automatic rollback to `start_slot`
        // with its tries renewed (`successful` cleared, as ABL writes it) AND the active Type GUIDs back.
        assert_eq!(
            GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5),
            Ok(Some(start_slot))
        );
        let t_attr = {
            let (d, cap) = dev.lun_mut(target_slot.boot_lun()).unwrap();
            read_slot_attr(d, cap, target_slot).unwrap()
        };
        let r_attr = {
            let (d, cap) = dev.lun_mut(start_slot.boot_lun()).unwrap();
            read_slot_attr(d, cap, start_slot).unwrap()
        };
        assert_eq!(t_attr.0, UNBOOTABLE_ATTR);
        assert_eq!(r_attr.0, TRIAL_ATTR);
        assert_eq!(dev.boot_guid(start_slot), active_boot_guid, "{start_slot:?}: rollback restores active Type GUIDs");
        assert_eq!(dev.boot_guid(target_slot), INACTIVE_TYPE_GUID);

        // Back on `start_slot`, which proves itself again after 20 s, a fixed update installs cleanly.
        {
            let (d, cap) = dev.lun_mut(start_slot.boot_lun()).unwrap();
            assert_eq!(mark(d, cap, &run_stamp), Ok(true));
        }
        let info_ok = dev.open_ab(&run_stamp).expect("rolled-back slot is detected & OTA-capable");
        assert_eq!((info_ok.running.slot, info_ok.target.slot), (start_slot, target_slot));
        let mut u_fix = FogonaAbUpdater::new(Some((info_ok.running.slot.index(), info_ok.target.sectors)));
        let (fix_img, fix_stamp) = make_v4_image(16, 0xaa);
        u_fix.write_bytes(&mut dev, info_ok.target.sectors - 1, &[0x4eu8; 512]).unwrap();
        u_fix.write_bytes(&mut dev, 0, &fix_img).unwrap();
        assert_eq!(u_fix.hash(&mut dev, 0, 16), Ok(16));
        let mut hf = Sha256::new();
        hf.update(&fix_img);
        u_fix.switch(&mut dev, 16, &hf.finish()).unwrap();
        assert_eq!(
            GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5),
            Ok(Some(target_slot))
        );
        let (td, tcap) = dev.lun_mut(target_slot.boot_lun()).unwrap();
        assert_eq!(mark(td, tcap, &fix_stamp), Ok(true));
    }
}

#[test]
fn fogona_owner_system_waits_for_its_approval_before_the_fallback_is_touched() {
    use super::slotwrite::{sha256::Sha256, Approvals, Error, FogonaAbUpdater, OWNER_BLOCK};
    use slot_health::{read_slot_attr, BootSlot, TRIAL_ATTR};

    let (mut dev, stamp, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    let ab = dev.open_ab(&stamp).unwrap();
    let mut u = FogonaAbUpdater::new(Some((ab.running.slot.index(), ab.target.sectors)));
    let last = ab.target.sectors - 1;
    let mut own = [0u8; 512];
    own[..4].copy_from_slice(b"VOT1");
    own[4] = 3;
    let sha = |data: &[u8]| {
        let mut h = Sha256::new();
        h.update(data);
        h.finish()
    };
    let approval = sha(&own[..OWNER_BLOCK]);
    let (img, _) = make_v4_image(16, 0x44);
    dev.clear_writes();
    u.write_bytes(&mut dev, last, &own).unwrap();
    assert_eq!(u.write_bytes(&mut dev, 0, &img), Err(Error::Approval));
    assert_eq!(Approvals::<FogonaUfs>::approve(&mut u, &[7; 32], false), Err(Error::Approval));
    assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty(), "slot B is still the proven fallback");
    assert_eq!(u.can_go_back(&mut dev), Ok(true));

    Approvals::<FogonaUfs>::approve(&mut u, &approval, false).unwrap();
    u.write_bytes(&mut dev, 0, &img[..8 * 512]).unwrap();
    u.write_bytes(&mut dev, 8, &img[8 * 512..]).unwrap();
    assert_eq!(u.hash(&mut dev, 0, 16), Ok(16));
    assert_eq!(u.can_go_back(&mut dev), Ok(false));
    // Swapped for another after the approval: the switch is refused.
    let mut other = own;
    other[200] = b'x';
    u.write_bytes(&mut dev, last, &other).unwrap();
    assert_eq!(u.hash(&mut dev, 0, 16), Ok(16));
    assert_eq!(u.switch(&mut dev, 16, &sha(&img)), Err(Error::Approval));
    assert_eq!(dev.boot_lun_en, 1);
    u.write_bytes(&mut dev, last, &own).unwrap();
    Approvals::<FogonaUfs>::approve(&mut u, &approval, false).unwrap();
    assert_eq!(u.hash(&mut dev, 0, 16), Ok(16));
    u.switch(&mut dev, 16, &sha(&img)).unwrap();
    assert_eq!(read_slot_attr(&mut dev.lun5, dev.cap5, BootSlot::B).unwrap().0, TRIAL_ATTR);
    assert_eq!(dev.lun5.sectors.get(&(ab.target.first_sector + u64::from(last))), Some(&own));
    assert_eq!(Approvals::<FogonaUfs>::staged(&mut u).approved(), None);
}

#[test]
fn fogona_goes_back_to_the_proven_slot_without_writing_its_image() {
    use super::slotwrite::{Approvals, Error, FogonaAbUpdater};
    use slot_health::{mark, read_slot_attr, BootSlot, GptBootModel, TRIAL_ATTR, TRIAL_TRIES};

    for start in [BootSlot::A, BootSlot::B] {
        let back = start.other();
        let (mut dev, stamp_a, stamp_b) = FogonaUfs::new(start, 0x11, 0x22);
        let (run_stamp, back_stamp) = if start == BootSlot::A { (stamp_a, stamp_b) } else { (stamp_b, stamp_a) };
        let ab = dev.open_ab(&run_stamp).unwrap();
        let mut u = FogonaAbUpdater::new(Some((ab.running.slot.index(), ab.target.sectors)));
        let area = ab.target.first_sector..ab.target.first_sector + u64::from(ab.target.sectors);
        let image = |dev: &mut FogonaUfs| {
            let (d, _) = dev.lun_mut(back.boot_lun()).unwrap();
            d.sectors.iter().filter(|(k, _)| area.contains(k)).map(|(k, s)| (*k, *s)).collect::<Vec<_>>()
        };
        let before = image(&mut dev);
        dev.clear_writes();
        assert_eq!(u.can_go_back(&mut dev), Ok(true));
        assert_eq!(u.go_back(&mut dev), Err(Error::Approval));
        assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty());
        u.approve_back(&mut dev).unwrap();
        u.go_back(&mut dev).unwrap();
        assert_eq!(image(&mut dev), before, "the other slot's image is as it was");
        assert_eq!(dev.boot_lun_en, back.ufs_boot_lun_en());
        let (d, cap) = dev.lun_mut(back.boot_lun()).unwrap();
        assert_eq!(read_slot_attr(d, cap, back).unwrap().0, TRIAL_ATTR);
        assert_eq!(u.go_back(&mut dev), Err(Error::Approval), "an approval serves once");

        // It boots as a counted trial, and marks itself as any update does.
        assert_eq!(GptBootModel::choose_slot(&mut dev.lun3, dev.cap3, &mut dev.lun5, dev.cap5), Ok(Some(back)));
        let trial = dev.open_ab(&back_stamp).unwrap();
        assert!(trial.running.slot == back && trial.running.tries == TRIAL_TRIES - 1);
        let mut u = FogonaAbUpdater::new(Some((trial.running.slot.index(), trial.target.sectors)));
        assert_eq!(u.can_go_back(&mut dev), Ok(false), "not from a trial");
        assert_eq!(u.approve_back(&mut dev), Err(Error::NoPrevious));
        let (d, cap) = dev.lun_mut(back.boot_lun()).unwrap();
        assert_eq!(mark(d, cap, &back_stamp), Ok(true));
        assert_eq!(u.can_go_back(&mut dev), Ok(true));

        // A slot whose image is not VioletOS's is never switched to, nor harmed.
        let first = dev.target_first_sector;
        let (d, _) = dev.lun_mut(start.boot_lun()).unwrap();
        d.sectors.insert(first, [0; 512]);
        dev.clear_writes();
        assert_eq!(u.can_go_back(&mut dev), Ok(false));
        assert_eq!(u.approve_back(&mut dev), Err(Error::NoPrevious));
        assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty());
    }
    // A RAM trial has no other slot.
    let (mut dev, _, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    assert_eq!(FogonaAbUpdater::new(None).can_go_back(&mut dev), Err(Error::Unavailable));
}

#[test]
fn fogona_going_back_keeps_the_proven_fallback_when_any_write_fails() {
    use super::slotwrite::{Approvals, Error, FogonaAbUpdater};
    use slot_health::{read_slot_attr, BootSlot, TRIAL_ATTR};

    for start in [BootSlot::A, BootSlot::B] {
        let back = start.other();
        let (mut dev, stamp_a, stamp_b) = FogonaUfs::new(start, 0x11, 0x22);
        let stamps = |slot| if slot == BootSlot::A { stamp_a } else { stamp_b };
        dev.open_ab(&stamps(start)).unwrap();
        dev.clear_writes();
        let approved = |dev: &mut FogonaUfs, slot: BootSlot| {
            let ab = dev.open_ab(&stamps(slot)).unwrap();
            let mut u = FogonaAbUpdater::new(Some((ab.running.slot.index(), ab.target.sectors)));
            u.approve_back(dev).map(|_| u)
        };
        let attr = |dev: &mut FogonaUfs, slot: BootSlot| {
            let (d, cap) = dev.lun_mut(slot.boot_lun()).unwrap();
            read_slot_attr(d, cap, slot).unwrap()
        };
        let mut whole = dev.clone();
        approved(&mut whole, start).unwrap().go_back(&mut whole).unwrap();
        let writes = |dev: &mut FogonaUfs, slot: BootSlot| dev.lun_mut(slot.boot_lun()).unwrap().0.writes.len();
        let (mut stayed, mut switched, mut torn) = (0, 0, 0);
        // The write that fails, or that the power goes at, is any one to either slot's LUN.
        for lun in [start, back] {
            for budget in 0..writes(&mut whole, lun) {
                let at = format!("from {start:?}, write {budget} of {lun:?}");
                let mut cut = dev.clone();
                let mut u = approved(&mut cut, start).unwrap();
                cut.lun_mut(lun.boot_lun()).unwrap().0.budget = budget;
                assert_eq!(u.go_back(&mut cut), Err(Error::Io), "{at}");
                cut.lun_mut(lun.boot_lun()).unwrap().0.budget = 100_000;
                let (a, b) = (attr(&mut cut, start), attr(&mut cut, back));
                assert!(a.successful() && !a.unbootable(), "{at}: the running system is proven still");
                let armed = b.0 == TRIAL_ATTR;
                assert!(armed || b.successful() && !b.unbootable(), "{at}: the previous system is lost ({:#x})", b.0);

                // A slot starts at the next power-on, and from there the person can still go
                // back or, on the trial, the system they left is the fallback.
                let booted = cut.bootloader();
                if armed {
                    switched += 1;
                    assert_eq!(booted, back, "{at}");
                } else {
                    stayed += 1;
                    // Half-written metadata is for the USB repair: until then nothing is switched to.
                    if cut.open_ab(&stamps(booted)).is_err() {
                        torn += 1;
                        continue;
                    }
                    // (the bootloader's own going back leaves the slot to prove itself again; one
                    // whose two copies differ is proven by the copy that counts, and stays so)
                    let _ = slot_health::mark_or_hold(&mut cut, &stamps(booted));
                    let mut u = approved(&mut cut, booted).unwrap_or_else(|e| panic!("{at}: {e:?}"));
                    u.go_back(&mut cut).unwrap_or_else(|e| panic!("{at}: {e:?}"));
                    assert_eq!(attr(&mut cut, booted.other()).0, TRIAL_ATTR, "{at}");
                }
            }
        }
        assert!(stayed > torn && switched > 0, "stayed={stayed} torn={torn} switched={switched}");
    }
}

// ---- "Try it first": a system that one start shows and the next one takes away ----

/// The phone for a test of either kind of update, and for the whole-phone scenario
/// (scenarios/try_first.rs).
impl FogonaUfs {
    /// Switched off and on: the bootloader's choice.
    fn bootloader(&mut self) -> slot_health::BootSlot {
        let chosen = slot_health::GptBootModel::power_on(&mut self.lun3, self.cap3, &mut self.lun5, self.cap5, &mut self.boot_lun_en);
        chosen.unwrap().expect("no slot starts")
    }
    /// And then the image it starts finds its own slot.
    pub fn power_on(&mut self) -> slot_health::BootSlot {
        let slot = self.bootloader();
        let stamp = self.installed(slot);
        self.open_ab(&stamp).unwrap();
        assert_eq!(self.running, slot);
        slot
    }
    /// The stamp of the image in `slot` (the loader's `FGIMAGE1` record).
    fn installed(&mut self, slot: slot_health::BootSlot) -> [u8; 40] {
        let first = self.first(slot);
        self.lun_mut(slot.boot_lun()).unwrap().0.sectors[&(first + 8)][64..104].try_into().unwrap()
    }
    fn first(&mut self, slot: slot_health::BootSlot) -> u64 {
        let (d, cap) = self.lun_mut(slot.boot_lun()).unwrap();
        slot_health::read_slot_state(d, cap, slot).unwrap().first_sector
    }
    fn attr(&mut self, slot: slot_health::BootSlot) -> u8 {
        let (d, cap) = self.lun_mut(slot.boot_lun()).unwrap();
        slot_health::read_slot_attr(d, cap, slot).unwrap().0
    }
    pub fn updater(&mut self) -> super::slotwrite::FogonaAbUpdater {
        let running = self.running;
        let (d, cap) = self.lun_mut(running.other().boot_lun()).unwrap();
        let sectors = slot_health::read_slot_state(d, cap, running.other()).unwrap().sectors;
        super::slotwrite::FogonaAbUpdater::new(Some((running.index(), sectors)))
    }
    /// The supervisor's request after 20 s of health, as storage.rs serves it ("OTAK").
    pub fn healthy(&mut self, u: &mut super::slotwrite::FogonaAbUpdater) -> Result<u32, ()> {
        let stamp = self.stamp;
        Ok(match slot_health::mark_or_hold(self, &stamp)? {
            slot_health::Marked::Already => 0,
            slot_health::Marked::Now => 1,
            slot_health::Marked::Held => {
                u.hold();
                2
            }
        })
    }
    /// The image in `slot`, without the manifest in its last sector.
    pub fn image(&mut self, slot: slot_health::BootSlot) -> Vec<(u64, Sector)> {
        let first = self.first(slot);
        let (d, _) = self.lun_mut(slot.boot_lun()).unwrap();
        d.sectors.range(first..first + 64).map(|(k, s)| (*k, *s)).collect()
    }
    fn allow_writes(&mut self, budget: usize) {
        for d in [&mut self.lun1, &mut self.lun2, &mut self.lun3, &mut self.lun5] {
            d.budget = budget;
        }
    }
}

fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h = super::slotwrite::sha256::Sha256::new();
    h.update(data);
    h.finish()
}

/// An owner's system with `seed`'s stamp, written and approved, but not switched to.
fn staged(dev: &mut FogonaUfs, u: &mut super::slotwrite::FogonaAbUpdater, seed: u8, as_try: bool) -> [u8; 32] {
    use super::slotwrite::{Approvals, OWNER_BLOCK};
    let (img, _) = make_v4_image(16, seed);
    let mut own = [0u8; 512];
    own[..4].copy_from_slice(b"VOT1");
    own[4] = 3;
    own[8] = seed;
    u.write_bytes(dev, u.capacity() - 1, &own).unwrap();
    Approvals::<FogonaUfs>::approve(u, &sha256(&own[..OWNER_BLOCK]), as_try).unwrap();
    u.write_bytes(dev, 0, &img).unwrap();
    assert_eq!(u.hash(dev, 0, 16), Ok(16));
    sha256(&img)
}

/// A phone whose slot `home` runs a proven system, with a try of another armed in the other slot.
fn armed(home: slot_health::BootSlot, as_try: bool) -> FogonaUfs {
    let (mut dev, stamp_a, stamp_b) = FogonaUfs::new(home, 0x11, 0x22);
    dev.open_ab(if home == slot_health::BootSlot::A { &stamp_a } else { &stamp_b }).unwrap();
    let mut u = dev.updater();
    let digest = staged(&mut dev, &mut u, 0x44, as_try);
    u.switch(&mut dev, 16, &digest).unwrap();
    dev
}

/// What `update info` is made from: (a try, it has run well, not marked successful).
fn word(dev: &mut FogonaUfs, u: &super::slotwrite::FogonaAbUpdater) -> (bool, bool, bool) {
    use super::slotwrite::{INFO_CAN_TRY, INFO_HELD, INFO_RUNNING, INFO_SECTORS, INFO_TRIAL, INFO_TRY};
    let w = u.info(dev);
    assert_eq!(w & INFO_SECTORS, u.capacity());
    assert_eq!((w & INFO_RUNNING != 0) as usize, dev.running.index());
    assert!(w & INFO_CAN_TRY != 0);
    (w & INFO_TRY != 0, w & INFO_HELD != 0, w & INFO_TRIAL != 0)
}

#[test]
fn fogona_a_try_has_one_start_and_the_next_one_is_the_system_before() {
    use super::slotwrite::{Approvals, Error};
    use slot_health::{BootSlot, TRIAL_ATTR, TRY_ATTR, UNBOOTABLE_ATTR};
    for home in [BootSlot::A, BootSlot::B] {
        for ran_well in [true, false] {
            let mut dev = armed(home, true);
            assert_eq!((dev.attr(home.other()), dev.attr(home)), (TRY_ATTR, 0x41), "one start; the other slot is proven");
            let before = dev.image(home);
            assert_eq!(dev.power_on(), home.other());
            let mut u = dev.updater();
            assert_eq!(word(&mut dev, &u), (true, false, true));
            dev.clear_writes();
            if ran_well {
                assert_eq!(dev.healthy(&mut u), Ok(2));
                assert_eq!(dev.healthy(&mut u), Ok(2), "however often it is asked");
                assert_eq!(word(&mut dev, &u), (true, true, true));
            }
            // The slot it goes back to is not to be written, whoever asks, and it is no update's.
            assert_eq!(u.write_bytes(&mut dev, 0, &make_v4_image(16, 0x55).0), Err(Error::Trial));
            assert_eq!(u.approve_back(&mut dev), Err(Error::NoPrevious));
            assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty(), "nothing is written while trying");

            // Any restart, with no code of ours.
            assert_eq!(dev.power_on(), home);
            assert_eq!(dev.image(home), before);
            assert_eq!((dev.attr(home), dev.attr(home.other())), (TRIAL_ATTR, UNBOOTABLE_ATTR));
            let mut u = dev.updater();
            assert_eq!(word(&mut dev, &u), (false, false, true), "the system before is no try");
            assert_eq!((dev.healthy(&mut u), dev.healthy(&mut u)), (Ok(1), Ok(0)));
            // It restarts as often as it likes, and takes updates again.
            for _ in 0..8 {
                assert_eq!(dev.power_on(), home);
            }
            let mut u = dev.updater();
            let digest = staged(&mut dev, &mut u, 0x66, false);
            u.switch(&mut dev, 16, &digest).unwrap();
        }
    }
}

#[test]
fn fogona_a_kept_try_stays_and_can_still_be_gone_back_from() {
    use super::slotwrite::{Approvals, Error};
    use slot_health::BootSlot;
    for home in [BootSlot::A, BootSlot::B] {
        let mut dev = armed(home, true);
        assert_eq!(dev.power_on(), home.other());
        let mut u = dev.updater();
        assert_eq!((u.can_keep(&mut dev), u.keep(&mut dev)), (Ok(false), Err(Error::NothingToKeep)), "not before it has run well");
        assert_eq!(dev.healthy(&mut u), Ok(2));
        assert_eq!(u.can_keep(&mut dev), Ok(true));
        dev.clear_writes();
        u.keep(&mut dev).unwrap();
        let home_writes = dev.lun_mut(home.boot_lun()).unwrap().0.writes.len();
        assert_eq!(home_writes, 0, "only its own record is written");
        assert_eq!(word(&mut dev, &u), (false, false, false));
        dev.clear_writes();
        assert_eq!((u.keep(&mut dev), u.can_keep(&mut dev), dev.healthy(&mut u)), (Ok(()), Ok(false), Ok(0)), "kept already");
        assert!(dev.lun3.writes.is_empty() && dev.lun5.writes.is_empty());
        for _ in 0..8 {
            assert_eq!(dev.power_on(), home.other());
        }
        let mut u = dev.updater();
        assert_eq!(word(&mut dev, &u), (false, false, false));
        u.approve_back(&mut dev).unwrap();
        u.go_back(&mut dev).unwrap();
        assert_eq!(dev.power_on(), home);
        // Going back is for good, not another try.
        let mut u = dev.updater();
        assert_eq!((word(&mut dev, &u), dev.healthy(&mut u)), ((false, false, true), Ok(1)));
    }
}

/// Which starts are tries is read from the two slots' records alone, so nothing left of an
/// earlier try, and no state a trial passes through, makes another start one.
#[test]
fn fogona_only_a_start_that_storage_armed_as_one_is_a_try() {
    use super::slotwrite::Approvals;
    use slot_health::{BootSlot, TRIAL_TRIES};
    for home in [BootSlot::A, BootSlot::B] {
        let other = home.other();
        // A normal trial, at each of its starts, the last (no tries left) too.
        let mut dev = armed(home, false);
        for _ in 0..TRIAL_TRIES {
            assert_eq!(dev.power_on(), other);
            let u = dev.updater();
            assert_eq!(word(&mut dev, &u), (false, false, true));
            let mut cloned = dev.clone();
            let mut u = cloned.updater();
            assert_eq!(cloned.healthy(&mut u), Ok(1), "and it is marked once it has run well");
        }
        assert_eq!(dev.power_on(), home);

        // After a try that went back, and after one that was kept, a normal install in the same slot.
        for keep in [false, true] {
            let mut dev = armed(home, true);
            assert_eq!(dev.power_on(), other);
            let mut u = dev.updater();
            assert_eq!(dev.healthy(&mut u), Ok(2));
            if keep {
                u.keep(&mut dev).unwrap();
            }
            let running = dev.power_on();
            assert_eq!(running, if keep { other } else { home });
            let mut u = dev.updater();
            dev.healthy(&mut u).unwrap();
            let digest = staged(&mut dev, &mut u, 0x77, false);
            u.switch(&mut dev, 16, &digest).unwrap();
            for _ in 0..TRIAL_TRIES {
                assert_eq!(dev.power_on(), running.other());
                let u = dev.updater();
                assert_eq!(word(&mut dev, &u), (false, false, true), "keep={keep}");
            }
            let mut u = dev.updater();
            assert_eq!(dev.healthy(&mut u), Ok(1));
        }
        // Fastboot's `set_active` renews every try and takes the other slot's place: no try.
        let mut dev = armed(home, true);
        let (d, cap) = dev.lun_mut(other.boot_lun()).unwrap();
        edit_boot_gpt_entry(d, cap, slot_health::REQUIRED_BOOT_LUN_PARTS.len(), |e| e[54] = 0x3f);
        assert_eq!(dev.power_on(), other);
        let mut u = dev.updater();
        assert_eq!((word(&mut dev, &u), dev.healthy(&mut u)), ((false, false, true), Ok(1)));
    }
}

/// The system tried is an older one that knows nothing of tries: it marks its slot after 20 s
/// (`mark`, as every system before this one does), and so stays without asking. Nothing is lost:
/// the person can still go back.
#[test]
fn fogona_an_older_system_keeps_itself_and_can_be_gone_back_from() {
    use super::slotwrite::Approvals;
    use slot_health::BootSlot;
    for home in [BootSlot::A, BootSlot::B] {
        let mut dev = armed(home, true);
        assert_eq!(dev.power_on(), home.other());
        let stamp = dev.stamp;
        let (d, cap) = dev.lun_mut(home.other().boot_lun()).unwrap();
        assert_eq!(slot_health::mark(d, cap, &stamp), Ok(true));
        for _ in 0..3 {
            assert_eq!(dev.power_on(), home.other());
        }
        let mut u = dev.updater();
        assert_eq!(word(&mut dev, &u), (false, false, false));
        u.approve_back(&mut dev).unwrap();
        u.go_back(&mut dev).unwrap();
        assert_eq!(dev.power_on(), home);
    }
}

#[test]
fn fogona_a_slot_whose_neighbour_cannot_be_read_is_neither_marked_nor_held() {
    use super::slotwrite::{Approvals, Error};
    use slot_health::BootSlot;
    let mut dev = armed(BootSlot::A, true);
    assert_eq!(dev.power_on(), BootSlot::B);
    let mut u = dev.updater();
    assert_eq!(dev.healthy(&mut u), Ok(2));
    let mut blind = dev.clone();
    blind.blind = Some(BootSlot::A);
    blind.clear_writes();
    assert_eq!(blind.healthy(&mut u), Err(()));
    assert_eq!(u.info(&mut blind), super::slotwrite::INFO_UNREAD, "nor is it said to be no try");
    assert_eq!((u.can_keep(&mut blind), u.keep(&mut blind)), (Err(Error::Io), Err(Error::Io)));
    assert!(blind.lun5.writes.is_empty());
    // A full trial never needs to look.
    let mut dev = armed(BootSlot::A, false);
    assert_eq!(dev.power_on(), BootSlot::B);
    let mut u = dev.updater();
    dev.lun3.sectors.clear();
    assert_eq!(dev.healthy(&mut u), Ok(1));
}

/// The power goes at every write of arming a try and of keeping one: the phone starts one of the
/// two systems, whole, and no start is a try that Storage did not arm.
#[test]
fn fogona_power_cut_anywhere_in_a_try_or_a_keep_leaves_a_phone_that_starts() {
    use super::slotwrite::{Approvals, Error};
    use slot_health::BootSlot;
    const PLENTY: usize = 100_000;
    for home in [BootSlot::A, BootSlot::B] {
        let other = home.other();
        let (mut ready, stamp_a, stamp_b) = FogonaUfs::new(home, 0x11, 0x22);
        ready.open_ab(if home == BootSlot::A { &stamp_a } else { &stamp_b }).unwrap();
        let before = ready.image(home);
        // Every write of the switch: one that fails, on either slot's LUN, and the power going at it,
        // the boot LUN among them.
        let (mut went, mut stayed) = (0, 0);
        for lun in [Some(other), Some(home), None] {
            for budget in 0.. {
                let mut dev = ready.clone();
                let at = format!("home {home:?}, write {budget} to {lun:?}");
                let mut u = dev.updater();
                let digest = staged(&mut dev, &mut u, 0x44, true);
                match lun {
                    Some(lun) => dev.lun_mut(lun.boot_lun()).unwrap().0.budget = budget,
                    None => dev.power = budget,
                }
                let done = u.switch(&mut dev, 16, &digest);
                dev.allow_writes(PLENTY);
                dev.power = usize::MAX;
                let booted = dev.bootloader();
                assert_eq!(dev.boot_lun_en, booted.ufs_boot_lun_en(), "{at}");
                assert_eq!(dev.image(home), before, "{at}");
                let stamp = dev.installed(booted);
                let held = slot_health::mark_or_hold(&mut dev, &stamp);
                if booted == other {
                    went += 1;
                    assert_eq!(held, Ok(slot_health::Marked::Held), "{at}");
                    // ...and it goes back, however much of the switch was left undone.
                    assert_eq!(dev.bootloader(), home, "{at}");
                } else {
                    stayed += 1;
                    assert_ne!(held, Ok(slot_health::Marked::Held), "{at}");
                }
                if done.is_ok() {
                    assert_eq!(booted, other);
                    break;
                }
                assert_eq!(done, Err(Error::Io), "{at}");
            }
        }
        // The boot LUN cannot be switched: nothing is armed, and it can be asked again.
        let mut dev = ready.clone();
        let mut u = dev.updater();
        let digest = staged(&mut dev, &mut u, 0x44, true);
        dev.lun_stuck = true;
        assert_eq!(u.switch(&mut dev, 16, &digest), Err(Error::Io));
        dev.lun_stuck = false;
        assert_eq!(dev.boot_lun_en, home.ufs_boot_lun_en());
        assert_eq!(dev.clone().power_on(), home);
        u.switch(&mut dev, 16, &digest).unwrap();
        assert_eq!(dev.power_on(), other);
        assert!(went > 0 && stayed > 0, "went={went} stayed={stayed}");

        let mut trying = armed(home, true);
        assert_eq!(trying.power_on(), other);
        let (mut kept, mut back) = (0, 0);
        for budget in 0.. {
            let mut dev = trying.clone();
            let mut u = dev.updater();
            dev.healthy(&mut u).unwrap();
            dev.allow_writes(budget);
            let done = u.keep(&mut dev);
            dev.allow_writes(PLENTY);
            let mut again = dev.clone();
            match dev.power_on() {
                slot if slot == other => {
                    kept += 1;
                    let u = dev.updater();
                    assert!(!word(&mut dev, &u).0, "write {budget}: a start after a keep is no try");
                }
                _ => {
                    back += 1;
                    assert!(done.is_err(), "kept, they said");
                }
            }
            assert_eq!(dev.image(home), before);
            if done.is_ok() {
                break;
            }
            // Not cut off but failed: asked again, it is kept.
            let mut u = again.updater();
            again.healthy(&mut u).unwrap();
            if u.can_keep(&mut again).unwrap() {
                u.keep(&mut again).unwrap();
            }
            assert_eq!(again.power_on(), other, "write {budget}");
        }
        assert!(kept > 1 && back > 0, "kept={kept} back={back}");
    }
}

/// `slot_health::Media` over a slice of `crate::testdisk::TestDisk` with per-write flush
/// (matching `ufs.rs::save_verified`). `base_sector` allows packing LUN 3, LUN 5, and a
/// `violetdata` sentinel onto one `TestDisk` for atomic cross-LUN power-cut sweeps.
struct TestDiskRegion {
    td: crate::testdisk::TestDisk,
    base_sector: u64,
}
impl slot_health::Media for TestDiskRegion {
    fn get(&mut self, sector: u64) -> Result<Sector, ()> {
        use crate::blockdev::BlockDev;
        let mut s = [0u8; 512];
        self.td.read(self.base_sector + sector, &mut s)?;
        Ok(s)
    }
    fn save(&mut self, sector: u64, bytes: &Sector) -> Result<(), ()> {
        use crate::blockdev::BlockDev;
        self.td.write(self.base_sector + sector, bytes)?;
        self.td.flush()
    }
}

/// Independent header-CRC check for one GPT header (ignoring entry-array CRC).
fn gpt_header_valid_region(img: &[u8], base_sec: usize, hdr_blk: usize) -> bool {
    let h_off = (base_sec + hdr_blk * 8) * 512;
    let mut h = [0u8; 512];
    h.copy_from_slice(&img[h_off..h_off + 512]);
    if &h[..8] != b"EFI PART" {
        return false;
    }
    let h_crc = u32::from_le_bytes(h[16..20].try_into().unwrap());
    h[16..20].fill(0);
    crc32(&h[..92]) == h_crc
}

/// Independent CRC check for one GPT copy (32 entries = 8 sectors = 4096 bytes).
fn gpt_copy_valid_region(img: &[u8], base_sec: usize, hdr_blk: usize, tbl_blk: usize) -> bool {
    if !gpt_header_valid_region(img, base_sec, hdr_blk) {
        return false;
    }
    let h_off = (base_sec + hdr_blk * 8) * 512;
    let count = u32::from_le_bytes(img[h_off + 80..h_off + 84].try_into().unwrap()) as usize;
    let e_crc = u32::from_le_bytes(img[h_off + 88..h_off + 92].try_into().unwrap());
    let e_off = (base_sec + tbl_blk * 8) * 512;
    crc32(&img[e_off..e_off + count * 128]) == e_crc
}

#[test]
fn fogona_ab_gpt_power_cut_sweep_preserves_valid_gpt_bootable_slot_and_converges() {
    use slot_health::{
        guard_slot_unbootable, mark, read_slot_attr, switch_active_slot, BootSlot, GptBootModel,
        TRIAL_ATTR, UNBOOTABLE_ATTR,
    };

    let cap: u32 = 128;
    let lun_secs = (cap as usize) * 8;
    let lun3_base = 0usize;
    let lun5_base = lun_secs;
    let violetdata_base = 2 * lun_secs;
    let total_secs = 2 * lun_secs + 16;

    let pack_luns = |d3: &Disk, d5: &Disk| -> Vec<u8> {
        let mut raw = vec![0u8; total_secs * 512];
        for (&sec, bytes) in &d3.sectors {
            let off = (lun3_base + sec as usize) * 512;
            raw[off..off + 512].copy_from_slice(bytes);
        }
        for (&sec, bytes) in &d5.sectors {
            let off = (lun5_base + sec as usize) * 512;
            raw[off..off + 512].copy_from_slice(bytes);
        }
        raw[violetdata_base * 512..].fill(0x5c); // violetdata sentinel
        raw
    };

    // 1. Single-LUN sweeps: `guard_slot_unbootable` on B and `mark` on B (while A stays proven fallback).
    for (name, b_start_attr, is_mark) in [("guard_slot_unbootable", 0x42u8, false), ("mark", TRIAL_ATTR, true)] {
        let (d3, _, _, _) = build_boot_lun(BootSlot::A, 0x47, false, true, 0x11);
        let (d5, _, stamp_b, _) = build_boot_lun(BootSlot::B, b_start_attr, !is_mark, true, 0x22);
        let raw = pack_luns(&d3, &d5);
        let td = crate::testdisk::TestDisk::from_image(raw);
        td.record();
        let mut r5 = TestDiskRegion { td: td.clone(), base_sector: lun5_base as u64 };
        if is_mark {
            assert_eq!(mark(&mut r5, cap, &stamp_b), Ok(true));
        } else {
            assert_eq!(guard_slot_unbootable(&mut r5, cap, BootSlot::B), Ok(true));
        }
        let completed = td.image();

        let st = td.0.borrow();
        let mut converged = 0usize;
        let images = crate::testdisk::sweep(&st.base, &st.log, |cut, cut_img| {
            assert!(cut_img[violetdata_base * 512..].iter().all(|&b| b == 0x5c), "{name} cut {cut}: violetdata touched");
            let p5 = gpt_copy_valid_region(&cut_img, lun5_base, 1, 2);
            let b5 = gpt_copy_valid_region(&cut_img, lun5_base, (cap - 1) as usize, (cap - 2) as usize);
            assert!(p5 || b5, "{name} cut {cut}: BOTH LUN 5 GPT copies damaged");
            assert!(gpt_copy_valid_region(&cut_img, lun3_base, 1, 2), "{name} cut {cut}: LUN 3 damaged");
            let retry_td = crate::testdisk::TestDisk::from_image(cut_img);
            let mut rr5 = TestDiskRegion { td: retry_td.clone(), base_sector: lun5_base as u64 };
            if p5 && b5 {
                let res = if is_mark {
                    mark(&mut rr5, cap, &stamp_b)
                } else {
                    guard_slot_unbootable(&mut rr5, cap, BootSlot::B)
                };
                assert!(res.is_ok(), "{name} cut {cut}: retry failed");
                assert_eq!(retry_td.image(), completed, "{name} cut {cut}: retry did not converge");
                converged += 1;
            }
        });
        assert!(images > 10 && converged > 0, "{name}: images={images} converged={converged}");
    }

    // 2. Cross-LUN `switch_active_slot` sweep (A proven 0x47 -> B unbootable 0x80 with valid v4 head + GUID swap):
    //    Assert EVERY cut keeps `violetdata` untouched, >=1 CRC-valid GPT on BOTH LUNs,
    //    NEVER creates a dual-active window, ALWAYS leaves >=1 bootable VioletOS slot,
    //    and converges bit-for-bit on retry across every intact-header cut (including mid-GUID-swap)!
    let (d3, _, _, _) = build_boot_lun(BootSlot::A, 0x47, false, true, 0x11);
    let (d5, _, _, _) = build_boot_lun(BootSlot::B, UNBOOTABLE_ATTR, true, true, 0x22);
    let td = crate::testdisk::TestDisk::from_image(pack_luns(&d3, &d5));
    td.record();
    {
        let mut r3 = TestDiskRegion { td: td.clone(), base_sector: lun3_base as u64 };
        let mut r5 = TestDiskRegion { td: td.clone(), base_sector: lun5_base as u64 };
        switch_active_slot(&mut r3, cap, &mut r5, cap, BootSlot::A, false).unwrap();
    }
    let completed_switch = td.image();
    let st = td.0.borrow();
    // 2a. Every exact sector-write / flush boundary (0..=log.len(), UFS block-atomic model):
    //     100% of cuts MUST decode cleanly, NEVER create a dual-active window, ALWAYS keep >=1
    //     bootable slot, and converge bit-for-bit when `switch_active_slot` is retried!
    let mut exact_a = 0usize;
    let mut exact_b = 0usize;
    let mut replay = st.base.clone();
    for cut in 0..=st.log.len() {
        assert!(replay[violetdata_base * 512..].iter().all(|&b| b == 0x5c), "exact cut {cut}: violetdata touched");
        let p3 = gpt_copy_valid_region(&replay, lun3_base, 1, 2);
        let b3 = gpt_copy_valid_region(&replay, lun3_base, (cap - 1) as usize, (cap - 2) as usize);
        let p5 = gpt_copy_valid_region(&replay, lun5_base, 1, 2);
        let b5 = gpt_copy_valid_region(&replay, lun5_base, (cap - 1) as usize, (cap - 2) as usize);
        assert!(p3 || b3, "exact cut {cut}: BOTH LUN 3 GPT copies damaged");
        assert!(p5 || b5, "exact cut {cut}: BOTH LUN 5 GPT copies damaged");

        let cut_td = crate::testdisk::TestDisk::from_image(replay.clone());
        let mut r3 = TestDiskRegion { td: cut_td.clone(), base_sector: lun3_base as u64 };
        let mut r5 = TestDiskRegion { td: cut_td, base_sector: lun5_base as u64 };
        let a = read_slot_attr(&mut r3, cap, BootSlot::A).unwrap_or_else(|_| panic!("exact cut {cut}: LUN 3 attr"));
        let b = read_slot_attr(&mut r5, cap, BootSlot::B).unwrap_or_else(|_| panic!("exact cut {cut}: LUN 5 attr"));
        assert!(!(a.active() && b.active()), "exact cut {cut}: dual-active window!");
        assert!(a.bootable() || b.bootable(), "exact cut {cut}: zero bootable slots!");
        match GptBootModel::choose_slot(&mut r3, cap, &mut r5, cap).unwrap() {
            Some(BootSlot::A) => exact_a += 1,
            Some(BootSlot::B) => exact_b += 1,
            None => panic!("exact cut {cut}: choose_slot returned None"),
        }
        let retry_td = crate::testdisk::TestDisk::from_image(replay.clone());
        let mut rr3 = TestDiskRegion { td: retry_td.clone(), base_sector: lun3_base as u64 };
        let mut rr5 = TestDiskRegion { td: retry_td.clone(), base_sector: lun5_base as u64 };
        switch_active_slot(&mut rr3, cap, &mut rr5, cap, BootSlot::A, false)
            .unwrap_or_else(|_| panic!("exact cut {cut}: retry failed"));
        assert_eq!(retry_td.image(), completed_switch, "exact cut {cut}: retry did not converge");

        if let Some(crate::testdisk::Op::Write { lba, data }) = st.log.get(cut) {
            let at = *lba as usize * 512;
            replay[at..at + data.len()].copy_from_slice(data);
        }
    }
    assert!(exact_a > 0 && exact_b > 0, "exact cuts should span both A ({exact_a}) and B ({exact_b})");

    // 2b. Randomized sub-sector tear & unflushed-reorder sweep (`testdisk::sweep`):
    //     Every cut keeps `violetdata` untouched and >=1 CRC-valid GPT on BOTH LUNs;
    //     whenever both copies decode, no dual-active window exists and retry converges bit-for-bit;
    //     on a sub-sector tear mid-16B-GUID or mid-header, `switch_active_slot` fails closed without damaging peers.
    let mut bootable_a = 0usize;
    let mut bootable_b = 0usize;
    let mut switch_converged = 0usize;
    let images = crate::testdisk::sweep(&st.base, &st.log, |cut, cut_img| {
        assert!(cut_img[violetdata_base * 512..].iter().all(|&b| b == 0x5c), "switch cut {cut}: violetdata touched");
        let p3 = gpt_copy_valid_region(&cut_img, lun3_base, 1, 2);
        let b3 = gpt_copy_valid_region(&cut_img, lun3_base, (cap - 1) as usize, (cap - 2) as usize);
        let p5 = gpt_copy_valid_region(&cut_img, lun5_base, 1, 2);
        let b5 = gpt_copy_valid_region(&cut_img, lun5_base, (cap - 1) as usize, (cap - 2) as usize);
        assert!(p3 || b3, "switch cut {cut}: BOTH LUN 3 GPT copies damaged");
        assert!(p5 || b5, "switch cut {cut}: BOTH LUN 5 GPT copies damaged");
        let cut_td = crate::testdisk::TestDisk::from_image(cut_img.clone());
        let mut r3 = TestDiskRegion { td: cut_td.clone(), base_sector: lun3_base as u64 };
        let mut r5 = TestDiskRegion { td: cut_td, base_sector: lun5_base as u64 };
        if let (Ok(a), Ok(b)) = (read_slot_attr(&mut r3, cap, BootSlot::A), read_slot_attr(&mut r5, cap, BootSlot::B)) {
            assert!(!(a.active() && b.active()), "switch cut {cut}: dual-active window!");
            assert!(a.bootable() || b.bootable(), "switch cut {cut}: zero bootable slots!");
            match GptBootModel::choose_slot(&mut r3, cap, &mut r5, cap).unwrap() {
                Some(BootSlot::A) => bootable_a += 1,
                Some(BootSlot::B) => bootable_b += 1,
                None => panic!("switch cut {cut}: choose_slot returned None"),
            }
            let retry_td = crate::testdisk::TestDisk::from_image(cut_img);
            let mut rr3 = TestDiskRegion { td: retry_td.clone(), base_sector: lun3_base as u64 };
            let mut rr5 = TestDiskRegion { td: retry_td.clone(), base_sector: lun5_base as u64 };
            if switch_active_slot(&mut rr3, cap, &mut rr5, cap, BootSlot::A, false).is_ok() {
                assert_eq!(retry_td.image(), completed_switch, "switch cut {cut}: retry did not converge");
                switch_converged += 1;
            } else {
                let after = retry_td.image();
                assert!(
                    gpt_copy_valid_region(&after, lun3_base, 1, 2)
                        || gpt_copy_valid_region(&after, lun3_base, (cap - 1) as usize, (cap - 2) as usize),
                    "switch cut {cut}: LUN 3 peer damaged on failed retry"
                );
                assert!(
                    gpt_copy_valid_region(&after, lun5_base, 1, 2)
                        || gpt_copy_valid_region(&after, lun5_base, (cap - 1) as usize, (cap - 2) as usize),
                    "switch cut {cut}: LUN 5 peer damaged on failed retry"
                );
            }
        }
    });
    assert!(
        images > 20 && bootable_a > 0 && bootable_b > 0 && switch_converged > 20,
        "images={images} a={bootable_a} b={bootable_b} converged={switch_converged}"
    );
}

fn make_v4_ramdisk_image(kernel_size: u32, ramdisk_size: u32, stamp_seed: u8) -> (Vec<u8>, [u8; 40]) {
    let k_aligned = ((kernel_size as usize) + 4095) & !4095;
    let r_aligned = ((ramdisk_size as usize) + 4095) & !4095;
    let total = 4096 + k_aligned + r_aligned;
    let (mut s0, s8, stamp) = v4_head(kernel_size, stamp_seed);
    s0[12..16].copy_from_slice(&ramdisk_size.to_le_bytes());
    let mut img = vec![0u8; total];
    img[..512].copy_from_slice(&s0);
    img[4096..4096 + 512].copy_from_slice(&s8);
    for (i, b) in img[4096 + 512..].iter_mut().enumerate() {
        *b = stamp_seed.wrapping_add((i & 0xff) as u8);
    }
    (img, stamp)
}

fn build_boot_lun_with_init_boot(
    slot: slot_health::BootSlot,
    boot_attr: u8,
    use_inactive_guids: bool,
    stamp_seed: u8,
    init_boot_ramdisk_size: u32,
) -> (Disk, u32, [u8; 40], u64, u64) {
    let suf = match slot {
        slot_health::BootSlot::A => "a",
        slot_health::BootSlot::B => "b",
    };
    let cap = 256u32;
    let mut names: Vec<String> = slot_health::REQUIRED_BOOT_LUN_PARTS
        .iter()
        .map(|(base, _)| format!("{base}_{suf}"))
        .collect();
    names.push(format!("boot_{suf}"));

    let mut specs = Vec::new();
    let mut next_blk = 4u64;
    for (i, n) in names.iter().enumerate() {
        let is_boot = i == names.len() - 1;
        let len_blks = if is_boot { 64u64 } else { 2u64 };
        let guid = if use_inactive_guids {
            slot_health::INACTIVE_TYPE_GUID
        } else {
            active_guid_for(i)
        };
        specs.push(PartSpec {
            name: n,
            guid,
            first_blk: next_blk,
            last_blk: next_blk + len_blks - 1,
            attr: if is_boot { boot_attr } else { 0 },
        });
        next_blk += len_blks;
    }
    let init_boot_sec = specs[specs.len() - 2].first_blk * 8;
    let boot_sec = specs[specs.len() - 1].first_blk * 8;
    let mut disk = build_gpt_lun(cap, &specs);
    for (i, &(_, magic)) in slot_health::REQUIRED_BOOT_LUN_PARTS.iter().enumerate() {
        disk.sectors.insert(specs[i].first_blk * 8, magic_sector(magic));
    }
    let mut ib_s0 = [0u8; 512];
    ib_s0[..8].copy_from_slice(b"ANDROID!");
    ib_s0[12..16].copy_from_slice(&init_boot_ramdisk_size.to_le_bytes());
    ib_s0[20..24].copy_from_slice(&1584u32.to_le_bytes());
    ib_s0[40..44].copy_from_slice(&4u32.to_le_bytes());
    ib_s0[256] = 0x5a;
    disk.sectors.insert(init_boot_sec, ib_s0);
    for sec in 1..8u64 {
        disk.sectors.insert(init_boot_sec + sec, [if init_boot_ramdisk_size > 0 { 0xa5 } else { 0 }; 512]);
    }
    let (s0, s8, stamp) = v4_head(4096, stamp_seed);
    disk.sectors.insert(boot_sec, s0);
    disk.sectors.insert(boot_sec + 8, s8);
    (disk, cap, stamp, init_boot_sec, boot_sec)
}

#[test]
fn fogona_ramdisk_ab_switch_stubs_only_target_init_boot_and_preserves_running_slot() {
    use super::slotwrite::{sha256::Sha256, FogonaAbUpdater};
    use slot_health::{
        detect_running_slot_luns, mark, verify_slot_firmware_luns, BootSlot, UNBOOTABLE_ATTR,
    };

    for start_slot in [BootSlot::A, BootSlot::B] {
        let target_slot = start_slot.other();
        let (x1, cap1) = build_xbl_lun(BootSlot::A, true);
        let (x2, cap2) = build_xbl_lun(BootSlot::B, true);
        let (b3, cap3, stamp_a, init_a_sec, boot_a_sec) = if start_slot == BootSlot::A {
            build_boot_lun_with_init_boot(BootSlot::A, 0x47, false, 0x11, 2_009_545)
        } else {
            build_boot_lun_with_init_boot(BootSlot::A, UNBOOTABLE_ATTR, true, 0x11, 2_009_545)
        };
        let (b5, cap5, stamp_b, init_b_sec, boot_b_sec) = if start_slot == BootSlot::B {
            build_boot_lun_with_init_boot(BootSlot::B, 0x47, false, 0x22, 2_009_545)
        } else {
            build_boot_lun_with_init_boot(BootSlot::B, UNBOOTABLE_ATTR, true, 0x22, 2_009_545)
        };
        let target_first_sector = if target_slot == BootSlot::A { boot_a_sec } else { boot_b_sec };
        let run_stamp = if start_slot == BootSlot::A { stamp_a } else { stamp_b };
        let mut dev = FogonaUfs {
            lun1: x1,
            cap1,
            lun2: x2,
            cap2,
            lun3: b3,
            cap3,
            lun5: b5,
            cap5,
            boot_lun_en: start_slot.ufs_boot_lun_en(),
            flushes: 0,
            running: start_slot,
            target_first_sector,
            stamp: run_stamp,
            lun_stuck: false,
            power: usize::MAX,
            blind: None,
        };
        let (run_init_sec, tgt_init_sec) = if start_slot == BootSlot::A {
            (init_a_sec, init_b_sec)
        } else {
            (init_b_sec, init_a_sec)
        };
        let run_init_before: Vec<Sector> = {
            let rd = if start_slot == BootSlot::A { &dev.lun3 } else { &dev.lun5 };
            (0..8u64).map(|i| rd.sectors[&(run_init_sec + i)]).collect()
        };

        assert_eq!(verify_slot_firmware_luns(&mut dev, target_slot), Ok(()));
        let info = detect_running_slot_luns(&mut dev, &run_stamp).unwrap();
        let mut u = FogonaAbUpdater::new(Some((info.running.slot.index(), info.target.sectors)));
        let (img, new_stamp) = make_v4_ramdisk_image(4096, 16384, 0x77);
        let sectors = (img.len() / 512) as u32;
        u.write_bytes(&mut dev, info.target.sectors - 1, &[0x99u8; 512]).unwrap();
        u.write_bytes(&mut dev, 0, &img).unwrap();
        assert_eq!(u.hash(&mut dev, 0, sectors), Ok(sectors));
        let mut h = Sha256::new();
        h.update(&img);
        u.switch(&mut dev, sectors, &h.finish()).unwrap();

        // Target init_boot_<target> is stubbed to a clean 4 KiB empty boot v4 header (`ramdisk_size = 0`).
        let tgt_lun = if target_slot == BootSlot::A { &dev.lun3 } else { &dev.lun5 };
        let stub_s0 = tgt_lun.sectors[&tgt_init_sec];
        assert_eq!(&stub_s0[..8], b"ANDROID!");
        assert_eq!(u32::from_le_bytes(stub_s0[8..12].try_into().unwrap()), 0);
        assert_eq!(u32::from_le_bytes(stub_s0[12..16].try_into().unwrap()), 0);
        assert_eq!(u32::from_le_bytes(stub_s0[20..24].try_into().unwrap()), 1584);
        assert_eq!(u32::from_le_bytes(stub_s0[40..44].try_into().unwrap()), 4);
        assert_eq!(stub_s0[256], 0);
        for sec in 1..8u64 {
            assert_eq!(tgt_lun.sectors[&(tgt_init_sec + sec)], [0u8; 512]);
        }

        // Running slot's init_boot_<running> is untouched for rollback!
        let run_lun = if start_slot == BootSlot::A { &dev.lun3 } else { &dev.lun5 };
        for i in 0..8u64 {
            assert_eq!(run_lun.sectors[&(run_init_sec + i)], run_init_before[i as usize]);
        }

        // Mark new slot successful and verify re-staging onto the previously running slot works too.
        {
            let (td, tcap) = dev.lun_mut(target_slot.boot_lun()).unwrap();
            assert_eq!(mark(td, tcap, &new_stamp), Ok(true));
        }
        let info_back = dev.open_ab(&new_stamp).unwrap();
        assert_eq!(info_back.running.slot, target_slot);
    }
}

#[test]
fn fogona_ramdisk_switch_stubs_init_boot_even_with_interrupted_guid_swap() {
    use slot_health::{switch_active_slot, BootSlot, INACTIVE_TYPE_GUID, UNBOOTABLE_ATTR};

    let (mut lun3, cap3, _, _, _) =
        build_boot_lun_with_init_boot(BootSlot::A, 0x47, false, 0x11, 2_009_545);
    let (mut lun5, cap5, _, init_b_sec, boot_b_sec) =
        build_boot_lun_with_init_boot(BootSlot::B, UNBOOTABLE_ATTR, true, 0x22, 2_009_545);

    // Stage a non-zero ramdisk v4 image into boot_b.
    let (img, _) = make_v4_ramdisk_image(4096, 16384, 0x77);
    for (sec_idx, chunk) in img.chunks_exact(512).enumerate() {
        lun5.sectors
            .insert(boot_b_sec + sec_idx as u64, chunk.try_into().unwrap());
    }

    // Simulate an interrupted GUID swap on LUN 5 where the backup GPT already holds active
    // Type GUIDs on init_boot_b & boot_b while the
    // primary GPT still holds INACTIVE_TYPE_GUID.
    let init_idx = slot_health::REQUIRED_BOOT_LUN_PARTS.len() - 1;
    let boot_idx = init_idx + 1;
    let backup_tbl_sec = (u64::from(cap5) - 2) * 8;
    let mut backup_entries = [0u8; 4096];
    for s in 0..8usize {
        backup_entries[s * 512..(s + 1) * 512]
            .copy_from_slice(&lun5.sectors[&(backup_tbl_sec + s as u64)]);
    }
    assert_eq!(
        &backup_entries[init_idx * 128..init_idx * 128 + 16],
        &INACTIVE_TYPE_GUID
    );
    backup_entries[init_idx * 128..init_idx * 128 + 16]
        .copy_from_slice(&active_guid_for(init_idx));
    backup_entries[boot_idx * 128..boot_idx * 128 + 16]
        .copy_from_slice(&active_guid_for(boot_idx));
    for (s, chunk) in backup_entries.chunks_exact(512).enumerate() {
        lun5.sectors
            .insert(backup_tbl_sec + s as u64, chunk.try_into().unwrap());
    }
    let backup_hdr_sec = (u64::from(cap5) - 1) * 8;
    let mut bh = lun5.sectors[&backup_hdr_sec];
    bh[88..92].copy_from_slice(&crc32(&backup_entries).to_le_bytes());
    bh[16..20].fill(0);
    let bh_crc = crc32(&bh[..92]);
    bh[16..20].copy_from_slice(&bh_crc.to_le_bytes());
    lun5.sectors.insert(backup_hdr_sec, bh);

    switch_active_slot(&mut lun3, cap3, &mut lun5, cap5, BootSlot::A, false).unwrap();

    // Verify init_boot_b was still detected and stubbed despite the interrupted GUID swap!
    let stub_s0 = lun5.sectors[&init_b_sec];
    assert_eq!(&stub_s0[..8], b"ANDROID!");
    assert_eq!(u32::from_le_bytes(stub_s0[8..12].try_into().unwrap()), 0);
    assert_eq!(u32::from_le_bytes(stub_s0[12..16].try_into().unwrap()), 0);
    assert_eq!(u32::from_le_bytes(stub_s0[20..24].try_into().unwrap()), 1584);
    assert_eq!(u32::from_le_bytes(stub_s0[40..44].try_into().unwrap()), 4);
    for sec in 1..8u64 {
        assert_eq!(lun5.sectors[&(init_b_sec + sec)], [0u8; 512]);
    }
}

#[test]
fn fogona_ab_updater_enforces_96_mib_and_partition_capacity_ceiling() {
    use super::slotwrite::{Error, FogonaAbUpdater};
    use slot_health::BootSlot;

    let (mut dev, stamp_a, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    let info = dev.open_ab(&stamp_a).unwrap();
    let mut u = FogonaAbUpdater::new(Some((info.running.slot.index(), info.target.sectors)));

    // Accepts non-zero ramdisk_size that fits both BOOT_V4_MAX_BYTES and `(cap - 1) * 512`.
    let (fit_img, _) = make_v4_ramdisk_image(4096, 8192, 0x33);
    assert_eq!(u.write_bytes(&mut dev, 0, &fit_img), Ok(()));

    // Rejects header whose padded kernel + ramdisk exceeds `(cap - 1) * 512`.
    let (mut dev2, stamp_a2, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    let mut u2 = FogonaAbUpdater::new(Some((info.running.slot.index(), info.target.sectors)));
    let mut too_big_part = fit_img[..9 * 512].to_vec();
    let cap_bytes = u32::try_from((u64::from(info.target.sectors) - 1) * 512).unwrap();
    too_big_part[12..16].copy_from_slice(&cap_bytes.to_le_bytes());
    assert_eq!(
        u2.write_bytes(&mut dev2, 0, &too_big_part),
        Err(Error::Metadata(super::slotwrite::slot::Error::Magic))
    );

    // Rejects header exceeding global 96 MiB - 4 KiB ceiling even on a large partition, and u32 overflow.
    let large_cap_sectors: u32 = 196_608;
    for bad_ramdisk in [96 * 1024 * 1024 - 8192u32, u32::MAX] {
        let (mut dev3, _, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
        let mut u3 = FogonaAbUpdater::new(Some((info.running.slot.index(), large_cap_sectors)));
        let mut bad = fit_img[..512].to_vec();
        bad[12..16].copy_from_slice(&bad_ramdisk.to_le_bytes());
        assert_eq!(
            u3.write_bytes(&mut dev3, 0, &bad),
            Err(Error::Metadata(super::slotwrite::slot::Error::Magic))
        );
    }
    let _ = stamp_a2;
}

#[test]
fn extra_map_reports_peers_and_refuses_ambiguous_entries() {
    use slot_health::{extra_map, BootSlot};
    let part = |name, first_blk, last_blk, attr| PartSpec { name, guid: active_guid_for(1), first_blk, last_blk, attr };
    let mut lun = build_gpt_lun(128, &[part("modem_b", 4, 11, 4), part("fsg_b", 12, 12, 0), part("modem_a", 13, 14, 0)]);
    let map = extra_map(&mut lun, 128, BootSlot::B).unwrap();
    let modem = map[0].unwrap();
    assert_eq!((modem.name, modem.first, modem.blocks, modem.attr), ("modem", 4, 8, 4));
    assert_eq!(map[1].unwrap().blocks, 1);
    assert!(map[2..].iter().all(Option::is_none));
    let mut twice = build_gpt_lun(128, &[part("modem_b", 4, 5, 0), part("modem_b", 6, 7, 0)]);
    assert!(extra_map(&mut twice, 128, BootSlot::B).is_err());
    let mut outside = build_gpt_lun(128, &[part("modem_b", 4, 127, 0)]);
    assert!(extra_map(&mut outside, 128, BootSlot::B).is_err());
}
