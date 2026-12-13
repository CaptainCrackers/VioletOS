//! The Mac's app builds for this phone, as the Mac last told them. The Mac keeps the list and sends the whole of it
//! (`builds`) after every change and on every connection; this copy is replaced, never worked out. Home's tile and
//! the chat's cards both read it, so they cannot disagree. Nothing is stored: after a restart the Mac tells it again.
use std::time::{Duration, Instant};

use serde_json::Value;
use violet::faceplate::building::{self, Build};

/// A lost connection is usually back within seconds. Only after this do its builds read "Waiting for your Mac".
const GRACE: Duration = Duration::from_secs(20);
/// How many ended builds are remembered beyond the Mac's list; the chat keeps fewer cards than this.
const OLDER: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Stage {
    Queued,
    Building,
    Ready,
    Installing,
    Installed,
    Failed,
    Stopped,
}

impl Stage {
    fn from_wire(stage: &str) -> Option<Self> {
        Some(match stage {
            "queued" => Self::Queued,
            "building" => Self::Building,
            "ready" => Self::Ready,
            "installing" => Self::Installing,
            "installed" => Self::Installed,
            "failed" => Self::Failed,
            _ => return None,
        })
    }

    /// The stage of Home's tile; None once it ended.
    fn home(self) -> Option<building::Stage> {
        Some(match self {
            Self::Queued => building::Stage::Queued,
            Self::Building => building::Stage::Building,
            Self::Ready => building::Stage::Ready,
            Self::Installing => building::Stage::Installing,
            Self::Installed | Self::Failed | Self::Stopped => return None,
        })
    }

    /// The live build Home names when there are several: the one furthest along (the Mac's `foremost`).
    fn rank(self) -> u8 {
        match self {
            Self::Installing => 3,
            Self::Building => 2,
            Self::Ready => 1,
            _ => 0,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Queued => "App build queued",
            Self::Building => "Creating app…",
            Self::Ready => "App built · awaiting delivery",
            Self::Installing => "Installing app…",
            Self::Installed => "Installed on this phone",
            Self::Failed => "Didn’t finish · retry on your Mac",
            Self::Stopped => "Stopped",
        }
    }
}

#[derive(Clone)]
struct Job {
    id: u64,
    title: String,
    stage: Stage,
}

impl Job {
    /// A row of `builds` (`id`) or an older Mac's `mission_build` (`number`).
    fn read(v: &Value, id: &str) -> Option<Self> {
        let id = v[id].as_u64().filter(|&n| n > 0)?;
        let title = v["title"].as_str().filter(|s| !s.trim().is_empty() && !s.contains(['\r', '\n']))?;
        let mut stage = Stage::from_wire(v["stage"].as_str()?)?;
        if stage == Stage::Failed && v["stopped"] == true {
            stage = Stage::Stopped;
        }
        Some(Self { id, title: title.into(), stage })
    }

    fn live(&self) -> bool {
        self.stage.home().is_some()
    }
}

#[derive(Default)]
pub(crate) struct Builds {
    jobs: Vec<Job>,
    /// Builds that ended and have left the Mac's list, which has room for the latest outcomes only: what was last
    /// said of them stays true, and their cards may still stand in the chat.
    older: Vec<Job>,
    /// Those going on when the connection was lost, until the Mac has spoken of them again.
    was: Vec<Job>,
    /// The last list taken over this connection (the Mac's numbers grow); 0 before the first.
    sequence: u64,
    /// Whether the Mac has told its builds over this connection.
    told: bool,
    /// When the connection that last told them was lost.
    lost: Option<Instant>,
    /// The build that was going on and is now installed: Home's key says so once.
    installed: Option<String>,
    /// Builds that were going on and failed: the chat has to say so (`failed`).
    failed: Vec<(u64, String)>,
    /// What Home showed when this agent started, until the Mac speaks.
    before: Option<String>,
}

impl Builds {
    /// The agent starts. Home may still show a build from before it ended: it goes on until the Mac says otherwise.
    pub(crate) fn resume(home: &str) -> Self {
        let before = Build::parse(home).filter(|b| b.stage != building::Stage::Installed).map(|b| b.title);
        Self { before, ..Default::default() }
    }

    /// Builds that failed since this was last asked, with their names.
    pub(crate) fn failed(&mut self) -> Vec<(u64, String)> {
        std::mem::take(&mut self.failed)
    }

