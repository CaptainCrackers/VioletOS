//! USB access: what a computer on the cable may do, with the shipped Storage
//! (the key block that keeps the switch), Display (its question, its passcode
//! pad and the word it gives the USB worker), the runtime's rules (sysui.rs)
//! and the Moto G Play's gate (targets/moto-g-play-2024/usb_access.h) joined.
//! `Cable` is the worker as far as it asks the gate (fogona_supervisor.h
//! `fg_handle_setup`). That a refusal stalls on the wire, and that the word
//! is seen in time by another core, only a phone shows.
use crate::open::{sysui, trusted_ui};
use crate::protocol::*;
use crate::world::*;

#[path = "../../../services/usb-diagnostics/gate.rs"]
mod moto_g_pure;

extern "C" {
    fn violet_fogona_usb_may(bm: u32, b: u32, value: u32, word: u32, test: bool) -> i32;
    fn violet_fogona_usb_lift(sample: u32, word: u32, test: bool) -> u32;
    fn violet_fogona_usb_touched(last: u32, next: u32, test: bool) -> i32;
    fn violet_fogona_usb_test_image() -> i32;
    fn violet_fogona_usb_health(dst: *mut u8, cap: u32, word: u32, faults: bool) -> u32;
}
const REFUSE: i32 = 0;
const HEALTH: i32 = 1;
const YES: i32 = 2;
const ALL: u32 = USB_ON | USB_UNLOCKED | USB_CLEAR | USB_SETUP;
fn may(bm: u32, b: u32, value: u32, word: u32) -> i32 {
    unsafe { violet_fogona_usb_may(bm, b, value, word, false) }
}
pub(super) fn word() -> u32 {
    crate::display::with(|_, b| b.usb_word)
}

/// The Touch mailbox's value for a touch of the cable's.
fn sample(x: i32, y: i32, down: bool) -> u32 {
    1 << 31 | (down as u32) << 30 | (y as u32) << 15 | x as u32
}
thread_local!(static MAILBOX: std::cell::Cell<u32> = const { std::cell::Cell::new(0) });

/// A computer on the cable: each request asks the gate with the word as it stands.
pub(super) struct Cable;
#[derive(Debug, PartialEq)]
enum Push {
    Stalled,
    /// Result 2: the runtime did not allow it.
    Refused,
    Done,
}
impl Cable {
    fn ok(bm: u32, b: u32) -> bool {
        may(bm, b, 0, word()) == YES
    }
    pub(super) fn touch(&self, x: i32, y: i32, down: bool) -> bool {
        if !Cable::ok(0x40, 0x54) {
            return false;
        }
        Cable::finger(sample(x, y, down));
        true
    }
    /// fogona_supervisor.h `fg_usb_finger`: what the Touch service reads, and the count of it.
    fn finger(next: u32) {
        let last = MAILBOX.replace(next);
        if unsafe { violet_fogona_usb_touched(last, next, false) } != 0 {
            trusted_ui::with(|s| s.cable_sent += 1);
        }
        let at = ((next & 0x7fff) as i32, (next >> 15 & 0x7fff) as i32);
        crate::display::with(|_, b| b.finger = (next >> 30 == 3).then_some(at));
    }
    /// The computer resets the bus, or the cable is pulled out.
    fn reset(&self) {
        Cable::finger(0);
    }
    /// One row of the screen: read, and the word asked for again.
    pub(super) fn row(&self, y: usize) -> Option<Vec<u32>> {
        let before = word();
        if may(0xc0, 0x55, y as u32, before) != YES {
            return None;
        }
        let row = (0..720).map(|x| crate::display::pixel(x, y)).collect();
        (word() == before).then_some(row)
    }
    fn push(&self, w: &World, name: &str, offset: usize, len: usize) -> Push {
        self.send(w, name, offset, &vec![b'a'; len])
    }
    fn send(&self, w: &World, name: &str, offset: usize, data: &[u8]) -> Push {
        if !data.is_empty() && !Cable::ok(0x40, 0x4a) || !Cable::ok(0x40, 0x49) {
            return Push::Stalled;
        }
        if w.rt.usb_may_install(name, offset, data) { Push::Done } else { Push::Refused }
    }
    /// The whole of what nobody but the owner may have.
    pub(super) fn shut(&self) -> bool {
        (0..1600).step_by(200).all(|y| self.row(y).is_none())
            && !self.touch(360, 800, true)
            && [(0xc0, 0x52), (0xc0, 0x57), (0x40, 0x4e), (0x40, 0x56)].iter().all(|&(bm, b)| !Cable::ok(bm, b))
            && may(0xc0, 0x51, 0, word()) == HEALTH
    }
    pub(super) fn open(&self) -> bool {
        self.row(800).is_some() && Cable::ok(0x40, 0x54) && Cable::ok(0xc0, 0x52) && may(0xc0, 0x51, 0, word()) == YES
    }
}

