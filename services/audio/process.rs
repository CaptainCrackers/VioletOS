//! Audio service: volume, output routing, playback, the volume buttons and the
//! microphone. Only Runtime calls it. Requests are served between hardware
//! polls, so a sound keeps playing while apps read or change state.
use crate::{audio_backend as board, protocol::*};
#[path = "mic.rs"]
mod mic;
#[path = "protect.rs"]
mod protect;
#[path = "synth.rs"]
mod synth;
#[cfg(target_arch = "aarch64")]
#[path = "wireless.rs"]
mod wireless;
#[cfg(target_arch = "aarch64")]
const BT: wireless::Link = unsafe { wireless::Link::new(stream::HEADER) };

/// Raw PCM from the Open Runtime (/dev/violet/audio): a header page, then a
/// ring of 48 kHz interleaved stereo s16 frames. Words: 0 magic, 1 ring frames,
/// 2 frames written (Open Runtime), 3 frames played (Audio), 4 underruns.
mod stream {
    pub const HEADER: *mut u32 = 0x0930_0000 as *mut u32;
    pub const RING: *const [i16; 2] = 0x0930_1000 as *const [i16; 2];
    pub const MAGIC: u32 = 0x314d_4350; // "PCM1"
    pub const FRAMES: u32 = 16 * 4096 / 4;
    pub fn reg(i: usize) -> u32 {
        unsafe { HEADER.add(i).read_volatile() }
    }
    pub fn set(i: usize, v: u32) {
        unsafe { HEADER.add(i).write_volatile(v) }
    }
    /// The microphone stream for open apps (/dev/violet/mic): the Open Runtime
    /// sets header word CAPTURE_WANTED to 1 while a reader has it open; Audio then
    /// appends every settled 16 kHz mono sample to the capture ring after the
    /// PCM ring and counts them in CAPTURE_WRITTEN.
    pub const CAPTURE_WANTED: usize = 16;
    pub const CAPTURE_WRITTEN: usize = 17;
    pub const CAPTURE: *mut i16 = 0x0931_1000 as *mut i16;
    pub const CAPTURE_SAMPLES: u32 = 8 * 4096 / 2;
}

extern "C" {
    fn ipc_try_receive(slot: u32, m: &mut Message) -> u32;
}

/// The state page shared with Runtime (read-only there): see Audio::snapshot.
const SNAPSHOT: *mut u32 = 0x0932_0000 as *mut u32;
const SNAPSHOT_MAGIC: u32 = 0x3154_5341; // "AST1"
// Volume buttons: one step per press, then repeats while held.
const DEBOUNCE_MS: u32 = 20;
const REPEAT_DELAY_MS: u32 = 500;
const REPEAT_MS: u32 = 150;
const JACK_DEBOUNCE_MS: u32 = 100;
const CHUNK: usize = 96;
/// The recording lives in 128 KiB of private RAM the supervisor maps for Audio.
const CLIP: *mut i16 = 0x02800000 as *mut i16;
const CLIP_SAMPLES: u32 = MIC_RECORD_MS * (mic::RATE / 1000);
/// The codec's power-up transient would set the recording's peak and so its
/// playback level, so the first 150 ms after the microphone starts are dropped.
const SETTLE_SAMPLES: u32 = mic::RATE * 15 / 100;
fn clip() -> &'static mut [i16] {
    unsafe { core::slice::from_raw_parts_mut(CLIP, CLIP_SAMPLES as usize) }
}

/// What is playing: a built-in sound or the recording.
enum Source {
    Synth(synth::Voice),
    Recording(mic::Playback),
}
impl Source {
    fn done(&self) -> bool {
        match self {
            Source::Synth(v) => v.done(),
            Source::Recording(p) => p.done(),
        }
    }
    fn next(&mut self) -> i32 {
        match self {
            Source::Synth(v) => v.next(),
            Source::Recording(p) => p.next(clip()),
        }
    }
}

