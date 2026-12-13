//! (9 Dec) The build on Home (Faceplate os/shell.js `drawHome`, `interactions.building`; references
//! owner-building-ring, owner-building-plant): while the Mac builds an app for the phone, Home shows
//! one black tile first, with the app's name and the stage the Mac reports.
//!
//! The Mac tells the agent of every build (agent/builds.rs); only the agent hears it, so it tells
//! Home through the runtime's shared settings, as it tells Home its voice (`agent.ui`):
//! `agent.build` is "STAGE|TITLE", the title's spaces as `~` (a setting is one word of at most 64
//! bytes), or "-" when nothing is going on. Home shows builds only while they go on: how one
//! ended is the chat's and the Mac's to say, and an app that was installed arrives on Home itself.
//! It is kept in memory only (`agent.*` settings never reach storage).
use super::interactions::building;

/// The shared setting the agent writes and Home reads.
pub const KEY: &str = "agent.build";
/// Nothing is being built.
pub const NONE: &str = "-";
/// What a build says whose Mac has not been heard from: it may go on, or have ended.
pub const WAITING: &str = "Waiting for your Mac";
/// The runtime's limit for a setting's value (runtime/open/device.rs `set`).
const MOST: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    Queued,
    Building,
    /// built on the Mac, on its way to the phone
    Ready,
    Installing,
    /// the Mac is not connected, so nobody knows how far it is
    Waiting,
    /// it was going on and is installed: no tile, but the agent's key says so for a moment
    Installed,
}

