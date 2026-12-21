#[path = "../../../targets/moto-g-play-2024/speaker_tone.rs"]
mod speaker_tone;

#[test]
fn fogona_trial_tone_starts_and_ends_silently_and_matches_the_feedback_frequency() {
    let samples: Vec<i16> = (0..speaker_tone::FRAMES).map(speaker_tone::sample).collect();
    assert_eq!(samples.first(), Some(&0));
    assert_eq!(samples.last(), Some(&0));
    assert_eq!(samples.iter().map(|v| v.unsigned_abs()).max(), Some(1536));
    let steady = &samples[256..256 + 4800];
    let cycles = steady.windows(2).filter(|pair| pair[0] <= 0 && pair[1] > 0).count();
    assert_eq!(cycles, 75); // 100 ms at 48 kHz
}

#[path = "../../../runtime/open/pcmmix.rs"]
mod pcmmix;

/// The ring Audio plays and a stream writing to it, as the Open Runtime keeps them.
struct Ring {
    frames: Vec<[i16; 2]>,
    written: u32,
    played: u32,
}

struct Stream {
    channels: u32,
    pending: Vec<u8>,
    at: Option<u32>,
}

impl Ring {
    fn new(frames: usize) -> Ring {
        Ring { frames: vec![[0; 2]; frames], written: 0, played: 0 }
    }
    fn write(&mut self, s: &mut Stream, samples: &[i16]) -> usize {
        let bytes: Vec<u8> = samples.iter().flat_map(|v| v.to_le_bytes()).collect();
        pcmmix::write(&mut self.frames, &mut self.written, self.played, &mut s.at, s.channels, &mut s.pending, &bytes)
    }
    /// Audio plays `n` frames.
    fn play(&mut self, n: u32) -> Vec<[i16; 2]> {
        let len = self.frames.len() as u32;
        let out = (0..n.min(self.written - self.played)).map(|k| self.frames[((self.played + k) % len) as usize]).collect();
        self.played += n.min(self.written - self.played);
        out
    }
}

fn stream(channels: u32) -> Stream {
    Stream { channels, pending: Vec::new(), at: None }
}

#[test]
fn a_voice_over_music_is_mixed_into_it_rather_than_queued_after_it() {
    let mut ring = Ring::new(16384);
    let (mut music, mut voice) = (stream(2), stream(1));
    // Music fills the whole ring (it writes as fast as Audio takes frames).
    let tune: Vec<i16> = (0..16384 * 2).map(|k| if k % 2 == 0 { 1000 } else { -1000 }).collect();
    assert_eq!(ring.write(&mut music, &tune), tune.len() * 2);
    assert_eq!(ring.write(&mut music, &[5, 5]), 0, "the ring is full for music");
    ring.play(4800);
    // The agent starts talking: its mono samples join 20 ms after what Audio
    // has played, not after the 240 ms of music still queued.
    let words = vec![300i16; 1920];
    assert_eq!(ring.write(&mut voice, &words), words.len() * 2);
    assert_eq!(ring.written, 16384, "the voice took no frames of its own");
    // Its next chunk follows on without a gap.
    assert_eq!(ring.write(&mut voice, &words), words.len() * 2);
    assert_eq!(voice.at, Some(4800 + 960 + 2 * 1920));
    let heard = ring.play(960 + 2 * 1920 + 10);
    assert!(heard[..960].iter().all(|f| *f == [1000, -1000]), "music alone until the voice joins");
    assert!(heard[960..960 + 2 * 1920].iter().all(|f| *f == [1300, -700]), "music and voice together");
    assert!(heard[960 + 2 * 1920..].iter().all(|f| *f == [1000, -1000]), "music alone after it");
    // Music keeps appending where it left off.
    assert_eq!(music.at, Some(16384));
    assert_eq!(ring.write(&mut music, &[2000; 2 * 4000]), 16000);
    assert_eq!(ring.written, 16384 + 4000);
}

