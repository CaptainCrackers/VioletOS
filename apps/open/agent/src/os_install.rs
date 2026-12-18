//! A whole system the owner's Mac built, installed over the link
//! (docs/agent-protocol.md "A system from the Mac").
//!
//! The Mac sends the signed manifest first (`os_install`). Storage holds it,
//! the supervisor checks it, and Display asks the owner, with the Mac's name
//! and its key's code read from that manifest, and the passcode
//! (runtime/open/update.rs `update ask`). Only then does the phone pull the
//! image, piece by piece (`os_need`), into the other boot slot, have Storage
//! read it back, and make that slot the next start. Nothing here is trusted
//! with that decision: the supervisor refuses a manifest of the Mac's that
//! Display did not record as approved, and an image that is not the signed one.
//!
//! `OsInstall` is the transfer, stepped by the Agent's loop. `Record` is what
//! is kept of the system in a boot slot, across restarts: to say whether the
//! phone came back with it or went back to the one before, and whose system
//! runs. Each slot has its own, as the one before may be the Mac's too.
//!
//! The owner may ask only to try it ("Try it first" on Home): the next restart
//! then goes back by itself unless the owner keeps it. That is Display's and
//! Storage's doing (`update ask try`); here it is only told.
use std::collections::VecDeque;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

/// What of the manifest sector the Mac sends: the signed VOT1 header and the owner's block.
pub const MANIFEST: usize = 224;
const SECTOR: usize = 512;
/// The key ID of a system signed by the phone's owner (system/package-manager/ota.rs `OWNER_KEY_ID`).
const OWNER_KEY: u32 = 3;
/// A piece as it is asked for and written: 64 KiB, the most one `update write` takes.
const PIECE: usize = 128 * SECTOR;
/// Pieces on their way at once: 256 KiB over the direct path, 64 KiB over the relay.
const AHEAD_DIRECT: usize = 4;
const AHEAD_RELAY: usize = 1;
/// Sectors read back and hashed in one step (runtime/open/update.rs).
const HASH_STEP: u32 = 2048;
/// A locked phone, or one with another question up: how long until Display takes the question.
const ASK_WAIT: Duration = Duration::from_secs(600);
/// The question is up: how long the owner has to answer it.
const ANSWER_WAIT: Duration = Duration::from_secs(120);
const ANSWER_EVERY: Duration = Duration::from_millis(250);
/// No data for this long while the Mac is there: the same is asked for again, RETRIES times.
const STALL: Duration = Duration::from_secs(30);
const RETRIES: u32 = 3;
/// Without the Mac for this long the transfer is given up.
const AWAY: Duration = Duration::from_secs(600);

/// What a transfer needs of the phone. The tests have a model of it.
pub trait Phone {
    /// A command of /dev/violet/sys, and its answer.
    fn sys(&mut self, line: &str) -> String;
    /// Put the next piece where the runtime takes it from (`update.rs` `staging`).
    fn stage(&mut self, piece: &[u8]) -> std::io::Result<()>;
    /// A message to the Mac.
    fn send(&mut self, message: Value);
}

/// The way to the Mac now.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Link {
    Away,
    Relay,
    Direct,
}

#[derive(PartialEq, Debug)]
enum Step {
    /// The question is not up yet (the phone is locked, or busy with another one: `told`, the
    /// owner was notified).
    Asking { until: Instant, next: Instant, told: bool },
    /// It is up since `since`.
    Waiting { since: Instant, next: Instant },
    Pulling,
    /// Sectors read back so far.
    Hashing(u32),
    /// The next start runs it.
    Applied,
    Failed(String),
}

/// A piece asked of the Mac, and what of it has come (in order from its start).
struct Want {
    first: u32,
    len: usize,
    data: Vec<u8>,
}

impl Want {
    fn at(&self) -> u64 {
        u64::from(self.first) * SECTOR as u64
    }
    fn whole(&self) -> bool {
        self.data.len() == self.len
    }
    /// Ask for what is still missing of it.
    fn ask(&self, offer_id: &str, phone: &mut dyn Phone) {
        phone.send(json!({"t": "os_need", "offer_id": offer_id, "offset": self.at() + self.data.len() as u64, "len": self.len - self.data.len()}));
    }
}

/// Where a transfer stands, as the card on Home and `offer_status` say it.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Stand {
    pub state: &'static str,
    pub pct: u8,
    pub message: String,
}

pub struct OsInstall {
    pub offer_id: String,
    pub title: String,
    pub mac_name: String,
    /// The slot that runs now, 'a' or 'b': the system goes into the other one.
    pub from: char,
    /// To be started once, not installed for good.
    as_try: bool,
    manifest: Vec<u8>,
    sectors: u32,
    step: Step,
    /// Sectors in the slot so far.
    written: u32,
    wants: VecDeque<Want>,
    /// When something new of what was asked for last came, or was asked for.
    heard: Instant,
    retries: u32,
    away: Option<Instant>,
}

/// Whether an answer is one of the runtime's to a command it does not have or that this app may not use.
fn unknown(answer: &str) -> bool {
    answer.is_empty() || answer.starts_with("error usage") || answer.starts_with("error only") || answer.starts_with("error not allowed")
}

/// What the supervisor's refusal codes mean for a system from the Mac (supervisor.c `ota_request`).
/// The first sentence of a failure has to fit Home's card (its mac_offer.rs measures them all).
fn refusal(code: Option<u32>) -> &'static str {
    match code {
        Some(1) => "The build arrived damaged",
        Some(2) => "The build is for another model",
        Some(3) => "The phone takes no Mac builds",
        Some(4) => "The build's signature is not valid",
        Some(5) => "The build is older than this system",
        Some(6) => "The build does not fit this phone",
        Some(7) => "It is not the build your Mac signed",
        Some(8) => "The phone could not store the build",
        Some(10) => "The build was not allowed",
        _ => "The phone could not switch to it",
    }
}

pub const NO_TRY: &str = "This phone cannot try a system";
/// Nothing is installed, and no apps are taken, over a system that is only being tried: the
/// runtime's `error trying a system`, in words.
pub const TRYING: &str = "You are trying a system. Keep it or restart first";

fn restart_words(as_try: bool) -> &'static str {
    if as_try { "Restart the phone to try it" } else { "Restart the phone to start it" }
}

fn field<T: std::str::FromStr>(answer: &str, key: &str) -> Option<T> {
    violet::fields(answer).get(key).and_then(|v| v.parse().ok())
}

fn le32(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([b[at], b[at + 1], b[at + 2], b[at + 3]])
}

impl OsInstall {
    /// Take an `os_install` message: check what it says, give its manifest to Storage, have the
    /// supervisor check that, and go on to ask the owner: to install it, or only to try it
    /// (`as_try`). Nothing in the other slot changes.
    pub fn begin(v: &Value, as_try: bool, now: Instant, phone: &mut dyn Phone) -> Result<OsInstall, String> {
        let text = |k: &str| v[k].as_str().unwrap_or("").trim().to_string();
        let damaged = || refusal(Some(1)).to_string();
        let manifest = manifest_of(v).ok_or_else(damaged)?;
        if &manifest[..4] != b"VOT1" || le32(&manifest, 4) != OWNER_KEY {
            return Err(damaged());
        }
        let sectors = le32(&manifest, 20).div_ceil(SECTOR as u32);
        if sectors == 0 || v["size"].as_u64() != Some(u64::from(sectors) * SECTOR as u64) {
            return Err(damaged());
        }
        let info = phone.sys("update info");
        // (the slot's last sector holds the manifest)
        match field::<u32>(&info, "slot") {
            None | Some(0 | 1) => return Err("This phone has only one system slot".into()),
            Some(slot) if sectors >= slot => return Err(refusal(Some(6)).into()),
            _ => {}
        }
        if violet::previous::trying(&info) == Some(true) {
            return Err(TRYING.into());
        }
        if field::<u32>(&info, "trial") != Some(0) {
            return Err("Try again in a minute. This system has only just started. If it goes on, restart the phone".into());
        }
        let from = field(&info, "running").ok_or("This phone has only one system slot")?;
        let mut whole = manifest.clone();
        whole.resize(SECTOR, 0);
        phone.stage(&whole).map_err(|e| crate::pull::unnumbered(&format!("The phone could not store the build. {e}")))?;
        if !phone.sys("update manifest").starts_with("ok") {
            return Err(refusal(Some(8)).into());
        }
        let checked = phone.sys("update check");
        // (allowed already: the runtime says at once whether that yes was to this, `update ask`)
        if !checked.starts_with("ok") && field(&checked, "refused") != Some(10) {
            return Err(refusal(field(&checked, "refused")).into());
        }
        Ok(OsInstall {
            offer_id: text("offer_id"),
            title: text("title"),
            mac_name: text("mac_name"),
            from,
            as_try,
            manifest,
            sectors,
            step: Step::Asking { until: now + ASK_WAIT, next: now, told: false },
            written: 0,
            wants: VecDeque::new(),
            heard: now,
            retries: 0,
            away: None,
        })
    }

    /// The message names the system this transfer is of: it goes on, the owner is not asked again.
    pub fn is_for(&self, v: &Value) -> bool {
        v["offer_id"].as_str() == Some(self.offer_id.as_str()) && manifest_of(v).as_deref() == Some(&self.manifest[..])
    }

    pub fn applied(&self) -> bool {
        self.step == Step::Applied
    }

    pub fn failed(&self) -> bool {
        matches!(self.step, Step::Failed(_))
    }

    pub fn stand(&self) -> Stand {
        let say = |state, pct: u64, message: &str| Stand { state, pct: pct.min(100) as u8, message: message.into() };
        match &self.step {
            Step::Asking { .. } => say("approving", 0, "Unlock your phone to allow it"),
            Step::Waiting { .. } => say("approving", 0, "Waiting for you to allow it"),
            // one bar for both: four fifths while it comes, the last fifth while it is read back
            Step::Pulling => say("installing", u64::from(self.written) * 80 / u64::from(self.sectors), if self.away.is_some() { "Waiting for your Mac" } else { "" }),
            // (no words: by them Home tells it from the check after the restart, `look_os`)
            Step::Hashing(done) => say("verifying", 80 + u64::from(*done) * 19 / u64::from(self.sectors), ""),
            Step::Applied => say("restart_ready", 100, restart_words(self.as_try)),
            Step::Failed(why) => say("failed", 0, why),
        }
    }

    /// A new session with the Mac, or its word that it has the image again: what was on its way
    /// is asked for anew.
    pub fn resume(&mut self) {
        self.wants.clear();
        self.retries = 0;
    }

    /// A `0x34` record: `offset u32 LE | bytes`. What was not asked for, or is there already, is
    /// left out.
    pub fn data(&mut self, body: &[u8], now: Instant) {
        let Some((head, bytes)) = body.split_first_chunk::<4>() else { return };
        let at = u64::from(u32::from_le_bytes(*head));
        let end = at + bytes.len() as u64;
        for w in &mut self.wants {
            let have = w.at() + w.data.len() as u64;
            if !w.whole() && at <= have && have < end {
                let new = &bytes[(have - at) as usize..];
                w.data.extend_from_slice(&new[..new.len().min(w.len - w.data.len())]);
                self.heard = now;
                self.retries = 0;
            }
        }
    }

    /// Go on with it: called on every pass of the Agent's loop. One step never waits for the Mac
    /// or the owner.
    pub fn step(&mut self, now: Instant, link: Link, phone: &mut dyn Phone) {
        if let Err(why) = self.go(now, link, phone) {
            self.step = Step::Failed(why);
        }
    }

