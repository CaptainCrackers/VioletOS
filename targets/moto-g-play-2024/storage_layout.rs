//! Resolve a single writable logical partition from the live 4 KiB GPT and
//! Android's super metadata. All offsets returned here use 512-byte sectors.
use crate::journal::{crc32, crc_update, Sector};
#[path = "../../services/storage/sha256.rs"]
mod sha256;

pub const APP_FIRST: usize = 2048; // first MiB for checkpoints and private files
pub const DATA_FIRST: usize = APP_FIRST + 128 * 2048; // installed apps get 128 MiB
pub const SECTORS: u64 = 500 * 1024 * 1024 / 512;
const USERDATA_NAME: &[u8] = b"u\0s\0e\0r\0d\0a\0t\0a\0";
const FORMAT: &[u8] = b"UFS PARTITION MAP";
const IO: &[u8] = b"UFS READ";

type Result<T> = core::result::Result<T, &'static [u8]>;

fn word(b: &[u8], p: usize) -> u32 {
    u32::from_le_bytes(b[p..p + 4].try_into().unwrap())
}
fn wide(b: &[u8], p: usize) -> u64 {
    u64::from_le_bytes(b[p..p + 8].try_into().unwrap())
}
fn hash(b: &[u8]) -> [u8; 32] {
    let mut h = sha256::Sha256::new();
    h.update(b);
    h.finish()
}
fn named(field: &[u8], name: &[u8]) -> bool {
    field.starts_with(name) && field[name.len()..].iter().all(|v| *v == 0)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Span {
    first: u64,
    end: u64,
}

fn span(first: u64, length: u64, limit: u64) -> Result<Span> {
    let end = first.checked_add(length).ok_or(FORMAT)?;
    if length == 0 || end > limit {
        return Err(FORMAT);
    }
    Ok(Span { first, end })
}
fn overlaps(a: Span, b: Span) -> bool {
    a.first < b.end && b.first < a.end
}

fn partitions(read: &mut impl FnMut(u64) -> Result<Sector>, capacity: u32, extra_name: &[u8]) -> Result<(Span, Option<Span>)> {
    let mut h = read(8)?; // native LBA 1
    let size = word(&h, 12) as usize;
    if &h[..8] != b"EFI PART"
        || word(&h, 8) != 0x10000
        || !(92..=512).contains(&size)
        || wide(&h, 24) != 1
        || wide(&h, 32) != u64::from(capacity) - 1
        || wide(&h, 72) != 2
        || word(&h, 84) != 128
    {
        return Err(FORMAT);
    }
    let expected = word(&h, 16);
    h[16..20].fill(0);
    if crc32(&h[..size]) != expected {
        return Err(FORMAT);
    }
    let n = word(&h, 80);
    if n == 0 || n > 128 {
        return Err(FORMAT);
    }
    let usable_first = wide(&h, 40);
    let usable_last = wide(&h, 48);
    if usable_first < 2 + u64::from(n).div_ceil(32) || usable_last >= u64::from(capacity) - 1 {
        return Err(FORMAT);
    }
    let mut parts = [Span { first: 0, end: 0 }; 128];
    let mut used = 0;
    let mut found = None;
    let mut userdata = None;
    let mut crc = !0u32;
    for sector in 0..n.div_ceil(4) {
        let entries = read(16 + u64::from(sector))?;
        let bytes = ((n - sector * 4).min(4) * 128) as usize;
        crc = crc_update(crc, &entries[..bytes]);
        for e in entries[..bytes].chunks_exact(128) {
            if e[..16] == [0; 16] {
                continue;
            }
            let first = wide(e, 32);
            let last = wide(e, 40);
            if first < usable_first || last > usable_last || first > last {
                return Err(FORMAT);
            }
            let s = Span {
                first: first * 8,
                end: (last + 1) * 8,
            };
            if parts[..used].iter().any(|p| overlaps(*p, s)) {
                return Err(FORMAT);
            }
            parts[used] = s;
            used += 1;
            if named(&e[56..128], extra_name) && userdata.replace(s).is_some() {
                return Err(FORMAT);
            }
            if named(&e[56..128], b"s\0u\0p\0e\0r\0") && found.replace(s).is_some() {
                return Err(FORMAT);
            }
        }
    }
    if !crc != word(&h, 88) {
        return Err(FORMAT);
    }
    Ok((found.ok_or(FORMAT)?, userdata))
}

fn table<'a>(header: &[u8], body: &'a [u8], desc: usize, width: usize) -> Result<&'a [u8]> {
    let start = word(header, desc) as usize;
    let count = word(header, desc + 4) as usize;
    if word(header, desc + 8) as usize != width || count > body.len() / width {
        return Err(FORMAT);
    }
    body.get(start..start.checked_add(count * width).ok_or(FORMAT)?)
        .ok_or(FORMAT)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Allocation {
    spans: [Span; 32],
    count: usize,
    base: u64,
    userdata: Option<Span>,
    // Virtual sector where /data starts; the app store ends here.
    data_offset: usize,
}

