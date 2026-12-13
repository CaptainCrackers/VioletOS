//! The phone's half of a conversation: the microphone stream
//! (/dev/violet/mic, 16 kHz mono) and the spoken replies, which arrive as
//! 24 kHz mono and are played at 48 kHz through /dev/violet/audio.
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc::{Receiver, Sender, SyncSender, TrySendError};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// 40 ms of microphone samples per message.
pub const MIC_CHUNK: usize = 640;

pub enum Mic {
    /// 16 kHz s16le samples, and the chunk's peak.
    Samples(Vec<u8>, u16),
    /// Microphone capability or user consent was revoked (`EACCES` / `EPERM`).
    PermissionDenied(String),
    Failed(String),
}

pub fn is_permission_denied(e: &std::io::Error) -> bool {
    e.kind() == std::io::ErrorKind::PermissionDenied
        || matches!(e.raw_os_error(), Some(libc::EACCES | libc::EPERM))
}

/// Read the microphone while `on` is set; reopened after each pause (the
/// Open Runtime turns the microphone off whenever the agent leaves the front).
/// Uses a bounded SyncSender + try_send so stale mic chunks are dropped instead
/// of piling up a multi-second backlog if the main loop is momentarily busy.
pub fn microphone(on: Arc<AtomicBool>, out: SyncSender<Mic>) {
    std::thread::spawn(move || loop {
        while !on.load(Ordering::Relaxed) {
            std::thread::sleep(Duration::from_millis(50));
        }
        // A silent device (especially Preview) may never complete a blocking read.
        // Check Mute/End even there, so the fd and its privacy indicator close together.
        let mut f = match OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open("/dev/violet/mic") {
            Ok(f) => f,
            Err(e) => {
                if is_permission_denied(&e) {
                    on.store(false, Ordering::Relaxed);
                    if out.send(Mic::PermissionDenied(format!("microphone: {e}"))).is_err() {
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(200));
                } else {
                    let _ = out.try_send(Mic::Failed(format!("microphone: {e}")));
                    std::thread::sleep(Duration::from_secs(5));
                }
                continue;
            }
        };
        let mut chunk = Vec::with_capacity(MIC_CHUNK * 2);
        let mut buf = [0u8; 2048];
        while on.load(Ordering::Relaxed) {
            let n = match f.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10));
                    continue;
                }
                Err(e) => {
                    if is_permission_denied(&e) {
                        on.store(false, Ordering::Relaxed);
                        if out.send(Mic::PermissionDenied(format!("microphone: {e}"))).is_err() {
                            return;
                        }
                    } else if out.send(Mic::Failed(format!("microphone: {e}"))).is_err() {
                        return;
                    }
                    break;
                }
            };
            chunk.extend_from_slice(&buf[..n & !1]);
            while chunk.len() >= MIC_CHUNK * 2 {
                let rest = chunk.split_off(MIC_CHUNK * 2);
                let peak = chunk.chunks_exact(2).map(|s| i16::from_le_bytes([s[0], s[1]]).unsigned_abs()).max().unwrap_or(0);
                match out.try_send(Mic::Samples(std::mem::replace(&mut chunk, rest), peak)) {
                    Ok(()) | Err(TrySendError::Full(_)) => {}
                    Err(TrySendError::Disconnected(_)) => return,
                }
            }
        }
    });
}

/// G.711 µ-law: 16 kHz speech in 8 bits a sample, half the bytes, fine for recognition.
pub fn mulaw(pcm: &[u8]) -> Vec<u8> {
    pcm.chunks_exact(2)
        .map(|b| {
            let v = i16::from_le_bytes([b[0], b[1]]) as i32;
            let sign = if v < 0 { 0x80 } else { 0 };
            let mag = (v.unsigned_abs().min(32635) + 0x84) as u32;
            let exp = (31 - mag.leading_zeros()).saturating_sub(7).min(7);
            let mant = (mag >> (exp + 3)) & 0x0f;
            !(sign | (exp << 4) as i32 | mant as i32) as u8
        })
        .collect()
}

