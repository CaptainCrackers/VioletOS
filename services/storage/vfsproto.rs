//! The /data protocol between the Open Runtime and Storage's filesystem
//! server (vfs.rs). A request travels as an `APPSTORE` message whose `value`
//! has the `VFS` bit and whose `arg` is the request's length; the request
//! and the reply themselves are in the 64 KiB window the two share:
//!
//!   request   op, flags, offset (u64), len, mode, time, epoch,
//!             path_len, path2_len, who_len (u16 each), 0;
//!             then the path, the second path, `who` and `len` bytes of data
//!   reply     status (0 or a negative errno), epoch, value (u64), len,
//!             more; then `len` bytes from byte 32
//!
//! Paths are relative to /data ("" is /data itself, "notes/a.txt"). `who`
//! is the app a request is made for (empty: the runtime itself). `epoch`
//! counts Storage's mounts of the volume: a request with another epoch is
//! answered ESTALE and not done, because what the caller believes is stored
//! may have been rolled back; `HELLO` returns the current one.
//!
//! No heap and no IPC here: both sides and the host tests include this file.
//! Numbers are little-endian, as both sides' processors are (`encode_raw`
//! relies on it; the build is refused elsewhere).
#[cfg(not(target_endian = "little"))]
compile_error!("vfsproto.rs writes its words little-endian");

/// In `APPSTORE`'s `value`: a filesystem request (never set with the boot
/// slot bit 31; the app extent's sector numbers stay far below it).
pub const VFS: u32 = 1 << 29;
pub const WINDOW: usize = 65536;
pub const HEAD: usize = 40;
pub const REPLY: usize = 32;
/// The most data one request or reply carries.
pub const DATA_MAX: usize = 60 * 1024;
pub const PATH_MAX: usize = 1024;

pub const HELLO: u32 = 0;
/// Names in a directory from cookie `offset`: records of ino u32, mode u16,
/// name length u16, size u64, mtime u32, then the name padded to 4 bytes.
/// The reply's value is the cookie to go on from when `more` is 1.
pub const LIST: u32 = 1;
pub const READ: u32 = 2;
/// Replace a file whole: pieces in order (`FIRST` on the first, `LAST` on
/// the last) collect unseen; the last one puts the file under its name in
/// one step. After a power cut the old file or the new one is there.
pub const PUT: u32 = 3;
pub const MKDIR: u32 = 4;
/// Remove a file or an empty directory.
pub const REMOVE: u32 = 5;
/// Make everything done so far survive a power cut.
pub const COMMIT: u32 = 6;
/// mode u32, owner u32, size u64, mtime u64, ino u32, nlink u32.
pub const STAT: u32 = 7;
/// Write in place at `offset` (`CREATE`, `EXCL`, `TRUNC`).
pub const WRITE: u32 = 8;
pub const TRUNCATE: u32 = 9;
pub const RENAME: u32 = 10;
pub const CHMOD: u32 = 11;
/// blocks, free, inodes, free inodes of the volume (as `who` may use them),
/// then `who`'s (or the path's owner's) blocks, block limit, files, file limit.
pub const STATFS: u32 = 12;
/// Limit the owner of `path` to `offset` blocks and `mode` files (runtime only).
pub const QUOTA: u32 = 13;

// ---- the volume key (mount.rs) ----
//
// The volume is encrypted (crypt/), and nothing is served until Storage has
// its key. These requests carry no path; `data` starts with ENTROPY bytes
// from the runtime's random generator (Storage has none of its own: they
// make a new volume key, the passcode wrap's salt and, on the handset, the
// device root key). The answer's `value` is the volume's state (OPEN ...
// UNSURE), its data a KeyInfo (KEYINFO bytes) and, for CLOSED, why.

/// Open the volume, or (once it is open) check a passcode for the lock
/// screen. After the random bytes, the passcode secret (32 bytes) or nothing.
pub const UNLOCK: u32 = 20;
/// Set, change or remove the passcode (the volume must be open). After the
/// random bytes: flags (KEY_*), the new passcode's PBKDF2 iterations (u32),
/// its salt (16), the current secret (32) and the new one (32).
pub const SETPIN: u32 = 21;
pub const ENTROPY: usize = 96;
pub const SETPIN_LEN: usize = ENTROPY + 8 + 16 + 64;
pub const KEY_OLD: u32 = 1;
pub const KEY_NEW: u32 = 2;
pub const KEY_ALNUM: u32 = 4;
/// SETPIN: wrap under the phone's key store too. After the new secret: the
/// key store's MAC (32), the sealed key's length (u32) and the key (256).
pub const KEY_HW: u32 = 8;
/// SETPIN on a protected volume: the new passcode is to be without the key
/// store. Asked in so many words, so nothing weakens it by leaving it out.
pub const KEY_HW_OFF: u32 = 16;
pub const HW_PART: usize = 32 + 4 + 256;
pub const SETPIN_HW_LEN: usize = SETPIN_LEN + HW_PART;

