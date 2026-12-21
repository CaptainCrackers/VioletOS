//! Local MP3 decoder (symphonia) -> 48 kHz stereo PCM -> /dev/violet/audio + 16-band spectrum.
use std::fs::File;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, Ordering::Relaxed};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::DecoderOptions;
use symphonia::core::errors::Error as SymError;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

pub const BANDS: usize = 16;
const VIOLET_AUDIO_NONBLOCK: i32 = 0o4000; // Linux ARM O_NONBLOCK

pub struct Player {
    audio: Arc<Mutex<File>>,
    pub playing_id: Option<String>,
    frames: Arc<AtomicI64>,
    pub paused: Arc<AtomicBool>,
    /// Only a new play request may acknowledge the last lost output.
    interrupted: Option<i32>,
    seek_ms: Arc<AtomicI64>,
    pub failure: Arc<Mutex<String>>,
    bands: Arc<[AtomicU32; BANDS]>,
    level: Arc<AtomicU32>,
    stop: Option<Arc<AtomicBool>>,
    pub finished: Receiver<String>,
}

impl Player {
    pub fn new() -> io::Result<Player> {
        let audio = File::options()
            .write(true)
            .custom_flags(VIOLET_AUDIO_NONBLOCK)
            .open("/dev/violet/audio")?;
        let _ = violet::device::media_controls(&audio, 0);
        let (_, finished) = mpsc::channel();
        Ok(Player {
            audio: Arc::new(Mutex::new(audio)),
            playing_id: None,
            frames: Arc::new(AtomicI64::new(0)),
            paused: Arc::new(AtomicBool::new(false)),
            interrupted: None,
            seek_ms: Arc::new(AtomicI64::new(-1)),
            failure: Arc::new(Mutex::new(String::new())),
            bands: Arc::new(Default::default()),
            level: Arc::default(),
            stop: None,
            finished,
        })
    }

    pub fn interrupt(&mut self, token: i32) {
        self.paused.store(true, Relaxed);
        self.interrupted = Some(token);
    }

    pub fn allow_play(&mut self) {
        if let Some(token) = self.interrupted {
            if violet::device::media_controls(&self.audio.lock().unwrap(), token) {
                self.interrupted = None;
            }
        }
    }

    pub fn toggle(&mut self) {
        if self.paused.load(Relaxed) {
            self.allow_play();
            self.paused.store(self.interrupted.is_some(), Relaxed);
        } else {
            self.paused.store(true, Relaxed);
        }
    }

    pub fn stop(&mut self) {
        if let Some(stop) = self.stop.take() {
            stop.store(true, Relaxed);
        }
        self.playing_id = None;
        self.paused.store(false, Relaxed);
    }

    pub fn play_file(&mut self, id: String, path: PathBuf) {
        self.stop();
        let stop = Arc::new(AtomicBool::new(false));
        self.playing_id = Some(id.clone());
        self.frames = Arc::new(AtomicI64::new(0));
        self.seek_ms = Arc::new(AtomicI64::new(-1));
        self.paused = Arc::new(AtomicBool::new(self.interrupted.is_some()));
        self.failure = Arc::new(Mutex::new(String::new()));
        self.bands = Arc::new(Default::default());
        self.level = Arc::default();
        let level = self.level.clone();
        let (finished_tx, finished_rx) = mpsc::channel();
        self.finished = finished_rx;

        let (audio, frames, paused, failure, bands, s) = (
            self.audio.clone(),
            self.frames.clone(),
            self.paused.clone(),
            self.failure.clone(),
            self.bands.clone(),
            stop.clone(),
        );
        let seek_ms = self.seek_ms.clone();
        thread::spawn(move || {
            let ended = if let Some(song)=crate::synth::song(&id){play_song(song,&s,&audio,&frames,&paused,&bands,&level,&seek_ms)}else{match File::open(&path) {
                Ok(file) => decode(file, &s, &audio, &frames, &paused, &bands, &level, &failure, &seek_ms),
                Err(e) => {
                    *failure.lock().unwrap() = format!("Could not open track: {e}");
                    false
                }
            }};
            s.store(true, Relaxed);
            if ended {
                let _ = finished_tx.send(id);
            }
        });
        self.stop = Some(stop);
    }

    pub fn seek(&self, ms:u64) { self.seek_ms.store(ms.min(i64::MAX as u64) as i64,Relaxed); }

    pub fn position_ms(&self) -> u64 {
        let secs = (self.frames.load(Relaxed) as f32 / 48_000.0 - 0.25).max(0.0);
        (secs * 1000.0) as u64
    }

    pub fn is_playing(&self) -> bool {
        self.playing_id.is_some() && !self.paused.load(Relaxed) && self.stop.as_ref().is_some_and(|s|!s.load(Relaxed))
    }

    pub fn level(&self) -> f32 {
        f32::from_bits(self.level.load(Relaxed))
    }

