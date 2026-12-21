//! Exercise the shipped clipboard at its kernel boundary. No clipboard data
//! is printed, included in a failure message or written to the fake disk.
use crate::open::{
    abi::{EVENT_KEY_DOWN as DOWN, EVENT_KEY_UP as UP},
    clipboard::{Clipboard, MAX},
};

#[test]
fn foreground_user_intent_is_one_shot_and_not_inherited_on_exit() {
    let mut c = Clipboard::default();
    let bytes = "  https://example.org/café?q=🌷\nÉté e\u{301} 👩‍🚀\n".as_bytes();
    assert!(!c.write(Some(1), bytes, 1));
    assert!(c.read(Some(1), MAX, 1).is_none());
    c.issue(1, 2, 1);
    assert!(!c.write(None, bytes, 2));
    assert!(c.write(Some(1), bytes, 2));
    c.blur();
    assert!(c.read(Some(2), MAX, 3).is_none());
    c.issue(2, 5, 4);
    assert!(c.read(None, MAX, 5).is_none());
    assert!(c.read(Some(1), MAX, 5).is_none());
    assert!(c.read(Some(2), MAX, 5) == Some(bytes));
    assert!(c.read(Some(2), MAX, 6).is_none());
    c.issue(2, 5, 7);
    c.blur();
    assert!(c.read(Some(2), MAX, 8).is_none());
    c.issue(2, 5, 9);
    assert!(c.read(Some(2), MAX, 1_000_000_009).is_none());
    c.issue(2, 5, 10);
    assert!(c.read(Some(2), 4, 11).is_none());
    assert!(c.read(Some(2), MAX, 11).is_none());
    c.issue(2, 4, 12);
    assert!(c.read(Some(2), MAX, 13).is_none());
}

#[test]
fn invalid_copies_leave_the_previous_value_whole() {
    let mut c = Clipboard::default();
    let fill = vec![b'x'; MAX];
    c.issue(1, 3, 1);
    assert!(c.write(Some(1), &fill, 2));
    for bytes in [&[][..], &[0xff], &vec![b'x'; MAX + 1]] {
        c.issue(1, 4, 3);
        assert!(!c.write(Some(1), bytes, 4));
        c.issue(1, 5, 5);
        assert!(c.read(Some(1), MAX, 6) == Some(&fill[..]));
    }
}

#[test]
fn hid_chords_have_the_same_actions_as_menu_releases() {
    for modifier in [0xe0, 0xe3, 0xe4, 0xe7] {
        let mut c = Clipboard::default();
        c.key(DOWN, 0x100 | modifier);
        for (usage, action) in [(4, 1), (6, 2), (27, 4), (25, 5), (29, 6)] {
            assert_eq!(c.key(DOWN, 0x100 | usage), Some(action));
            assert_eq!(c.key(UP, 0x100 | usage), None);
        }
        c.key(DOWN, 0x1e1);
        assert_eq!(c.key(DOWN, 0x106), Some(3));
        c.blur();
        assert_eq!(c.key(DOWN, 0x119), None);
    }
}

#[test]
fn paste_requires_visible_button_and_matching_release() {
    let mut c = Clipboard::default();
    assert!(c.open(1 << 5, [280, 500, 440, 540], true, 0));
    assert_eq!(c.touch(360, 410, true, false, 1), Some(0));
    assert_eq!(c.touch(360, 410, false, false, 2), Some(0));
    let b = c.tick(3).unwrap();
    assert!(b[3] < 500 && c.deadline().is_none());
    c.draw(b, 3, |_, _, _, _| {});
    let t = 100_000_000;
    assert_eq!(c.touch(360, 410, true, false, t), Some(0));
    assert!(!c.open(1 << 2, [280, 500, 440, 540], false, t));
    assert_eq!(c.touch(50, 410, false, false, t), Some(0));
    c.touch(360, 410, true, false, t);
    c.cancel_contact();
    assert_eq!(c.touch(360, 410, false, false, t), None);
    c.touch(360, 410, true, false, t);
    assert_eq!(c.touch(360, 410, false, false, t), Some(5));
    c.issue(1, 5, t);
    assert!(c.read(Some(1), MAX, t).unwrap().is_empty());
    assert!(c.open(126, [1, 50, 120, 152], false, t));
    let b = c.tick(t).unwrap();
    assert!(b[1] > 152 && b[2] <= 712);
    assert!(c.deadline().is_some());
    c.close(t + 32_000_000);
    c.tick(t + 220_000_000);
    assert!(c.deadline().is_none());
    assert!(!c.open(1 << 5, [-2, 0, 0, 0], false, t));
}

#[test]
fn first_line_menu_avoids_the_header_and_transparent_corners() {
    let mut c = Clipboard::default();
    assert!(c.open(1 << 5, [48, 256, 52, 296], true, 0));
    let b = c.tick(0).unwrap();
    assert!(b[1] > 296);
    c.draw(b, 1, |_, y, _, _| assert!(y > 296));
    assert_eq!(c.touch(16, b[1] as i32, true, false, 100_000_000), None);
    assert_eq!(c.touch(16, b[1] as i32, false, false, 100_000_001), None);
    assert!(c.read(Some(1), MAX, 100_000_001).is_none());
    assert!(c.open(126, [48, 256, 680, 1420], true, 200_000_000));
    // A redraw also erases the previous pill below the selection.
    let damage = c.tick(200_000_000).unwrap();
    let mut painted = false;
    c.draw(damage, 200_000_000, |_, y, _, _| {
        assert!(y < 256);
        painted = true;
    });
    assert!(painted);
}