#[derive(Default)]
struct Button {
    raw: bool,
    since: u32,
    pressed: bool,
    next_repeat: u32,
}
impl Button {
    /// Returns true when the press should change the volume.
    fn update(&mut self, raw: bool, now: u32, ms: u32) -> bool {
        if raw != self.raw {
            self.raw = raw;
            self.since = now;
        }
        let stable = now.wrapping_sub(self.since) >= DEBOUNCE_MS * ms;
        if !stable {
            return false;
        }
        if self.raw && !self.pressed {
            self.pressed = true;
            self.next_repeat = now.wrapping_add(REPEAT_DELAY_MS * ms);
            return true;
        }
        if !self.raw {
            self.pressed = false;
            return false;
        }
        if (now.wrapping_sub(self.next_repeat) as i32) >= 0 {
            self.next_repeat = now.wrapping_add(REPEAT_MS * ms);
            return true;
        }
        false
    }
}

/// The loop's period while idle, in milliseconds.
const IDLE_MS: u32 = 4;
/// Keep stream output amps warm across brief pauses between sentences/chunks so
/// AW88261 power-up doesn't pop or clip the first syllable of speech.
const STREAM_IDLE_MS: u32 = 750;
/// Power endpoint capability granted by supervisor.c (`AUDIO_POWER_SLOT`).
const AUDIO_POWER_SLOT: u32 = 6;
/// services/power/policy.rs `KIND_AUDIO`.
const KIND_AUDIO: u32 = 1;
/// Backoff before retrying a refused wake-lock acquisition (e.g. full lock table).
const POWER_LOCK_RETRY_MS: u32 = 1000;

