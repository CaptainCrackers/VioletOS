//! The shipped runtime's voice lifecycle, without a live microphone or relay.
#[path = "../../../runtime/open/voice_header.rs"]
mod voice_header;
use voice_header::{options, VoiceUi, CONNECT_TIMEOUT_NS, LEVEL_FRESH_NS, REPORT_LEASE_NS};

#[test]
fn real_voice_expires_and_never_falls_back_to_demo_audio() {
    let mut v = VoiceUi::default();
    assert!(v.report(true, false, 81, 42, None, false, 10));
    assert!(!v.demo(true), "a real reporting Agent must not turn synthetic when it stalls");
    v.expire(10 + REPORT_LEASE_NS - 1, true);
    assert!(v.active);
    v.expire(10 + REPORT_LEASE_NS, true);
    assert!(!v.active && v.muted);
    assert_eq!((v.out_level, v.in_level), (0, 0));
    assert!(!v.report(true, false, 81, 42, None, false, 20 + REPORT_LEASE_NS), "a timed-out session needs an inactive report or new user command");
    assert!(v.report(false, true, 0, 0, None, false, 30 + REPORT_LEASE_NS));
    assert!(v.report(true, false, 10, 20, None, false, 40 + REPORT_LEASE_NS));
}

#[test]
fn an_unpaired_emulator_can_demo_but_a_paired_emulator_cannot() {
    let mut demo = VoiceUi::default();
    demo.command("tap", "talk", 10);
    demo.expire(100 * CONNECT_TIMEOUT_NS, true);
    assert!(demo.active && demo.demo(true));
    let mut paired = VoiceUi::default();
    paired.command("tap", "talk", 10);
    assert!(!paired.demo(false));
    paired.expire(10 + CONNECT_TIMEOUT_NS, false);
    assert!(!paired.active);
}

#[test]
fn end_and_mute_reject_old_command_reports() {
    let mut v = VoiceUi::default();
    v.command("start", "talk", 10);
    v.report(true, false, 100, 80, Some("start"), false, 20);
    v.command("mute", "mute", 30);
    assert!(v.active && v.muted);
    assert_eq!(v.out_level, 100, "muting input does not stop playback");
    assert_eq!(v.in_level, 0);
    assert!(!v.report(true, false, 100, 80, Some("start"), false, 40));
    assert!(v.report(true, true, 100, 80, Some("mute"), false, 50));
    assert_eq!(v.in_level, 0);
    v.command("end", "end", 60);
    assert!(!v.report(true, true, 100, 0, Some("mute"), false, 70));
    assert!(v.report(false, true, 0, 0, Some("end"), false, 80));
    assert!(!v.report(true, true, 100, 0, Some("mute"), false, 90));
    assert!(!v.active);
}

#[test]
fn rapid_restart_rejects_the_old_end_acknowledgement() {
    let mut v = VoiceUi::default();
    v.command("end", "end", 10);
    v.command("restart", "talk", 20);
    assert!(!v.report(false, true, 0, 0, Some("end"), false, 30));
    assert!(v.active && v.connecting);
    assert!(v.report(true, false, 10, 20, Some("restart"), false, 40));
    assert!(!v.connecting);
}

#[test]
fn legacy_reports_can_confirm_commands_without_reversing_pending_commands() {
    let mut v = VoiceUi::default();
    v.command("start", "talk", 10);
    assert!(!v.report(false, true, 0, 0, None, false, 20));
    assert!(v.report(true, false, 10, 20, None, false, 30));
    v.command("mute", "mute", 40);
    assert!(!v.report(true, false, 10, 20, None, false, 50));
    assert!(v.report(true, true, 10, 20, None, false, 60));
    v.command("end", "end", 70);
    assert!(!v.report(true, true, 10, 0, None, false, 80));
    assert!(v.report(false, true, 0, 0, None, false, 90));
    // Once acknowledged, local actions in an older Agent still work.
    assert!(v.report(true, false, 10, 20, None, false, 100));
}

