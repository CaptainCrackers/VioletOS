//! One encrypted ACL link. AVDTP signalling, media and AVRCP travel on
//! distinct dynamic CIDs. Pairing or an open signalling CID alone never
//! authorizes an audio route. Only an acknowledged Start does.
use super::{
    avdtp::{self, Endpoint, SbcCaps, State},
    avrcp::Remote,
    l2cap::{self, Event, Signalling, PSM_AVCTP, PSM_AVDTP},
    sbc::Encoder,
};
use alloc::vec::Vec;

pub struct Source {
    sig: Signalling,
    av: avdtp::Session,
    signal: u16,
    media: Option<u16>,
    control: Option<u16>,
    remote: Remote,
    level: Option<u8>,
    encoder: Option<Encoder>,
    mtu: usize,
    seq: u16,
    timestamp: u32,
    partial: Vec<i16>,
    phase: u32,
    previous: [i16; 2],
    pub out: Vec<(u16, Vec<u8>)>,
    pub ready: bool,
    pub failed: bool,
    pub controls: Vec<u8>,
    pub remote_volume: Option<u8>,
    pub absolute: bool,
}

impl Source {
    pub fn new() -> Self {
        let mut sig = Signalling::new(&[PSM_AVCTP]);
        let signal = sig.connect(PSM_AVDTP);
        let caps = SbcCaps { freq: 3, mode: 3, blocks: 1, subbands: 1, alloc: 1, ..SbcCaps::ALL };
        let av = avdtp::Session::new(alloc::vec![Endpoint { seid: 1, sink: false, caps, state: State::Idle, config: None, peer: 0 }]);
        let mut s = Self {
            sig,
            av,
            signal,
            media: None,
            control: None,
            remote: Remote::default(),
            level: None,
            encoder: None,
            mtu: 0,
            seq: 0,
            timestamp: 0,
            phase: 0,
            previous: [0; 2],
            partial: Vec::new(),
            out: Vec::new(),
            ready: false,
            failed: false,
            controls: Vec::new(),
            remote_volume: None,
            absolute: false,
        };
        s.flush();
        s
    }

    fn flush(&mut self) {
        self.out.extend(self.sig.out.drain(..).map(|p| (l2cap::SIGNALLING, p)));
        if let Some(cid) = self.sig.remote_of(self.signal) {
            self.out.extend(self.av.out.drain(..).map(|p| (cid, p)));
        }
        if let Some(cid) = self.control.and_then(|c| self.sig.remote_of(c)) {
            self.out.extend(self.remote.out.drain(..).map(|p| (cid, p)));
        }
        self.absolute = self.remote.absolute;
        self.ready &= !self.failed;
    }