    /// The connection ended, or another took its place: what is known is from before.
    pub(crate) fn lost(&mut self, now: Instant) {
        if self.told {
            self.lost = Some(now);
            // Those it had not come to before it was lost again are still waited for.
            let live = self.jobs.iter().filter(|j| j.live() && self.was.iter().all(|w| w.id != j.id)).cloned();
            self.was = self.was.iter().cloned().chain(live).collect();
        }
        self.told = false;
        self.sequence = 0;
    }

    /// `builds`: all of them. Returns what to answer, the number of the list this phone now holds; None for one that
    /// cannot be read, which the Mac then sends again.
    pub(crate) fn take(&mut self, v: &Value) -> Option<u64> {
        let sequence = v["sequence"].as_u64().filter(|&n| n > 0)?;
        let rows = v["builds"].as_array()?;
        // One that came again (its answer was lost) or too late changes nothing, and is answered all the same.
        if sequence > self.sequence {
            self.sequence = sequence;
            // A stage this phone does not know says nothing about the other builds.
            self.replace(rows.iter().filter_map(|row| Job::read(row, "id")).collect());
            self.was.clear();
        }
        Some(self.sequence)
    }

    /// `mission_build`: one build, from a Mac that does not send lists. It tells all it knows when connecting, so
    /// the first one ends what was known before. Not so one marked `partial`: that Mac cannot read its own list for
    /// now, and this is all it knows. Returns false when it cannot be read.
    pub(crate) fn take_one(&mut self, v: &Value) -> bool {
        let Some(job) = Job::read(v, "number") else { return false };
        let partial = v["partial"] == true;
        let mut jobs = if self.told || partial { self.jobs.clone() } else { Vec::new() };
        match jobs.iter_mut().find(|j| j.id == job.id) {
            Some(old) => *old = job,
            None => jobs.push(job),
        }
        if partial {
            self.compare(&jobs);
            self.jobs = jobs;
        } else {
            self.replace(jobs);
        }
        true
    }

    /// Notes which of the builds that were going on have ended.
    fn compare(&mut self, next: &[Job]) {
        let (jobs, was) = (&self.jobs, &self.was);
        let went_on = |id: u64| jobs.iter().chain(was).any(|j| j.id == id && j.live());
        let landed = next.iter().find(|j| j.stage == Stage::Installed && went_on(j.id));
        if let Some(job) = landed {
            self.installed = Some(job.title.clone());
        }
        // Said while nothing else goes on, or not at all: never later, when another build ends.
        if next.iter().any(Job::live) {
            self.installed = None;
        }
        let ended = next.iter().filter(|j| j.stage == Stage::Failed && went_on(j.id));
        self.failed.extend(ended.map(|j| (j.id, j.title.clone())));
        self.was.retain(|j| next.iter().all(|n| n.id != j.id));
    }

    fn replace(&mut self, next: Vec<Job>) {
        self.compare(&next);
        self.before = None;
        if next.is_empty() {
            // The Mac knows of none at all (another Mac, or a new pairing): it does not stand behind these either.
            self.older.clear();
        } else {
            let left = std::mem::take(&mut self.jobs).into_iter().filter(|j| !j.live());
            self.older.extend(left);
            self.older.retain(|j| next.iter().all(|n| n.id != j.id));
            let over = self.older.len().saturating_sub(OLDER);
            self.older.drain(..over);
        }
        self.jobs = next;
        self.told = true;
        self.lost = None;
    }

    /// After a restart nothing is known of any build until the Mac speaks.
    pub(crate) fn unknown(&self) -> bool {
        !self.told && self.jobs.is_empty()
    }

    fn waiting(&self, now: Instant) -> bool {
        !self.told && self.lost.is_none_or(|at| now.saturating_duration_since(at) >= GRACE)
    }

    /// What the chat's card of this build says; None when the Mac has not spoken of it.
    pub(crate) fn label(&self, id: u64, now: Instant) -> Option<&'static str> {
        let job = self.jobs.iter().chain(&self.older).find(|j| j.id == id)?;
        Some(if job.live() && self.waiting(now) { building::WAITING } else { job.stage.label() })
    }

    /// What Home is told (the setting `agent.build`): the one live build furthest along, or that one was installed.
    pub(crate) fn home(&self, now: Instant) -> String {
        // The first of those equally far along: they go in this order.
        let first = self.jobs.iter().rev().filter(|j| j.live()).max_by_key(|j| j.stage.rank());
        if let Some((job, stage)) = first.and_then(|j| Some((j, j.stage.home()?))) {
            let stage = if self.waiting(now) { building::Stage::Waiting } else { stage };
            return Build { title: job.title.clone(), stage }.wire();
        }
        if let Some(title) = &self.before {
            return Build { title: title.clone(), stage: building::Stage::Waiting }.wire();
        }
        match &self.installed {
            Some(title) => Build { title: title.clone(), stage: building::Stage::Installed }.wire(),
            None => building::NONE.into(),
        }
    }
}

