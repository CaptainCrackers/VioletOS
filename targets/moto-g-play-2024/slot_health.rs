//! Fogona (Moto G Play 2024, XT2413-2 RETUS, SM6225) A<->B UFS slot management.
//!
//! Hardware UFS LUN layout (from RETUS `U1TFS34.100-35-14-1-21` `gpt.bin`):
//! - LUN 1: `xbl_a`, `xbl_config_a` (Boot LUN A, `bBootLunEn = 1`)
//! - LUN 2: `xbl_b`, `xbl_config_b` (Boot LUN B, `bBootLunEn = 2`)
//! - LUN 3: slot A bootloader firmware (`tz_a`, `rpm_a`, `hyp_a`, `keymaster_a`,
//!   `prov_a`, `abl_a`, `uefisecapp_a`, `devcfg_a`, `qupfw_a`, `storsec_a`),
//!   ABL boot-chain (`dtbo_a`, `vendor_boot_a`, `vbmeta_a`), and `boot_a` (96 MiB)
//! - LUN 4: unsuffixed data/misc/super (`violetdata`, `userdata`)
//! - LUN 5: slot B mirror of LUN 3 (`tz_b`..`storsec_b`, `dtbo_b`, `vendor_boot_b`,
//!   `vbmeta_b`, `boot_b`)
//!
//! Motorola's `libboot_control_qti.so` / ABL GPT path encodes A/B slot attributes
//! in byte 54 of the `boot_a`/`boot_b` GPT partition entry (GPT attribute bits 48..55):
//!   bits 0..1  priority (0..3)
//!   bit  2     active (0x04)
//!   bits 3..5  tries remaining (0..7)
//!   bit  6     successful boot (0x40)
//!   bit  7     unbootable (0x80)
//!
//! Inactive slot partitions on SM6225 carry Qualcomm's inactive Type GUID
//! (`77036cd4-03d5-42bb-8ed1-37e5a88baa34`); switching active slots updates byte 54
//! on both `boot_a`/`boot_b`, swaps active/inactive Type GUIDs across LUN 3 and
//! LUN 5 when present, and switches UFS `bBootLunEn` (`1` for A, `2` for B).
//!
//! All GPT mutations operate only on matching, CRC-checked primary/backup metadata,
//! update the backup copy first (unless repairing an interrupted primary), and
//! flush/verify every sector written.
#![allow(dead_code)]

use crate::journal::{crc32, crc_update, Sector};

pub const XBL_A_LUN: u8 = 1;
pub const XBL_B_LUN: u8 = 2;
pub const BOOT_A_LUN: u8 = 3;
pub const DATA_LUN: u8 = 4;
pub const BOOT_B_LUN: u8 = 5;

pub const ATTR_PRIORITY_MASK: u8 = 0x03;
pub const ATTR_ACTIVE: u8 = 0x04;
pub const ATTR_TRIES_SHIFT: u8 = 3;
pub const ATTR_TRIES_MASK: u8 = 0x38;
pub const ATTR_SUCCESSFUL: u8 = 0x40;
pub const ATTR_UNBOOTABLE: u8 = 0x80;

pub const TRIAL_TRIES: u8 = 6;
/// Active counted trial: priority=3, active=1, tries=6, successful=0, unbootable=0 (`0x37`).
pub const TRIAL_ATTR: u8 = 3 | ATTR_ACTIVE | (TRIAL_TRIES << ATTR_TRIES_SHIFT);
/// Unbootable guard before writing an inactive slot: unbootable=1, active=0, tries=0, successful=0 (`0x80`).
pub const UNBOOTABLE_ATTR: u8 = ATTR_UNBOOTABLE;
/// Fallback priority kept for the proven running slot when switching to the inactive slot.
pub const FALLBACK_PRIORITY: u8 = 2;

/// A system that is only tried ("Try it first") has one boot try, which its
/// first start spends: whatever restarts the phone next, the bootloader finds
/// none left and starts the other slot, with none of our code involved.
pub const TRY_TRIES: u8 = 1;
/// Active, priority=3, one try, not successful, not unbootable (`0x0f`).
pub const TRY_ATTR: u8 = 3 | ATTR_ACTIVE | (TRY_TRIES << ATTR_TRIES_SHIFT);
/// Priority kept for the proven slot that a try goes back to. With one try or
/// none left here it is what tells a try from the last of a trial's starts
/// (`is_try`): only a switch to a try writes it.
pub const TRY_FALLBACK_PRIORITY: u8 = 1;

/// Qualcomm SM6225 GPT Partition Type GUID for inactive A/B partitions
/// (`77036cd4-03d5-42bb-8ed1-37e5a88baa34`, GPT mixed-endian).
pub const INACTIVE_TYPE_GUID: [u8; 16] = [
    0xd4, 0x6c, 0x03, 0x77, 0xd5, 0x03, 0xbb, 0x42,
    0x8e, 0xd1, 0x37, 0xe5, 0xa8, 0x8b, 0xaa, 0x34,
];

const BOOT_A_UTF16: &[u8; 12] = b"b\0o\0o\0t\0_\0a\0";
const BOOT_B_UTF16: &[u8; 12] = b"b\0o\0o\0t\0_\0b\0";

/// Maximum signed-OTA Fogona Android v4 boot image bytes (`96 MiB` partition minus 4 KiB VOT1 manifest tail).
pub const BOOT_V4_MAX_BYTES: u64 = (96 * 1024 * 1024) - 4096;

/// Expected first-sector header magic for a critical target-slot firmware partition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PartMagic {
    /// ELF header (`\x7fELF`) — XBL, XBL config, TZ, RPM, HYP, Keymaster, Prov, ABL, UEFIsecapp, Devcfg, QUPfw, Storsec.
    Elf,
    /// Android DTBO table header (`0xd7b7ab1e` big-endian).
    Dtbo,
    /// Android vendor boot header (`VNDRBOOT`).
    VendorBoot,
    /// Android init_boot (including an empty v4 stub) or recovery.
    Android,
    /// Android Verified Boot metadata header (`AVB0`).
    Vbmeta,
}

impl PartMagic {
    pub fn matches(self, sector: &Sector) -> bool {
        match self {
            Self::Elf => &sector[..4] == b"\x7fELF",
            Self::Dtbo => &sector[..4] == b"\xd7\xb7\xab\x1e",
            Self::Android => &sector[..8] == b"ANDROID!",
            Self::VendorBoot => &sector[..8] == b"VNDRBOOT",
            Self::Vbmeta => &sector[..4] == b"AVB0",
        }
    }
}

/// Critical XBL bootloader partitions on LUN 1 (`_a`) or LUN 2 (`_b`).
pub const REQUIRED_XBL_PARTS: &[(&str, PartMagic)] = &[
    ("xbl", PartMagic::Elf),
    ("xbl_config", PartMagic::Elf),
];

