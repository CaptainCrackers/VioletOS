//! Hardware protection end to end: Settings' request, the trusted UI's pads
//! and recovery code (trusted.rs, server.rs), Storage's key block
//! (mount.rs, crypt/) and a key store played behind the page Display shares
//! with the key service (display.rs `KeyStore`), across restarts. The key
//! store's own messages are tested in services/fingerprint/tests/host.rs.
use crate::display::trusted::{Step, CODE_LEN, NEXT_RECT, PAGE_CANCEL_RECT};
use crate::display::{key_store, set_key_store, KeyStore};
use crate::open::trusted_ui::opened;
use crate::protocol::{Message, EXECUTE, SCREEN_LOCK, SCREEN_PASSCODE, SCREEN_SNAPSHOT, SNAPSHOT_BEGIN, SNAPSHOT_BEGIN_GRANTED, SNAPSHOT_PROTECTED};
use crate::testdisk::TestDisk;
use crate::world::*;

const NOTE: &[u8] = b"city=Lisbon\n";
const KEY_BLOCK: usize = 1120 + crate::storage::volume::HEADER as usize;

fn step() -> Option<Step> {
    crate::display::with(|d, _| d.ui.pass.step)
}
fn note() -> &'static str {
    crate::display::with(|d, _| d.ui.pass.note)
}
fn tap(w: &mut World, [x, y, rw, rh]: [u32; 4]) {
    w.advance_ms(800);
    w.tap((x + rw / 2) as i32, (y + rh / 2) as i32);
    w.settle();
}
/// The bar at the foot of the pad: CANCEL, or the lock screen's USE RECOVERY CODE.
fn foot(w: &mut World) {
    tap(w, crate::open::sysui::pad_rect(12));
}
fn asks(w: &mut World, line: &str) -> String {
    // (the one already running, as a tap on its icon)
    let running = w.rt.apps.iter().position(|a| a.as_ref().is_some_and(|a| a.path == "/apps/settings"));
    let settings = match running {
        Some(i) => {
            w.front(Some(i));
            w.settle();
            i
        }
        None => w.open_app("settings"),
    };
    let r = w.app(settings).sys(line);
    w.settle();
    r
}
fn hw(w: &mut World) -> String {
    let r = asks(w, "passcode");
    w.front(None);
    r.split_whitespace().last().unwrap().to_string()
}
/// For the eye: HW_PICTURES=DIR keeps the screen there.
fn picture(name: &str) {
    let Ok(dir) = std::env::var("HW_PICTURES") else { return };
    let mut out = format!("P6 {} {} 255\n", crate::kernel::WIDTH, crate::kernel::HEIGHT).into_bytes();
    crate::display::with(|_, b| b.screen[..crate::kernel::WIDTH * crate::kernel::HEIGHT].iter().for_each(|p| out.extend(&p.to_be_bytes()[1..])));
    std::fs::write(format!("{dir}/{name}.ppm"), out).unwrap();
}
/// A phone with a key store, the passcode 1357 and a file.
fn phone() -> World {
    set_key_store(Some(KeyStore::new(7)));
    let mut w = World::boot(Image::new());
    assert_eq!(asks(&mut w, "passcode set"), "ok");
    w.type_code("1357");
    w.type_code("1357");
    let settings = w.open_app("settings");
    w.app(settings).write_file("/data/settings.city", NOTE).unwrap();
    assert_eq!(hw(&mut w), "hw=off");
    w
}
fn read(w: &World) -> bool {
    w.rt.fs.contents("/data/settings.city") == Some(NOTE)
}
/// Settings > Hardware protection, up to the code on screen: the code.
fn stage(w: &mut World) -> String {
    assert_eq!(asks(w, "passcode protect"), "ok");
    assert_eq!(step(), Some(Step::Protect(true)));
    let private = |_: &mut World| crate::display::with(|d, b| (std::mem::take(&mut b.hiding), d.hidden()));
    assert_eq!(private(w), (2, 2), "USB does not say where the finger is on the keys");
    w.enter("1357");
    assert_eq!(step(), Some(Step::ShowCode), "{}", note());
    assert_eq!(private(w), (3, 3), "nor what the screen shows, from before it is drawn");
    String::from_utf8(crate::display::with(|d, _| d.ui.pass.code().unwrap().to_vec())).unwrap()
}
fn protect(w: &mut World) -> String {
    let code = stage(w);
    picture("code");
    tap(w, NEXT_RECT);
    assert_eq!(step(), Some(Step::TypeCode));
    w.type_code(&code.to_lowercase());
    assert_eq!(step(), None, "{}", note());
    assert_eq!(crate::display::with(|d, b| { b.hiding = 0; d.hidden() }), 0, "and when it is gone");
    assert_eq!(hw(w), "hw=restart");
    code
}
/// Protected, finished by a restart.
fn protected() -> (World, String) {
    let mut w = phone();
    let code = protect(&mut w);
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("1357");
    assert!(opened() && read(&w), "{}", note());
    assert_eq!(hw(&mut w), "hw=on");
    (w, code)
}
fn recover(w: &mut World, code: &str) {
    foot(w);
    assert_eq!(step(), Some(Step::Recover));
    w.type_code(code);
}

