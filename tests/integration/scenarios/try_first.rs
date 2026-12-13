//! "Try it first" on the Moto G Play 2024, over the whole phone: the runtime's `update`
//! commands, Display's prompts, the file bridge, Storage's slot writer over the phone's own GPTs
//! (storage/fogona_slot.rs, with the model of its bootloader), the supervisor's check and its
//! request to mark a healthy slot, and the AP watchdog's decision. What the slots' records say at
//! each write is storage/fogona_slot.rs's.
use super::corewait::fogona_start;
use super::ota::{fixture, p256, Handset, Slots};
use super::usb_access::{turn_on, word, Cable};
use crate::open::sysui::Mode;
use crate::ota::{self, Mark, Refusal};
use crate::protocol::*;
use crate::storage::fogona_slot::{BootSlot, FogonaUfs};
use crate::storage::slotwrite::{Approvals, Error, FogonaAbUpdater, FogonaSlotMedium, Sector};

extern "C" {
    fn violet_fogona_mark_result(ok: bool, answer: u32) -> u32;
}
const HELD: u32 = 4;

type Phone = (FogonaUfs, FogonaAbUpdater);
impl Slots for Phone {
    type Medium = FogonaUfs;
    type Writer = FogonaAbUpdater;
    fn split(&mut self) -> (&mut FogonaUfs, &mut FogonaAbUpdater) {
        (&mut self.0, &mut self.1)
    }
    fn info(&mut self) -> u32 {
        self.1.info(&mut self.0)
    }
    fn hash(&mut self, first: u32, count: u32) -> Result<u32, Error> {
        self.1.hash(&mut self.0, first, count)
    }
    fn flush(&mut self) -> Result<(), ()> {
        self.0.flush_target()
    }
    fn write(&mut self, first: u32, sectors: &mut [Sector]) -> Result<(), Error> {
        self.1.write_bytes(&mut self.0, first, sectors.as_flattened())
    }
    fn read(&mut self, first: u32, sectors: &mut [Sector]) -> Result<(), Error> {
        self.1.read_bytes(&mut self.0, first, sectors.as_flattened_mut())
    }
    fn request(&mut self, apply: bool, sectors: &mut u32, key: &mut u32) -> Result<u32, u32> {
        let m = self.1.manifest(&mut self.0).map_err(|_| 8u32)?;
        *key = u32::from_le_bytes(m[4..8].try_into().unwrap());
        // verify.rs's numbers.
        let why = |r| match r {
            Refusal::Format => 1u32,
            Refusal::Signature => 4,
            Refusal::Version => 5,
            Refusal::Digest => 7,
            Refusal::Approval => 10,
            other => panic!("{other:?}"),
        };
        let sha = crate::open::sha256;
        let checked = ota::check_owner(&m, ota::TARGET_FOGONA, 4, self.1.capacity(), sha, p256).map_err(why)?;
        *sectors = checked.sectors();
        ota::approved(&m, Approvals::<FogonaUfs>::staged(&mut self.1).approved().as_ref(), sha).map_err(why)?;
        if apply {
            let digest = self.1.digest(*sectors).map_err(|_| 8u32)?;
            ota::matches(&checked, &digest).map_err(why)?;
            self.1.switch(&mut self.0, *sectors, &digest).map_err(|_| 9u32)?;
        }
        Ok(checked.version)
    }
    fn can_go_back(&mut self) -> Result<bool, Error> {
        self.1.can_go_back(&mut self.0)
    }
    fn approve_back(&mut self) -> Result<(), Error> {
        self.1.approve_back(&mut self.0)
    }
    fn go_back(&mut self) -> Result<(), Error> {
        self.1.go_back(&mut self.0)
    }
    fn restarted(&mut self) -> Phone {
        let mut dev = self.0.clone();
        dev.power_on();
        let updater = dev.updater();
        (dev, updater)
    }
}

/// A phone that has always run what is in slot A.
fn phone() -> Handset<Phone> {
    let (mut dev, stamp, _) = FogonaUfs::new(BootSlot::A, 0x11, 0x22);
    dev.open_ab(&stamp).unwrap();
    let updater = dev.updater();
    Handset::with((dev, updater))
}

