//! Host unit tests for `runtime/open/resume.rs` (`RSM1` VM snapshot resume block),
//! verifying CRC32 validation, corrupt block rejection, DRBG reseeding divergence,
//! and `sntp::Wall::set_wall_ns` wall-clock jump without perturbing CLOCK_MONOTONIC.
#![allow(dead_code)]
extern crate alloc;

#[path = "../resume.rs"]
mod resume;
#[path = "../entropy.rs"]
mod entropy;
#[path = "../sntp.rs"]
mod sntp;

#[test]
fn parse_valid_block_and_reject_corrupt_or_duplicate() {
    let ent = [0xA5u8; 32];
    let wall_ns: u64 = 1_800_000_000_123_456_789;
    let raw = resume::encode_block(1, wall_ns, &ent, 0);

    let parsed = resume::parse_block(&raw, 0).expect("valid RSM1 block should parse");
    assert_eq!(parsed.generation, 1);
    assert_eq!(parsed.wall_unix_ns, wall_ns);
    assert_eq!(parsed.entropy, ent);

    // Same generation as last_gen is ignored (idempotent).
    assert!(resume::parse_block(&raw, 1).is_none());

    // Generation 0 is rejected.
    let gen0 = resume::encode_block(0, wall_ns, &ent, 0);
    assert!(resume::parse_block(&gen0, 99).is_none());

    // Wrong magic is rejected.
    let mut bad_magic = raw;
    bad_magic[0] ^= 0xFF;
    assert!(resume::parse_block(&bad_magic, 0).is_none());

    // Bit flip in entropy fails CRC32.
    let mut bad_crc = raw;
    bad_crc[20] ^= 0x01;
    assert!(resume::parse_block(&bad_crc, 0).is_none());

    // Bit flip in wall_unix_ns fails CRC32.
    let mut bad_wall = raw;
    bad_wall[10] ^= 0x80;
    assert!(resume::parse_block(&bad_wall, 0).is_none());
}

fn test_sha256(data: &[u8]) -> [u8; 32] {
    // Minimal deterministic 256-bit mixing function for host DRBG unit test.
    let mut state = [0x6a09_e667_u32, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a,
                     0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19];
    for (i, &b) in data.iter().enumerate() {
        let idx = i & 7;
        state[idx] = state[idx].rotate_left(7) ^ u32::from(b).wrapping_mul(0x9e37_79b9);
        let next = (idx + 1) & 7;
        state[next] = state[next].wrapping_add(state[idx].rotate_right(11) ^ (i as u32));
    }
    for r in 0..16u32 {
        for j in 0..8 {
            state[j] = state[j].wrapping_add(state[(j + 3) & 7].rotate_left((r + j as u32) & 31))
                ^ 0x85eb_ca6b_u32.wrapping_mul(r + 1);
        }
    }
    let mut out = [0u8; 32];
    for (j, w) in state.iter().enumerate() {
        out[j * 4..(j + 1) * 4].copy_from_slice(&w.to_le_bytes());
    }
    out
}

#[test]
fn drbg_reseeds_and_diverges_on_two_restores() {
    // Two identical DRBGs representing two restores from the exact same VM snapshot.
    let mut drbg_a = entropy::Drbg::new(test_sha256);
    let mut drbg_b = entropy::Drbg::new(test_sha256);
    drbg_a.seed(&[0x11u8; 32]);
    drbg_b.seed(&[0x11u8; 32]);

    let ent_a = [0x22u8; 32];
    let ent_b = [0x33u8; 32];
    let raw_a = resume::encode_block(2, 1_800_000_001_000_000_000, &ent_a, 1);
    let raw_b = resume::encode_block(2, 1_800_000_002_000_000_000, &ent_b, 1);

    let pa = resume::parse_block(&raw_a, 1).unwrap();
    let pb = resume::parse_block(&raw_b, 1).unwrap();
    drbg_a.reseed(&pa.entropy);
    drbg_b.reseed(&pb.entropy);

    let mut out_a = [0u8; 32];
    let mut out_b = [0u8; 32];
    assert!(drbg_a.fill(&mut out_a));
    assert!(drbg_b.fill(&mut out_b));
    assert_ne!(out_a, out_b, "identical snapshots given distinct RSM1 entropy must diverge on first fill()");
}

#[test]
fn wall_clock_updates_immediately_without_perturbing_monotonic() {
    let mut wall = sntp::Wall::new(1_700_000_000);
    let mono_ns: u64 = 5_000_000_000; // 5 s monotonic
    let host_wall_ns: u64 = 1_850_000_000_500_000_000;

    wall.set_wall_ns(mono_ns, host_wall_ns);
    assert!(wall.synced);
    assert_eq!(wall.synced_at_ns, mono_ns);
    assert_eq!(wall.now_ns(mono_ns), host_wall_ns);
    assert_eq!(wall.now_ns(mono_ns + 1_000_000), host_wall_ns + 1_000_000);
}
