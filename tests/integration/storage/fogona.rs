//! An in-memory UFS LUN with a fragmented Android logical partition.
use super::slotwrite::sha256::Sha256;
use crate::fogona_layout::{find, SECTORS};
use crate::journal::{crc32, Sector};
use std::collections::BTreeMap;

const CAPACITY: u32 = 256_000; // 4 KiB blocks
const SUPER: u64 = 256 * 8;
const SUPER_SIZE: u64 = 200_000 * 8;

fn le32(buf: &mut [u8], at: usize, v: u32) {
    buf[at..at + 4].copy_from_slice(&v.to_le_bytes());
}
fn le64(buf: &mut [u8], at: usize, v: u64) {
    buf[at..at + 8].copy_from_slice(&v.to_le_bytes());
}
fn sha(bytes: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(bytes);
    h.finish()
}

fn metadata(other_start: u64) -> [u8; 4096] {
    let mut page = [0; 4096];
    let (h, b) = page.split_at_mut(256);
    le32(h, 0, 0x414c5030);
    h[4..8].copy_from_slice(&[10, 0, 2, 0]);
    le32(h, 8, 256);
    let mut next = 0;
    for (i, (count, size)) in [(2, 52), (3, 24), (1, 48), (1, 64)].into_iter().enumerate() {
        let at = 80 + i * 12;
        le32(h, at, next);
        le32(h, at + 4, count);
        le32(h, at + 8, size);
        next += count * size;
    }
    b[..10].copy_from_slice(b"system_a\0\0");
    le32(b, 36, 1);
    le32(b, 44, 1);
    b[52..62].copy_from_slice(b"violetdata");
    le32(b, 92, 1);
    le32(b, 96, 2);
    for (i, (first, len)) in [(other_start, 8), (4096, 1024), (8192, SECTORS - 1024)]
        .into_iter()
        .enumerate()
    {
        let at = 104 + i * 24;
        le64(b, at, len);
        le64(b, at + 12, first);
    }
    b[176..183].copy_from_slice(b"default");
    let d = &mut b[224..288];
    le64(d, 0, 2048);
    le64(d, 16, SUPER_SIZE * 512);
    d[24..29].copy_from_slice(b"super");
    le32(h, 44, next);
    h[48..80].copy_from_slice(&sha(&b[..next as usize]));
    let sum = sha(h);
    h[12..44].copy_from_slice(&sum);
    page
}

struct Lun(BTreeMap<u64, Sector>);
impl Lun {
    fn new() -> Self {
        let mut disk = Self(BTreeMap::new());
        let mut e = [0; 512];
        e[0] = 1;
        le64(&mut e, 32, SUPER / 8);
        le64(&mut e, 40, (SUPER + SUPER_SIZE) / 8 - 1);
        e[56..66].copy_from_slice(b"s\0u\0p\0e\0r\0");
        let mut h = [0; 512];
        h[..8].copy_from_slice(b"EFI PART");
        le32(&mut h, 8, 0x10000);
        le32(&mut h, 12, 92);
        le64(&mut h, 24, 1);
        le64(&mut h, 32, u64::from(CAPACITY) - 1);
        le64(&mut h, 40, 6);
        le64(&mut h, 48, u64::from(CAPACITY) - 6);
        le64(&mut h, 72, 2);
        le32(&mut h, 80, 4);
        le32(&mut h, 84, 128);
        le32(&mut h, 88, crc32(&e));
        let sum = crc32(&h[..92]);
        le32(&mut h, 16, sum);
        disk.0.insert(8, h);
        disk.0.insert(16, e);
        let mut g = [0; 512];
        le32(&mut g, 0, 0x616c4467);
        le32(&mut g, 4, 52);
        le32(&mut g, 40, 65536);
        le32(&mut g, 44, 3);
        le32(&mut g, 48, 4096);
        let sum = sha(&g[..52]);
        g[8..40].copy_from_slice(&sum);
        disk.0.insert(SUPER + 8, g);
        disk.0.insert(SUPER + 16, g);
        for slot in [0, 1, 3, 4] {
            disk.set_slot(slot, &metadata(2048));
        }
        disk
    }
    fn set_slot(&mut self, slot: u64, data: &[u8; 4096]) {
        for (i, sec) in data.chunks_exact(512).enumerate() {
            self.0
                .insert(SUPER + 24 + slot * 128 + i as u64, sec.try_into().unwrap());
        }
    }
    fn mount(&self) -> Option<crate::fogona_layout::Allocation> {
        find(
            |n| Ok(self.0.get(&n).copied().unwrap_or([0; 512])),
            CAPACITY,
        )
        .ok()
    }
}