/// This start, second by second: the supervisor finds it healthy after 20 s (unless it froze at
/// `frozen`) and asks Storage to mark the slot, and the watchdog is served, left alone or
/// switched off. When the watchdog reset the phone, and whether it was switched off.
fn run(h: &Handset<Phone>, seconds: u64, frozen: u64) -> (Option<u64>, bool) {
    let slots = h.slots.clone();
    let trial = !slots.borrow_mut().0.running_proven().unwrap();
    let state = std::cell::RefCell::new((Mark::new(), 0u32));
    fogona_start(seconds, |s| s < frozen, |_| trial, |s| {
        let (mark, result) = &mut *state.borrow_mut();
        if mark.due(s >= 20, s as u32) {
            let (disk, updater) = &mut *slots.borrow_mut();
            let answer = disk.healthy(updater);
            *result = unsafe { violet_fogona_mark_result(answer.is_ok(), answer.unwrap_or(0)) };
            mark.result(answer.is_ok(), s as u32, 1);
            if *result == HELD {
                mark.hold();
            }
        }
        *result
    })
}

const HOUR: u64 = 3600;
const NEVER: u64 = u64::MAX;
const OWNERS: &str = "owner-try.manifest";

/// The owner's system goes to the phone and is applied, asked about with `ask`.
fn send(h: &mut Handset<Phone>, ask: &str) {
    let image = fixture("try.bin");
    assert_eq!(h.put("agent", &fixture(OWNERS), "update manifest"), "ok 1");
    assert_eq!(h.sys("agent", ask), "ok pending");
    assert_eq!(h.w.mode(), Mode::Prompt);
    h.w.answer_prompt(true);
    assert_eq!(h.sys("agent", "update answer"), "allowed");
    assert_eq!(h.send("agent", &image), "ok 16");
    assert_eq!(h.sys("agent", "update apply"), "ok version=5 system=4 sectors=16 key=3");
}
fn state(h: &mut Handset<Phone>) -> String {
    let info = h.sys("settings", "update info");
    info[info.find("running=").unwrap()..].to_string()
}
/// A phone that has restarted into the system its owner tries.
fn trying() -> Handset<Phone> {
    let mut h = phone();
    assert_eq!(state(&mut h), "running=a trial=0 try=can");
    send(&mut h, "update ask try");
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=b trial=1 try=checking");
    h
}

#[test]
fn a_healthy_try_runs_for_as_long_as_its_owner_likes_and_a_restart_goes_back() {
    let mut h = trying();
    assert_eq!(run(&h, 24 * HOUR, NEVER), (None, true), "no limit, and no watchdog, from 20 s on");
    assert_eq!(state(&mut h), "running=b trial=1 try=on");
    // A restart, with nobody doing anything.
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=a trial=1 try=can");
    assert_eq!(run(&h, HOUR, NEVER), (None, true));
    assert_eq!(state(&mut h), "running=a trial=0 try=can");
    let h = h.reboot();
    assert_eq!(h.slots.borrow().0.running, BootSlot::A);
}

#[test]
fn a_try_that_freezes_before_it_has_run_well_goes_back_by_itself() {
    for frozen in [0, 1, 19] {
        let h = trying();
        let (reset, off) = run(&h, HOUR, frozen);
        assert!(!off && reset.is_some_and(|s| s <= frozen + 30), "frozen at {frozen}: {reset:?}");
        let mut h = h.reboot();
        assert_eq!(state(&mut h), "running=a trial=1 try=can");
    }
}