    fn go(&mut self, now: Instant, link: Link, phone: &mut dyn Phone) -> Result<(), String> {
        match self.step {
            Step::Asking { until, next, told } if now >= next => {
                let answer = phone.sys(if self.as_try { "update ask try" } else { "update ask" });
                if answer.starts_with("ok") {
                    self.step = Step::Waiting { since: now, next: now + ANSWER_EVERY };
                } else if answer.starts_with("error this phone cannot try") {
                    return Err(NO_TRY.into());
                } else if unknown(&answer) {
                    return Err(refusal(Some(3)).into());
                } else if let Some(code) = field(&answer, "refused") {
                    return Err(refusal(Some(code)).into());
                } else if now >= until {
                    return Err("Nobody allowed it on the phone".into());
                } else {
                    if !told {
                        phone.sys("notify Unlock the phone to allow a system from your Mac");
                    }
                    self.step = Step::Asking { until, next: now + Duration::from_secs(1), told: true };
                }
            }
            Step::Waiting { since, next } if now >= next => {
                let answer = phone.sys("update answer");
                match answer.trim().trim_start_matches("ok ") {
                    "allowed" => {
                        self.step = Step::Pulling;
                        self.heard = now;
                    }
                    "pending" if now - since < ANSWER_WAIT => self.step = Step::Waiting { since, next: now + ANSWER_EVERY },
                    "pending" => {
                        self.withdraw(phone);
                        return Err("Nobody allowed it on the phone".into());
                    }
                    _ => return Err(refusal(Some(10)).into()),
                }
            }
            Step::Pulling => self.pull(now, link, phone)?,
            Step::Hashing(done) if done < self.sectors => {
                let n = (self.sectors - done).min(HASH_STEP);
                let answer = phone.sys(&format!("update hash {done} {n}"));
                if answer.strip_prefix("ok ").and_then(|v| v.trim().parse().ok()) != Some(done + n) {
                    return Err(refusal(Some(8)).into());
                }
                self.step = Step::Hashing(done + n);
            }
            Step::Hashing(_) => {
                let answer = phone.sys("update apply");
                if !answer.starts_with("ok") {
                    return Err(refusal(field(&answer, "refused")).into());
                }
                self.step = Step::Applied;
            }
            _ => {}
        }
        Ok(())
    }

    fn pull(&mut self, now: Instant, link: Link, phone: &mut dyn Phone) -> Result<(), String> {
        while self.wants.front().is_some_and(Want::whole) {
            let w = self.wants.pop_front().unwrap();
            phone.stage(&w.data).map_err(|e| crate::pull::unnumbered(&format!("The phone could not store the build. {e}")))?;
            if !phone.sys(&format!("update write {}", w.first)).starts_with("ok") {
                return Err(refusal(Some(8)).into());
            }
            self.written += (w.len / SECTOR) as u32;
        }
        if self.written == self.sectors {
            self.step = Step::Hashing(0);
            return Ok(());
        }
        if link == Link::Away {
            let since = *self.away.get_or_insert(now);
            self.resume();
            return if now - since < AWAY { Ok(()) } else { Err("Your Mac was away for too long".into()) };
        }
        self.away = None;
        if self.wants.is_empty() {
            self.heard = now;
        } else if now - self.heard >= STALL {
            if self.retries == RETRIES {
                return Err("Your Mac stopped sending the build".into());
            }
            self.retries += 1;
            self.heard = now;
            for w in self.wants.iter().filter(|w| !w.whole()) {
                w.ask(&self.offer_id, phone);
            }
        }
        let ahead = if link == Link::Direct { AHEAD_DIRECT } else { AHEAD_RELAY };
        while self.wants.len() < ahead {
            let first = self.wants.back().map_or(self.written, |w| w.first + (w.len / SECTOR) as u32);
            if first == self.sectors {
                break;
            }
            let len = PIECE.min((self.sectors - first) as usize * SECTOR);
            let want = Want { first, len, data: Vec::with_capacity(len) };
            want.ask(&self.offer_id, phone);
            self.wants.push_back(want);
        }
        Ok(())
    }

    /// Give it up (the owner dismissed it, or the Mac called it off). An image only partly in the
    /// other slot never starts: Storage closed that slot at the first piece.
    pub fn cancel(mut self, phone: &mut dyn Phone) {
        self.withdraw(phone);
    }

    /// Take the question back from the screen: Display drops it once Storage holds another manifest.
    fn withdraw(&mut self, phone: &mut dyn Phone) {
        if matches!(self.step, Step::Waiting { .. }) && phone.stage(&[0; SECTOR]).is_ok() {
            phone.sys("update manifest");
        }
    }
}

/// The manifest of an `os_install`: exactly its signed header and the owner's block.
fn manifest_of(v: &Value) -> Option<Vec<u8>> {
    crate::secure::unhex(v["manifest"].as_str()?).filter(|m| m.len() == MANIFEST)
}

/// How an installed system turned out.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Outcome {
    /// Not known yet: the phone has not restarted, or the new system is still on trial.
    Restart,
    /// It has run long enough to be kept. (Another system may run by now: `Record::runs`.)
    Installed,
    /// The phone runs the system from before again.
    RolledBack,
}

/// The system that runs, once the runtime has said all of it.
#[derive(Clone, PartialEq, Debug)]
pub struct Now {
    pub slot: char,
    /// It may still go back to the one before by itself.
    pub trial: bool,
    /// It is only being tried, so the next restart does (`violet::previous::trying`).
    pub trying: Option<bool>,
    /// The image's digest (`overlay status` base).
    pub base: String,
}

impl Now {
    /// From `update info` and that digest. None: a read failed, so nothing is known yet (a phone
    /// with one slot has no `Record`).
    pub fn of(info: &str, base: &str) -> Option<Now> {
        let (slot, trial) = (field(info, "running")?, field::<u32>(info, "trial")? != 0);
        (!base.is_empty()).then(|| Now { slot, trial, trying: violet::previous::trying(info), base: base.into() })
    }
}

/// What is kept of a system of the Mac's in a boot slot, from before its restart on (`Files`).
#[derive(Clone, PartialEq, Debug)]
pub struct Record {
    pub offer_id: String,
    pub title: String,
    pub mac_name: String,
    /// The slot it is in, 'a' or 'b'.
    pub slot: char,
    /// Its image's digest, once it is known to run: another system may take the slot later.
    pub base: String,
    pub outcome: Outcome,
    /// The Mac knows the outcome (`os_ack`).
    pub told: bool,
    /// The Mac was reached from this system.
    pub linked: bool,
    /// The owner keeps it although it has not reached the Mac.
    pub kept: bool,
    /// The owner asked only to try it.
    pub as_try: bool,
    /// And it ran well: back in the system from before, the phone did what was asked.
    pub tried: bool,
    /// Its card came from the Mac's list (`offer_list`), at this gen (`StagedOffer::listed`).
    pub gen: Option<u64>,
}

impl Record {
    /// What is kept once `i` is the next start.
    pub fn of(i: &OsInstall) -> Record {
        Record {
            offer_id: i.offer_id.clone(),
            title: i.title.clone(),
            mac_name: i.mac_name.clone(),
            slot: if i.from == 'a' { 'b' } else { 'a' },
            base: String::new(),
            outcome: Outcome::Restart,
            told: false,
            linked: false,
            kept: false,
            as_try: i.as_try,
            tried: false,
            gen: None,
        }
    }

    fn parse(v: &Value) -> Option<Record> {
        let text = |k: &str| v[k].as_str().map(String::from);
        Some(Record {
            offer_id: text("offer_id")?,
            title: text("title")?,
            mac_name: text("mac_name")?,
            slot: text("slot")?.parse().ok().filter(|s| matches!(s, 'a' | 'b'))?,
            base: text("base")?,
            outcome: match v["outcome"].as_str()? {
                "restart" => Outcome::Restart,
                "installed" => Outcome::Installed,
                "rolled_back" => Outcome::RolledBack,
                _ => return None,
            },
            told: v["told"] == true,
            linked: v["linked"] == true,
            kept: v["kept"] == true,
            as_try: v["try"] == true,
            tried: v["tried"] == true,
            gen: v["gen"].as_u64(),
        })
    }

    fn json(&self) -> Value {
        let mut v = json!({
            "offer_id": self.offer_id, "title": self.title, "mac_name": self.mac_name,
            "slot": self.slot.to_string(), "base": self.base, "outcome": self.outcome.word(),
            "told": self.told, "linked": self.linked, "kept": self.kept, "try": self.as_try, "tried": self.tried,
        });
        if let Some(gen) = self.gen {
            v["gen"] = gen.into();
        }
        v
    }

    /// The file's records, at most one for each slot.
    pub fn read(text: &str) -> Vec<Record> {
        serde_json::from_str::<Vec<Value>>(text).unwrap_or_default().iter().filter_map(Record::parse).collect()
    }

    pub fn write(records: &[Record]) -> String {
        Value::from(records.iter().map(Record::json).collect::<Vec<_>>()).to_string()
    }

    /// What the Mac is told of it; None while that is not known.
    pub fn stand(&self, now: Option<&Now>) -> Option<Stand> {
        let (state, pct, message) = match self.outcome {
            // (Home has a Keep key by the 100)
            Outcome::Restart if self.trying(now) == Some(true) => ("trying", 100, ""),
            Outcome::Restart if self.trying(now).is_some() => ("trying", 0, "Making sure it runs well"),
            Outcome::Restart => ("restart_ready", 100, restart_words(self.as_try)),
            Outcome::RolledBack if self.as_try && self.tried => ("went_back", 0, "The system from before is back"),
            Outcome::RolledBack if self.as_try => ("rolled_back", 0, "It stopped before it was ready, so the phone went back"),
            Outcome::RolledBack => ("rolled_back", 0, "It did not start. The system from before is back"),
            Outcome::Installed if self.runs(now?) => ("installed", 100, ""),
            // (the Mac never heard that it ran; while the other one is on trial the phone may be back)
            Outcome::Installed if now?.trial => return None,
            Outcome::Installed => ("rolled_back", 0, "It started, but the phone was taken back to another system"),
        };
        Some(Stand { state, pct, message: message.into() })
    }

    /// A card on Home for it, when the offer it came from is gone.
    fn card(&self) -> crate::StagedOffer {
        crate::StagedOffer {
            offer_id: self.offer_id.clone(),
            kind: "os".into(),
            raw_kind: "os_full".into(),
            target_name: String::new(),
            title: self.title.clone(),
            summary: String::new(),
            mac_name: self.mac_name.clone(),
            state: self.outcome.word().into(),
            pct: 0,
            base_version: None,
            local_seq: None,
            requires_restart: true,
            accepted: true,
            can_try: false,
            as_try: self.as_try,
            tell_failed: false,
            pull: None,
            listed: self.gen,
        }
    }

    /// The phone runs it, but only as a try (`Now::trying`).
    fn trying(&self, now: Option<&Now>) -> Option<bool> {
        now.filter(|n| n.slot == self.slot)?.trying
    }

    /// How the restart went; `before_restart`: the phone still has to restart since the install.
    pub fn look(&self, now: &Now, before_restart: bool) -> Outcome {
        if now.slot == self.slot {
            // on trial until it has run without trouble: it may still go back
            if now.trial { Outcome::Restart } else { Outcome::Installed }
        } else if before_restart {
            Outcome::Restart
        } else {
            Outcome::RolledBack
        }
    }

    /// The phone runs this system now, on trial or for good.
    pub fn runs(&self, now: &Now) -> bool {
        self.slot == now.slot
            && match self.outcome {
                Outcome::Restart => true,
                Outcome::Installed => self.base == now.base,
                Outcome::RolledBack => false,
            }
    }
}

impl Outcome {
    /// Its word in `offer_status` and in the file.
    pub fn word(self) -> &'static str {
        match self {
            Outcome::Restart => "restart",
            Outcome::Installed => "installed",
            Outcome::RolledBack => "rolled_back",
        }
    }
}

/// The files of an install, the Agent's own: /data/agent.*.
pub struct Files {
    /// The `Record`s, kept across the restart.
    pub record: String,
    /// Each piece on its way into the slot (runtime/open/update.rs `staging`).
    pub stage: String,
}

impl Files {
    pub fn phone() -> Files {
        Files { record: "/data/agent.os_install.json".into(), stage: "/data/agent.ota-staging".into() }
    }
    #[cfg(test)]
    pub fn test() -> Files {
        static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let file = |what| std::env::temp_dir().join(format!("agent-os-{}-{n}.{what}", std::process::id())).display().to_string();
        Files { record: file("json"), stage: file("stage") }
    }
}

/// A setting in RAM, so gone with a restart: the next start was made another one since this one.
const RESTART_KEY: &str = "agent.os_restart";
/// The outcome of a restart is looked at this often until it is known.
const LOOK_EVERY: Duration = Duration::from_secs(3);
/// A new system that has not reached the Mac this long after the phone was unlocked says so on Home.
const UNREACHED: Duration = Duration::from_secs(300);
const BUILD_WAITS: &str = "Restart the phone first. Another build waits to start";
const BUILD_ON_TRIAL: &str = "The new system is being checked. Try again in a minute";

/// The phone, for one step of a transfer; what it sends goes out once the step is over.
struct Here<'a> {
    sys: &'a mut dyn FnMut(&str) -> String,
    stage: &'a str,
    sent: Vec<Value>,
}

