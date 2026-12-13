//! Writing a full-system update into the inactive boot slot.
//!
//! Who may do what (storage.rs routes the requests):
//!
//! - The Open Runtime (badge 3, for Settings or the Agent; runtime/open/
//!   update.rs) writes and reads sectors of the INACTIVE slot only, through
//!   the 64 KiB app window, and asks Storage to hash what is on the disk, in
//!   order from sector 0. It can never address the running slot, the slot
//!   metadata or anything else on the disk, and it cannot make a slot
//!   bootable.
//! - The supervisor (badge 0) reads the manifest the update put in the
//!   inactive slot's last sector, takes the digest of what Storage read
//!   back, checks the signature itself (system/package-manager/ota.rs) and
//!   only then asks Storage to switch. Storage switches only if the digest it
//!   holds covers exactly the sectors named and equals the one the
//!   supervisor checked; any write since the hash cancels it. Once the
//!   system has run healthy the supervisor asks Storage to mark the running
//!   slot successful, so the bootloader stops spending its tries.
//!
//! The first write of a boot marks the inactive slot unbootable (and flushes)
//! before any image byte changes, so a torn or half-written slot is never
//! booted even if it was bootable before. The slot metadata is Android's
//! bootloader_control (targets/moto-g-pure/slot.rs).
//!
//! Three rules keep a fallback slot (as AOSP's update_engine does):
//!
//! - Nothing is written and nothing switched while the running slot is still
//!   a trial (not marked successful): during a trial the inactive slot is the
//!   only known-good system, and making it unbootable could leave none.
//! - The manifest is held in memory until the switch, so a bundle the
//!   supervisor refuses (`update check`) has changed nothing on the disk,
//!   the inactive slot's metadata included.
//! - A switch to a written slot always makes it unbootable first and then
//!   active, so the activated slot is a counted trial even if it was proven
//!   before. Going back (below) makes it a counted trial too, in the same
//!   change that activates it.
//!
//! Two things need the person's yes, which only the trusted UI in Display can
//! record here (`Approvals`): installing a system their own Mac built (a
//! manifest with key ID 3, system/package-manager/ota.rs), and going back to
//! the proven system in the other slot without writing it (`go_back`). Both
//! are held in memory and serve once. Until an owner's manifest is approved
//! no sector of the other slot is written, so a system nobody said yes to
//! does not cost the fallback.
//!
//! On a board whose bootloader lets it (`Approvals::can_try`: the Moto G Play
//! 2024), the person may say yes to an owner's system only as a try. The slot
//! then gets one start and is not marked successful when it has run well, so
//! any restart is the bootloader going back to the system before; the other
//! slot stays as it is, as in any trial. The slots' own records say that a
//! start is a try (slot_health.rs `is_try`); that it ran well (`held`) is
//! remembered here, until it restarts. Only the person's word on Display
//! (`keep`) marks the slot.
#![allow(dead_code)]

#[path = "sha256.rs"]
pub mod sha256;
#[path = "../../targets/moto-g-pure/slot.rs"]
pub mod slot;

use sha256::Sha256;

pub type Sector = [u8; 512];