impl Allocation {
    pub fn data_offset(&self) -> usize {
        self.data_offset
    }
    pub fn userdata(&self) -> Option<(u32, u32)> {
        let area = self.userdata?;
        let first = area.first + (self.data_offset - SECTORS as usize) as u64;
        Some((first as u32, (area.end - first) as u32))
    }
    pub fn address(&self, mut sector: usize) -> Option<u64> {
        if sector >= SECTORS as usize {
            let area = self.userdata?;
            let offset = (sector - SECTORS as usize) as u64;
            return (offset < area.end - area.first).then(|| area.first + offset);
        }
        for s in &self.spans[..self.count] {
            let length = (s.end - s.first) as usize;
            if sector < length {
                return Some(self.base + s.first + sector as u64);
            }
            sector -= length;
        }
        None
    }
    fn intersects(&self, s: Span) -> bool {
        self.spans[..self.count]
            .iter()
            .any(|other| overlaps(*other, s))
    }
}

fn metadata(
    block: &mut [u8; 4096],
    super_size: u64,
    expected: Option<&Allocation>,
) -> Result<Option<Allocation>> {
    if word(block, 0) != 0x414c5030 || block[4..8] != [10, 0, 2, 0] {
        return Err(FORMAT);
    }
    let hs = word(block, 8) as usize;
    if hs != 256 {
        return Err(FORMAT);
    }
    let (h, rest) = block.split_at_mut(hs);
    let saved: [u8; 32] = h[12..44].try_into().unwrap();
    h[12..44].fill(0);
    if hash(h) != saved || word(h, 128) & !1 != 0 {
        return Err(FORMAT);
    }
    let b = rest.get(..word(h, 44) as usize).ok_or(FORMAT)?;
    if hash(b) != h[48..80] {
        return Err(FORMAT);
    }
    let partitions = table(h, b, 80, 52)?;
    let extents = table(h, b, 92, 24)?;
    let devices = table(h, b, 116, 64)?;
    if devices.len() != 64
        || !named(&devices[24..60], b"super")
        || wide(devices, 16) != super_size * 512
        || word(devices, 60) != 0
    {
        return Err(FORMAT);
    }
    let first_data = wide(devices, 0);
    if first_data < 2048 {
        return Err(FORMAT);
    }
    let mut own = None;
    let mut selected = None;
    for p in partitions.chunks_exact(52) {
        let first = word(p, 40) as usize;
        let count = word(p, 44) as usize;
        let end = first
            .checked_add(count)
            .filter(|end| *end <= extents.len() / 24)
            .ok_or(FORMAT)?;
        if named(&p[..36], b"violetdata") {
            if word(p, 36) != 0 || count == 0 || count > 32 || own.is_some() {
                return Err(FORMAT);
            }
            own = Some(first..end);
            selected = Some(Allocation {
                spans: [Span { first: 0, end: 0 }; 32],
                count: 0,
                base: 0,
                userdata: None,
                data_offset: DATA_FIRST,
            });
        }
    }
    let mut total = 0;
    for (i, e) in extents.chunks_exact(24).enumerate() {
        if word(e, 8) != 0 || word(e, 20) != 0 {
            return Err(FORMAT);
        }
        let area = span(wide(e, 12), wide(e, 0), super_size)?;
        if area.first < first_data {
            return Err(FORMAT);
        }
        if own.as_ref().is_some_and(|range| range.contains(&i)) {
            let volume = selected.as_mut().ok_or(FORMAT)?;
            if (area.first | area.end) % 8 != 0 || volume.intersects(area) {
                return Err(FORMAT);
            }
            total += area.end - area.first;
            volume.spans[volume.count] = area;
            volume.count += 1;
        }
    }
    if selected.is_some()
        && (total != SECTORS || expected.is_some_and(|v| Some(v) != selected.as_ref()))
    {
        return Err(FORMAT);
    }
    if let Some(map) = selected.as_ref().or(expected) {
        for (i, e) in extents.chunks_exact(24).enumerate() {
            if !own.as_ref().is_some_and(|r| r.contains(&i))
                && map.intersects(span(wide(e, 12), wide(e, 0), super_size)?)
            {
                return Err(FORMAT);
            }
        }
    }
    if let Some(own) = own {
        for p in partitions.chunks_exact(52) {
            if named(&p[..36], b"violetdata") {
                continue;
            }
            let first = word(p, 40) as usize;
            let count = word(p, 44) as usize;
            if count != 0 && first < own.end && own.start < first + count {
                return Err(FORMAT);
            }
        }
    }
    Ok(selected)
}

