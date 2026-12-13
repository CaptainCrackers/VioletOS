//! The Runtime process: connects the routing policy in router.rs to seL4 IPC,
//! the shared request cells, Audio's snapshot page, and the supervisor health page.
use crate::protocol::*;
use crate::router::{Io, Out, Runtime};

/// Audio answers commands between polls of its hardware, so Runtime calls it
/// directly. Its state (GET VOLUME, PLAYBACK, MICROPHONE) Runtime reads from
/// the page Audio publishes it in, so a read never waits for Audio's loop.
fn audio(m: Message) -> Message {
    if m.op == GET {
        if let Some(r) = audio_snapshot(m.key) {
            return r;
        }
    }
    Message::new(m.op, m.key, m.value).with_arg(m.arg).call(AUDIO_SLOT)
}
/// Audio's published reply for key (services/audio/process.rs, Audio::snapshot),
/// unless the page is missing or being rewritten.
fn audio_snapshot(key: u32) -> Option<Message> {
    let index = match key {
        VOLUME => 0,
        PLAYBACK => 1,
        MICROPHONE => 2,
        _ => return None,
    };
    let page = audio_page();
    for _ in 0..4 {
        unsafe {
            let seq = page.read_volatile();
            core::sync::atomic::fence(core::sync::atomic::Ordering::Acquire);
            if seq & 1 != 0 || page.add(1).read_volatile() != 0x3154_5341 {
                continue;
            }
            let r = (page.add(4) as *const Message).add(index).read_volatile();
            core::sync::atomic::fence(core::sync::atomic::Ordering::Acquire);
            if page.read_volatile() == seq {
                return Some(r);
            }
        }
    }
    None
}
/// Where Audio's state page is mapped in this process.
#[cfg(not(test))]
fn audio_page() -> *const u32 {
    0x0750_0000 as *const u32
}
/// On the host (tests below) there is no such page: an empty one, which
/// `audio_snapshot` reads as "not published" and so asks Audio.
#[cfg(test)]
fn audio_page() -> *const u32 {
    static EMPTY: [u32; 64] = [0; 64];
    EMPTY.as_ptr()
}

struct Kernel;
impl Io for Kernel {
    fn queue(&mut self, lane: u32, index: u32, owner: u32, m: Message) -> bool {
        crate::lanes::queue(lane, index, owner, m)
    }
    fn take(&mut self, lane: u32, index: u32) -> Option<Out> {
        #[cfg(not(test))]
        return crate::lanes::take(lane, index).map(Out::unlabelled);
        #[cfg(test)]
        return crate::lanes::take(lane, index).map(Out::local);
    }
    fn cancel_auto_join(&mut self) {
        crate::lanes::cancel_auto_join();
    }
    fn audio(&mut self, m: Message) -> Message {
        audio(m)
    }
    fn lifecycle(&mut self, m: Message) -> Message {
        m.call(crate::router::LIFECYCLE)
    }
    fn supervisor_status(&mut self) -> Message {
        unsafe {
            let cell = (0x07400000 as *const u32).add(980);
            let mut r = Message::result(cell.read_volatile());
            r.arg = cell.add(1).read_volatile();
            r.key = cell.add(2).read_volatile();
            r
        }
    }
    fn heartbeat(&mut self, who: u32, focus: u32) {
        unsafe {
            let health = 0x07400ff4 as *mut u32;
            let now = ticks();
            health.write_volatile(now);
            if health.add(1).read_volatile() != focus || who == focus {
                health.add(1).write_volatile(focus);
                health.add(2).write_volatile(now);
            }
        }
    }
    fn publish_status(&mut self, status: &Message) {
        // Publish boot diagnostics in the unused tail of the supervisor health page.
        // Only the supervisor copies this narrow record to the USB process.
        unsafe {
            let boot_status = 0x07400f80 as *mut u32;
            for (i, chunk) in status.text().chunks_exact(4).enumerate() {
                boot_status
                    .add(i + 2)
                    .write_volatile(u32::from_le_bytes(chunk.try_into().unwrap()));
            }
            boot_status.add(1).write_volatile(status.arg);
            core::sync::atomic::fence(core::sync::atomic::Ordering::Release);
            boot_status.write_volatile(1);
        }
    }
    fn publish_presenter(&mut self, token: u64) {
        crate::lanes::publish_presenter(token);
    }
    fn reply(&mut self, out: Out) {
        out.m.reply();
    }
}

pub fn run() -> ! {
    let inventory = crate::lanes::initialize(9, LAUNCHER, Message::new(GET, INVENTORY, 0)).value;
    let mut io = Kernel;
    let mut rt = Runtime::start(inventory, &mut io);
    loop {
        let (who, m) = Message::receive(SERVER);
        rt.handle(who, m, &mut io);
    }
}

/// Who may ask Runtime for what: the broker's rules, pinned on the host
/// (`make test-unit`, runtime/open/tests/broker_host.rs supplies stand-ins for
/// the lanes and the IPC calls and records what `dispatch` sent where).
#[cfg(test)]
mod tests {
    use super::*;
    use crate::harness::{sent, Sent};
    use crate::router::{admits, busy_poll, gate, job_slot, Client, Job, Startup, Stream, LIFECYCLE};

    const APPS: [u32; 7] = [LAUNCHER, WATCH, 10, 11, 12, 13, APP_LAST];
    const EVERYONE: [u32; 8] = [LAUNCHER, WATCH, 10, 11, 12, 13, APP_LAST, OPEN_APPS];
    const ALL: u32 = u32::MAX;

