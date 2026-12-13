//! The owner's recovery code: a second way to the volume key that needs
//! neither the passcode, nor the root key, nor the phone's key store.
//!
//! It is made only when the owner turns hardware protection on (keys.rs
//! `stage`), because from then on a key the secure world no longer takes
//! would lose /data for good. 24 characters, 120 bits, so the sector below
//! can lie beside the volume in the open: nobody can try that many codes,
//! and no limit on guessing is needed (or kept).
//!
//! One 512-byte sector, kept in the key block's 4 KiB (`keys::RECOVERY_SECTOR`)
//! and again elsewhere on the disk (mount.rs `SPARE_RECOVERY`):
//!     0  "VRC1"   4 version (1)   8 salt[16]   32 wrapped volume key[32]
//!    64  tag[32]: HMAC under the code's tag key of bytes 0..64
//!    96  form[32]: HMAC under a fixed label of bytes 0..96. No secret in
//!        it: it only says the sector is a whole one, before a code is typed.
use super::keys::{Secret, VolumeKey};
use super::sha::{hmac, same, wipe};
use crate::blockdev::SECTOR;

pub const CODE_LEN: usize = 24;
/// The code's characters as they are shown: no I, L, O or U.
const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const HEAD: &[u8; 8] = b"VRC1\x01\0\0\0";

/// A code as shown and typed, in capitals.
pub type Code = Secret<CODE_LEN>;

/// What was typed, as a code: small letters, and the letters left out of
/// the alphabet read as the digits they look like. None: not 24 such.
pub fn parse(typed: &[u8]) -> Option<Code> {
    let mut out = [0u8; CODE_LEN];
    let mut n = 0;
    for &b in typed.iter().filter(|b| !b" -".contains(b)) {
        let c = match b.to_ascii_uppercase() {
            b'O' => b'0',
            b'I' | b'L' => b'1',
            c => c,
        };
        if n == CODE_LEN || !ALPHABET.contains(&c) {
            wipe(&mut out);
            return None;
        }
        out[n] = c;
        n += 1;
    }
    if n != CODE_LEN {
        wipe(&mut out);
        return None;
    }
    Some(Secret::take(&mut out))
}

/// A new code and its salt. Storage has no random bytes of its own: these
/// come from the volume key and a MAC the key store made under a key it
/// has just drawn, which nothing outside knows.
pub fn draw(volume_key: &VolumeKey, fresh: &[u8; 32]) -> (Code, [u8; 16]) {
    let mut bits = hmac(volume_key.expose(), &[b"violet recovery code v1", fresh]);
    let mut code = [0u8; CODE_LEN];
    for (c, b) in code.iter_mut().zip(&bits) {
        *c = ALPHABET[(*b & 31) as usize];
    }
    wipe(&mut bits);
    let mut s = hmac(volume_key.expose(), &[b"violet recovery salt v1", fresh]);
    let salt = s[..16].try_into().unwrap();
    wipe(&mut s);
    (Secret::take(&mut code), salt)
}

fn form(s: &[u8; SECTOR]) -> [u8; 32] {
    hmac(b"violet recovery form v1", &[&s[..96]])
}
fn keys(code: &Code, salt: &[u8]) -> (Secret<32>, Secret<32>) {
    let k = |label: &[u8]| Secret::take(&mut hmac(code.expose(), &[label, salt]));
    (k(b"violet recovery enc v1"), k(b"violet recovery mac v1"))
}

/// The volume key under `code`.
pub fn seal(volume_key: &VolumeKey, code: &Code, salt: &[u8; 16]) -> [u8; SECTOR] {
    let mut s = [0u8; SECTOR];
    s[..8].copy_from_slice(HEAD);
    s[8..24].copy_from_slice(salt);
    let (enc, mac) = keys(code, salt);
    for (k, b) in s[32..64].iter_mut().enumerate() {
        *b = volume_key.expose()[k] ^ enc.expose()[k];
    }
    let tag = hmac(mac.expose(), &[&s[..64]]);
    s[64..96].copy_from_slice(&tag);
    let f = form(&s);
    s[96..128].copy_from_slice(&f);
    s
}
/// Whether the sector holds a whole recovery copy (whoever's).
pub fn present(s: &[u8; SECTOR]) -> bool {
    &s[..8] == HEAD && same(&form(s), &s[96..128])
}
/// The volume key, if `code` is the one it was sealed under.
pub fn open(s: &[u8; SECTOR], code: &Code) -> Option<VolumeKey> {
    if !present(s) {
        return None;
    }
    let (enc, mac) = keys(code, &s[8..24]);
    if !same(&hmac(mac.expose(), &[&s[..64]]), &s[64..96]) {
        return None;
    }
    let mut key = [0u8; 32];
    for (k, b) in key.iter_mut().enumerate() {
        *b = s[32 + k] ^ enc.expose()[k];
    }
    Some(Secret::take(&mut key))
}