// Hardware protection (crypt/keys.rs) and the recovery code: the trusted
// UI's requests only, answered as UNLOCK is. UNLOCK itself takes the key
// store's MAC (32) after the passcode secret.

/// The sealed key to ask the key store with: the volume's, or a switch's
/// not finished yet. After the KeyInfo: its length (u32) and the key (256).
pub const HW_KEY: u32 = 25;
/// Turn protection on: the current passcode's secret (counted as an
/// attempt), then as HW_PART. Nothing is written; after the KeyInfo, the
/// recovery code to show (CODE bytes).
pub const HW_STAGE: u32 = 26;
/// The code typed back: now the switch is written. WRONG: not that code.
pub const HW_KEEP: u32 = 27;
/// Open the volume with a recovery code. Once, the next SETPIN then needs
/// no current passcode.
pub const RECOVER: u32 = 28;
pub const CODE: usize = 24;
pub const fn is_key(op: u32) -> bool {
    matches!(op, UNLOCK | SETPIN | HW_KEY | HW_STAGE | HW_KEEP | RECOVER)
}

// ---- the installed apps' directory (mount.rs `apps_tag`) ----
//
// The app store's directory (runtime/open/appstore.rs) is tagged by
// Storage under the volume's integrity key, and its generation is kept in
// /data's integrity record (violetfs/seal.rs), so a directory put back from
// an older state is refused, and the app store cannot be put back apart
// from /data. The Open Runtime's requests only; nothing is served before
// /data is.

/// Tag a directory about to be written. Data: its generation (u32) and the
/// SHA-256 of its bytes and its hash table (32). Refused (EINVAL) for a
/// generation not above the record's. Reply data: the tag (32).
pub const APPS_SEAL: u32 = 22;
/// Judge a directory copy. Data: generation, digest, then its tag (32), or
/// nothing for one written without a tag (an earlier build's). Reply value:
/// one of APPS_*; data: the record's generation (u32) and 1 if it has one.
/// A tagged copy above the record's generation moves the record up to it
/// (its write was cut before this was asked, or this asks it now).
pub const APPS_CHECK: u32 = 23;
pub const APPS_DATA: usize = 36;
/// The copy is the record's (or now is).
pub const APPS_OK: u64 = 0;
/// Older than the record: put back from an older state.
pub const APPS_STALE: u64 = 1;
/// The tag does not verify, or names a generation the record cannot have.
pub const APPS_BAD: u64 = 2;
/// Untagged and newer than the record: an earlier build wrote it since.
pub const APPS_NEWER: u64 = 3;
/// Untagged, and the record has no generation yet: the first boot of this
/// build over an app store an earlier one made.
pub const APPS_FIRST: u64 = 4;

/// What the disk driver read of the card at start (emmc.rs `card_info`:
/// EXT_CSD's RPMB and boot partition fields; zeros off the handset), then
/// what the driver's multi-block runs moved (emmc.rs `rate`: read sectors,
/// read ms, written sectors, write ms, little-endian u32s; zeros off the
/// handset). The Open Runtime's, at any time. Reply data: 32 bytes.
pub const DISK_INFO: u32 = 24;

/// /data is open and served (and a passcode given was right).
pub const OPEN: u64 = 0;
/// A passcode is set and none was given: KeyInfo has its salt and count.
pub const LOCKED: u64 = 1;
pub const WRONG: u64 = 2;
/// Too many wrong passcodes: nothing is checked for KeyInfo `wait` seconds.
pub const WAIT: u64 = 3;
/// The volume cannot be opened (no root key, a key block that does not
/// verify, a disk error): nothing is served, and nothing was formatted.
pub const CLOSED: u64 = 4;
/// A passcode change failed while it was being written: either passcode
/// may be the one in effect (crypt::set_pin `Err(Io)`).
pub const UNSURE: u64 = 5;