#[test]
fn connecting_and_muted_sessions_keep_their_deadlines_and_independent_levels() {
    let mut v = VoiceUi::default();
    v.command("start", "talk", 10);
    v.expire(10 + REPORT_LEASE_NS, false);
    assert!(v.active && v.connecting);
    v.command("mute", "mute", 20 + REPORT_LEASE_NS);
    assert!(v.active && v.muted && v.connecting);
    assert!(v.report(true, true, 200, 100, Some("mute"), true, 30 + REPORT_LEASE_NS));
    assert_eq!((v.out_level, v.in_level), (0, 0), "connecting is status, not fabricated audio");
    assert!(v.report(true, true, 200, 100, Some("mute"), false, 40 + REPORT_LEASE_NS));
    assert!(v.active && v.muted && !v.connecting);
    assert_eq!((v.out_level, v.in_level), (200, 0));
    v.command("resume", "talk", 50 + REPORT_LEASE_NS);
    v.report(true, false, 200, 100, Some("resume"), false, 60 + REPORT_LEASE_NS);
    assert_eq!((v.out_level, v.in_level), (200, 100));
    // Background rendering does not own or reset the session.
    v.expire(60 + 2 * REPORT_LEASE_NS - 1, false);
    assert!(v.active);
}

#[test]
fn a_failed_start_has_a_bounded_connecting_state() {
    let mut v = VoiceUi::default();
    v.command("start", "talk", 10);
    v.expire(10 + CONNECT_TIMEOUT_NS, false);
    assert!(!v.active && !v.connecting);
    assert!(!v.report(true, false, 0, 0, Some("start"), true, 20 + CONNECT_TIMEOUT_NS));
    v.command("retry", "talk", 30 + CONNECT_TIMEOUT_NS);
    assert!(v.report(true, false, 50, 60, Some("retry"), false, 40 + CONNECT_TIMEOUT_NS));
    assert!(v.active);
}

#[test]
fn style_motion_and_connecting_bits_do_not_overwrite_layout_or_island_bits() {
    for (style, code) in [("edge", 0), ("", 0), ("unknown", 0), ("bars", 1), ("wave", 2), ("gauge", 3), ("lamp", 4), ("glow", 5)] {
        for layout in 0..8 {
            for reduce in [false, true] {
                for connecting in [false, true] {
                    let packed = options(layout, style, reduce, connecting);
                    assert_eq!(packed & 7, layout);
                    assert_eq!((packed >> 3) & 7, code);
                    assert_eq!(packed & 64 != 0, reduce);
                    assert_eq!(packed & 128 != 0, connecting);
                }
            }
        }
    }
}

#[test]
fn a_short_installation_stall_quiets_levels_without_ending_the_call() {
    let mut v = VoiceUi::default();
    v.command("start", "talk", 1);
    v.report(true, false, 220, 130, Some("start"), false, 10);
    assert_eq!(v.levels(10 + LEVEL_FRESH_NS - 1), (220, 130));
    v.expire(10 + 2_000_000_000, false);
    assert!(v.active, "a two-second install stall must not hang up");
    assert_eq!(v.levels(10 + 2_000_000_000), (0, 0), "stale sound cannot keep moving");
    assert!(v.report(true, false, 90, 160, Some("start"), false, 10 + 3_000_000_000));
    assert_eq!(v.levels(10 + 3_000_000_000), (90, 160));
    v.expire(10 + 3_000_000_000 + REPORT_LEASE_NS - 1, false);
    assert!(v.active);
    v.expire(10 + 3_000_000_000 + REPORT_LEASE_NS, false);
    assert!(!v.active);
}

#[test]
fn rapid_start_mute_end_restart_only_accepts_the_latest_command() {
    let mut v = VoiceUi::default();
    for (token, verb, at) in [("start", "talk", 1), ("mute", "mute", 2), ("end", "end", 3), ("restart", "talk", 4)] {
        assert!(v.command(token, verb, at));
    }
    for (token, active, muted) in [("start", true, false), ("mute", true, true), ("end", false, true)] {
        assert!(!v.report(active, muted, 255, 255, Some(token), false, 5));
        assert!(v.active && !v.muted && v.connecting);
    }
    assert!(v.report(true, false, 50, 60, Some("restart"), false, 6));
    assert_eq!(v.levels(6), (50, 60));
    v.command("final-end", "end", 7);
    assert!(!v.report(true, false, 255, 255, Some("restart"), false, 8));
    assert_eq!(v.levels(8), (0, 0));
    assert!(!v.active);
}
