//! Exercise the shipped motion and rasterizer with a deterministic clock.
#![allow(dead_code)]
#[path = "../../protocol.rs"]
mod protocol;
#[path = "../app_motion.rs"]
mod app_motion;
#[path = "../volume_hud.rs"]
mod volume_hud;
use volume_hud::{Action, Frame, Hud};
const MS: u64 = 1_000_000;

fn ready() -> Hud {
    let mut h = Hud::default();
    assert_eq!(h.observe(8, [0;8], None, 1), None);
    assert!(!h.advance(1).visible());
    h
}
fn row(f: Frame, y: u32) -> [u32;720] {
    let mut dst = [0xffe0dfd7;720];
    f.paint(&mut dst, 0, y);
    dst
}
fn tap(h: &mut Hud) {
    assert_eq!(h.key(1,2,10*MS), Some(Action::Step(1)));
    assert_eq!(h.observe(9,[0;8],Some(Action::Step(1)),10*MS), Some("tick"));
}

#[test]
fn first_frame_is_already_thin_then_moves_back_toward_the_edge() {
    let mut h=ready();
    tap(&mut h);
    for t in (16..400).step_by(8) {
        let r = row(h.advance(t*MS),510);
        assert!(r.iter().filter(|&&c| c == 0xffffffff).count() <= 14);
    }
    let r = row(h.frame,510);
    assert_eq!(r[704],0xffffffff);
    assert_ne!(r[704],row(h.frame,410)[704]);
    assert_eq!(r[677],0xffe0dfd7);
    assert!(!h.advance(2000*MS).visible());
}
#[test]
fn virtual_hold_repeat_reversal_stale_release_and_watchdog() {
    let mut h=ready();
    assert_eq!(h.key(1,1,MS), Some(Action::Step(1)));
    assert_eq!(h.repeating(300*MS), None);
    assert_eq!(h.repeating(301*MS), Some(Action::Step(1)));
    assert_eq!(h.repeating(372*MS), None);
    assert_eq!(h.repeating(373*MS), Some(Action::Step(1)));
    assert_eq!(h.key(-1,1,400*MS),Some(Action::Step(-1)));
    h.key(1,0,410*MS);
    assert_eq!(h.repeating(700*MS), Some(Action::Step(-1)));
    assert_eq!(h.repeating(10400*MS), None);
    assert_eq!(h.repeating(10600*MS), None);
}
#[test]
fn real_key_changes_once_at_limit_and_release_keeps_the_meter_alive() {
    let mut h=ready();
    let mut tail=[1,0,0,0,1,1,0,0];
    assert_eq!(h.observe(15,tail,None,10*MS),Some("commit"));
    let f=h.advance(100*MS);
    assert_eq!(row(f,427)[716],0xff000000);
    assert_ne!(row(f,572)[716],0xff000000);
    tail[0]+=1;
    assert_eq!(h.observe(15,tail,None,320*MS),None);
    assert!(h.advance(2500*MS).meter());
    tail[4]=0;
    h.observe(15,tail,None,2550*MS);
    assert!(h.advance(3500*MS).meter());
    assert!(!h.advance(4500*MS).visible());
}
#[test]
fn slider_owns_its_drag_and_clamps_both_ends() {
    let mut h=ready();
    assert_eq!(h.touch(715,430,true,false,1),(false,None));
    tap(&mut h);
    h.advance(200*MS);
    assert_eq!(h.touch(150,520,true,true,201*MS),(false,None));
    assert_eq!(h.touch(701,820,true,true,202*MS),(false,None));
    assert_eq!(h.touch(702,500,true,false,205*MS),(true,Some(Action::Set(7))));
    assert_eq!(h.touch(300,90,true,false,210*MS),(true,Some(Action::Set(15))));
    assert_eq!(h.touch(401,1500,true,false,235*MS),(true,Some(Action::Set(0))));
    assert_eq!(h.touch(0,0,false,false,265*MS),(true,None));
    assert!(!h.captured());
}
#[test]
fn power_on_the_same_edge_is_not_a_volume_change() {
    let mut h=ready();
    h.power(true);
    let f=h.advance(120*MS);
    assert!(f.power() && !f.meter());
    assert_eq!(row(f,790)[717],0xff000000);
    assert_eq!(row(f,790)[702],0xffe0dfd7);
    h.power(false);
    assert!(!h.advance(700*MS).visible());
    assert_eq!(h.level(),Some(8));
}
#[test]
fn reduced_motion_and_partial_redraws() {
    let mut h=ready();
    h.reduce=true;
    tap(&mut h);
    let f=h.advance(18*MS);
    assert!(row(f,427)[719] & 255 > 180, "no black edge deformation");
    for y in [380,385,450,600,612,635] {
        let r=row(f,y);
        for x in 668..720 {
            let mut px=[0xffe0dfd7];
            f.paint(&mut px,x,y);
            assert_eq!(px[0],r[x as usize]);
        }
    }
    assert!(!h.advance(1461*MS).visible());
}

