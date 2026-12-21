//! Classic Bluetooth profiles (services/bluetooth/classic), host-tested
//! only: L2CAP channels opened and configured, AVDTP stream set-up and A2DP
//! media with SBC between a source and a sink, RFCOMM framing checked
//! against TS 07.10's FCS and opened in both roles, and HFP's service level
//! connection traced against HFP 1.8 section 4.2.1. Each exchange runs two
//! independent instances against each other; where a specification gives
//! bytes or text, the test checks them.
use crate::classic::avdtp::{self, Endpoint, Event as Av, SbcCaps, Session, State};
use crate::classic::hfp::{Gateway, HandsFree};
use crate::classic::l2cap::{Event as L2, Signalling, PSM_AVDTP, PSM_RFCOMM};
use crate::classic::rfcomm::{self, Event as Rf};
use crate::classic::sbc::{self, Config, Encoder, Mode};

/// Two signalling channels exchange C-frames until both are quiet.
fn exchange(a: &mut Signalling, b: &mut Signalling) -> (Vec<L2>, Vec<L2>) {
    let (mut ea, mut eb) = (Vec::new(), Vec::new());
    for _ in 0..20 {
        let (fa, fb): (Vec<_>, Vec<_>) = (a.out.drain(..).collect(), b.out.drain(..).collect());
        if fa.is_empty() && fb.is_empty() {
            break;
        }
        for f in fa {
            eb.extend(b.receive(&f));
        }
        for f in fb {
            ea.extend(a.receive(&f));
        }
    }
    (ea, eb)
}

#[test]
fn l2cap_channels_open_configure_and_close() {
    let mut phone = Signalling::new(&[]);
    let mut headset = Signalling::new(&[PSM_AVDTP]);
    let local = phone.connect(PSM_AVDTP);
    // The request is a Connection Request for PSM 0x0019 with our CID.
    assert_eq!(phone.out[0], vec![0x02, 1, 4, 0, 0x19, 0, local as u8, 0]);
    let (ep, eh) = exchange(&mut phone, &mut headset);
    let L2::Open { remote, mtu, .. } = ep[0] else { panic!("{ep:?}") };
    assert_eq!((ep.len(), eh.len()), (1, 1));
    assert_eq!(mtu, crate::classic::l2cap::MTU);
    assert_eq!(headset.local_of(local), Some(remote));
    // A PSM nobody serves is refused.
    phone.connect(PSM_RFCOMM);
    let (ep, eh) = exchange(&mut phone, &mut headset);
    assert!(matches!(ep[0], L2::Closed { .. }) && eh == [L2::Refused { psm: PSM_RFCOMM }]);
    phone.disconnect(local);
    let (ep, eh) = exchange(&mut phone, &mut headset);
    assert_eq!((ep, eh.len()), (vec![L2::Closed { local }], 1));
    // An unknown command is rejected, malformed frames are ignored.
    assert!(headset.receive(&[0x40, 9, 0, 0]).is_empty());
    assert_eq!(headset.out.pop(), Some(vec![0x01, 9, 2, 0, 0, 0]));
    assert!(headset.receive(&[0x02, 1, 9, 0, 0]).is_empty());
}

fn av_exchange(a: &mut Session, b: &mut Session) -> (Vec<Av>, Vec<Av>) {
    let (mut ea, mut eb) = (Vec::new(), Vec::new());
    for _ in 0..20 {
        let (fa, fb): (Vec<_>, Vec<_>) = (a.out.drain(..).collect(), b.out.drain(..).collect());
        if fa.is_empty() && fb.is_empty() {
            break;
        }
        for m in fa {
            eb.extend(b.receive(&m));
        }
        for m in fb {
            ea.extend(a.receive(&m));
        }
    }
    (ea, eb)
}

