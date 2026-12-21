//! The boot process (component 1). It has no screen of its own: once the
//! services are up it hands the screen to the Open Runtime, where Home and
//! Settings run. It stays running to restore the saved radio choice in QEMU
//! and to pick up Wi-Fi jobs the Mac sends over USB on the handset (Radio
//! takes those only through here). Phone Internet is restored by the Open
//! Runtime from Settings' saved choice.
//!
//! It handles legacy sleep and forwards wake requests from Power. Once
//! Open owns the screen it must distinguish a short release from a hold
//! before Runtime blanks the display.
//! Runtime blanks and unblanks the screen and tells Power; Power decides when
//! the system then suspends to idle.
use crate::{drawing::*, protocol::*, sdk::*};

pub fn run() -> ! {
    acquire_surface();
    let inventory = request(GET, INVENTORY, 0);
    let open_apps = inventory.op == OK && inventory.value & (1 << OPEN_COMPONENT) != 0;
    if !open_apps {
        // A build without the Open Runtime has nothing to show.
        header(b"NO OPEN RUNTIME", false);
        present(0, 400);
    }
    let radio_events = submit(SUBSCRIBE, RADIO, 0).ok();
    let mut radio_state = Message::error(OFFLINE);
    let mut status = request(GET, STATUS, 0);
    // Fogona restores saved networks through the Open Runtime, which can
    // request a scan when it has a network to join.
    let mut restore_radio = !cfg!(fogona_wlan);
    let mut handed_over = false;
    let mut scan_ticket: Option<Ticket> = None;
    let mut usb_request = 0;
    let mut usb_poll = unsafe { ticks() };
    #[cfg(not(moto_board))]
    let mut power_poll = usb_poll;
    loop {
        // Ten times a second, so a key press is acted on within a tenth.
        // Not on the handset: its Power never asks (no key or suspend there
        // yet), and each query would have it sample the battery.
        #[cfg(not(moto_board))]
        if unsafe { ticks().wrapping_sub(power_poll) >= ticks_per_ms * 100 } {
            power_poll = unsafe { ticks() };
            if let Some(command) = power_wants(&request(GET, POWER, POWER_INFO)) {
                if command == 0 || !handed_over {
                    request(EXECUTE, POWER, command);
                }
            }
        }
        if open_apps && !handed_over {
            handed_over = request(EXECUTE, OPEN, OPEN_APPS).op == OK;
        }
        if status.key != 0 {
            status = request(GET, STATUS, 0);
        }
        if let Some(stream) = &radio_events {
            let r = stream.poll();
            if r.op == OK {
                radio_state = r;
            }
        }
        if let Some(t) = &scan_ticket {
            if t.poll().op != BUSY {
                scan_ticket = None;
            }
        }
        // QEMU's virtual radio remembers whether it was switched off.
        if restore_radio && status.key == 0 && radio_state.op == OK {
            restore_radio = false;
            if status.arg != 0 && radio_state.arg & RADIO_DIAGNOSTIC == 0 {
                let preference = request(GET, SAVE, 0);
                if preference.op == OK {
                    request(EXECUTE, RADIO, (preference.value == 0) as u32);
                }
            }
        }
        // USB requests (join-wifi from the Mac) start a scan on the handset.
        if unsafe { ticks().wrapping_sub(usb_poll) >= ticks_per_ms * 500 } {
            usb_poll = unsafe { ticks() };
            let usb = request(GET, 0x4057, 0);
            if usb.op == OK && usb.key != 0 && usb.key != usb_request && scan_ticket.is_none()
                && radio_state.op == OK && radio_state.arg & RADIO_DIAGNOSTIC != 0
            {
                usb_request = usb.key;
                scan_ticket = submit(EXECUTE, RADIO, 1).ok();
            }
        }
        unsafe {
            delay_ms(20);
        }
    }
}

/// What Power's state asks Runtime for: Some(0) wake, Some(1) sleep.
fn power_wants(info: &Message) -> Option<u32> {
    if info.op != OK {
        None
    } else if info.arg & POWER_INFO_WANT_WAKE != 0 {
        Some(0)
    } else if info.arg & POWER_INFO_WANT_SLEEP != 0 {
        Some(1)
    } else {
        None
    }
}