#[test]
fn a_kept_try_stays_and_settings_still_goes_back() {
    let mut h = trying();
    // Nothing to keep before it has run well.
    assert_eq!(h.sys("home", "update keep"), "error nothing to keep");
    run(&h, HOUR, NEVER);
    // The Agent speaks for the Mac, and any app for itself: neither keeps a system...
    assert_eq!(h.sys("agent", "update keep"), "error only Settings and Home keep a system");
    assert_eq!(h.sys("notes", "update keep"), "error not allowed (needs system)");
    // ...nor does the Open Runtime itself, which holds them: Storage takes it from Display alone.
    let forged = Message::new(STORAGE_OWNER_OS + 5, 0, 0);
    assert_eq!(crate::storage::serve_owner_os(3, forged).op, DENIED);
    assert_eq!(state(&mut h), "running=b trial=1 try=on");

    assert_eq!(h.sys("home", "update keep"), "ok pending");
    assert_eq!((h.w.mode(), h.sys("home", "update answer")), (Mode::Prompt, "pending".into()));
    h.w.answer_prompt(false);
    assert_eq!((h.sys("home", "update answer"), state(&mut h).as_str()), ("denied".into(), "running=b trial=1 try=on"));
    assert_eq!(h.sys("settings", "update keep"), "ok pending");
    h.w.answer_prompt(true);
    assert_eq!((h.sys("settings", "update answer"), state(&mut h).as_str()), ("allowed".into(), "running=b trial=0 try=can"));
    assert_eq!(h.sys("home", "update keep"), "error nothing to keep", "kept already");

    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=b trial=0 try=can");
    assert_eq!((h.sys("settings", "update can-back"), h.sys("settings", "update back")), ("ok yes".into(), "ok pending".into()));
    h.w.answer_prompt(true);
    assert_eq!(h.sys("settings", "update back-apply"), "ok");
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=a trial=1 try=can", "back for good, not a try");
}

/// The image was allowed with the passcode, and keeping it installs and erases nothing: the
/// unlocked phone and Display's own button are enough. Trying one asks for it, as installing does.
#[test]
fn trying_asks_for_the_passcode_and_keeping_does_not() {
    let with_passcode = |h: &mut Handset<Phone>| {
        let settings = h.w.open_app("settings");
        assert_eq!(h.w.app(settings).sys("passcode set"), "ok");
        h.w.settle();
        h.w.enter("1357");
        h.w.enter("1357");
    };
    let mut h = phone();
    with_passcode(&mut h);
    assert_eq!(h.put("agent", &fixture(OWNERS), "update manifest"), "ok 1");
    assert_eq!(h.sys("agent", "update ask try"), "ok pending");
    h.w.answer_prompt(true);
    assert_eq!((h.w.mode(), h.sys("agent", "update answer")), (Mode::Entry, "pending".into()));
    h.w.enter("1357");
    assert_eq!(h.sys("agent", "update answer"), "allowed");

    let mut h = trying();
    with_passcode(&mut h);
    run(&h, HOUR, NEVER);
    // The screen going off over the prompt is a no, and a locked phone is not asked.
    assert_eq!(h.sys("home", "update keep"), "ok pending");
    crate::open::trusted_ui::screen_off();
    crate::open::trusted_ui::screen_on();
    h.w.settle();
    assert!(h.w.locked());
    assert_eq!(h.sys("home", "update keep"), "error busy");
    h.w.enter("1357");
    assert_eq!((h.sys("home", "update answer"), state(&mut h).as_str()), ("denied".into(), "running=b trial=1 try=on"));
    assert_eq!(h.sys("home", "update keep"), "ok pending");
    h.w.answer_prompt(true);
    assert_eq!((h.w.mode(), h.sys("home", "update answer")), (Mode::App, "allowed".into()));
    assert_eq!(state(&mut h), "running=b trial=0 try=can");
}

#[test]
fn while_trying_the_system_before_is_not_written_over() {
    const NO: &str = "error trying a system";
    for well in [false, true] {
        let mut h = trying();
        if well {
            run(&h, HOUR, NEVER);
        }
        let before = h.slots.borrow_mut().0.image(BootSlot::A);
        for app in ["settings", "home", "agent"] {
            assert_eq!(h.put(app, &fixture(OWNERS), "update manifest"), NO, "{app}");
            for line in ["update ask", "update ask try", "update apply", "update back", "update back-apply"] {
                assert_eq!(h.sys(app, line), NO, "{app}: {line}");
            }
        }
        assert_eq!(h.send("settings", &fixture("try.bin")), NO);
        assert_eq!(h.sys("settings", "update can-back"), "ok no");
        // Told of nothing but the runtime's refusals, Storage refuses too.
        let (disk, updater) = &mut *h.slots.borrow_mut();
        assert_eq!(updater.write_bytes(disk, 0, &fixture("try.bin")), Err(Error::Trial));
        assert!(disk.image(BootSlot::A) == before);
    }
    // Kept, the phone takes the next one.
    let mut h = trying();
    run(&h, HOUR, NEVER);
    assert_eq!(h.sys("home", "update keep"), "ok pending");
    h.w.answer_prompt(true);
    send(&mut h, "update ask try");
    assert_eq!(state(&mut h.reboot()), "running=a trial=1 try=checking");
}

