//! Concrete scenarios run against the same model. The model's assertions
//! fire on any policy violation, so each test also checks the policy.
use crate::model::*;
use crate::protocol::*;
use crate::router::*;

fn start() -> (Runtime, World) {
    let mut w = World::empty();
    let inv = (1 << STORAGE_LANE)
        | (1 << RADIO_LANE)
        | (1 << POWER_LANE)
        | (1 << AUDIO_COMPONENT)
        | (1 << OPEN_COMPONENT)
        | (1 << FILES_COMPONENT);
    let rt = Runtime::start(inv, &mut w);
    assert!(invariant(&rt, &w));
    (rt, w)
}
fn send(rt: &mut Runtime, w: &mut World, who: u32, op: u32, key: u32, value: u32) {
    w.begin(who, rt);
    rt.handle(who, Message::new(op, key, value), w);
    assert_eq!(w.replies, 1);
    assert!(invariant(rt, w));
}
fn tap() -> Message {
    let mut m = Message::result(100);
    m.arg = 200;
    m.key = 1; // finger down
    m
}

/// Before this change, a tap sampled for the launcher could be handed to the
/// stopwatch if focus switched while the sample was in flight.
#[test]
fn touch_sampled_for_one_app_is_not_delivered_to_the_next() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, LAUNCHER, SUBSCRIBE, CONTACT, 0);
    let stream = rt.clients[LAUNCHER as usize].streams[0].id;
    send(&mut rt, &mut w, LAUNCHER, POLL, 0, stream);
    assert_eq!(w.cell(TOUCH_LANE, CONTACT_CELL).state, 1);
    w.complete(TOUCH_LANE, CONTACT_CELL, &rt);
    send(&mut rt, &mut w, LAUNCHER, EXECUTE, OPEN, WATCH);
    assert_eq!(rt.focus, WATCH);

    send(&mut rt, &mut w, WATCH, SUBSCRIBE, CONTACT, 0);
    let stream = rt.clients[WATCH as usize].streams[0].id;
    w.next = tap();
    send(&mut rt, &mut w, WATCH, POLL, 0, stream);
    // The stale sample was discarded and a fresh one requested.
    assert_eq!(w.cell(TOUCH_LANE, CONTACT_CELL).state, 1);
    assert_eq!(w.cell(TOUCH_LANE, CONTACT_CELL).owner, WATCH);
    w.complete(TOUCH_LANE, CONTACT_CELL, &rt);
    send(&mut rt, &mut w, WATCH, POLL, 0, stream);
    assert!(rt.held, "the stopwatch received its own tap");
}

#[test]
fn background_app_cannot_present() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, WATCH, EXECUTE, PRESENT, 400);
    assert_eq!(w.cell(DISPLAY_LANE, WATCH).state, 0);
}

#[test]
fn present_queued_before_a_focus_change_is_dropped() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, LAUNCHER, EXECUTE, OPEN, WATCH);
    send(&mut rt, &mut w, WATCH, EXECUTE, PRESENT, 400);
    assert_eq!(w.cell(DISPLAY_LANE, WATCH).state, 1);
    send(&mut rt, &mut w, WATCH, EXECUTE, OPEN, LAUNCHER);
    assert!(!w.complete(DISPLAY_LANE, WATCH, &rt), "stale present reached the screen");
}

#[test]
fn present_queued_in_a_previous_focus_interval_is_dropped() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, LAUNCHER, EXECUTE, PRESENT, 400);
    let queued = w.cell(DISPLAY_LANE, LAUNCHER);
    assert_eq!(queued.state, 1);
    assert_eq!(queued.presentation, rt.presentation);

    send(&mut rt, &mut w, LAUNCHER, EXECUTE, OPEN, WATCH);
    send(&mut rt, &mut w, WATCH, EXECUTE, OPEN, LAUNCHER);
    assert_eq!(rt.presenter(), LAUNCHER);
    assert!(!w.complete(DISPLAY_LANE, LAUNCHER, &rt), "old focus interval presented");

    let ticket = rt.clients[LAUNCHER as usize].jobs[job_slot(PRESENT)].ticket;
    send(&mut rt, &mut w, LAUNCHER, POLL, 0, ticket);
    send(&mut rt, &mut w, LAUNCHER, EXECUTE, PRESENT, 400);
    assert!(w.complete(DISPLAY_LANE, LAUNCHER, &rt), "current focus interval did not present");
}

#[test]
fn radio_reply_returns_only_to_its_requester() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, OPEN_APPS, GET, PROFILE, 0);
    let ticket = rt.clients[OPEN_APPS as usize].jobs[job_slot(PROFILE)].ticket;
    w.complete(RADIO_LANE, OPEN_APPS, &rt);
    // Another client polling the same ticket number finds nothing.
    send(&mut rt, &mut w, WATCH, POLL, 0, ticket);
    assert_eq!(w.cell(RADIO_LANE, OPEN_APPS).state, 2);
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, ticket);
    assert_eq!(w.cell(RADIO_LANE, OPEN_APPS).state, 0);
}