fn phone(code: Option<&str>) -> World {
    MAILBOX.set(0);
    let mut w = World::boot(Image::new());
    if let Some(code) = code {
        let settings = w.open_app("settings");
        assert_eq!(w.app(settings).sys("passcode set"), "ok");
        w.settle();
        w.type_code(code);
        w.type_code(code);
        assert_eq!(w.logged("trusted ui: passcode set"), 1, "{}", w.log());
        w.front(None);
    }
    w.advance_ms(500);
    w
}
/// Settings › USB access, the switch turned on; the person's answer, and the passcode.
pub(super) fn turn_on(w: &mut World, code: Option<&str>) {
    let settings = w.open_app("settings");
    assert_eq!(w.app(settings).sys("usb on"), "ok pending");
    w.answer_prompt(true);
    if let Some(code) = code {
        w.type_code(code);
    }
    w.advance_ms(500);
    assert_eq!(w.app(settings).sys("usb"), "on=1 busy=0 here=1 wait=0", "{}", w.log());
}

#[test]
fn only_finding_checking_and_restarting_the_phone_are_open() {
    assert_eq!(unsafe { violet_fogona_usb_test_image() }, 0, "a default build is a test image");
    let single = |bit: u32| USB_TAG | bit;
    // blank, another page's value, the bits without the tag, and each permission alone
    let off = [0, u32::MAX, ALL, 0x5553_4300 | ALL, 0x0053_4200 | ALL, USB_TAG, single(USB_ON), single(USB_UNLOCKED), single(USB_CLEAR), single(USB_SETUP)];
    for w in off {
        for bm in 0..256 {
            for b in 0..256 {
                for value in [0, 1, 2, 6, 7, 9] {
                    let want = match (bm, b) {
                        (0xc0, 0x51) => HEALTH,
                        (0x40, 0x5e | 0x5f) => YES,
                        _ => REFUSE,
                    };
                    assert_eq!(may(bm, b, value, w), want, "{bm:#x}/{b:#x} value {value} word {w:#x}");
                }
            }
        }
    }
    // On, and everything clear: the list and nothing else, each in its own direction.
    let on = USB_TAG | USB_ON | USB_UNLOCKED | USB_CLEAR;
    let reads = [0x48, 0x51, 0x52, 0x55, 0x57];
    let writes = [0x49, 0x4a, 0x4b, 0x4e, 0x54, 0x56, 0x5e, 0x5f];
    for bm in 0..256 {
        for b in 0..256u32 {
            let want = bm == 0xc0 && reads.contains(&b) || bm == 0x40 && writes.contains(&b);
            assert_eq!(may(bm, b, 1, on) == YES, want, "{bm:#x}/{b:#x}");
        }
    }
    // Whose finger opens the phone is never the cable's to say.
    for op in 0..=0xffff {
        assert_eq!(may(0x40, 0x56, op, on) == YES, matches!(op, 1 | 3 | 4 | 5 | 8 | 9), "fingerprint command {op}");
    }
    // Not set up: the installs' requests pass, for the runtime to look at the name.
    let setup = USB_TAG | USB_UNLOCKED | USB_SETUP | USB_CLEAR;
    for b in 0..256u32 {
        let want = matches!(b, 0x49 | 0x4a | 0x4b | 0x5e | 0x5f);
        assert_eq!(may(0x40, b, 1, setup) == YES, want, "{b:#x}");
        assert_eq!(may(0xc0, b, 1, setup) == YES, b == 0x48, "{b:#x}");
    }
}