#[test]
fn it_goes_on_at_the_restart_and_the_passcode_then_needs_the_key_store() {
    let (w, _) = protected();
    let uses = key_store(|k| k.uses);
    let mut w = w.reboot();
    assert!(w.locked() && !opened());
    w.advance_secs(31);
    w.enter("1357");
    assert!(opened() && read(&w));
    assert_eq!(key_store(|k| k.uses), uses + 1, "one answer of the key store opened it");
    // Once open, the lock screen does not ask it again.
    crate::open::trusted_ui::call(Message::new(EXECUTE, SCREEN_LOCK, 0));
    w.enter("1357");
    assert!(!w.locked());
    assert_eq!(key_store(|k| k.uses), uses + 1);
}

#[test]
fn without_this_phones_key_store_the_right_passcode_opens_nothing() {
    let (image, kept) = protected().0.shutdown();
    let disk = kept.disk.clone().unwrap().image();
    for k in [None, Some(KeyStore::new(8)), Some(KeyStore { refuses: true, ..KeyStore::new(7) })] {
        let none = k.is_none();
        set_key_store(k);
        let copy = Some(TestDisk::from_image(disk.clone()));
        let mut w = World::boot_with(image.clone(), Persisted { disk: copy, ..kept.clone() }, 3);
        w.enter("1357");
        assert!(w.locked() && !opened());
        assert_eq!(note(), if none { "KEY STORE SILENT - TRY AGAIN" } else { "KEY REFUSED - USE RECOVERY CODE" });
    }
}

#[test]
fn the_key_store_waits_and_the_lock_screen_says_how_long() {
    let (w, _) = protected();
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("2468");
    assert_eq!(w.logged("trusted ui: wrong passcode"), 1);
    w.enter("1357");
    assert!(w.locked(), "typed inside the wait: not checked");
    assert_eq!(note(), "WAIT");
    w.advance_secs(31);
    assert_eq!(note(), "", "the wait is over: nothing to wait for is said");
    w.enter("1357");
    assert!(!w.locked() && read(&w), "{}", note());
}

#[test]
fn a_silent_key_store_is_given_up_on_and_is_no_wrong_passcode() {
    let (w, _) = protected();
    let mut w = w.reboot();
    key_store(|k| k.silent = true);
    w.advance_secs(31);
    w.enter("1357");
    for _ in 0..20 {
        w.advance_secs(1);
        w.settle();
    }
    assert!(w.locked());
    assert_eq!((note(), w.logged("trusted ui: wrong passcode")), ("KEY STORE SILENT - TRY AGAIN", 0));
    // The request it gave up on uses no key when the service comes back.
    key_store(|k| k.silent = false);
    w.enter("1357");
    assert!(!w.locked() && read(&w), "{}", note());
}