struct Audio {
    caps: u32,
    level: u32,
    headphones: bool,
    jack_raw: bool,
    jack_since: u32,
    up: Button,
    down: Button,
    voice: Option<Source>,
    sound: u32,
    serial: u32,
    outcome: u32,
    output_on: bool,
    /// When a drained SOUND_STREAM started its idle holdover before powering down amps.
    stream_idle_since: Option<u32>,
    /// The Open Runtime's PCM ring is mapped.
    stream: bool,
    /// The local hardware and wireless ring are mutually exclusive sinks.
    bluetooth: bool,
    #[cfg(target_arch = "aarch64")]
    remote_level: u32,
    /// Developer override over USB: 0 follows the jack, 1 speaker, 2 headphones.
    force: u32,
    mic_mode: u32,
    meter: mic::Meter,
    clip_len: u32,
    clip_peak: u32,
    /// Samples still to skip after power-up while the ADC and DC filter settle.
    settle: u32,
    /// Speaker-only 200 Hz HPF + peak limiter (bypassed when ADSP Smart-PA IV-sense handles protection).
    protect: protect::SpeakerProtect,
    /// Whether this service currently holds a KIND_AUDIO wake lock in Power.
    power_lock: bool,
    /// When the last refused wake-lock acquisition happened (ticks), for backoff.
    power_lock_retry: Option<u32>,
}
impl Audio {
    /// Where output goes: the jack decides unless a developer request forced it.
    fn to_headphones(&self) -> bool {
        match self.force {
            1 => false,
            2 => true,
            _ => self.headphones,
        }
    }
    fn flags(&self) -> u32 {
        let mut flags = self.caps;
        if self.headphones { flags |= AUDIO_HEADPHONES; }
        if self.bluetooth { flags |= AUDIO_BLUETOOTH; }
        flags
    }
    fn volume(&self) -> Message {
        let mut r = Message::result(self.level);
        r.arg = self.flags();
        let mut text = *b"SPEAKER VOLUME 00   ";
        if self.bluetooth || self.headphones {
            text = *b"HEADPHONE VOLUME 00 ";
        }
        let at = if self.bluetooth || self.headphones { 17 } else { 15 };
        text[at] = b'0' + (self.level / 10) as u8;
        text[at + 1] = b'0' + (self.level % 10) as u8;
        r.put_text(&text);
        r
    }
    /// The sound now playing: a built-in one, SOUND_STREAM for open apps' PCM, or 0.
    fn playing(&self) -> u32 {
        if self.voice.is_some()
            || (self.output_on && self.sound == SOUND_STREAM && self.stream_idle_since.is_none())
        {
            self.sound
        } else {
            0
        }
    }
    fn playback(&self) -> Message {
        let mut r = Message::result(self.playing());
        r.arg = (self.serial & 0xffff) | self.outcome;
        r.put_text(match (self.playing() != 0, self.outcome) {
            (true, _) => b"PLAYING" as &[u8],
            (false, PLAYBACK_NO_OUTPUT) => b"NO AUDIO OUTPUT",
            _ => b"IDLE",
        });
        r
    }
    fn wanted_output(&self) -> u32 {
        if self.to_headphones() { AUDIO_HEADPHONE_OUT } else { AUDIO_SPEAKER_OUT }
    }
    fn set_level(&mut self, level: u32) {
        self.level = level.min(VOLUME_MAX);
        #[cfg(target_arch = "aarch64")]
        BT.publish(self.level, board::GAIN[self.level as usize]);
        if !self.bluetooth {
            board::set_volume(self.level, self.to_headphones());
        }
    }
    fn reroute(&mut self) {
        if self.bluetooth { return; }
        self.protect.reset();
        if self.output_on {
            // Follow the plug. A path that is missing ends the sound.
            if self.caps & self.wanted_output() == 0 || !board::route(self.to_headphones()) {
                self.finish(PLAYBACK_NO_OUTPUT);
            }
        }
        board::set_volume(self.level, self.to_headphones());
    }
    /// Requests from the USB developer link: the command is in the high byte.
    fn developer(&mut self, request: u32) {
        let (command, param) = (request >> 24, request & 0xff_ffff);
        match command {
            1 => { let _ = self.play(param & 0xff, 0); },
            2 => { let _ = self.play(SOUND_TONE, (param & 0x3fff) | ((param >> 14) * 10) << 16); },
            3 => self.set_level(param),
            4 if param <= 2 => {
                self.force = param;
                self.reroute();
            }
            5 => { let _ = self.play(SOUND_STOP, 0); },
            6 => { let _ = self.set_mic(param); },
            7 => { let _ = self.play(SOUND_RECORDING, 0); },
            _ => board::debug(command, param),
        }
    }
    /// Hold a KIND_AUDIO service wake lock in Power while audio output or
    /// microphone capture is active, releasing it immediately when idle.
    fn sync_power_lock(&mut self) {
        let want = self.output_on || self.mic_mode != MIC_OFF;
        if !want {
            self.power_lock_retry = None;
            if self.power_lock {
                let _ = Message::new(EXECUTE, POWER, POWER_LOCK | KIND_AUDIO)
                    .call(AUDIO_POWER_SLOT);
                self.power_lock = false;
            }
            return;
        }
        if self.power_lock {
            return;
        }
        let now = unsafe { ticks() };
        let ms = unsafe { ticks_per_ms };
        if let Some(at) = self.power_lock_retry {
            if now.wrapping_sub(at) < POWER_LOCK_RETRY_MS * ms {
                return;
            }
        }
        let r = Message::new(EXECUTE, POWER, POWER_LOCK | (1 << 4) | KIND_AUDIO)
            .call(AUDIO_POWER_SLOT);
        if r.op == OK {
            self.power_lock = true;
            self.power_lock_retry = None;
        } else {
            self.power_lock_retry = Some(now);
        }
    }
    fn finish(&mut self, outcome: u32) {
        self.stream_idle_since = None;
        self.protect.reset();
        if self.voice.take().is_some() || self.output_on {
            self.outcome = outcome;
        }
        if self.output_on {
            if !self.bluetooth { board::stop(); }
            self.output_on = false;
        }
        self.sync_power_lock();
    }
    fn play(&mut self, sound: u32, arg: u32) -> Message {
        if sound == SOUND_STOP {
            self.finish(PLAYBACK_STOPPED);
            return self.playback();
        }
        let voice = if sound == SOUND_RECORDING {
            if self.clip_len == 0 {
                return Message::error(EMPTY);
            }
            // Playing the recording ends a recording in progress.
            if self.mic_mode == MIC_RECORD {
                self.set_mic(MIC_OFF);
            }
            Source::Recording(mic::Playback::new(self.clip_len, self.clip_peak))
        } else {
            match synth::Voice::new(sound, arg) {
                Some(v) => Source::Synth(v),
                None => return Message::error(INVALID),
            }
        };
        self.finish(PLAYBACK_STOPPED);
        self.serial = (self.serial + 1) & 0xffff;
        self.sound = sound;
        self.outcome = 0;
        if !self.bluetooth && (self.caps & self.wanted_output() == 0 || !board::start(self.to_headphones())) {
            self.outcome = PLAYBACK_NO_OUTPUT;
            return Message::error(OFFLINE);
        }
        self.output_on = true;
        self.sync_power_lock();
        if !self.bluetooth { board::set_volume(self.level, self.to_headphones()); }
        self.voice = Some(voice);
        self.playback()
    }
    fn handle(&mut self, m: Message) -> Message {
        match (m.op, m.key) {
            (GET, VOLUME) => self.volume(),
            (EXECUTE, VOLUME) => {
                match m.value {
                    VOLUME_UP => self.set_level(self.level + 1),
                    VOLUME_DOWN => self.set_level(self.level.saturating_sub(1)),
                    v if v <= VOLUME_MAX => self.set_level(v),
                    _ => return Message::error(INVALID),
                }
                self.volume()
            }
            (GET, PLAYBACK) => self.playback(),
            (EXECUTE, PLAYBACK) => self.play(m.value, m.arg),
            (GET, MICROPHONE) => self.microphone(),
            (EXECUTE, MICROPHONE) => self.set_mic(m.value),
            _ => Message::error(DENIED),
        }
    }
    /// Publish the answers to GET VOLUME, PLAYBACK and MICROPHONE in the page
    /// Runtime reads (SNAPSHOT), so its reads never wait for this loop: a
    /// synchronous call could hold every Runtime client for up to ~40 ms on
    /// the handset (docs/8ms-frame-pipeline-rfc.md). Word 0 is a sequence
    /// number, odd while the page is being written.
    fn snapshot(&self) {
        let page = SNAPSHOT;
        unsafe {
            let seq = page.read_volatile().wrapping_add(1) | 1;
            page.write_volatile(seq);
            core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
            page.add(1).write_volatile(SNAPSHOT_MAGIC);
            let replies = [self.volume(), self.playback(), self.microphone()];
            for (k, r) in replies.iter().enumerate() {
                (page.add(4) as *mut Message).add(k).write_volatile(*r);
            }
            core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
            page.write_volatile(seq.wrapping_add(1));
        }
    }
    fn microphone(&self) -> Message {
        let level = if self.mic_mode == MIC_OFF { 0 } else { self.meter.level };
        let mut r = Message::result(level);
        let tens = self.clip_len / (mic::RATE / 100);
        r.arg = self.mic_mode | if self.clip_len > 0 { MIC_HAS_RECORDING } else { 0 } | tens << 16;
        let mut text = *b"RECORDING 0.0 S     ";
        match self.mic_mode {
            MIC_LISTEN => r.put_text(b"LISTENING"),
            MIC_RECORD => {
                text[10] = b'0' + (tens / 100 % 10) as u8;
                text[12] = b'0' + (tens / 10 % 10) as u8;
                r.put_text(&text);
            }
            _ => r.put_text(b"MICROPHONE OFF"),
        }
        r
    }
    fn set_mic(&mut self, mode: u32) -> Message {
        match mode {
            MIC_OFF => {
                if self.mic_mode != MIC_OFF {
                    board::mic_stop();
                }
                self.mic_mode = MIC_OFF;
                self.meter.reset();
            }
            MIC_LISTEN | MIC_RECORD => {
                if self.caps & AUDIO_MIC == 0 {
                    return Message::error(OFFLINE);
                }
                if self.mic_mode == MIC_OFF {
                    self.meter.reset();
                    if !board::mic_start() {
                        return Message::error(OFFLINE);
                    }
                    self.settle = SETTLE_SAMPLES;
                }
                if mode == MIC_RECORD {
                    // The new recording overwrites the old one.
                    if matches!(self.voice, Some(Source::Recording(_))) {
                        self.finish(PLAYBACK_STOPPED);
                    }
                    self.clip_len = 0;
                    self.clip_peak = 0;
                }
                self.mic_mode = mode;
            }
            _ => return Message::error(INVALID),
        }
        self.sync_power_lock();
        self.microphone()
    }
    fn poll_mic(&mut self) {
        let mut block = [0i16; 64];
        while self.mic_mode != MIC_OFF {
            let n = board::mic_read(&mut block);
            if n == 0 {
                return;
            }
            for &raw in &block[..n] {
                let s = self.meter.feed(raw);
                if self.settle > 0 {
                    self.settle -= 1;
                    continue;
                }
                if stream::reg(stream::CAPTURE_WANTED) == 1 {
                    let at = stream::reg(stream::CAPTURE_WRITTEN);
                    unsafe { stream::CAPTURE.add((at % stream::CAPTURE_SAMPLES) as usize).write_volatile(s) };
                    core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
                    stream::set(stream::CAPTURE_WRITTEN, at.wrapping_add(1));
                }
                if self.mic_mode == MIC_RECORD {
                    clip()[self.clip_len as usize] = s;
                    self.clip_peak = self.clip_peak.max(s.unsigned_abs() as u32);
                    self.clip_len += 1;
                    if self.clip_len == CLIP_SAMPLES {
                        self.set_mic(MIC_OFF);
                        return;
                    }
                }
            }
        }
    }
    fn poll_inputs(&mut self) {
        let now = unsafe { ticks() };
        let ms = unsafe { ticks_per_ms };
        let input = board::inputs();
        // Pressing both buttons together changes nothing.
        let up = self.up.update(input.up && !input.down, now, ms);
        let down = self.down.update(input.down && !input.up, now, ms);
        if up {
            self.set_level(self.level + 1);
        }
        if down {
            self.set_level(self.level.saturating_sub(1));
        }
        if input.headphones != self.jack_raw {
            self.jack_raw = input.headphones;
            self.jack_since = now;
        }
        if self.jack_raw != self.headphones
            && now.wrapping_sub(self.jack_since) >= JACK_DEBOUNCE_MS * ms
        {
            self.headphones = self.jack_raw;
            #[cfg(target_arch = "aarch64")]
            BT.plug(self.headphones);
            self.reroute();
        }
    }
    /// Play queued PCM while no built-in sound is playing. Volume and routing
    /// apply as for every sound; the stream holds the output until it runs dry.
    fn pump_stream(&mut self) {
        if !self.stream || self.voice.is_some() {
            return;
        }
        let (written, read) = (stream::reg(2), stream::reg(3));
        core::sync::atomic::fence(core::sync::atomic::Ordering::Acquire);
        let queued = written.wrapping_sub(read).min(stream::FRAMES);
        if queued == 0 {
            if self.output_on && self.sound == SOUND_STREAM && board::drained() {
                let now = unsafe { ticks() };
                let ms = unsafe { ticks_per_ms };
                match self.stream_idle_since {
                    None => self.stream_idle_since = Some(now),
                    Some(since) if now.wrapping_sub(since) >= STREAM_IDLE_MS * ms => {
                        board::stop();
                        self.protect.reset();
                        self.output_on = false;
                        self.sound = 0;
                        self.stream_idle_since = None;
                        self.sync_power_lock();
                    }
                    Some(_) => {}
                }
            }
            return;
        }
        self.stream_idle_since = None;
        if !self.output_on {
            if self.caps & self.wanted_output() == 0 || !board::start(self.to_headphones()) {
                // Nowhere to play: drop it rather than stall the writer.
                core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
                stream::set(3, written);
                return;
            }
            self.output_on = true;
            self.sound = SOUND_STREAM;
            self.sync_power_lock();
            board::set_volume(self.level, self.to_headphones());
        }
        let gain = board::GAIN[self.level as usize];
        let speaker = !self.to_headphones() && !cfg!(fogona_dsp_protect) && !board::full_range();
        let mut due = board::writable().min(queued as usize);
        let mut at = read;
        let mut block = [[0i16; 2]; CHUNK];
        while due > 0 {
            let n = due.min(CHUNK);
            for frame in block[..n].iter_mut() {
                let f = unsafe { stream::RING.add((at % stream::FRAMES) as usize).read_volatile() };
                *frame = [(i32::from(f[0]) * gain >> 15) as i16, (i32::from(f[1]) * gain >> 15) as i16];
                at = at.wrapping_add(1);
            }
            if speaker {
                self.protect.process(&mut block[..n]);
            }
            board::write(&block[..n]);
            due -= n;
        }
        core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
        stream::set(3, at);
    }
    #[cfg(target_arch = "aarch64")]
    fn poll_route(&mut self) {
        let request = BT.requested();
        if request != BT.acknowledged() {
            let selected = request & 3 == wireless::HEADSET;
            if self.bluetooth != selected || request & 3 == wireless::DISCARD {
                self.finish(PLAYBACK_STOPPED);
                if request & 3 == wireless::DISCARD {
                    // Open Runtime has already paused every writer. Drop the
                    // shared mix before the speaker can see another frame.
                    stream::set(3, stream::reg(2));
                }
                self.bluetooth = selected;
                if !selected {
                    board::set_volume(self.level, self.to_headphones());
                }
            }
            BT.acknowledge(request);
        }
        let remote = BT.remote();
        if self.remote_level != remote {
            self.remote_level = remote;
            if self.bluetooth {
                self.set_level(remote & 15);
            }
        }
    }

