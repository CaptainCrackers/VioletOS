//! Exercise the shipped host at its H4 boundary. The peer is a second
//! L2CAP/AVDTP endpoint; the controller deliberately has tiny ACL buffers.
use crate::open::bluetooth::bt::{
    classic::{avdtp::{self, Endpoint, SbcCaps, Session, State}, l2cap::{self, Signalling}},
    host::Host, smp::Method,
};

const ADDR: [u8; 6] = [6, 5, 4, 3, 2, 1];
const KEY: [u8; 16] = [0x56; 16];
const CONNECT: &str = "audio connect 01:02:03:04:05:06/p";
const PEER: &str = "01:02:03:04:05:06/p";

fn event(host: &mut Host, code: u8, data: &[u8]) {
    host.receive(&[&[4, code, data.len() as u8][..], data].concat(), 100);
}

fn command(host: &mut Host, op: u16, ret: &[u8]) -> Vec<u8> {
    let sent = host.out.pop_front().unwrap_or_else(|| panic!("no command {op:x}"));
    let [a, b] = op.to_le_bytes();
    assert_eq!(sent[..3], [1, a, b]);
    if matches!(op, 0x401 | 0x405 | 0x406 | 0x411 | 0x413) {
        event(host, 15, &[0, 1, a, b]);
    } else {
        event(host, 14, &[&[1, a, b, 0][..], ret].concat());
    }
    sent[4..].to_vec()
}

fn start(saved: &[u8]) -> Host {
    let mut host = Host::new();
    host.load(saved);
    assert_eq!(host.open(true, b"settings"), Some(0));
    host.up(0);
    command(&mut host, 0xc01, &[]);
    command(&mut host, 0x2001, &[]);
    command(&mut host, 0x1009, &[1; 6]);
    command(&mut host, 0x1003, &[0, 0, 0, 0, 0, 0, 8, 0]);
    command(&mut host, 0x2002, &[27, 0, 8]);
    command(&mut host, 0xc01, &[]);
    command(&mut host, 0x1005, &[27, 0, 0, 8, 0, 0, 0]);
    command(&mut host, 0xc56, &[]);
    command(&mut host, 0xc45, &[]);
    assert!(host.take(0).unwrap().starts_with("ready "));
    host
}

fn page(host: &mut Host) {
    assert_eq!(command(host, 0x405, &[])[..6], ADDR);
    event(host, 3, &[0, 33, 0, 6, 5, 4, 3, 2, 1, 1, 0]);
    command(host, 0x411, &[]);
    event(host, 0x17, &ADDR);
}

fn prompt(host: &mut Host) {
    host.line_in(0, "audio scan", 0);
    assert!(host.take(0).is_none(), "inquiry has not started");
    command(host, 0x401, &[]);
    assert_eq!(host.take(0).unwrap(), "audio scanning on");
    let mut eir = vec![1, 6, 5, 4, 3, 2, 1, 1, 0, 0x18, 4, 0x24, 0, 0, 0xc0, 5, 9, 66, 117, 100, 115];
    eir.resize(255, 0);
    event(host, 0x2f, &eir);
    event(host, 1, &[0]);
    assert_eq!(host.take(0).unwrap(), format!("audio found {PEER} 42756473"));
    assert_eq!(host.take(0).unwrap(), "audio scanning off");
    host.line_in(0, CONNECT, 100);
    page(host);
    command(host, 0x40c, &ADDR);
    event(host, 0x31, &ADDR);
    command(host, 0x42b, &ADDR);
    event(host, 0x32, &[6, 5, 4, 3, 2, 1, 3, 0, 2]);
    event(host, 0x33, &[6, 5, 4, 3, 2, 1, 12, 0, 0, 0]);
    let ask = host.ask.as_ref().unwrap();
    assert_eq!((ask.name.as_str(), ask.method, ask.digits), ("Buds", Method::JustWorks, None));
    assert!(host.out.is_empty() && !host.audio_active());
}

fn encrypt(host: &mut Host) {
    event(host, 6, &[0, 33, 0]);
    command(host, 0x413, &[]);
    assert!(host.out.is_empty() && !host.audio_active());
    event(host, 8, &[0, 33, 0, 1]);
    assert!(!host.audio_active(), "encryption alone does not select audio");
}