impl Phone for Here<'_> {
    fn sys(&mut self, line: &str) -> String {
        (self.sys)(line)
    }
    fn stage(&mut self, piece: &[u8]) -> std::io::Result<()> {
        std::fs::write(self.stage, piece)
    }
    fn send(&mut self, message: Value) {
        self.sent.push(message);
    }
}

impl crate::Agent {
    fn with_phone<R>(&mut self, f: impl FnOnce(&mut dyn Phone) -> R) -> R {
        let mut here = Here { sys: &mut *self.sys_hook, stage: &self.os_files.stage, sent: vec![] };
        let r = f(&mut here);
        for message in here.sent {
            self.send_json(message);
        }
        r
    }

    /// What the hello says of whole systems: the version a build has to have, the room for it,
    /// and that this phone's system asks its owner (Display does) before it takes one.
    pub(crate) fn owner_os_hello(&mut self, hello: &mut Value, slot_sectors: u32) {
        if slot_sectors < 2 {
            return;
        }
        hello["slot_sectors"] = json!(slot_sectors);
        // (answered by a refusal too: nothing needs to be staged)
        if let Some(version) = field::<u32>(&(self.sys_hook)("update check"), "system") {
            hello["system_version"] = json!(version);
        }
        // a runtime that knows `update ask` knows `can-back`, which asks nobody anything
        if (self.sys_hook)("update can-back").starts_with("ok") {
            hello["owner_os"] = json!(1);
            if self.can_try() {
                hello["owner_try"] = json!(1);
            }
        }
    }

    /// This phone can start a system once and go back by itself.
    pub(crate) fn can_try(&mut self) -> bool {
        field::<String>(&(self.sys_hook)("update info"), "try").is_some_and(|t| t != "no")
    }

    /// `offer_status` to the Mac; a failure's words go in both fields, for either reader.
    fn say_status(&mut self, offer_id: &str, stand: &Stand) {
        let mut m = json!({"t": "offer_status", "offer_id": offer_id, "state": stand.state, "pct": stand.pct, "message": stand.message});
        if matches!(stand.state, "failed" | "rolled_back") {
            m["error"] = json!(stand.message);
        }
        self.send_json(m);
    }

    /// An installed system waits for the restart: the next start is its, whatever comes now.
    pub(crate) fn os_restart_waits(&self) -> bool {
        self.os_records.iter().any(|r| r.outcome == Outcome::Restart)
    }