#[test]
fn the_moto_g_pure_keeps_to_the_same_switch() {
    let open = |bm: u8, b: u8| match bm {
        0xc0 => [0x46, 0x4b, 0x51, 0x52, 0x53, 0x56, 0x57, 0x59, 0x5a, 0x5b, 0x5c, 0x5d, 0x62, 0x64, 0x6d].contains(&b),
        0x40 => [0x65, 0x6e, 0x70].contains(&b),
        _ => false,
    };
    let installs = |bm: u8, b: u8| bm == 0xc0 && b == 0x48 || bm == 0x40 && matches!(b, 0x49 | 0x4a | 0x4b);
    for bm in (0..=255u8).filter(|bm| bm & 0x60 != 0) {
        for b in 0..=255u8 {
            let may = |word| moto_g_pure::may(bm, b, word);
            for word in [0, u32::MAX, ALL, 0x5553_4300 | ALL, USB_TAG, USB_TAG | USB_ON, USB_TAG | USB_UNLOCKED, USB_TAG | USB_CLEAR, USB_TAG | USB_SETUP, USB_TAG | USB_ON | USB_CLEAR] {
                assert_eq!(may(word), open(bm, b), "{bm:#x}/{b:#x} word {word:#x}");
            }
            assert_eq!(may(USB_TAG | USB_UNLOCKED | USB_SETUP | USB_CLEAR), open(bm, b) || installs(bm, b));
            // a question or the pad is up: everything but the screen
            assert_eq!(may(USB_TAG | USB_ON | USB_UNLOCKED), (bm, b) != (0xc0, 0x47));
            assert!(may(USB_TAG | USB_ON | USB_UNLOCKED | USB_CLEAR));
        }
    }
    assert!(moto_g_pure::may(0x80, 6, 0) && moto_g_pure::may(0, 9, 0), "the computer finds the phone");
    // Display's frame counters would give away each key of the pad: zeros, but for the word
    // that says what to turn on, and the supervisor's record on the page after.
    for word in [0, USB_TAG, USB_TAG | USB_UNLOCKED | USB_CLEAR, USB_TAG | USB_ON | USB_CLEAR, USB_TAG | USB_ON | USB_UNLOCKED, USB_TAG | ALL] {
        for index in 0..513 {
            let open = word == USB_TAG | ALL || index == USB_WORD || index == 512;
            assert_eq!(moto_g_pure::status_word(index, 7, word), if open { 7 } else { 0 }, "{word:#x}: word {index}");
        }
    }
}

#[test]
fn a_test_image_lifts_only_the_screens_own_questions() {
    let test = |bm, b, value, word| unsafe { violet_fogona_usb_may(bm, b, value, word, true) };
    let on = USB_TAG | USB_ON;
    // locked, and a question up: with the switch on it may look, tap and enrol
    assert!([(0xc0, 0x55, 0), (0x40, 0x54, 0), (0x40, 0x56, 2), (0x40, 0x49, 0)].iter().all(|&(bm, b, v)| test(bm, b, v, on) == YES));
    // off is off there too
    for w in [0, USB_TAG, USB_TAG | USB_UNLOCKED | USB_CLEAR] {
        for b in 0..256 {
            assert_eq!(test(0x40, b, 2, w) == YES, matches!(b, 0x5e | 0x5f));
            // but for the log of a start that never got as far as Display
            let want = if b == 0x51 { HEALTH } else if b == 0x52 && w == 0 { YES } else { REFUSE };
            assert_eq!(test(0xc0, b, 2, w), want, "{b:#x} word {w:#x}");
        }
    }
    let image = |w| may(0xc0, 0x52, 0, w);
    assert!([0, u32::MAX, USB_TAG].iter().all(|&w| image(w) == REFUSE), "only a test image tells");
}

