//! What a computer on the cable may ask of a Moto G Pure: as on the Moto G
//! Play (targets/moto-g-play-2024/usb_access.h), everything that reads or
//! commands the phone waits for USB access in Settings. Pure, so the host
//! tests (tests/integration/scenarios/usb_access.rs) call it too.
use crate::protocol::{USB_CLEAR, USB_ON, USB_SETUP, USB_TAG, USB_UNLOCKED, USB_WORD};

/// Whether request `b` of type `bm` may go on. `word` is what Display says
/// now (protocol.rs USB_WORD); a blank page or any other value allows only
/// what is always open: finding the phone, its counters and fault records,
/// what is installed, keeping a Diagnostics trial, and a restart.
pub fn may(bm: u8, b: u8, word: u32) -> bool {
    let has = |bits: u32| word & 0xffff_ff00 == USB_TAG && word & bits == bits;
    let on = has(USB_ON | USB_UNLOCKED);
    match (bm, b) {
        // the standard requests every device answers
        (bm, _) if bm & 0x60 == 0 => true,
        (0xc0, 0x46 | 0x4b | 0x51..=0x53 | 0x56 | 0x57 | 0x59..=0x5d | 0x62 | 0x64 | 0x6d) => true,
        (0x40, 0x65 | 0x6e | 0x70) => true,
        // installs: the Open Runtime looks at what it is as well (mod.rs `usb_installs`)
        (0xc0, 0x48) | (0x40, 0x49..=0x4b) => on || has(USB_SETUP | USB_UNLOCKED),
        // the screenshot's strip
        (0xc0, 0x47) => on && has(USB_CLEAR),
        // the camera, the sound, the log, the Wi-Fi's name, Bluetooth's address; programs,
        // commands, packages and Wi-Fi; and whatever is added without a line here
        _ => on,
    }
}

/// Word `index` of Display's status pages (request 0x46, 16 to a page) as a computer reads it.
/// Each tap on the passcode pad draws frames, so the counters are zeros unless it may see the
/// screen; Display's own word, which says what to turn on, and the supervisor's record of the
/// M4U (pages from 32) always stay.
pub fn status_word(index: usize, value: u32, word: u32) -> u32 {
    if index == USB_WORD || index >= 512 || may(0xc0, 0x47, word) { value } else { 0 }
}