pub const KEYINFO: usize = 32;
/// What the lock screen needs: whether a passcode is set and of which kind,
/// the count of wrong ones, its PBKDF2 salt and iterations, how long to wait.
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct KeyInfo {
    pub state: u64,
    pub pin_set: bool,
    pub alnum: bool,
    /// The volume was formatted by this request (a new, empty /data).
    pub formatted: bool,
    /// What the metadata check found when this request opened the volume
    /// (violetfs `SealEvent`): 0 nothing, 1 checked, 2 a first integrity
    /// record made, 3 made again after a build without integrity wrote /data.
    pub seal: u8,
    pub failures: u32,
    pub iterations: u32,
    pub wait: u32,
    pub salt: [u8; 16],
    /// The passcode needs the phone's key store (docs/encryption-at-rest.md).
    pub hw: bool,
    /// And a passcode given now needs its MAC with it (at start; later
    /// Storage checks it alone).
    pub hw_mac: bool,
    /// Turned on, and waiting for a restart to take effect.
    pub hw_staged: bool,
    /// There is a recovery copy: a code can open the volume.
    pub recovery: bool,
    /// A code did, and no passcode was set since.
    pub recovered: bool,
}
impl KeyInfo {
    pub fn encode(&self, out: &mut [u8]) {
        let flags = self.pin_set as u32 | (self.alnum as u32) << 1 | (self.formatted as u32) << 2 | ((self.seal & 3) as u32) << 3
            | (self.hw as u32) << 5 | (self.hw_mac as u32) << 6 | (self.hw_staged as u32) << 7 | (self.recovery as u32) << 8 | (self.recovered as u32) << 9;
        put32(out, 0, flags);
        put32(out, 4, self.failures);
        put32(out, 8, self.iterations);
        put32(out, 12, self.wait);
        out[16..32].copy_from_slice(&self.salt);
    }
    pub fn decode(state: u64, b: &[u8]) -> KeyInfo {
        if b.len() < KEYINFO {
            return KeyInfo { state: CLOSED, ..KeyInfo::default() };
        }
        let flags = le32(b, 0);
        KeyInfo {
            state,
            pin_set: flags & 1 != 0,
            alnum: flags & 2 != 0,
            formatted: flags & 4 != 0,
            seal: (flags >> 3 & 3) as u8,
            failures: le32(b, 4),
            iterations: le32(b, 8),
            wait: le32(b, 12),
            salt: b[16..32].try_into().unwrap(),
            hw: flags & 1 << 5 != 0,
            hw_mac: flags & 1 << 6 != 0,
            hw_staged: flags & 1 << 7 != 0,
            recovery: flags & 1 << 8 != 0,
            recovered: flags & 1 << 9 != 0,
        }
    }
}

pub const FIRST: u32 = 1;
pub const LAST: u32 = 2;
pub const CREATE: u32 = 4;
pub const EXCL: u32 = 8;
pub const TRUNC: u32 = 16;
/// With `who`: the runtime's policy shares the path's top name with it.
pub const SHARED: u32 = 32;
/// `PUT` and `MKDIR`: make the folders above the path if they are missing,
/// and take the place of what is there under the name: a folder that
/// exists is fine, a file gives way to a folder and an empty folder to a
/// file (ENOTEMPTY if it is not empty).
pub const FORCE: u32 = 64;

pub const ENOENT: i32 = -2;
pub const EIO: i32 = -5;
pub const EACCES: i32 = -13;
pub const EEXIST: i32 = -17;
pub const EXDEV: i32 = -18;
pub const ENODEV: i32 = -19;
pub const ENOTDIR: i32 = -20;
pub const EISDIR: i32 = -21;
pub const EINVAL: i32 = -22;
pub const EFBIG: i32 = -27;
pub const ENOSPC: i32 = -28;
pub const ENAMETOOLONG: i32 = -36;
pub const ENOTEMPTY: i32 = -39;
pub const ESTALE: i32 = -116;
pub const EDQUOT: i32 = -122;

#[derive(Clone, Copy, Default, Debug)]
pub struct Req {
    pub op: u32,
    pub flags: u32,
    pub offset: u64,
    pub len: u32,
    pub mode: u32,
    pub time: u32,
    pub epoch: u32,
}

fn le16(b: &[u8], at: usize) -> usize {
    u16::from_le_bytes([b[at], b[at + 1]]) as usize
}
pub fn le32(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}
pub fn le64(b: &[u8], at: usize) -> u64 {
    le32(b, at) as u64 | (le32(b, at + 4) as u64) << 32
}
pub fn put32(b: &mut [u8], at: usize, v: u32) {
    b[at..at + 4].copy_from_slice(&v.to_le_bytes());
}
pub fn put64(b: &mut [u8], at: usize, v: u64) {
    b[at..at + 8].copy_from_slice(&v.to_le_bytes());
}

/// Write a request into the window. Returns its length (the message's
/// `arg`), or None if it does not fit.
pub fn encode(win: &mut [u8], r: &Req, path: &[u8], path2: &[u8], who: &[u8], data: &[u8]) -> Option<usize> {
    let total = HEAD + path.len() + path2.len() + who.len() + data.len();
    if path.len() > PATH_MAX || path2.len() > PATH_MAX || who.len() > 255 || data.len() > DATA_MAX || total > win.len() {
        return None;
    }
    put32(win, 0, r.op);
    put32(win, 4, r.flags);
    put64(win, 8, r.offset);
    put32(win, 16, data.len() as u32);
    put32(win, 20, r.mode);
    put32(win, 24, r.time);
    put32(win, 28, r.epoch);
    for (k, n) in [path.len(), path2.len(), who.len(), 0].into_iter().enumerate() {
        win[32 + 2 * k..34 + 2 * k].copy_from_slice(&(n as u16).to_le_bytes());
    }
    let mut at = HEAD;
    for part in [path, path2, who, data] {
        win[at..at + part.len()].copy_from_slice(part);
        at += part.len();
    }
    Some(total)
}