fn resolve(
    mut io: impl FnMut(u64) -> core::result::Result<Sector, ()>,
    capacity: u32,
    daily: bool,
) -> Result<Allocation> {
    if capacity < 64 {
        return Err(FORMAT);
    }
    let mut read = |lba| io(lba).map_err(|_| IO);
    let (sup, userdata) = partitions(&mut read, capacity, USERDATA_NAME)?;
    let length = sup.end - sup.first;
    if length < SECTORS {
        return Err(FORMAT);
    }
    let geometry = read(sup.first + 8)?;
    if geometry != read(sup.first + 16)? {
        return Err(FORMAT);
    }
    let mut g = geometry;
    let digest: [u8; 32] = g[8..40].try_into().unwrap();
    g[8..40].fill(0);
    if word(&g, 0) != 0x616c4467
        || word(&g, 4) != 52
        || hash(&g[..52]) != digest
        || word(&g, 40) != 65536
        || word(&g, 44) != 3
        || word(&g, 48) != 4096
    {
        return Err(FORMAT);
    }
    let mut buf = [0u8; 4096];
    let mut candidate = None;
    let mut stock_headers = [[0u8; 32]; 3];
    // Select the allocation recorded for Android A, then check both metadata
    // copies of every slot for overlaps before exposing even one writable sector.
    for slot in 0..6 {
        for (i, chunk) in buf.chunks_exact_mut(512).enumerate() {
            chunk.copy_from_slice(&read(sup.first + 24 + slot * 128 + i as u64)?);
        }
        // A missing entry is used to authorize stock setup. Check every
        // metadata copy first, including unused slots. The validated header
        // digest covers the digest of the LP tables as well.
        if candidate.is_none() {
            let primary = &mut stock_headers[(slot % 3) as usize];
            if slot < 3 {
                primary.copy_from_slice(&buf[12..44]);
            } else if *primary != buf[12..44] {
                return Err(FORMAT);
            }
        }
        if slot % 3 != 0 && buf.iter().all(|b| *b == 0) {
            continue;
        }
        let result = metadata(&mut buf, length, candidate.as_ref())?;
        if slot == 0 {
            candidate = result;
        } else if (candidate.is_none() && result.is_some()) || (slot == 3 && candidate != result) {
            return Err(FORMAT);
        }
    }
    let mut map = candidate.ok_or(b"NO VIOLETDATA" as &[u8])?;
    map.base = sup.first;
    if let Some(area) = userdata.filter(|_| daily) {
        let marker = read(area.first)?;
        let data_offset = if named(&marker, CLAIM) {
            Some(APP_FIRST + APP_SECTORS)
        } else if named(&marker, CLAIM_V1) {
            Some(SECTORS as usize)
        } else {
            None
        };
        if let Some(data_offset) = data_offset {
            let first = area.first + 8; // reserve the entire 4 KiB claim block
            if area.end > u64::from(u32::MAX) || first >= area.end ||
                (area.end - first) * 512 < 50_000_000_000 {
                return Err(FORMAT);
            }
            map.data_offset = data_offset;
            map.userdata = Some(Span { first, end: area.end });
        }
    }
    Ok(map)
}

// Ten decimal GB rounded up to an integral number of native UFS blocks.
pub const APP_SECTORS: usize = (10_000_000_000u64.div_ceil(4096) * 8) as usize;
pub const CLAIM: &[u8] = b"VioletOS XT2413-2 userdata v2\n";
pub const CLAIM_V1: &[u8] = b"VioletOS XT2413-2 userdata v1\n";