#[test]
fn the_health_text_says_how_the_phone_is_and_nothing_about_who_has_it() {
    let full = |word, faults| {
        let mut buf = [0u8; 4096];
        let n = unsafe { violet_fogona_usb_health(buf.as_mut_ptr(), buf.len() as u32, word, faults) } as usize;
        assert!(n < buf.len());
        String::from_utf8(buf[..n].to_vec()).unwrap()
    };
    let text = |word| full(word, false);
    let t = text(USB_TAG);
    assert!(t.starts_with("=== VioletOS AArch64 (fogona) ===\n"));
    let keys: Vec<&str> = t.lines().skip(1).map(|l| l.split_whitespace().next().unwrap()).collect();
    assert_eq!(keys, [
        "prev_epoch", "prev_usb", "prev_stage", "prev_wire", "prev_usb_phase", "prev_usb_reset", "prev_usb_connect", "prev_usb_setup", "prev_usb_cmd_error",
        "mark_attempts", "mark_result", "watchdog_on", "slot_trial", "battery_sample", "battery_temp", "battery_ma", "tsens_big_mc", "tsens_little_mc",
        "reboot_error", "wire_stage", "tk_ready", "usb_phase", "usb_reset", "usb_connect", "usb_setup", "usb_cmd_error", "usb_reinit",
        "started_mask", "generation", "check_line", "check_err", "stop_caller", "last_fault0", "open_fault0",
        "healthy", "usb_access", "usb_private", "usb_test_image",
    ]);
    // what to turn on or wait for, as the tools read it
    for (word, access, private) in [(0, 0, 0), (USB_TAG, 0, 1), (USB_TAG | USB_ON, 2, 1), (USB_TAG | USB_ON | USB_UNLOCKED, 1, 1), (USB_TAG | USB_ON | USB_UNLOCKED | USB_CLEAR, 1, 0)] {
        let t = text(word);
        assert!(t.contains(&format!("usb_access   {access:#x}\nusb_private  {private:#x}\nusb_test_image 0x0\n")), "{word:#x}: {t}");
    }
    // A test image has the faults in full, while Display has said nothing.
    assert!(full(0, true).contains("last_fault1  0x2\nopen_fault1  0x2\n") && full(0, true).contains("open_fault5  0x6\n"));
    assert_eq!(full(USB_TAG, true), text(USB_TAG));
    assert!(!text(0).contains("last_fault1"));
}

#[test]
fn a_new_phone_keeps_computers_out_until_the_person_turns_it_on() {
    for code in [None, Some("1357")] {
        let mut w = phone(code);
        assert!(Cable.shut(), "{:#x}", word());
        let settings = w.open_app("settings");
        assert_eq!(w.app(settings).sys("usb"), "on=0 busy=0 here=1 wait=0");

        // Don't allow.
        assert_eq!(w.app(settings).sys("usb on"), "ok pending");
        assert_eq!(w.mode(), sysui::Mode::Prompt);
        assert!(Cable.shut());
        w.answer_prompt(false);
        w.advance_ms(500);
        assert!(Cable.shut() && w.logged("usb access not turned on") == 1, "{}", w.log());
        if code.is_some() {
            // Allowed, and then a wrong passcode; and the pad cancelled.
            assert_eq!(w.app(settings).sys("usb on"), "ok pending");
            w.answer_prompt(true);
            assert_eq!(w.mode(), sysui::Mode::Entry, "the passcode is asked for");
            assert!(Cable.shut());
            w.type_code("2468");
            assert!(Cable.shut(), "a wrong passcode turned it on");
            w.key(12);
            w.advance_ms(500);
            assert!(Cable.shut() && w.mode() == sysui::Mode::App);
        }
        // The screen goes off over the question.
        assert_eq!(w.app(settings).sys("usb on"), "ok pending");
        trusted_ui::screen_off();
        w.settle();
        assert!(Cable.shut());
        trusted_ui::screen_on();
        if let Some(code) = code {
            w.enter(code);
        }
        w.advance_ms(500);
        assert!(Cable.shut());

        turn_on(&mut w, code);
        assert!(Cable.open());
        // It is on, so there is nothing to ask; off needs nothing, and is at once.
        let settings = w.open_app("settings");
        assert_eq!(w.app(settings).sys("usb on"), "error not now");
        assert_eq!(w.app(settings).sys("usb off"), "ok");
        assert!(Cable.shut());
        assert_eq!(w.app(settings).sys("usb"), "on=0 busy=0 here=1 wait=0");
    }
}

