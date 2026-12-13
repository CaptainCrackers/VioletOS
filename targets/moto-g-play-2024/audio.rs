//! Stereo s16 at 48 kHz. Audio produces eight 4 KiB (21.3 ms) blocks inside
//! the 64 KiB DMA pool; Radio pipelines up to 3 in flight to the ADSP over GLINK
//! so playback stays continuous with low start/barge-in latency.
use crate::protocol::*;

pub const INITIAL_VOLUME: u32 = 12;

/// Perceptual Q15 volume curve for Fogona's AW88261 stereo amps (-2.375 dB RETUS preset)
/// and WCD937x headphones (-6 dB digital): clearly audible from step 1, fuller default at 12 (-5 dB).
pub const GAIN: [i32; 16] = [
    0, 654, 924, 1305, 1843, 2603, 3471, 4629,
    6173, 8231, 10976, 14637, 18426, 22668, 27571, 32767,
];

const CONTROL: *mut u32 = 0x09000000 as _;
const PCM: *mut u32 = 0x09010000 as _;
const BLOCK: usize = 1024;
const SLOTS: u32 = 8;
const SLOT_FRAMES_BASE: usize = 32;
const SLOT_PEAK_BASE: usize = 40;
static mut PEAK: u32 = 0;
static mut AMPS_ON: bool = false;
static mut USED: usize = 0;
fn read(i: usize) -> u32 {
    unsafe { CONTROL.add(i).read_volatile() }
}
fn write_word(i: usize, n: u32) {
    unsafe { CONTROL.add(i).write_volatile(n) }
}
fn barrier() {
    unsafe { core::arch::asm!("dsb sy", options(nostack, preserves_flags)) }
}
fn flush() {
    unsafe {
        if USED == 0 {
            return;
        }
        let head = read(1);
        let slot = (head % SLOTS) as usize;
        write_word(SLOT_FRAMES_BASE + slot, USED as u32);
        write_word(SLOT_PEAK_BASE + slot, PEAK);
        PEAK = 0;
        barrier();
        write_word(1, head.wrapping_add(1));
        USED = 0;
    }
}
pub struct Inputs {
    pub up: bool,
    pub down: bool,
    pub headphones: bool,
}
pub fn init() -> u32 {
    if read(0) == 0x31414746 {
        let codec = read(16);
        let mic = if codec & 1 != 0 { AUDIO_MIC } else { 0 };
        let wired = if codec & 2 != 0 { AUDIO_JACK | AUDIO_HEADPHONE_OUT } else { 0 };
        AUDIO_SPEAKER_OUT | AUDIO_BUTTONS | mic | wired
    } else {
        0
    }
}
pub fn inputs() -> Inputs {
    let keys = unsafe { (0x0902_0004 as *const u32).read_volatile() };
    Inputs {
        up: keys & 5 == 5,
        down: keys & 6 == 6,
        headphones: read(16) & 2 != 0 && read(14) & 0x110 == 0x100,
    }
}
pub fn set_volume(level: u32, _: bool) { write_word(13, level); }
pub fn route(headphones: bool) -> bool {
    let headphones = headphones && read(16) & 2 != 0;
    Message::new(EXECUTE, AUDIO_SPEAKERS, 0).call(6);
    write_word(15, headphones as u32);
    headphones || Message::new(EXECUTE, AUDIO_SPEAKERS, 1).call(6).op == OK
}
pub fn start(headphones: bool) -> bool {
    let enabled = init() != 0
        && read(3) == 0
        && route(headphones);
    unsafe { AMPS_ON = enabled };
    enabled
}
pub fn stop() {
    unsafe {
        USED = 0;
        PEAK = 0;
        AMPS_ON = false;
    }
    write_word(15, 0);
    write_word(8, read(1));
    barrier();
    Message::new(EXECUTE, AUDIO_SPEAKERS, 0).call(6);
}
pub fn writable() -> usize {
    let queued = read(1).wrapping_sub(read(2));
    barrier();
    if read(3) != 0 && unsafe { AMPS_ON } {
        stop();
    }
    if queued >= SLOTS || read(3) != 0 {
        return 0;
    }
    (SLOTS - queued) as usize * BLOCK - unsafe { USED }
}
pub fn write(frames: &[[i16; 2]]) {
    for sample in frames.iter().take(writable()) {
        unsafe {
            let offset = (read(1) % SLOTS) as usize * BLOCK + USED;
            // Audio has already applied the selected volume to the stereo PCM.
            let [l, r] = *sample;
            PEAK = PEAK
                .max(l.unsigned_abs() as u32)
                .max(r.unsigned_abs() as u32);
            PCM.add(offset)
                .write_volatile(u32::from(l as u16) | u32::from(r as u16) << 16);
            USED += 1;
            if USED == BLOCK {
                flush()
            }
        }
    }
}
pub fn drained() -> bool {
    flush();
    read(1) == read(2) || read(3) != 0
}
pub fn publish(_: u32, _: u32, _: u32, _: u32) {}
static mut MIC_GENERATION: u32 = 0;
static mut MIC_OFFSET: usize = 0;
// Narrow-band levels for the bench fixture, updated every 100 ms of capture.
static mut TONE_PHASE: [usize; 4] = [0; 4];
static mut TONE_SUM: [[i32; 2]; 4] = [[0; 2]; 4];
static mut TONE_COUNT: u32 = 0;
const REFERENCE: [i32; 64] = [0, 12, 25, 37, 49, 60, 71, 81, 90, 98, 106, 112, 117, 122, 125, 126, 127, 126, 125, 122, 117, 112, 106, 98, 90, 81, 71, 60, 49, 37, 25, 12, 0, -12, -25, -37, -49, -60, -71, -81, -90, -98, -106, -112, -117, -122, -125, -126, -127, -126, -125, -122, -117, -112, -106, -98, -90, -81, -71, -60, -49, -37, -25, -12];
static mut WINDOW: [i16; 512] = [0; 512];
fn dominant_tone() {
    let mut best = (0, 0);
    unsafe {
        for k in 3..125 {
            let mut x = 0i32;
            let mut y = 0i32;
            for i in 0..512 {
                let phase = (i*k/8) % 64;
                let sample = (WINDOW[i] as i32) * (256 - (i as i32 - 256).abs()) / 256;
                x += sample * REFERENCE[phase] / 128;
                y += sample * REFERENCE[(phase+16)%64] / 128;
            }
            let magnitude = x.unsigned_abs() + y.unsigned_abs();
            if magnitude > best.1 { best = (k, magnitude); }
        }
    }
    write_word(30, best.0 as u32 * 16000 / 512);
    write_word(31, best.1 / 128);
}
fn observe_sample(sample: i16) {
    unsafe {
        if TONE_COUNT < 512 { WINDOW[TONE_COUNT as usize] = sample; }
        for (i, hz) in [330, 440, 500, 1000].iter().enumerate() {
            let phase = TONE_PHASE[i] * 64 / 16000;
            TONE_SUM[i][0] += (sample as i32 * REFERENCE[phase]) / 128;
            TONE_SUM[i][1] += (sample as i32 * REFERENCE[(phase + 16) % 64]) / 128;
            TONE_PHASE[i] = (TONE_PHASE[i] + hz) % 16000;
        }
        TONE_COUNT += 1;
        if TONE_COUNT == 1600 {
            for i in 0..4 {
                write_word(26+i, (TONE_SUM[i][0].unsigned_abs() + TONE_SUM[i][1].unsigned_abs()) / 800);
                TONE_SUM[i] = [0; 2];
            }
            dominant_tone();
            TONE_COUNT = 0;
        }
    }
}
pub fn mic_start() -> bool {
    if read(16) == 0 { return false; }
    unsafe {
        TONE_PHASE = [0; 4];
        TONE_SUM = [[0; 2]; 4];
        TONE_COUNT = 0;
        MIC_GENERATION = MIC_GENERATION.wrapping_add(1).max(1);
        MIC_OFFSET = 0;
        write_word(23, 0);
        write_word(19, read(18));
        barrier();
        write_word(17, MIC_GENERATION);
    }
    true
}
pub fn mic_stop() { write_word(17, 0); }
pub fn mic_read(samples: &mut [i16]) -> usize {
    let tail = read(19);
    if tail == read(18) { return 0; }
    barrier();
    let slot = (tail % 2) as usize;
    let size = read(20 + slot).min(1024) as usize;
    unsafe {
        let n = samples.len().min(size.saturating_sub(MIC_OFFSET));
        let pcm = (0x09030000 as *const i16).add(slot * 1024 + MIC_OFFSET);
        let analyze = (read(22) & 0xf) == MIC_RECORD;
        for (i, sample) in samples[..n].iter_mut().enumerate() {
            *sample = pcm.add(i).read_volatile();
            if analyze {
                observe_sample(*sample);
            }
            let peak = sample.unsigned_abs() as u32;
            if peak > read(23) { write_word(23, peak); }
        }
        MIC_OFFSET += n;
        if MIC_OFFSET == size {
            MIC_OFFSET = 0;
            barrier();
            write_word(19, tail.wrapping_add(1));
        }
        n
    }
}
pub fn publish_mic(state: u32, _: u32) { write_word(22, state); }
pub fn request() -> Option<u32> {
    static mut SEEN: u32 = 0;
    unsafe {
        let serial = read(24);
        if serial == SEEN { return None; }
        SEEN = serial;
    }
    barrier();
    Some(read(25))
}
pub fn debug(_: u32, _: u32) {}

pub fn full_range() -> bool {
    false
}
