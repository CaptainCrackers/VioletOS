//! Signed full-system updates (OTA): the manifest the supervisor checks
//! before it lets Storage switch the phone to a newly written boot slot.
//!
//! A bundle (tools/ota_bundle.py) is one 512-byte manifest sector followed by
//! the slot image, zero-padded to whole sectors. The slot image is what the
//! bootloader loads: on the handset the Android boot image (loader, seL4, the
//! supervisor with its pinned keys and factory catalog, /apps); in QEMU the
//! same files in a small container (tools/ota_boot.py). The phone writes the
//! image to the inactive slot from sector 0 and the manifest to the slot's
//! last sector. The manifest is
//!
//!    0  "VOT1"
//!    4  key_id      u32   the VPK2 signing key IDs (image/keys/README.md)
//!    8  version     u32   security version of the system, 1 or more
//!   12  target      u32   "QEMU", "MOTO" or "FOGO", as in VPK2
//!   16  layout      u32   1: QEMU slot container, 2: Android boot image v2, 3: Android boot image v4
//!   20  image_len   u32   bytes of slot image
//!   24  reserved    u32   0
//!   28  reserved    u32   0
//!   32  digest[32]        SHA-256 of the image zero-padded to whole sectors
//!   64  r[32] s[32]       ECDSA P-256 over SHA-256 of bytes 0..64
//!  128  zeros to the end of the sector, or the owner's part (below)
//!
//! Signed by the same keys as packages; the magic keeps a package signature
//! (whose message starts "VPK2") from passing as a manifest and the other way
//! round. The digest is checked against what Storage read back from the
//! slot after writing it (services/storage/slotwrite.rs), not against what
//! was sent. The version must be at least the running system's own version
//! (VIOLET_SYSTEM_VERSION at build time, 1 by default): an older signed
//! system is refused.
//!
//! An update the phone's owner built has key ID 3 (`OWNER_KEY_ID`), which no
//! image pins and no package may have. Its manifest carries the key itself:
//!
//!  128  "OWN1"
//!  132  public key[65]   uncompressed P-256 point that signs bytes 0..64
//!  197  name_len   u8    0 to 24
//!  198  name[24]         the Mac it comes from: printable ASCII, zero-padded
//!  222  zeros to the end of the sector
//!
//! Its signature only says that the manifest and that key belong together, so
//! a good one is worth nothing until the person holding the phone has said
//! yes to it: Display shows the name and the key's code (`Owner::code`) and
//! Storage keeps the SHA-256 of bytes 0..224 that was approved, for that
//! manifest alone and until it is replaced, installed or the phone restarts.
#![allow(dead_code)]

pub const MANIFEST: usize = 128;
pub const SIGNED: usize = 64;
const VOT1: u32 = 0x3154_4f56;
pub const LAYOUT_QEMU: u32 = 1;
pub const LAYOUT_ANDROID: u32 = 2;
pub const LAYOUT_ANDROID_V4: u32 = 3;
/// The key ID of a manifest that carries its own key (the module notes).
pub const OWNER_KEY_ID: u32 = 3;
/// The bytes of an owner's manifest that an approval covers.
pub const OWNER_BLOCK: usize = 224;
pub const OWNER_NAME: usize = 24;
const OWN1: u32 = 0x314e_574f;
pub const TARGET_FOGONA: u32 = 0x4f47_4f46; // "FOGO"

#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Refusal {
    Format,
    Target,
    Key,
    Signature,
    /// Older than the system running now.
    Version,
    /// The image does not fit the slot, or is empty.
    Size,
    /// Storage's read-back digest is not the manifest's.
    Digest,
    /// An owner's manifest, right in every way, that the person has not approved.
    Approval,
}

#[derive(Debug, PartialEq, Clone, Copy)]
pub struct Manifest {
    pub key_id: u32,
    pub version: u32,
    pub layout: u32,
    pub image_len: u32,
    pub digest: [u8; 32],
}

impl Manifest {
    /// Sectors the image takes in the slot.
    pub fn sectors(&self) -> u32 {
        self.image_len.div_ceil(512)
    }
}

