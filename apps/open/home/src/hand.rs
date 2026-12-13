//! An install that needs a hand: when the last touch came from a computer on the cable, the
//! system refuses to start one (runtime/open/sysui.rs `needs_a_hand`). The card that was tapped
//! stays as it was and says so for a minute.
use std::cell::Cell;
use std::time::{Duration, Instant};

const FOR: Duration = Duration::from_secs(60);
const WORDS: (&str, &str) = ("A computer tapped this", "Wait a minute, then tap again");

thread_local! {
    static UNTIL: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// Whether the system's `answer` to a tap is that it needs a hand.
pub fn wanted(answer: &str) -> bool {
    let wanted = answer == violet::TOUCH_THE_PHONE;
    if wanted {
        println!("home: an install needs a hand on the phone");
    }
    UNTIL.set(wanted.then(|| Instant::now() + FOR));
    wanted
}

/// What a card that offers an install says meanwhile: its title and the line under it.
pub fn words() -> Option<(&'static str, &'static str)> {
    UNTIL.get().map(|_| WORDS)
}

/// The minute is over: true once, and the cards are drawn with their own words again.
pub fn over(now: Instant) -> bool {
    let over = UNTIL.get().is_some_and(|t| now >= t);
    if over {
        UNTIL.set(None);
    }
    over
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_card_asks_for_a_hand_for_a_minute() {
        assert!(!wanted("ok") && !wanted("error not allowed") && !wanted("") && words().is_none());
        assert!(wanted("error touch the phone") && words() == Some(WORDS));
        assert!(!over(Instant::now()) && words().is_some());
        let later = Instant::now() + FOR;
        assert!(over(later) && !over(later) && words().is_none());
        assert!(wanted("error touch the phone") && !wanted("ok") && words().is_none(), "a hand did it");
    }
}