/// Raw access to the sectors this module computes; the backend may refuse
/// anything outside the geometry it reported.
pub trait Medium {
    fn read(&mut self, lba: u32) -> Result<Sector, ()>;
    fn write(&mut self, lba: u32, sector: &mut Sector) -> Result<(), ()>;
    fn flush(&mut self) -> Result<(), ()>;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Geometry {
    /// The sector holding bootloader_control (misc + 4 on the handset).
    pub control: u32,
    /// First sector of slot A and slot B.
    pub first: [u32; 2],
    /// Sectors of each slot that an update may use; the last holds the manifest.
    pub sectors: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// No slot geometry, no valid metadata or no known running slot.
    Unavailable,
    Bounds,
    Io,
    Metadata(slot::Error),
    /// A hash step that does not continue where the last one stopped.
    Order,
    /// The supervisor's digest is not what Storage read back, or nothing was hashed.
    Digest,
    /// The running slot is still a trial: it must be marked successful first.
    Trial,
    /// The person has not approved this.
    Approval,
    /// The other slot holds no proven system to go back to.
    NoPrevious,
    /// This board has no way to start a system only as a try.
    NoTry,
    /// No healthy try runs that could be kept.
    NothingToKeep,
}

/// The word that `update info` is made from (runtime/open/update.rs) holds the
/// inactive slot's sectors in its low bits, and above them:
pub const INFO_RUNNING: u32 = 1 << 31; // the running slot is B
pub const INFO_TRIAL: u32 = 1 << 30; // it is not marked successful
pub const INFO_TRY: u32 = 1 << 29; // this start is a try
pub const INFO_HELD: u32 = 1 << 28; // and it has run well
pub const INFO_CAN_TRY: u32 = 1 << 27; // this board can start a system as a try
pub const INFO_SECTORS: u32 = INFO_CAN_TRY - 1;
/// The whole word when the slots' records cannot be read just now (a word with
/// no sectors): not "no try", by which the system would pass for kept and what
/// belongs to the one before would be dropped.
pub const INFO_UNREAD: u32 = INFO_TRIAL;

/// Most sectors hashed by one request, so Storage keeps answering others.
pub const HASH_STEP: u32 = 2048;

/// ota.rs OWNER_KEY_ID and OWNER_BLOCK: a manifest that carries its own key,
/// and the bytes of it that an approval covers.
pub const OWNER_KEY_ID: u32 = 3;
pub const OWNER_BLOCK: usize = 224;
fn owners(manifest: &Sector) -> bool {
    manifest[4..8] == OWNER_KEY_ID.to_le_bytes()
}

/// The manifest sent for this update, which only `switch` writes to the disk,
/// and what the person has approved since the phone started.
pub struct Staged {
    manifest: Option<Sector>,
    /// The digest of the owner's manifest above, once approved.
    approved: Option<[u8; 32]>,
    /// That yes was to trying it, not to installing it.
    as_try: bool,
    /// Going back to the system in the other slot was approved.
    back: bool,
    /// The other slot was written, or made ready for it, since the phone started.
    written: bool,
}
impl Staged {
    const fn new() -> Staged {
        Staged { manifest: None, approved: None, as_try: false, back: false, written: false }
    }
    /// A new manifest: whatever was approved was something else.
    fn put(&mut self, manifest: Option<Sector>) {
        *self = Staged { manifest, written: self.written, ..Staged::new() };
    }
    /// What an approval covers of the owner's manifest waiting for one.
    pub fn owner(&self) -> Option<&[u8]> {
        self.manifest.as_ref().filter(|m| owners(m)).map(|m| &m[..OWNER_BLOCK])
    }
    /// The person said yes to the owner's manifest whose digest this is: to
    /// installing it, or only to trying it.
    fn approve(&mut self, digest: &[u8; 32], as_try: bool) -> Result<(), Error> {
        let mut sha = Sha256::new();
        sha.update(self.owner().ok_or(Error::Approval)?);
        if &sha.finish() != digest {
            return Err(Error::Approval);
        }
        self.approved = Some(*digest);
        self.as_try = as_try;
        Ok(())
    }
    pub fn approved(&self) -> Option<[u8; 32]> {
        self.approved
    }
    /// An owner's system may touch the disk only once it is approved.
    fn permits(&self, manifest: &Sector) -> Result<(), Error> {
        if owners(manifest) && self.approved.is_none() { Err(Error::Approval) } else { Ok(()) }
    }
}

/// What Display asks of either updater about the person's approvals
/// (storage.rs), over its medium `M`.
pub trait Approvals<M> {
    fn staged(&mut self) -> &mut Staged;
    /// Whether a system can be started only as a try here.
    fn can_try(&self) -> bool {
        false
    }
    /// The person said yes to the owner's manifest whose digest this is.
    /// `as_try`: to one start of it. The switch goes by this record alone, so
    /// neither the app that installs nor the supervisor chooses.
    fn approve(&mut self, digest: &[u8; 32], as_try: bool) -> Result<(), Error> {
        if as_try && !self.can_try() {
            return Err(Error::NoTry);
        }
        self.staged().approve(digest, as_try)
    }
    /// Whether a try runs that has run well, so that it may be kept.
    fn can_keep(&self, _m: &mut M) -> Result<bool, Error> {
        Ok(false)
    }
    /// The person keeps it: its slot is marked successful. Kept already: nothing is written.
    fn keep(&mut self, _m: &mut M) -> Result<(), Error> {
        Err(Error::NothingToKeep)
    }
    /// Whether the other slot holds a system that ran here, marked itself
    /// successful and has not been touched since the phone started, and the
    /// running one is proven too.
    fn can_go_back(&self, m: &mut M) -> Result<bool, Error>;
    /// The person said yes to going back: good for one `go_back`.
    fn approve_back(&mut self, m: &mut M) -> Result<(), Error> {
        if !self.can_go_back(m)? {
            return Err(Error::NoPrevious);
        }
        self.staged().back = true;
        Ok(())
    }
    /// Spend that approval.
    fn take_back(&mut self, m: &mut M) -> Result<(), Error> {
        if !core::mem::take(&mut self.staged().back) {
            return Err(Error::Approval);
        }
        if self.can_go_back(m)? { Ok(()) } else { Err(Error::NoPrevious) }
    }
}

fn info_word(running: Option<usize>, sectors: u32, trial: bool) -> u32 {
    let Some(running) = running.filter(|_| sectors != 0) else { return 0 };
    sectors & INFO_SECTORS | if running == 1 { INFO_RUNNING } else { 0 } | if trial { INFO_TRIAL } else { 0 }
}

pub struct Updater {
    geo: Option<Geometry>,
    running: usize,
    /// The inactive slot was made unbootable since the last switch (or boot).
    guarded: bool,
    sha: Sha256,
    hashed: u32,
    staged: Staged,
}

impl Updater {
    /// `running` is the slot the bootloader started; without it nothing is allowed.
    pub fn new(geo: Option<Geometry>, running: Option<usize>) -> Updater {
        let ok = running.is_some_and(|r| r < 2) && geo.is_some_and(|g| g.sectors >= 2);
        Updater { geo: if ok { geo } else { None }, running: running.unwrap_or(0), guarded: false, sha: Sha256::new(), hashed: 0, staged: Staged::new() }
    }
    /// The QEMU model: the slot the bootloader recorded in slot_suffix.
    pub fn from_control(geo: Option<Geometry>, m: &mut impl Medium) -> Updater {
        let running = geo.and_then(|g| m.read(g.control).ok()).and_then(|s| slot::Control::decode(&s).ok()).and_then(|c| c.suffix());
        Updater::new(geo, running)
    }
    pub fn running(&self) -> Option<usize> {
        self.geo.map(|_| self.running)
    }
    fn inactive(&self) -> usize {
        1 - self.running
    }
    /// Sectors of the inactive slot, 0 when updates are unavailable.
    pub fn capacity(&self) -> u32 {
        self.geo.map_or(0, |g| g.sectors)
    }
    /// What `update info` is made from (`INFO_SECTORS`); 0 when updates are unavailable.
    pub fn info(&self, m: &mut impl Medium) -> u32 {
        match self.proven(m) {
            Err(Error::Unavailable) => 0,
            Err(_) => INFO_UNREAD,
            Ok(proven) => info_word(self.running(), self.capacity(), !proven),
        }
    }
    fn lba(&self, first: u32, count: u32) -> Result<u32, Error> {
        let g = self.geo.ok_or(Error::Unavailable)?;
        if count == 0 || first.checked_add(count).map_or(true, |end| end > g.sectors) {
            return Err(Error::Bounds);
        }
        Ok(g.first[self.inactive()] + first)
    }
    fn metadata(&self, m: &mut impl Medium, change: impl FnOnce(&mut slot::Control) -> Result<bool, slot::Error>) -> Result<bool, Error> {
        let g = self.geo.ok_or(Error::Unavailable)?;
        let cell = core::cell::RefCell::new(&mut *m);
        let changed = slot::update(|| cell.borrow_mut().read(g.control), |s| cell.borrow_mut().write(g.control, s), change)
            .map_err(Error::Metadata)?;
        if changed {
            m.flush().map_err(|_| Error::Io)?;
        }
        Ok(changed)
    }
    /// Whether the running slot is marked successful, read from the disk now.
    pub fn proven(&self, m: &mut impl Medium) -> Result<bool, Error> {
        let g = self.geo.ok_or(Error::Unavailable)?;
        let s = m.read(g.control).map_err(|_| Error::Io)?;
        let c = slot::Control::decode(&s).map_err(Error::Metadata)?;
        Ok(c.slot(self.running).successful)
    }
    /// Make the inactive slot unbootable (once per update) after checking that
    /// the running slot is proven.
    fn guard(&mut self, m: &mut impl Medium) -> Result<(), Error> {
        if !self.proven(m)? {
            return Err(Error::Trial);
        }
        if !self.guarded {
            let inactive = self.inactive();
            self.staged.written = true;
            self.metadata(m, |c| c.set_unbootable(inactive))?;
            self.guarded = true;
        }
        Ok(())
    }
    /// Write sectors of the inactive slot from `first`. A single sector at
    /// the manifest's place is the manifest: it is kept in memory (the disk
    /// is not touched) until `switch`. Image writes never cover that sector.
    pub fn write(&mut self, m: &mut impl Medium, first: u32, sectors: &mut [Sector]) -> Result<(), Error> {
        let at = self.lba(first, sectors.len() as u32)?;
        let last = self.capacity() - 1;
        // Whatever was hashed no longer describes the slot.
        self.sha = Sha256::new();
        self.hashed = 0;
        if first == last && sectors.len() == 1 {
            self.staged.put(Some(sectors[0]));
            return Ok(());
        }
        if first + sectors.len() as u32 > last {
            return Err(Error::Bounds);
        }
        if let Some(manifest) = &self.staged.manifest {
            self.staged.permits(manifest)?;
        }
        if !self.guarded {
            self.guard(m)?;
        }
        for (k, s) in sectors.iter_mut().enumerate() {
            m.write(at + k as u32, s).map_err(|_| Error::Io)?;
        }
        Ok(())
    }
    pub fn read(&self, m: &mut impl Medium, first: u32, out: &mut [Sector]) -> Result<(), Error> {
        let at = self.lba(first, out.len() as u32)?;
        for (k, s) in out.iter_mut().enumerate() {
            *s = m.read(at + k as u32).map_err(|_| Error::Io)?;
        }
        Ok(())
    }
    /// Hash `count` sectors from `first` as they read back from the disk.
    /// Steps go in order from sector 0 and never cover the manifest sector.
    /// Returns the sectors hashed so far.
    pub fn hash(&mut self, m: &mut impl Medium, first: u32, count: u32) -> Result<u32, Error> {
        let cap = self.capacity();
        if first != self.hashed {
            return Err(Error::Order);
        }
        if count > HASH_STEP || cap == 0 || first.saturating_add(count) > cap - 1 {
            return Err(Error::Bounds);
        }
        let at = self.lba(first, count)?;
        // Data written must be on the medium before it counts as read back.
        m.flush().map_err(|_| Error::Io)?;
        for k in 0..count {
            match m.read(at + k) {
                Ok(s) => self.sha.update(&s),
                Err(()) => {
                    self.sha = Sha256::new();
                    self.hashed = 0;
                    return Err(Error::Io);
                }
            }
        }
        self.hashed += count;
        Ok(self.hashed)
    }
    /// The manifest sector: the last sector of the inactive slot.
    /// The one sent in this boot if there is one, else what the disk holds.
    pub fn manifest(&self, m: &mut impl Medium) -> Result<Sector, Error> {
        if let Some(p) = self.staged.manifest.filter(|_| self.geo.is_some()) {
            return Ok(p);
        }
        let mut out = [[0u8; 512]; 1];
        self.read(m, self.capacity().saturating_sub(1), &mut out)?;
        Ok(out[0])
    }
    /// The digest of exactly `sectors` sectors read back from sector 0.
    pub fn digest(&self, sectors: u32) -> Result<[u8; 32], Error> {
        if sectors == 0 || self.hashed != sectors {
            return Err(Error::Digest);
        }
        Ok(self.sha.clone().finish())
    }
    /// Make the inactive slot the one the bootloader tries next (the
    /// supervisor has checked the manifest's signature and `expect`).
    /// The slot is made unbootable first (if no write did so), so it is
    /// activated as a counted trial whatever its successful bit said, and
    /// never while the running slot is itself a trial.
    pub fn switch(&mut self, m: &mut impl Medium, sectors: u32, expect: &[u8; 32]) -> Result<(), Error> {
        if &self.digest(sectors)? != expect {
            return Err(Error::Digest);
        }
        self.staged.permits(&self.manifest(m)?)?;
        self.guard(m)?;
        if let Some(mut p) = self.staged.manifest {
            let at = self.lba(self.capacity() - 1, 1)?;
            m.write(at, &mut p).map_err(|_| Error::Io)?;
        }
        m.flush().map_err(|_| Error::Io)?;
        let (inactive, running) = (self.inactive(), self.running);
        self.metadata(m, |c| c.set_active(inactive, running).map(|_| true))?;
        self.switched();
        Ok(())
    }
    fn switched(&mut self) {
        // A later write must make the slot unbootable again first.
        self.guarded = false;
        self.staged.put(None);
        self.sha = Sha256::new();
        self.hashed = 0;
    }
    /// Start the proven system in the other slot next, as it is, once the
    /// person has approved that: a counted trial like any switch, in one
    /// write of the metadata.
    pub fn go_back(&mut self, m: &mut impl Medium) -> Result<(), Error> {
        self.take_back(m)?;
        let (inactive, running) = (self.inactive(), self.running);
        self.metadata(m, |c| {
            c.set_unbootable(inactive)?;
            c.set_active(inactive, running).map(|_| true)
        })?;
        self.switched();
        Ok(())
    }
    /// The running system is healthy: stop the bootloader spending tries on it.
    /// Ok(false) when it was already marked (nothing written).
    pub fn mark_successful(&mut self, m: &mut impl Medium) -> Result<bool, Error> {
        let running = self.running;
        self.metadata(m, |c| c.mark_successful(running))
    }
}

impl<M: Medium> Approvals<M> for Updater {
    fn staged(&mut self) -> &mut Staged {
        &mut self.staged
    }
    fn can_go_back(&self, m: &mut M) -> Result<bool, Error> {
        let g = self.geo.ok_or(Error::Unavailable)?;
        let s = m.read(g.control).map_err(|_| Error::Io)?;
        let c = slot::Control::decode(&s).map_err(Error::Metadata)?;
        let other = self.inactive();
        Ok(!self.staged.written && c.slot(self.running).successful && c.slot(other).successful && c.bootable(other))
    }
}

/// Backend for Fogona A<->B inactive-slot GPT OTA across UFS LUN 3 (`boot_a`)
/// and LUN 5 (`boot_b`). The running slot is never touched during staging or
/// read-back hashing; only `switch_to_target()` demotes it to proven fallback.
pub trait FogonaSlotMedium {
    /// Whether the currently running slot is active and marked successful (read live from its GPT).
    fn running_proven(&mut self) -> Result<bool, ()>;
    /// Whether the INACTIVE target slot is marked successful and not unbootable (read live from its GPT).
    fn target_proven(&mut self) -> Result<bool, ()>;
    /// Mark the INACTIVE target slot unbootable (`0x80`, backup GPT then primary GPT)
    /// before writing any image sector. Must never touch the running slot.
    fn guard_target_unbootable(&mut self) -> Result<(), ()>;
    /// Commit the A<->B switch after manifest write + flush, or to a proven target as it is:
    /// re-verify staged v4/`ARM\x64`/`FGIMAGE1` head on target, arm target as active
    /// counted trial (`0x37`), demote proven running slot to rollback fallback
    /// (`priority=2`, `active=0`, `successful=1` preserved), swap Qualcomm Type GUIDs
    /// if applicable, and switch UFS `bBootLunEn` to the target XBL LUN. `as_try`: the
    /// target gets one start (`0x0f`) and the fallback `priority=1`.
    fn switch_to_target(&mut self, as_try: bool) -> Result<(), ()>;
    /// Whether this start is a try, read live from both slots' GPTs (slot_health.rs `is_try`).
    fn running_try(&mut self) -> Result<bool, ()>;
    /// Mark the slot of a try successful, and read that back (slot_health.rs `mark_kept`).
    fn keep_running(&mut self) -> Result<(), ()>;
    /// Write whole 512-byte sectors to the INACTIVE target slot from offset `first` (64 KiB DMA runs).
    fn write_target_run(&mut self, first: u32, buf: &[u8]) -> Result<(), ()>;
    /// Read whole 512-byte sectors from the INACTIVE target slot from offset `first` (64 KiB DMA runs).
    fn read_target_run(&mut self, first: u32, buf: &mut [u8]) -> Result<(), ()>;
    /// Flush the INACTIVE target slot's UFS LUN (`SYNCHRONIZE CACHE(10)`).
    fn flush_target(&mut self) -> Result<(), ()>;
    /// Validate Android boot v4 + `ARM\x64` + `FGIMAGE1` image head before touching flash.
    fn validate_head(&self, sector0: &Sector, kernel_head: &Sector) -> Result<(), ()>;
}

/// Fogona A<->B inactive-slot ping-pong OTA state machine:
/// - Unavailable (`capacity == 0`) on RAM `fastboot boot` trials, ambiguous GPTs,
///   or unpopulated inactive-slot bootloader firmware (`slot == None`).
/// - Refuses writes and switches while the running slot is still an unproven trial
///   (`Error::Trial`), keeping the inactive slot intact as rollback.
/// - Validates the Android boot v4 + `ARM\x64` + `FGIMAGE1` header before touching flash.
/// - Marks the INACTIVE target slot unbootable (`0x80`) before the first image write,
///   never touching the running slot during download, retry, or read-back SHA-256.
/// - A system approved as a try gets one start, and once the supervisor has called it
///   healthy (`held`) the person may keep it (`Approvals::keep`).
/// - Holds the manifest sector in memory until `switch()`, reads back and hashes
///   with multi-block UFS DMA runs, then writes manifest + flushes + switches active
///   slot to the target as a counted trial while keeping the running slot proven.
pub struct FogonaAbUpdater {
    slot: Option<(usize, u32)>,
    /// This start is a try and has run well (slot_health.rs `Marked::Held`).
    held: bool,
    guarded: bool,
    sha: Sha256,
    hashed: u32,
    staged: Staged,
}

impl FogonaAbUpdater {
    /// `slot` is `Some((running_slot_index, target_sectors))` (`0` = A, `1` = B).
    pub fn new(slot: Option<(usize, u32)>) -> Self {
        Self {
            slot: slot.filter(|&(r, n)| r < 2 && n >= 16),
            held: false,
            guarded: false,
            sha: Sha256::new(),
            hashed: 0,
            staged: Staged::new(),
        }
    }
    pub fn running(&self) -> Option<usize> {
        self.slot.map(|(r, _)| r)
    }
    pub fn target(&self) -> Option<usize> {
        self.slot.map(|(r, _)| 1 - r)
    }
    pub fn capacity(&self) -> u32 {
        self.slot.map_or(0, |(_, n)| n)
    }
    pub fn proven(&self, m: &mut impl FogonaSlotMedium) -> Result<bool, Error> {
        self.slot.ok_or(Error::Unavailable)?;
        m.running_proven().map_err(|_| Error::Io)
    }
    /// The supervisor found the system healthy and its slot was left unmarked:
    /// a try the person may keep from now on. Gone when Storage starts again,
    /// and then the supervisor says so again.
    pub fn hold(&mut self) {
        self.held = true;
    }
    /// What `update info` is made from (`INFO_SECTORS`); 0 when updates are unavailable.
    pub fn info(&self, m: &mut impl FogonaSlotMedium) -> u32 {
        let trial = match self.proven(m) {
            Err(Error::Unavailable) => return 0,
            Err(_) => return INFO_UNREAD,
            Ok(proven) => !proven,
        };
        let trying = match if trial { m.running_try() } else { Ok(false) } {
            Err(()) => return INFO_UNREAD,
            Ok(false) => 0,
            Ok(true) if self.held => INFO_TRY | INFO_HELD,
            Ok(true) => INFO_TRY,
        };
        info_word(self.running(), self.capacity(), trial) | trying | INFO_CAN_TRY
    }
    const BOOT_V4_MAX_BYTES: u64 = (96 * 1024 * 1024) - 4096;