#[test]
fn fragmented_volume_stays_within_its_allocated_extents() {
    let map = Lun::new().mount().unwrap();
    assert_eq!(map.address(0), Some(SUPER + 4096));
    assert_eq!(map.address(1023), Some(SUPER + 5119));
    assert_eq!(map.address(1024), Some(SUPER + 8192));
    assert_eq!(
        map.address(SECTORS as usize - 1),
        Some(SUPER + 8192 + SECTORS - 1025)
    );
    assert_eq!(map.address(SECTORS as usize), None);
}

#[test]
fn refuses_other_slot_conflicts_or_missing_active_backup() {
    let mut disk = Lun::new();
    disk.set_slot(1, &metadata(4096));
    assert!(disk.mount().is_none());
    disk.set_slot(1, &metadata(2048));
    disk.set_slot(3, &[0; 4096]);
    assert!(disk.mount().is_none());
}

#[test]
fn corrupt_gpt_or_logical_partition_checksum_disables_writes() {
    for (lba, offset) in [
        (8, 18),
        (16, 57),
        (SUPER + 8, 8),
        (SUPER + 24, 48),
        (SUPER + 24, 480),
    ] {
        let mut disk = Lun::new();
        disk.0.get_mut(&lba).unwrap()[offset] ^= 1;
        assert!(disk.mount().is_none());
    }
}

#[test]
fn daily_maps_only_explicitly_claimed_userdata_and_excludes_the_claim_block() {
    use crate::fogona_layout::{find_daily, APP_FIRST, APP_SECTORS, CLAIM, CLAIM_V1};
    // Sparse backing keeps the test's memory independent of advertised capacity.
    let mut disk = Lun::new();
    let capacity = 15_000_000;
    let start = 220_000;
    let last = capacity - 6;
    let entries = disk.0.get_mut(&16).unwrap();
    let userdata = &mut entries[128..256];
    userdata[0] = 2;
    le64(userdata, 32, start);
    le64(userdata, 40, last);
    userdata[56..72].copy_from_slice(b"u\0s\0e\0r\0d\0a\0t\0a\0");
    let sum = crc32(entries);
    let header = disk.0.get_mut(&8).unwrap();
    le64(header, 32, capacity - 1);
    le64(header, 48, last);
    le32(header, 88, sum);
    le32(header, 16, 0);
    let sum = crc32(&header[..92]);
    le32(header, 16, sum);

    let unclaimed = |d: &Lun| crate::fogona_layout::unclaimed_userdata(
        |s| Ok(d.0.get(&s).copied().unwrap_or([0; 512])), capacity as u32,
    ).unwrap();
    assert!(unclaimed(&disk));
    let daily = |d: &Lun| find_daily(|s| Ok(d.0.get(&s).copied().unwrap_or([0; 512])), capacity as u32).unwrap();
    assert_eq!(daily(&disk).address(SECTORS as usize), None);
    let mut marker = [0; 512];
    marker[..CLAIM.len()].copy_from_slice(CLAIM);
    disk.0.insert(start * 8, marker);
    assert!(!unclaimed(&disk));
    let map = daily(&disk);
    let count = (last - start) * 8;
    let data = start * 8 + 8 + (map.data_offset() as u64 - SECTORS);
    assert_eq!(map.data_offset() - APP_FIRST, APP_SECTORS);
    assert_eq!(APP_SECTORS as u64 * 512, 10_000_003_072);
    assert_eq!(map.address(map.data_offset() - 1), Some(data - 1));
    assert_eq!(map.address(map.data_offset()), Some(data));
    assert_eq!(map.userdata(), Some((data as u32, ((last + 1) * 8 - data) as u32)));
    assert_eq!(map.address(SECTORS as usize), Some(start * 8 + 8));
    assert_eq!(map.address((SECTORS + count - 1) as usize), Some((last + 1) * 8 - 1));
    assert_eq!(map.address((SECTORS + count) as usize), None);
    let legacy = find(|s| Ok(disk.0.get(&s).copied().unwrap_or([0; 512])), capacity as u32).unwrap();
    assert_eq!(legacy.address(SECTORS as usize), None);
    marker[..CLAIM_V1.len()].copy_from_slice(CLAIM_V1);
    disk.0.insert(start * 8, marker);
    let v1 = daily(&disk);
    assert_eq!(v1.data_offset(), SECTORS as usize);
    assert_eq!(v1.userdata(), Some(((start * 8 + 8) as u32, count as u32)));
    disk.0.get_mut(&(start * 8)).unwrap()[CLAIM.len()] = 1;
    assert_eq!(daily(&disk).userdata(), None);
    assert!(!unclaimed(&disk)); // damaged claim still excludes new-stock setup
}