#[test]
fn a2dp_sets_up_a_stream_and_carries_sbc() {
    // The phone: an SBC source. A speaker: a sink taking 44.1 kHz only, bitpool up to 35.
    let source = Endpoint { seid: 1, sink: false, caps: SbcCaps::ALL, state: State::Idle, config: None, peer: 0 };
    let speaker_caps = SbcCaps { freq: 0x2, max_bitpool: 35, ..SbcCaps::ALL };
    let sink = Endpoint { seid: 3, sink: true, caps: speaker_caps, state: State::Idle, config: None, peer: 0 };
    let mut phone = Session::new(vec![source]);
    let mut speaker = Session::new(vec![sink]);
    phone.stream();
    // Discover is label 1, signal 1, no parameters.
    assert_eq!(phone.out[0], vec![0x10, avdtp::DISCOVER]);
    let (ep, es) = av_exchange(&mut phone, &mut speaker);
    let want = SbcCaps { freq: 0x2, mode: 0x1, blocks: 0x1, subbands: 0x1, alloc: 0x1, min_bitpool: 2, max_bitpool: 35 };
    assert_eq!(ep, vec![Av::Configured { seid: 1, config: want }, Av::Opened { seid: 1 }]);
    assert_eq!(es, vec![Av::Configured { seid: 3, config: want }, Av::Opened { seid: 3 }]);
    assert_eq!(phone.remote, vec![(3, true, false)]);
    // The media channel is up: start.
    phone.start();
    let (ep, es) = av_exchange(&mut phone, &mut speaker);
    assert_eq!((ep, es), (vec![Av::Started { seid: 1 }], vec![Av::Started { seid: 3 }]));
    // Media: SBC frames in RTP, as configured (44.1 kHz, joint stereo, 16 blocks, 8 subbands, bitpool 35).
    let cfg = want.config().unwrap();
    assert_eq!(cfg, Config { rate: 44100, blocks: 16, mode: Mode::Joint, snr: false, subbands: 8, bitpool: 35 });
    let mut enc = Encoder::new(cfg);
    let pcm: Vec<i16> = (0..enc.samples() * 2).map(|i| ((i as f32 * 0.07).sin() * 9000.0) as i16).collect();
    let frames: Vec<Vec<u8>> = (0..5).map(|_| enc.frame(&pcm)).collect();
    let packet = avdtp::media_packet(7, 640, &frames);
    let (seq, ts, got) = avdtp::media_frames(&packet).unwrap();
    assert_eq!((seq, ts, got.len()), (7, 640, 5));
    assert!(got.iter().all(|f| f.cfg == cfg && f.len == cfg.frame_len()));
    // A command in the wrong state is rejected; a second configuration of a busy endpoint too.
    let mut s = Session::new(vec![Endpoint { seid: 3, sink: true, caps: SbcCaps::ALL, state: State::Idle, config: None, peer: 0 }]);
    s.receive(&[0x50, avdtp::START, 3 << 2]);
    assert_eq!(s.out.pop(), Some(vec![0x53, avdtp::START, 3 << 2, avdtp::BAD_STATE]));
    s.receive(&[0x60, avdtp::GET_CAPABILITIES, 9 << 2]);
    assert_eq!(s.out.pop(), Some(vec![0x63, avdtp::GET_CAPABILITIES, avdtp::BAD_ACP_SEID]));
    // A configuration with two sampling frequencies at once is not one.
    let bad = SbcCaps { freq: 0x3, ..want };
    let mut m = vec![0x70, avdtp::SET_CONFIGURATION, 3 << 2, 1 << 2, 1, 0, 7, 6, 0, 0];
    m.extend_from_slice(&bad.bytes());
    s.receive(&m);
    assert_eq!(s.out.pop(), Some(vec![0x73, avdtp::SET_CONFIGURATION, 7, avdtp::UNSUPPORTED_CONFIGURATION]));
    // Closing returns the stream to idle.
    phone.out.push(vec![0x80, avdtp::CLOSE, 3 << 2]);
    let (_, es) = av_exchange(&mut phone, &mut speaker);
    assert_eq!(es, vec![Av::Closed { seid: 3 }]);
    assert_eq!(speaker.endpoints[0].state, State::Idle);
}