#[test]
fn only_settings_in_front_asks_and_only_the_person_answers() {
    let mut w = phone(Some("1357"));
    w.install("game", "caps: net\n");
    for who in ["game", "agent", "home"] {
        let i = w.open_app(who);
        for line in ["usb on", "usb off"] {
            assert!(w.app(i).sys(line).starts_with("error not allowed"), "{who}: {line}");
        }
        assert_eq!(w.app(i).sys("usb"), "on=0 busy=0 here=1 wait=0", "anyone may know");
    }
    // Settings behind another app, and the cable speaking for the app in front.
    let settings = w.open_app("settings");
    let game = w.open_app("game");
    w.front(Some(game));
    assert!(w.app(settings).sys("usb on").starts_with("error"));
    w.front(Some(settings));
    trusted_ui::with(|s| s.usb = true);
    assert!(w.app(settings).sys("usb on").starts_with("error"));
    trusted_ui::with(|s| s.usb = false);
    // A runtime that has lost its way raises the question itself: it is still Display that
    // asks, and the person and the passcode that answer.
    let ask = Message::new(EXECUTE, SCREEN_PROMPT, sysui::CAP_USB).with_arg(sysui::USB_PROMPT_PID);
    assert_eq!(trusted_ui::call(ask).op, OK);
    w.advance_ms(2000);
    assert!(Cable.shut());
    w.answer_prompt(true);
    w.advance_ms(500);
    assert!(Cable.shut() && w.mode() == sysui::Mode::Entry);
    // and there is no request that turns it on
    for value in 1..64 {
        assert_ne!(trusted_ui::call(Message::new(EXECUTE, SCREEN_USB, value)).op, OK);
    }
    assert!(Cable.shut());
}

#[test]
fn it_is_kept_over_a_restart_and_off_until_the_volume_is_open() {
    let mut w = phone(Some("1357"));
    turn_on(&mut w, Some("1357"));
    let mut w = w.reboot();
    w.advance_ms(500);
    assert!(w.locked() && Cable.shut());
    assert_eq!(word() & (USB_ON | USB_UNLOCKED | USB_SETUP), 0, "nothing is known yet: {:#x}", word());
    w.enter("2468");
    assert!(Cable.shut());
    w.enter("1357");
    w.advance_ms(500);
    assert!(Cable.open(), "{}", w.log());

    // Another passcode keeps it. Locked, it waits.
    let settings = w.open_app("settings");
    assert_eq!(w.app(settings).sys("passcode set"), "ok");
    w.settle();
    for code in ["1357", "8642", "8642"] {
        w.type_code(code);
    }
    w.advance_ms(500);
    assert_eq!(w.logged("trusted ui: passcode set"), 1, "{}", w.log());
    assert!(Cable.open());
    assert_eq!(w.app(settings).sys("lock"), "ok");
    assert!(w.locked() && Cable.shut());
    assert_eq!(Cable.push(&w, "game", 0, 4096), Push::Stalled);
    w.enter("8642");
    w.advance_ms(500);
    assert!(Cable.open());

    // Off is kept too.
    let settings = w.open_app("settings");
    assert_eq!(w.app(settings).sys("usb off"), "ok");
    let mut w = w.reboot();
    w.enter("8642");
    w.advance_ms(500);
    assert!(Cable.shut());

    // With no passcode the phone never locks: on from the start, and while the screen is off.
    let mut w = phone(None);
    turn_on(&mut w, None);
    let mut w = w.reboot();
    w.advance_ms(500);
    assert!(Cable.open());
    trusted_ui::screen_off();
    w.advance_ms(500);
    assert!(Cable.open(), "{:#x}", word());
}

#[test]
fn a_disk_that_fails_never_leaves_it_on() {
    let mut w = phone(None);
    let disk = crate::storage::disk().unwrap();
    let settings = w.open_app("settings");
    assert_eq!(w.app(settings).sys("usb on"), "ok pending");
    disk.fail_at(Some(0));
    w.answer_prompt(true);
    w.advance_ms(500);
    assert!(Cable.shut() && w.logged("usb access not turned on") == 1, "{}", w.log());
    disk.fail_at(None);
    turn_on(&mut w, None);
    disk.fail_at(Some(0));
    let settings = w.open_app("settings");
    assert_eq!(w.app(settings).sys("usb off"), "error not saved");
    assert!(Cable.shut(), "off for now all the same");
    disk.fail_at(None);
    assert_eq!(w.app(settings).sys("usb off"), "ok");
    let mut w = w.reboot();
    w.advance_ms(500);
    assert!(Cable.shut());
}