#[test]
fn before_the_code_is_typed_back_nothing_changes() {
    let mut w = phone();
    // Cancelled while the code is up, or a code typed wrong, then cancelled.
    stage(&mut w);
    tap(&mut w, PAGE_CANCEL_RECT);
    assert_eq!(step(), None);
    assert_eq!(hw(&mut w), "hw=off");
    w.advance_secs(31);
    stage(&mut w);
    tap(&mut w, NEXT_RECT);
    w.type_code("000000000000000000000000");
    assert_eq!((step(), note()), (Some(Step::ShowCode), "THAT WAS NOT THE CODE"));
    tap(&mut w, PAGE_CANCEL_RECT);
    let mut w = w.reboot();
    set_key_store(None);
    w.enter("1357");
    assert!(!w.locked() && read(&w), "the passcode alone, as before");
}

#[test]
fn a_key_that_does_not_survive_the_restart_leaves_the_old_way_in() {
    let mut w = phone();
    protect(&mut w);
    let mut w = w.reboot();
    key_store(|k| k.refuses = true);
    w.advance_secs(31);
    w.enter("1357");
    assert!(!w.locked() && read(&w));
    assert_eq!(hw(&mut w), "hw=restart", "not finished");
    // Settings can call it off.
    assert_eq!(asks(&mut w, "passcode unprotect"), "ok");
    w.enter("1357");
    assert_eq!(hw(&mut w), "hw=off");
    // Nor does it finish when only user space was started again.
    key_store(|k| (k.refuses, k.cold) = (false, false));
    w.advance_secs(31);
    protect(&mut w);
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("1357");
    assert!(!w.locked());
    assert_eq!(hw(&mut w), "hw=restart");
}

#[test]
fn the_recovery_code_opens_it_and_a_new_passcode_follows() {
    let (w, code) = protected();
    // The key store lost its key, and the passcode is forgotten.
    set_key_store(Some(KeyStore::new(9)));
    let mut w = w.reboot();
    picture("locked");
    foot(&mut w);
    for k in code.to_lowercase().bytes().take(9) {
        crate::display::with(|d, _| d.ui.pass.key(if k.is_ascii_digit() { k - b'0' } else { k }, 0));
    }
    foot(&mut w);
    recover(&mut w, "0123456789ABCDEFGHJKMNPQ");
    picture("recover");
    assert!(w.locked() && !opened());
    assert_eq!(note(), "THAT IS NOT THE CODE");
    w.type_code(&code);
    assert!(opened() && read(&w), "{}", note());
    // A new passcode is asked for, with no way round it.
    assert_eq!(step(), Some(Step::New));
    foot(&mut w);
    assert_eq!(step(), Some(Step::New));
    w.type_code("8642");
    w.type_code("8642");
    assert_eq!((step(), hw(&mut w).as_str()), (None, "hw=on"));
    // The next start: the new passcode with the new key store.
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("1357");
    assert!(w.locked());
    w.advance_secs(31);
    w.enter("8642");
    assert!(!w.locked() && read(&w), "{}", note());
    // The same code still works.
    let mut w = w.reboot();
    recover(&mut w, &code);
    assert!(opened() && read(&w));
}

#[test]
fn recovery_left_half_way_can_be_done_again() {
    let (w, code) = protected();
    let mut w = w.reboot();
    recover(&mut w, &code);
    assert_eq!(step(), Some(Step::New));
    // The screen goes off before a new passcode is typed.
    crate::open::trusted_ui::call(Message::new(EXECUTE, SCREEN_LOCK, 0));
    assert!(w.locked());
    recover(&mut w, &code);
    w.type_code("8642");
    w.type_code("8642");
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("8642");
    assert!(!w.locked() && read(&w), "{}", note());
}

#[test]
fn with_no_key_store_left_recovery_still_leaves_a_phone_that_works() {
    let (w, code) = protected();
    set_key_store(None);
    let mut w = w.reboot();
    recover(&mut w, &code);
    w.type_code("8642");
    w.type_code("8642");
    assert_eq!(step(), Some(Step::Unprotected), "said on screen: {}", note());
    picture("unprotected");
    tap(&mut w, NEXT_RECT);
    assert_eq!((step(), hw(&mut w).as_str()), (None, "hw=none"));
    let mut w = w.reboot();
    w.enter("8642");
    assert!(!w.locked() && read(&w));
}