#[test]
fn sbc_frames_follow_the_specification_and_survive_a_round_trip() {
    // The CRC: x^8 + x^4 + x^3 + x^2 + 1 from 0x0F (A2DP 12.6.1). Zero bits give the initial value.
    assert_eq!(sbc::crc8(&[], 0), 0x0f);
    // Frame length (A2DP 12.9): mono, 4 subbands, 8 blocks, bitpool 10 = 4 + 2 + 10.
    let c = Config { rate: 16000, blocks: 8, mode: Mode::Mono, snr: true, subbands: 4, bitpool: 10 };
    assert_eq!(c.frame_len(), 16);
    let joint = Config { rate: 48000, blocks: 16, mode: Mode::Joint, snr: false, subbands: 8, bitpool: 51 };
    assert_eq!(joint.frame_len(), 4 + 8 + (8 + 16 * 51 + 7) / 8);
    // Bit allocation spends exactly the bitpool (when the scale factors allow it).
    let sf = vec![[8u8, 9, 7, 6, 5, 4, 3, 2], [7, 7, 6, 5, 4, 3, 2, 1]];
    let bits = sbc::allocate(&Config { mode: Mode::Stereo, ..joint }, &sf);
    assert_eq!(bits.iter().flatten().map(|&b| b as u32).sum::<u32>(), 51);
    // Encode a tone, parse every frame (CRC checked), decode, compare.
    for cfg in [joint, Config { rate: 44100, blocks: 16, mode: Mode::Stereo, snr: false, subbands: 8, bitpool: 53 }, c] {
        let mut enc = Encoder::new(cfg);
        let n = enc.samples();
        let ch = cfg.channels();
        let mut dec = sbc::Decoder::new(cfg.subbands);
        let (mut input, mut output) = (Vec::new(), Vec::new());
        for f in 0..60 {
            let pcm: Vec<i16> = (0..n * ch).map(|i| {
                let t = (f * n + i / ch) as f32 / cfg.rate as f32;
                ((2.0 * std::f32::consts::PI * 700.0 * t).sin() * 10000.0) as i16
            }).collect();
            input.extend(pcm.iter().step_by(ch).map(|&v| v as f32));
            let bytes = enc.frame(&pcm);
            assert_eq!(bytes.len(), cfg.frame_len());
            let frame = sbc::parse(&bytes).expect("a frame that parses");
            assert_eq!(frame.cfg, cfg);
            output.extend(dec.decode(&frame).iter().step_by(ch).copied());
            // One flipped bit in the header or scale factors fails the CRC.
            let mut bad = bytes.clone();
            bad[4] ^= 0x10;
            assert!(sbc::parse(&bad).is_none());
        }
        // The filter bank's delay and gain, then the signal back within the codec's noise.
        let (snr, gain) = (0..300).map(|d| {
            let (mut ab, mut bb) = (0f64, 0f64);
            for i in input.len() / 4..input.len() - 400 {
                ab += input[i] as f64 * output[i + d] as f64;
                bb += (output[i + d] as f64).powi(2);
            }
            let g = ab / bb.max(1.0);
            let (mut s, mut e) = (0f64, 0f64);
            for i in input.len() / 4..input.len() - 400 {
                s += (input[i] as f64).powi(2);
                e += (input[i] as f64 - g * output[i + d] as f64).powi(2);
            }
            (10.0 * (s / e).log10(), g)
        }).fold((f64::MIN, 0.0), |a, b| if b.0 > a.0 { b } else { a });
        assert!((0.8..1.25).contains(&gain), "{cfg:?}: gain {gain}");
        // Bitpool 10 on 4 subbands is a low rate; the others are A2DP's high-quality settings.
        assert!(snr > if cfg.bitpool < 20 { 12.0 } else { 40.0 }, "{cfg:?}: {snr} dB");
    }
}

#[test]
fn rfcomm_frames_have_ts_07_10_check_sequences() {
    // The well-known frames of a connection's start (TS 07.10; every
    // Bluetooth trace has them): SABM and UA on DLCI 0, DISC.
    assert_eq!(rfcomm::frame(0, true, rfcomm::SABM | 0x10, &[]), vec![0x03, 0x3f, 0x01, 0x1c]);
    assert_eq!(rfcomm::frame(0, true, rfcomm::UA | 0x10, &[]), vec![0x03, 0x73, 0x01, 0xd7]);
    assert_eq!(rfcomm::frame(0, true, rfcomm::DISC | 0x10, &[]), vec![0x03, 0x53, 0x01, 0xfd]);
    // UIH covers only the address and control; a long frame takes two length bytes.
    let long = rfcomm::frame(2, true, rfcomm::UIH, &[0x41; 200]);
    assert_eq!((long[2], long[3], long.len()), ((200u16 << 1) as u8, (200u16 >> 7) as u8, 205));
    assert_eq!(rfcomm::parse(&long).unwrap().3.len(), 200);
    let mut bad = long.clone();
    bad[1] ^= 1;
    assert!(rfcomm::parse(&bad).is_none());
}