#[test]
fn the_pad_and_the_phones_questions_are_never_the_cables() {
    let mut w = phone(Some("1357"));
    turn_on(&mut w, Some("1357"));
    w.install("game", "caps: net mic\n");
    let game = w.open_app("game");
    assert!(Cable.open());
    // An app's question. No row and no touch while it is up, nor just after.
    assert_eq!(w.app(game).sys("consent mic"), "pending");
    w.settle();
    assert_eq!(w.mode(), sysui::Mode::Prompt);
    assert!(Cable.row(800).is_none() && !Cable.touch(360, 800, true));
    // (the logs and installs go on: there is no question in them)
    assert!(Cable::ok(0xc0, 0x52));
    w.answer_prompt(true);
    assert_eq!(w.mode(), sysui::Mode::App);
    assert!(Cable.row(800).is_none() && !Cable.touch(360, 800, true), "its last frame may still be there");
    w.advance_ms(500);
    assert!(Cable.open(), "{:#x}", word());
    let settings = w.open_app("settings");
    w.advance_ms(500);
    assert!(Cable.open());
    assert_eq!(w.app(settings).sys("passcode set"), "ok");
    assert!(Cable.row(800).is_none() && !Cable.touch(360, 800, true), "at once");
    for code in ["1357", "8642"] {
        w.type_code(code);
        assert!(Cable.row(800).is_none() && !Cable.touch(360, 800, true));
    }
    w.type_code("8642");
    w.advance_ms(500);
    assert!(Cable.open());
}

#[test]
fn a_finger_held_from_the_cable_is_lifted_for_the_passcode_pad() {
    let lift = |s, w| unsafe { violet_fogona_usb_lift(s, w, false) };
    let on = USB_TAG | USB_ON | USB_UNLOCKED | USB_CLEAR;
    let held = sample(300, 900, true);
    assert_eq!(lift(held, on), 0, "it may hold while it may touch");
    for w in [0, USB_TAG, on & !USB_ON, on & !USB_UNLOCKED, on & !USB_CLEAR] {
        assert_eq!(lift(held, w), sample(300, 900, false), "lifted where it was");
        // nothing held: nothing to do, and the person's own finger is left alone
        assert_eq!((lift(sample(300, 900, false), w), lift(0, w)), (0, 0));
    }
}

#[test]
fn an_install_has_to_pass_the_worker_and_the_runtime() {
    let pushes = ["game", "bundle/game", "bundle/game\tGame", "data/home.layout", "data/notes/a.txt", "data/.publish-key", "data/.publish-code"];
    let mut w = phone(Some("1357"));
    for name in pushes {
        assert_eq!(Cable.push(&w, name, 0, 65), Push::Stalled, "{name}");
        assert!(!w.rt.usb_may_install(name, 0, &[b'a'; 65]), "the runtime took {name} on its own");
    }
    turn_on(&mut w, Some("1357"));
    for name in pushes {
        assert_eq!(Cable.push(&w, name, 0, 4096), Push::Done, "{name}");
    }
    // Turned off after the data came and before the commit: no commit; and the runtime, which
    // hears of it on its own, would not take one.
    let settings = w.open_app("settings");
    assert!(Cable::ok(0x40, 0x4a));
    assert_eq!(w.app(settings).sys("usb off"), "ok");
    assert!(!Cable::ok(0x40, 0x49) && !w.rt.usb_may_install("game", 4096, &[b'a'; 65]));
}