fn acl(host: &mut Host, cid: u16, payload: &[u8]) {
    let mut data = (payload.len() as u16).to_le_bytes().to_vec();
    data.extend_from_slice(&cid.to_le_bytes());
    data.extend_from_slice(payload);
    for (i, part) in data.chunks(7).enumerate() {
        host.receive(&[&[2, 33, if i == 0 { 32 } else { 16 }, part.len() as u8, 0][..], part].concat(), 100);
    }
}

fn stream(host: &mut Host) {
    let mut sig = Signalling::new(&[l2cap::PSM_AVDTP, l2cap::PSM_AVCTP]);
    let mut sink = Session::new(vec![Endpoint {
        seid: 3, sink: true, caps: SbcCaps::ALL, state: State::Idle, config: None, peer: 0,
    }]);
    for _ in 0..32 {
        let Some(p) = host.out.pop_front() else { break };
        assert_eq!(p[0], 2);
        let cid = u16::from_le_bytes([p[7], p[8]]);
        if cid == 1 {
            sig.receive(&p[9..]);
            for answer in sig.out.drain(..) { acl(host, cid, &answer); }
        } else if cid == 0x40 {
            sink.receive(&p[9..]);
            for answer in sink.out.drain(..) { acl(host, sig.remote_of(cid).unwrap(), &answer); }
        }
    }
    assert_eq!(sink.endpoints[0].state, State::Streaming);
    assert!(host.audio_active());
}

#[test]
fn classic_audio_needs_confirmation_and_encryption_then_an_acknowledged_start() {
    let mut host = start(&[]);
    host.line_in(0, "trace on", 0);
    host.take(0);
    prompt(&mut host);
    host.answer(33, true);
    command(&mut host, 0x42c, &ADDR);
    event(&mut host, 0x36, &[0, 6, 5, 4, 3, 2, 1]);
    event(&mut host, 0x18, &[&ADDR[..], &KEY, &[4]].concat());
    assert!(!host.dirty && !host.audio_active());
    assert!(!host.log.join(" ").contains(&"56".repeat(16)));
    encrypt(&mut host);
    assert!(host.dirty);
    assert_eq!(host.take(0).unwrap(), format!("audio connecting {PEER}"));
    assert_eq!(host.take(0).unwrap(), format!("audio paired {PEER}"));
    assert_eq!(host.take(0).unwrap(), format!("audio bond {PEER} 42756473"));
    assert!(host.take(0).is_none());
    stream(&mut host);
    assert_eq!(host.take(0).unwrap(), format!("audio connected {PEER}"));
    assert_eq!(host.take(0).unwrap(), format!("audio active {PEER}"));
    host.close(0);
    assert!(host.needed() && host.audio_active());
    host.open(true, b"settings");
    host.take(0);
    host.line_in(0, "audio status", 100);
    assert_eq!(host.take(0).unwrap(), format!("audio bond {PEER} 42756473"));
    assert_eq!(host.take(0).unwrap(), format!("audio active {PEER}"));
    host.line_in(0, "audio select speaker", 100);
    assert!(host.audio_local() && !host.audio_active());
    assert_eq!(host.audio_pcm(&[1; 256]), 0);
    host.line_in(0, "audio select headphones", 100);
    assert_eq!(host.audio_pcm(&[1; 256]), 128);
    let mut pdu = Vec::new();
    for (i, packet) in host.out.drain(..).enumerate() {
        assert_eq!(packet[2], if i == 0 { 32 } else { 16 });
        assert!(packet.len() <= 32);
        pdu.extend_from_slice(&packet[5..]);
    }
    let (_, _, frames) = avdtp::media_frames(&pdu[4..]).unwrap();
    assert_eq!(frames[0].cfg.channels(), 2);
    let saved = host.save();
    event(&mut host, 5, &[0, 33, 0, 8]);
    assert!(!host.audio_active() && !host.audio_local());
    host.tick(2099);
    assert!(host.out.is_empty());
    host.tick(2100);
    assert!(!host.out.is_empty(), "bounded reconnect after an unexpected drop");

    let mut host = start(&saved);
    host.tick(101);
    page(&mut host);
    assert_eq!(command(&mut host, 0x40b, &ADDR)[6..], KEY);
    encrypt(&mut host);
    stream(&mut host);
    assert!(host.ask.is_none());
    acl(&mut host, 0x40, &[0x60, avdtp::SUSPEND, 4]);
    assert!(!host.audio_active());
    host.out.clear();
    acl(&mut host, 0x42, &[0x70, 0x11, 0x0e, 0, 0x48, 0x7c, 0x44, 0]);
    assert_eq!(host.audio_key(), None, "Play waits for the private route");
    let restart = host.out.iter().find(|p| p[7] == 0x40 && p[10] == avdtp::START).unwrap()[9];
    host.out.clear();
    acl(&mut host, 0x40, &[restart | 2, avdtp::START]);
    assert!(host.audio_active());
    assert_eq!(host.audio_key(), Some(0x44));
    assert_eq!(host.audio_key(), None);
    host.line_in(0, "audio disconnect", 200);
    command(&mut host, 0x406, &[]);
    event(&mut host, 5, &[0, 33, 0, 0x16]);
    host.tick(60_000);
    assert!(host.out.is_empty(), "explicit disconnect stays disconnected");
    host.line_in(0, &format!("audio forget {PEER}"), 60_000);
    assert_eq!(host.save(), b"violet-bt 1\n");
}