fn rf_exchange(a: &mut rfcomm::Session, b: &mut rfcomm::Session) -> (Vec<Rf>, Vec<Rf>) {
    let (mut ea, mut eb) = (Vec::new(), Vec::new());
    for _ in 0..30 {
        let (fa, fb): (Vec<_>, Vec<_>) = (a.out.drain(..).collect(), b.out.drain(..).collect());
        if fa.is_empty() && fb.is_empty() {
            break;
        }
        for f in fa {
            eb.extend(b.receive(&f));
        }
        for f in fb {
            ea.extend(a.receive(&f));
        }
    }
    (ea, eb)
}

/// A headset (hands-free) opens RFCOMM to the phone's gateway and they set
/// up the service level connection; the gateway then reports the battery.
#[test]
fn hfp_service_level_connection_over_rfcomm() {
    let mut headset = rfcomm::Session::new(true);
    let mut phone = rfcomm::Session::new(false);
    headset.open(3);
    let (eh, ep) = rf_exchange(&mut headset, &mut phone);
    assert_eq!((eh, ep), (vec![Rf::Open(6)], vec![Rf::Open(6)]));
    let (mut hf, mut ag) = (HandsFree::new(), Gateway::new());
    let mut transcript = Vec::new();
    let mut to_ag = hf.start();
    for _ in 0..10 {
        if to_ag.is_empty() {
            break;
        }
        transcript.push(String::from_utf8_lossy(&to_ag).trim().to_string());
        assert!(headset.send(6, &to_ag));
        let (_, ep) = rf_exchange(&mut headset, &mut phone);
        let cmd: Vec<u8> = ep.iter().flat_map(|e| match e { Rf::Data(6, d) => d.clone(), _ => Vec::new() }).collect();
        let answer = ag.receive(&cmd);
        phone.send(6, &answer);
        let (eh, _) = rf_exchange(&mut headset, &mut phone);
        let reply: Vec<u8> = eh.iter().flat_map(|e| match e { Rf::Data(6, d) => d.clone(), _ => Vec::new() }).collect();
        to_ag = hf.receive(&reply);
    }
    // HFP 1.8 4.2.1.1-4.2.1.3, with codec negotiation and three-way calling on both sides.
    assert_eq!(transcript, ["AT+BRSF=130", "AT+BAC=1,2", "AT+CIND=?", "AT+CIND?", "AT+CMER=3,0,0,1", "AT+CHLD=?"]);
    assert!(hf.slc && ag.slc);
    assert_eq!(hf.ag_features, Some(crate::classic::hfp::AG_FEATURES));
    assert_eq!(hf.indicators, ["service", "call", "callsetup", "callheld", "signal", "roam", "battchg"]);
    assert_eq!(hf.values, [0, 0, 0, 0, 0, 0, 5]);
    assert_eq!(ag.codecs, [1, 2]);
    // The gateway's exact answers.
    let mut g = Gateway::new();
    assert_eq!(g.receive(b"AT+CIND=?\r"), b"\r\n+CIND: (\"service\",(0,1)),(\"call\",(0,1)),(\"callsetup\",(0-3)),(\"callheld\",(0-2)),(\"signal\",(0-5)),(\"roam\",(0,1)),(\"battchg\",(0-5))\r\n\r\nOK\r\n");
    assert_eq!(g.receive(b"AT+FOO\r"), b"\r\nERROR\r\n");
    assert!(g.indicate(7, 3).is_empty(), "no +CIEV before AT+CMER");
    // The battery drops: +CIEV: 7,3 reaches the headset.
    let update = ag.indicate(7, 3);
    assert_eq!(update, b"\r\n+CIEV: 7,3\r\n");
    phone.send(6, &update);
    let (eh, _) = rf_exchange(&mut headset, &mut phone);
    let Rf::Data(_, d) = &eh[0] else { panic!() };
    hf.receive(d);
    assert_eq!(hf.updates, [(7, 3)]);
    // The headset leaves: DISC on the multiplexer closes the channel.
    headset.out.push(rfcomm::frame(0, true, rfcomm::DISC | 0x10, &[]));
    let (_, ep) = rf_exchange(&mut headset, &mut phone);
    assert_eq!(ep, [Rf::Closed(6)]);
}

