//! The system from before, whole in the other boot slot: go back to it.
//! Home's and Settings' part: the runtime has Display ask the owner, with the
//! passcode, and only its answer lets Storage switch (runtime/open/update.rs).
use std::time::Duration;

const EVERY: Duration = Duration::from_millis(250);

/// Whether the other slot holds a system that ran well and is still whole.
pub fn can_back() -> bool {
    crate::sys("update can-back") == "ok yes"
}

/// Ask the owner, switch and restart. Waits for the answer as long as Display asks (the screen
/// going off is a no): call it on a thread of its own.
/// `Ok(false)`: the owner said no. `Err`: why it could not be done.
pub fn go_back() -> Result<bool, &'static str> {
    go_back_by(&mut |line| crate::sys(line), EVERY)
}

fn go_back_by(sys: &mut dyn FnMut(&str) -> String, every: Duration) -> Result<bool, &'static str> {
    if !sys("update back").starts_with("ok") {
        return Err("The phone cannot go back now");
    }
    loop {
        match sys("update answer").trim_start_matches("ok ") {
            "allowed" => break,
            "pending" => std::thread::sleep(every),
            _ => return Ok(false),
        }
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

    fn run(answers: &[(&str, &str)]) -> (Result<bool, &'static str>, Vec<String>) {
        let mut left = answers.to_vec();
        let mut asked = vec![];
        let r = go_back_by(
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
        let refused = [("update back", "ok pending"), ("update answer", "allowed"), ("update back-apply", "error refused=8 system=4"), ("power reboot", "ok")];
        let (r, asked) = run(&refused);
        assert!(r.is_err() && !asked.iter().any(|l| l == "power reboot"));
        let stays = [("update back", "ok pending"), ("update answer", "allowed"), ("update back-apply", "ok"), ("power reboot", "error busy")];
        assert_eq!(run(&stays).0, Err("Restart the phone to go back"));
    }
}