#[test]
fn classic_keys_are_private_and_unconfirmed_keys_never_stick() {
    let mut host = start(&[]);
    let c = host.open(false, b"app").unwrap();
    host.take(c);
    host.line_in(c, CONNECT, 0);
    assert!(host.take(c).unwrap().starts_with("error") && host.out.is_empty());
    prompt(&mut host);
    host.answer(33, false);
    command(&mut host, 0x42d, &ADDR);
    command(&mut host, 0x406, &[]);
    event(&mut host, 0x18, &[&ADDR[..], &KEY, &[4]].concat());
    assert!(host.ask.is_none() && host.take(c).is_none());
    assert_eq!(host.save(), b"violet-bt 1\n");
    let mut host = start(&[]);
    prompt(&mut host);
    host.tick(30_101);
    assert!(host.ask.is_none() && !host.audio_active());
    assert_eq!(host.save(), b"violet-bt 1\n");
}

#[test]
fn le_scan_is_independent_and_does_not_claim_to_run_on_a_refusal() {
    let mut host = start(&[]);
    let app = host.open(false, b"light").unwrap();
    host.take(app);
    host.line_in(app, "scan on", 100);
    command(&mut host, 0x200b, &[]);
    assert!(host.take(app).is_none());
    assert_eq!(host.out.pop_front().unwrap()[..3], [1, 0x0c, 0x20]);
    event(&mut host, 14, &[1, 0x0c, 0x20, 0x0c]);
    assert_eq!(host.take(app).unwrap(), "scanning off");
    assert_eq!(host.take(app).unwrap(), "error scan 0c");
    host.line_in(app, "scan on", 100);
    command(&mut host, 0x200b, &[]);
    command(&mut host, 0x200c, &[]);
    assert_eq!(host.take(app).unwrap(), "scanning on");
    prompt(&mut host);
    event(&mut host, 0x3e, &[2, 1, 0, 0, 6, 5, 4, 3, 2, 1, 3, 2, 9, 65, 0xec]);
    assert_eq!(host.take(app).unwrap(), format!("adv {PEER} -20 0 020941"));
    assert!(host.ask.is_some() && host.out.is_empty());
}

