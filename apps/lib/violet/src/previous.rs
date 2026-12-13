//! The system from before, whole in the other boot slot: go back to it, or
//! keep the one that is only being tried in its place.
//! Home's and Settings' part: the runtime has Display ask the owner (before
//! going back with the passcode), and only its answer lets Storage switch or
//! keep (runtime/open/update.rs).
use std::time::Duration;

const EVERY: Duration = Duration::from_millis(250);

/// Whether the other slot holds a system that ran well and is still whole.
pub fn can_back() -> bool {
    crate::sys("update can-back") == "ok yes"
}

/// The system that runs is only being tried, by `update info`: the next restart goes back to the
/// one before. `Some(true)`: it has run well and can be kept.
pub fn trying(info: &str) -> Option<bool> {
    match crate::fields(info).get("try").map(String::as_str) {
        Some("checking") => Some(false),
        Some("on") => Some(true),
        _ => None,
    }
}

/// Ask the owner to keep the system being tried. Waits for the answer as `go_back` does.
/// `Ok(true)`: it is kept. `Ok(false)`: the owner said not now.
pub fn keep() -> Result<bool, &'static str> {
    keep_by(&mut |line| crate::sys(line), EVERY)
}

fn keep_by(sys: &mut dyn FnMut(&str) -> String, every: Duration) -> Result<bool, &'static str> {
    let asked = sys("update keep");
    if asked == crate::TOUCH_THE_PHONE {
        return Err(crate::A_HAND);
    }
    if !asked.starts_with("ok") {
        // (Keep tapped twice, or here and in Settings: there is nothing left to ask)
        let info = sys("update info");
        let kept = trying(&info).is_none() && crate::fields(&info).get("trial").is_some_and(|t| t == "0");
        return if kept { Ok(true) } else { Err("The phone cannot keep it now") };
    }
    Ok(allowed(sys, every))
}

/// What the owner answered Display.
fn allowed(sys: &mut dyn FnMut(&str) -> String, every: Duration) -> bool {
    loop {
        match sys("update answer").trim_start_matches("ok ") {
            "allowed" => return true,
            "pending" => std::thread::sleep(every),
            _ => return false,
        }
    }
}

/// Ask the owner, switch and restart. Waits for the answer as long as Display asks (the screen
/// going off is a no): call it on a thread of its own.
/// `Ok(false)`: the owner said no. `Err`: why it could not be done.
pub fn go_back() -> Result<bool, &'static str> {
    go_back_by(&mut |line| crate::sys(line), EVERY)
}

fn go_back_by(sys: &mut dyn FnMut(&str) -> String, every: Duration) -> Result<bool, &'static str> {
    let asked = sys("update back");
    if !asked.starts_with("ok") {
        return Err(if asked == crate::TOUCH_THE_PHONE { crate::A_HAND } else { "The phone cannot go back now" });
    }
    if !allowed(sys, every) {
        return Ok(false);
    }
    if !sys("update back-apply").starts_with("ok") {
        return Err("The phone could not go back");
    }
    // the switch holds whatever becomes of this: the next start is the system from before
    if sys("power reboot").starts_with("error") {
        return Err("Restart the phone to go back");
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    type Act = fn(&mut dyn FnMut(&str) -> String, Duration) -> Result<bool, &'static str>;

    fn run(answers: &[(&str, &str)]) -> (Result<bool, &'static str>, Vec<String>) {
        run_by(go_back_by, answers)
    }
    fn run_by(act: Act, answers: &[(&str, &str)]) -> (Result<bool, &'static str>, Vec<String>) {
        let mut left = answers.to_vec();
        let mut asked = vec![];
        let r = act(
            &mut |line| {
                asked.push(line.to_string());
                let i = left.iter().position(|(q, _)| *q == line).unwrap_or_else(|| panic!("{line}"));
                // (the last answer to a question stays)
                if left.iter().filter(|(q, _)| *q == line).count() > 1 { left.remove(i).1.into() } else { left[i].1.into() }
            },
            Duration::ZERO,
        );
        (r, asked)
    }

    #[test]
    fn it_switches_only_after_the_owners_yes() {
        let yes = [("update back", "ok pending"), ("update answer", "pending"), ("update answer", "allowed"), ("update back-apply", "ok"), ("power reboot", "ok")];
        let (r, asked) = run(&yes);
        assert_eq!(r, Ok(true));
        assert_eq!(asked, ["update back", "update answer", "update answer", "update back-apply", "power reboot"]);
        for answer in ["denied", "none", ""] {
            let (r, asked) = run(&[("update back", "ok pending"), ("update answer", answer)]);
            assert_eq!((r, asked.len()), (Ok(false), 2), "{answer}");
        }
    }

    #[test]
    fn what_could_not_be_done_is_said() {
        assert!(run(&[("update back", "error no system to go back to")]).0.is_err());
        // the last touch came from a computer: it is said, and nothing more is asked
        assert_eq!(run(&[("update back", "error touch the phone")]), (Err(crate::A_HAND), vec!["update back".into()]));
        assert_eq!(run_by(keep_by, &[("update keep", "error touch the phone")]), (Err(crate::A_HAND), vec!["update keep".into()]));
        let refused = [("update back", "ok pending"), ("update answer", "allowed"), ("update back-apply", "error refused=8 system=4"), ("power reboot", "ok")];
        let (r, asked) = run(&refused);
        assert!(r.is_err() && !asked.iter().any(|l| l == "power reboot"));
        let stays = [("update back", "ok pending"), ("update answer", "allowed"), ("update back-apply", "ok"), ("power reboot", "error busy")];
        assert_eq!(run(&stays).0, Err("Restart the phone to go back"));
    }

    #[test]
    fn a_try_is_kept_by_the_owners_yes_alone() {
        let (r, asked) = run_by(keep_by, &[("update keep", "ok pending"), ("update answer", "pending"), ("update answer", "allowed")]);
        assert_eq!((r, asked), (Ok(true), vec!["update keep".into(), "update answer".into(), "update answer".into()]));
        assert_eq!(run_by(keep_by, &[("update keep", "ok pending"), ("update answer", "denied")]).0, Ok(false));
        for (info, kept) in [("slot=9 running=b trial=1 try=on", false), ("error the slots cannot be read now", false), ("slot=9 running=b trial=0 try=can", true)] {
            assert_eq!(run_by(keep_by, &[("update keep", "error busy"), ("update info", info)]).0.is_ok(), kept, "{info}");
        }
        for (word, is) in [("no", None), ("can", None), ("checking", Some(false)), ("on", Some(true))] {
            assert_eq!(trying(&format!("slot=9 running=b trial=1 try={word}")), is);
        }
        assert_eq!(trying("slot=9 running=b trial=1"), None, "a runtime from before");
    }
}
