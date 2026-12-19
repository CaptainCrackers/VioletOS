//! OS-backed, app-bound credential wrapping. A legacy runtime, denied caller,
//! locked screen or unavailable encrypted volume returns an error.
use std::{fs::OpenOptions, io, os::fd::AsRawFd};

pub const KEY_BYTES: usize = 32;
pub const SEALED_BYTES: usize = 165;
const SLOT_MAX: usize = 32;
const KEY_START: usize = 33;
const SEALED_START: usize = 65;
const FRAME_BYTES: usize = SEALED_START + SEALED_BYTES;
const WRAP: libc::c_ulong = 0x56b0;
const UNWRAP: libc::c_ulong = 0x56b1;

fn buffer(slot: &str) -> io::Result<[u8; FRAME_BYTES]> {
    if slot.is_empty() || slot.len() > SLOT_MAX
        || !slot.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    { return Err(io::Error::new(io::ErrorKind::InvalidInput,"credential vault slot")); }
    let mut frame = [0; FRAME_BYTES];
    frame[0] = slot.len() as u8;
    frame[1..1+slot.len()].copy_from_slice(slot.as_bytes());
    Ok(frame)
}
fn wipe(frame: &mut [u8]) {
    for byte in frame { unsafe { core::ptr::write_volatile(byte,0) } }
}
fn ioctl(command: libc::c_ulong, frame: &mut [u8; FRAME_BYTES]) -> io::Result<()> {
    let fd = OpenOptions::new().read(true).write(true).open("/dev/violet/sys")?;
    let result=unsafe { libc::ioctl(fd.as_raw_fd(), command as _, frame.as_mut_ptr()) };
    if result == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

/// Seal a randomly generated DEK to this exact app and slot. Save only the
/// returned wrapper. An unavailable OS vault must be treated as a failure.
pub fn wrap(slot: &str, key: &[u8; KEY_BYTES]) -> io::Result<[u8; SEALED_BYTES]> {
    let mut frame=buffer(slot)?;
    frame[KEY_START..SEALED_START].copy_from_slice(key);
    let result=ioctl(WRAP,&mut frame).and_then(|_| {
        let valid = frame[..SEALED_START].iter().all(|b| *b == 0)
            && frame[SEALED_START..].starts_with(b"vss1.")
            && frame[SEALED_START+5..].iter().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase());
        if valid { Ok(frame[SEALED_START..].try_into().unwrap()) }
        else { Err(io::Error::new(io::ErrorKind::InvalidData,"invalid credential vault response")) }
    });
    wipe(&mut frame);
    result
}

/// Open a previously wrapped DEK. The caller must zero its returned key when
/// the store closes or the trusted screen locks.
pub fn unwrap(slot: &str, sealed: &[u8; SEALED_BYTES]) -> io::Result<[u8; KEY_BYTES]> {
    let mut frame=buffer(slot)?;
    frame[SEALED_START..].copy_from_slice(sealed);
    let result=ioctl(UNWRAP,&mut frame).and_then(|_| {
        let valid = frame[..KEY_START].iter().chain(frame[SEALED_START..].iter()).all(|b| *b == 0)
            && frame[KEY_START..SEALED_START].iter().any(|b| *b != 0);
        if valid { Ok(frame[KEY_START..SEALED_START].try_into().unwrap()) }
        else { Err(io::Error::new(io::ErrorKind::InvalidData,"invalid credential vault response")) }
    });
    wipe(&mut frame);
    result
}
