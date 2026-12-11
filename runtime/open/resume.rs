//! Hypervisor VM snapshot resume / unpause control block (`RSM1`).
//!
//! On QEMU AArch64 (`qemu_board`), the macOS host writes a 64-byte `VioletResumeInfo`
//! block at PA `0x4910_0F00` (VA `0x0950_0F00`, unused tail of the `0x4910_0000`
//! shared-RAM install window page) before sending `QMP cont` on every snapshot
//! restore or unpause.
//!
//! Layout (64 bytes, little-endian):
//!   0..4   magic        = 0x314D5352 ("RSM1")
//!   4..8   generation   = monotonic u32 != 0 (host sets max(existing, ack) + 1)
//!   8..16  wall_unix_ns = host CLOCK_REALTIME in nanoseconds since Unix epoch
//!  16..48  entropy      = 256 bits fresh host randomness (SecRandomCopyBytes)
//!  48..52  crc32        = IEEE CRC-32 (0xEDB88320) over bytes 0..48
//!  52..56  ack_gen      = written by guest after applying
//!  56..64  _pad         = reserved (0)

pub const RSM1_MAGIC: u32 = 0x314D_5352; // "RSM1" LE
pub const RSM1_VA: usize = 0x0950_0F00;
pub const RSM1_ACK_OFFSET: usize = 52;
pub const RSM1_SIZE: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ResumePayload {
    pub generation: u32,
    pub wall_unix_ns: u64,
    pub entropy: [u8; 32],
}

/// Standard IEEE 802.3 CRC-32 (reflected polynomial 0xEDB88320), matching
/// `BundledEmulatorCommand.crc32` on the macOS host.
pub fn crc32(bytes: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in bytes {
        crc ^= u32::from(b);
        for _ in 0..8 {
            crc = if (crc & 1) != 0 { (crc >> 1) ^ 0xEDB8_8320 } else { crc >> 1 };
        }
    }
    !crc
}

/// Parse and validate a 64-byte `RSM1` control block.
/// Returns `Some(ResumePayload)` iff magic matches, `generation` is non-zero and
/// differs from `last_gen`, and CRC-32 over bytes `0..48` verifies.
pub fn parse_block(raw: &[u8; RSM1_SIZE], last_gen: u32) -> Option<ResumePayload> {
    let magic = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
    if magic != RSM1_MAGIC {
        return None;
    }
    let generation = u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]);
    if generation == 0 || generation == last_gen {
        return None;
    }
    let expected_crc = u32::from_le_bytes([raw[48], raw[49], raw[50], raw[51]]);
    if crc32(&raw[..48]) != expected_crc {
        return None;
    }
    let wall_unix_ns = u64::from_le_bytes([
        raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
    ]);
    let mut entropy = [0u8; 32];
    entropy.copy_from_slice(&raw[16..48]);
    Some(ResumePayload { generation, wall_unix_ns, entropy })
}

/// Encode a 64-byte `RSM1` block (useful for host tests).
#[allow(dead_code)]
pub fn encode_block(generation: u32, wall_unix_ns: u64, entropy: &[u8; 32], ack_gen: u32) -> [u8; RSM1_SIZE] {
    let mut raw = [0u8; RSM1_SIZE];
    raw[0..4].copy_from_slice(&RSM1_MAGIC.to_le_bytes());
    raw[4..8].copy_from_slice(&generation.to_le_bytes());
    raw[8..16].copy_from_slice(&wall_unix_ns.to_le_bytes());
    raw[16..48].copy_from_slice(entropy);
    let c = crc32(&raw[..48]);
    raw[48..52].copy_from_slice(&c.to_le_bytes());
    raw[52..56].copy_from_slice(&ack_gen.to_le_bytes());
    raw
}