fn word(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

/// The running system's security version, from the build.
pub const fn system_version() -> u32 {
    match option_env!("VIOLET_SYSTEM_VERSION") {
        None => 1,
        Some(text) => {
            let b = text.as_bytes();
            let mut v: u32 = 0;
            let mut i = 0;
            // A malformed value fails the build rather than meaning 0.
            if b.is_empty() || b.len() > 9 {
                panic!("VIOLET_SYSTEM_VERSION must be 1 to 999999999");
            }
            while i < b.len() {
                if !b[i].is_ascii_digit() {
                    panic!("VIOLET_SYSTEM_VERSION must be a number");
                }
                v = v * 10 + (b[i] - b'0') as u32;
                i += 1;
            }
            if v == 0 {
                panic!("VIOLET_SYSTEM_VERSION must be 1 or more");
            }
            v
        }
    }
}

/// The system version as the image carries it, so tools/ota_bundle.py can
/// read it from the image it signs and refuse a manifest version that is not
/// the one the image was built with (whose floor the phone enforces once it
/// runs that image): "VIOLETSYSVER", the version and its complement (u32 LE).
pub const NOTE_MAGIC: [u8; 12] = *b"VIOLETSYSVER";
pub const NOTE: usize = 20;
pub const fn version_note(v: u32) -> [u8; NOTE] {
    let mut n = [0u8; NOTE];
    let (a, b) = (v.to_le_bytes(), (!v).to_le_bytes());
    let mut i = 0;
    while i < 12 {
        n[i] = NOTE_MAGIC[i];
        i += 1;
    }
    i = 0;
    while i < 4 {
        n[12 + i] = a[i];
        n[16 + i] = b[i];
        i += 1;
    }
    n
}
pub fn note_version(n: &[u8; NOTE]) -> Option<u32> {
    let v = word(n, 12);
    (n[..12] == NOTE_MAGIC && word(n, 16) == !v && v != 0).then_some(v)
}

/// When the supervisor asks Storage to mark the running slot successful:
/// only once the system has run healthy since the components last started
/// (`healthy`), and again with a growing wait when Storage did not manage
/// it, a few times, until it has.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Mark {
    healthy: bool,
    done: bool,
    /// It answered that the slot is only tried: it is not marked.
    held: bool,
    tries: u32,
    next: u32,
}
/// Requests per boot before giving up (a build with no slot metadata answers
/// every one with an error).
pub const MARK_TRIES: u32 = 8;
impl Mark {
    pub const fn new() -> Mark {
        Mark { healthy: false, done: false, held: false, tries: 0, next: 0 }
    }
    /// The components (re)start: not healthy again until they have run so.
    /// That a try ran well is known to Storage's memory alone, so a Storage
    /// that started again is asked again.
    pub fn restart(&mut self) {
        self.healthy = false;
        self.done &= !self.held;
        self.held = false;
        self.tries = 0;
    }
    /// Whether to ask Storage now. `healthy`: the health period has passed
    /// since the last (re)start. `now` and `second` are timer ticks.
    pub fn due(&mut self, healthy: bool, now: u32) -> bool {
        if !healthy || self.done || self.tries >= MARK_TRIES {
            return false;
        }
        if !self.healthy {
            self.healthy = true;
            self.next = now;
        }
        now.wrapping_sub(self.next) as i32 >= 0
    }
    /// What Storage answered.
    pub fn result(&mut self, ok: bool, now: u32, second: u32) {
        if ok {
            self.done = true;
            return;
        }
        self.tries += 1;
        // 4, 8, 16 then 32 s between requests.
        self.next = now.wrapping_add(second.saturating_mul(2 << self.tries.min(4)));
    }
    /// The answer was that this start is a try, which Storage holds unmarked.
    pub fn hold(&mut self) {
        self.held = self.done;
    }
    pub fn done(&self) -> bool {
        self.done
    }
}

/// Whose build an owner's manifest says it is.
#[derive(Debug, PartialEq, Clone, Copy)]
pub struct Owner {
    pub key: [u8; 65],
    name: [u8; OWNER_NAME],
    len: usize,
}

impl Owner {
    /// The Mac's name; may be empty.
    pub fn name(&self) -> &str {
        core::str::from_utf8(&self.name[..self.len]).unwrap_or("")
    }
    /// What the phone and the Mac both show for the key: the first 4 bytes of
    /// its SHA-256 as "XXXX-XXXX".
    pub fn code(&self, sha256: fn(&[u8]) -> [u8; 32]) -> [u8; 9] {
        let digest = sha256(&self.key);
        let mut out = [b'-'; 9];
        for k in 0..8 {
            let digit = (digest[k / 2] >> (4 * (1 - k % 2))) & 15;
            out[k + k / 4] = b"0123456789ABCDEF"[digit as usize];
        }
        out
    }
}

/// The owner's part of a manifest with key ID 3, or None when it is not one
/// or any byte after the signature is not as the module notes say. `bytes`
/// may end anywhere from OWNER_BLOCK on.
pub fn owner_block(bytes: &[u8]) -> Option<Owner> {
    if bytes.len() < OWNER_BLOCK || word(bytes, 0) != VOT1 || word(bytes, 4) != OWNER_KEY_ID || word(bytes, 128) != OWN1 {
        return None;
    }
    let mut owner = Owner { key: [0; 65], name: [0; OWNER_NAME], len: bytes[197] as usize };
    owner.key.copy_from_slice(&bytes[132..197]);
    owner.name.copy_from_slice(&bytes[198..222]);
    let well_formed = owner.key[0] == 4
        && owner.len <= OWNER_NAME
        && owner.name[..owner.len].iter().all(|c| (0x20..=0x7e).contains(c))
        && owner.name[owner.len..].iter().chain(&bytes[222..]).all(|&c| c == 0);
    well_formed.then_some(owner)
}