/// One read of a slot's record that fails is not an answer: the system is neither said to be kept
/// nor to be no try.
#[test]
fn a_record_that_cannot_be_read_says_nothing_of_the_try() {
    let mut h = trying();
    run(&h, HOUR, NEVER);
    for slot in [BootSlot::A, BootSlot::B] {
        h.slots.borrow_mut().0.blind = Some(slot);
        assert_eq!(h.sys("settings", "update info"), "error the slots cannot be read now", "{slot:?}");
        assert_eq!(h.sys("settings", "update can-back"), "ok no");
        assert_eq!(h.put("agent", &fixture(OWNERS), "update manifest"), "error the slots cannot be read now");
        h.slots.borrow_mut().0.blind = None;
        assert_eq!(state(&mut h), "running=b trial=1 try=on");
    }
}

/// The kind of yes is Storage's to hold: a yes to a try arms no more than a try, and it is none
/// to an install, for which the person is asked again.
#[test]
fn a_yes_to_a_try_is_no_yes_to_an_install() {
    let mut h = phone();
    assert_eq!(h.put("agent", &fixture(OWNERS), "update manifest"), "ok 1");
    for (ask, words) in [("update ask try", crate::open::sysui::CAP_OWNER_TRY), ("update ask", crate::open::sysui::CAP_OWNER_OS), ("update ask try", crate::open::sysui::CAP_OWNER_TRY)] {
        assert_eq!(h.sys("agent", ask), "ok pending");
        assert_eq!(h.w.mode(), Mode::Prompt, "{ask}: asked about");
        assert_eq!(crate::display::with(|d, _| d.ui.prompt.unwrap().cap), words);
        h.w.answer_prompt(true);
        assert_eq!(h.sys("agent", "update answer"), "allowed");
    }
    assert_eq!(h.sys("agent", "update ask"), "ok pending");
    h.w.answer_prompt(false);
    assert_eq!(h.sys("agent", "update answer"), "denied");
    // (Storage still holds the yes to a try)
    assert_eq!(h.send("agent", &fixture("try.bin")), "ok 16");
    assert!(h.sys("agent", "update apply").starts_with("ok version=5"));
    assert_eq!(state(&mut h.reboot()), "running=b trial=1 try=checking");

    // The ordinary update, as ever: it marks itself, and no later restart undoes it.
    let mut h = phone();
    send(&mut h, "update ask");
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=b trial=1 try=can");
    run(&h, HOUR, NEVER);
    assert_eq!(state(&mut h), "running=b trial=0 try=can");
}

/// Storage alone remembers that a try ran well, until it starts again; the supervisor then says
/// so again, and asks no more than once of a slot that is marked.
#[test]
fn a_storage_that_starts_again_is_told_again_that_the_try_ran_well() {
    let mut h = trying();
    run(&h, HOUR, NEVER);
    {
        let slots = &mut *h.slots.borrow_mut();
        slots.1 = slots.0.updater();
    }
    assert_eq!(state(&mut h), "running=b trial=1 try=checking");
    let mut mark = Mark::new();
    assert!(mark.due(true, 1));
    mark.result(true, 1, 1);
    mark.hold();
    assert!(!mark.due(true, 2));
    mark.restart();
    assert!(!mark.due(false, 3) && mark.due(true, 4), "held: asked again after a restart");
    mark.result(true, 4, 1);
    mark.restart();
    assert!(!mark.due(true, 5), "marked: not again");
}