#[test]
fn shadow_fades_from_the_rim_and_falls_slightly_below_the_bar() {
    let mut h = ready();
    h.reduce = true;
    tap(&mut h);
    let frame = h.advance(18 * MS);
    let shade = |x, y| {
        let mut px = [0xffffffff];
        frame.paint(&mut px, x, y);
        255 - (px[0] & 255)
    };
    // The left side of the resting fill starts at x=698. Preserve a
    // little separation on white without the old wide, dark halo.
    assert_eq!(shade(688, 550), 0);
    assert!((10..=17).contains(&shade(697, 550)));
    assert!((688..697).all(|x| shade(x, 550) <= shade(x + 1, 550)));
    assert_eq!(shade(699, 550), 0);
    assert!(shade(705, 624) > shade(705, 373));
    assert_eq!(shade(705, 634), 0);
}

#[test]
fn same_spot_tapped_twice_means_two_steps() {
    let mut h = ready();
    for (time,level) in [(10,9),(205,10)] {
        let t=time*MS;
        let (hit,cmd) = h.touch(707,420,true,true,t);
        assert!(hit);
        assert_eq!(cmd,Some(Action::Step(1)));
        h.observe(level,[0;8],cmd,t);
        h.advance(t+65*MS);
        h.touch(0,0,false,true,t+80*MS);
    }
    assert_eq!(h.level(),Some(10));
}

#[test]
fn both_ends_remain_long_and_thin_until_the_button_is_released() {
    for (dir, from, limit) in [(1, 14, 15), (-1, 1, 0)] {
        let mut h = Hud::default();
        h.observe(from, [0; 8], None, 1);
        h.advance(1);
        let cmd = h.key(dir, 1, 10 * MS);
        assert_eq!(h.observe(limit, [0; 8], cmd, 10 * MS), Some("commit"));
        let mut length = Vec::new();
        for t in (20..=2150).step_by(10) {
            if t == 1500 { h.key(dir, 0, t * MS); }
            assert_eq!(h.repeating(t * MS), None);
            let f = h.advance(t * MS);
            if t < 190 { continue; }
            let (height, width) = dimensions(f);
            match t {
                200 => assert!((247..=253).contains(&height)),
                800..=1490 => {
                    assert!((279..=281).contains(&height), "t={t} h={height}");
                    assert!((9..=10).contains(&width), "t={t} w={width}");
                }
                1550 => assert!((261..280).contains(&height)),
                2050.. => {
                    assert_eq!(height, 246);
                    assert_eq!(width, 14);
                }
                _ => {}
            }
            length.push(height);
            // Even the stretched lower end and its shadow clear the power key.
            assert_eq!(row(f, volume_hud::POWER[1]), [0xffe0dfd7; 720]);
        }
        assert!(length.windows(2).all(|a| a[0].abs_diff(a[1]) <= 4));
        assert!(length.iter().rev().take(50).any(|&h| h < 246), "missing rebound");
        assert_eq!(h.level(), Some(limit));
    }
}

fn dimensions(f: Frame) -> (usize, usize) {
    // At either end the ink is solid. Skip the shadow and the outer bezel.
    let ink = |px: u32| (px & 255) >= 242 || (px & 255) < 150;
    let height = (310..680).filter(|&y| row(f, y)[690..709].iter().any(|&c| ink(c))).count();
    let width = row(f, 500)[675..714].iter().filter(|&&c| ink(c)).count();
    (height, width)
}

#[test]
fn a_stationary_press_on_the_bar_ramps_and_ticks_once_per_level() {
    let mut h = Hud::default();
    h.observe(0, [0; 8], None, 1);
    h.advance(1);
    for (start, y, dir, target) in [(10, 427, 1, 15), (2100, 572, -1, 0)] {
        let (hit, mut cmd) = h.touch(705, y, true, true, start * MS);
        assert!(hit);
        let mut ticks = Vec::new();
        for dt in 0..1750 {
            let now = (start + dt) * MS;
            if let Some(action) = cmd.take().or_else(|| h.repeating(now)) {
                assert_eq!(action, Action::Step(dir));
                let level = (h.level().unwrap() as i32 + dir as i32) as u32;
                let expected = if level == target { "commit" } else { "tick" };
                assert_eq!(h.observe(level, [0; 8], Some(action), now), Some(expected));
                ticks.push(dt);
            }
            if dt % 16 == 0 { h.advance(now); }
        }
        assert_eq!(ticks.len(), 15);
        assert_eq!(&ticks[..6], &[0, 300, 372, 436, 494, 548]);
        assert_eq!(ticks[14], 1016);
        assert_eq!(h.level(), Some(target));
        h.touch(705, y, false, true, (start + 1750) * MS);
        assert_eq!(h.repeating((start + 1850) * MS), None);
    }
}