#[test]
fn stock_requires_all_logical_metadata_copies_to_agree_on_absence() {
    fn stock(start: u64) -> [u8; 4096] {
        let mut page = metadata(start);
        let (header, body) = page.split_at_mut(256);
        body[52..62].copy_from_slice(b"product_a\0");
        header[48..80].copy_from_slice(&sha(&body[..288]));
        header[12..44].fill(0);
        let sum = sha(header);
        header[12..44].copy_from_slice(&sum);
        page
    }
    let mut disk = Lun::new();
    let missing = |disk: &Lun| {
        find(|n| Ok(disk.0.get(&n).copied().unwrap_or([0; 512])), CAPACITY).unwrap_err()
    };
    for slot in [0, 1, 3, 4] {
        disk.set_slot(slot, &stock(2048));
    }
    assert_eq!(missing(&disk), b"NO VIOLETDATA");
    for slot in 1..6 {
        disk.set_slot(slot, &metadata(2048));
        assert_eq!(missing(&disk), b"UFS PARTITION MAP");
        if slot % 3 == 2 {
            disk.set_slot(slot, &[0; 4096]);
        } else {
            disk.set_slot(slot, &stock(2048));
        }
    }
    disk.set_slot(3, &stock(2056)); // valid backup, different allocation
    assert_eq!(missing(&disk), b"UFS PARTITION MAP");
    disk.set_slot(3, &stock(2048));
    let error = find(|n| {
        if n == SUPER + 24 + 5 * 128 + 7 {
            return Err(());
        }
        Ok(disk.0.get(&n).copied().unwrap_or([0; 512]))
    }, CAPACITY).unwrap_err();
    assert_eq!(error, b"UFS READ");
}

/// `violet-moto reset` erases only while nothing waits in misc. A phone that
/// came from userspace Fastboot still says "bootonce-bootloader" there.
#[test]
fn a_reset_waits_for_android_but_not_for_a_restart_to_the_bootloader() {
    use crate::fogona_layout::reset_layout;
    const END: u64 = 15_000_000;
    const USERDATA: u64 = 220_000;
    const MISC: u64 = 210_000;
    let mut disk = Lun::new();
    let entries = disk.0.get_mut(&16).unwrap();
    for (entry, id, first, last, name) in [
        (1, 2, USERDATA, END - 6, &b"u\0s\0e\0r\0d\0a\0t\0a\0"[..]),
        (2, 3, MISC, MISC + 255, &b"m\0i\0s\0c\0"[..]),
    ] {
        let part = &mut entries[entry * 128..(entry + 1) * 128];
        part[0] = id;
        le64(part, 32, first);
        le64(part, 40, last);
        part[56..56 + name.len()].copy_from_slice(name);
    }
    let sum = crc32(entries);
    let header = disk.0.get_mut(&8).unwrap();
    le64(header, 32, END - 1);
    le64(header, 48, END - 6);
    le32(header, 88, sum);
    le32(header, 16, 0);
    let sum = crc32(&header[..92]);
    le32(header, 16, sum);
    let bytes = (END - 5 - USERDATA) * 4096;
    let reset = |command: &[u8]| {
        let mut misc = [0; 512];
        misc[..command.len()].copy_from_slice(command);
        reset_layout(
            |s| Ok(if s == MISC * 8 { misc } else { disk.0.get(&s).copied().unwrap_or([0; 512]) }),
            END as u32,
            bytes,
        )
        .map(|layout| layout.format_blocks().count())
    };
    let blocks = reset(b"").unwrap();
    assert_eq!(reset(b"bootonce-bootloader"), Ok(blocks));
    for waiting in [&b"boot-recovery"[..], b"boot-fastboot", b"update-radio", b"bootonce-bootloader2", b"bootonce", b"bootonce-bootloader\0x", b"\0x"] {
        assert_eq!(reset(waiting), Err(&b"pending bootloader command"[..]), "{waiting:?}");
    }
}