    /// Send the same sources as local playback, before board-specific
    /// speaker protection. Bluetooth applies gain only for relative volume.
    #[cfg(target_arch = "aarch64")]
    fn pump_bluetooth(&mut self) {
        if let Some(voice) = self.voice.as_mut() {
            BT.write(wireless::FRAMES, || [voice.next() as i16; 2]);
            if voice.done() {
                self.finish(PLAYBACK_PLAYED);
            }
            return;
        }
        let (written, mut at) = (stream::reg(2), stream::reg(3));
        core::sync::atomic::fence(core::sync::atomic::Ordering::Acquire);
        let queued = written.wrapping_sub(at).min(stream::FRAMES);
        if queued == 0 && BT.queued() == 0 {
            if self.output_on { self.finish(PLAYBACK_PLAYED); }
            return;
        }
        if !self.output_on {
            self.output_on = true;
            self.sound = SOUND_STREAM;
            self.sync_power_lock();
        }
        let n = BT.write(queued, || {
            let frame = unsafe { stream::RING.add((at % stream::FRAMES) as usize).read_volatile() };
            at = at.wrapping_add(1);
            frame
        });
        if n > 0 {
            core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
            stream::set(3, at);
        }
    }
    fn pump(&mut self) {
        #[cfg(target_arch = "aarch64")]
        if self.bluetooth {
            return self.pump_bluetooth();
        }
        self.pump_stream();
        let gain = board::GAIN[self.level as usize];
        let speaker = !self.to_headphones() && !cfg!(fogona_dsp_protect) && !board::full_range();
        let Some(voice) = self.voice.as_mut() else {
            return;
        };
        let mut due = board::writable();
        let mut block = [[0i16; 2]; CHUNK];
        while due > 0 && !voice.done() {
            let n = due.min(CHUNK);
            for frame in block[..n].iter_mut() {
                let s = (voice.next() * gain >> 15) as i16;
                *frame = [s, s];
            }
            if speaker {
                self.protect.process(&mut block[..n]);
            }
            board::write(&block[..n]);
            due -= n;
        }
        if voice.done() && board::drained() {
            self.voice = None;
            self.finish(PLAYBACK_PLAYED);
        }
    }
}