/// G.711 µ-law back to s16le (the Mac's speech, record 0x24).
pub fn unmulaw(enc: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(enc.len() * 2);
    for &u in enc {
        let x = !u;
        let (exp, mant) = ((x >> 4) & 7, (x & 0x0f) as i32);
        let v = (((mant << 3) + 0x84) << exp) - 0x84;
        let v = if x & 0x80 != 0 { -v } else { v } as i16;
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

/// Sends the microphone only around speech. The phone's uplink cannot carry
/// 32 KB/s through a relay, and silence needs no bandwidth: a chunk goes out
/// when its peak clears the noise floor (tracked from quiet chunks) by 3x,
/// with 320 ms before it and 600 ms after; silence goes as a sample count, so
/// the Mac's endpointing (which counts samples) still sees time pass.
pub struct Gate {
    pub floor: f32,
    pub loudest: u16,
    /// How loud the speaker is in the microphone, as mic peak / playback peak,
    /// learned while the agent speaks (falls quickly, rises slowly).
    pub coupling: f32,
    /// Chunks dropped as the agent's own voice since the last log line.
    pub echoes: u32,
    hangover: u32,
    /// Trailing echo-gate window (40 ms chunks) covering DSP speaker pipeline latency.
    echo_hold: u32,
    recent_playing: u16,
    preroll: std::collections::VecDeque<Vec<u8>>,
}

pub enum Gated {
    Audio(Vec<Vec<u8>>),
    Silence(u32),
}

impl Default for Gate {
    fn default() -> Self {
        Gate { floor: 60.0, loudest: 0, coupling: 0.5, echoes: 0, hangover: 0, echo_hold: 0, recent_playing: 0, preroll: Default::default() }
    }
}

/// The phone has no echo canceller and its speaker sits next to its
/// microphone, so the agent's own voice comes back loud enough to sound like
/// the owner talking over it: the Mac then hears it as a barge-in, stops the
/// reply and answers its own words. While the speaker plays (`playing`, the
/// playback peak around now) a chunk counts as the owner only when it is well
/// above the echo that playback level makes (ECHO_MARGIN x coupling).
const ECHO_MARGIN: f32 = 2.0;

impl Gate {
    pub fn reset_buffers(&mut self) {
        self.preroll.clear();
        self.hangover = 0;
        self.echo_hold = 0;
        self.recent_playing = 0;
    }

    pub fn feed(&mut self, pcm: Vec<u8>, peak: u16, playing: u16) -> Gated {
        let p = peak as f32;
        self.loudest = self.loudest.max(peak);
        let loud = p > (self.floor * 3.0).max(150.0);
        let eff_playing = if playing > 0 {
            self.echo_hold = 6; // ~240 ms tail matching 21.3 ms pipelined ADSP blocks
            self.recent_playing = self.recent_playing.max(playing);
            playing
        } else if self.echo_hold > 0 {
            self.echo_hold -= 1;
            let rp = self.recent_playing;
            if self.echo_hold == 0 {
                self.recent_playing = 0;
            }
            rp
        } else {
            0
        };
        if eff_playing > 0 {
            let echo = self.coupling * eff_playing as f32;
            if loud && playing > 0 {
                let ratio = p / playing as f32;
                // Only learn coupling from audible chunks so DSP startup silence does not collapse it.
                self.coupling = if ratio < self.coupling { self.coupling * 0.8 + ratio * 0.2 } else { self.coupling * 0.995 + ratio * 0.005 };
                self.coupling = self.coupling.clamp(0.15, 4.0);
            }
            if loud && p < echo * ECHO_MARGIN {
                self.echoes += 1;
                // Not the owner, but not the room's floor either: don't learn it.
                if self.hangover > 0 {
                    self.hangover -= 1;
                    return Gated::Audio(vec![pcm]);
                }
                // The pre-roll held back (uncounted) goes as time too.
                let n = ((pcm.len() + self.preroll.drain(..).map(|c| c.len()).sum::<usize>()) / 2) as u32;
                return Gated::Silence(n);
            }
        }
        if !loud {
            // Follow the floor down quickly and up slowly.
            self.floor = if p < self.floor { p.max(10.0) } else { self.floor * 0.98 + p * 0.02 };
        }
        if loud {
            self.hangover = 15; // 600 ms
            let mut out: Vec<Vec<u8>> = self.preroll.drain(..).collect();
            out.push(pcm);
            return Gated::Audio(out);
        }
        if self.hangover > 0 {
            self.hangover -= 1;
            return Gated::Audio(vec![pcm]);
        }
        let n = (pcm.len() / 2) as u32;
        self.preroll.push_back(pcm);
        if self.preroll.len() > 8 {
            self.preroll.pop_front();
            return Gated::Silence(n);
        }
        Gated::Silence(0)
    }
}

pub enum Speech {
    /// A piece of a segment: 24 kHz s16le mono (one message from the Mac).
    Pcm(u32, Vec<u8>),
    /// A control from the Mac's speaker: duck, unduck, pause, resume, stop.
    Control(String, f32),
}

/// Reports for the Mac, in the form of Rose's browser player
/// (RoseOS web/audio.js): {"type":"played","seg","samples","done"} for the
/// piece playing (samples within that piece) every 100 ms and when it ends,
/// and {"type":"stopped","seg","samples"} after a stop.
pub enum Played {
    Report(String),
    Audible(bool),
}

/// Upsample 24 kHz mono to 48 kHz mono, carrying the last sample between chunks.
pub fn upsample(pcm: &[i16], last: &mut i16) -> Vec<u8> {
    let mut out = Vec::with_capacity(pcm.len() * 4);
    for &v in pcm {
        let mid = ((*last as i32 + v as i32) / 2) as i16;
        out.extend_from_slice(&mid.to_le_bytes());
        out.extend_from_slice(&v.to_le_bytes());
        *last = v;
    }
    out
}

struct Piece {
    id: u64,
    seg: u32,
    pcm: Vec<i16>,
    written: usize,
}

/// A run of samples handed to Audio and when it plays.
#[derive(Clone, Copy)]
struct Chunk {
    piece: u64,
    first: usize,
    n: usize,
    start: Instant,
    end: Instant,
    peak: u16,
}

/// The loudest chunk heard from `ECHO_BEFORE` ago to `ECHO_AFTER` from now:
/// the speaker's sound reaches the microphone a little after it is due, and
/// the microphone's chunks are 40 ms long.
const ECHO_BEFORE: Duration = Duration::from_millis(180);
const ECHO_AFTER: Duration = Duration::from_millis(40);

fn playing_level(chunks: &std::collections::VecDeque<Chunk>, now: Instant) -> u16 {
    chunks.iter().filter(|c| c.end + ECHO_BEFORE > now && c.start < now + ECHO_AFTER).map(|c| c.peak).max().unwrap_or(0)
}

const RATE: u32 = 24_000;
/// How far ahead of the speaker samples are written: small, so a pause or a
/// stop takes effect quickly and the play position stays honest.
const AHEAD: Duration = Duration::from_millis(140);
const STEP: usize = 960; // 40 ms

fn played_of(chunks: &std::collections::VecDeque<Chunk>, piece: u64, now: Instant) -> usize {
    let mut n = 0;
    for c in chunks.iter().filter(|c| c.piece == piece) {
        if now >= c.end {
            n = n.max(c.first + c.n);
        } else if now > c.start {
            let f = (now - c.start).as_secs_f32() / (c.end - c.start).as_secs_f32();
            n = n.max(c.first + (c.n as f32 * f) as usize);
        }
    }
    n
}

/// The phone's player for the Mac's speech.
/// `level`: the peak of what the speaker plays around now (24 kHz sample
/// units, 0 when quiet), for the microphone gate's echo check.
pub fn speaker(input: Receiver<Speech>, played: Sender<Played>, level: Arc<AtomicU32>) {
    std::thread::spawn(move || {
        use std::collections::VecDeque;
        let mut out: Option<File> = None;
        let mut last = 0i16;
        let mut pieces: VecDeque<Piece> = VecDeque::new();
        let mut chunks: VecDeque<Chunk> = VecDeque::new();
        let (mut gain, mut paused) = (1.0f32, false);
        let mut next_id = 0u64;
        let mut reported = Instant::now();
        let mut audible = false;
        let mut quiet_since: Option<Instant> = None;
        // Chunks of finished pieces, kept for the echo level a little longer.
        let mut tail: VecDeque<Chunk> = VecDeque::new();
        loop {
            let msg = match input.recv_timeout(Duration::from_millis(20)) {
                Ok(m) => Some(m),
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => None,
                Err(_) => return,
            };
            let now = Instant::now();
            match msg {
                Some(Speech::Pcm(seg, bytes)) => {
                    let pcm = bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
                    next_id += 1;
                    pieces.push_back(Piece { id: next_id, seg, pcm, written: 0 });
                }
                Some(Speech::Control(kind, g)) => match kind.as_str() {
                    "duck" => gain = g,
                    "unduck" => gain = 1.0,
                    "pause" => paused = true,
                    "resume" => {
                        paused = false;
                        gain = 1.0;
                    }
                    "stop" => {
                        let head = pieces.iter().find(|p| played_of(&chunks, p.id, now) < p.pcm.len());
                        let (seg, at) = head.map_or((-1i64, 0), |p| (p.seg as i64, played_of(&chunks, p.id, now)));
                        let _ = played.send(Played::Report(format!("{{\"type\":\"stopped\",\"seg\":{seg},\"samples\":{at}}}")));
                        pieces.clear();
                        chunks.clear();
                        tail.clear();
                        // Closing the stream lets Audio drop what it still holds.
                        out = None;
                        paused = false;
                        gain = 1.0;
                    }
                    _ => {}
                },
                None => {}
            }
            // Keep about 140 ms written ahead while not paused.
            if !paused {
                loop {
                    let ahead_until = chunks.back().map_or(now, |c| c.end.max(now));
                    if ahead_until > now + AHEAD {
                        break;
                    }
                    let Some(p) = pieces.iter_mut().find(|p| p.written < p.pcm.len()) else { break };
                    let n = (p.pcm.len() - p.written).min(STEP);
                    let part: Vec<i16> = p.pcm[p.written..p.written + n].iter().map(|&v| (v as f32 * gain) as i16).collect();
                    if out.is_none() {
                        out = open_audio();
                    }
                    if let Some(f) = out.as_mut() {
                        if f.write_all(&upsample(&part, &mut last)).is_err() {
                            out = None;
                        }
                    }
                    let dur = Duration::from_micros(n as u64 * 1_000_000 / RATE as u64);
                    let peak = part.iter().map(|v| v.unsigned_abs()).max().unwrap_or(0);
                    chunks.push_back(Chunk { piece: p.id, first: p.written, n, start: ahead_until, end: ahead_until + dur, peak });
                    p.written += n;
                }
            }
            // Pieces that finished playing, then the one playing, every 100 ms.
            while let Some(p) = pieces.front() {
                if p.written == p.pcm.len() && played_of(&chunks, p.id, now) >= p.pcm.len() {
                    let _ = played.send(Played::Report(format!("{{\"type\":\"played\",\"seg\":{},\"samples\":{},\"done\":true}}", p.seg, p.pcm.len())));
                    let id = p.id;
                    pieces.pop_front();
                    tail.extend(chunks.iter().filter(|c| c.piece == id).map(|c| Chunk { piece: 0, ..*c }));
                    chunks.retain(|c| c.piece != id);
                } else {
                    break;
                }
            }
            if now - reported >= Duration::from_millis(100) {
                reported = now;
                if let Some(p) = pieces.front() {
                    let at = played_of(&chunks, p.id, now);
                    if at > 0 {
                        let _ = played.send(Played::Report(format!("{{\"type\":\"played\",\"seg\":{},\"samples\":{at},\"done\":false}}", p.seg)));
                    }
                }
            }
            while tail.front().is_some_and(|c| c.end + ECHO_BEFORE < now) {
                tail.pop_front();
            }
            let heard = playing_level(&chunks, now).max(playing_level(&tail, now));
            level.store(if paused { 0 } else { u32::from(heard) }, Ordering::Relaxed);
            // Audible while anything is queued or still playing; quiet only after
            // half a second without (the gaps between synthesized pieces).
            let playing = !paused && (!pieces.is_empty() || chunks.back().is_some_and(|c| c.end > now));
            if playing {
                quiet_since = None;
            } else if audible && quiet_since.is_none() {
                quiet_since = Some(now);
            }
            let now_audible = playing || quiet_since.is_some_and(|q| now - q < Duration::from_millis(500));
            if now_audible != audible {
                audible = now_audible;
                if !audible {
                    // Close /dev/violet/audio once playback naturally finishes so the
                    // speaker DMA does not keep spinning while idle.
                    out = None;
                }
                let _ = played.send(Played::Audible(audible));
            }
        }
    });
}

fn open_audio() -> Option<File> {
    let f = OpenOptions::new().write(true).open("/dev/violet/audio").ok()?;
    // AudioConfig: 48 kHz, mono, s16le, stop in the background.
    let config: [u32; 4] = [48_000, 1, 1, 0];
    unsafe { libc::ioctl(f.as_raw_fd(), 0x5610, config.as_ptr()) };
    Some(f)
}

#[cfg(test)]
mod tests {
    #[test]
    fn mulaw_known_values() {
        let enc = |v: i16| super::mulaw(&v.to_le_bytes())[0];
        assert_eq!(enc(0), 0xff);
        assert_eq!(enc(-1), 0x7f);
        assert_eq!(enc(32767), 0x80);
        assert_eq!(enc(-32768), 0x00);
    }
    fn chunk(peak: i16) -> Vec<u8> {
        let mut v = vec![0u8; super::MIC_CHUNK * 2];
        v[..2].copy_from_slice(&peak.to_le_bytes());
        v
    }
    fn sent(g: super::Gated) -> bool {
        matches!(g, super::Gated::Audio(_))
    }
    #[test]
    fn echo_of_the_speaker_is_not_the_owner() {
        let mut g = super::Gate::default();
        for _ in 0..20 {
            g.feed(chunk(40), 40, 0); // a quiet room
        }
        // The agent speaks at 8000; its echo reaches the microphone at ~2000.
        let mut through = 0;
        for i in 0..100 {
            let echo = 1500 + (i % 7) * 150;
            through += sent(g.feed(chunk(echo), echo as u16, 8000)) as u32;
        }
        assert!(through <= 3, "echo went to the Mac {through} times");
        assert!(g.coupling < 0.3, "coupling {}", g.coupling);
        // The owner talks over it, well above the echo.
        assert!(sent(g.feed(chunk(9000), 9000, 8000)));
        // Without playback, ordinary speech goes as before.
        let mut g = super::Gate::default();
        for _ in 0..20 {
            g.feed(chunk(40), 40, 0);
        }
        assert!(sent(g.feed(chunk(600), 600, 0)));
    }
    #[test]
    fn held_back_echo_still_counts_as_time() {
        let mut g = super::Gate::default();
        g.coupling = 0.25;
        let mut samples = 0u32;
        for i in 0..20 {
            let p = if i < 5 { 40 } else { 1800 };
            match g.feed(chunk(p), p as u16, 8000) {
                super::Gated::Silence(n) => samples += n,
                super::Gated::Audio(c) => samples += c.iter().map(|c| (c.len() / 2) as u32).sum::<u32>(),
            }
        }
        assert_eq!(samples, 20 * super::MIC_CHUNK as u32);
    }
    #[test]
    fn mulaw_round_trip() {
        for v in [-32768i16, -20000, -1000, -100, -1, 0, 1, 100, 1000, 20000, 32767] {
            let back = i16::from_le_bytes(super::unmulaw(&super::mulaw(&v.to_le_bytes()))[..2].try_into().unwrap());
            let err = (back as i32 - v as i32).abs();
            assert!(err <= (v as i32).abs() / 16 + 8, "{v} -> {back}");
        }
    }
    #[test]
    fn upsample_doubles() {
        let mut last = 0;
        let out = super::upsample(&[100, 200], &mut last);
        let v: Vec<i16> = out.chunks_exact(2).map(|s| i16::from_le_bytes([s[0], s[1]])).collect();
        assert_eq!(v, vec![50, 100, 150, 200]);
        assert_eq!(last, 200);
    }

    #[test]
    fn permission_denied_detection_catches_kind_eacces_and_eperm() {
        use std::io::{Error, ErrorKind};
        assert!(super::is_permission_denied(&Error::new(ErrorKind::PermissionDenied, "denied")));
        assert!(super::is_permission_denied(&Error::from_raw_os_error(libc::EACCES)));
        assert!(super::is_permission_denied(&Error::from_raw_os_error(libc::EPERM)));
        assert!(!super::is_permission_denied(&Error::new(ErrorKind::BrokenPipe, "pipe")));
        assert!(!super::is_permission_denied(&Error::new(ErrorKind::NotFound, "missing")));
    }
}