    pub fn bands(&self) -> [f32; BANDS] {
        let quiet = self.paused.load(Relaxed) || self.playing_id.is_none();
        std::array::from_fn(|i| {
            if quiet {
                0.0
            } else {
                f32::from_bits(self.bands[i].load(Relaxed))
            }
        })
    }
}

fn decode(
    source: File,
    stop: &AtomicBool,
    audio: &Mutex<File>,
    frames: &AtomicI64,
    paused: &AtomicBool,
    bands: &[AtomicU32; BANDS],
    level: &AtomicU32,
    failure: &Mutex<String>,
    seek_ms: &AtomicI64,
) -> bool {
    let mss = MediaSourceStream::new(Box::new(source), Default::default());
    let mut hint = Hint::new();
    hint.with_extension("mp3");
    let probed = match symphonia::default::get_probe().format(
        &hint,
        mss,
        &FormatOptions::default(),
        &MetadataOptions::default(),
    ) {
        Ok(p) => p,
        Err(e) => {
            *failure.lock().unwrap() = format!("Could not start track: {e}");
            return false;
        }
    };
    let mut format = probed.format;
    let Some(track) = format.default_track() else {
        return false;
    };
    let track_id = track.id;
    let time_base = track.codec_params.time_base;
    let mut decoder = match symphonia::default::get_codecs().make(&track.codec_params, &DecoderOptions::default()) {
        Ok(d) => d,
        Err(e) => {
            *failure.lock().unwrap() = format!("Decoder error: {e}");
            return false;
        }
    };

    let mut window: Vec<f32> = Vec::with_capacity(1024);
    let mut pcm: Vec<u8> = Vec::new();
    let mut resampler = Resampler::new();

    loop {
        if stop.load(Relaxed) {
            return false;
        }
        let position = seek_ms.swap(-1, Relaxed);
        if position >= 0 {
            use symphonia::core::{formats::{SeekMode,SeekTo},units::Time};
            let wanted = Time::new(position as u64/1000,(position%1000) as f64/1000.);
            match format.seek(SeekMode::Accurate, SeekTo::Time{time:wanted,track_id:Some(track_id)}) {
                Ok(seeked)=>{
                    decoder.reset();window.clear();resampler=Resampler::new();
                    let time=time_base.map(|base|base.calc_time(seeked.actual_ts)).unwrap_or(wanted);
                    frames.store(((time.seconds as f64+time.frac+0.25)*48_000.) as i64,Relaxed);
                }
                Err(e)=>*failure.lock().unwrap()=format!("Couldn’t seek this track: {e}"),
            }
        }
        if paused.load(Relaxed) { thread::sleep(Duration::from_millis(20)); continue; }
        let packet = match format.next_packet() {
            Ok(p) => p,
            Err(SymError::IoError(_)) | Err(SymError::ResetRequired) => return !stop.load(Relaxed),
            Err(_) => return !stop.load(Relaxed),
        };
        if packet.track_id() != track_id {
            continue;
        }
        let decoded = match decoder.decode(&packet) {
            Ok(d) => d,
            Err(SymError::DecodeError(_)) => continue,
            Err(_) => return false,
        };
        let spec = *decoded.spec();
        let ch = spec.channels.count().max(1);
        let rate = spec.rate.max(8000);
        let mut buf = SampleBuffer::<f32>::new(decoded.capacity() as u64, spec);
        buf.copy_interleaved_ref(decoded);
        let samples = buf.samples();

        pcm.clear();
        resampler.push(samples, ch, rate, &mut pcm, &mut window);

        if window.len() >= 1024 {
            spectrum(&window[..1024], bands, level);
            window.clear();
        }

        if !write_pcm(&pcm,audio,stop,paused,frames,seek_ms){return false;}
    }
}

/// (A place asked for while paused leaves the rest of this piece unwritten: the tape is wound
/// there at once, as the reference's player seeks while it is paused.)
fn write_pcm(pcm:&[u8],audio:&Mutex<File>,stop:&AtomicBool,paused:&AtomicBool,frames:&AtomicI64,seek:&AtomicI64)->bool{
        let mut at = 0;
        while at < pcm.len() && !stop.load(Relaxed) {
            while paused.load(Relaxed) && !stop.load(Relaxed) {
                if seek.load(Relaxed) >= 0 {
                    return true;
                }
                thread::sleep(Duration::from_millis(20));
            }
            if stop.load(Relaxed) {
                return false;
            }
            let written = {
                let mut f = audio.lock().unwrap();
                f.write(&pcm[at..])
            };
            match written {
                Ok(0) => thread::sleep(Duration::from_millis(10)),
                Ok(n) => {
                    at += n;
                    frames.fetch_add((n / 4) as i64, Relaxed);
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(12));
                }
                Err(_) => return false,
            }
        }
    !stop.load(Relaxed)
}
fn play_song(song:&crate::synth::Song,stop:&AtomicBool,audio:&Mutex<File>,frames:&AtomicI64,paused:&AtomicBool,bands:&[AtomicU32;BANDS],level:&AtomicU32,seek:&AtomicI64)->bool{
    let mut at=0;let mut mono=[0.;1024];let mut pcm=Vec::with_capacity(4096);
    while at<song.length() && !stop.load(Relaxed){
        let want=seek.swap(-1,Relaxed);
        if want>=0{at=((want as u64).saturating_mul(48)).min(song.length());frames.store(at as i64,Relaxed)}
        let n=(song.length()-at).min(mono.len()as u64) as usize;
        if n==0{break}
        song.render(at,&mut mono[..n]);spectrum(&mono[..n],bands,level);
        pcm.clear();for sample in &mono[..n]{let bytes=((sample.clamp(-1.,1.)*32767.)as i16).to_le_bytes();pcm.extend_from_slice(&bytes);pcm.extend_from_slice(&bytes);}
        if !write_pcm(&pcm,audio,stop,paused,frames,seek){return false}
        at+=n as u64;
    }
    !stop.load(Relaxed)
}
/// Simple linear resampler to 48 kHz stereo S16LE.
struct Resampler {
    pos: f64,
    prev_l: f32,
    prev_r: f32,
}

