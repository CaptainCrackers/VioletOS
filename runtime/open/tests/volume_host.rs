//! Exercise the shipped motion and rasterizer with a deterministic clock.
#![allow(dead_code)]
#[path = "../../protocol.rs"]
mod protocol;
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
    assert_eq!(h.repeating(349*MS), Some(Action::Step(1)));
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
fn limit_hold_overtravels_once_and_stays_bounded() {
    let mut h = Hud::default();
    h.observe(14,[0;8],None,1);
    h.advance(1);
    let cmd = h.key(1,1,10*MS);
    assert_eq!(h.observe(15,[0;8],cmd,10*MS),Some("commit"));
    let mut min_y=[720;3];
    for t in (16..1200).step_by(8) {
        assert_eq!(h.repeating(t*MS),None);
        let f=h.advance(t*MS);
        let y=(310..430).find(|&y| row(f,y)[696]==0xffffffff).unwrap_or(720);
        let band = if t<300 {0} else if t<800 {1} else {2};
        min_y[band]=min_y[band].min(y);
    }
    assert!(min_y[1] < min_y[0] && min_y[1] >= 340, "{min_y:?}");
    assert!(min_y[2] > min_y[1]+12);
    assert_eq!(h.level(),Some(15));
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
    for x in [0, 3, 14, 640, 705] {
        assert_eq!(h.touch(x, 427, true, true, 10 * MS), (false, None));
    }
    assert_eq!(h.touch(719, 572, true, true, 20 * MS), (true, Some(Action::Step(-1))));
    assert_eq!(h.touch(696, 407, true, true, 50 * MS), (true, Some(Action::Set(14))));
    assert_eq!(h.repeating(460 * MS), None);
    h.touch(0, 0, false, true, 500 * MS);
    assert!(!h.captured());
}