    pub fn receive(&mut self, cid: u16, p: &[u8]) {
        if self.failed || p.len() > l2cap::MTU as usize {
            return;
        }
        if cid == l2cap::SIGNALLING {
            for event in self.sig.receive(p) {
                match event {
                    Event::Open { local, .. } if local == self.signal => self.av.stream(),
                    Event::Open { local, mtu, .. } if Some(local) == self.media => {
                        self.mtu = mtu.min(l2cap::MTU) as usize;
                        if self.encoder.as_ref().is_some_and(|enc| enc.cfg.frame_len() + 13 <= self.mtu) {
                            self.av.start();
                        } else {
                            self.failed = true;
                        }
                    }
                    Event::Open { local, psm: PSM_AVCTP, .. } => {
                        if self.control.is_some_and(|c| self.sig.remote_of(c).is_some() && c != local) {
                            self.sig.disconnect(local);
                        } else {
                            self.control = Some(local);
                            self.remote.subscribe();
                            if let Some(level) = self.level {
                                self.remote.set(level);
                            }
                        }
                    }
                    Event::Closed { local } if local == self.signal || Some(local) == self.media => self.failed = true,
                    Event::Closed { local } if Some(local) == self.control => {
                        self.control = None;
                        self.remote = Remote::default();
                    }
                    _ => {}
                }
            }
        } else if self.sig.remote_of(cid).is_none() {
            return;
        } else if cid == self.signal {
            for event in self.av.receive(p) {
                match event {
                    avdtp::Event::Configured { config, .. } => {
                        self.encoder = config.config().filter(|cfg| cfg.valid() && cfg.channels() == 2).map(Encoder::new);
                        self.failed = self.encoder.is_none();
                    }
                    avdtp::Event::Opened { .. } => self.media = Some(self.sig.connect(PSM_AVDTP)),
                    avdtp::Event::Started { .. } => {
                        self.ready = self.media.and_then(|c| self.sig.remote_of(c)).is_some() && self.encoder.is_some();
                        if self.ready && self.control.is_none() {
                            self.control = Some(self.sig.connect(PSM_AVCTP));
                        }
                    }
                    avdtp::Event::Suspended { .. } => {
                        self.ready = false;
                        self.partial.clear();
                        self.controls.push(0x46);
                    }
                    avdtp::Event::Closed { .. } | avdtp::Event::Rejected { .. } => self.failed = true,
                }
            }
        } else if Some(cid) == self.control {
            self.remote.receive(p, &mut self.controls, &mut self.remote_volume);
            if self.remote_volume.is_some() {
                self.level = self.remote_volume;
            }
        }
        self.flush();
    }

    pub fn deselect(&mut self) {
        self.partial.clear();
        self.phase = 0;
        self.previous = [0; 2];
        self.controls.clear();
        self.remote_volume = None;
        // Drop the analysis filter history as well as incomplete samples.
        if let Some(enc) = &mut self.encoder {
            *enc = Encoder::new(enc.cfg);
        }
    }

    pub fn resume(&mut self) {
        if !self.ready && !self.failed && self.media.and_then(|c| self.sig.remote_of(c)).is_some() {
            self.av.start();
            self.flush();
        }
    }

    pub fn volume(&mut self, level: u8) {
        if self.level == Some(level) {
            return;
        }
        self.level = Some(level);
        if self.control.and_then(|c| self.sig.remote_of(c)).is_some() {
            self.remote.set(level);
            self.flush();
        }
    }

    /// Input is always interleaved stereo at 48 kHz. Retain both the
    /// fractional sample position and the incomplete SBC frame across writes.
    pub fn pcm(&mut self, stereo: &[i16]) {
        if !self.ready {
            return;
        }
        let Some(cid) = self.media.and_then(|c| self.sig.remote_of(c)) else { return };
        let Some(enc) = self.encoder.as_mut() else { return };
        let per_packet = ((self.mtu - 13) / enc.cfg.frame_len()).min(15);
        let mut frames = Vec::new();
        for pair in stereo.chunks_exact(2) {
            let rate = enc.cfg.rate;
            self.phase += rate;
            if self.phase >= 48000 {
                self.phase -= 48000;
                for ch in 0..2 {
                    let prev = self.previous[ch] as i64;
                    let sample = pair[ch] as i64;
                    self.partial.push((sample + (prev - sample) * self.phase as i64 / rate as i64) as i16);
                }
            }
            self.previous.copy_from_slice(pair);
            if self.partial.len() == enc.samples() * 2 {
                frames.push(enc.frame(&self.partial));
                self.partial.clear();
                if frames.len() == per_packet {
                    self.out.push((cid, avdtp::media_packet(self.seq, self.timestamp, &frames)));
                    self.seq = self.seq.wrapping_add(1);
                    self.timestamp = self.timestamp.wrapping_add((frames.len() * enc.samples()) as u32);
                    frames.clear();
                }
            }
        }
        if !frames.is_empty() {
            self.out.push((cid, avdtp::media_packet(self.seq, self.timestamp, &frames)));
            self.seq = self.seq.wrapping_add(1);
            self.timestamp = self.timestamp.wrapping_add((frames.len() * enc.samples()) as u32);
        }
    }
}