#[test]
fn a_phone_nobody_has_set_up_takes_its_publishing_keys_once_and_nothing_else() {
    let mut w = phone(None);
    assert!(word() & USB_SETUP != 0 && word() & USB_ON == 0);
    for name in ["data/.publish-key", "data/.publish-code"] {
        assert_eq!(Cable.push(&w, name, 0, 65), Push::Done, "{name}");
        assert_eq!(Cable.push(&w, name, 65, 0), Push::Done);
        for (offset, len) in [(0, 0), (0, 64), (0, 66), (0, 4096), (65, 65), (1, 64), (4096, 0)] {
            assert_eq!(Cable.push(&w, name, offset, len), Push::Refused, "{name} at {offset}, {len} bytes");
        }
    }
    for name in ["game", "bundle/game", "data/agent", "data/.settings", "data/home.layout", "data/publish-key", "data/.publish-key/x", "data//.publish-key", "/data/.publish-key", ".publish-key", ""] {
        assert_eq!(Cable.push(&w, name, 0, 65), Push::Refused, "{name}");
    }
    // Once: the key is there. The same one is taken again, for the cable may have gone before
    // the phone said so, or the disk not have kept it the first time.
    w.rt.fs.writable("/data/.publish-key", true, true, 0).unwrap().extend_from_slice(&[b'a'; 65]);
    assert_eq!(Cable.send(&w, "data/.publish-key", 0, &[b'b'; 65]), Push::Refused);
    assert_eq!(Cable.push(&w, "data/.publish-key", 0, 65), Push::Done);
    assert_eq!(Cable.push(&w, "data/.publish-key", 65, 0), Push::Done, "the block that ends the push that brought it");
    assert_eq!(Cable.push(&w, "data/.publish-code", 0, 65), Push::Done, "the other one has not come yet");
    // A Mac is paired: somebody's phone.
    w.rt.fs.writable("/data/agent", true, true, 0).unwrap().extend_from_slice(b"v1\npeer abc\n");
    for name in ["data/.publish-code", "data/.publish-key"] {
        assert_eq!(Cable.push(&w, name, 0, 65), Push::Refused, "{name}");
    }
    // A passcode is set: the worker does not even take the request.
    let w = phone(Some("1357"));
    assert_eq!(word() & USB_SETUP, 0);
    assert_eq!(Cable.push(&w, "data/.publish-key", 0, 65), Push::Stalled);
    assert!(!w.rt.usb_may_install("data/.publish-key", 0, &[b'a'; 65]));
}

#[test]
fn an_install_is_not_agreed_to_with_a_touch_from_the_cable() {
    let mut w = phone(None);
    let (settings, home, agent) = (w.open_app("settings"), w.open_app("home"), w.open_app("agent"));
    let refused = |w: &mut World| {
        // (this phone has no slot to write: only whether the command may run)
        let update = w.rt.ui_may(settings, "update manifest") == Err("error touch the phone\n");
        let asks = ["update hand", "update manifest", "update keep", "update back"];
        for (app, line) in asks.iter().flat_map(|l| [(settings, *l), (home, *l)]) {
            w.front(Some(app));
            assert_eq!(update, w.rt.ui_may(app, line) == Err("error touch the phone\n"), "{line}");
        }
        for verb in ["offer_accept", "offer_try"] {
            assert_eq!(update, w.app(home).sys(&format!("set agent.cmd home1:{verb}")) == "error touch the phone", "{verb}");
        }
        // the rest of what either says is not the install
        assert_eq!(w.app(home).sys("set agent.cmd home1:talk"), "ok");
        assert_eq!(w.rt.ui_may(settings, "update info"), Ok(()));
        // nor are the Agent's systems, which wait for Display's question
        for line in ["update manifest", "update ask", "update ask try"] {
            assert_eq!(w.rt.ui_may(agent, line), Ok(()), "{line}");
        }
        update
    };
    assert!(!refused(&mut w), "no computer has touched it");
    turn_on(&mut w, None);
    assert!(!refused(&mut w));
    assert!(Cable.touch(360, 800, true) && Cable.touch(360, 800, false));
    w.settle();
    assert!(refused(&mut w) && w.logged("refused: the last touch came from the cable") == 11, "{}", w.log());
    w.advance_secs(58);
    assert!(refused(&mut w));
    // a refused tap does not start the minute anew, and the app can say when it is over
    let left = |w: &mut World| w.app(home).sys("usb").rsplit_once("wait=").and_then(|(_, s)| s.parse::<u32>().ok()).unwrap();
    assert!((1..=2).contains(&left(&mut w)));
    w.advance_secs(3);
    assert_eq!(left(&mut w), 0);
    assert!(!refused(&mut w), "a minute later it is the person's hand again");
    // Sent after the runtime last looked: it looks again as it is asked.
    assert!(Cable.touch(360, 800, true) && Cable.touch(360, 800, false));
    assert!(refused(&mut w));
    w.advance_secs(61);
    assert!(!refused(&mut w));
    // A finger held for longer than that and let go by a bus reset, or by the pad coming up:
    // the app has its release only now.
    for end in [|| Cable.reset(), || Cable::finger(unsafe { violet_fogona_usb_lift(MAILBOX.get(), USB_TAG, false) })] {
        assert!(Cable.touch(360, 800, true));
        w.advance_secs(61);
        end();
        assert!(refused(&mut w));
        w.advance_secs(61);
        Cable.reset();
        assert!(!refused(&mut w), "nothing was held");
    }
    // Moto G Pure: the cable says it itself, and no touch at all was sent.
    trusted_ui::with(|s| s.usb = true);
    assert!(w.app(home).sys("set agent.cmd home1:offer_accept").starts_with("error touch the phone"));
    assert_eq!(w.app(home).sys("set agent.cmd home1:talk"), "ok");
}

