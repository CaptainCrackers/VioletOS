//! Host tests for Open Runtime's `/dev/violet/audio` ABI, PCM stream mixer
//! (`runtime/open/pcmmix.rs`), partial-frame reassembly, ring wraparound, and
//! vectored `writev` backpressure behavior (`runtime/open/iov.rs`).
#![allow(dead_code)]
extern crate alloc;

#[path = "../abi.rs"]
mod abi;
#[path = "../iov.rs"]
mod iov;
#[path = "../pcmmix.rs"]
mod pcmmix;

mod syscall {
    pub const EAGAIN: i32 = -11;
    pub const EFAULT: i32 = -14;
    pub const EINVAL: i32 = -22;
}

use core::mem::size_of;

#[test]
fn audio_abi_constants_and_structs_match_apps() {
    assert_eq!(abi::DEV_AUDIO, "/dev/violet/audio");
    assert_eq!(abi::AUDIO_IOC_CONFIG, 0x5610);
    assert_eq!(abi::AUDIO_FMT_S16LE, 1);
    assert_eq!(abi::AUDIO_FMT_F32LE, 2);
    assert_eq!(size_of::<abi::AudioConfig>(), 16);
    assert_eq!(size_of::<abi::AudioRingHeader>(), 24);
    assert_eq!(0o4000, 0x800);
}

#[test]
fn pcmmix_partial_frames_and_16k_ring_wraparound() {
    const PCM_FRAMES: usize = 16_384;
    let mut ring = vec![[0i16; 2]; PCM_FRAMES];
    let mut written = 16_380u32;
    let mut played = 16_380u32;
    let mut at = Some(16_380u32);
    let mut pending = Vec::new();

    // Write 10 stereo frames split unevenly (3 + 7 + 11 + 19 = 40 bytes) across the wrap boundary.
    let mut raw = Vec::new();
    for k in 0..10i16 {
        raw.extend_from_slice(&(100 + k).to_le_bytes());
        raw.extend_from_slice(&(-(100 + k)).to_le_bytes());
    }
    let mut pos = 0usize;
    for chunk_len in [3usize, 7, 11, 19] {
        let taken = pcmmix::write(
            &mut ring,
            &mut written,
            played,
            &mut at,
            2,
            &mut pending,
            &raw[pos..pos + chunk_len],
        );
        assert_eq!(taken, chunk_len);
        pos += chunk_len;
    }
    assert!(pending.is_empty());
    assert_eq!(written, 16_390);
    assert_eq!(at, Some(16_390));

    // Verify wrapped indices [16380..16384, 0..6].
    for k in 0..10usize {
        let idx = (16_380 + k) % PCM_FRAMES;
        let expected = [100 + k as i16, -(100 + k as i16)];
        assert_eq!(ring[idx], expected, "frame {k} mismatch at slot {idx}");
    }

    // Fill the remainder to test EAGAIN (0 taken) when full, then drain & resume.
    played = 16_380;
    let filler = vec![0x11u8; (PCM_FRAMES - 10) * 4];
    assert_eq!(
        pcmmix::write(&mut ring, &mut written, played, &mut at, 2, &mut pending, &filler),
        filler.len()
    );
    assert_eq!(
        pcmmix::write(&mut ring, &mut written, played, &mut at, 2, &mut pending, &[1, 2, 3, 4]),
        0
    );

    played += 512;
    assert_eq!(pcmmix::room(at, written, played, PCM_FRAMES as u32), 512);
    assert_eq!(
        pcmmix::write(&mut ring, &mut written, played, &mut at, 2, &mut pending, &[5, 0, 6, 0]),
        4
    );
}

#[test]
fn writev_audio_waits_when_full_and_returns_short_count_when_limited() {
    struct AudioIov<'a> {
        ring: &'a mut [[i16; 2]],
        written: u32,
        played: u32,
        at: Option<u32>,
        pending: Vec<u8>,
        bufs: Vec<Vec<u8>>,
    }

    impl iov::Vectored for AudioIov<'_> {
        fn entry(&mut self, k: u32) -> Option<(u64, u32)> {
            self.bufs.get(k as usize).map(|b| (k as u64 + 1, b.len() as u32))
        }
        fn io(&mut self, base: u64, len: u32) -> i32 {
            let idx = (base - 1) as usize;
            let data = &self.bufs[idx][..len as usize];
            let taken = pcmmix::write(
                self.ring,
                &mut self.written,
                self.played,
                &mut self.at,
                2,
                &mut self.pending,
                data,
            );
            if taken == 0 {
                syscall::EAGAIN
            } else {
                taken as i32
            }
        }
    }

    // Ring of 32 frames: completely full -> writev yields Outcome::Wait (blocks in Wait::Audio unless O_NONBLOCK).
    let mut ring = vec![[0i16; 2]; 32];
    let mut dev = AudioIov {
        ring: &mut ring,
        written: 32,
        played: 0,
        at: Some(32),
        pending: Vec::new(),
        bufs: vec![vec![0u8; 64], vec![0u8; 64]],
    };
    assert!(matches!(
        iov::run(&mut dev, 2, 64 << 10),
        iov::Outcome::Wait { base: 1, len: 64 }
    ));

    // Advance played by 10 frames (40 bytes room across 64-byte iovec) -> short count 40.
    dev.played = 10;
    assert!(matches!(iov::run(&mut dev, 2, 64 << 10), iov::Outcome::Done(40)));
    assert_eq!(dev.written, 42);
}