    /// Why nothing else is taken meanwhile: it waits, or runs already and is on trial.
    fn os_waits_why(&self) -> Option<&'static str> {
        let r = self.os_records.iter().find(|r| r.outcome == Outcome::Restart)?;
        let now = self.os_now.as_ref();
        Some(match r.trying(now) {
            // (also before it can be kept: waiting a minute would change nothing)
            Some(_) => TRYING,
            _ if now.is_some_and(|now| r.runs(now)) => BUILD_ON_TRIAL,
            _ => BUILD_WAITS,
        })
    }

    /// The Mac offers something else while a system is on its way or waits for its restart.
    pub(crate) fn refuse_offer(&mut self, offer_id: &str) {
        let why = self.os_waits_why().unwrap_or("The phone is installing a system. Try again after that");
        self.say_status(offer_id, &Stand { state: "failed", pct: 0, message: why.into() });
    }

    /// The phone was unpaired: nothing more of that Mac's comes, or is shown. Only the card of a
    /// system that is the next start already stays, as nothing else says so.
    pub(crate) fn forget_mac_offers(&mut self) {
        self.cancel_os_install(false);
        self.next_offer = None;
        if !self.os_restart_waits() {
            self.clear_staged_offer();
        }
    }

    /// Say again where the system on its way is, or the one that waits for the restart or is tried.
    pub(crate) fn say_os_install(&mut self) {
        let on_its_way = self.os_install.as_ref().map(|i| (i.offer_id.clone(), i.stand()));
        let waits = || self.os_records.iter().find(|r| r.outcome == Outcome::Restart).and_then(|r| Some((r.offer_id.clone(), r.stand(self.os_now.as_ref())?)));
        if let Some((offer_id, stand)) = on_its_way.or_else(waits) {
            self.say_status(&offer_id, &stand);
        }
    }

    /// How installed systems turned out, as far as the Mac does not know it yet.
    fn say_os_results(&mut self) {
        let now = self.os_now.as_ref();
        let untold = self.os_records.iter().filter(|r| !r.told && r.outcome != Outcome::Restart);
        for (offer_id, stand) in untold.filter_map(|r| Some((r.offer_id.clone(), r.stand(now)?))).collect::<Vec<_>>() {
            self.say_status(&offer_id, &stand);
        }
    }

    /// The card on Home follows; written down only when the state changes, not at every percent.
    /// True when it did.
    fn show_os(&mut self, offer_id: &str, stand: &Stand) -> bool {
        let Some(offer) = self.staged_offer.as_mut().filter(|o| o.offer_id == offer_id) else { return false };
        let turned = offer.state != stand.state || offer.summary != stand.message;
        offer.state = stand.state.into();
        offer.pct = stand.pct;
        offer.summary = stand.message.clone();
        if turned {
            offer.persist();
        }
        self.offer_pub = Some(offer.compact_setting());
        turned
    }

    /// `os_install`: the Mac has the system whole. Only one the owner asked for on this phone's
    /// card is taken; Display then asks for the passcode, whatever this process says.
    pub(crate) fn receive_os_install(&mut self, v: &Value) {
        let offer_id = v["offer_id"].as_str().unwrap_or("").to_string();
        if self.os_install.as_ref().is_some_and(|i| i.is_for(v)) {
            if let Some(i) = self.os_install.as_mut() {
                i.resume();
            }
            return self.say_os_install();
        }
        if self.os_records.iter().any(|r| r.outcome == Outcome::Restart && r.offer_id == offer_id) {
            return self.say_os_install();
        }
        // (sent again before the Mac heard that it went back: a retry comes as a new offer)
        if self.staged_offer.as_ref().is_some_and(|o| o.offer_id == offer_id && o.went_back()) {
            return self.say_os_results();
        }
        let refused = if let Some(why) = self.os_waits_why() {
            Some(why)
        } else if !self.staged_offer.as_ref().is_some_and(|o| o.offer_id == offer_id && o.raw_kind == "os_full") {
            Some("The phone no longer shows this build. Send it again")
        } else if !self.staged_offer.as_ref().is_some_and(|o| o.accepted) {
            Some("Tap the build on your phone first")
        } else {
            None
        };
        if let Some(why) = refused {
            return self.say_status(&offer_id, &Stand { state: "failed", pct: 0, message: why.into() });
        }
        // the Mac built it anew: the one on its way is not wanted
        self.cancel_os_install(false);
        let busy = match (self.sys_hook)("get ui.update").split('|').next() {
            Some("start" | "dl" | "ver") => Some("A system update is downloading. Try again after that"),
            Some("ready") => Some("Restart the phone first. A system update is ready"),
            _ => None,
        };
        if let Some(why) = busy {
            return self.os_failed(&offer_id, why.into());
        }
        let now = Instant::now();
        let as_try = self.staged_offer.as_ref().is_some_and(|o| o.as_try);
        match self.with_phone(|p| OsInstall::begin(v, as_try, now, p)) {
            Ok(mut i) => {
                println!("agent: os_install {offer_id}: {} bytes, asking the owner{}", i.sectors as usize * SECTOR, if as_try { " to try it" } else { "" });
                let offer = self.staged_offer.as_ref().unwrap();
                if i.title.is_empty() {
                    i.title = offer.title.clone();
                }
                if i.mac_name.is_empty() {
                    i.mac_name = offer.mac_name.clone();
                }
                self.os_install = Some(i);
                self.os_said = None;
                self.sync_wakelock();
                self.step_os_install(now);
            }
            Err(why) => self.os_failed(&offer_id, why),
        }
    }

    pub(crate) fn os_failed(&mut self, offer_id: &str, why: String) {
        println!("agent: os_install {offer_id} failed: {why}");
        let stand = Stand { state: "failed", pct: 0, message: why };
        self.show_os(offer_id, &stand);
        self.say_status(offer_id, &stand);
        violet::faceplate::feel::haptic("error");
    }

    /// Give up a transfer on its way; `tell`: the owner did, and the Mac is to know.
    pub(crate) fn cancel_os_install(&mut self, tell: bool) {
        let Some(i) = self.os_install.take() else { return };
        let offer_id = i.offer_id.clone();
        println!("agent: os_install {offer_id} called off");
        self.with_phone(|p| i.cancel(p));
        let _ = std::fs::remove_file(&self.os_files.stage);
        if tell {
            self.send_json(json!({"t": "os_cancel", "offer_id": offer_id}));
        }
        self.sync_wakelock();
    }

    pub(crate) fn receive_os_cancel(&mut self, v: &Value) {
        let offer_id = v["offer_id"].as_str().unwrap_or("");
        if self.os_restart_waits() {
            // too late: it is the next start already
            self.say_os_install();
        } else if self.staged_offer.as_ref().is_some_and(|o| o.offer_id == offer_id && o.raw_kind == "os_full") {
            self.cancel_os_install(false);
            self.clear_staged_offer();
        }
    }

    fn step_os_install(&mut self, now: Instant) {
        let Some(mut i) = self.os_install.take() else { return };
        let link = match (&self.session, &self.direct_up) {
            (None, _) => Link::Away,
            (_, Some(_)) => Link::Direct,
            _ => Link::Relay,
        };
        let asking = i.stand().state == "approving";
        self.with_phone(|p| i.step(now, link, p));
        let stand = i.stand();
        if i.applied() {
            println!("agent: os_install {}: the next start is slot {}", i.offer_id, if i.from == 'a' { 'b' } else { 'a' });
            (self.sys_hook)(&format!("set {RESTART_KEY} 1"));
            // (the record of the system that runs stays: this one may not start)
            let mut new = Record::of(&i);
            new.gen = self.staged_offer.as_ref().filter(|o| o.offer_id == new.offer_id).and_then(|o| o.listed);
            self.os_records.retain(|r| r.slot != new.slot);
            self.os_records.push(new);
            self.save_os_records();
            violet::faceplate::feel::haptic("success");
        }
        if i.applied() || i.failed() {
            let _ = std::fs::remove_file(&self.os_files.stage);
            self.sync_wakelock();
        }
        if i.failed() {
            // not approved: it is asked about again only after another tap on the card
            if let Some(offer) = self.staged_offer.as_mut().filter(|o| asking && o.offer_id == i.offer_id) {
                offer.accepted = false;
            }
            return self.os_failed(&i.offer_id, stand.message);
        }
        if self.os_said.as_ref() != Some(&stand) {
            self.show_os(&i.offer_id, &stand);
            self.say_status(&i.offer_id, &stand);
            self.os_said = Some(stand);
        }
        if !i.applied() {
            self.os_install = Some(i);
        }
    }

    fn save_os_records(&self) {
        let kept = if self.os_records.is_empty() {
            std::fs::remove_file(&self.os_files.record)
        } else {
            std::fs::write(&self.os_files.record, Record::write(&self.os_records))
        };
        if let Err(e) = kept {
            println!("agent: {}: {e}", self.os_files.record);
        }
    }

    /// At start: what became of the last system installed, and of a transfer this process was in.
    pub(crate) fn os_start(&mut self) {
        self.os_records = std::fs::read_to_string(&self.os_files.record).map_or(vec![], |t| Record::read(&t));
        let lost = self.staged_offer.as_ref().filter(|o| matches!(o.state.as_str(), "approving" | "verifying" | "restart_ready" | "trying") || o.raw_kind == "os_full" && o.state == "installing").map(|o| o.offer_id.clone());
        if let Some(offer_id) = lost.filter(|id| !self.os_records.iter().any(|r| r.outcome == Outcome::Restart && r.offer_id == *id)) {
            // (the Mac may still send it again: the owner asked for it)
            self.show_os(&offer_id, &Stand { state: "failed", pct: 0, message: "Stopped before it was installed".into() });
        }
        self.look_os();
    }

    /// Ask the runtime which system runs and how a restart went, and say it on Home, in Settings
    /// and to the Mac.
    fn look_os(&mut self) {
        if self.os_records.is_empty() {
            return;
        }
        let info = (self.sys_hook)("update info");
        let (_, base) = self.overlay_status();
        let Some(now) = Now::of(&info, &base) else { return self.look_without_slots(info.trim()) };
        let label = self.os_label();
        // (also of a system the owner left before it reached the Mac)
        let mut news = !now.trial && self.os_now.as_ref().is_none_or(|n| n.trial);
        self.os_now = Some(now.clone());
        let before_restart = (self.sys_hook)(&format!("get {RESTART_KEY}")).trim() == "1";
        if let Some(i) = self.os_records.iter().position(|r| r.outcome == Outcome::Restart) {
            let outcome = self.os_records[i].look(&now, before_restart);
            let mut changed = false;
            let r = &mut self.os_records[i];
            if now.slot == r.slot && now.trying == Some(true) && !r.tried {
                println!("agent: os_install {}: tried, and it runs well", r.offer_id);
                r.tried = true;
                changed = true;
            }
            if outcome != Outcome::Restart {
                println!("agent: os_install {}: {} ({})", r.offer_id, outcome.word(), info.trim());
                r.outcome = outcome;
            }
            let r = r.clone();
            match outcome {
                // it runs until the next restart, unless the owner keeps it
                Outcome::Restart if r.trying(Some(&now)).is_some() => {
                    if !self.staged_offer.as_ref().is_some_and(|o| o.offer_id == r.offer_id) {
                        self.take_card(r.card());
                    }
                    if r.stand(Some(&now)).is_some_and(|stand| self.show_os(&r.offer_id, &stand)) {
                        self.say_os_install();
                    }
                }
                // it runs, and is kept once it has run without trouble for a moment
                Outcome::Restart if r.runs(&now) => {
                    self.show_os(&r.offer_id, &Stand { state: "verifying", pct: 99, message: "Making sure it runs well".into() });
                }
                Outcome::Restart => {}
                Outcome::Installed => {
                    self.os_records[i].base = now.base.clone();
                    // (kept by the owner's own yes: Home does not ask again if it misses the Mac)
                    self.os_records[i].kept |= r.as_try;
                    if self.staged_offer.as_ref().is_some_and(|o| o.offer_id == r.offer_id) {
                        self.clear_staged_offer();
                    }
                }
                Outcome::RolledBack => {
                    if !self.staged_offer.as_ref().is_some_and(|o| o.offer_id == r.offer_id) {
                        self.take_card(r.card());
                    }
                    if let Some(stand) = r.stand(None) {
                        self.show_os(&r.offer_id, &stand);
                    }
                }
            }
            if outcome != Outcome::Restart {
                (news, changed) = (true, true);
            }
            if changed {
                self.save_os_records();
            }
        }
        // another system has taken the slot of one since
        let had = self.os_records.len();
        self.os_records.retain(|r| !(r.told && r.outcome == Outcome::Installed && r.slot == now.slot && r.base != now.base));
        if self.os_records.len() != had {
            println!("agent: the Mac's system in slot {} is gone", now.slot);
            self.save_os_records();
        }
        if self.os_label() != label {
            self.tell_custom_os();
        }
        if news {
            self.say_os_results();
        }
    }

    /// Since the restart Storage has had no second slot for this system (it looks once at each
    /// start), so how it went cannot be told: the card says so and can be put away. The record
    /// stays until then, as the next start may tell.
    fn look_without_slots(&mut self, info: &str) {
        // (an empty answer or an error: Storage does not serve yet, and the first look may be too early)
        if info != "slot=0" || self.os_now.is_some() || self.os_looked.is_none() || (self.sys_hook)(&format!("get {RESTART_KEY}")).trim() == "1" {
            return;
        }
        let Some(r) = self.os_records.iter().find(|r| r.outcome == Outcome::Restart).cloned() else { return };
        let shown = self.staged_offer.as_ref().filter(|o| o.offer_id == r.offer_id);
        if shown.is_some_and(|o| o.state == "failed") {
            return;
        }
        if shown.is_none() {
            self.take_card(r.card());
        }
        println!("agent: os_install {}: no slots to tell which system runs", r.offer_id);
        self.show_os(&r.offer_id, &Stand { state: "failed", pct: 0, message: "It is unclear which system runs".into() });
    }

    /// Put `card` on Home; the offer that was there comes back after it.
    fn take_card(&mut self, card: crate::StagedOffer) {
        if let Some(held) = self.staged_offer.take() {
            self.next_offer.get_or_insert(held);
        }
        // (Home takes a setting without its file for an offer that ended, mac_offer.rs `joined`)
        card.persist_tmp();
        self.offer_pub = Some(card.compact_setting());
        self.staged_offer = Some(card);
    }

    /// A session with the Mac is up: ask anew for what was on its way, and tell it what it does
    /// not know yet.
    pub(crate) fn os_session(&mut self) {
        if let Some(i) = self.os_install.as_mut() {
            i.resume();
        }
        self.say_os_install();
        self.say_os_results();
        // (an app or overlay that stopped while it was away: main.rs `stop_install`)
        self.tell_install_failed();
        // (or that the owner asked for while it was away, or just before the link went)
        if !self.accept_waiting() {
            self.say_accepted_again();
        }
        // (a tap while the Mac was away never reached it; `again`: one that did counts once)
        let tapped = self.staged_offer.as_ref().filter(|o| o.raw_kind == "os_full" && o.accepted && o.state == "building" && self.os_install.is_none());
        if let Some(o) = tapped {
            let accept = json!({"t": "accept_offer", "offer_id": o.offer_id, "kind": o.raw_kind, "target_name": o.target_name, "again": true});
            let accept = o.saying_try(accept);
            self.send_json(accept);
        }
    }

    /// `os_ack`: the Mac knows how it turned out.
    pub(crate) fn receive_os_ack(&mut self, v: &Value) {
        let shown = self.staged_offer.as_ref().is_some_and(|o| o.went_back());
        let Some(i) = self.os_records.iter().position(|r| !r.told && r.outcome != Outcome::Restart && v["offer_id"] == r.offer_id.as_str()) else { return };
        self.os_records[i].told = true;
        if self.os_records[i].outcome == Outcome::RolledBack && !shown {
            self.os_records.remove(i);
        }
        self.save_os_records();
    }

    /// Whose whole system runs, for Settings: `MAC|TITLE|SLOT`, then `|mac` when the one in the other
    /// slot came from the Mac too. Not before it is known to run well.
    pub(crate) fn os_label(&self) -> Option<String> {
        let now = self.os_now.as_ref()?;
        let r = self.os_records.iter().find(|r| r.outcome == Outcome::Installed && r.runs(now))?;
        let before = self.os_records.iter().any(|o| o.outcome == Outcome::Installed && o.slot != r.slot);
        crate::custom_os_value(&r.json().to_string(), &format!("|{}{}", r.slot, if before { "|mac" } else { "" }))
    }

    /// The owner put the card away that says how an installed system is doing: true when that is
    /// the card on Home (the Mac has nothing to hear of it, unless it still waits to).
    pub(crate) fn dismiss_os_card(&mut self) -> bool {
        // (`look_without_slots`)
        let untold = |r: &Record| r.outcome == Outcome::Restart && self.staged_offer.as_ref().is_some_and(|o| o.state == "failed" && o.offer_id == r.offer_id);
        if let Some(i) = self.os_records.iter().position(untold) {
            let r = self.os_records.remove(i);
            self.save_os_records();
            let gen = self.staged_offer.as_ref().and_then(|o| o.listed).or(r.gen);
            self.clear_staged_offer();
            let mut said = json!({"t": "dismiss_offer", "offer_id": r.offer_id, "kind": "os_full"});
            // (one from the Mac's list: not put back by it while the Mac has not heard, pull.rs)
            if let Some(gen) = gen {
                self.remember_done(&r.offer_id, "dismissed", "", gen);
                said["gen"] = gen.into();
            }
            self.send_json(said);
            return true;
        }
        let Some(offer) = self.staged_offer.clone().filter(|o| o.went_back() || o.state == "unreachable") else { return false };
        let of = if offer.state == "unreachable" { Outcome::Installed } else { Outcome::RolledBack };
        if let Some(i) = self.os_records.iter().position(|r| r.outcome == of && r.offer_id == offer.offer_id) {
            if of == Outcome::Installed {
                self.os_records[i].kept = true;
            } else if self.os_records[i].told {
                self.os_records.remove(i);
            }
            self.save_os_records();
        }
        self.clear_staged_offer();
        if let Some(gen) = offer.listed {
            self.remember_done(&offer.offer_id, "dismissed", "", gen);
            self.send_json(json!({"t": "dismiss_offer", "offer_id": offer.offer_id, "kind": "os_full", "gen": gen}));
        }
        true
    }

    /// On every pass of the loop.
    pub(crate) fn poll_os(&mut self, now: Instant) {
        self.step_os_install(now);
        let open = self.os_restart_waits() || self.os_now.as_ref().is_none_or(|n| n.trial);
        if open && !self.os_records.is_empty() && self.os_looked.is_none_or(|at| now - at >= LOOK_EVERY) {
            self.os_looked = Some(now);
            self.look_os();
        }
        let Some(runs) = &self.os_now else { return };
        let Some(i) = self.os_records.iter().position(|r| r.runs(runs) && !r.linked) else { return };
        let card = self.staged_offer.as_ref().is_some_and(|o| o.state == "unreachable");
        if self.session.is_some() {
            if card {
                self.clear_staged_offer();
            }
            self.os_records[i].linked = true;
            self.save_os_records();
            return;
        }
        let r = &self.os_records[i];
        if r.outcome == Outcome::Installed && !r.kept && !card && self.saved.peer.is_some() && now.saturating_duration_since(self.started) >= UNREACHED {
            println!("agent: this system has not reached the Mac");
            let mut offer = r.card();
            offer.state = "unreachable".into();
            offer.persist_tmp();
            self.take_card(offer);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The phone's part, by the runtime's words: a slot, Storage's manifest, Display's answer.
    struct Model {
        log: Vec<String>,
        sent: Vec<Value>,
        info: String,
        /// The digest of the image in slot a and in slot b.
        images: [char; 2],
        check: String,
        ask: String,
        answer: String,
        apply: String,
        slot: Vec<u8>,
        manifest: Vec<u8>,
        fail_write_at: Option<u32>,
        staged: Vec<u8>,
    }

    impl Model {
        fn new() -> Model {
            Model {
                log: vec![],
                sent: vec![],
                info: "slot=8192 running=a trial=0".into(),
                images: ['0', '1'],
                check: "error refused=10 system=4".into(),
                ask: "ok pending".into(),
                answer: "pending".into(),
                apply: "ok version=4 system=4".into(),
                slot: vec![0; 8192 * SECTOR],
                manifest: vec![],
                fail_write_at: None,
                staged: vec![],
            }
        }
        /// `overlay status` base of the system that runs.
        fn base(&self) -> String {
            self.images[usize::from(self.info.contains("running=b"))].to_string().repeat(64)
        }
        fn count(&self, verb: &str) -> usize {
            self.log.iter().filter(|l| l.starts_with(verb)).count()
        }
        /// What was asked of the Mac since the last time.
        fn needs(&mut self) -> Vec<(u64, usize)> {
            std::mem::take(&mut self.sent).iter().filter(|m| m["t"] == "os_need").map(|m| (m["offset"].as_u64().unwrap(), m["len"].as_u64().unwrap() as usize)).collect()
        }
    }

    impl Phone for Model {
        fn sys(&mut self, line: &str) -> String {
            self.log.push(line.into());
            let w: Vec<&str> = line.split_whitespace().collect();
            match (w[0], w[1]) {
                ("update", "info") => self.info.clone(),
                ("update", "manifest") => {
                    self.manifest = std::mem::take(&mut self.staged);
                    "ok 1".into()
                }
                ("update", "check") => self.check.clone(),
                ("update", "ask") => self.ask.clone(),
                ("update", "answer") => self.answer.clone(),
                ("update", "write") => {
                    let at: u32 = w[2].parse().unwrap();
                    if self.fail_write_at == Some(at) {
                        return "error write failed".into();
                    }
                    let data = std::mem::take(&mut self.staged);
                    let at = at as usize * SECTOR;
                    self.slot[at..at + data.len()].copy_from_slice(&data);
                    format!("ok {}", data.len() / SECTOR)
                }
                ("update", "hash") => format!("ok {}", w[2].parse::<u32>().unwrap() + w[3].parse::<u32>().unwrap()),
                ("update", "apply") => self.apply.clone(),
                _ => "ok".into(),
            }
        }
        fn stage(&mut self, piece: &[u8]) -> std::io::Result<()> {
            self.staged = piece.to_vec();
            Ok(())
        }
        fn send(&mut self, message: Value) {
            self.sent.push(message);
        }
    }

    fn image(sectors: usize) -> Vec<u8> {
        (0..sectors * SECTOR).map(|i| (i / 7) as u8).collect()
    }

    fn message(offer_id: &str, image: &[u8]) -> Value {
        let mut m = vec![0u8; MANIFEST];
        m[..4].copy_from_slice(b"VOT1");
        m[4] = OWNER_KEY as u8;
        m[8] = 4;
        m[12..16].copy_from_slice(b"FOGO");
        m[16] = 3;
        m[20..24].copy_from_slice(&(image.len() as u32).to_le_bytes());
        m[128..132].copy_from_slice(b"OWN1");
        json!({"t": "os_install", "offer_id": offer_id, "title": "My system", "mac_name": "Studio Mac", "size": image.len(), "manifest": crate::secure::hex(&m)})
    }

    fn record(at: u64, bytes: &[u8]) -> Vec<u8> {
        [&(at as u32).to_le_bytes()[..], bytes].concat()
    }

    /// The Mac's side of a range, in records of `size` bytes.
    fn answer(i: &mut OsInstall, image: &[u8], (at, len): (u64, usize), size: usize, now: Instant) {
        for part in (at as usize..at as usize + len).step_by(size) {
            let end = (part + size).min(at as usize + len);
            i.data(&record(part as u64, &image[part..end]), now);
        }
    }

    fn approved(image: &[u8], now: Instant) -> (Model, OsInstall) {
        let mut p = Model::new();
        let mut i = OsInstall::begin(&message("o1", image), false, now, &mut p).unwrap();
        i.step(now, Link::Direct, &mut p);
        assert_eq!(i.stand().state, "approving");
        assert!(p.needs().is_empty() && p.count("update write") == 0, "nothing before the owner's answer");
        p.answer = "allowed".into();
        i.step(now + ANSWER_EVERY, Link::Direct, &mut p);
        assert_eq!(i.stand(), Stand { state: "installing", pct: 0, message: String::new() });
        (p, i)
    }

    #[test]
    fn an_approved_system_is_pulled_written_read_back_and_made_the_next_start() {
        let now = Instant::now();
        let image = image(1000);
        let (mut p, mut i) = approved(&image, now);
        assert_eq!((p.manifest.len(), &p.manifest[..4], p.manifest[MANIFEST..].iter().all(|&b| b == 0)), (512, &b"VOT1"[..], true));
        let mut pct = 0;
        let mut most = 0;
        for _ in 0..100 {
            i.step(now, Link::Direct, &mut p);
            let needs = p.needs();
            most = most.max(i.wants.iter().map(|w| w.len).sum::<usize>());
            for n in needs {
                answer(&mut i, &image, n, 14_336, now);
            }
            assert!(i.stand().pct >= pct);
            assert!(i.stand().state != "verifying" || i.stand().message.is_empty(), "Home keeps its \u{d7}");
            pct = i.stand().pct;
        }
        assert!(i.applied());
        assert_eq!(most, 256 << 10, "on its way at once");
        assert_eq!(&p.slot[..image.len()], &image[..]);
        let steps: Vec<&String> = p.log.iter().filter(|l| l.starts_with("update ")).collect();
        assert_eq!(steps[..3], ["update info", "update manifest", "update check"]);
        assert_eq!(steps[steps.len() - 2..], ["update hash 0 1000", "update apply"]);
        assert_eq!(p.count("update write"), 8);
        assert_eq!(p.count("update ask"), 1);
        assert_eq!(i.stand().state, "restart_ready");
        assert_eq!(Record::of(&i).slot, 'b');
        // A card from the Mac's list keeps its gen in the record, and a card made from it again has it
        // (put away, it goes into the done list: pull.rs).
        let mut r = Record::of(&i);
        assert_eq!(Record::read(&Record::write(&[r.clone()]))[0].gen, None);
        r.gen = Some(4);
        let back = Record::read(&Record::write(&[r]));
        assert_eq!((back[0].gen, back[0].card().listed), (Some(4), Some(4)));
    }

    #[test]
    fn the_relay_carries_one_piece_at_a_time() {
        let now = Instant::now();
        let (mut p, mut i) = approved(&image(1000), now);
        i.step(now, Link::Relay, &mut p);
        i.step(now, Link::Relay, &mut p);
        assert_eq!(p.needs(), [(0, 64 << 10)]);
    }

    #[test]
    fn what_was_not_asked_for_is_left_out() {
        let now = Instant::now();
        let image = image(600);
        let (mut p, mut i) = approved(&image, now);
        i.data(&record(0, &[9; 100]), now);
        i.step(now, Link::Direct, &mut p);
        assert_eq!(p.needs().len(), 4, "256 KiB of 300");
        let filled = |i: &OsInstall| i.wants.iter().map(|w| w.data.len()).collect::<Vec<_>>();
        i.data(&[1, 2], now);
        i.data(&record(100, &image[100..200]), now); // not next in its piece
        i.data(&record(4 * PIECE as u64, &image[..100]), now); // past what was asked for
        i.data(&record(u64::from(u32::MAX), &[1; 100]), now);
        assert_eq!(filled(&i), [0; 4]);
        i.data(&record(0, &image[..1000]), now);
        i.data(&record(0, &image[..1000]), now); // twice
        i.data(&record(500, &image[500..1500]), now); // half of it new
        assert_eq!(filled(&i), [1500, 0, 0, 0]);
        // over the end of one piece into the next
        i.data(&record(1500, &image[1500..PIECE + 10]), now);
        assert_eq!(filled(&i), [PIECE, 10, 0, 0]);
        i.step(now, Link::Direct, &mut p);
        assert_eq!(p.slot[..PIECE], image[..PIECE]);
    }

    #[test]
    fn a_silent_mac_is_asked_three_times_more() {
        let now = Instant::now();
        let image = image(600);
        let (mut p, mut i) = approved(&image, now);
        i.step(now, Link::Relay, &mut p);
        assert_eq!(p.needs(), [(0, PIECE)]);
        i.data(&record(0, &image[..1000]), now);
        i.step(now + STALL - ANSWER_EVERY, Link::Relay, &mut p);
        assert!(p.needs().is_empty());
        for n in 1..=3 {
            i.step(now + STALL * n, Link::Relay, &mut p);
            assert_eq!(p.needs(), [(1000, PIECE - 1000)], "only what is missing");
        }
        i.step(now + STALL * 4, Link::Relay, &mut p);
        assert_eq!(i.stand(), Stand { state: "failed", pct: 0, message: "Your Mac stopped sending the build".into() });
    }

    #[test]
    fn a_lost_link_is_waited_for_and_the_same_system_goes_on_unasked() {
        let now = Instant::now();
        let image = image(600);
        let (mut p, mut i) = approved(&image, now);
        i.step(now, Link::Direct, &mut p);
        for n in p.needs().into_iter().take(1) {
            answer(&mut i, &image, n, 5000, now);
        }
        i.step(now, Link::Away, &mut p);
        assert_eq!(i.stand(), Stand { state: "installing", pct: 17, message: "Waiting for your Mac".into() });
        i.step(now + AWAY - STALL, Link::Away, &mut p);
        assert!(!i.failed() && p.needs().is_empty());
        assert!(i.is_for(&message("o1", &image)) && !i.is_for(&message("o2", &image)) && !i.is_for(&message("o1", &image[512..])));
        i.resume();
        i.step(now + AWAY, Link::Direct, &mut p);
        assert_eq!(p.needs()[0], (PIECE as u64, PIECE), "from the last piece written");
        assert_eq!(p.count("update ask"), 1);
        // gone for good
        i.step(now + AWAY, Link::Away, &mut p);
        i.step(now + AWAY * 2, Link::Away, &mut p);
        assert!(i.failed());
    }

    #[test]
    fn the_question_waits_for_a_locked_phone_and_every_other_answer_stops_it() {
        let now = Instant::now();
        let image = image(8);
        // locked: asked again every second until Display takes it
        let mut p = Model::new();
        p.ask = "error locked".into();
        let mut i = OsInstall::begin(&message("o1", &image), false, now, &mut p).unwrap();
        for s in 0..5 {
            i.step(now + Duration::from_secs(s), Link::Direct, &mut p);
        }
        assert_eq!((p.count("update ask"), p.count("notify")), (5, 1));
        assert_eq!(i.stand().message, "Unlock your phone to allow it");
        p.ask = "ok pending".into();
        let up = now + Duration::from_secs(5);
        i.step(up, Link::Direct, &mut p);
        assert_eq!(i.stand().message, "Waiting for you to allow it");
        // nobody answers: the question is taken back
        i.step(up + ANSWER_WAIT, Link::Direct, &mut p);
        assert!(i.failed() && p.manifest.iter().all(|&b| b == 0));
        for (ask, answer, code) in [("ok pending", "denied", 10), ("ok pending", "none", 10), ("error usage: update info", "", 3), ("error refused=4", "", 4)] {
            let mut p = Model::new();
            (p.ask, p.answer) = (ask.into(), answer.into());
            let mut i = OsInstall::begin(&message("o1", &image), false, now, &mut p).unwrap();
            i.step(now, Link::Direct, &mut p);
            i.step(now + ANSWER_EVERY, Link::Direct, &mut p);
            assert_eq!(i.stand().message, refusal(Some(code)), "{ask} {answer}");
            assert_eq!(p.count("update write"), 0);
        }
        // locked for ten minutes
        let mut p = Model::new();
        p.ask = "error locked".into();
        let mut i = OsInstall::begin(&message("o1", &image), false, now, &mut p).unwrap();
        i.step(now + ASK_WAIT, Link::Direct, &mut p);
        assert!(i.failed());
    }

    #[test]
    fn a_system_that_cannot_be_installed_is_refused_before_the_owner_is_asked() {
        let now = Instant::now();
        let image = image(8);
        let begin = |p: &mut Model, v: &Value| OsInstall::begin(v, false, now, p).err().unwrap();
        let good = message("o1", &image);
        let mut p = Model::new();
        let mut wrong = good.clone();
        wrong["size"] = json!(4095);
        assert_eq!(begin(&mut p, &wrong), refusal(Some(1)));
        wrong = good.clone();
        wrong["manifest"] = json!(good["manifest"].as_str().unwrap()[2..]);
        assert_eq!(begin(&mut p, &wrong), refusal(Some(1)));
        wrong["manifest"] = json!(good["manifest"].as_str().unwrap().replacen("03", "01", 1));
        assert_eq!(begin(&mut p, &wrong), refusal(Some(1)), "only a system of the owner's comes this way");
        assert!(p.log.is_empty());
        for (info, why) in [("slot=0", "This phone has only one system slot"), ("slot=8 running=a trial=0", refusal(Some(6))), ("slot=9 running=a trial=1", "Try again in a minute. This system has only just started. If it goes on, restart the phone"), ("slot=9 running=a trial=1 try=on", TRYING)] {
            p.info = info.into();
            assert_eq!(begin(&mut p, &good), why);
        }
        assert_eq!(p.count("update manifest"), 0);
        p.info = "slot=9 running=a trial=0".into();
        for code in [2, 4, 5] {
            p.check = format!("error refused={code} system=4");
            assert_eq!(begin(&mut p, &good), refusal(Some(code)));
        }
        assert_eq!(p.count("update ask"), 0);
    }

    #[test]
    fn storage_and_the_supervisor_have_the_last_word() {
        let now = Instant::now();
        let image = image(300);
        for (fail_write_at, apply, why) in [(Some(128), "ok", 8), (None, "error refused=7 system=4", 7), (None, "error refused=10 system=4", 10)] {
            let (mut p, mut i) = approved(&image, now);
            (p.fail_write_at, p.apply) = (fail_write_at, apply.into());
            for _ in 0..20 {
                i.step(now, Link::Direct, &mut p);
                for n in p.needs() {
                    answer(&mut i, &image, n, 14_336, now);
                }
            }
            assert_eq!(i.stand().message, refusal(Some(why)));
        }
    }

    #[test]
    fn calling_it_off_takes_the_question_back_and_touches_nothing_else() {
        let now = Instant::now();
        let mut p = Model::new();
        let mut i = OsInstall::begin(&message("o1", &image(8)), false, now, &mut p).unwrap();
        i.step(now, Link::Direct, &mut p);
        i.cancel(&mut p);
        assert!(p.manifest.iter().all(|&b| b == 0));
        let (mut p, i) = approved(&image(8), now);
        i.cancel(&mut p);
        assert_eq!(&p.manifest[..4], b"VOT1");
    }

    #[test]
    fn the_record_says_how_the_restart_went() {
        let now = Instant::now();
        let (_, i) = approved(&image(8), now);
        let (old, new) = ("0".repeat(64), "1".repeat(64));
        let runs = |info: &str, base: &String| Now::of(info, base).unwrap();
        let mut r = Record::of(&i);
        assert_eq!(Record::read(&Record::write(&[r.clone(), r.clone()])), [r.clone(), r.clone()]);
        assert!(Record::read("{}").is_empty() && Record::read("[{}]").is_empty());
        use Outcome::*;
        for (info, base, before, want) in [
            ("slot=9 running=a trial=1", &old, true, Restart),
            ("slot=9 running=b trial=1", &new, false, Restart),
            ("slot=9 running=b trial=0", &new, false, Installed),
            ("slot=9 running=a trial=0", &old, false, RolledBack),
        ] {
            assert_eq!(r.look(&runs(info, base), before), want, "{info} {before}");
        }
        for (info, base) in [("slot=0", &new), ("", &new), ("slot=9 running=b", &new), ("slot=9 running=b trial=0", &String::new())] {
            assert_eq!(Now::of(info, base), None, "a failed read says nothing");
        }
        assert!(r.runs(&runs("slot=9 running=b trial=1", &new)) && !r.runs(&runs("slot=9 running=a trial=0", &old)));
        (r.outcome, r.base) = (Installed, new.clone());
        assert_eq!(Record::read(&Record::write(&[r.clone()])), [r.clone()]);
        assert!(r.runs(&runs("slot=9 running=b trial=0", &new)));
        assert!(!r.runs(&runs("slot=9 running=a trial=0", &old)), "went back");
        assert!(!r.runs(&runs("slot=9 running=b trial=0", &old)), "another system in the same slot");
    }

    /// An Agent with a session over the relay and the model as its phone.
    struct Bench {
        a: crate::Agent,
        phone: std::sync::Arc<std::sync::Mutex<Model>>,
        rx: std::sync::mpsc::Receiver<Vec<u8>>,
        mac: crate::secure::Session,
    }

    impl Bench {
        fn new() -> Bench {
            let (a, rx, mac, ..) = crate::tests::connected_agent();
            let mut b = Bench { a, phone: std::sync::Arc::new(std::sync::Mutex::new(Model::new())), rx, mac };
            b.plug();
            b
        }
        /// The Agent's commands go to the model (its pieces through the Agent's own file).
        fn plug(&mut self) {
            let (phone, stage) = (self.phone.clone(), self.a.os_files.stage.clone());
            let mut settings = std::collections::HashMap::<String, String>::new();
            self.a.sys_hook = Box::new(move |line| {
                let w: Vec<&str> = line.split_whitespace().collect();
                match w[..] {
                    ["set", k, v] => {
                        settings.insert(k.into(), v.into());
                        "ok".into()
                    }
                    ["get", k] => settings.get(k).cloned().unwrap_or("empty".into()),
                    ["overlay", "status"] => format!("enrolled=0 mac=none arch=aarch64 base={} active=none", phone.lock().unwrap().base()),
                    ["update", "can-back"] => "ok no".into(),
                    _ => {
                        let mut p = phone.lock().unwrap();
                        if matches!(w[..], ["update", "manifest" | "write", ..]) {
                            p.staged = std::fs::read(&stage).unwrap();
                        }
                        p.sys(line)
                    }
                }
            });
        }
        fn said(&mut self) -> Vec<Value> {
            crate::tests::drain_json(&self.rx, &mut self.mac)
        }
        fn states(&mut self) -> Vec<String> {
            self.said().iter().filter(|m| m["t"] == "offer_status").map(|m| m["state"].as_str().unwrap().into()).collect()
        }
        /// Why `id` was said to have failed, in both fields.
        fn refused(&mut self, id: &str) -> Option<String> {
            self.said().iter().find(|m| m["t"] == "offer_status" && m["state"] == "failed" && m["offer_id"] == id).map(|m| {
                assert_eq!(m["error"], m["message"]);
                m["message"].as_str().unwrap().to_string()
            })
        }
        fn card(&self) -> String {
            self.a.staged_offer.as_ref().map_or(String::new(), |o| o.state.clone())
        }
        /// Offered, and tapped on Home.
        fn offer(&mut self, id: &str) {
            self.a.on_json(json!({"t": "staged_offer", "offer_id": id, "kind": "os_full", "title": "My system", "mac_name": "Studio Mac"}));
            self.a.handle_agent_cmd("offer_accept");
            assert_eq!(self.card(), "building");
            self.said();
        }
        /// The loop's passes with a Mac that sends what is asked for.
        fn run(&mut self, image: &[u8], passes: u32) -> Vec<String> {
            let mut states = Vec::<String>::new();
            for _ in 0..passes {
                self.a.poll_os(Instant::now() + ANSWER_EVERY);
                for m in self.said() {
                    if m["t"] == "os_need" {
                        let (at, len) = (m["offset"].as_u64().unwrap(), m["len"].as_u64().unwrap() as usize);
                        for part in (0..len).step_by(14_336) {
                            let at = at as usize + part;
                            let bytes = &image[at..(at + 14_336).min(at - part + len)];
                            self.a.on_record(&[&[0x34][..], &record(at as u64, bytes)].concat());
                        }
                    } else if m["t"] == "offer_status" && states.last().is_none_or(|s| m["state"] != s.as_str()) {
                        states.push(m["state"].as_str().unwrap().into());
                    }
                }
            }
            states
        }
        /// `update info` says this of the running slot from now on, and the Agent has looked.
        fn info(&mut self, info: &str) {
            self.phone.lock().unwrap().info = format!("slot=8192 {info}");
            self.a.os_looked = None;
            self.a.poll_os(Instant::now());
        }
        /// The phone starts again, from `slot`: this process and RAM are gone, its files are not.
        fn restart(&mut self, slot: char, trial: u8, linked: bool) {
            self.start(&format!("running={slot} trial={trial}"), linked);
        }
        fn start(&mut self, info: &str, linked: bool) {
            let (record, stage) = (self.a.os_files.record.clone(), self.a.os_files.stage.clone());
            let card = self.a.staged_offer.as_ref().and_then(|o| crate::StagedOffer::from_json(&o.to_json(), "Your Mac"));
            let (a, rx, mac, ..) = crate::tests::connected_agent();
            (self.a, self.rx, self.mac) = (a, rx, mac);
            self.a.os_files = Files { record, stage };
            self.a.staged_offer = card;
            self.phone.lock().unwrap().info = format!("slot=8192 {info}");
            self.plug();
            if !linked {
                self.a.session = None;
            }
            self.a.os_start();
        }
    }

    impl Drop for Bench {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.a.os_files.record);
            let _ = std::fs::remove_file(&self.a.os_files.stage);
        }
    }

    fn install(b: &mut Bench, id: &str) {
        let image = image(300);
        b.offer(id);
        b.phone.lock().unwrap().answer = "allowed".into();
        b.a.on_json(message(id, &image));
        assert!(b.a.wakelock_held);
        assert_eq!(b.run(&image, 20), ["approving", "installing", "verifying", "restart_ready"]);
        assert_eq!(b.phone.lock().unwrap().slot[..image.len()], image[..]);
        assert!(b.a.os_install.is_none() && !b.a.wakelock_held && !std::path::Path::new(&b.a.os_files.stage).exists());
        assert_eq!(b.a.offer_pub.as_deref(), Some("os|restart_ready|100|My~system"));
    }

    fn installed() -> Bench {
        let mut b = Bench::new();
        install(&mut b, "o1");
        b
    }

    /// `o1` was offered to be tried, the owner chose that, and it is the next start.
    fn to_try() -> Bench {
        let mut b = Bench::new();
        b.phone.lock().unwrap().info = "slot=8192 running=a trial=0 try=can".into();
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "o1", "kind": "os_full", "title": "My system", "mac_name": "Studio Mac", "can_try": 1}));
        assert!(b.a.staged_offer.as_ref().unwrap().can_try);
        b.said();
        b.a.handle_agent_cmd("offer_try");
        let said = b.said();
        assert!(said.iter().any(|m| m["t"] == "accept_offer" && m["try"] == 1), "the Mac hears which");
        // an app that writes the other word does not make it an install
        b.a.handle_agent_cmd("offer_accept");
        assert!(b.said().is_empty() && b.a.staged_offer.as_ref().unwrap().as_try);
        b.phone.lock().unwrap().answer = "allowed".into();
        b.a.on_json(message("o1", &image(300)));
        assert_eq!(b.run(&image(300), 20), ["approving", "installing", "verifying", "restart_ready"]);
        assert_eq!(b.phone.lock().unwrap().log.iter().filter(|l| l.starts_with("update ask")).collect::<Vec<_>>(), ["update ask try"]);
        assert_eq!(b.a.staged_offer.as_ref().unwrap().summary, "Restart the phone to try it");
        b
    }

    /// The Mac's system `o1` runs in slot b, and the Mac knows.
    fn running() -> Bench {
        let mut b = installed();
        b.restart('b', 0, true);
        assert_eq!(b.states(), ["installed"]);
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o1"}));
        b
    }
    const LABEL: Option<&str> = Some("Studio~Mac|My~system|b");

    #[test]
    fn the_phone_says_it_is_installed_only_after_it_restarted_into_it() {
        let mut b = installed();
        // still the old system: nothing puts the card away, and the Mac cannot say it is done
        b.a.handle_agent_cmd("offer_dismiss");
        b.a.on_json(json!({"t": "offer_status", "offer_id": "o1", "state": "installed"}));
        b.a.on_json(json!({"t": "os_cancel", "offer_id": "o1"}));
        assert_eq!((b.card(), b.states()), ("restart_ready".into(), vec!["restart_ready".to_string()]));
        // the Agent alone started again
        let (record, info) = (b.a.os_files.record.clone(), b.phone.lock().unwrap().info.clone());
        (b.a.sys_hook)("set agent.os_restart 1");
        b.a.os_records.clear();
        b.a.os_start();
        assert_eq!((b.card(), b.states().len()), ("restart_ready".into(), 0), "{record} {info}");
        // an offer that comes now would be lost with the restart: the Mac keeps it
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "app-1", "kind": "app", "title": "Timer"}));
        assert_eq!((b.card(), b.refused("app-1").as_deref()), ("restart_ready".into(), Some(BUILD_WAITS)));
        assert!(b.a.next_offer.is_none());

        b.restart('b', 1, true);
        assert_eq!((b.card(), b.states().len(), b.a.os_label()), ("verifying".into(), 0, None), "on trial");
        assert!(!b.a.staged_offer.as_ref().unwrap().summary.is_empty(), "Home shows no \u{d7} by that");
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "app-1", "kind": "app", "title": "Timer"}));
        assert_eq!(b.refused("app-1").as_deref(), Some(BUILD_ON_TRIAL));
        b.a.on_json(message("o2", &image(8)));
        assert_eq!((b.refused("o2").as_deref(), b.card()), (Some(BUILD_ON_TRIAL), "verifying".into()));
        b.phone.lock().unwrap().info = "slot=8192 running=b trial=0".into();
        b.a.poll_os(Instant::now() + LOOK_EVERY);
        assert_eq!((b.card(), b.states()), ("".into(), vec!["installed".to_string()]));
        assert_eq!(b.a.os_label().as_deref(), Some("Studio~Mac|My~system|b"));
        // again at each hello until the Mac has it
        b.a.os_session();
        assert_eq!(b.states(), ["installed"]);
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o1"}));
        b.a.os_session();
        assert!(b.states().is_empty());
    }

    #[test]
    fn the_mac_s_system_keeps_its_name_whatever_is_tried_beside_it() {
        // a second build that does not start
        let mut b = running();
        install(&mut b, "o2");
        assert_eq!(b.a.os_label().as_deref(), LABEL);
        b.restart('b', 0, true);
        assert_eq!((b.card(), b.states()), ("rolled_back".into(), vec!["rolled_back".to_string()]));
        assert_eq!(b.a.os_label().as_deref(), LABEL);
        b.a.handle_agent_cmd("offer_dismiss");
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o2"}));
        assert_eq!(b.a.os_records.len(), 1);

        // one that runs, then back to the first, and to the second again
        install(&mut b, "o3");
        b.restart('a', 1, true);
        assert_eq!(b.a.os_label(), None, "not known to run well");
        b.phone.lock().unwrap().info = "slot=8192 running=a trial=0".into();
        b.a.poll_os(Instant::now() + LOOK_EVERY);
        assert_eq!(b.a.os_label().as_deref(), Some("Studio~Mac|My~system|a|mac"));
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o3"}));
        b.said();
        for (slot, trial) in [('b', 1), ('b', 0), ('a', 0)] {
            b.restart(slot, trial, true);
            assert_eq!(b.a.os_label(), Some(format!("Studio~Mac|My~system|{slot}|mac")));
            b.a.os_session();
            assert!(b.states().is_empty(), "the Mac knows both");
        }

        // an official system that does not stay, and one that does
        let mut b = running();
        b.phone.lock().unwrap().images[0] = '2';
        b.restart('a', 1, true);
        assert_eq!(b.a.os_label(), None);
        b.restart('b', 0, true);
        assert_eq!(b.a.os_label().as_deref(), LABEL);
        b.restart('a', 0, true);
        assert_eq!(b.a.os_label(), None);
        // and the next one, in the slot that was the Mac's
        b.phone.lock().unwrap().images[1] = '3';
        b.restart('b', 1, true);
        assert_eq!((b.a.os_label(), b.a.os_records.len()), (None, 0));
        assert!(!std::path::Path::new(&b.a.os_files.record).exists());
    }

    #[test]
    fn a_failed_read_of_the_slot_decides_nothing() {
        let mut b = installed();
        b.restart('b', 1, true);
        for (info, n) in [("slot=0", 1), ("", 2), ("error busy", 3)] {
            b.phone.lock().unwrap().info = info.into();
            b.a.poll_os(Instant::now() + LOOK_EVERY * n);
            assert_eq!((b.card(), b.states().len(), b.a.os_label()), ("verifying".into(), 0, None), "{info}");
        }
        b.phone.lock().unwrap().info = "slot=8192 running=a trial=0".into();
        b.a.poll_os(Instant::now() + LOOK_EVERY * 4);
        assert_eq!(b.states(), ["rolled_back"]);
    }

    #[test]
    fn a_start_without_slots_leaves_a_card_the_owner_can_put_away() {
        // before the restart nothing is said of it
        let mut b = installed();
        b.phone.lock().unwrap().info = "slot=0".into();
        for n in 1..3 {
            b.a.poll_os(Instant::now() + LOOK_EVERY * n);
        }
        assert_eq!(b.card(), "restart_ready");
        let start = |b: &mut Bench, info: &str| {
            b.restart('b', 1, true);
            b.phone.lock().unwrap().info = info.into();
            (b.a.os_now, b.a.os_looked) = (None, None);
            b.a.os_start();
            for n in 0..2 {
                b.a.poll_os(Instant::now() + LOOK_EVERY * n);
            }
        };
        start(&mut b, "");
        assert_ne!(b.card(), "failed");
        start(&mut b, "slot=0");
        assert_eq!((b.card(), b.a.staged_offer.as_ref().unwrap().summary.as_str()), ("failed".into(), "It is unclear which system runs"));
        b.a.handle_agent_cmd("offer_accept");
        assert!(b.card() == "failed" && b.a.os_restart_waits());
        // a start that can tell settles it
        b.restart('b', 0, true);
        assert_eq!((b.card(), b.a.os_label().as_deref()), ("".into(), LABEL));

        let mut b = installed();
        start(&mut b, "slot=0");
        b.said();
        b.a.handle_agent_cmd("offer_dismiss");
        assert!(b.card().is_empty() && b.a.os_records.is_empty() && !std::path::Path::new(&b.a.os_files.record).exists());
        assert!(b.said().iter().any(|m| m["t"] == "dismiss_offer" && m["offer_id"] == "o1"));
        b.offer("o2");
    }

    #[test]
    fn the_mac_hears_of_a_system_the_owner_left_before_it_could_link() {
        let mut b = installed();
        b.restart('b', 0, false);
        assert_eq!(b.a.os_label().as_deref(), LABEL);
        // the one gone back to may not stay: nothing is said until it does
        b.restart('a', 1, true);
        b.a.os_session();
        assert!(b.states().is_empty());
        b.phone.lock().unwrap().info = "slot=8192 running=a trial=0".into();
        b.a.poll_os(Instant::now() + LOOK_EVERY);
        assert_eq!((b.card(), b.states()), ("".into(), vec!["rolled_back".to_string()]), "the owner knows, the Mac does not");
        b.a.os_session();
        let said = b.said();
        assert_eq!(said[0]["message"], "It started, but the phone was taken back to another system");
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o1"}));
        b.a.os_session();
        assert!(b.states().is_empty());
    }

    #[test]
    fn a_transfer_the_phone_s_restart_cut_short_is_said_to_have_failed() {
        let mut b = running();
        for (state, pct) in [("approving", 0), ("installing", 40)] {
            b.offer("o2");
            b.a.on_json(message("o2", &image(300)));
            b.a.show_os("o2", &Stand { state, pct, message: String::new() });
            b.restart('b', 0, true);
            assert_eq!((b.card(), b.a.os_label().as_deref()), ("failed".into(), LABEL), "{state}");
        }
    }

    #[test]
    fn a_build_still_on_the_mac_is_taken_after_the_phone_restarted() {
        let mut b = Bench::new();
        let card = |b: &Bench| b.a.staged_offer.clone().unwrap();
        b.offer("o1");
        let before = card(&b);
        b.restart('a', 0, true);
        assert_eq!(card(&b), before);
        b.a.on_json(message("o1", &image(8)));
        assert!(b.a.os_install.is_some() && b.card() == "approving");
        // the Mac can call it off, and what it was is kept for an app and for apps over the system too
        b.restart('a', 0, true);
        b.a.on_json(json!({"t": "os_cancel", "offer_id": "o1"}));
        assert_eq!(b.card(), "");
        for kind in ["app", "os_overlay"] {
            b.a.on_json(json!({"t": "staged_offer", "offer_id": kind, "kind": kind, "title": "Timer"}));
            let before = card(&b);
            b.restart('a', 0, true);
            assert_eq!((card(&b), before.raw_kind.as_str()), (before.clone(), kind));
        }
    }

    #[test]
    fn return_to_official_calls_off_a_system_on_its_way() {
        let mut b = Bench::new();
        b.offer("o1");
        b.a.on_json(message("o1", &image(300)));
        b.said();
        b.a.handle_agent_cmd("revert_custom_os");
        assert!(b.a.os_install.is_none() && b.card().is_empty());
        assert!(b.said().iter().any(|m| m["t"] == "os_cancel" && m["offer_id"] == "o1"));
        // one that waits for the restart is the next start whatever is said: its card says so
        let mut b = installed();
        b.a.handle_agent_cmd("revert_custom_os");
        assert_eq!(b.card(), "restart_ready");
    }

    #[test]
    fn a_system_that_did_not_start_is_said_to_have_gone_back() {
        let mut b = installed();
        b.restart('a', 0, true);
        assert_eq!((b.card(), b.states()), ("rolled_back".into(), vec!["rolled_back".to_string()]));
        assert!(b.a.os_label().is_none());
        // the Mac sends it again before it heard of that: nobody is asked, and it hears it
        let asked = b.phone.lock().unwrap().count("update ask");
        b.a.on_json(message("o1", &image(300)));
        assert_eq!((b.card(), b.states()), ("rolled_back".into(), vec!["rolled_back".to_string()]));
        assert!(b.a.os_install.is_none() && b.phone.lock().unwrap().count("update ask") == asked);
        b.a.handle_agent_cmd("offer_dismiss");
        assert_eq!((b.card(), b.said().len()), ("".into(), 0));
        b.a.os_session();
        assert_eq!(b.states(), ["rolled_back"], "the Mac has not said it knows");
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o1"}));
        assert!(b.a.os_records.is_empty() && !std::path::Path::new(&b.a.os_files.record).exists());
        // and the same build may be tried again
        b.offer("o1");
    }

    #[test]
    fn a_system_that_does_not_reach_the_mac_says_so_once() {
        let mut b = installed();
        b.restart('b', 0, false);
        b.a.poll_os(b.a.started + UNREACHED - LOOK_EVERY);
        assert_eq!(b.card(), "");
        b.a.poll_os(b.a.started + UNREACHED);
        assert_eq!((b.card(), b.a.offer_pub.as_deref()), ("unreachable".into(), Some("os|unreachable|0|My~system")));
        b.a.handle_agent_cmd("offer_accept");
        b.a.handle_agent_cmd("offer_dismiss");
        assert_eq!(b.card(), "");
        b.a.poll_os(b.a.started + UNREACHED * 2);
        assert_eq!(b.card(), "", "the owner keeps it");
        // one that links after all takes its card away, and never shows it again
        let mut b = installed();
        b.restart('b', 0, false);
        b.a.poll_os(b.a.started + UNREACHED);
        b.a.session = crate::tests::connected_agent().0.session;
        b.a.poll_os(b.a.started + UNREACHED);
        assert_eq!(b.card(), "");
        b.a.session = None;
        b.a.poll_os(b.a.started + UNREACHED * 2);
        assert_eq!(b.card(), "");
        // nor does one that linked while it was on trial
        let mut b = installed();
        b.restart('b', 1, true);
        b.a.poll_os(b.a.started);
        b.a.session = None;
        b.phone.lock().unwrap().info = "slot=8192 running=b trial=0".into();
        b.a.poll_os(b.a.started + UNREACHED);
        assert_eq!((b.card(), b.a.os_label().as_deref()), ("".into(), LABEL));
    }

    #[test]
    fn only_a_build_the_owner_tapped_is_taken() {
        let mut b = Bench::new();
        let image = image(8);
        let why = |b: &mut Bench| b.refused("o1");
        b.a.on_json(message("o1", &image));
        assert_eq!(why(&mut b).unwrap(), "The phone no longer shows this build. Send it again");
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "o1", "kind": "os_full", "title": "My system", "accepted": true, "state": "installing"}));
        assert_eq!(b.card(), "ready");
        b.said();
        b.a.on_json(message("o1", &image));
        assert_eq!(why(&mut b).unwrap(), "Tap the build on your phone first");
        assert!(b.phone.lock().unwrap().log.is_empty());
        // refused by the supervisor: the card says why, and a tap asks the Mac for it again
        b.offer("o1");
        b.phone.lock().unwrap().check = "error refused=2 system=4".into();
        b.a.on_json(message("o1", &image));
        assert_eq!(why(&mut b).unwrap(), refusal(Some(2)));
        assert_eq!((b.card(), b.a.staged_offer.as_ref().unwrap().summary.as_str()), ("failed".into(), refusal(Some(2))));
        b.a.handle_agent_cmd("offer_accept");
        assert_eq!(b.card(), "building");
        // an official update began while the Mac built: the card says so too
        b.said();
        (b.a.sys_hook)("set ui.update dl|0|12");
        b.a.on_json(message("o1", &image));
        assert_eq!(why(&mut b).unwrap(), "A system update is downloading. Try again after that");
        assert_eq!((b.card(), b.a.staged_offer.as_ref().unwrap().summary.as_str()), ("failed".into(), "A system update is downloading. Try again after that"));
        // one that is whole in the other slot already is not written over
        (b.a.sys_hook)("set ui.update ready|5");
        b.a.on_json(message("o1", &image));
        assert_eq!(why(&mut b).unwrap(), "Restart the phone first. A system update is ready");
        assert!(b.a.os_install.is_none());
    }

    #[test]
    fn one_the_owner_did_not_approve_is_asked_about_again_only_after_another_tap() {
        let mut b = Bench::new();
        let image = image(8);
        b.offer("o1");
        b.phone.lock().unwrap().answer = "denied".into();
        b.a.on_json(message("o1", &image));
        assert_eq!(b.run(&image, 2), ["approving", "failed"]);
        b.a.on_json(message("o1", &image));
        assert_eq!(b.refused("o1").unwrap(), "Tap the build on your phone first");
        assert_eq!((b.phone.lock().unwrap().count("update ask"), b.card()), (1, "failed".into()));
        b.a.handle_agent_cmd("offer_accept");
        b.a.on_json(message("o1", &image));
        assert_eq!(b.phone.lock().unwrap().count("update ask"), 2);
        // one that stopped on its way may be sent again as it is
        let mut b = Bench::new();
        b.offer("o1");
        b.phone.lock().unwrap().answer = "allowed".into();
        b.phone.lock().unwrap().fail_write_at = Some(0);
        b.a.on_json(message("o1", &image));
        assert_eq!(b.run(&image, 4), ["approving", "installing", "failed"]);
        b.a.on_json(message("o1", &image));
        assert!(b.a.os_install.is_some());
    }

    #[test]
    fn a_tap_while_the_mac_is_away_reaches_it_once_it_is_back() {
        let mut b = Bench::new();
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "o1", "kind": "os_full", "title": "My system"}));
        let accepts = |b: &mut Bench| b.said().into_iter().filter(|m| m["t"] == "accept_offer").map(|m| (m["kind"].clone(), m["again"].clone())).collect::<Vec<_>>();
        b.a.os_session();
        assert!(accepts(&mut b).is_empty(), "not tapped");
        let session = b.a.session.take();
        b.a.handle_agent_cmd("offer_accept");
        b.a.session = session;
        b.a.os_session();
        assert_eq!(accepts(&mut b), [(json!("os_full"), json!(true))]);
        // lost with the hello: it is said again with the next
        b.a.on_json(json!({"t": "hello_again"}));
        assert_eq!(accepts(&mut b), [(json!("os_full"), json!(true))]);
        // not once the Mac has sent it
        b.a.on_json(message("o1", &image(8)));
        b.a.os_session();
        assert!(accepts(&mut b).is_empty());
    }

    #[test]
    fn an_offer_that_comes_while_a_system_is_on_its_way_stays_with_the_mac() {
        let mut b = Bench::new();
        b.offer("o1");
        b.a.on_json(message("o1", &image(300)));
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "app-1", "kind": "app", "title": "Timer"}));
        assert_eq!(b.refused("app-1").unwrap(), "The phone is installing a system. Try again after that");
        assert!(b.card() == "approving" && b.a.next_offer.is_none() && b.a.os_install.is_some());
    }

    /// Sent again on the Mac (a higher gen in its list) while this send is on its way to the slot,
    /// or waits for its restart: the card does not start over, and what is in the slot stays.
    #[test]
    fn a_system_sent_again_does_not_start_over_one_on_its_way_or_waiting_for_its_restart() {
        let list = |gen: u64| json!({"t": "offer_list", "mac_name": "Studio Mac", "items": [{"offer_id": "o1", "kind": "os_full", "title": "My system", "build": "ready", "gen": gen}]});
        let mut b = Bench::new();
        b.a.on_json(list(1));
        b.a.handle_agent_cmd("offer_accept");
        b.phone.lock().unwrap().answer = "allowed".into();
        let image = image(300);
        b.a.on_json(message("o1", &image));
        assert!(b.a.os_install.is_some());
        let before = b.card();
        assert_ne!(before, "ready");
        b.a.on_json(list(2));
        let cur = b.a.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.accepted, cur.listed), (before.as_str(), true, Some(2)), "on its way");
        assert!(b.a.os_install.is_some());
        b.said();
        assert_eq!(b.run(&image, 20).last().map(String::as_str), Some("restart_ready"));
        b.a.on_json(list(3));
        let cur = b.a.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.accepted, cur.listed), ("restart_ready", true, Some(3)), "waiting for its restart");
        assert!(b.a.os_restart_waits());
    }

    #[test]
    fn unpairing_ends_what_the_mac_was_sending() {
        let mut b = Bench::new();
        b.offer("o1");
        b.a.on_json(message("o1", &image(300)));
        b.a.next_offer = b.a.staged_offer.clone();
        b.a.forget_mac_offers();
        assert!(b.a.os_install.is_none() && b.card().is_empty() && b.a.next_offer.is_none() && !b.a.wakelock_held);
        // one that waits for the restart is the next start all the same: its card says so
        let mut b = installed();
        b.a.forget_mac_offers();
        assert_eq!((b.card(), b.a.offer_pub.as_deref()), ("restart_ready".into(), Some("os|restart_ready|100|My~system")));
    }

    #[test]
    fn either_side_can_call_it_off() {
        for who in ["phone", "mac", "mac failed"] {
            let mut b = Bench::new();
            let image = image(300);
            b.offer("o1");
            b.a.on_json(message("o1", &image));
            assert_eq!(b.card(), "approving");
            b.a.on_json(json!({"t": "offer_status", "offer_id": "o1", "state": "building", "pct": 50}));
            assert_eq!(b.card(), "approving", "the phone says where it is now");
            b.said();
            match who {
                "phone" => {
                    b.a.handle_agent_cmd("offer_dismiss");
                    let said = b.said();
                    assert!(["os_cancel", "dismiss_offer"].iter().all(|t| said.iter().any(|m| m["t"] == *t && m["offer_id"] == "o1")));
                }
                "mac" => b.a.on_json(json!({"t": "os_cancel", "offer_id": "o1"})),
                _ => b.a.on_json(json!({"t": "offer_status", "offer_id": "o1", "state": "failed", "error": "The image is gone"})),
            }
            assert!(b.a.os_install.is_none());
            assert_eq!(b.card(), if who == "mac failed" { "failed" } else { "" });
            assert!(b.phone.lock().unwrap().manifest.iter().all(|&b| b == 0), "the question is taken back");
        }
    }

    #[test]
    fn the_hello_offers_whole_systems_only_where_the_owner_is_asked() {
        let mut b = Bench::new();
        let mut hello = json!({});
        b.a.owner_os_hello(&mut hello, 8192);
        assert_eq!(hello, json!({"slot_sectors": 8192, "system_version": 4, "owner_os": 1}));
        for (word, says) in [("no", None), ("can", Some(1)), ("on", Some(1))] {
            b.phone.lock().unwrap().info = format!("slot=8192 running=a trial=0 try={word}");
            hello = json!({});
            b.a.owner_os_hello(&mut hello, 8192);
            assert_eq!(hello["owner_try"].as_u64(), says, "{word}");
        }
        b.a.sys_hook = Box::new(|l| if l == "update check" { "error refused=8 system=3".into() } else { "error usage: update info|manifest".into() });
        hello = json!({});
        b.a.owner_os_hello(&mut hello, 8192);
        assert_eq!(hello, json!({"slot_sectors": 8192, "system_version": 3}));
        hello = json!({});
        b.a.owner_os_hello(&mut hello, 0);
        assert_eq!(hello, json!({}));
    }
    #[test]
    fn a_system_being_tried_is_shown_until_the_owner_keeps_it() {
        let mut b = to_try();
        b.start("running=b trial=1 try=checking", true);
        assert_eq!((b.card(), b.a.offer_pub.clone().unwrap()), ("trying".into(), "os|trying|0|My~system".into()));
        assert_eq!(b.a.staged_offer.as_ref().unwrap().summary, "Making sure it runs well");
        assert_eq!(b.states(), ["trying"]);
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "app-0", "kind": "app", "title": "Timer"}));
        assert_eq!(b.refused("app-0").as_deref(), Some(TRYING), "a minute's wait would change nothing");
        b.info("running=b trial=1 try=on");
        assert_eq!((b.card(), b.a.offer_pub.clone().unwrap()), ("trying".into(), "os|trying|100|My~system".into()));
        b.said();
        b.info("running=b trial=1 try=on");
        assert!(b.states().is_empty(), "said once, and at each hello");
        b.a.os_session();
        assert_eq!((b.states(), b.a.os_label()), (vec!["trying".to_string()], None));
        // nothing else comes meanwhile, and the card stays: also when it is tapped, or the Mac is forgotten
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "app-1", "kind": "app", "title": "Timer"}));
        assert_eq!(b.refused("app-1").as_deref(), Some(TRYING));
        b.a.on_json(message("o2", &image(8)));
        assert_eq!(b.refused("o2").as_deref(), Some(TRYING));
        for cmd in ["offer_dismiss", "offer_accept", "offer_try"] {
            b.a.handle_agent_cmd(cmd);
        }
        b.a.on_json(json!({"t": "os_cancel", "offer_id": "o1"}));
        b.a.forget_mac_offers();
        assert_eq!((b.card(), b.states()), ("trying".into(), vec!["trying".to_string()]));
        // Storage alone started again: it has to hear anew that the system runs well
        b.info("running=b trial=1 try=checking");
        assert_eq!(b.a.offer_pub.as_deref(), Some("os|trying|0|My~system"));
        b.said();
        // a record that cannot be read is no Keep
        b.phone.lock().unwrap().info = "error the slots cannot be read now".into();
        b.a.os_looked = None;
        b.a.poll_os(Instant::now());
        assert_eq!((b.card(), b.states().contains(&"installed".to_string()), b.a.os_restart_waits()), ("trying".into(), false, true));
        // kept, in Display's prompt
        b.info("running=b trial=0 try=can");
        assert_eq!((b.card(), b.states(), b.a.os_label().as_deref()), ("".into(), vec!["installed".to_string()], LABEL));
        b.a.session = None;
        b.a.poll_os(b.a.started + UNREACHED * 2);
        assert_eq!(b.card(), "", "the owner said so already");
    }

    #[test]
    fn a_try_that_ended_is_no_failure_and_one_that_stopped_early_says_so() {
        let mut b = to_try();
        b.start("running=b trial=1 try=on", true);
        b.said();
        // back, where the system from before is itself checked for a moment
        b.start("running=a trial=1 try=can", true);
        assert_eq!((b.card(), b.states()), ("went_back".into(), vec!["went_back".to_string()]));
        b.a.on_json(message("o1", &image(300)));
        assert_eq!((b.card(), b.states()), ("went_back".into(), vec!["went_back".to_string()]), "nobody is asked again");
        b.a.handle_agent_cmd("offer_dismiss");
        assert_eq!(b.card(), "");
        b.a.os_session();
        assert_eq!(b.states(), ["went_back"], "until the Mac knows");
        b.a.on_json(json!({"t": "os_ack", "offer_id": "o1"}));
        assert!(b.a.os_records.is_empty());

        for started in [true, false] {
            let mut b = to_try();
            if started {
                b.start("running=b trial=1 try=checking", false);
            }
            b.start("running=a trial=1 try=can", true);
            assert_eq!((b.card(), b.a.staged_offer.as_ref().unwrap().summary.as_str()), ("rolled_back".into(), "It stopped before it was ready, so the phone went back"));
            assert_eq!(b.refused("o1"), None);
        }
        // an older build keeps itself
        let mut b = to_try();
        b.start("running=b trial=0", true);
        assert_eq!((b.card(), b.states()), ("".into(), vec!["installed".to_string()]));
    }

    #[test]
    fn a_try_is_never_turned_into_an_install() {
        // a phone that cannot, and a Mac that does not say its build can
        for (info, can) in [("slot=8192 running=a trial=0", 1), ("slot=8192 running=a trial=0 try=no", 1), ("slot=8192 running=a trial=0 try=can", 0)] {
            let mut b = Bench::new();
            b.phone.lock().unwrap().info = info.into();
            b.a.on_json(json!({"t": "staged_offer", "offer_id": "o1", "kind": "os_full", "title": "My system", "can_try": can}));
            assert!(!b.a.staged_offer.as_ref().unwrap().can_try);
            b.said();
            b.a.handle_agent_cmd("offer_try");
            let said = b.said();
            assert!(!said.iter().any(|m| m["t"] == "accept_offer"), "{info}");
            assert_eq!((b.card(), b.a.staged_offer.as_ref().unwrap().accepted), ("failed".into(), false));
        }
        // the runtime has the last word
        let mut b = Bench::new();
        b.phone.lock().unwrap().info = "slot=8192 running=a trial=0 try=can".into();
        b.phone.lock().unwrap().ask = "error this phone cannot try a system".into();
        b.a.on_json(json!({"t": "staged_offer", "offer_id": "o1", "kind": "os_full", "title": "My system", "can_try": 1}));
        b.a.handle_agent_cmd("offer_try");
        // (the Mac was away: it hears which when it is back)
        b.said();
        b.a.os_session();
        assert!(b.said().iter().any(|m| m["t"] == "accept_offer" && m["again"] == true && m["try"] == 1));
        b.a.on_json(message("o1", &image(8)));
        b.a.poll_os(Instant::now());
        assert_eq!(b.refused("o1").as_deref(), Some(NO_TRY));
        // and the next tap may be for good
        b.a.handle_agent_cmd("offer_accept");
        assert!(b.said().iter().any(|m| m["t"] == "accept_offer" && m["try"].is_null()));
        assert!(!b.a.staged_offer.as_ref().unwrap().as_try);
    }

    #[test]
    fn apps_from_the_mac_are_refused_in_words_while_a_system_is_tried() {
        assert_eq!(crate::in_words("error trying a system"), format!("error {TRYING}"));
        assert_eq!(crate::in_words("error stale"), "error stale");
    }
}