/// The value Home was told last. One that could not be set is tried again, not taken as told.
pub(crate) fn publish(last: &mut Option<String>, key: &str, value: &str, sys: impl FnOnce(&str) -> String) {
    if last.as_deref() != Some(value) && sys(&format!("set {key} {value}")).starts_with("ok") {
        *last = Some(value.into());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn list(sequence: u64, rows: &[(u64, &str, &str)]) -> Value {
        let rows: Vec<Value> = rows.iter().map(|(id, title, stage)| json!({"id": id, "title": title, "stage": stage})).collect();
        json!({"t": "builds", "sequence": sequence, "builds": rows})
    }

    fn one(number: u64, title: &str, stage: &str) -> Value {
        json!({"t": "mission_build", "number": number, "title": title, "stage": stage})
    }

    #[test]
    fn home_shows_a_build_only_while_it_goes_on() {
        let t = Instant::now();
        let mut b = Builds::default();
        assert_eq!(b.home(t), "-");
        for (n, (stage, home)) in [
            ("queued", "queued|Focus~Timer"),
            ("building", "building|Focus~Timer"),
            ("failed", "-"),
            ("queued", "queued|Focus~Timer"),
            ("ready", "ready|Focus~Timer"),
            ("installing", "installing|Focus~Timer"),
            ("installed", "installed|Focus~Timer"),
        ].into_iter().enumerate() {
            let n = n as u64 + 1;
            assert_eq!(b.take(&list(n, &[(178, "Focus Timer", stage)])), Some(n));
            assert_eq!(b.home(t), home, "{stage}");
        }
        assert_eq!(b.label(178, t), Some("Installed on this phone"));
    }

    #[test]
    fn an_old_outcome_never_hides_or_revives_a_build() {
        let t = Instant::now();
        let mut b = Builds::default();
        // what the Mac says on connecting: a live build among others that ended before
        b.take(&list(1, &[(1, "Rounds", "failed"), (2, "Focus Timer", "building"), (3, "Pomodoro", "installed"), (4, "Notes", "failed")]));
        assert_eq!(b.home(t), "building|Focus~Timer");
        // none that ended before is announced or shown
        b.take(&list(2, &[(1, "Rounds", "failed"), (3, "Pomodoro", "installed"), (4, "Notes", "failed")]));
        assert_eq!(b.home(t), "-");
        assert_eq!(b.take(&list(3, &[])), Some(3));
        assert_eq!(b.label(1, t), None, "an empty list is an answer too");
    }

    #[test]
    fn an_outcome_that_left_the_list_is_still_what_its_card_says() {
        let t = Instant::now();
        let mut b = Builds::default();
        b.take(&list(1, &[(1, "Rounds", "failed"), (2, "Focus Timer", "installed"), (3, "Notes", "building")]));
        // later builds pushed the first two out; the third is gone without an outcome
        b.take(&list(2, &[(4, "Pomodoro", "installed")]));
        assert_eq!((b.label(1, t), b.label(2, t)), (Some(Stage::Failed.label()), Some(Stage::Installed.label())));
        assert_eq!(b.label(3, t), None, "nothing is known of how it ended");
        assert_eq!(b.home(t), "-", "and Home says nothing of any");
        assert!(b.failed().is_empty());
        // tried again: what the Mac says now counts
        b.take(&list(3, &[(1, "Rounds", "building"), (4, "Pomodoro", "installed")]));
        assert_eq!(b.label(1, t), Some(Stage::Building.label()));
        b.take(&list(4, &[(4, "Pomodoro", "installed")]));
        assert_eq!(b.label(1, t), None, "the outcome before the new try does not come back");
        // a Mac that knows of none
        b.take(&list(5, &[]));
        assert_eq!((b.label(2, t), b.label(4, t)), (None, None));
        for n in 0..100 {
            b.take(&list(6 + n, &[(100 + n, "Many", "installed")]));
        }
        assert_eq!(b.older.len(), OLDER);
        assert_eq!(b.label(198, t), Some(Stage::Installed.label()));
    }

    #[test]
    fn two_builds_with_one_title_are_two_builds() {
        let t = Instant::now();
        let mut b = Builds::default();
        b.take(&list(1, &[(1, "Timer", "building"), (2, "Timer", "queued")]));
        b.take(&list(2, &[(1, "Timer", "failed"), (2, "Timer", "queued")]));
        assert_eq!((b.home(t), b.label(1, t), b.label(2, t)),
            ("queued|Timer".into(), Some("Didn’t finish · retry on your Mac"), Some("App build queued")));
    }

    #[test]
    fn the_one_furthest_along_is_named_first() {
        let t = Instant::now();
        let mut b = Builds::default();
        b.take(&list(1, &[(1, "A", "queued"), (2, "B", "ready"), (3, "C", "building"), (4, "D", "queued")]));
        assert_eq!(b.home(t), "building|C");
        b.take(&list(2, &[(1, "A", "queued"), (4, "D", "queued")]));
        assert_eq!(b.home(t), "queued|A");
    }

    #[test]
    fn an_install_is_announced_once_and_never_late() {
        let t = Instant::now();
        let mut b = Builds::default();
        b.take(&list(1, &[(1, "A", "installing"), (2, "B", "queued")]));
        b.take(&list(2, &[(1, "A", "installed"), (2, "B", "building")]));
        assert_eq!(b.home(t), "building|B");
        b.take(&list(3, &[(1, "A", "installed"), (2, "B", "failed")]));
        assert_eq!(b.home(t), "-", "B failed: that is not the moment to say A was installed");
    }

    #[test]
    fn a_list_that_comes_again_or_late_is_answered_and_changes_nothing() {
        let t = Instant::now();
        let mut b = Builds::default();
        assert_eq!(b.take(&list(7, &[(1, "A", "installed")])), Some(7));
        assert_eq!(b.take(&list(7, &[(1, "A", "building")])), Some(7), "its answer was lost");
        assert_eq!(b.take(&list(6, &[(1, "A", "building")])), Some(7), "it was overtaken");
        assert_eq!(b.home(t), "-");
        for bad in [json!({"builds": []}), json!({"sequence": 8}), json!({"sequence": 0, "builds": []}), json!({"sequence": 8, "builds": {}})] {
            assert_eq!(b.take(&bad), None, "{bad}");
        }
        // a row it cannot read does not cost the others
        b.take(&json!({"sequence": 8, "builds": [{"id": 1, "title": "A", "stage": "shipped"}, {"id": 2}, {"id": 3, "title": "C", "stage": "building"}]}));
        assert_eq!(b.home(t), "building|C");
        // a restarted Mac app counts from one again, over a new connection
        b.lost(t);
        assert_eq!(b.take(&list(1, &[])), Some(1));
        assert_eq!(b.home(t), "-");
    }

    #[test]
    fn a_lost_mac_is_waited_for_and_a_short_drop_is_not_shown() {
        let t = Instant::now();
        let after = |s| t + Duration::from_secs(s);
        let mut b = Builds::default();
        b.take(&list(5, &[(1, "Rounds", "building"), (2, "Notes", "failed")]));
        b.lost(t);
        b.lost(after(5)); // the link and the peer both say so, or it was lost again before the Mac spoke
        assert_eq!(b.home(after(19)), "building|Rounds");
        assert_eq!((b.home(after(20)), b.label(1, after(20))), ("waiting|Rounds".into(), Some("Waiting for your Mac")));
        assert_eq!(b.label(2, after(20)), Some("Didn’t finish · retry on your Mac"), "what ended stays so");
        assert_eq!(b.home(after(9000)), "waiting|Rounds", "a long build is never given up on");
        b.take(&list(6, &[(1, "Rounds", "installed")]));
        assert_eq!(b.home(after(9001)), "installed|Rounds");
    }

    #[test]
    fn an_older_mac_tells_its_builds_one_at_a_time() {
        let t = Instant::now();
        let mut b = Builds::default();
        for (n, title, stage) in [(1, "A", "building"), (2, "B", "failed"), (3, "C", "installed")] {
            assert!(b.take_one(&one(n, title, stage)));
        }
        assert_eq!(b.home(t), "building|A", "the last message is not the only one");
        assert!(!b.take_one(&one(0, "A", "building")) && !b.take_one(&one(1, "A", "shipped")) && !b.take_one(&one(1, "", "failed")));
        // it reconnects and no longer speaks of A
        b.lost(t);
        b.take_one(&one(2, "B", "failed"));
        assert_eq!((b.home(t), b.label(1, t)), ("-".into(), None));
        b.take_one(&one(4, "D", "installing"));
        b.take_one(&one(4, "D", "installed"));
        assert_eq!(b.home(t), "installed|D");
    }

    #[test]
    fn an_older_mac_still_says_what_ended_while_it_was_away() {
        let t = Instant::now();
        let mut b = Builds::default();
        b.take_one(&one(1, "A", "failed"));
        b.take_one(&one(2, "B", "building"));
        b.take_one(&one(3, "C", "installing"));
        b.failed();
        b.lost(t);
        b.lost(t); // lost again before it spoke
        // it goes through its history, oldest first
        b.take_one(&one(1, "A", "failed"));
        assert!(b.failed().is_empty(), "history is not news");
        b.take_one(&one(2, "B", "failed"));
        assert_eq!(b.failed(), [(2, "B".to_string())]);
        b.take_one(&one(3, "C", "installed"));
        assert_eq!(b.home(t), "installed|C");
        b.take_one(&one(2, "B", "failed"));
        assert!(b.failed().is_empty(), "said once");
        // lost again before it came to D
        b.take_one(&one(4, "D", "building"));
        b.lost(t);
        b.take_one(&one(1, "A", "failed"));
        b.lost(t);
        b.take_one(&one(1, "A", "failed"));
        b.take_one(&one(4, "D", "failed"));
        assert_eq!(b.failed(), [(4, "D".to_string())]);
    }

    #[test]
    fn a_mac_that_cannot_read_its_list_ends_nothing_else() {
        let t = Instant::now();
        let late = t + Duration::from_secs(60);
        let mut b = Builds::default();
        b.take(&list(1, &[(1, "A", "building")]));
        b.lost(t);
        assert!(b.take_one(&json!({"number": 2, "title": "B", "stage": "failed", "partial": true})));
        assert_eq!((b.home(late), b.label(1, late)), ("waiting|A".into(), Some("Waiting for your Mac")));
        assert_eq!(b.label(2, late), Some("Didn’t finish · retry on your Mac"));
        b.take(&list(1, &[(1, "A", "failed"), (2, "B", "failed")]));
        assert_eq!((b.home(late), b.failed()), ("-".into(), vec![(1, "A".to_string())]));
    }

    #[test]
    fn a_restarted_agent_does_not_say_that_the_build_is_over() {
        let t = Instant::now();
        let mut b = Builds::resume("building|Focus~Timer\n");
        assert!(b.unknown());
        assert_eq!(b.home(t), "waiting|Focus~Timer");
        b.take(&list(1, &[(9, "Other", "failed")]));
        assert_eq!((b.home(t), b.failed().len()), ("-".into(), 0), "the Mac settles it, and nothing is told of old builds");
        for over in ["-", "", "error", "installed|Rounds"] {
            assert_eq!(Builds::resume(over).home(t), "-");
        }
    }

    #[test]
    fn a_failure_is_handed_over_once_also_when_it_happened_meanwhile() {
        let t = Instant::now();
        let mut b = Builds::default();
        b.take(&list(1, &[(1, "Rounds", "failed"), (2, "Notes", "building"), (3, "Maps", "queued")]));
        assert!(b.failed().is_empty(), "history is not news");
        b.lost(t);
        b.take(&json!({"sequence": 1, "builds": [{"id": 1, "title": "Rounds", "stage": "failed"},
            {"id": 2, "title": "Notes", "stage": "failed"}, {"id": 3, "title": "Maps", "stage": "failed", "stopped": true}]}));
        assert_eq!(b.failed(), [(2, "Notes".to_string())]);
        assert!(b.failed().is_empty());
    }

    #[test]
    fn a_stopped_build_is_not_called_failed() {
        let mut b = Builds::default();
        b.take(&json!({"sequence": 1, "builds": [{"id": 1, "title": "A", "stage": "failed", "stopped": true}]}));
        assert_eq!(b.label(1, Instant::now()), Some("Stopped"));
    }

    #[test]
    fn what_could_not_be_set_is_set_again() {
        let mut last = None;
        publish(&mut last, "agent.build", "building|A", |_| "error\n".into());
        assert_eq!(last, None);
        publish(&mut last, "agent.build", "building|A", |c| { assert_eq!(c, "set agent.build building|A"); "ok\n".into() });
        publish(&mut last, "agent.build", "building|A", |_| panic!("told already"));
        assert_eq!(last.as_deref(), Some("building|A"));
    }
}