#[test]
fn touches_are_counted_however_they_end() {
    let touched = |last, next, test| unsafe { violet_fogona_usb_touched(last, next, test) } != 0;
    let (down, moved, up) = (sample(300, 900, true), sample(310, 900, true), sample(310, 900, false));
    for (last, next) in [(0, down), (down, moved), (moved, up), (0, up), (down, 0)] {
        assert!(touched(last, next, false), "{last:#x} then {next:#x}");
        assert!(!touched(last, next, true), "a test image's touches are as good as a hand's");
    }
    assert!(!touched(up, 0, false) && !touched(0, 0, false));
}

extern "C" {
    fn violet_fogona_ep0_reset(broken: bool);
    fn violet_fogona_ep0_start(ep: u32) -> bool;
    fn violet_fogona_ep0_end(ep: u32);
    fn violet_fogona_ep0_stuck(idle: bool) -> bool;
    fn violet_fogona_ep0_needs_empty(sent: u32, asked: u32) -> bool;
}

/// The Moto G Play's control endpoint (targets/moto-g-play-2024/usb_ep0.h): a request the
/// computer drops half way, or a cable pulled out then, must not be the last one answered.
#[test]
fn fogona_usb_answers_again_after_a_request_that_was_cut_short() {
    let (reset, start) = (|broken| unsafe { violet_fogona_ep0_reset(broken) }, |ep| unsafe { violet_fogona_ep0_start(ep) });
    let end = |ep| unsafe { violet_fogona_ep0_end(ep) };
    let stuck = |idle| unsafe { violet_fogona_ep0_stuck(idle) };
    reset(false);
    for ep in [0, 1] {
        assert!(start(ep));
        // Cut short: ended before the next one, which the controller then takes.
        end(ep);
        assert!(start(ep), "endpoint {ep} never gave its transfer back");
        end(ep);
        end(ep); // nothing under way: nothing to end
    }
    // Waiting for a request, or busy with one: never a reset.
    assert!(start(0));
    assert!((0..100).all(|_| !stuck(true)));
    end(0);
    assert!((0..100).all(|_| !stuck(false)));
    // A controller that refuses each start: a reset after two seconds, and again two seconds
    // later if that did not help.
    reset(true);
    let resets: Vec<usize> = (1..=8).filter(|_| !start(0) && stuck(true)).collect();
    assert_eq!(resets, [4, 8]);
    // One refusal between good starts is not a stuck controller.
    for _ in 0..8 {
        reset(true);
        assert!(!start(0) && !stuck(true));
        reset(false);
        assert!(start(0) && !stuck(true));
    }
}

/// How the computer reads one answer: packets of 64 bytes until one is not full, or it has all
/// it asked for. The phone sends the same number of packets, whatever the length.
#[test]
fn fogona_usb_ends_an_answer_where_the_computer_expects_it() {
    for asked in [2u32, 18, 64, 255, 3584] {
        for sent in 1..=asked {
            let expects = if sent == asked { sent.div_ceil(64) } else { sent / 64 + 1 };
            let sends = sent.div_ceil(64) + unsafe { violet_fogona_ep0_needs_empty(sent, asked) } as u32;
            assert_eq!(sends, expects, "{sent} of {asked}");
        }
    }
}