pub fn run() -> ! {
    let caps = board::init();
    let input = board::inputs();
    let mut audio = Audio {
        caps,
        level: board::INITIAL_VOLUME,
        headphones: input.headphones,
        jack_raw: input.headphones,
        jack_since: 0,
        up: Button { raw: input.up, pressed: input.up, ..Button::default() },
        down: Button { raw: input.down, pressed: input.down, ..Button::default() },
        voice: None,
        sound: 0,
        serial: 0,
        outcome: 0,
        output_on: false,
        stream_idle_since: None,
        stream: false,
        bluetooth: false,
        #[cfg(target_arch = "aarch64")]
        remote_level: 0,
        force: 0,
        mic_mode: MIC_OFF,
        meter: mic::Meter::default(),
        clip_len: 0,
        clip_peak: 0,
        settle: 0,
        protect: protect::SpeakerProtect::new(),
        power_lock: false,
        power_lock_retry: None,
    };
    // The supervisor always maps the PCM ring; it stays empty without an Open Runtime.
    audio.stream = true;
    stream::set(1, stream::FRAMES);
    stream::set(3, stream::reg(2));
    stream::set(stream::CAPTURE_WRITTEN, 0);
    #[cfg(target_arch = "aarch64")]
    {
        BT.publish(audio.level, board::GAIN[audio.level as usize]);
        BT.plug(audio.headphones);
    }
    stream::set(0, stream::MAGIC);
    board::set_volume(audio.level, audio.headphones);
    board::publish(audio.level, audio.flags(), 0, 0);
    loop {
        #[cfg(target_arch = "aarch64")]
        audio.poll_route();
        let mut m = Message::default();
        if unsafe { ipc_try_receive(SERVER, &mut m) } != 0 {
            let r = audio.handle(m);
            // A command's effect is visible to Runtime's next read at once.
            audio.snapshot();
            r.reply();
        }
        // The watch words (platform/sel4/include/watch.h), slot 11: the loop's phase.
        let phase = |n: u32| crate::protocol::watch(11, crate::protocol::WATCH_STEP, n, 0);
        phase(1);
        if let Some(request) = board::request() {
            audio.developer(request);
        }
        phase(2);
        audio.poll_inputs();
        phase(3);
        audio.poll_mic();
        phase(4);
        audio.pump();
        phase(5);
        let playing = audio.playing();
        board::publish(
            audio.level,
            audio.flags(),
            audio.serial,
            playing,
        );
        let m = audio.microphone();
        board::publish_mic(m.arg, m.value);
        audio.snapshot();
        audio.sync_power_lock();
        // Every millisecond while there are samples to move; with nothing
        // playing and the microphone off, the buttons, the jack and a new
        // stream are looked at every IDLE_MS (a command waits that long at
        // most), so an idle phone is not woken a thousand times a second.
        phase(6);
        unsafe { delay_ms(if playing == 0 && audio.mic_mode == MIC_OFF { IDLE_MS } else { 1 }) };
    }
}