impl Stage {
    pub fn wire(self) -> &'static str {
        match self {
            Stage::Queued => "queued",
            Stage::Building => "building",
            Stage::Ready => "ready",
            Stage::Installing => "installing",
            Stage::Waiting => "waiting",
            Stage::Installed => "installed",
        }
    }

    pub fn from_wire(word: &str) -> Option<Self> {
        Some(match word {
            "queued" => Stage::Queued,
            "building" => Stage::Building,
            "ready" => Stage::Ready,
            "installing" => Stage::Installing,
            "waiting" => Stage::Waiting,
            "installed" => Stage::Installed,
            _ => return None,
        })
    }

    /// Which of the design's three steps it is (0, 1, 2): waiting its turn, creating the app,
    /// installing it. Built and on its way to the phone is the last step already (the design has
    /// three; delivery is part of putting it on the phone). None while its Mac is away, and at its end.
    pub fn step(self) -> Option<usize> {
        match self {
            Stage::Queued => Some(0),
            Stage::Building => Some(1),
            Stage::Ready | Stage::Installing => Some(2),
            Stage::Waiting | Stage::Installed => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Build {
    pub title: String,
    pub stage: Stage,
}

impl Build {
    /// What the agent writes: "STAGE|TITLE", within the setting's 64 bytes (the title cut on a
    /// character).
    pub fn wire(&self) -> String {
        let head = format!("{}|", self.stage.wire());
        let mut out = head.clone();
        for ch in self.title.trim().chars() {
            let ch = if ch.is_whitespace() || ch == '|' { '~' } else { ch };
            if out.len() + ch.len_utf8() > MOST {
                break;
            }
            out.push(ch);
        }
        out
    }

    /// What Home reads; None for "-", an error or anything it cannot read.
    pub fn parse(value: &str) -> Option<Self> {
        let (stage, title) = value.trim().split_once('|')?;
        let stage = Stage::from_wire(stage)?;
        let title = title.replace('~', " ").trim().to_string();
        (!title.is_empty()).then_some(Build { title, stage })
    }

    /// The tile's first line: "Building Rounds", or only its name while nobody can say that it is.
    pub fn heading(&self) -> String {
        if self.moving() { format!("Building {}", self.title) } else { self.title.clone() }
    }

    /// Its second line: "Waiting its turn · 1 of 3", or that its Mac is away.
    pub fn says(&self) -> String {
        match self.stage.step() {
            Some(i) => format!("{} · {} of {}", building::STEPS[i], i + 1, building::STEPS.len()),
            None => WAITING.to_string(),
        }
    }

    /// How far the line at the tile's foot is filled (os/shell.js: the middle of the step's
    /// share); None while its Mac is away (no line).
    pub fn filled(&self) -> Option<f32> {
        self.stage.step().map(|i| (i as f32 + 0.5) / building::STEPS.len() as f32)
    }

    /// The picture moves while the build is known to go on, and stands still otherwise.
    pub fn moving(&self) -> bool {
        self.stage.step().is_some()
    }

    /// As Home may show it: without the agent running nobody hears the Mac, and what the agent
    /// said last is no longer news. `running` is the runtime's list; one that does not even name
    /// Home is no answer.
    fn heard(mut self, running: &str) -> Self {
        let runs = |app: &str| running.split_whitespace().any(|r| r == app);
        if self.moving() && runs("/apps/home") && !runs("/apps/agent") {
            self.stage = Stage::Waiting;
        }
        self
    }
}

/// The build the agent last told Home of (read from the shared settings).
pub fn read() -> Option<Build> {
    Build::parse(&crate::sys(&format!("get {KEY}"))).map(|b| b.heard(&crate::sys("running")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stage_goes_to_the_wire_and_back() {
        let b = Build { title: "Focus Timer".into(), stage: Stage::Building };
        assert_eq!(b.wire(), "building|Focus~Timer");
        assert_eq!(Build::parse(&b.wire()), Some(b));
        assert_eq!(Build::parse("queued|Rounds\n").map(|b| b.stage), Some(Stage::Queued));
        assert_eq!(Build::parse("ready|Rounds").map(|b| b.stage), Some(Stage::Ready));
        assert_eq!(Build::parse("installing|Rounds").map(|b| b.stage), Some(Stage::Installing));
        assert_eq!(Build::parse("waiting|Rounds").map(|b| b.stage), Some(Stage::Waiting));
        assert_eq!(Build::parse("installed|Rounds").map(|b| b.stage), Some(Stage::Installed));
    }

    #[test]
    fn nothing_and_what_cannot_be_read_show_no_tile() {
        for v in ["", "-", "error", "failed|Rounds", "building|", "building|~~", "Rounds"] {
            assert_eq!(Build::parse(v), None, "{v:?}");
        }
    }

    #[test]
    fn a_long_title_is_cut_to_the_settings_64_bytes() {
        let b = Build { title: "A very long name for an app that somebody asked the agent for, with more".into(), stage: Stage::Installing };
        let w = b.wire();
        assert!(w.len() <= 64 && w.starts_with("installing|A~very~long"));
        assert!(!w.contains(' '));
        let b = Build { title: "Ünïcödé ".repeat(10), stage: Stage::Queued };
        assert!(b.wire().len() <= 64 && Build::parse(&b.wire()).is_some());
    }

    #[test]
    fn the_tile_says_the_design_s_words() {
        let at = |stage| Build { title: "Rounds".into(), stage };
        assert_eq!(at(Stage::Queued).heading(), "Building Rounds");
        assert_eq!(at(Stage::Queued).says(), "Waiting its turn · 1 of 3");
        assert_eq!(at(Stage::Building).says(), "Creating the app · 2 of 3");
        assert_eq!(at(Stage::Ready).says(), "Installing it · 3 of 3");
        assert_eq!(at(Stage::Installing).says(), "Installing it · 3 of 3");
        assert_eq!((at(Stage::Waiting).heading(), at(Stage::Waiting).says()), ("Rounds".into(), "Waiting for your Mac".into()));
        // the line: the middle of each step's third (owner-building-ring 50 of 296, -plant 246)
        assert_eq!(at(Stage::Queued).filled(), Some(0.5 / 3.0));
        assert_eq!(at(Stage::Installing).filled(), Some(2.5 / 3.0));
        assert_eq!(at(Stage::Waiting).filled(), None);
        assert!(!at(Stage::Waiting).moving() && !at(Stage::Installed).moving() && at(Stage::Building).moving());
    }

    #[test]
    fn without_the_agent_nobody_knows_how_far_it_is() {
        let b = Build { title: "Rounds".into(), stage: Stage::Building };
        assert_eq!(b.clone().heard("/apps/home /apps/agent\n").stage, Stage::Building);
        assert_eq!(b.clone().heard("/apps/home /apps/notes\n").stage, Stage::Waiting);
        assert_eq!(b.heard("").stage, Stage::Building, "no answer is no news");
    }
}