/// An independent endpoint, with its own CID namespace, AAC listed first,
/// and no room for more than a few SBC frames per media packet.
#[test]
fn source_negotiates_stereo_and_tracks_the_sample_clock() {
    use crate::classic::{l2cap, source::Source};
    for (freq, rate) in [(1, 48000), (2, 44100)] {
        let mut src = Source::new();
        let mut peer = Signalling::new(&[PSM_AVDTP, l2cap::PSM_AVCTP]);
        peer.connect(0x01);
        peer.out.clear();
        let mut sink = Session::new(vec![Endpoint {
            seid: 4, sink: true, caps: SbcCaps { freq, ..SbcCaps::ALL },
            state: State::Idle, config: None, peer: 0,
        }]);
        let (mut signal, mut media, mut control) = (0, 0, 0);
        src.volume(50);
        let mut transactions = Vec::new();
        for _ in 0..30 {
            if src.out.is_empty() { break; }
            for (cid, p) in std::mem::take(&mut src.out) {
                if cid == 1 {
                    for e in peer.receive(&p) {
                        if let L2::Open { local, psm, .. } = e {
                            if psm == l2cap::PSM_AVCTP { control = local; }
                            else if signal == 0 { signal = local; }
                            else { media = local; }
                        }
                    }
                    for mut answer in peer.out.drain(..) {
                        if answer[0] == 4 {
                            answer[10..12].copy_from_slice(&360u16.to_le_bytes());
                        }
                        src.receive(1, &answer);
                    }
                } else if cid == signal {
                    let other = peer.remote_of(cid).unwrap();
                    if p[1] == avdtp::DISCOVER {
                        src.receive(other, &[p[0] | 2, 1, 12, 8, 16, 8]);
                    } else if p[1] == avdtp::GET_CAPABILITIES && p[2] == 12 {
                        src.receive(other, &[p[0] | 2, 2, 1, 0, 7, 2, 0, 2]);
                    } else {
                        if p[1] == avdtp::START {
                            assert!(!src.ready && media != 0);
                        }
                        sink.receive(&p);
                        for a in sink.out.drain(..) { src.receive(other, &a); }
                    }
                } else {
                    assert_eq!(cid, control);
                    transactions.push(p);
                }
            }
        }
        assert!(src.ready && !src.failed);
        assert_eq!(transactions.iter().map(|p| p[9]).collect::<Vec<_>>(), [0x31, 0x50]);
        assert_eq!(transactions[1][13], 50);
        let other = peer.remote_of(control).unwrap();
        let mut accepted = transactions[1].clone();
        accepted[0] |= 2;
        accepted[3] = 9;
        src.receive(other, &accepted);
        assert!(src.absolute && src.remote_volume.is_none());
        let changed = [transactions[0][0] | 2, 0x11, 0x0e, 13, 0x48, 0, 0, 0x19, 0x58, 0x31, 0, 0, 2, 13, 25];
        src.receive(other, &changed);
        assert_eq!(src.remote_volume.take(), Some(25));
        assert_eq!(src.out.pop().unwrap().1[9], 0x31, "subscribe again after Changed");
        src.receive(other, &changed);
        assert!(src.remote_volume.is_none(), "a stale notification cannot reset volume");
        for key in [0x44, 0x46, 0x4b, 0x4c, 0x41, 0x42, 0x31] {
            for op in [key, key, key | 128] {
                src.receive(other, &[0x70, 0x11, 0x0e, 0, 0x48, 0x7c, op, 0]);
                let (cid, p) = src.out.pop().unwrap();
                assert_eq!((cid, p[0], p[3], p[6]), (control, 0x72, if key == 0x31 {8} else {9}, op));
            }
        }
        assert_eq!(src.controls, [0x44, 0x46, 0x4b, 0x4c, 0x41, 0x42]);
        let mut frames = 0;
        let mut sequence = 0;
        for input in vec![500i16; 9600].chunks(958) {
            src.pcm(input);
            for (cid, packet) in src.out.drain(..) {
                assert!(cid == media && packet.len() <= 360);
                let (seq, ts, decoded) = avdtp::media_frames(&packet).unwrap();
                assert_eq!((seq, ts), (sequence, frames * 128));
                assert!(decoded.iter().all(|f| f.cfg.rate == rate && f.cfg.channels() == 2));
                frames += decoded.len() as u32;
                sequence += 1;
            }
        }
        assert_eq!(frames, rate / 10 / 128);
        src.receive(peer.remote_of(signal).unwrap(), &[0x90, avdtp::SUSPEND, 4]);
        assert!(!src.ready);
        src.out.clear();
        src.pcm(&[0; 512]);
        assert!(src.out.is_empty());
        src.resume();
        assert_eq!(src.out.pop().unwrap().1[1], avdtp::START);
    }
}