/// What the person approves and Storage remembers: the digest of the whole
/// of an owner's manifest.
pub fn approval(bytes: &[u8], sha256: fn(&[u8]) -> [u8; 32]) -> Option<[u8; 32]> {
    bytes.get(..OWNER_BLOCK).map(sha256)
}

/// Check an owner's manifest, the slot's whole last sector, as `check` does
/// but with the one key it carries. It may be installed only once `approved`
/// (what Storage holds) is this manifest's `approval`.
pub fn check_owner(
    bytes: &[u8],
    target: u32,
    floor: u32,
    slot_sectors: u32,
    sha256: fn(&[u8]) -> [u8; 32],
    p256: fn(&[u8; 65], &[u8; 32], &[u8; 64]) -> bool,
) -> Result<Manifest, Refusal> {
    let owner = owner_block(bytes).ok_or(Refusal::Format)?;
    check_keys(bytes, target, &[(OWNER_KEY_ID, owner.key)], floor, slot_sectors, sha256, p256)
}

/// The last check of an owner's update, after every other one has passed.
pub fn approved(bytes: &[u8], held: Option<&[u8; 32]>, sha256: fn(&[u8]) -> [u8; 32]) -> Result<(), Refusal> {
    match (approval(bytes, sha256), held) {
        (Some(want), Some(held)) if want == *held => Ok(()),
        _ => Err(Refusal::Approval),
    }
}

/// Check a manifest (the first bytes of the slot's last sector) for a slot
/// of `slot_sectors` sectors, the last of which holds the manifest itself.
/// `floor` is the running system's version. Only a manifest whose signature
/// verifies under one of `keys` for `target` is returned. An owner's manifest
/// never does here (`check_owner`), whatever `keys` holds.
pub fn check(
    bytes: &[u8],
    target: u32,
    keys: &[(u32, [u8; 65])],
    floor: u32,
    slot_sectors: u32,
    sha256: fn(&[u8]) -> [u8; 32],
    p256: fn(&[u8; 65], &[u8; 32], &[u8; 64]) -> bool,
) -> Result<Manifest, Refusal> {
    let m = check_keys(bytes, target, keys, floor, slot_sectors, sha256, p256)?;
    if m.key_id == OWNER_KEY_ID {
        return Err(Refusal::Key);
    }
    Ok(m)
}

fn check_keys(
    bytes: &[u8],
    target: u32,
    keys: &[(u32, [u8; 65])],
    floor: u32,
    slot_sectors: u32,
    sha256: fn(&[u8]) -> [u8; 32],
    p256: fn(&[u8; 65], &[u8; 32], &[u8; 64]) -> bool,
) -> Result<Manifest, Refusal> {
    if bytes.len() < MANIFEST || word(bytes, 0) != VOT1 || word(bytes, 24) != 0 || word(bytes, 28) != 0 {
        return Err(Refusal::Format);
    }
    let layout = word(bytes, 16);
    if !matches!(layout, LAYOUT_QEMU | LAYOUT_ANDROID | LAYOUT_ANDROID_V4) {
        return Err(Refusal::Format);
    }
    if word(bytes, 12) != target {
        return Err(Refusal::Target);
    }
    if (target == TARGET_FOGONA) != (layout == LAYOUT_ANDROID_V4) {
        return Err(Refusal::Format);
    }
    let key_id = word(bytes, 4);
    let Some((_, key)) = keys.iter().find(|k| k.0 == key_id) else {
        return Err(Refusal::Key);
    };
    let mut signature = [0u8; 64];
    signature.copy_from_slice(&bytes[SIGNED..MANIFEST]);
    if !p256(key, &sha256(&bytes[..SIGNED]), &signature) {
        return Err(Refusal::Signature);
    }
    // Only signed fields from here on.
    let version = word(bytes, 8);
    if version == 0 || version < floor {
        return Err(Refusal::Version);
    }
    let image_len = word(bytes, 20);
    let mut digest = [0u8; 32];
    digest.copy_from_slice(&bytes[32..64]);
    let m = Manifest { key_id, version, layout, image_len, digest };
    if image_len == 0 || slot_sectors < 2 || m.sectors() > slot_sectors - 1 {
        return Err(Refusal::Size);
    }
    Ok(m)
}

/// The last step: the digest Storage computed over the slot as it reads back.
pub fn matches(m: &Manifest, read_back: &[u8; 32]) -> Result<(), Refusal> {
    // Not secret: a plain comparison is enough.
    if &m.digest == read_back {
        Ok(())
    } else {
        Err(Refusal::Digest)
    }
}