/// The client's way to write a request with one path and no `who`, and to
/// read the answer's head, without the checks of slices: the Open Runtime
/// has little room for code. Same bytes as `encode` and `answer` (the host
/// tests compare them). Returns the request's length, 0 if it does not fit.
///
/// # Safety
/// `win` must be valid for `WINDOW` bytes.
pub unsafe fn encode_raw(win: *mut u8, r: &Req, path: &[u8], data: &[u8]) -> usize {
    if path.len() > PATH_MAX || data.len() > DATA_MAX {
        return 0;
    }
    let head = [r.op, r.flags, r.offset as u32, (r.offset >> 32) as u32, data.len() as u32, r.mode, r.time, r.epoch, path.len() as u32, 0];
    core::ptr::copy_nonoverlapping(head.as_ptr() as *const u8, win, HEAD);
    core::ptr::copy_nonoverlapping(path.as_ptr(), win.add(HEAD), path.len());
    core::ptr::copy_nonoverlapping(data.as_ptr(), win.add(HEAD + path.len()), data.len());
    HEAD + path.len() + data.len()
}
/// # Safety
/// `win` must be valid for `WINDOW` bytes.
pub unsafe fn answer_raw(win: *const u8) -> Answer {
    let mut head = [0u32; 6];
    core::ptr::copy_nonoverlapping(win, head.as_mut_ptr() as *mut u8, 24);
    Answer { status: head[0] as i32, epoch: head[1], value: head[2] as u64 | (head[3] as u64) << 32, len: (head[4] as usize).min(WINDOW - REPLY), more: head[5] != 0 }
}

/// The request in the first `len` bytes of the window, with where its
/// path, second path, `who` and data lie. None: not a request.
pub fn decode(win: &[u8], len: usize) -> Option<(Req, [(usize, usize); 4])> {
    if len < HEAD || len > win.len() {
        return None;
    }
    let r = Req { op: le32(win, 0), flags: le32(win, 4), offset: le64(win, 8), len: le32(win, 16), mode: le32(win, 20), time: le32(win, 24), epoch: le32(win, 28) };
    let sizes = [le16(win, 32), le16(win, 34), le16(win, 36), r.len as usize];
    if sizes[0] > PATH_MAX || sizes[1] > PATH_MAX || sizes[2] > 255 || sizes[3] > DATA_MAX {
        return None;
    }
    let mut parts = [(0, 0); 4];
    let mut at = HEAD;
    for (k, n) in sizes.into_iter().enumerate() {
        parts[k] = (at, at + n);
        at += n;
    }
    (at == len).then_some((r, parts))
}

/// Write a reply's head; its data (if any) is already at `REPLY`.
pub fn reply(win: &mut [u8], status: i32, epoch: u32, value: u64, len: usize, more: bool) {
    put32(win, 0, status as u32);
    put32(win, 4, epoch);
    put64(win, 8, value);
    put32(win, 16, len as u32);
    put32(win, 20, more as u32);
    win[24..REPLY].fill(0);
}

#[derive(Clone, Copy, Debug)]
pub struct Answer {
    pub status: i32,
    pub epoch: u32,
    pub value: u64,
    pub len: usize,
    pub more: bool,
}
pub fn answer(win: &[u8]) -> Answer {
    let len = (le32(win, 16) as usize).min(win.len() - REPLY);
    Answer { status: le32(win, 0) as i32, epoch: le32(win, 4), value: le64(win, 8), len, more: le32(win, 20) != 0 }
}

/// One record of a `LIST` reply.
#[derive(Clone, Copy, Debug)]
pub struct Entry<'a> {
    pub ino: u32,
    pub mode: u32,
    pub size: u64,
    pub mtime: u32,
    pub name: &'a [u8],
}
pub const ENTRY: usize = 20;
/// The record at `at` in a `LIST` reply's data and where the next one starts.
pub fn entry(data: &[u8], at: usize) -> Option<(Entry<'_>, usize)> {
    let head: &[u8; ENTRY] = data.get(at..at + ENTRY)?.try_into().ok()?;
    let word = |k: usize| u32::from_le_bytes([head[k], head[k + 1], head[k + 2], head[k + 3]]);
    let end = at + ENTRY + (word(4) >> 16) as usize;
    let e = Entry { ino: word(0), mode: word(4) & 0xffff, size: word(8) as u64 | (word(12) as u64) << 32, mtime: word(16), name: data.get(at + ENTRY..end)? };
    Some((e, (end + 3) & !3))
}