#[test]
fn a_damaged_key_block_is_recovered() {
    let (w, code) = protected();
    let (image, kept) = w.shutdown();
    let disk: TestDisk = kept.disk.clone().unwrap();
    for copy in 0..2 {
        disk.0.borrow_mut().image[(KEY_BLOCK + copy) * 512 + 70] ^= 1;
    }
    let mut w = World::boot_with(image, kept, 4);
    assert!(w.locked() && !opened());
    assert_eq!(note(), "KEY LOST - USE RECOVERY CODE");
    recover(&mut w, &code);
    w.type_code("8642");
    w.type_code("8642");
    assert_eq!(hw(&mut w), "hw=on");
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("8642");
    assert!(!w.locked() && read(&w), "{}", note());
}

#[test]
fn the_passcode_changes_and_protection_goes_off() {
    let (mut w, code) = protected();
    w.advance_secs(31);
    // A silent key store: the old passcode stays.
    key_store(|k| k.silent = true);
    asks(&mut w, "passcode set");
    w.enter("1357");
    w.enter("8642");
    w.enter("8642");
    for _ in 0..12 {
        w.advance_secs(1);
        w.settle();
    }
    assert_eq!((step(), note()), (Some(Step::New), "KEY STORE SILENT - NOT CHANGED"));
    key_store(|k| k.silent = false);
    w.enter("8642");
    w.enter("8642");
    assert_eq!((step(), hw(&mut w).as_str()), (None, "hw=on"), "{}", note());
    let mut w = w.reboot();
    w.advance_secs(31);
    w.enter("8642");
    assert!(!w.locked(), "{}", note());
    // Off: from then on the passcode alone, and the code opens nothing.
    assert_eq!(asks(&mut w, "passcode unprotect"), "ok");
    w.enter("8642");
    assert_eq!(hw(&mut w), "hw=off");
    set_key_store(None);
    let mut w = w.reboot();
    assert_eq!(crate::display::with(|d, _| d.ui.pass.foot()), None);
    w.enter("8642");
    assert!(!w.locked() && read(&w));
    let _ = code;
}

#[test]
fn the_code_is_not_in_a_screenshot_nor_left_behind() {
    let mut w = phone();
    let code = stage(&mut w);
    let mut m = Message::new(EXECUTE, SCREEN_SNAPSHOT, SNAPSHOT_BEGIN);
    m.data[0] = 9;
    let r = crate::open::trusted_ui::call(m);
    assert_eq!(r.op, SNAPSHOT_PROTECTED);
    tap(&mut w, PAGE_CANCEL_RECT);
    assert_eq!(crate::display::with(|d, _| d.ui.pass.code().is_none()), true);
    let disk = crate::storage::disk().unwrap().image();
    assert!(!disk.windows(code.len()).any(|x| x == code.as_bytes()));
}

#[test]
fn a_lock_takes_the_typed_code_off_the_glass_before_any_screenshot() {
    let (w, code) = protected();
    let mut w = w.reboot();
    foot(&mut w);
    assert_eq!(step(), Some(Step::Recover));
    // (one key short of the whole code, and never OK)
    use crate::open::sysui::{kb_key, KB_KEYS};
    for k in code[..CODE_LEN - 1].to_lowercase().bytes() {
        let k = if k.is_ascii_digit() { k - b'0' } else { k };
        let at = (0..KB_KEYS + 2).map(kb_key).find(|(c, _)| *c == k).unwrap().1;
        tap(&mut w, at);
    }
    picture("typed");
    let rows = |_: &World| crate::display::with(|_, b| b.screen[320 * crate::kernel::WIDTH..430 * crate::kernel::WIDTH].to_vec());
    let typed = rows(&w);
    // The Open Runtime locks, then asks at once for a picture nobody confirms.
    let call = crate::open::trusted_ui::call;
    call(Message::new(EXECUTE, SCREEN_LOCK, 0));
    assert_eq!(step(), Some(Step::Unlock));
    assert_ne!(rows(&w), typed, "the lock screen was drawn again");
    let ground = rows(&w)[0];
    assert!(rows(&w).iter().all(|&p| p == ground), "nothing of the code is left there");
    let mut m = Message::new(EXECUTE, SCREEN_SNAPSHOT, SNAPSHOT_BEGIN_GRANTED);
    m.data[0] = 9;
    let _ = call(m);
}