#[test]
fn a_voice_alone_plays_in_order_and_music_joining_it_is_mixed_in() {
    let mut ring = Ring::new(16384);
    let (mut voice, mut music) = (stream(1), stream(2));
    // Alone, a stream simply appends.
    assert_eq!(ring.write(&mut voice, &[100; 4800]), 9600);
    assert_eq!(ring.write(&mut voice, &[200; 4800]), 9600);
    assert_eq!(ring.written, 9600);
    ring.play(2000);
    // Music started while the voice plays joins it 20 ms ahead of Audio and
    // runs on past its end.
    assert_eq!(ring.write(&mut music, &[10; 2 * 10000]), 40000);
    assert_eq!(ring.written, 2000 + 960 + 10000);
    let heard = ring.play(20000);
    assert!(heard[..960].iter().all(|f| *f == [100, 100]));
    assert!(heard[960..2800].iter().all(|f| *f == [110, 110]));
    assert!(heard[2800..7600].iter().all(|f| *f == [210, 210]));
    assert!(heard[7600..].iter().all(|f| *f == [10, 10]));
}

#[test]
fn a_stream_that_fell_behind_rejoins_ahead_of_audio_and_loud_sums_saturate() {
    let mut ring = Ring::new(16384);
    let (mut a, mut b) = (stream(1), stream(1));
    assert_eq!(ring.write(&mut a, &[30000; 100]), 200);
    ring.play(100);
    // `a` ran dry; Audio played everything. With nothing queued it appends.
    assert_eq!(ring.write(&mut b, &[30000; 5000]), 10000);
    assert_eq!(ring.write(&mut a, &[30000; 100]), 200);
    let mixed = pcmmix::soft_mix(30000, 30000);
    assert!(mixed > 30000 && mixed <= i16::MAX, "soft-limited above knee without wrapping");
    assert_eq!(ring.frames[(100 + 960) as usize], [mixed, mixed], "summed, soft-limited, not wrapped");
    assert_eq!(a.at, Some(100 + 960 + 100));
    // Audio dropped the queue (no output): both rejoin at its new place.
    ring.played = ring.written;
    assert_eq!(pcmmix::position(a.at, ring.written, ring.played), ring.written);
    assert_eq!(pcmmix::room(a.at, ring.written, ring.played, 16384), 16384);
}

use crate::btservice::btremote::{media::{Relay, wireless::{self, Link}}, proto as bt};

fn wireless_phone() -> (Vec<u32>, Relay, Link) {
    // The same 29-page allocation and producer/consumer as the supervisor.
    let mut pages = vec![0u32; 29 * 1024];
    let link = unsafe { Link::new(pages.as_mut_ptr()) };
    let mut relay = Relay::new();
    relay.link = Some(link);
    link.publish(8, 2920);
    (pages, relay, link)
}

#[test]
fn audio_takes_only_selected_stereo_at_clock_rate_and_respects_backpressure() {
    let (_pages, mut relay, link) = wireless_phone();
    let tick = || bt::request(bt::TICK, 0, 0, 0);
    let mut window = [0u8; 4096];
    assert_eq!(relay.offer(tick(), 1_000_000, &mut window).arg, 0);
    relay.answer(bt::AUDIO_ACTIVE, 0, 0);
    relay.dispatch(|_, _| {});
    let initial = relay.offer(tick(), 2_000_000, &mut window);
    assert_eq!(initial.key, 9, "publish the default volume once");
    assert_eq!(bt::word(&initial, 0), 2920);
    assert_eq!(initial.arg, 0, "no reads until Audio stops hardware");
    relay.answer(bt::AUDIO_ACTIVE, 0, 0);
    link.acknowledge(link.requested());
    let mut sample = 0i16;
    assert_eq!(link.write(5000, || { sample += 1; [sample, -sample] }), wireless::FRAMES);
    assert_eq!(link.write(1, || panic!("ring is full")), 0);
    let frame = |bytes: &[u8]| [i16::from_le_bytes([bytes[0], bytes[1]]), i16::from_le_bytes([bytes[2], bytes[3]])];
    let a = relay.offer(tick(), 12_000_000, &mut window);
    assert_eq!((a.key, a.arg), (0, 480 * 4));
    assert_eq!(frame(&window), [1, -1]);
    assert_eq!(frame(&window[479 * 4..]), [480, -480]);
    relay.answer(bt::AUDIO_ACTIVE, 80, 0);
    assert_eq!(link.queued(), wireless::FRAMES - 80);
    assert_eq!(link.write(81, || [100, -100]), 80, "only accepted frames retire");
    let b = relay.offer(tick(), 22_000_000, &mut window);
    assert_eq!(b.arg, 880 * 4, "unaccepted tail plus 10 ms");
    assert_eq!(frame(&window), [81, -81]);
    relay.answer(bt::AUDIO_ACTIVE, 0, 0);
    let c = relay.offer(tick(), 1_000_000_000, &mut window);
    assert_eq!(c.arg, bt::AUDIO_FRAMES * 4, "bounded catch-up");
    assert_eq!(frame(&window), [81, -81]);
}