    fn v4_total_bytes(sector0: &[u8]) -> Option<u64> {
        if sector0.len() < 512 || &sector0[..8] != b"ANDROID!" {
            return None;
        }
        let u32le = |off: usize| u32::from_le_bytes(sector0[off..off + 4].try_into().unwrap());
        let kernel_size = u32le(8);
        let ramdisk_size = u32le(12);
        let header_size = u32le(20);
        let header_version = u32le(40);
        if header_version != 4 || header_size != 1584 || kernel_size < 104 {
            return None;
        }
        let page = 4096u64;
        let align = |n: u32| u64::from(n).checked_add(page - 1).map(|v| (v / page) * page);
        let total = page
            .checked_add(align(kernel_size)?)?
            .checked_add(align(ramdisk_size)?)?;
        (total <= Self::BOOT_V4_MAX_BYTES).then_some(total)
    }

    fn check_v4_sector0(sector0: &[u8], cap: u32) -> bool {
        let Some(total) = Self::v4_total_bytes(sector0) else {
            return false;
        };
        let Some(slot_bytes) = cap.checked_sub(1).map(|s| u64::from(s) * 512) else {
            return false;
        };
        total <= slot_bytes
    }

    fn validate_incoming_head(m: &impl FogonaSlotMedium, data: &[u8], cap: u32) -> Result<(), Error> {
        if !Self::check_v4_sector0(&data[..512], cap) {
            return Err(Error::Metadata(slot::Error::Magic));
        }
        if data.len() >= 9 * 512 {
            let s0: &Sector = data[..512].try_into().unwrap();
            let s8: &Sector = data[8 * 512..9 * 512].try_into().unwrap();
            m.validate_head(s0, s8).map_err(|_| Error::Metadata(slot::Error::Magic))
        } else {
            Ok(())
        }
    }
    pub fn write_bytes(&mut self, m: &mut impl FogonaSlotMedium, first: u32, data: &[u8]) -> Result<(), Error> {
        let (_, cap) = self.slot.ok_or(Error::Unavailable)?;
        if data.is_empty() || data.len() % 512 != 0 {
            return Err(Error::Bounds);
        }
        let count = (data.len() / 512) as u32;
        if first.checked_add(count).map_or(true, |end| end > cap) {
            return Err(Error::Bounds);
        }
        let last = cap - 1;
        self.sha = Sha256::new();
        self.hashed = 0;
        if first == last && count == 1 {
            let mut s = [0u8; 512];
            s.copy_from_slice(data);
            self.staged.put(Some(s));
            return Ok(());
        }
        if first + count > last {
            return Err(Error::Bounds);
        }
        if let Some(manifest) = &self.staged.manifest {
            self.staged.permits(manifest)?;
        }
        if !self.guarded {
            if !self.proven(m)? {
                return Err(Error::Trial);
            }
            if first != 0 {
                return Err(Error::Order);
            }
            Self::validate_incoming_head(m, data, cap)?;
            self.staged.written = true;
            m.guard_target_unbootable().map_err(|_| Error::Io)?;
            self.guarded = true;
        } else if first == 0 {
            Self::validate_incoming_head(m, data, cap)?;
        }
        m.write_target_run(first, data).map_err(|_| Error::Io)
    }
    pub fn read_bytes(&self, m: &mut impl FogonaSlotMedium, first: u32, out: &mut [u8]) -> Result<(), Error> {
        let (_, cap) = self.slot.ok_or(Error::Unavailable)?;
        if out.is_empty() || out.len() % 512 != 0 {
            return Err(Error::Bounds);
        }
        let count = (out.len() / 512) as u32;
        if first.checked_add(count).map_or(true, |end| end > cap) {
            return Err(Error::Bounds);
        }
        m.read_target_run(first, out).map_err(|_| Error::Io)
    }
    pub fn hash(&mut self, m: &mut impl FogonaSlotMedium, first: u32, count: u32) -> Result<u32, Error> {
        let cap = self.capacity();
        if first != self.hashed {
            return Err(Error::Order);
        }
        if count == 0 || count > HASH_STEP || cap < 16 || first.saturating_add(count) > cap - 1 {
            return Err(Error::Bounds);
        }
        m.flush_target().map_err(|_| Error::Io)?;
        let mut buf = [0u8; 32 * 512];
        let mut done = 0u32;
        while done < count {
            let n = (count - done).min(32);
            let bytes = n as usize * 512;
            if m.read_target_run(first + done, &mut buf[..bytes]).is_err() {
                self.sha = Sha256::new();
                self.hashed = 0;
                return Err(Error::Io);
            }
            self.sha.update(&buf[..bytes]);
            done += n;
        }
        self.hashed += count;
        Ok(self.hashed)
    }
    pub fn manifest(&self, m: &mut impl FogonaSlotMedium) -> Result<Sector, Error> {
        let (_, cap) = self.slot.ok_or(Error::Unavailable)?;
        if let Some(p) = self.staged.manifest {
            return Ok(p);
        }
        let mut out = [0u8; 512];
        m.read_target_run(cap - 1, &mut out).map_err(|_| Error::Io)?;
        Ok(out)
    }
    pub fn digest(&self, sectors: u32) -> Result<[u8; 32], Error> {
        if sectors == 0 || self.hashed != sectors {
            return Err(Error::Digest);
        }
        Ok(self.sha.clone().finish())
    }
    pub fn switch(&mut self, m: &mut impl FogonaSlotMedium, sectors: u32, expect: &[u8; 32]) -> Result<(), Error> {
        let (_, cap) = self.slot.ok_or(Error::Unavailable)?;
        if &self.digest(sectors)? != expect {
            return Err(Error::Digest);
        }
        self.staged.permits(&self.manifest(m)?)?;
        if !self.proven(m)? {
            return Err(Error::Trial);
        }
        if !self.guarded {
            self.staged.written = true;
            m.guard_target_unbootable().map_err(|_| Error::Io)?;
            self.guarded = true;
        }
        if let Some(p) = self.staged.manifest {
            m.write_target_run(cap - 1, &p).map_err(|_| Error::Io)?;
        }
        m.flush_target().map_err(|_| Error::Io)?;
        m.switch_to_target(self.staged.approved.is_some() && self.staged.as_try).map_err(|_| Error::Io)?;
        self.switched();
        Ok(())
    }
    fn switched(&mut self) {
        self.guarded = false;
        self.staged.put(None);
        self.sha = Sha256::new();
        self.hashed = 0;
    }
    /// Start the proven system in the target slot next, as it is, once the
    /// person has approved that: the same counted switch as an update's, with
    /// nothing of the slot's image or manifest written. The slot is not made
    /// unbootable first, as its image stays: should the switch fail or the
    /// power go before it, the target is still the proven fallback it was.
    pub fn go_back(&mut self, m: &mut impl FogonaSlotMedium) -> Result<(), Error> {
        self.take_back(m)?;
        m.switch_to_target(false).map_err(|_| Error::Io)?;
        self.switched();
        Ok(())
    }
}

impl<M: FogonaSlotMedium> Approvals<M> for FogonaAbUpdater {
    fn staged(&mut self) -> &mut Staged {
        &mut self.staged
    }
    fn can_try(&self) -> bool {
        self.slot.is_some()
    }
    fn can_keep(&self, m: &mut M) -> Result<bool, Error> {
        self.slot.ok_or(Error::Unavailable)?;
        Ok(self.held && m.running_try().map_err(|_| Error::Io)?)
    }
    fn keep(&mut self, m: &mut M) -> Result<(), Error> {
        if self.can_keep(m)? {
            return m.keep_running().map_err(|_| Error::Io);
        }
        if self.held && self.proven(m)? { Ok(()) } else { Err(Error::NothingToKeep) }
    }
    fn can_go_back(&self, m: &mut M) -> Result<bool, Error> {
        let (_, cap) = self.slot.ok_or(Error::Unavailable)?;
        if self.staged.written || !self.proven(m)? || !m.target_proven().map_err(|_| Error::Io)? {
            return Ok(false);
        }
        // `switch_to_target` refuses a slot whose head is not VioletOS's; say
        // so here, before the person is asked.
        let mut head = [0u8; 9 * 512];
        m.read_target_run(0, &mut head).map_err(|_| Error::Io)?;
        Ok(Self::validate_incoming_head(m, &head, cap).is_ok())
    }
}