#[test]
fn after_a_recovery_no_old_delay_holds_the_new_passcode() {
    let (w, code) = protected();
    let mut w = w.reboot();
    for _ in 0..7 {
        w.advance_secs(3700);
        w.enter("2468");
    }
    recover(&mut w, &code);
    w.type_code("8642");
    w.type_code("8642");
    assert_eq!((step(), hw(&mut w).as_str()), (None, "hw=on"), "{}", note());
    crate::open::trusted_ui::call(Message::new(EXECUTE, SCREEN_LOCK, 0));
    w.enter("8642");
    assert!(!w.locked(), "{}", note());
}

#[test]
fn a_new_passcode_before_the_restart_cancels_protection_and_says_so() {
    let mut w = phone();
    let code = protect(&mut w);
    asks(&mut w, "passcode set");
    w.enter("1357");
    w.enter("864213");
    w.enter("864213");
    assert_eq!(step(), Some(Step::Unprotected));
    tap(&mut w, NEXT_RECT);
    w.front(None);
    assert_eq!((step(), hw(&mut w).as_str()), (None, "hw=off"));
    // The same after a recovery that came before it was finished.
    w.advance_secs(31);
    asks(&mut w, "passcode protect");
    w.enter("864213");
    let code2 = String::from_utf8(crate::display::with(|d, _| d.ui.pass.code().unwrap().to_vec())).unwrap();
    assert_ne!(code, code2);
    tap(&mut w, NEXT_RECT);
    w.type_code(&code2);
    let mut w = w.reboot();
    recover(&mut w, &code2);
    w.type_code("1357");
    w.type_code("1357");
    assert_eq!(step(), Some(Step::Unprotected));
}

#[test]
fn someone_still_tapping_ok_does_not_dismiss_the_notice() {
    let (w, code) = protected();
    key_store(|k| k.silent = true);
    let mut w = w.reboot();
    recover(&mut w, &code);
    w.type_code("8642");
    w.enter("8642");
    for _ in 0..30 {
        w.key(11);
    }
    assert_eq!(step(), Some(Step::Unprotected));
    tap(&mut w, NEXT_RECT);
    assert_eq!(step(), None);
}

#[test]
fn the_pad_says_what_the_passcode_is_for() {
    let (mut w, _) = protected();
    let mut said = Vec::new();
    for value in [0, 1, 3] {
        let mut m = Message::new(EXECUTE, SCREEN_PASSCODE, value);
        m.data = core::array::from_fn(|i| i as u8);
        crate::open::trusted_ui::call(m);
        assert_eq!(crate::display::with(|d, _| d.ui.pass.title()), "CURRENT PASSCODE");
        said.push(crate::display::with(|d, _| d.ui.pass.purpose()));
        foot(&mut w);
        assert_eq!(step(), None);
    }
    assert_eq!(said, ["TO TURN THE PASSCODE OFF", "TO CHANGE THE PASSCODE", "TO TURN HARDWARE PROTECTION OFF"]);
}

#[test]
fn a_new_passcode_that_cannot_be_written_leaves_a_phone_that_locks() {
    let (w, code) = protected();
    let (image, kept) = w.shutdown();
    let disk: TestDisk = kept.disk.clone().unwrap();
    for copy in 0..2 {
        disk.0.borrow_mut().image[(KEY_BLOCK + copy) * 512 + 70] ^= 1;
    }
    let mut w = World::boot_with(image, kept, 4);
    recover(&mut w, &code);
    w.type_code("8642");
    disk.fail_at(Some(0));
    w.type_code("8642");
    assert_eq!(step(), None);
    crate::open::trusted_ui::call(Message::new(EXECUTE, SCREEN_LOCK, 0));
    assert!(w.locked(), "it still locks");
    disk.fail_at(None);
    recover(&mut w, &code);
    assert_eq!(step(), Some(Step::New), "{}", note());
}