#[test]
fn wifi_management_is_limited_to_open_runtime() {
    let (mut rt, mut w) = start();
    for key in [NETWORK, PROFILE, RADIO_TEST, SCAN, WIFI_SECRET, CELLULAR] {
        send(&mut rt, &mut w, WATCH, GET, key, 0);
        send(&mut rt, &mut w, WATCH, EXECUTE, key, 0);
    }
    assert_eq!(w.cell(RADIO_LANE, WATCH).state, 0);
}

#[test]
fn non_admitted_callers_are_denied() {
    let (mut rt, mut w) = start();
    for who in [0, 4, 8, 15, 31, u32::MAX] {
        send(&mut rt, &mut w, who, GET, FILE_READ, 0);
        assert_eq!(w.reply_op, DENIED);
    }
    // File bridge is admitted only for APPSTORE / POLL / FORGET.
    send(&mut rt, &mut w, FILES_BRIDGE, GET, FILE_READ, 0);
    send(&mut rt, &mut w, FILES_BRIDGE, SUBSCRIBE, CONTACT, 0);
    assert_eq!(w.cell(STORAGE_LANE, FILES_BRIDGE).state, 0);
    send(&mut rt, &mut w, FILES_BRIDGE, GET, APPSTORE, 0);
    assert_eq!(w.cell(STORAGE_LANE, FILES_BRIDGE).state, 1);
}

#[test]
fn lock_screen_drops_stale_builtin_present_and_keeps_open_apps_in_front() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, LAUNCHER, EXECUTE, OPEN, WATCH);
    send(&mut rt, &mut w, WATCH, EXECUTE, PRESENT, 400);
    assert_eq!(w.cell(DISPLAY_LANE, WATCH).state, 1);
    // Open Runtime reports lock screen active: presenter switches to OPEN_APPS
    // immediately, so WATCH's queued present is dropped by the Display worker.
    send(&mut rt, &mut w, OPEN_APPS, GET, FOCUS, gate::LOCKED);
    let t1 = rt.clients[OPEN_APPS as usize].jobs[job_slot(FOCUS)].ticket;
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, t1);
    assert_eq!(rt.focus, OPEN_APPS);
    assert_eq!(rt.presenter(), OPEN_APPS);
    assert!(!w.complete(DISPLAY_LANE, WATCH, &rt), "locked-out app presented");
    // Open Runtime polls focus again and collects WATCH's finished cell safely.
    send(&mut rt, &mut w, OPEN_APPS, GET, FOCUS, gate::LOCKED);
    let t2 = rt.clients[OPEN_APPS as usize].jobs[job_slot(FOCUS)].ticket;
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, t2);
    assert_eq!(w.cell(DISPLAY_LANE, WATCH).state, 0);
}

#[test]
fn storage_route_uses_the_owner_region_and_confines_appstore() {
    let m = Message::new(GET, FILE_READ, 0);
    assert_eq!(storage_route(WATCH, &m), StorageRoute::File(STORAGE_FILE));
    assert_eq!(storage_route(WIFI, &m), StorageRoute::File(STORAGE_FILE + 2));
    assert_eq!(storage_route(OPEN_APPS, &m), StorageRoute::File(STORAGE_FILE + 7));
    assert_eq!(storage_route(FILES_BRIDGE, &m), StorageRoute::Reject);
    assert_eq!(storage_route(4, &m), StorageRoute::Reject);

    let appstore = Message::new(GET, APPSTORE, 0);
    assert_eq!(storage_route(FILES_BRIDGE, &appstore), StorageRoute::AppStore(STORAGE_APPS));
    assert_eq!(storage_route(OPEN_APPS, &appstore), StorageRoute::AppStore(STORAGE_APPS));
    assert_eq!(storage_route(WATCH, &appstore), StorageRoute::Reject);
    assert_eq!(storage_route(4, &appstore), StorageRoute::Reject);
}