    #[test]
    fn profile_sampling_is_read_only_and_bound_to_the_current_open_radio_ticket() {
        let job = Job { lane: 7, ticket: 8, ..Default::default() };
        let mut sampled = 7;
        let p = Message::result(5).with_arg(PROFILE_SWITCH | 1);
        crate::lanes::PROFILE_SAMPLE.with(|s| s.set(Some(p)));
        for (owner, key, lane) in [(LAUNCHER, PROFILE, 7), (OPEN_APPS, RADIO, 7), (OPEN_APPS, PROFILE, 8)] {
            assert_eq!(busy_poll(owner, key, &Job { lane, ..job }, &mut sampled, &mut Kernel).m.op, BUSY);
            assert!(sent().is_empty());
        }
        let stale = busy_poll(OPEN_APPS, PROFILE, &job, &mut sampled, &mut Kernel).m;
        assert_eq!((stale.op, stale.arg, sampled), (BUSY, 0, 8));
        assert_eq!(sent(), [Sent::Lane { lane: 7, owner: OPEN_APPS, op: GET, key: PROFILE }]);
        crate::lanes::PROFILE_SAMPLE.with(|s| s.set(Some(p)));
        let fresh = busy_poll(OPEN_APPS, PROFILE, &job, &mut sampled, &mut Kernel).m;
        assert_eq!((fresh.op, fresh.arg, fresh.value), (BUSY, PROFILE_SWITCH | 1, 5));
        assert!(sent().is_empty());
    }

    fn runtime(inventory: u32, focus: u32) -> Runtime {
        Runtime {
            inventory,
            focus,
            held: false,
            asleep: false,
            mic_keep_asleep: false,
            locked: false,
            slept: false,
            contact_fresh: false,
            presentation: u64::from(focus),
            sampled_ticket: 0,
            ready: Message::result(0),
            startup: Startup::default(),
            clients: [Client::default(); 15],
        }
    }
    /// What one request did: the reply's code, and where it went.
    fn ask(rt: &mut Runtime, who: u32, op: u32, key: u32, value: u32) -> (u32, Vec<Sent>) {
        sent(); // forget earlier requests
        let r = rt.dispatch(who, Message::new(op, key, value), &mut Kernel);
        (r.op, sent())
    }
    fn denied(rt: &mut Runtime, who: u32, op: u32, key: u32, value: u32) -> bool {
        let (code, went) = ask(rt, who, op, key, value);
        assert!(code != DENIED || went.is_empty(), "client {who}: op {op} key {key} was denied but still sent {went:?}");
        code == DENIED
    }
    fn lane_of(rt: &mut Runtime, who: u32, op: u32, key: u32, value: u32) -> Option<u32> {
        match ask(rt, who, op, key, value) {
            (BUSY, went) => {
                // (Putting the phone to sleep also tells Audio to stop listening.)
                let lanes: Vec<&Sent> = went.iter().filter(|s| matches!(s, Sent::Lane { .. })).collect();
                match lanes[..] {
                    [&Sent::Lane { lane, owner, .. }] => {
                        assert_eq!(owner, who, "a forwarded request is queued as its sender");
                        Some(lane)
                    }
                    _ => panic!("client {who}: op {op} key {key} sent {went:?}"),
                }
            }
            _ => None,
        }
    }

    #[test]
    fn only_the_launcher_manages_packages() {
        for who in EVERYONE {
            let mut rt = runtime(ALL, who);
            for (op, key) in [(GET, CATALOG), (GET, INBOX), (EXECUTE, INSTALL), (EXECUTE, REMOVE)] {
                if who == LAUNCHER {
                    assert_eq!(lane_of(&mut rt, who, op, key, 0), Some(9));
                } else {
                    assert!(denied(&mut rt, who, op, key, 0), "client {who} op {op} key {key}");
                    assert!(denied(&mut rt, who, op, key, 12), "client {who} op {op} key {key}");
                }
            }
        }
        // The Open Runtime may ask for exactly three things: check a
        // full-system update, switch to it, and switch back to the previous
        // system. The supervisor decides them all.
        let mut rt = runtime(ALL, OPEN_APPS);
        assert_eq!(lane_of(&mut rt, OPEN_APPS, EXECUTE, INSTALL, 0x3141_544f), Some(9));
        assert_eq!(lane_of(&mut rt, OPEN_APPS, EXECUTE, INSTALL, 0x3241_544f), Some(9));
        assert_eq!(lane_of(&mut rt, OPEN_APPS, EXECUTE, INSTALL, 0x3441_544f), Some(9));
        for value in [0, 1, 0x3041_544f, 0x3341_544f, 0x3541_544f, u32::MAX] {
            assert!(denied(&mut rt, OPEN_APPS, EXECUTE, INSTALL, value));
        }
        for app in [WATCH, 11, APP_LAST] {
            assert!(denied(&mut rt, app, EXECUTE, INSTALL, 0x3241_544f), "an app cannot switch the system");
            assert!(denied(&mut rt, app, EXECUTE, INSTALL, 0x3441_544f), "nor switch it back");
        }
    }