/// Critical bootloader and ABL boot-chain partitions on LUN 3 (`_a`) or LUN 5 (`_b`).
/// Includes the 10 remaining `bootloader.default.xml` members and six Android images
/// from RETUS `U1TFS34.100-35-14-1-21`.
pub const REQUIRED_BOOT_LUN_PARTS: &[(&str, PartMagic)] = &[
    ("tz", PartMagic::Elf),
    ("rpm", PartMagic::Elf),
    ("hyp", PartMagic::Elf),
    ("keymaster", PartMagic::Elf),
    ("prov", PartMagic::Elf),
    ("abl", PartMagic::Elf),
    ("uefisecapp", PartMagic::Elf),
    ("devcfg", PartMagic::Elf),
    ("qupfw", PartMagic::Elf),
    ("storsec", PartMagic::Elf),
    ("dtbo", PartMagic::Dtbo),
    ("vendor_boot", PartMagic::VendorBoot),
    ("vbmeta", PartMagic::Vbmeta),
    // A partially provisioned phone can pass the checks above, then stop at
    // the bootloader after the slot switch. Check these before staging.
    ("vbmeta_system", PartMagic::Vbmeta),
    ("recovery", PartMagic::Android),
    ("init_boot", PartMagic::Android),
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FirmwareCheckError {
    /// XBL LUN (LUN 1 for A, LUN 2 for B) GPT is missing, corrupt, or unreadable.
    XblGptInvalid,
    /// Boot LUN (LUN 3 for A, LUN 5 for B) GPT is missing, corrupt, or unreadable.
    BootGptInvalid,
    /// Required partition entry is missing or out of bounds in GPT.
    MissingPartition(&'static str),
    /// Reading the required partition's first sector failed.
    ReadFailed(&'static str),
    /// Required partition is zeroed/empty or does not start with its expected magic.
    BadMagic(&'static str),
}

pub trait Media {
    fn get(&mut self, sector: u64) -> Result<Sector, ()>;
    fn save(&mut self, sector: u64, bytes: &Sector) -> Result<(), ()>;
}

/// Multi-LUN UFS adapter used to inspect and switch across LUNs 1, 2, 3, and 5
/// without holding two simultaneous mutable borrows of a single UFS controller.
pub trait LunMedia {
    fn with_lun<T>(
        &mut self,
        lun: u8,
        f: impl FnOnce(&mut dyn Media, u32) -> Result<T, ()>,
    ) -> Result<T, ()>;
}

/// And UFS `bBootLunEn`, the boot LUN whose bootloader starts next (`ufs_boot_lun_en`).
pub trait BootLun: LunMedia {
    fn set_boot_lun_en(&mut self, value: u8) -> Result<(), ()>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BootSlot {
    A = 0,
    B = 1,
}

impl BootSlot {
    pub const fn other(self) -> Self {
        match self {
            Self::A => Self::B,
            Self::B => Self::A,
        }
    }
    pub const fn index(self) -> usize {
        self as usize
    }
    /// UFS LUN holding `boot_{a,b}` and slot bootloader/ABL partitions (LUN 3 for A, LUN 5 for B).
    pub const fn boot_lun(self) -> u8 {
        match self {
            Self::A => BOOT_A_LUN,
            Self::B => BOOT_B_LUN,
        }
    }
    /// UFS LUN holding `xbl_{a,b}` and `xbl_config_{a,b}` (LUN 1 for A, LUN 2 for B).
    pub const fn xbl_lun(self) -> u8 {
        match self {
            Self::A => XBL_A_LUN,
            Self::B => XBL_B_LUN,
        }
    }
    /// JEDEC UFS 3.0 `bBootLunEn` value selecting this slot's XBL LUN (`1` = Boot LUN A, `2` = Boot LUN B).
    pub const fn ufs_boot_lun_en(self) -> u8 {
        match self {
            Self::A => 1,
            Self::B => 2,
        }
    }
    const fn suffix_ascii(self) -> [u8; 2] {
        match self {
            Self::A => *b"_a",
            Self::B => *b"_b",
        }
    }
    const fn suffix_utf16(self) -> [u8; 4] {
        match self {
            Self::A => *b"_\0a\0",
            Self::B => *b"_\0b\0",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SlotAttr(pub u8);

impl SlotAttr {
    pub const fn priority(self) -> u8 {
        self.0 & ATTR_PRIORITY_MASK
    }
    pub const fn active(self) -> bool {
        self.0 & ATTR_ACTIVE != 0
    }
    pub const fn tries(self) -> u8 {
        (self.0 & ATTR_TRIES_MASK) >> ATTR_TRIES_SHIFT
    }
    pub const fn successful(self) -> bool {
        self.0 & ATTR_SUCCESSFUL != 0
    }
    pub const fn unbootable(self) -> bool {
        self.0 & ATTR_UNBOOTABLE != 0
    }
    pub const fn bootable(self) -> bool {
        !self.unbootable() && self.priority() > 0 && (self.successful() || self.tries() > 0)
    }
    pub const fn with_tries(self, tries: u8) -> Self {
        Self((self.0 & !ATTR_TRIES_MASK) | ((tries & 7) << ATTR_TRIES_SHIFT))
    }
    /// Demote a proven running slot to rollback fallback when activating its peer:
    /// priority=2 (1 for a try), active=0, unbootable=0, preserving `successful` and `tries`.
    pub const fn demoted_fallback(self, as_try: bool) -> Self {
        let priority = if as_try { TRY_FALLBACK_PRIORITY } else { FALLBACK_PRIORITY };
        Self((self.0 & (ATTR_SUCCESSFUL | ATTR_TRIES_MASK)) | priority)
    }
    /// The running slot's record beside the other slot's says that this start
    /// is a try. Every other switch writes `FALLBACK_PRIORITY`, a kept system
    /// is successful, and the bootloader's going back leaves the slot it
    /// starts with its tries renewed and the other one unbootable.
    pub const fn is_try_beside(self, other: SlotAttr) -> bool {
        self.active()
            && !self.unbootable()
            && !self.successful()
            && self.tries() <= TRY_TRIES
            && other.priority() == TRY_FALLBACK_PRIORITY
            && other.successful()
            && !other.unbootable()
            && !other.active()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BootSlotInfo {
    /// Which slot (`BootSlot::A` on LUN 3 or `BootSlot::B` on LUN 5).
    pub slot: BootSlot,
    /// First 512-byte sector of `boot_{a,b}` on its LUN (always 8-sector / 4 KiB aligned).
    pub first_sector: u64,
    /// Total 512-byte sectors of `boot_{a,b}` on its LUN.
    pub sectors: u32,
    /// Current GPT byte-54 attribute byte from the authoritative healthy GPT copy.
    pub attr: u8,
    pub active: bool,
    pub successful: bool,
    pub unbootable: bool,
    pub tries: u8,
    pub priority: u8,
    pub trial: bool,
}

impl BootSlotInfo {
    fn from_bounds(slot: BootSlot, first_block: u64, last_block: u64, attr: u8) -> Result<Self, ()> {
        let blocks = last_block.checked_sub(first_block).and_then(|n| n.checked_add(1)).ok_or(())?;
        let sectors_u64 = blocks.checked_mul(8).ok_or(())?;
        let sectors = u32::try_from(sectors_u64).map_err(|_| ())?;
        if sectors < 16 {
            return Err(());
        }
        let s = SlotAttr(attr);
        let active = s.active() && !s.unbootable();
        Ok(Self {
            slot,
            first_sector: first_block.checked_mul(8).ok_or(())?,
            sectors,
            attr,
            active,
            successful: s.successful(),
            unbootable: s.unbootable(),
            tries: s.tries(),
            priority: s.priority(),
            trial: active && !s.successful(),
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AbSlotInfo {
    /// Currently running active slot whose `FGIMAGE1` stamp matched the loader handoff.
    pub running: BootSlotInfo,
    /// Inactive target slot (`running.slot.other()`) that OTA will stage into.
    pub target: BootSlotInfo,
}

fn u32le(s: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(s[i..i + 4].try_into().unwrap())
}
fn u64le(s: &[u8], i: usize) -> u64 {
    u64::from_le_bytes(s[i..i + 8].try_into().unwrap())
}

struct Copy {
    header: Sector,
    at: u64,
    entries: u64,
}

impl Copy {
    fn load(d: &mut (impl Media + ?Sized), at: u64, peer: u64) -> Result<Self, ()> {
        let mut h = d.get(at * 8)?;
        if &h[..8] != b"EFI PART"
            || u32le(&h, 8) != 0x10000
            || u32le(&h, 12) != 92
            || u64le(&h, 24) != at
            || u64le(&h, 32) != peer
            || u32le(&h, 84) != 128
        {
            return Err(());
        }
        let crc = u32le(&h, 16);
        h[16..20].fill(0);
        if crc32(&h[..92]) != crc {
            return Err(());
        }
        h[16..20].copy_from_slice(&crc.to_le_bytes());
        Ok(Self {
            at: at * 8,
            entries: u64le(&h, 72).checked_mul(8).ok_or(())?,
            header: h,
        })
    }
}

struct ValidGpt {
    primary: Copy,
    backup: Copy,
    first: u64,
    end: u64,
    bytes: u64,
}

impl ValidGpt {
    fn load(d: &mut (impl Media + ?Sized), capacity: u32) -> Result<Self, ()> {
        let last = u64::from(capacity.checked_sub(1).ok_or(())?);
        let primary = Copy::load(d, 1, last)?;
        let backup = Copy::load(d, last, 1)?;
        let h = &primary.header;
        let count = u32le(h, 80);
        let first = u64le(h, 40);
        let end = u64le(h, 48);
        let bytes = u64::from(count) * 128;
        if !(1..=128).contains(&count)
            || h[40..72] != backup.header[40..72]
            || h[80..88] != backup.header[80..88]
            || h[56..72] == [0; 16]
            || primary.entries != 16
            || first < 2 + bytes.div_ceil(4096)
            || first > end
            || end >= last
            || backup.entries / 8 <= end
            || (backup.entries / 8)
                .checked_add(bytes.div_ceil(4096))
                .ok_or(())?
                > last
        {
            return Err(());
        }
        Ok(Self { primary, backup, first, end, bytes })
    }
}

#[derive(Clone, Copy)]
enum TargetFilter {
    /// Any active `boot_a` or `boot_b` entry (used by `mark()`).
    ActiveBootAB,
    /// Strictly `boot_a` regardless of current byte-54 flags.
    BootAOnly,
    /// Strictly `boot_b` regardless of current byte-54 flags.
    BootBOnly,
}

impl TargetFilter {
    const fn for_slot(slot: BootSlot) -> Self {
        match slot {
            BootSlot::A => Self::BootAOnly,
            BootSlot::B => Self::BootBOnly,
        }
    }
}

struct Located {
    primary: Copy,
    backup: Copy,
    slot: BootSlot,
    page: u64,
    off: usize,
    boot_start: u64,
    boot_last: u64,
    type_guid: [u8; 16],
    guids_diverged: bool,
    primary_attr: u8,
    backup_attr: u8,
    primary_healthy: bool,
    backup_healthy: bool,
    bytes: u64,
}

impl Located {
    fn authoritative_attr(&self) -> u8 {
        if self.primary_healthy {
            self.primary_attr
        } else {
            self.backup_attr
        }
    }
}

fn is_interrupted_guid_swap(a_entry: &[u8], b_entry: &[u8]) -> bool {
    let ag = &a_entry[..16];
    let bg = &b_entry[..16];
    if ag == bg || ag == [0; 16] || bg == [0; 16] || a_entry[56..128] != b_entry[56..128] {
        return false;
    }
    let one_inactive = (ag == INACTIVE_TYPE_GUID) ^ (bg == INACTIVE_TYPE_GUID);
    if !one_inactive {
        return false;
    }
    split_suffixed_name(&a_entry[56..128], BootSlot::A).is_some()
        || split_suffixed_name(&a_entry[56..128], BootSlot::B).is_some()
}

fn locate(d: &mut (impl Media + ?Sized), capacity: u32, filter: TargetFilter) -> Result<Located, ()> {
    let gpt = ValidGpt::load(d, capacity)?;
    let mut crc_primary = !0u32;
    let mut crc_backup = !0u32;
    let mut guids_diverged = false;
    let mut target: Option<(BootSlot, u64, usize, u64, u64, [u8; 16], [u8; 16], u8, u8)> = None;
    for i in 0..gpt.bytes.div_ceil(512) {
        let mut a = d.get(gpt.primary.entries + i)?;
        let mut b = d.get(gpt.backup.entries + i)?;
        let n = (gpt.bytes - i * 512).min(512) as usize;
        crc_primary = crc_update(crc_primary, &a[..n]);
        crc_backup = crc_update(crc_backup, &b[..n]);
        for (j, e) in a[..n].chunks_exact_mut(128).enumerate() {
            let b_ent = &mut b[j * 128..(j + 1) * 128];
            let mut p_guid = [0u8; 16];
            let mut b_guid = [0u8; 16];
            p_guid.copy_from_slice(&e[..16]);
            b_guid.copy_from_slice(&b_ent[..16]);

            // Tolerate ONLY an interrupted Qualcomm INACTIVE_TYPE_GUID <-> active
            // Type GUID swap on suffixed `<base>_{a,b}` entries so power-cut repair
            // can converge; arbitrary GUID corruption is still refused by `a != b`.
            if is_interrupted_guid_swap(e, b_ent) {
                guids_diverged = true;
                e[..16].fill(0);
                b_ent[..16].fill(0);
            }

            let name = &e[56..68];
            let is_boot_a = name == BOOT_A_UTF16;
            let is_boot_b = name == BOOT_B_UTF16;
            let trailing_zero = e[68..128].iter().all(|&v| v == 0);
            let matched = match filter {
                TargetFilter::ActiveBootAB => {
                    (is_boot_a || is_boot_b)
                        && trailing_zero
                        && (e[54] & (ATTR_UNBOOTABLE | ATTR_ACTIVE) == ATTR_ACTIVE
                            || b_ent[54] & (ATTR_UNBOOTABLE | ATTR_ACTIVE) == ATTR_ACTIVE)
                }
                TargetFilter::BootAOnly => is_boot_a && trailing_zero,
                TargetFilter::BootBOnly => is_boot_b && trailing_zero,
            };
            if !matched {
                continue;
            }
            let start = u64le(e, 32);
            let part_last = u64le(e, 40);
            if target.is_some()
                || p_guid == [0; 16]
                || b_guid == [0; 16]
                || start < gpt.first
                || start >= part_last
                || part_last > gpt.end
            {
                return Err(());
            }
            let slot = if is_boot_a { BootSlot::A } else { BootSlot::B };
            let off = j * 128 + 54;
            let pa = e[54];
            let ba = b_ent[54];
            target = Some((slot, i, off, start, part_last, p_guid, b_guid, pa, ba));
            // Mask only the target entry's byte-54 attribute when checking
            // primary/backup equality so an interrupted attribute update can
            // still be repaired while any other GPT divergence is refused.
            e[54] = 0;
            b_ent[54] = 0;
        }
        if a != b {
            return Err(());
        }
    }
    let (slot, page, off, boot_start, boot_last, p_guid, b_guid, primary_attr, backup_attr) =
        target.ok_or(())?;
    let primary_healthy = u32le(&gpt.primary.header, 88) == !crc_primary;
    let backup_healthy = u32le(&gpt.backup.header, 88) == !crc_backup;
    if !primary_healthy && !backup_healthy {
        return Err(());
    }
    let type_guid = if primary_healthy { p_guid } else { b_guid };
    Ok(Located {
        primary: gpt.primary,
        backup: gpt.backup,
        slot,
        page,
        off,
        boot_start,
        boot_last,
        type_guid,
        guids_diverged,
        primary_attr,
        backup_attr,
        primary_healthy,
        backup_healthy,
        bytes: gpt.bytes,
    })
}

/// Atomically transition the located GPT entry's byte 54 to `new_attr` across
/// both GPT copies (repairing any torn unhealthy copy from the authoritative
/// copy), backup first when primary is healthy. Returns `Ok(true)` if any sector changed.
fn write_attr(d: &mut (impl Media + ?Sized), loc: Located, new_attr: u8) -> Result<bool, ()> {
    commit_gpt_update(d, loc, new_attr, GuidTransform::None)
}

/// Match a GPT entry's 72-byte UTF-16LE name field (`e[56..128]`) against `<base>_<a|b>`.
fn name_matches_suffixed(field: &[u8], base_ascii: &str, slot: BootSlot) -> bool {
    let base = base_ascii.as_bytes();
    let suffix = slot.suffix_ascii();
    let total_chars = base.len() + 2;
    if total_chars * 2 > field.len() {
        return false;
    }
    for (idx, &ch) in base.iter().chain(suffix.iter()).enumerate() {
        if field[idx * 2] != ch || field[idx * 2 + 1] != 0 {
            return false;
        }
    }
    field[total_chars * 2..].iter().all(|&b| b == 0)
}

/// Extract the UTF-16LE base name (everything before `_a` / `_b`) from a GPT entry's
/// 72-byte name field (`e[56..128]`), returning `(byte_len, base_bytes)`.
fn split_suffixed_name(field: &[u8], slot: BootSlot) -> Option<(u8, [u8; 68])> {
    let mut end = 0usize;
    while end + 2 <= field.len() {
        if field[end] == 0 && field[end + 1] == 0 {
            break;
        }
        end += 2;
    }
    if end < 6 || !field[end..].iter().all(|&b| b == 0) {
        return None;
    }
    let base_len = end - 4;
    if base_len > 68 || field[base_len..end] != slot.suffix_utf16() {
        return None;
    }
    let mut base = [0u8; 68];
    base[..base_len].copy_from_slice(&field[..base_len]);
    Some((base_len as u8, base))
}

const MAX_SWAP_ENTRIES: usize = 64;

#[derive(Clone, Copy)]
struct GuidSwapEntry {
    base_len: u8,
    base: [u8; 68],
    guid: [u8; 16],
}

impl GuidSwapEntry {
    const EMPTY: Self = Self { base_len: 0, base: [0; 68], guid: [0; 16] };
}

struct GuidSwapTable {
    entries: [GuidSwapEntry; MAX_SWAP_ENTRIES],
    len: usize,
}

impl GuidSwapTable {
    const fn new() -> Self {
        Self { entries: [GuidSwapEntry::EMPTY; MAX_SWAP_ENTRIES], len: 0 }
    }
    fn push(&mut self, base_len: u8, base: [u8; 68], guid: [u8; 16]) -> Result<(), ()> {
        if self.len >= MAX_SWAP_ENTRIES {
            return Err(());
        }
        self.entries[self.len] = GuidSwapEntry { base_len, base, guid };
        self.len += 1;
        Ok(())
    }
    fn lookup(&self, base_len: u8, base: &[u8; 68]) -> Option<[u8; 16]> {
        let n = base_len as usize;
        for e in &self.entries[..self.len] {
            if e.base_len == base_len && e.base[..n] == base[..n] {
                return Some(e.guid);
            }
        }
        None
    }
}

/// Collect active (non-zero, non-`INACTIVE_TYPE_GUID`) Type GUIDs for every
/// `<base>_{slot}` partition on `d`.
fn collect_active_guids(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    slot: BootSlot,
) -> Result<GuidSwapTable, ()> {
    let loc = locate(d, capacity, TargetFilter::for_slot(slot))?;
    let base = if loc.primary_healthy { loc.primary.entries } else { loc.backup.entries };
    let mut table = GuidSwapTable::new();
    for i in 0..loc.bytes.div_ceil(512) {
        let s = d.get(base + i)?;
        let n = (loc.bytes - i * 512).min(512) as usize;
        for e in s[..n].chunks_exact(128) {
            let guid: [u8; 16] = e[..16].try_into().unwrap();
            if guid == [0; 16] || guid == INACTIVE_TYPE_GUID {
                continue;
            }
            if let Some((blen, bname)) = split_suffixed_name(&e[56..128], slot) {
                table.push(blen, bname, guid)?;
            }
        }
    }
    Ok(table)
}

#[derive(Clone, Copy)]
enum GuidTransform<'a> {
    None,
    /// Install active Type GUIDs from `table` onto every `<base>_{slot}` entry currently carrying `INACTIVE_TYPE_GUID`.
    Activate(&'a GuidSwapTable),
    /// Replace active Type GUIDs on every `<base>_{slot}` entry listed in `table` with `INACTIVE_TYPE_GUID`.
    Deactivate(&'a GuidSwapTable),
}

fn transform_entry_sector(
    s: &mut Sector,
    n: usize,
    page: u64,
    loc: &Located,
    new_attr: u8,
    guids: GuidTransform<'_>,
) {
    if page == loc.page {
        s[loc.off] = new_attr;
    }
    match guids {
        GuidTransform::None => {}
        GuidTransform::Activate(table) => {
            for e in s[..n].chunks_exact_mut(128) {
                if e[..16] == INACTIVE_TYPE_GUID {
                    if let Some((blen, bname)) = split_suffixed_name(&e[56..128], loc.slot) {
                        if let Some(active_guid) = table.lookup(blen, &bname) {
                            e[..16].copy_from_slice(&active_guid);
                        }
                    }
                }
            }
        }
        GuidTransform::Deactivate(table) => {
            for e in s[..n].chunks_exact_mut(128) {
                if e[..16] != [0; 16] && e[..16] != INACTIVE_TYPE_GUID {
                    if let Some((blen, bname)) = split_suffixed_name(&e[56..128], loc.slot) {
                        if table.lookup(blen, &bname).is_some() {
                            e[..16].copy_from_slice(&INACTIVE_TYPE_GUID);
                        }
                    }
                }
            }
        }
    }
}

/// Atomically apply a byte-54 attribute update plus optional Qualcomm Type GUID
/// activation/deactivation across both GPT copies (backup first, then primary),
/// recomputing entry-array and header CRCs.
fn commit_gpt_update(
    d: &mut (impl Media + ?Sized),
    loc: Located,
    new_attr: u8,
    guids: GuidTransform<'_>,
) -> Result<bool, ()> {
    let auth_base = if loc.primary_healthy { loc.primary.entries } else { loc.backup.entries };
    let pages = loc.bytes.div_ceil(512);
    let mut crc = !0u32;
    for i in 0..pages {
        let mut s = d.get(auth_base + i)?;
        let n = (loc.bytes - i * 512).min(512) as usize;
        transform_entry_sector(&mut s, n, i, &loc, new_attr, guids);
        crc = crc_update(crc, &s[..n]);
    }
    let new_crc = !crc;
    let order = if loc.primary_healthy {
        [&loc.backup, &loc.primary]
    } else {
        [&loc.primary, &loc.backup]
    };
    let mut changed = false;
    for c in order {
        for i in 0..pages {
            let orig = d.get(c.entries + i)?;
            // Always derive the desired sector from the authoritative healthy copy
            // (`auth_base`) so an interrupted/torn peer copy is repaired cleanly.
            let mut updated = d.get(auth_base + i)?;
            let n = (loc.bytes - i * 512).min(512) as usize;
            transform_entry_sector(&mut updated, n, i, &loc, new_attr, guids);
            if updated != orig {
                d.save(c.entries + i, &updated)?;
                changed = true;
            }
        }
        if u32le(&c.header, 88) != new_crc {
            let mut header = c.header;
            header[88..92].copy_from_slice(&new_crc.to_le_bytes());
            header[16..20].fill(0);
            let hcrc = crc32(&header[..92]);
            header[16..20].copy_from_slice(&hcrc.to_le_bytes());
            d.save(c.at, &header)?;
            changed = true;
        }
    }
    Ok(changed)
}

/// Return exact page-aligned Android v4 payload bytes (`header + kernel + ramdisk`),
/// enforcing `<= BOOT_V4_MAX_BYTES`.
pub fn v4_image_bytes(kernel_size: u32, ramdisk_size: u32) -> Result<u64, ()> {
    let page = 4096u64;
    let align = |n: u32| -> Result<u64, ()> {
        u64::from(n)
            .checked_add(page - 1)
            .map(|v| (v / page) * page)
            .ok_or(())
    };
    let k_aligned = align(kernel_size)?;
    let r_aligned = align(ramdisk_size)?;
    let total = page
        .checked_add(k_aligned)
        .and_then(|v| v.checked_add(r_aligned))
        .ok_or(())?;
    if total > BOOT_V4_MAX_BYTES {
        return Err(());
    }
    Ok(total)
}

/// Validate the Android boot header v4 (sector 0) and ARM64 + `FGIMAGE1`
/// kernel header (sector 8 = offset 4096) of a Fogona boot image.
/// Returns `Ok((kernel_size, ramdisk_size, total_bytes))` if valid.
pub fn validate_v4_image_head_with_sizes(
    sector0: &Sector,
    kernel_head: &Sector,
) -> Result<(u32, u32, u64), ()> {
    let kernel_size = u32le(sector0, 8);
    let ramdisk_size = u32le(sector0, 12);
    let header_size = u32le(sector0, 20);
    let header_version = u32le(sector0, 40);
    if &sector0[..8] != b"ANDROID!"
        || header_version != 4
        || header_size != 1584
        || kernel_size < 104
        || &kernel_head[56..60] != b"ARM\x64"
        || &kernel_head[64..72] != b"FGIMAGE1"
        || kernel_head[72..104] == [0; 32]
    {
        return Err(());
    }
    let total = v4_image_bytes(kernel_size, ramdisk_size)?;
    Ok((kernel_size, ramdisk_size, total))
}

/// Validate the Android boot header v4 (sector 0) and ARM64 + `FGIMAGE1`
/// kernel header (sector 8 = offset 4096) of a Fogona boot image.
/// Returns `Ok(kernel_size)` if valid.
pub fn validate_v4_image_head(sector0: &Sector, kernel_head: &Sector) -> Result<u32, ()> {
    validate_v4_image_head_with_sizes(sector0, kernel_head).map(|(k, _, _)| k)
}

/// Read `boot_a` (LUN 3) or `boot_b` (LUN 5) bounds and current byte-54 state
/// without checking the active flag or installed image stamp.
pub fn read_slot_state(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    slot: BootSlot,
) -> Result<BootSlotInfo, ()> {
    let loc = locate(d, capacity, TargetFilter::for_slot(slot))?;
    BootSlotInfo::from_bounds(slot, loc.boot_start, loc.boot_last, loc.authoritative_attr())
}

/// Read the authoritative byte-54 `SlotAttr` for `boot_a` or `boot_b`.
pub fn read_slot_attr(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    slot: BootSlot,
) -> Result<SlotAttr, ()> {
    let loc = locate(d, capacity, TargetFilter::for_slot(slot))?;
    Ok(SlotAttr(loc.authoritative_attr()))
}

fn slot_matches_stamp(
    d: &mut (impl Media + ?Sized),
    info: &BootSlotInfo,
    stamp: &[u8; 40],
) -> Result<bool, ()> {
    let android = d.get(info.first_sector)?;
    let image = d.get(info.first_sector + 8)?;
    if validate_v4_image_head(&android, &image).is_err() {
        return Ok(false);
    }
    Ok(&image[64..104] == stamp)
}

/// Inspect BOTH LUN 3 (`boot_a`) and LUN 5 (`boot_b`) GPTs against the loader's
/// 40-byte `FGIMAGE1` + SHA-256 `stamp` through a multi-LUN adapter.
///
/// Succeeds ONLY when:
/// - Both LUN 3 (`boot_a`) and LUN 5 (`boot_b`) have valid primary & backup GPTs.
/// - Exactly ONE slot is active (`e[54] & 0x84 == 4`) AND its installed Android v4
///   + `ARM\x64` + `FGIMAGE1` header matches `stamp`.
///
/// Refuses (`Err(())`) on temporary `fastboot boot` RAM trials (neither slot
/// matches) or ambiguous dual-active GPT state (both active).
pub fn detect_running_slot_luns(
    luns: &mut impl LunMedia,
    stamp: &[u8; 40],
) -> Result<AbSlotInfo, ()> {
    if &stamp[..8] != b"FGIMAGE1" || stamp[8..] == [0; 32] {
        return Err(());
    }
    let (info_a, match_a) = luns.with_lun(BOOT_A_LUN, |d, cap| {
        let info = read_slot_state(d, cap, BootSlot::A)?;
        let matched = info.active && slot_matches_stamp(d, &info, stamp)?;
        Ok((info, matched))
    })?;
    let (info_b, match_b) = luns.with_lun(BOOT_B_LUN, |d, cap| {
        let info = read_slot_state(d, cap, BootSlot::B)?;
        let matched = info.active && slot_matches_stamp(d, &info, stamp)?;
        Ok((info, matched))
    })?;
    if info_a.active && info_b.active {
        return Err(());
    }
    match (match_a, match_b) {
        (true, false) => Ok(AbSlotInfo { running: info_a, target: info_b }),
        (false, true) => Ok(AbSlotInfo { running: info_b, target: info_a }),
        _ => Err(()),
    }
}

struct TwoLuns<'a, M1: Media, M2: Media> {
    lun_first: u8,
    first: &'a mut M1,
    cap_first: u32,
    lun_second: u8,
    second: &'a mut M2,
    cap_second: u32,
}

impl<M1: Media, M2: Media> LunMedia for TwoLuns<'_, M1, M2> {
    fn with_lun<T>(
        &mut self,
        lun: u8,
        f: impl FnOnce(&mut dyn Media, u32) -> Result<T, ()>,
    ) -> Result<T, ()> {
        if lun == self.lun_first {
            f(self.first, self.cap_first)
        } else if lun == self.lun_second {
            f(self.second, self.cap_second)
        } else {
            Err(())
        }
    }
}

/// Host-convenience wrapper over `detect_running_slot_luns` taking LUN 3 and LUN 5 directly.
pub fn detect_running_slot(
    lun3: &mut impl Media,
    cap3: u32,
    lun5: &mut impl Media,
    cap5: u32,
    stamp: &[u8; 40],
) -> Result<AbSlotInfo, ()> {
    let mut pair = TwoLuns {
        lun_first: BOOT_A_LUN,
        first: lun3,
        cap_first: cap3,
        lun_second: BOOT_B_LUN,
        second: lun5,
        cap_second: cap5,
    };
    detect_running_slot_luns(&mut pair, stamp)
}

/// An allowlisted boot-chain partition. Bounds are in native 4 KiB blocks.
#[derive(Clone, Copy)]
pub struct FirmwarePart {
    pub name: &'static str,
    pub first: u32,
    pub blocks: u32,
    pub attr: u8,
}

const PART_COUNT: usize = REQUIRED_BOOT_LUN_PARTS.len() + 1;
pub type FirmwareMap = [Option<FirmwarePart>; PART_COUNT];

/// Shared by OTA preflight and the offline USB reader. Do not publish any
/// addresses until both copies agree, including the active-slot attributes.
/// Torn metadata belongs in the GPT recovery path, never a fresh update.
pub fn firmware_map(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    target: BootSlot,
    xbl: bool,
) -> Result<FirmwareMap, FirmwareCheckError> {
    let (required, gpt_err) = if xbl {
        (REQUIRED_XBL_PARTS, FirmwareCheckError::XblGptInvalid)
    } else {
        (REQUIRED_BOOT_LUN_PARTS, FirmwareCheckError::BootGptInvalid)
    };
    let gpt = ValidGpt::load(d, capacity).map_err(|_| gpt_err)?;
    let mut crc = !0u32;
    let mut found = [None; PART_COUNT];
    // ValidGpt bounds the table to 128 entries. Check *all* extents, so an
    // unrelated partition cannot alias boot, init_boot or any firmware.
    let mut ranges = [(0u32, 0u32); 128];
    let mut used = 0;
    for i in 0..gpt.bytes.div_ceil(512) {
        let a = d.get(gpt.primary.entries + i).map_err(|_| gpt_err)?;
        let b = d.get(gpt.backup.entries + i).map_err(|_| gpt_err)?;
        let n = (gpt.bytes - i * 512).min(512) as usize;
        if a[..n] != b[..n] {
            return Err(gpt_err);
        }
        crc = crc_update(crc, &a[..n]);
        for e in a[..n].chunks_exact(128) {
            if e[..16] == [0; 16] {
                continue;
            }
            let name = required.iter().map(|p| p.0)
                .chain((!xbl).then_some("boot"))
                .enumerate().find(|(_, name)| name_matches_suffixed(&e[56..128], name, target));
            let first = u64le(e, 32);
            let last = u64le(e, 40);
            if first < gpt.first || first > last || last > gpt.end {
                return Err(name.map_or(gpt_err, |(_, n)| FirmwareCheckError::MissingPartition(n)));
            }
            let (first, last) = (first as u32, last as u32);
            if ranges[..used].iter().any(|&(lo, hi)| first <= hi && lo <= last) {
                return Err(gpt_err);
            }
            ranges[used] = (first, last);
            used += 1;
            if let Some((k, name)) = name {
                if found[k].is_some() {
                    return Err(FirmwareCheckError::MissingPartition(name));
                }
                found[k] = Some(FirmwarePart { name, first, blocks: last - first + 1, attr: e[54] });
            }
        }
    }
    if u32le(&gpt.primary.header, 88) != !crc || u32le(&gpt.backup.header, 88) != !crc {
        return Err(gpt_err);
    }
    for (k, name) in required.iter().map(|p| p.0).chain((!xbl).then_some("boot")).enumerate() {
        found[k].ok_or(FirmwareCheckError::MissingPartition(name))?;
    }
    Ok(found)
}

/// Slotted partitions on the boot LUN that neither OTA nor ABL's slot check
/// requires. The offline reader reports them so an audit can tell a blank peer.
#[allow(dead_code)]
pub const EXTRA_BOOT_LUN_PARTS: [&str; 7] =
    ["modem", "fsg", "dsp", "bluetooth", "logo", "cmnlib", "cmnlib64"];

/// Locate the extra partitions. Absent names stay `None`. Call after
/// `firmware_map` accepted this LUN, which checks both copies, the CRCs and
/// every extent for overlaps.
#[allow(dead_code)]
pub fn extra_map(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    target: BootSlot,
) -> Result<[Option<FirmwarePart>; EXTRA_BOOT_LUN_PARTS.len()], ()> {
    let gpt = ValidGpt::load(d, capacity)?;
    let mut found = [None; EXTRA_BOOT_LUN_PARTS.len()];
    for i in 0..gpt.bytes.div_ceil(512) {
        let sector = d.get(gpt.primary.entries + i)?;
        let n = (gpt.bytes - i * 512).min(512) as usize;
        for e in sector[..n].chunks_exact(128) {
            if e[..16] == [0; 16] {
                continue;
            }
            for (slot, name) in found.iter_mut().zip(EXTRA_BOOT_LUN_PARTS) {
                if !name_matches_suffixed(&e[56..128], name, target) {
                    continue;
                }
                let (first, last) = (u64le(e, 32), u64le(e, 40));
                if slot.is_some() || first < gpt.first || first > last || last > gpt.end {
                    return Err(());
                }
                *slot = Some(FirmwarePart {
                    name, first: first as u32, blocks: (last - first + 1) as u32, attr: e[54],
                });
            }
        }
    }
    Ok(found)
}

fn verify_lun_partitions(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    target: BootSlot,
    xbl: bool,
) -> Result<(), FirmwareCheckError> {
    let found = firmware_map(d, capacity, target, xbl)?;
    let required = if xbl { REQUIRED_XBL_PARTS } else { REQUIRED_BOOT_LUN_PARTS };
    for (part, &(name, magic)) in found.iter().zip(required) {
        let start = part.ok_or(FirmwareCheckError::MissingPartition(name))?.first;
        let header = d.get(u64::from(start) * 8).map_err(|_| FirmwareCheckError::ReadFailed(name))?;
        if !magic.matches(&header) {
            return Err(FirmwareCheckError::BadMagic(name));
        }
    }
    Ok(())
}

/// Brick-prevention gate: verify that `target`'s XBL LUN (LUN 1 for A, LUN 2 for B)
/// and Boot LUN (LUN 3 for A, LUN 5 for B) both have valid primary & backup GPTs
/// and that every required bootloader and ABL-chain partition for `target` exists
/// and starts with its expected non-zero header magic (`\x7fELF`, DTBO, `VNDRBOOT`,
/// `AVB0`). Deterministically rejects factory-unpopulated / zeroed slot B.
pub fn verify_slot_firmware(
    xbl_lun: &mut (impl Media + ?Sized),
    xbl_cap: u32,
    boot_lun: &mut (impl Media + ?Sized),
    boot_cap: u32,
    target: BootSlot,
) -> Result<(), FirmwareCheckError> {
    verify_lun_partitions(xbl_lun, xbl_cap, target, true)?;
    verify_lun_partitions(boot_lun, boot_cap, target, false)
}

/// Multi-LUN wrapper over `verify_slot_firmware` for `ufs::Host` and multi-LUN mocks.
pub fn verify_slot_firmware_luns(
    luns: &mut impl LunMedia,
    target: BootSlot,
) -> Result<(), FirmwareCheckError> {
    luns.with_lun(target.xbl_lun(), |d, cap| {
        Ok(verify_lun_partitions(d, cap, target, true))
    }).map_err(|_| FirmwareCheckError::XblGptInvalid)??;
    luns.with_lun(target.boot_lun(), |d, cap| {
        Ok(verify_lun_partitions(d, cap, target, false))
    }).map_err(|_| FirmwareCheckError::BootGptInvalid)?
}

/// Mark `boot_{slot}` on its LUN unbootable (`0x80`: unbootable=1, active=0,
/// tries=0, successful=0) before writing any image sector. Updates backup GPT
/// first, then primary GPT. Never touches the peer slot's LUN.
pub fn guard_slot_unbootable(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    slot: BootSlot,
) -> Result<bool, ()> {
    let loc = locate(d, capacity, TargetFilter::for_slot(slot))?;
    write_attr(d, loc, UNBOOTABLE_ATTR)
}

fn has_distinct_active_guids(
    d: &mut (impl Media + ?Sized),
    loc: &Located,
) -> Result<bool, ()> {
    let base = if loc.primary_healthy { loc.primary.entries } else { loc.backup.entries };
    let mut first_guid: Option<[u8; 16]> = None;
    for i in 0..loc.bytes.div_ceil(512) {
        let s = d.get(base + i)?;
        let n = (loc.bytes - i * 512).min(512) as usize;
        for e in s[..n].chunks_exact(128) {
            let g: [u8; 16] = e[..16].try_into().unwrap();
            if g == [0; 16] || g == INACTIVE_TYPE_GUID {
                continue;
            }
            match first_guid {
                None => first_guid = Some(g),
                Some(prev) if prev != g => return Ok(true),
                _ => {}
            }
        }
    }
    Ok(false)
}

/// On SM6225 ABL, any non-empty `init_boot_<slot>` overrides `boot_<slot>`'s v4 ramdisk
/// (`HasInitBootRamdisk=1`). Before switching slots to an image carrying `ramdisk_size > 0`,
/// stub `init_boot_<target>` with a 4 KiB empty v4 header (`ramdisk_size = 0`) while leaving
/// `init_boot_<running>` untouched for rollback. Returns `Ok(false)` when `init_boot_<target>`
/// is absent in GPT or already an empty v4 stub.
fn stub_target_init_boot_for_ramdisk(
    d: &mut (impl Media + ?Sized),
    capacity: u32,
    target: BootSlot,
) -> Result<bool, ()> {
    let gpt = ValidGpt::load(d, capacity)?;
    let mut crc_primary = !0u32;
    let mut crc_backup = !0u32;
    let mut init_bounds: Option<(u64, u64)> = None;
    let boot_utf16 = match target {
        BootSlot::A => BOOT_A_UTF16,
        BootSlot::B => BOOT_B_UTF16,
    };

    for i in 0..gpt.bytes.div_ceil(512) {
        let mut a = d.get(gpt.primary.entries + i)?;
        let mut b = d.get(gpt.backup.entries + i)?;
        let n = (gpt.bytes - i * 512).min(512) as usize;
        crc_primary = crc_update(crc_primary, &a[..n]);
        crc_backup = crc_update(crc_backup, &b[..n]);
        for (j, e) in a[..n].chunks_exact_mut(128).enumerate() {
            let b_ent = &mut b[j * 128..(j + 1) * 128];
            let populated = e[..16] != [0; 16] && b_ent[..16] != [0; 16];
            if is_interrupted_guid_swap(e, b_ent) {
                e[..16].fill(0);
                b_ent[..16].fill(0);
            }
            if &e[56..68] == boot_utf16 && e[68..128].iter().all(|&v| v == 0) {
                e[54] = 0;
                b_ent[54] = 0;
            }
            if !populated {
                continue;
            }
            if name_matches_suffixed(&e[56..128], "init_boot", target) {
                let start = u64le(e, 32);
                let part_last = u64le(e, 40);
                if init_bounds.is_some()
                    || start < gpt.first
                    || start > part_last
                    || part_last > gpt.end
                {
                    return Err(());
                }
                init_bounds = Some((start, part_last));
            }
        }
        if a != b {
            return Err(());
        }
    }
    let primary_ok = u32le(&gpt.primary.header, 88) == !crc_primary;
    let backup_ok = u32le(&gpt.backup.header, 88) == !crc_backup;
    if !primary_ok && !backup_ok {
        return Err(());
    }
    let Some((start, _part_last)) = init_bounds else {
        return Ok(false);
    };
    let base_sec = start.checked_mul(8).ok_or(())?;
    let mut stub_s0 = [0u8; 512];
    stub_s0[..8].copy_from_slice(b"ANDROID!");
    stub_s0[20..24].copy_from_slice(&1584u32.to_le_bytes());
    stub_s0[40..44].copy_from_slice(&4u32.to_le_bytes());
    let zero = [0u8; 512];

    let mut already_stub = d.get(base_sec)? == stub_s0;
    if already_stub {
        for sec in 1..8u64 {
            if d.get(base_sec + sec)? != zero {
                already_stub = false;
                break;
            }
        }
    }
    if already_stub {
        return Ok(false);
    }

    d.save(base_sec, &stub_s0)?;
    for sec in 1..8u64 {
        d.save(base_sec + sec, &zero)?;
    }
    Ok(true)
}

/// Commit an A<->B active-slot switch from `running` to `target = running.other()`:
/// 1. Verifies `running` is proven (`successful == true && !unbootable`).
/// 2. Re-verifies the staged Android v4 + `ARM\x64` + `FGIMAGE1` image head on `target`.
/// 3. Demotes `running` byte 54 to proven rollback fallback (`priority=2`, `active=0`,
///    `successful=1` preserved, `unbootable=0`, `tries` preserved) while `target` is still
///    unbootable (`0x80`), or still proven when its system is gone back to unchanged.
/// 4. Arms `target` as an active counted trial (`TRIAL_ATTR = 0x37`, backup then primary GPT),
///    or with `as_try` as one start only (`TRY_ATTR = 0x0f`, step 3 then leaves `running` with
///    `priority=1`), and installs active Qualcomm Type GUIDs onto `target` if `target` currently holds
///    `INACTIVE_TYPE_GUID`.
/// 5. If Qualcomm Type GUID swap was active (including retry after a power cut mid-Step 2
///    or mid-Step 3), moves `INACTIVE_TYPE_GUID` onto `running`'s swapped entries.
pub fn switch_active_slot_luns(
    luns: &mut impl LunMedia,
    running: BootSlot,
    as_try: bool,
) -> Result<(), ()> {
    let target = running.other();
    let armed = if as_try { TRY_ATTR } else { TRIAL_ATTR };

    let (running_attr, running_guid, running_diverged) = luns.with_lun(running.boot_lun(), |d, cap| {
        let loc = locate(d, cap, TargetFilter::for_slot(running))?;
        let attr = SlotAttr(loc.authoritative_attr());
        if !attr.successful() || attr.unbootable() {
            return Err(());
        }
        Ok((attr, loc.type_guid, loc.guids_diverged))
    })?;

    let (target_attr, target_guid, target_diverged, target_distinct_guids, target_ramdisk_size) =
        luns.with_lun(target.boot_lun(), |d, cap| {
            let loc = locate(d, cap, TargetFilter::for_slot(target))?;
            let android = d.get(loc.boot_start * 8)?;
            let image = d.get(loc.boot_start * 8 + 8)?;
            let (_k_sz, rd_sz, total_bytes) = validate_v4_image_head_with_sizes(&android, &image)?;
            let part_blocks = loc
                .boot_last
                .checked_sub(loc.boot_start)
                .and_then(|n| n.checked_add(1))
                .ok_or(())?;
            let part_bytes = part_blocks.checked_mul(4096).ok_or(())?;
            if total_bytes.checked_add(512).ok_or(())? > part_bytes {
                return Err(());
            }
            let distinct = has_distinct_active_guids(d, &loc)?;
            Ok((
                SlotAttr(loc.authoritative_attr()),
                loc.type_guid,
                loc.guids_diverged,
                distinct,
                rd_sz,
            ))
        })?;

    let need_activate_target =
        target_guid == INACTIVE_TYPE_GUID && running_guid != INACTIVE_TYPE_GUID;
    let interrupted_before_step3 = !running_attr.active()
        && (target_attr == SlotAttr(TRIAL_ATTR) || target_attr == SlotAttr(TRY_ATTR))
        && running_guid == target_guid
        && running_guid != INACTIVE_TYPE_GUID
        && target_distinct_guids;
    let need_deactivate_running = running_guid != INACTIVE_TYPE_GUID
        && (need_activate_target || target_diverged || running_diverged || interrupted_before_step3);

    let swap_table = if need_deactivate_running {
        Some(luns.with_lun(running.boot_lun(), |d, cap| {
            collect_active_guids(d, cap, running)
        })?)
    } else {
        None
    };

    // Ensure SM6225 ABL does not override the target slot's boot v4 ramdisk with a stock
    // `init_boot_<target>` ramdisk; done before Step 1 while `target` is not active yet
    // and `running` (`init_boot_<running>`) remains completely untouched for rollback.
    if target_ramdisk_size > 0 {
        luns.with_lun(target.boot_lun(), |d, cap| {
            stub_target_init_boot_for_ramdisk(d, cap, target).map(|_| ())
        })?;
    }

    // Crash-safe commit ordering (never creates a dual-active window and always
    // keeps active Qualcomm Type GUIDs on at least one LUN's primary GPT):
    // 1. Demote proven running slot to rollback fallback (`priority=2, active=0,
    //    successful=1` preserved). When retrying after a cut inside Step 3, skip
    //    this pre-pass because Step 3 handles both byte 54 and GUID deactivation.
    let demoted = running_attr.demoted_fallback(as_try).0;
    if !running_diverged {
        luns.with_lun(running.boot_lun(), |d, cap| {
            let loc = locate(d, cap, TargetFilter::for_slot(running))?;
            write_attr(d, loc, demoted).map(|_| ())
        })?;
    }

    // 2. Arm target slot as active counted trial or as a try (`armed`) and
    //    install active Qualcomm Type GUIDs onto target if applicable (also
    //    repairs any torn primary copy on target from its authoritative backup).
    luns.with_lun(target.boot_lun(), |d, cap| {
        let loc = locate(d, cap, TargetFilter::for_slot(target))?;
        let tx = if need_activate_target {
            GuidTransform::Activate(swap_table.as_ref().unwrap())
        } else {
            GuidTransform::None
        };
        commit_gpt_update(d, loc, armed, tx).map(|_| ())
    })?;

    // 3. If Qualcomm Type GUID swap was active (or interrupted mid-Step 3), move
    //    `INACTIVE_TYPE_GUID` onto the demoted running slot's swapped entries
    //    (or repair torn running primary from its already-deactivated backup).
    if let Some(t) = swap_table.as_ref() {
        luns.with_lun(running.boot_lun(), |d, cap| {
            let loc = locate(d, cap, TargetFilter::for_slot(running))?;
            commit_gpt_update(d, loc, demoted, GuidTransform::Deactivate(t)).map(|_| ())
        })?;
    } else if running_diverged {
        luns.with_lun(running.boot_lun(), |d, cap| {
            let loc = locate(d, cap, TargetFilter::for_slot(running))?;
            commit_gpt_update(d, loc, demoted, GuidTransform::None).map(|_| ())
        })?;
    }
    Ok(())
}

/// The whole switch: the boot LUN, then the slots' records.
///
/// When the two name different slots the bootloader does not go by the records
/// alone: it spends the active slot's tries one restart after the other, and
/// once there are none it gives that slot SEVEN, clears its successful bit and
/// points the boot LUN at it. With the target armed before the boot LUN, a
/// power cut between the two would so turn the one start of a try into an
/// install that nobody approved. In this order the slot it happens to is the
/// running one, which only has to be marked again.
///
/// After an error the boot LUN is put back as long as no copy of the target's
/// record is armed; from then on it belongs to the target.
pub fn switch_to_target(ufs: &mut impl BootLun, running: BootSlot, as_try: bool) -> Result<(), ()> {
    let target = running.other();
    let done = ufs
        .set_boot_lun_en(target.ufs_boot_lun_en())
        .and_then(|()| switch_active_slot_luns(ufs, running, as_try));
    if done.is_err() {
        let untouched = ufs.with_lun(target.boot_lun(), |d, cap| {
            let loc = locate(d, cap, TargetFilter::for_slot(target))?;
            Ok((loc.primary_attr | loc.backup_attr) & ATTR_ACTIVE == 0)
        });
        if untouched == Ok(true) {
            let _ = ufs.set_boot_lun_en(running.ufs_boot_lun_en());
        }
    }
    done
}

/// Host-convenience wrapper over `switch_active_slot_luns` taking `running` and `target` LUNs directly.
pub fn switch_active_slot(
    running_lun: &mut impl Media,
    running_cap: u32,
    target_lun: &mut impl Media,
    target_cap: u32,
    running: BootSlot,
    as_try: bool,
) -> Result<(), ()> {
    let target = running.other();
    let mut pair = TwoLuns {
        lun_first: running.boot_lun(),
        first: running_lun,
        cap_first: running_cap,
        lun_second: target.boot_lun(),
        second: target_lun,
        cap_second: target_cap,
    };
    switch_active_slot_luns(&mut pair, running, as_try)
}

/// The record of the active slot on this LUN, once its installed image is the
/// one the loader handed over (`stamp`).
fn locate_running(d: &mut (impl Media + ?Sized), capacity: u32, stamp: &[u8; 40]) -> Result<Located, ()> {
    if &stamp[..8] != b"FGIMAGE1" || stamp[8..] == [0; 32] {
        return Err(());
    }
    let loc = locate(d, capacity, TargetFilter::ActiveBootAB)?;
    let cur = loc.authoritative_attr();
    if cur & (ATTR_UNBOOTABLE | ATTR_ACTIVE) != ATTR_ACTIVE {
        return Err(());
    }
    let android = d.get(loc.boot_start * 8)?;
    let image = d.get(loc.boot_start * 8 + 8)?;
    if &android[..8] != b"ANDROID!"
        || u32le(&android, 40) != 4
        || &image[56..60] != b"ARM\x64"
        || &image[64..104] != stamp
    {
        return Err(());
    }
    Ok(loc)
}

/// Mark the running active slot (`boot_a` on LUN 3 or `boot_b` on LUN 5)
/// successful (`bit 6 = 0x40`) after verifying the installed `FGIMAGE1` stamp
/// matches the loader's handoff `stamp`.
pub fn mark(d: &mut (impl Media + ?Sized), capacity: u32, stamp: &[u8; 40]) -> Result<bool, ()> {
    let loc = locate_running(d, capacity, stamp)?;
    let cur = loc.authoritative_attr();
    // Only allow repairing a prior interrupted `mark()` where copies differed solely in bit 6.
    if loc.guids_diverged
        || (loc.primary_attr & !ATTR_SUCCESSFUL) != (loc.backup_attr & !ATTR_SUCCESSFUL)
    {
        return Err(());
    }
    write_attr(d, loc, cur | ATTR_SUCCESSFUL)
}

/// The slot that runs (its image is the loader's `stamp`) and whether this
/// start is a try. The other slot's record is read only where it decides
/// that, and then a record that cannot be read is an error, not a "no".
fn running_slot(luns: &mut impl LunMedia, stamp: &[u8; 40]) -> Result<(BootSlot, bool), ()> {
    for slot in [BootSlot::B, BootSlot::A] {
        let found = luns.with_lun(slot.boot_lun(), |d, cap| {
            let loc = locate_running(d, cap, stamp)?;
            Ok((loc.slot, SlotAttr(loc.authoritative_attr())))
        });
        let Ok((running, attr)) = found else { continue };
        if attr.successful() || attr.tries() > TRY_TRIES {
            return Ok((running, false));
        }
        let other = luns.with_lun(running.other().boot_lun(), |d, cap| {
            read_slot_attr(d, cap, running.other())
        })?;
        return Ok((running, attr.is_try_beside(other)));
    }
    Err(())
}

/// Whether the system running from `running` is only being tried: from the two
/// slots' records alone, which Storage writes as it switches and nothing above
/// it can. (`running`, found when Storage opened the disk: a try that waits for
/// the restart may hold the very image that runs now in the other slot.)
pub fn is_try(luns: &mut impl LunMedia, running: BootSlot, stamp: &[u8; 40]) -> Result<bool, ()> {
    running_slot(luns, stamp).map(|(slot, trying)| trying && slot == running)
}

/// What a healthy start did to its own slot's record.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Marked {
    /// It was marked successful before: nothing written.
    Already,
    /// It is marked successful now.
    Now,
    /// It is a try: nothing written, the next restart goes back.
    Held,
}

/// Mark the running slot successful, unless this start is a try. Where that
/// cannot be told it is an error, and the slot is not marked.
pub fn mark_or_hold(luns: &mut impl LunMedia, stamp: &[u8; 40]) -> Result<Marked, ()> {
    let (running, trying) = running_slot(luns, stamp)?;
    if trying {
        return Ok(Marked::Held);
    }
    let changed = luns.with_lun(running.boot_lun(), |d, cap| mark(d, cap, stamp))?;
    Ok(if changed { Marked::Now } else { Marked::Already })
}

/// The owner keeps the system being tried: its slot is marked successful, in
/// the backup GPT and then the primary, and both are read back. Refused when
/// this start is not a try.
pub fn mark_kept(luns: &mut impl LunMedia, running: BootSlot, stamp: &[u8; 40]) -> Result<(), ()> {
    if !is_try(luns, running, stamp)? {
        return Err(());
    }
    luns.with_lun(running.boot_lun(), |d, cap| {
        mark(d, cap, stamp)?;
        let loc = locate_running(d, cap, stamp)?;
        let kept = |healthy: bool, attr: u8| healthy && SlotAttr(attr).successful();
        if kept(loc.primary_healthy, loc.primary_attr) && kept(loc.backup_healthy, loc.backup_attr) {
            Ok(())
        } else {
            Err(())
        }
    })
}

/// Host-testable Qualcomm/Motorola SM6225 ABL GPT byte-54 A<->B slot-selection,
/// retry-decrement, and automatic rollback model across LUN 3 (`boot_a`) and LUN 5 (`boot_b`).
pub struct GptBootModel;

impl GptBootModel {
    /// Simulate one ABL power-on across LUN 3 (`boot_a`) and LUN 5 (`boot_b`):
    /// - Marks any non-unbootable, unproven slot whose `tries == 0` as unbootable (`0x80`).
    /// - Selects the bootable slot of highest priority (active bit breaks ties; slot A
    ///   breaks remaining ties).
    /// - If the chosen slot is a counted trial (`!successful`), decrements `tries` by 1
    ///   on the chosen slot's LUN only (leaving the fallback LUN untouched).
    /// - If the chosen slot is a proven rollback fallback (`successful && !active`),
    ///   writes it as ABL's `RebootToTrySlot` does, `priority=3, active=1, tries=7` with
    ///   `successful` CLEARED, and starts again, which spends one of them; and, if it
    ///   currently holds `INACTIVE_TYPE_GUID`, swaps Qualcomm Type GUIDs back from the
    ///   failed peer slot (matching Motorola ABL `A/B SLOT ROLLBACK` + `SwapMultiSlotsGUID`).
    pub fn choose_slot(
        lun3: &mut (impl Media + ?Sized),
        cap3: u32,
        lun5: &mut (impl Media + ?Sized),
        cap5: u32,
    ) -> Result<Option<BootSlot>, ()> {
        let mut attr_a = read_slot_attr(lun3, cap3, BootSlot::A)?;
        let mut attr_b = read_slot_attr(lun5, cap5, BootSlot::B)?;

        if !attr_b.unbootable() && !attr_b.successful() && attr_b.tries() == 0 {
            let loc_b = locate(lun5, cap5, TargetFilter::BootBOnly)?;
            write_attr(lun5, loc_b, UNBOOTABLE_ATTR)?;
            attr_b = SlotAttr(UNBOOTABLE_ATTR);
        }
        if !attr_a.unbootable() && !attr_a.successful() && attr_a.tries() == 0 {
            let loc_a = locate(lun3, cap3, TargetFilter::BootAOnly)?;
            write_attr(lun3, loc_a, UNBOOTABLE_ATTR)?;
            attr_a = SlotAttr(UNBOOTABLE_ATTR);
        }

        let winner = match (attr_a.bootable(), attr_b.bootable()) {
            (false, false) => return Ok(None),
            (true, false) => BootSlot::A,
            (false, true) => BootSlot::B,
            (true, true) => {
                if attr_b.priority() > attr_a.priority()
                    || (attr_b.priority() == attr_a.priority() && attr_b.active() && !attr_a.active())
                {
                    BootSlot::B
                } else {
                    BootSlot::A
                }
            }
        };

        let winner_attr = match winner {
            BootSlot::A => attr_a,
            BootSlot::B => attr_b,
        };

        if !winner_attr.successful() {
            let next = winner_attr.with_tries(winner_attr.tries() - 1).0 | ATTR_ACTIVE;
            match winner {
                BootSlot::A => {
                    let loc = locate(lun3, cap3, TargetFilter::BootAOnly)?;
                    write_attr(lun3, loc, next)?;
                }
                BootSlot::B => {
                    let loc = locate(lun5, cap5, TargetFilter::BootBOnly)?;
                    write_attr(lun5, loc, next)?;
                }
            }
        } else if !winner_attr.active() {
            Self::reboot_to_try(lun3, cap3, lun5, cap5, winner)?;
            return Self::choose_slot(lun3, cap3, lun5, cap5);
        }
        Ok(Some(winner))
    }

    /// ABL's `RebootToTrySlot`: `winner`'s record becomes (attr & ~0x7f) | 0x3f, and its active
    /// Qualcomm Type GUIDs are restored if they were swapped.
    fn reboot_to_try(
        lun3: &mut (impl Media + ?Sized),
        cap3: u32,
        lun5: &mut (impl Media + ?Sized),
        cap5: u32,
        winner: BootSlot,
    ) -> Result<(), ()> {
        let loser = winner.other();
        let promoted = ATTR_PRIORITY_MASK | ATTR_ACTIVE | ATTR_TRIES_MASK;
        let (win_guid, lose_guid) = match winner {
            BootSlot::A => (
                locate(lun3, cap3, TargetFilter::BootAOnly)?.type_guid,
                locate(lun5, cap5, TargetFilter::BootBOnly)?.type_guid,
            ),
            BootSlot::B => (
                locate(lun5, cap5, TargetFilter::BootBOnly)?.type_guid,
                locate(lun3, cap3, TargetFilter::BootAOnly)?.type_guid,
            ),
        };
        let swap_back = win_guid == INACTIVE_TYPE_GUID && lose_guid != INACTIVE_TYPE_GUID;
        let swap_table = if swap_back {
            Some(match loser {
                BootSlot::A => collect_active_guids(lun3, cap3, BootSlot::A)?,
                BootSlot::B => collect_active_guids(lun5, cap5, BootSlot::B)?,
            })
        } else {
            None
        };
        match winner {
            BootSlot::A => {
                let loc_w = locate(lun3, cap3, TargetFilter::BootAOnly)?;
                let tx = swap_table.as_ref().map_or(GuidTransform::None, GuidTransform::Activate);
                commit_gpt_update(lun3, loc_w, promoted, tx)?;
                if let Some(t) = swap_table.as_ref() {
                    let loc_l = locate(lun5, cap5, TargetFilter::BootBOnly)?;
                    let cur_l = loc_l.authoritative_attr();
                    commit_gpt_update(lun5, loc_l, cur_l, GuidTransform::Deactivate(t))?;
                }
            }
            BootSlot::B => {
                let loc_w = locate(lun5, cap5, TargetFilter::BootBOnly)?;
                let tx = swap_table.as_ref().map_or(GuidTransform::None, GuidTransform::Activate);
                commit_gpt_update(lun5, loc_w, promoted, tx)?;
                if let Some(t) = swap_table.as_ref() {
                    let loc_l = locate(lun3, cap3, TargetFilter::BootAOnly)?;
                    let cur_l = loc_l.authoritative_attr();
                    commit_gpt_update(lun3, loc_l, cur_l, GuidTransform::Deactivate(t))?;
                }
            }
        }
        Ok(())
    }

    /// Switched on, however often the phone then restarts by itself: the bootloader that
    /// `bBootLunEn` names, and the slot it starts in the end. Where its own slot is not the one the
    /// records name ("Mismatching bootloader and Android") it looks at neither the successful nor
    /// the unbootable-when-spent rule: each start spends one of that slot's tries and restarts, and
    /// the one that finds none gives it another try (`reboot_to_try`) and points the boot LUN at it.
    pub fn power_on(
        lun3: &mut (impl Media + ?Sized),
        cap3: u32,
        lun5: &mut (impl Media + ?Sized),
        cap5: u32,
        boot_lun_en: &mut u8,
    ) -> Result<Option<BootSlot>, ()> {
        loop {
            let a = read_slot_attr(lun3, cap3, BootSlot::A)?;
            let b = read_slot_attr(lun5, cap5, BootSlot::B)?;
            let named = [(BootSlot::A, a), (BootSlot::B, b)].into_iter().find(|(_, attr)| attr.active() && !attr.unbootable());
            match named {
                Some((slot, attr)) if slot.ufs_boot_lun_en() != *boot_lun_en => {
                    if attr.tries() == 0 {
                        Self::reboot_to_try(lun3, cap3, lun5, cap5, slot)?;
                        *boot_lun_en = slot.ufs_boot_lun_en();
                        continue;
                    }
                    let spent = attr.with_tries(attr.tries() - 1).0;
                    match slot {
                        BootSlot::A => {
                            let loc = locate(lun3, cap3, TargetFilter::BootAOnly)?;
                            write_attr(lun3, loc, spent)?;
                        }
                        BootSlot::B => {
                            let loc = locate(lun5, cap5, TargetFilter::BootBOnly)?;
                            write_attr(lun5, loc, spent)?;
                        }
                    }
                }
                _ => {
                    let chosen = Self::choose_slot(lun3, cap3, lun5, cap5)?;
                    if let Some(slot) = chosen {
                        *boot_lun_en = slot.ufs_boot_lun_en();
                    }
                    return Ok(chosen);
                }
            }
        }
    }
}