#[test]
fn open_apps_cellular_routes_via_radio_lane_ticket_and_poll() {
    assert_eq!(service(CELLULAR), RADIO_LANE);
    assert_eq!(component(CELLULAR), RADIO_LANE);
    assert_eq!(job_slot(CELLULAR), 4);

    let (mut rt, mut w) = start();
    for who in [LAUNCHER, WATCH, 11] {
        send(&mut rt, &mut w, who, GET, CELLULAR, 0);
        assert_eq!(w.cell(RADIO_LANE, who).state, 0);
    }

    send(&mut rt, &mut w, OPEN_APPS, GET, CELLULAR, 0);
    let slot = job_slot(CELLULAR);
    let ticket = rt.clients[OPEN_APPS as usize].jobs[slot].ticket;
    assert_ne!(ticket, 0);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[slot].lane, RADIO_LANE);
    assert_eq!(w.cell(RADIO_LANE, OPEN_APPS).state, 1);

    // Polling before Radio completes answers stays on the RADIO_LANE job slot.
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, ticket);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[slot].ticket, ticket);

    // Once Radio completes, POLL clears the job slot and returns Radio's reply.
    w.complete(RADIO_LANE, OPEN_APPS, &rt);
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, ticket);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[slot].ticket, 0);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[slot].lane, 0);
}

#[test]
fn open_apps_voice_mic_survives_sleep_and_stops_cleanly_while_asleep() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, LAUNCHER, EXECUTE, OPEN, OPEN_APPS);
    assert_eq!(rt.focus, OPEN_APPS);

    // Enable MIC_KEEP_ASLEEP from OPEN_APPS while awake and in front.
    w.begin(OPEN_APPS, &rt);
    rt.handle(
        OPEN_APPS,
        Message::new(EXECUTE, MICROPHONE, MIC_LISTEN).with_arg(MIC_KEEP_ASLEEP),
        &mut w,
    );
    assert_eq!(w.replies, 1);
    assert!(invariant(&rt, &w));
    assert!(rt.mic_keep_asleep);
    let mic_slot = job_slot(MICROPHONE);
    let t0 = rt.clients[OPEN_APPS as usize].jobs[mic_slot].ticket;
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, t0);

    // Sleep preserves mic_keep_asleep.
    send(&mut rt, &mut w, OPEN_APPS, EXECUTE, POWER, 1);
    assert!(rt.asleep);
    assert!(rt.mic_keep_asleep);

    // While asleep, MIC_LISTEN is denied (job result DENIED), while MIC_OFF succeeds and clears mic_keep_asleep.
    send(&mut rt, &mut w, OPEN_APPS, EXECUTE, MICROPHONE, MIC_LISTEN);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[mic_slot].result.m.op, DENIED);
    let t_listen = rt.clients[OPEN_APPS as usize].jobs[mic_slot].ticket;
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, t_listen);

    send(&mut rt, &mut w, OPEN_APPS, EXECUTE, MICROPHONE, MIC_OFF);
    assert!(!rt.mic_keep_asleep);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[mic_slot].result.m.op, OK);
    let t_off = rt.clients[OPEN_APPS as usize].jobs[mic_slot].ticket;
    send(&mut rt, &mut w, OPEN_APPS, POLL, 0, t_off);

    // Built-in client cannot set MIC_KEEP_ASLEEP.
    let (mut rt2, mut w2) = start();
    send(&mut rt2, &mut w2, LAUNCHER, EXECUTE, OPEN, WATCH);
    w2.begin(WATCH, &rt2);
    rt2.handle(
        WATCH,
        Message::new(EXECUTE, MICROPHONE, MIC_LISTEN).with_arg(MIC_KEEP_ASLEEP),
        &mut w2,
    );
    assert_eq!(w2.replies, 1);
    assert!(invariant(&rt2, &w2));
    assert!(!rt2.mic_keep_asleep);
}

#[test]
fn warm_reboot_is_forwarded_only_from_the_open_runtime() {
    for who in [LAUNCHER, WATCH, OPEN_APPS, FILES_BRIDGE].iter().copied().chain(WIFI..=APP_LAST) {
        let (mut rt, mut w) = start();
        send(&mut rt, &mut w, who, EXECUTE, POWER, 3);
        let cell = w.cell(POWER_LANE, who);
        if who == OPEN_APPS {
            assert_eq!(cell.state, 1);
            assert_eq!(cell.owner, OPEN_APPS);
            assert_eq!(cell.op, EXECUTE);
            assert_eq!(cell.key, POWER);
            assert_eq!(cell.value, 3);
        } else {
            assert_eq!(cell.state, 0);
            if who == FILES_BRIDGE {
                assert_eq!(w.reply_op, DENIED);
            } else {
                assert_eq!(rt.clients[who as usize].jobs[job_slot(POWER)].result.m.op, DENIED);
            }
        }
    }
}

#[test]
fn open_runtime_cannot_forward_unknown_basic_power_commands() {
    let (mut rt, mut w) = start();
    send(&mut rt, &mut w, OPEN_APPS, EXECUTE, POWER, 4);
    assert_eq!(w.cell(POWER_LANE, OPEN_APPS).state, 0);
    assert_eq!(rt.clients[OPEN_APPS as usize].jobs[job_slot(POWER)].result.m.op, DENIED);
}