impl Resampler {
    fn new() -> Self {
        Self { pos: 0.0, prev_l: 0.0, prev_r: 0.0 }
    }

    fn push(&mut self, samples: &[f32], ch: usize, rate: u32, out: &mut Vec<u8>, mono: &mut Vec<f32>) {
        let frames = samples.len() / ch;
        if frames == 0 {
            return;
        }
        let step = rate as f64 / 48_000.0;
        let sample = |i: usize| -> (f32, f32) {
            let l = samples[i * ch];
            let r = if ch > 1 { samples[i * ch + 1] } else { l };
            (l, r)
        };
        if rate == 48_000 {
            for i in 0..frames {
                let (l, r) = sample(i);
                let li = (l.clamp(-1.0, 1.0) * 32767.0) as i16;
                let ri = (r.clamp(-1.0, 1.0) * 32767.0) as i16;
                out.extend_from_slice(&li.to_le_bytes());
                out.extend_from_slice(&ri.to_le_bytes());
                if mono.len() < 1024 {
                    mono.push((l + r) * 0.5);
                }
            }
            return;
        }
        while self.pos < frames as f64 {
            let i = self.pos.floor() as isize;
            let frac = (self.pos - i as f64) as f32;
            let (l0, r0) = if i < 0 { (self.prev_l, self.prev_r) } else { sample(i as usize) };
            let (l1, r1) = sample(((i + 1).max(0) as usize).min(frames - 1));
            let l = l0 + (l1 - l0) * frac;
            let r = r0 + (r1 - r0) * frac;
            let li = (l.clamp(-1.0, 1.0) * 32767.0) as i16;
            let ri = (r.clamp(-1.0, 1.0) * 32767.0) as i16;
            out.extend_from_slice(&li.to_le_bytes());
            out.extend_from_slice(&ri.to_le_bytes());
            if mono.len() < 1024 {
                mono.push((l + r) * 0.5);
            }
            self.pos += step;
        }
        self.pos -= frames as f64;
        let (ll, rr) = sample(frames - 1);
        self.prev_l = ll;
        self.prev_r = rr;
    }
}

/// 16-band energy analyzer (Goertzel-style log-spaced frequencies) for smooth visual bars.
fn spectrum(mono: &[f32], bands: &[AtomicU32; BANDS], level: &AtomicU32) {
    let mean_square = mono.iter().map(|sample| sample * sample).sum::<f32>() / mono.len().max(1) as f32;
    level.store((mean_square.sqrt() * 128. / 18.).clamp(0., 1.).to_bits(), Relaxed);
    const FREQS: [f32; BANDS] = [
        60.0, 90.0, 130.0, 190.0, 270.0, 380.0, 540.0, 760.0,
        1080.0, 1520.0, 2150.0, 3040.0, 4300.0, 6080.0, 8600.0, 12000.0,
    ];
    let n = mono.len().min(512);
    for (i, &freq) in FREQS.iter().enumerate() {
        let w = 2.0 * std::f32::consts::PI * freq / 48_000.0;
        let coeff = 2.0 * w.cos();
        let (mut s1, mut s2) = (0.0f32, 0.0f32);
        for &x in &mono[..n] {
            let s0 = x + coeff * s1 - s2;
            s2 = s1;
            s1 = s0;
        }
        let mag = (s1 * s1 + s2 * s2 - coeff * s1 * s2).max(0.0).sqrt() / (n as f32 * 0.25);
        let level = (mag.powf(0.55) * 1.4).clamp(0.0, 1.0);
        let prev = f32::from_bits(bands[i].load(Relaxed));
        let smooth = if level > prev { prev * 0.35 + level * 0.65 } else { prev * 0.78 + level * 0.22 };
        bands[i].store(smooth.to_bits(), Relaxed);
    }
}