    #[test]
    fn apps_cannot_put_other_apps_in_front() {
        for who in APPS {
            for target in EVERYONE {
                let mut rt = runtime(ALL, who);
                let (code, went) = ask(&mut rt, who, EXECUTE, OPEN, target);
                // The launcher opens anything; an app only hands the screen back to it.
                let allowed = who == LAUNCHER || target == LAUNCHER;
                if !allowed {
                    assert_eq!(code, DENIED, "client {who} opening {target}");
                    assert!(went.is_empty());
                    assert_eq!(rt.focus, who);
                } else {
                    assert_eq!(code, OK, "client {who} opening {target}");
                    assert_eq!(rt.focus, target);
                }
            }
        }
        // The Open Runtime may only hand the screen back to the launcher.
        for target in [11, OPEN_APPS, WATCH] {
            let mut rt = runtime(ALL, OPEN_APPS);
            assert!(denied(&mut rt, OPEN_APPS, EXECUTE, OPEN, target));
            assert_eq!(rt.focus, OPEN_APPS);
        }
        let mut rt = runtime(ALL, OPEN_APPS);
        assert_eq!(ask(&mut rt, OPEN_APPS, EXECUTE, OPEN, LAUNCHER).0, OK);
        assert_eq!(rt.focus, LAUNCHER);
        // Without the Open Runtime installed there is nothing to put in front.
        let mut rt = runtime(ALL & !(1 << OPEN_COMPONENT), LAUNCHER);
        assert!(denied(&mut rt, LAUNCHER, EXECUTE, OPEN, OPEN_APPS));
    }

    #[test]
    fn cellular_is_routed_only_from_open_apps_to_radio_lane() {
        use crate::router::{component, service, RADIO_LANE};
        assert_eq!(service(CELLULAR), RADIO_LANE);
        assert_eq!(component(CELLULAR), RADIO_LANE);
        assert_eq!(job_slot(CELLULAR), 4);
        for who in EVERYONE {
            let mut rt = runtime(ALL, who);
            for (op, key, val) in [(GET, CELLULAR, 0), (EXECUTE, CELLULAR, CELL_CMD_SET_ENABLED)] {
                if who == OPEN_APPS {
                    assert_eq!(lane_of(&mut rt, who, op, key, val), Some(RADIO_LANE));
                } else {
                    assert!(denied(&mut rt, who, op, key, val), "client {who} op {op} key {key}");
                }
            }
        }
    }