/// Stock-only setup must check for a prior claim even when the logical
/// volume is missing. Never expose the contents of Android userdata over USB.
#[allow(dead_code)]
pub fn unclaimed_userdata(
    mut io: impl FnMut(u64) -> core::result::Result<Sector, ()>,
    capacity: u32,
) -> Result<bool> {
    if capacity < 64 {
        return Err(FORMAT);
    }
    let mut read = |lba| io(lba).map_err(|_| IO);
    let (_, area) = partitions(&mut read, capacity, USERDATA_NAME)?;
    let area = area.ok_or(FORMAT)?;
    if (area.end - area.first) * 512 < 50_000_004_096 {
        return Err(FORMAT);
    }
    Ok(!read(area.first)?.starts_with(b"VioletOS"))
}

/// A legacy backup contains the logical partition only.
pub fn find(io: impl FnMut(u64) -> core::result::Result<Sector, ()>, capacity: u32) -> Result<Allocation> {
    resolve(io, capacity, false)
}

pub fn find_daily(io: impl FnMut(u64) -> core::result::Result<Sector, ()>, capacity: u32) -> Result<Allocation> {
    resolve(io, capacity, true)
}

/// Physical 4 KiB ranges for a clean reinstall, derived while storage is offline.
pub struct ResetLayout {
    logical: Allocation,
    pub userdata: core::ops::Range<u32>,
}

impl ResetLayout {
    /// The private store occupies the first MiB. Both app-directory copies
    /// fit in the next 4 KiB. Translate their blocks across live LP extents.
    /// VioletFS recreates a new volume after its first MiB is cleared.
    pub fn format_blocks(&self) -> impl Iterator<Item = u32> + '_ {
        let logical = (0..=APP_FIRST / 8).map(|block| {
            (self.logical.address(block * 8).expect("validated violetdata") / 8) as u32
        });
        let fs = self.userdata.start + 1 + ((APP_FIRST + APP_SECTORS - SECTORS as usize) / 8) as u32;
        logical.chain(fs..fs + 256)
    }
}

/// Whether Android's bootloader message (the 32 bytes misc starts with) asks
/// for something a reset could cut short: a recovery, a wipe, an update.
/// "bootonce-bootloader" asks for nothing more than the bootloader, where the
/// reset began. Userspace Fastboot leaves it there when it restarts to the
/// bootloader, as the first setup of a phone does after the claim.
pub fn command_pending(command: &[u8]) -> bool {
    let end = command.iter().position(|b| *b == 0).unwrap_or(command.len());
    !(command[end..].iter().all(|b| *b == 0) && matches!(&command[..end], b"" | b"bootonce-bootloader"))
}

pub fn reset_layout(
    mut io: impl FnMut(u64) -> core::result::Result<Sector, ()>,
    capacity: u32,
    userdata_bytes: u64,
) -> Result<ResetLayout> {
    let logical = find(&mut io, capacity)?;
    let mut read = |sector| io(sector).map_err(|_| IO);
    let (_, data) = partitions(&mut read, capacity, USERDATA_NAME)?;
    let area = data.ok_or(FORMAT)?;
    if (area.end - area.first) * 512 != userdata_bytes || userdata_bytes < 50_000_004_096 {
        return Err(b"unexpected userdata size");
    }
    let (_, misc) = partitions(&mut read, capacity, b"m\0i\0s\0c\0")?;
    let misc = misc.ok_or(FORMAT)?;
    if misc.end - misc.first < 65 { return Err(FORMAT); }
    if command_pending(&read(misc.first)?[..32]) {
        return Err(b"pending bootloader command");
    }
    // AOSP misc_virtual_ab_message lives at byte 32768. Accept an unused
    // zero record or version 2 with a known magic and MergeStatus::NONE.
    let ab = read(misc.first + 64)?;
    if ab[..64].iter().any(|b| *b != 0)
        && !(ab[0] == 2 && word(&ab, 1) == 0x56740ab0 && ab[5] == 0) {
        return Err(b"pending or unknown Android update");
    }
    Ok(ResetLayout {
        logical,
        userdata: (area.first / 8) as u32..(area.end / 8) as u32,
    })
}