#[test]
fn malformed_or_unmatched_configuration_cannot_activate_a_channel() {
    use l2cap::Event;
    let mut ch = Signalling::new(&[]);
    assert_eq!(ch.connect(l2cap::PSM_AVDTP), 0x40);
    ch.out.clear();
    // Pending retains id 1. An unrelated refusal, a zero CID, and a
    // truncated compound tail do not complete or close the request.
    for data in [
        &[3, 1, 8, 0, 0, 0, 64, 0, 1, 0, 1, 0][..],
        &[3, 2, 8, 0, 0, 0, 64, 0, 2, 0, 0, 0],
        &[3, 1, 8, 0, 0, 0, 64, 0, 0, 0, 0, 0],
        &[3, 1, 8, 0, 72, 0, 64, 0, 0, 0, 0, 0, 4],
    ] {
        assert!(ch.receive(data).is_empty() && ch.out.is_empty());
    }
    // Connection Response + peer Configure with a sub-minimum MTU.
    ch.receive(&[3, 1, 8, 0, 72, 0, 64, 0, 0, 0, 0, 0, 4, 7, 8, 0, 64, 0, 0, 0, 1, 2, 47, 0]);
    assert_eq!(&ch.out[0][..2], &[4, 2]);
    assert_eq!(ch.out[1][8], 1, "unacceptable parameters");
    ch.out.clear();
    // Truncated TLV and a wrong transaction identifier.
    assert!(ch.receive(&[4, 8, 7, 0, 64, 0, 0, 0, 1, 2, 120]).is_empty());
    assert_eq!(ch.out.pop().unwrap()[8], 2);
    assert!(ch.receive(&[5, 9, 6, 0, 64, 0, 0, 0, 0, 0]).is_empty());
    // Pending followed by a continuation on each side. Neither opens.
    assert!(ch.receive(&[5, 2, 6, 0, 64, 0, 0, 0, 4, 0]).is_empty());
    assert!(ch.receive(&[5, 2, 6, 0, 64, 0, 1, 0, 0, 0]).is_empty());
    assert_eq!(ch.out.pop().unwrap(), [4, 3, 4, 0, 72, 0, 0, 0]);
    assert!(ch.receive(&[4, 9, 8, 0, 64, 0, 1, 0, 1, 2, 220, 0]).is_empty());
    assert_eq!(ch.out.pop().unwrap(), [5, 9, 6, 0, 72, 0, 1, 0, 0, 0]);
    assert!(ch.receive(&[5, 3, 6, 0, 64, 0, 0, 0, 0, 0]).is_empty());
    assert_eq!(ch.receive(&[4, 10, 4, 0, 64, 0, 0, 0]), [
        Event::Open { local: 64, remote: 72, psm: l2cap::PSM_AVDTP, mtu: 220 }
    ]);
    assert!(ch.receive(&[7, 10, 4, 0, 72, 0, 64, 0]).is_empty());
    assert_eq!(ch.remote_of(64), Some(72));
}

#[test]
fn controller_failure_during_setup_and_reset_during_pairing_fail_closed() {
    let mut h = Host::new();
    h.open(true, b"settings");
    h.up(0);
    command(&mut h, 0xc01, &[]);
    command(&mut h, 0x2001, &[]);
    command(&mut h, 0x1009, &[1; 6]);
    command(&mut h, 0x1003, &[0, 0, 0, 0, 0, 0, 8, 0]);
    command(&mut h, 0x2002, &[27, 0, 8]);
    h.take(0);
    h.line_in(0, CONNECT, 100);
    command(&mut h, 0xc01, &[]);
    // The mux turns an unanswered Read Buffer Size into status 0x1f.
    assert_eq!(&h.out.pop_front().unwrap()[..3], &[1, 5, 0x10]);
    event(&mut h, 14, &[1, 5, 0x10, 0x1f]);
    assert!(h.out.is_empty(), "never page after refused setup");
    assert_eq!(h.take(0).unwrap(), format!("audio connecting {PEER}"));
    assert_eq!(h.take(0).unwrap(), format!("audio failed {PEER} buffers"));
    assert_eq!(h.take(0).unwrap(), "audio unavailable buffers");
    h.line_in(0, "scan on", 100);
    command(&mut h, 0x200b, &[]);
    command(&mut h, 0x200c, &[]);
    assert_eq!(h.take(0).unwrap(), "scanning on");
    let mut h = start(&[]);
    prompt(&mut h);
    event(&mut h, 0x10, &[0]);
    h.answer(33, true);
    assert!(h.ask.is_none() && !h.audio_active() && h.out.is_empty());
    assert_eq!(h.save(), b"violet-bt 1\n");
}