    #[test]
    fn only_the_app_in_front_draws_makes_sound_or_listens() {
        for focus in [11, OPEN_APPS] {
            for who in EVERYONE {
                for asleep in [false, true] {
                    let mut rt = runtime(ALL, focus);
                    rt.asleep = asleep;
                    let allowed = who == focus && !asleep;
                    assert_eq!(lane_of(&mut rt, who, EXECUTE, PRESENT, 0) == Some(5), allowed, "PRESENT by {who}, focus {focus}, asleep {asleep}");
                    for key in [VOLUME, PLAYBACK, MICROPHONE] {
                        let (code, went) = ask(&mut rt, who, EXECUTE, key, 1);
                        if allowed {
                            assert!(matches!(went[..], [Sent::Call { slot: AUDIO_SLOT, key: k, .. }] if k == key));
                        } else {
                            assert_eq!(code, DENIED, "EXECUTE {key} by {who}, focus {focus}, asleep {asleep}");
                            assert!(went.is_empty());
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn the_microphone_stops_when_focus_moves_or_the_phone_sleeps() {
        let mic_off = |went: &[Sent]| went.iter().any(|s| matches!(s, Sent::Call { slot: AUDIO_SLOT, key: MICROPHONE, value: MIC_OFF, op: EXECUTE }));
        let mut rt = runtime(ALL, LAUNCHER);
        assert!(mic_off(&ask(&mut rt, LAUNCHER, EXECUTE, OPEN, 11).1), "an app comes to the front");
        assert!(mic_off(&ask(&mut rt, 11, EXECUTE, OPEN, LAUNCHER).1), "it leaves");
        rt.focus = 11;
        assert!(mic_off(&ask(&mut rt, 11, EXECUTE, QUIT, 0).1), "it quits");
        assert_eq!(rt.focus, LAUNCHER);
        assert!(mic_off(&ask(&mut rt, LAUNCHER, EXECUTE, POWER, 1).1), "the phone sleeps");
        assert!(rt.asleep);
        // Asleep, nobody is in front.
        assert_eq!(rt.dispatch(11, Message::new(GET, FOCUS, 0), &mut Kernel).value, 0);
    }

    #[test]
    fn open_apps_keep_asleep_preserves_mic_and_allows_mic_off_while_asleep() {
        let mic_off = |went: &[Sent]| {
            went.iter().any(|s| matches!(s, Sent::Call { slot: AUDIO_SLOT, key: MICROPHONE, value: MIC_OFF, op: EXECUTE }))
        };
        let mut rt = runtime(ALL, OPEN_APPS);
        // Ordinary MIC_LISTEN (no MIC_KEEP_ASLEEP) still turns mic off on sleep.
        let (code, _) = ask(&mut rt, OPEN_APPS, EXECUTE, MICROPHONE, MIC_LISTEN);
        assert_eq!(code, OK);
        assert!(!rt.mic_keep_asleep);
        assert!(mic_off(&ask(&mut rt, OPEN_APPS, EXECUTE, POWER, 1).1));

        // OPEN_APPS with MIC_KEEP_ASLEEP preserves mic across sleep (from OPEN_APPS or LAUNCHER).
        let mut rt = runtime(ALL, OPEN_APPS);
        sent();
        let r = rt.dispatch(OPEN_APPS, Message::new(EXECUTE, MICROPHONE, MIC_LISTEN).with_arg(MIC_KEEP_ASLEEP), &mut Kernel);
        assert_eq!(r.op, OK);
        assert!(rt.mic_keep_asleep);
        let (_, went) = ask(&mut rt, OPEN_APPS, EXECUTE, POWER, 1);
        assert!(!mic_off(&went), "background voice mic stays active across sleep");
        assert!(rt.asleep && rt.mic_keep_asleep);

        // While asleep, OPEN_APPS still cannot start/restart capture (MIC_LISTEN/MIC_RECORD denied),
        // but CAN turn the microphone off (MIC_OFF) immediately and clear mic_keep_asleep.
        assert!(denied(&mut rt, OPEN_APPS, EXECUTE, MICROPHONE, MIC_LISTEN));
        assert!(denied(&mut rt, OPEN_APPS, EXECUTE, MICROPHONE, MIC_RECORD));
        let (code, went) = ask(&mut rt, OPEN_APPS, EXECUTE, MICROPHONE, MIC_OFF);
        assert_eq!(code, OK);
        assert!(mic_off(&went), "MIC_OFF must reach Audio while asleep");
        assert!(!rt.mic_keep_asleep);

        // Built-in apps cannot set MIC_KEEP_ASLEEP.
        let mut rt = runtime(ALL, 11);
        sent();
        let r = rt.dispatch(11, Message::new(EXECUTE, MICROPHONE, MIC_LISTEN).with_arg(MIC_KEEP_ASLEEP), &mut Kernel);
        assert_eq!(r.op, OK);
        assert!(!rt.mic_keep_asleep, "non-OPEN_APPS MIC_KEEP_ASLEEP must be ignored");
        assert!(mic_off(&ask(&mut rt, LAUNCHER, EXECUTE, POWER, 1).1));
        assert!(denied(&mut rt, 11, EXECUTE, MICROPHONE, MIC_OFF), "only OPEN_APPS may send MIC_OFF while asleep");
    }

    #[test]
    fn power_radio_and_store_controls_are_not_for_apps() {
        for who in EVERYONE {
            let mut rt = runtime(ALL, who);
            // Sleep, wake and shut down: the launcher, and the Open Runtime for
            // the power key and power off. Warm reboot (3): Open Runtime only.
            // (Values past 3 are nobody's.)
            for value in 0..=2 {
                assert_eq!(lane_of(&mut rt, who, EXECUTE, POWER, value) == Some(8), who == LAUNCHER || who == OPEN_APPS, "POWER {value} by {who}");
                // (A sleep locks: start the next check unlocked and awake.)
                (rt.asleep, rt.locked, rt.slept, rt.focus) = (false, false, false, who);
            }
            assert_eq!(lane_of(&mut rt, who, EXECUTE, POWER, 3) == Some(8), who == OPEN_APPS, "POWER 3 by {who}");
            (rt.asleep, rt.locked, rt.slept, rt.focus) = (false, false, false, who);
            assert!(denied(&mut rt, who, EXECUTE, POWER, 4));
            // The power key: the Open Runtime polls it.
            assert_eq!(lane_of(&mut rt, who, GET, POWER_KEY, 0) == Some(8), who == OPEN_APPS, "POWER_KEY by {who}");
            (rt.asleep, rt.locked, rt.slept, rt.focus) = (false, false, false, who);
            // Wake locks: the Open Runtime, on behalf of the app it names.
            for value in [POWER_LOCK, POWER_LOCK | POWER_LOCK_FULL, POWER_LOCK | 0xff] {
                assert_eq!(lane_of(&mut rt, who, EXECUTE, POWER, value) == Some(8), who == OPEN_APPS, "wake lock by {who}");
            }
            assert!(denied(&mut rt, who, EXECUTE, POWER, POWER_LOCK + 0x100));
            // The governor's mode: the Open Runtime only (it allows the cable
            // and system apps, runtime/open/sysui.rs).
            for value in [POWER_DVFS, POWER_DVFS | 1, POWER_DVFS | 0x13] {
                assert_eq!(lane_of(&mut rt, who, EXECUTE, POWER, value) == Some(8), who == OPEN_APPS, "governor mode by {who}");
            }
            // A haptic pattern: the Open Runtime only.
            assert_eq!(lane_of(&mut rt, who, EXECUTE, POWER, POWER_HAPTIC | 1) == Some(8), who == OPEN_APPS, "haptic by {who}");
            assert!(denied(&mut rt, who, EXECUTE, POWER, POWER_HAPTIC + 0x100));
            // Suspend to RAM: the same.
            for value in [POWER_SUSPEND, POWER_SUSPEND | 20, POWER_SUSPEND_FIRMWARE | 1, POWER_SUSPEND_AUTO | 1] {
                assert_eq!(lane_of(&mut rt, who, EXECUTE, POWER, value) == Some(8), who == OPEN_APPS, "suspend {value:#x} by {who}");
            }
            assert_eq!(lane_of(&mut rt, who, GET, POWER, POWER_SUSPEND | 9) == Some(8), who == OPEN_APPS, "power spm by {who}");
            assert!(denied(&mut rt, who, EXECUTE, POWER, POWER_SUSPEND_AUTO + 0x100));
            // The raw power hardware pages: the Open Runtime only; the rest of
            // GET POWER (the battery, POWER_INFO, the lock table) for anyone.
            for page in [0, 3, 5, 0xff] {
                assert_eq!(lane_of(&mut rt, who, GET, POWER, POWER_HW | page) == Some(8), who == OPEN_APPS, "power hw {page} by {who}");
            }
            for value in [0, POWER_INFO, POWER_LOCKS] {
                assert_eq!(lane_of(&mut rt, who, GET, POWER, value), Some(8), "GET POWER {value:#x} by {who}");
            }
            // Wi-Fi: scanning and profiles through the Open Runtime only;
            // the radio switch for the launcher, and "on" for the Open Runtime.
            for (op, key) in [(GET, SCAN), (GET, PROFILE), (EXECUTE, PROFILE), (EXECUTE, WIFI_SECRET)] {
                assert_eq!(lane_of(&mut rt, who, op, key, 0) == Some(7), who == OPEN_APPS, "op {op} key {key} by {who}");
            }
            assert_eq!(lane_of(&mut rt, who, EXECUTE, RADIO, 1) == Some(7), who == LAUNCHER || who == OPEN_APPS);
            assert_eq!(lane_of(&mut rt, who, EXECUTE, RADIO, 0) == Some(7), who == LAUNCHER);
            for op in [GET, EXECUTE] {
                assert_eq!(lane_of(&mut rt, who, op, RELAY, 0) == Some(7), who == LAUNCHER || who == OPEN_APPS);
                // Storage's lane is the file bridge's while it runs (every
                // component is, here), the Open Runtime's without one.
                assert_eq!(lane_of(&mut rt, who, op, APPSTORE, 0), None, "op {op} by {who}");
                let mut alone = runtime(ALL & !(1 << FILES_COMPONENT), LAUNCHER);
                assert_eq!(lane_of(&mut alone, who, op, APPSTORE, 0) == Some(6), who == OPEN_APPS);
            }
            assert!(denied(&mut rt, who, EXECUTE, SCAN, 0));
            assert!(denied(&mut rt, who, GET, WIFI_SECRET, 0));
            assert!(denied(&mut rt, who, GET, NETWORK, 0) && denied(&mut rt, who, EXECUTE, NETWORK, 0));
            assert!(denied(&mut rt, who, GET, RADIO_TEST, 0) && denied(&mut rt, who, EXECUTE, RADIO_TEST, 0));
        }
    }

    /// Everything an ordinary app that is not in front can do, as a complete
    /// list: a new arm in `dispatch` that reaches apps shows up here.
    #[test]
    fn an_app_in_the_background_can_do_exactly_this() {
        let gets = [STATUS, FOCUS, SAVE, RADIO, POWER, INVENTORY, SURFACE, WHOAMI, FILE_LIST, FILE_READ, VOLUME, PLAYBACK, MICROPHONE];
        let executes = [SAVE, QUIT, FILE_WRITE, FILE_TRUNCATE, FILE_DELETE];
        for who in [WATCH, 10, 12, APP_LAST] {
            for key in 0..256 {
                for value in [0, 1, 2, who, 11, OPEN_APPS, 0x3241_544f, POWER_LOCK, u32::MAX] {
                    let mut rt = runtime(ALL, 11);
                    let open_launcher = key == OPEN && value == LAUNCHER;
                    assert_eq!(!denied(&mut rt, who, GET, key, value), gets.contains(&key), "GET {key} ({value}) by {who}");
                    let mut rt = runtime(ALL, 11);
                    assert_eq!(!denied(&mut rt, who, EXECUTE, key, value), executes.contains(&key) || open_launcher, "EXECUTE {key} ({value}) by {who}");
                }
            }
            // Other operations never reach `dispatch` (see `run`); if one did, it is denied.
            for op in [0, SUBSCRIBE, POLL, FORGET, 6, u32::MAX] {
                for key in 0..64 {
                    assert!(denied(&mut runtime(ALL, 11), who, op, key, LAUNCHER), "op {op} key {key}");
                }
            }
        }
    }

    /// The file bridge reaches Storage's lane and nothing else of Runtime.
    #[test]
    fn the_file_bridge_asks_for_storage_only() {
        for key in 0..256 {
            for value in [0, 1, OPEN_APPS, 1 << 29, 1 << 31] {
                for op in [GET, EXECUTE] {
                    let mut rt = runtime(ALL, LAUNCHER);
                    assert_eq!(!denied(&mut rt, FILES_BRIDGE, op, key, value), key == APPSTORE, "op {op} key {key} ({value})");
                }
            }
        }
        // Before dispatch: no stream, no other operation; only its own tickets.
        for key in 0..256 {
            for op in [0, SUBSCRIBE, 6, u32::MAX] {
                assert!(!admits(FILES_BRIDGE, op, key), "op {op} key {key}");
            }
            assert_eq!(admits(FILES_BRIDGE, GET, key), key == APPSTORE);
            assert!(admits(FILES_BRIDGE, POLL, key) && admits(FILES_BRIDGE, FORGET, key));
        }
        assert!(admits(OPEN_APPS, SUBSCRIBE, CONTACT) && admits(10, SUBSCRIBE, RADIO) && !admits(0, GET, STATUS) && !admits(15, POLL, 0));
        let mut rt = runtime(ALL, LAUNCHER);
        assert_eq!(lane_of(&mut rt, FILES_BRIDGE, EXECUTE, APPSTORE, 1 << 29), Some(6));
        // While it runs, Storage's private files and checkpoints are not the
        // Open Runtime's either; without it (32-bit) they are, as before.
        for (op, key) in [(GET, FILE_LIST), (GET, FILE_READ), (EXECUTE, FILE_WRITE), (EXECUTE, FILE_TRUNCATE), (EXECUTE, FILE_DELETE), (GET, SAVE), (EXECUTE, SAVE)] {
            assert!(denied(&mut runtime(ALL, LAUNCHER), OPEN_APPS, op, key, 0), "op {op} key {key}");
            assert_eq!(lane_of(&mut runtime(ALL & !(1 << FILES_COMPONENT), LAUNCHER), OPEN_APPS, op, key, 0), Some(6), "op {op} key {key}");
            assert_eq!(lane_of(&mut runtime(ALL, LAUNCHER), 10, op, key, 0), Some(6), "op {op} key {key}");
        }
        // Without Storage it is offline, as for anyone.
        assert_eq!(ask(&mut runtime(0, LAUNCHER), FILES_BRIDGE, GET, APPSTORE, 0).0, OFFLINE);
    }

    #[test]
    fn a_missing_service_is_offline_for_everyone() {
        for who in EVERYONE {
            let mut rt = runtime(0, who);
            for (op, key) in [(GET, RADIO), (EXECUTE, RADIO), (GET, POWER), (EXECUTE, POWER), (GET, SAVE), (EXECUTE, FILE_WRITE), (GET, APPSTORE), (GET, VOLUME), (EXECUTE, MICROPHONE), (GET, SCAN), (EXECUTE, RELAY)] {
                let (code, went) = ask(&mut rt, who, op, key, 1);
                assert_eq!(code, OFFLINE, "op {op} key {key} by {who}");
                assert!(went.is_empty(), "nothing is sent to a service that is not there");
            }
        }
    }

    #[test]
    fn quitting_returns_the_screen_and_forgets_the_client() {
        let mut rt = runtime(ALL, 12);
        rt.clients[12].streams[0] = Stream { id: 7, last: None };
        rt.clients[12].jobs[2].ticket = 9;
        let (code, went) = ask(&mut rt, 12, EXECUTE, QUIT, 0);
        assert_eq!(code, OK);
        assert!(matches!(went[0], Sent::Call { slot: LIFECYCLE, key: QUIT, value: 12, .. }), "the supervisor is told who quit, not whom the app named");
        assert_eq!(rt.focus, LAUNCHER);
        assert!(rt.clients[12].streams.iter().all(|s| s.id == 0) && rt.clients[12].jobs.iter().all(|j| j.ticket == 0));
        // The launcher does not quit.
        assert!(denied(&mut rt, LAUNCHER, EXECUTE, QUIT, 0));
        // An app cannot quit another: the value it sends is ignored.
        let mut rt = runtime(ALL, 12);
        let (_, went) = ask(&mut rt, 13, EXECUTE, QUIT, 12);
        assert!(matches!(went[0], Sent::Call { slot: LIFECYCLE, value: 13, .. }));
    }

    /// The lock screen is the Open Runtime's (system/compositor/gate.rs).
    #[test]
    fn locked_the_open_apps_stay_in_front_and_nothing_else_opens() {
        // Only the Open Runtime's own word locks: an app's GET FOCUS value is ignored.
        for who in APPS {
            let mut rt = runtime(ALL, LAUNCHER);
            assert_eq!(rt.dispatch(who, Message::new(GET, FOCUS, gate::LOCKED), &mut Kernel).value, LAUNCHER);
            assert!(!rt.locked);
        }
        // A built-in screen is in front when the Open Runtime reports its lock
        // screen up: the open apps come to the front (and the microphone stops).
        let mic_off = |went: &[Sent]| went.iter().any(|s| matches!(s, Sent::Call { slot: AUDIO_SLOT, key: MICROPHONE, value: MIC_OFF, op: EXECUTE }));
        let mut rt = runtime(ALL, 11);
        let (code, went) = ask(&mut rt, OPEN_APPS, GET, FOCUS, gate::LOCKED);
        assert_eq!((code, rt.focus, rt.locked), (OK, OPEN_APPS, true));
        assert!(mic_off(&went));
        assert_eq!(rt.dispatch(OPEN_APPS, Message::new(GET, FOCUS, gate::LOCKED), &mut Kernel).value, OPEN_APPS);
        // Behind the lock no built-in screen presents, is opened, or quits to the launcher.
        for who in APPS {
            assert_eq!(lane_of(&mut rt, who, EXECUTE, PRESENT, 0), None, "PRESENT by {who} while locked");
            for target in EVERYONE {
                assert!(denied(&mut rt, who, EXECUTE, OPEN, target), "{who} opening {target} while locked");
            }
            assert!(denied(&mut rt, who, EXECUTE, QUIT, 0));
            assert_eq!(rt.focus, OPEN_APPS);
        }
        // Not even the Open Runtime hands the screen away while locked.
        assert!(denied(&mut rt, OPEN_APPS, EXECUTE, OPEN, LAUNCHER));
        assert!(denied(&mut rt, OPEN_APPS, EXECUTE, QUIT, 0));
        // The launcher, off screen, installs, removes and relays nothing.
        for (key, value) in [(INSTALL, 0), (REMOVE, 12), (RELAY, 1)] {
            assert!(denied(&mut rt, LAUNCHER, EXECUTE, key, value), "EXECUTE {key} by the launcher while locked");
        }
        // Its radio switch goes on: the boot restore of the saved choice and
        // the Mac's USB Wi-Fi job are sent once and never retried
        // (apps/launcher/process.rs), and show nothing.
        for value in [0, 1] {
            rt.clients[LAUNCHER as usize].jobs[job_slot(RADIO)] = Job::default();
            assert_eq!(lane_of(&mut rt, LAUNCHER, EXECUTE, RADIO, value), Some(7), "RADIO {value} by the launcher while locked");
        }
        // The Open Runtime's own work goes on: presents (the lock screen is
        // its), a system update's check, wake locks.
        assert_eq!(lane_of(&mut rt, OPEN_APPS, EXECUTE, PRESENT, 0), Some(5));
        assert_eq!(lane_of(&mut rt, OPEN_APPS, EXECUTE, INSTALL, 0x3141_544f), Some(9));
        assert_eq!(lane_of(&mut rt, OPEN_APPS, EXECUTE, POWER, POWER_LOCK), Some(8));
        // Unlocked: the open apps are still in front, and the screen can be handed back.
        assert_eq!(rt.dispatch(OPEN_APPS, Message::new(GET, FOCUS, 0), &mut Kernel).value, OPEN_APPS);
        assert!(!rt.locked);
        assert_eq!(ask(&mut rt, OPEN_APPS, EXECUTE, OPEN, LAUNCHER).0, OK);
        assert_eq!(rt.focus, LAUNCHER);
        // Asleep, the focus is left alone (a touch on the screen it was on
        // wakes the phone); the lock is still remembered and still refuses.
        let mut rt = runtime(ALL, LAUNCHER);
        rt.asleep = true;
        assert_eq!(rt.dispatch(OPEN_APPS, Message::new(GET, FOCUS, gate::LOCKED), &mut Kernel).value, 0);
        assert_eq!((rt.focus, rt.locked), (LAUNCHER, true));
        assert!(denied(&mut rt, LAUNCHER, EXECUTE, OPEN, 11));
        rt.asleep = false;
        assert_eq!(rt.dispatch(OPEN_APPS, Message::new(GET, FOCUS, gate::LOCKED), &mut Kernel).value, OPEN_APPS);
        // Without the Open Runtime installed nobody can claim its identity's word.
        let mut rt = runtime(ALL & !(1 << OPEN_COMPONENT), LAUNCHER);
        rt.dispatch(OPEN_APPS, Message::new(GET, FOCUS, gate::LOCKED), &mut Kernel);
        assert_eq!((rt.focus, rt.locked), (LAUNCHER, false));
    }

    // ---- the lock at sleep and wake (system/compositor/gate.rs) ----

    fn poll(rt: &mut Runtime, locked: bool) -> u32 {
        rt.dispatch(OPEN_APPS, Message::new(GET, FOCUS, locked as u32), &mut Kernel).value
    }
    fn press(rt: &mut Runtime, who: u32) -> Message {
        let mut down = Message::result(0);
        down.key = 1;
        crate::lanes::TOUCH.with(|t| t.set(Some(down)));
        rt.held = false;
        rt.contact_fresh = true;
        let r = rt.contact(who, &mut Kernel).m;
        crate::lanes::TOUCH.with(|t| t.set(None));
        r
    }
    /// What a built-in client in front could still do: draw, sound, a touch.
    fn reachable(rt: &mut Runtime, who: u32) -> bool {
        rt.clients[who as usize].jobs = [Job::default(); 7];
        let present = lane_of(rt, who, EXECUTE, PRESENT, 0) == Some(5);
        rt.clients[who as usize].jobs = [Job::default(); 7];
        let mic = ask(rt, who, EXECUTE, MICROPHONE, 1).1.iter().any(|s| matches!(s, Sent::Call { key: MICROPHONE, value: 1, .. }));
        present || mic || press(rt, who).op == OK
    }

    /// Display reads the touch controller first and hands the Open Runtime
    /// only touches on its own rows (system/compositor/server.rs): Runtime's
    /// touch stream gives it none, so the lock screen's keys never pass here.
    #[test]
    fn the_open_runtime_gets_no_touch_from_runtime() {
        for locked in [false, true] {
            let mut rt = runtime(ALL, OPEN_APPS);
            rt.locked = locked;
            let mut down = Message::result(0);
            down.key = 1;
            crate::lanes::TOUCH.with(|t| t.set(Some(down)));
            rt.contact_fresh = true;
            assert_eq!(rt.contact(OPEN_APPS, &mut Kernel).m.op, EMPTY);
            // A built-in app in front still gets its own.
            rt.focus = 11;
            rt.locked = false;
            rt.contact_fresh = true;
            assert_eq!(rt.contact(11, &mut Kernel).m.op, OK);
            crate::lanes::TOUCH.with(|t| t.set(None));
        }
    }

    /// Both wakes (the launcher's POWER 0 and a touch on the built-in screen
    /// in front) put the lock screen in front at once, with no poll between.
    #[test]
    fn a_wake_while_locked_shows_the_lock_screen_at_once() {
        for front in [11, LAUNCHER] {
            for by_touch in [false, true] {
                let mut rt = runtime(ALL, front);
                assert!(reachable(&mut rt, front), "unlocked, {front} in front is usable");
                assert_eq!(poll(&mut rt, true), OPEN_APPS);
                // Unlocking hands nothing back by itself; put `front` in front again.
                assert_eq!(poll(&mut rt, false), OPEN_APPS);
                rt.focus = front;
                // The Open Runtime polled while the phone slept: it is locked.
                assert_eq!(lane_of(&mut rt, LAUNCHER, EXECUTE, POWER, 1), Some(8));
                assert_eq!(poll(&mut rt, false), 0, "the sleep it had not seen");
                assert_eq!(poll(&mut rt, true), 0);
                assert_eq!(rt.focus, front, "asleep, the focus is left where it was");
                sent();
                if by_touch {
                    press(&mut rt, front);
                } else {
                    rt.clients[LAUNCHER as usize].jobs = [Job::default(); 7];
                    assert_eq!(lane_of(&mut rt, LAUNCHER, EXECUTE, POWER, 0), Some(8));
                }
                assert!(!rt.asleep);
                assert_eq!(rt.focus, OPEN_APPS, "woken by touch {by_touch}: the lock screen is in front before any poll");
                if front != LAUNCHER {
                    assert!(!reachable(&mut rt, front), "{front} draws, sounds or is touched behind the lock");
                }
                assert!(denied(&mut rt, LAUNCHER, EXECUTE, OPEN, front));
                assert_eq!(poll(&mut rt, true), OPEN_APPS);
            }
        }
    }

    /// A sleep and wake inside one Open Runtime poll interval: Runtime counts
    /// the phone locked from the sleep, and the Open Runtime is told it slept.
    #[test]
    fn a_sleep_locks_even_if_the_wake_beats_the_next_poll() {
        for by_touch in [false, true] {
            let mut rt = runtime(ALL, 11);
            assert_eq!(poll(&mut rt, false), 11);
            assert_eq!(lane_of(&mut rt, LAUNCHER, EXECUTE, POWER, 1), Some(8));
            assert!(rt.locked, "the sleep itself locks");
            // Asleep and not yet polled: the launcher changes nothing.
            assert!(denied(&mut rt, LAUNCHER, EXECUTE, OPEN, 11));
            assert!(denied(&mut rt, LAUNCHER, EXECUTE, INSTALL, 0));
            // Woken before the Open Runtime polled even once.
            if by_touch {
                press(&mut rt, 11);
            } else {
                rt.clients[LAUNCHER as usize].jobs = [Job::default(); 7];
                lane_of(&mut rt, LAUNCHER, EXECUTE, POWER, 0);
            }
            assert_eq!((rt.asleep, rt.focus, rt.locked), (false, OPEN_APPS, true));
            assert!(!reachable(&mut rt, 11));
            for (key, value) in [(OPEN, 11), (OPEN, LAUNCHER), (INSTALL, 0), (REMOVE, 12), (RELAY, 1)] {
                assert!(denied(&mut rt, LAUNCHER, EXECUTE, key, value), "EXECUTE {key} while the lock is pending");
            }
            // Its first poll still says "unlocked" (chosen before it knew):
            // it is answered 0, so it locks, and Runtime stays locked.
            assert_eq!(poll(&mut rt, false), 0);
            assert!(rt.locked);
            assert!(denied(&mut rt, LAUNCHER, EXECUTE, OPEN, 11));
            // Then it says what it decided. Locked: it is in front.
            assert_eq!(poll(&mut rt, true), OPEN_APPS);
            assert!(rt.locked);
            // No passcode: unlocked, and the open apps stay in front.
            assert_eq!(poll(&mut rt, false), OPEN_APPS);
            assert!(!rt.locked);
        }
        // Without the Open Runtime there is no lock to take.
        let mut rt = runtime(ALL & !(1 << OPEN_COMPONENT), LAUNCHER);
        lane_of(&mut rt, LAUNCHER, EXECUTE, POWER, 1);
        assert!(!rt.locked && !rt.slept);
    }

    /// The lock screen is not drawn while a built-in app's earlier present is
    /// still with Display, so that present cannot land over it.
    #[test]
    fn the_lock_screen_waits_for_a_present_already_with_display() {
        let mut rt = runtime(ALL, 11);
        assert_eq!(lane_of(&mut rt, 11, EXECUTE, PRESENT, 0), Some(5));
        crate::lanes::DONE.with(|d| d.set(false));
        assert_eq!(poll(&mut rt, true), 0, "not in front while 11's present is in Display");
        assert_eq!(rt.focus, OPEN_APPS, "but 11 is already out of front");
        assert!(!reachable(&mut rt, 11));
        rt.clients[11].jobs[job_slot(PRESENT)].lane = 5; // (reachable reset it)
        assert_eq!(poll(&mut rt, true), 0);
        crate::lanes::DONE.with(|d| d.set(true));
        assert_eq!(poll(&mut rt, true), OPEN_APPS, "Display finished it");
        crate::lanes::DONE.with(|d| d.set(false));
        // The result was kept for 11's POLL.
        assert_eq!((rt.clients[11].jobs[job_slot(PRESENT)].lane, rt.clients[11].jobs[job_slot(PRESENT)].result.m.op), (0, OK));
        // Unlocked, nothing waits for anyone's present.
        let mut rt = runtime(ALL, OPEN_APPS);
        rt.clients[11].jobs[job_slot(PRESENT)].lane = 5;
        assert_eq!(poll(&mut rt, false), OPEN_APPS);
    }

    /// Every order of sleeps, wakes, polls, opens and touches: whenever the
    /// phone is locked and awake, only the open apps are in front, and no
    /// built-in client draws, makes sound or gets a touch.
    #[test]
    fn locked_and_awake_only_the_open_apps_are_in_front() {
        #[derive(Clone, Copy, Debug)]
        enum Step { Sleep, Wake, Poll(bool), Open(u32), Touch, Quit }
        let steps = [Step::Sleep, Step::Wake, Step::Poll(true), Step::Poll(false), Step::Open(11), Step::Open(OPEN_APPS), Step::Touch, Step::Quit];
        let n = steps.len();
        for code in 0..n.pow(5) {
            let mut rt = runtime(ALL, LAUNCHER);
            let mut c = code;
            let mut done = Vec::new();
            for _ in 0..5 {
                let step = steps[c % n];
                c /= n;
                done.push(step);
                rt.clients = [Client::default(); 15];
                match step {
                    Step::Sleep => { rt.dispatch(LAUNCHER, Message::new(EXECUTE, POWER, 1), &mut Kernel); }
                    Step::Wake => { rt.dispatch(LAUNCHER, Message::new(EXECUTE, POWER, 0), &mut Kernel); }
                    Step::Poll(l) => { poll(&mut rt, l); }
                    Step::Open(t) => { rt.dispatch(LAUNCHER, Message::new(EXECUTE, OPEN, t), &mut Kernel); }
                    Step::Touch => { let f = rt.focus; press(&mut rt, f); }
                    Step::Quit => { let f = rt.focus; rt.dispatch(f, Message::new(EXECUTE, QUIT, 0), &mut Kernel); }
                }
                if rt.locked && !rt.asleep {
                    assert_eq!(rt.focus, OPEN_APPS, "after {done:?}");
                    for who in APPS {
                        assert!(!reachable(&mut rt, who), "{who} reachable after {done:?}");
                    }
                    assert_eq!(rt.focus, OPEN_APPS);
                }
            }
        }
    }
}