#[test]
fn disconnect_interrupts_before_local_playback_and_fast_rejoin_cannot_resurrect_private_samples() {
    let (_pages, mut relay, link) = wireless_phone();
    relay.answer(bt::AUDIO_ACTIVE, 0, 0);
    relay.dispatch(|_, _| {});
    let old = link.requested();
    link.acknowledge(old);
    link.write(48, || [900, -900]);
    let mut paused = 0;
    relay.answer(0, 0, 0x44);
    relay.dispatch(|code, value| {
        if code == 0 {
            assert_eq!(link.requested(), old, "no fallback before interruption");
            paused = value;
        }
        assert_ne!(code, 0x44, "no stale play on loss");
    });
    assert_eq!(paused, old);
    let discard = link.requested();
    assert_eq!(discard & 3, wireless::DISCARD);
    relay.answer(bt::AUDIO_ACTIVE, 0, 0);
    relay.dispatch(|_, _| {});
    assert_eq!(link.requested(), discard);
    assert_eq!(link.copy(&mut [0; 400], 48), 0);
    link.acknowledge(discard);
    relay.dispatch(|_, _| {});
    assert_ne!(link.requested(), old);
    link.acknowledge(link.requested());
    assert_eq!(link.queued(), 0);
    relay.answer(bt::AUDIO_LOCAL, 0, 0);
    relay.dispatch(|code, _| assert_ne!(code, 0, "deliberate local selection is not link loss"));
    assert_eq!(link.requested() & 3, wireless::LOCAL);
}

#[test]
fn headset_transport_and_volume_follow_the_active_sink_without_feedback() {
    let (_pages, mut relay, link) = wireless_phone();
    let flags = bt::AUDIO_ACTIVE | bt::AUDIO_ABSOLUTE;
    let mut events = Vec::new();
    for op in [0x44, 0x46, 0x4b, 0x4c] {
        relay.answer(flags, 0, op);
        relay.dispatch(|code, _| if code >= 0x40 { events.push(code) });
        relay.dispatch(|code, _| assert!(code < 0x40, "one event per press"));
    }
    assert_eq!(events, [0x44, 0x46, 0x4b, 0x4c]);
    let offer = |r: &mut Relay| r.offer(bt::request(bt::TICK, 0, 0, 0), 0, &mut []).key;
    assert_eq!(offer(&mut relay), 9);
    relay.answer(flags, 0, 0x80 | 100);
    relay.dispatch(|_, _| {});
    assert_eq!(link.remote() & 15, 12);
    link.publish(12, 11626);
    assert_eq!(offer(&mut relay), 0, "do not echo quantized absolute volume");
    relay.answer(flags, 0, 0x42);
    relay.dispatch(|_, _| {});
    assert_eq!(link.remote() & 15, 11);
    link.publish(11, 8231);
    assert_eq!(offer(&mut relay), 12);
    for level in 0..=15 {
        assert_eq!(bt::from_remote(bt::to_remote(level)), level);
    }
    assert_eq!((bt::to_remote(0), bt::to_remote(15)), (0, 127));
}