#[test]
fn consecutive_physical_steps_and_steady_limit_do_not_drop_or_duplicate_cues() {
    let mut h = ready();
    let mut tail = [0, 0, 0, 0, 1, 1, 0, 0];
    for n in 1..=12 {
        tail[0] = n;
        let level = (8 + n as u32).min(15);
        let t = (10 + n as u64 * 52) * MS;
        let expected = match n { 1..=6 => Some("tick"), 7 => Some("commit"), _ => None };
        assert_eq!(h.observe(level, tail, None, t), expected);
        assert_eq!(h.observe(level, tail, None, t + MS), None);
        h.advance(t);
    }
    tail[4] = 0;
    assert_eq!(h.observe(15, tail, None, 660 * MS), None);
    assert_eq!(dimensions(h.advance(1100 * MS)), (246, 14));
}

#[test]
fn release_mid_ramp_stops_the_level_and_regrab_keeps_the_cap_continuous() {
    let mut h = ready();
    h.key(1, 1, MS);
    h.observe(9, [0; 8], Some(Action::Step(1)), MS);
    h.key(1, 0, 155 * MS);
    assert_eq!(h.repeating(500 * MS), None);
    assert_eq!(h.level(), Some(9));
    h.key(1, 1, 600 * MS);
    h.observe(15, [0; 8], Some(Action::Step(1)), 610 * MS);
    for i in (620..=1500).step_by(10) { h.advance(i * MS); }
    h.key(1, 0, 1501 * MS);
    let before = dimensions(h.advance(1550 * MS)).0;
    h.key(1, 1, 1551 * MS);
    let after = dimensions(h.advance(1552 * MS)).0;
    assert!(after.abs_diff(before) <= 2);
}

#[test]
fn the_right_bezel_occludes_the_entering_meter_on_both_buttons() {
    for (dir, y, new_level) in [(1, 427, 9), (-1, 572, 7)] {
        let mut h = ready();
        let press = h.key(dir, 1, 10 * MS);
        h.observe(new_level, [0; 8], press, 10 * MS);
        for t in (16..180).step_by(4) {
            let strip = row(h.advance(t * MS), y);
            assert!(strip[..668].iter().all(|&px| px == 0xffe0dfd7));
            assert_eq!(strip[719], 0xff000000, "direction {dir} at {t} ms");
        }
        assert_eq!(row(h.frame, 790)[719], 0xffe0dfd7);
    }
}

#[test]
fn idle_glass_and_the_opposite_edge_pass_through_to_the_app() {
    let mut h = ready();
    for x in [0, 3, 14, 640, 699] {
        assert_eq!(h.touch(x, 427, true, true, 10 * MS), (false, None));
    }
    assert_eq!(h.touch(719, 572, true, true, 20 * MS), (true, Some(Action::Step(-1))));
    assert_eq!(h.touch(696, 407, true, true, 50 * MS), (true, Some(Action::Set(13))));
    assert_eq!(h.touch(696, 392, true, true, 60 * MS), (true, Some(Action::Set(14))));
    assert_eq!(h.touch(696, 376, true, true, 70 * MS), (true, Some(Action::Set(15))));
    assert_eq!(h.touch(696, 622, true, true, 80 * MS), (true, Some(Action::Set(0))));
    assert_eq!(h.repeating(460 * MS), None);
    h.touch(0, 0, false, true, 500 * MS);
    assert!(!h.captured());
}

#[test]
fn picking_up_the_fill_does_not_mute_first_and_a_stationary_grab_repeats() {
    for drag in [true, false] {
        let mut h = ready();
        h.observe(1, [0; 8], None, 5 * MS);
        h.advance(300 * MS);
        assert_eq!(h.touch(705, 588, true, true, 310 * MS), (true, None));
        assert_eq!(h.repeating(439 * MS), None);
        if drag {
            assert_eq!(h.touch(705, 568, true, true, 450 * MS), (true, Some(Action::Set(3))));
            assert_eq!(h.repeating(610 * MS), None);
        } else {
            assert_eq!(h.repeating(480 * MS), Some(Action::Step(-1)));
            assert_eq!(h.repeating(610 * MS), Some(Action::Step(-1)));
        }
        assert_eq!(h.touch(705, 588, false, true, 660 * MS), (true, None));
    }
}