/// A phone whose board cannot: it says so, refuses, and everything else is as before.
#[test]
fn a_phone_without_tries_says_so() {
    let mut h = Handset::with(super::ota::factory());
    let info = h.sys("settings", "update info");
    assert!(info.ends_with("running=a trial=0 try=no"), "{info}");
    assert_eq!(h.put("agent", &fixture("owner.manifest"), "update manifest"), "ok 1");
    assert_eq!(h.sys("agent", "update ask try"), "error this phone cannot try a system");
    assert_eq!((h.sys("agent", "update ask now"), h.w.mode()), ("error usage: update ask [try]".into(), Mode::App));
    assert_eq!(h.sys("settings", "update keep"), "error nothing to keep");
    assert_eq!(h.sys("agent", "update ask"), "ok pending");
}

/// Trying and keeping are Display's questions like any other: with USB access on, a computer on
/// the cable neither sees them nor taps them, and it does not raise Keep or Go back in the
/// person's place either.
#[test]
fn a_computer_on_the_cable_neither_tries_nor_keeps_a_system() {
    const HAND: &str = "error touch the phone";
    let closed = |h: &Handset<Phone>| {
        assert_eq!((h.w.mode(), word() & USB_CLEAR), (Mode::Prompt, 0), "{}", h.w.log());
        assert!((0..1600).step_by(100).all(|y| Cable.row(y).is_none()) && !Cable.touch(540, 1400, true));
    };
    let mut h = phone();
    turn_on(&mut h.w, None);
    assert!(Cable.open());
    assert_eq!(h.put("agent", &fixture(OWNERS), "update manifest"), "ok 1");
    // (what Home tapped for the Mac's system is refused before this: scenarios/usb_access.rs)
    assert_eq!(h.sys("agent", "update ask try"), "ok pending");
    closed(&h);
    h.w.advance_secs(5);
    closed(&h);
    h.w.answer_prompt(true);
    assert_eq!(h.sys("agent", "update answer"), "allowed");
    assert!(Cable.row(800).is_none(), "its last frame may still be there");
    h.w.advance_ms(500);
    assert!(Cable.open());
    assert_eq!(h.send("agent", &fixture("try.bin")), "ok 16");
    assert!(h.sys("agent", "update apply").starts_with("ok version=5"));

    let mut h = h.reboot();
    run(&h, HOUR, NEVER);
    h.w.advance_ms(500);
    assert_eq!(state(&mut h), "running=b trial=1 try=on");
    assert!(Cable.touch(540, 1400, true) && Cable.touch(540, 1400, false), "{:#x}", word());
    for app in ["home", "settings"] {
        for line in ["update hand", "update keep", "update back"] {
            assert_eq!((h.sys(app, line).as_str(), h.w.mode()), (HAND, Mode::App), "{app}: {line}");
        }
    }
    assert_eq!(state(&mut h), "running=b trial=1 try=on");
    h.w.advance_secs(61);
    assert_eq!((h.sys("home", "update hand"), h.sys("home", "update keep")), ("ok".into(), "ok pending".into()));
    closed(&h);
    h.w.answer_prompt(true);
    assert_eq!((h.sys("home", "update answer"), state(&mut h).as_str()), ("allowed".into(), "running=b trial=0 try=can"));
}

/// USB access is in the key block that both systems open, so a try shows the switch as ever, and
/// what is changed there is not undone by going back.
#[test]
fn usb_access_changed_during_a_try_lasts_after_going_back() {
    let mut h = trying();
    run(&h, HOUR, NEVER);
    assert_eq!(h.sys("settings", "usb"), "on=0 busy=0 here=1 wait=0");
    turn_on(&mut h.w, None);
    assert!(Cable.open());
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=a trial=1 try=can");
    h.w.advance_ms(500);
    assert_eq!(h.sys("settings", "usb"), "on=1 busy=0 here=1 wait=0");
    assert!(Cable.open());
    run(&h, HOUR, NEVER);

    send(&mut h, "update ask try");
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=b trial=1 try=checking");
    let settings = h.w.open_app("settings");
    assert_eq!(h.w.app(settings).sys("usb off"), "ok");
    let mut h = h.reboot();
    assert_eq!(state(&mut h), "running=a trial=1 try=can");
    h.w.advance_ms(500);
    assert_eq!(h.sys("settings", "usb"), "on=0 busy=0 here=1 wait=0");
    assert!(Cable.shut());
}
