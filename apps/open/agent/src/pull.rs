//! An app or an overlay the Mac publishes, pulled by the phone (docs/offer-pull.md).
//!
//! The Mac owns what it offers this phone (`offer_list`, the whole list each time) and its bytes;
//! the phone owns what it does with the item, kept across restarts in its card (`Card`) and, once
//! the item ended here, in the done list until the Mac no longer lists it. Each side says only its
//! own part, and every message can come twice.
//!
//! The bytes come in order: the phone asks for a window (`blob_need`), writes each `0x36` piece
//! that starts where its file ends, and asks again from there. The file's length is what it has,
//! so a link that goes, or an Agent that restarts, only pauses it.
use std::io::Write;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::secure;

/// The most asked for at once.
const WINDOW: u64 = 256 << 10;
/// No piece for this long: the same is asked for again.
const QUIET: Duration = Duration::from_secs(15);
/// The owner could not be asked to approve the Mac's key: it is tried again this often.
const ASK_AGAIN: Duration = Duration::from_secs(3);
/// What ended here, kept until the Mac has heard it.
const DONE_KEPT: usize = 8;
const MAX_APP: u64 = 8 << 20;

pub const DAMAGED: &str = "It arrived damaged";
pub const GONE: &str = "Your Mac no longer has this. Send it again from your Mac.";
pub const NOT_APPROVED: &str = "Not approved on this phone";
/// The card of an item the owner asked for while no session is up. The phone cannot tell whose side
/// is away (its own Wi-Fi, the relay, the Mac), so it names none, as `LINK_LOST` does.
pub const WAITING: &str = "Waiting for the connection…";
/// The phone could not keep an app for lack of room (`plain`).
pub const OUT_OF_ROOM: &str = "Your phone is out of room. Remove an app, then try again.";
/// The owner's approval of the Mac's key cannot be asked for now (the phone is locked, asleep or
/// showing something else of the system's).
pub const UNLOCK: &str = "Unlock to approve your Mac";
pub const TOO_LARGE: &str = "Too large for this phone";
pub const UNREADABLE: &str = "This came in a form this phone cannot read";
const NOT_BUILT: &str = "Your Mac could not build it";
/// An overlay's apply was begun, and the runtime does not run it.
pub const INTERRUPTED: &str = "Stopped before it was installed";

/// Why something failed, as the card and the Mac are told it: a lack of room in the owner's words,
/// and never the system's number for an error ("No space left on device (os error 28)").
pub fn plain(why: &str) -> String {
    let why = why.trim();
    if why.contains("(os error 28)") || why.contains("No space left on device") {
        return OUT_OF_ROOM.into();
    }
    unnumbered(why)
}

/// `why` without the system's number for an error: its words stay.
pub fn unnumbered(why: &str) -> String {
    let mut said = String::new();
    let mut rest = why;
    while let Some(at) = rest.find("(os error ") {
        let Some(end) = rest[at..].find(')') else { break };
        said.push_str(rest[..at].trim_end());
        rest = &rest[at + end + 1..];
    }
    said.push_str(rest);
    said
}

/// The files of a pull, the Agent's own (/data/agent.*), and where an app is put for `install`.
pub struct Files {
    pub done: String,
    /// A blob on its way is `<prefix><sha256[0..16]>`.
    pub prefix: String,
    pub app_stage: String,
}

impl Files {
    pub fn phone() -> Files {
        Files { done: "/data/agent.offer-done.json".into(), prefix: "/data/agent.pull.".into(), app_stage: "/apps/.agent-install".into() }
    }
    #[cfg(test)]
    pub fn test() -> Files {
        static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let file = |what| std::env::temp_dir().join(format!("agent-pull-{}-{n}.{what}", std::process::id())).display().to_string();
        Files { done: file("done"), prefix: file("pull."), app_stage: file("app") }
    }
    pub fn partial(&self, sha256: &str) -> String {
        format!("{}{}", self.prefix, &sha256[..16])
    }
}

/// The card's two parts, kept with it (`StagedOffer::pull`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Card {
    /// The Mac's: "building", "ready" or "failed", how far and in words; the item's summary; and,
    /// once it is ready, what to pull.
    pub build: String,
    pub build_pct: u8,
    pub build_message: String,
    pub summary: String,
    pub blob: Option<Value>,
    /// An overlay's: the Mac's overlay key, on the item from the start or with its blob, so the
    /// owner is asked to approve it when they tap Install, not when the build ends.
    pub pubkey: String,
    /// How many times the Mac has sent it (a higher one starts it over here), and, when its build is
    /// ready, why this phone cannot take its blob (empty when it can).
    pub gen: u64,
    pub refused: String,
    /// The phone's: "ready", "accepted", "downloading", "installing" or "failed", and whether it
    /// failed only because the Mac's build did.
    pub phase: String,
    pub pct: u8,
    pub message: String,
    pub by_build: bool,
    /// An overlay's `overlay apply` was begun, of this name at this seq: an Agent that starts and
    /// finds it asks the runtime how it went (`settle_applying`), as the apply may have ended the
    /// Agent before it heard (an overlay of the Agent itself).
    pub applying: Option<(String, u64)>,
    /// An app was installed again from its file at a start (`settle_installing`): if that start
    /// ends too, the next one fails it rather than trying for ever.
    pub again: bool,
}

impl Card {
    pub fn new(item: &Value, raw_kind: &str) -> Card {
        let mut c = Card {
            build: String::new(), build_pct: 0, build_message: String::new(), summary: String::new(), blob: None, pubkey: String::new(), gen: 0, refused: String::new(),
            phase: "ready".into(), pct: 0, message: String::new(), by_build: false, applying: None, again: false,
        };
        c.refresh(item, raw_kind);
        c.settle();
        c
    }

    /// Take the Mac's part from its item; the phone's stays.
    pub fn refresh(&mut self, item: &Value, raw_kind: &str) {
        self.build = match item["build"].as_str() {
            Some(b @ ("building" | "failed")) => b.into(),
            _ => "ready".into(),
        };
        self.build_pct = item["pct"].as_u64().unwrap_or(0).min(100) as u8;
        self.build_message = item["message"].as_str().unwrap_or("").trim().into();
        self.summary = item["summary"].as_str().unwrap_or("").trim().into();
        self.gen = gen(item);
        if let Some(key) = item["pubkey"].as_str().or(item["blob"]["pubkey"].as_str()) {
            self.pubkey = key.trim().into();
        }
        let refused = if self.build == "ready" { refusal(&item["blob"], raw_kind) } else { None };
        self.refused = refused.unwrap_or("").into();
        self.blob = Some(item["blob"].clone()).filter(|_| self.build == "ready" && refused.is_none());
    }

    /// The phone's part after the Mac's changed: what failed only because the Mac's build did is
    /// ready again once it builds; a failed build, or a blob this phone cannot take, fails what has
    /// not begun installing at once (it would wait for bytes that will not come).
    pub fn settle(&mut self) {
        if self.by_build && self.build != "failed" {
            self.set("ready", 0, "");
        }
        if !self.by_build && !matches!(self.phase.as_str(), "ready" | "accepted" | "downloading") {
            return;
        }
        if self.build == "failed" {
            let why = if self.build_message.is_empty() { NOT_BUILT.to_string() } else { self.build_message.clone() };
            self.set("failed", 0, &why);
            self.by_build = true;
        } else if self.build == "ready" && !self.refused.is_empty() {
            let why = self.refused.clone();
            self.set("failed", 0, &why);
        }
    }

    pub fn sha256(&self) -> Option<&str> {
        self.blob.as_ref()?["sha256"].as_str()
    }

    fn size(&self) -> u64 {
        self.blob.as_ref().map_or(0, |b| b["size"].as_u64().unwrap_or(0))
    }

    /// The owner asked for it, and it is not over.
    fn going(&self) -> bool {
        matches!(self.phase.as_str(), "accepted" | "downloading" | "installing")
    }

    fn set(&mut self, phase: &str, pct: u8, message: &str) {
        self.applying = None;
        self.again &= phase == "installing";
        self.phase = phase.into();
        self.pct = pct;
        self.message = message.into();
        self.by_build = false;
    }

    pub fn from_json(v: &Value) -> Option<Card> {
        v.is_object().then(|| Card {
            build: v["build"].as_str().unwrap_or("ready").into(),
            build_pct: v["build_pct"].as_u64().unwrap_or(0).min(100) as u8,
            build_message: v["build_message"].as_str().unwrap_or("").into(),
            summary: v["summary"].as_str().unwrap_or("").into(),
            blob: Some(v["blob"].clone()).filter(Value::is_object),
            pubkey: v["pubkey"].as_str().unwrap_or("").into(),
            gen: v["gen"].as_u64().unwrap_or(0),
            refused: v["refused"].as_str().unwrap_or("").into(),
            phase: v["phase"].as_str().unwrap_or("ready").into(),
            pct: v["pct"].as_u64().unwrap_or(0).min(100) as u8,
            message: v["message"].as_str().unwrap_or("").into(),
            by_build: v["by_build"].as_bool().unwrap_or(false),
            applying: v["applying"]["name"].as_str().map(|n| (n.to_string(), v["applying"]["seq"].as_u64().unwrap_or(0))),
            again: v["again"] == true,
        })
    }

    pub fn to_json(&self) -> Value {
        json!({"build": self.build, "build_pct": self.build_pct, "build_message": self.build_message, "summary": self.summary,
            "blob": self.blob, "pubkey": self.pubkey, "gen": self.gen, "refused": self.refused, "phase": self.phase, "pct": self.pct, "message": self.message,
            "by_build": self.by_build,
            "applying": self.applying.as_ref().map(|(name, seq)| json!({"name": name, "seq": seq})), "again": self.again})
    }
}

/// How many times the Mac has sent an item (or a done-list entry's item).
fn gen(v: &Value) -> u64 {
    v["gen"].as_u64().unwrap_or(0)
}

/// Why this phone cannot take a blob, if it cannot: it is named by its lowercase SHA-256 and has a
/// size this phone holds (8 MiB of an app's wire bytes, and of the app inflated, 16 MiB of an overlay).
fn refusal(b: &Value, raw_kind: &str) -> Option<&'static str> {
    let sha = b["sha256"].as_str().unwrap_or("");
    let size = b["size"].as_u64().unwrap_or(0);
    let max = if raw_kind == "os_overlay" { crate::MAX_OVERLAY_BYTES as u64 } else { MAX_APP };
    // (an app is inflated into at most 8 MiB: `install_program`)
    let inflated = if raw_kind == "os_overlay" { 0 } else { b["bytes"].as_u64().unwrap_or(0) };
    if size > max || inflated > MAX_APP {
        Some(TOO_LARGE)
    } else if sha.len() != 64 || !sha.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)) || size == 0 {
        Some(UNREADABLE)
    } else {
        None
    }
}

/// Does `overlay status` (`active=home:7,dots:3`, or `active=none`) say the runtime runs `name` at `seq`?
fn overlay_runs(status: &str, name: &str, seq: u64) -> bool {
    let seq = seq.to_string();
    violet::fields(status).get("active").is_some_and(|a| a.split(',').any(|o| o.split_once(':') == Some((name, seq.as_str()))))
}

/// The download percent: 5 to 90.
fn pct(have: u64, size: u64) -> u8 {
    (5 + 85 * have / size.max(1)) as u8
}

/// A blob on its way into its file.
pub struct Transfer {
    sha256: String,
    size: u64,
    path: String,
    have: u64,
    /// The end of what was asked for last, and when something of it last came (none: nothing is asked).
    until: u64,
    heard: Option<Instant>,
}

impl Transfer {
    /// Go on where the file ends (one longer than the blob is not its own).
    fn open(path: String, sha256: &str, size: u64) -> Transfer {
        let mut have = std::fs::metadata(&path).map_or(0, |m| m.len());
        if have > size {
            let _ = std::fs::remove_file(&path);
            have = 0;
        }
        Transfer { sha256: sha256.into(), size, path, have, until: have, heard: None }
    }

    fn whole(&self) -> bool {
        self.have == self.size
    }

    /// What to ask the Mac for now, if anything: the next window once the last one came, the same
    /// again after a quiet while, or where it is after a pause.
    fn ask(&mut self, now: Instant) -> Option<Value> {
        let due = self.have >= self.until || self.heard.is_none_or(|at| now.saturating_duration_since(at) >= QUIET);
        if self.whole() || !due {
            return None;
        }
        let len = WINDOW.min(self.size - self.have);
        self.until = self.have + len;
        self.heard = Some(now);
        Some(json!({"t": "blob_need", "sha256": self.sha256, "offset": self.have, "len": len}))
    }

    /// A `0x36` piece (`sha256[0..8] | offset u64 LE | bytes`): written only when it is this blob's
    /// and starts where the file ends. True when it was.
    fn piece(&mut self, body: &[u8], now: Instant) -> std::io::Result<bool> {
        if body.len() <= 16 {
            return Ok(false);
        }
        let ours = secure::unhex(&self.sha256[..16]).is_some_and(|p| p == body[..8]);
        let offset = u64::from_le_bytes(body[8..16].try_into().unwrap());
        let bytes = &body[16..];
        if !ours || offset != self.have || self.have + bytes.len() as u64 > self.size {
            return Ok(false);
        }
        std::fs::OpenOptions::new().create(true).append(true).open(&self.path)?.write_all(bytes)?;
        self.have += bytes.len() as u64;
        self.heard = Some(now);
        Ok(true)
    }

    /// The file is the blob the Mac named.
    fn sound(&self) -> bool {
        secure::sha256_file(&self.path).is_ok_and(|d| secure::hex(&d) == self.sha256)
    }
}

/// The owner's approval of the Mac's overlay key, for the card's overlay.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Approval {
    /// Not looked at yet.
    Unknown,
    /// The owner is being asked (Trusted UI): since when, and when the runtime was last asked how it went.
    Asked(Instant, Instant),
    /// The owner could not be asked (the phone is locked, asleep or busy): tried again then.
    Later(Instant),
    Given,
}

/// The Agent's pull: its files, the transfer on its way, and the owner's approval of the Mac's
/// overlay key.
pub struct Pulls {
    pub files: Files,
    transfer: Option<Transfer>,
    approval: Approval,
}

impl Pulls {
    pub fn new(files: Files) -> Pulls {
        Pulls { files, transfer: None, approval: Approval::Unknown }
    }
}

fn read_done(path: &str) -> Vec<Value> {
    std::fs::read_to_string(path).ok().and_then(|t| serde_json::from_str::<Value>(&t).ok()).and_then(|v| v.as_array().cloned()).unwrap_or_default()
}

fn write_done(path: &str, done: &[Value]) {
    let kept = if done.is_empty() { std::fs::remove_file(path) } else { std::fs::write(path, Value::from(done.to_vec()).to_string()) };
    if let Err(e) = kept.or_else(|e| if e.kind() == std::io::ErrorKind::NotFound { Ok(()) } else { Err(e) }) {
        println!("agent: {path}: {e}");
    }
}

/// `offer_status` of an item from the Mac's list: with its gen, so the Mac can tell what the phone
/// says of the item it sent before from what it says of the one it sent last.
fn status(offer_id: &str, state: &str, pct: u8, message: &str, gen: Option<u64>) -> Value {
    let mut said = json!({"t": "offer_status", "offer_id": offer_id, "state": state, "pct": pct, "message": message});
    if let Some(gen) = gen {
        said["gen"] = gen.into();
    }
    said
}

impl crate::StagedOffer {
    /// A card a Mac pushed that the owner asked for while no session was up (`accept_later`): the
    /// Mac has not heard the yes. It is not an install the link dropped under (`stop_install`).
    pub(crate) fn waits_for_link(&self) -> bool {
        self.pull.is_none() && self.raw_kind != "os_full" && self.accepted && self.state == "installing" && self.pct == 0 && self.summary == WAITING
    }
}

impl crate::Agent {
    /// `offer_list`: what the Mac publishes to this phone now. The card follows it.
    pub(crate) fn receive_offer_list(&mut self, v: &Value) {
        let items = v["items"].as_array().cloned().unwrap_or_default();
        // (the Mac has heard what ended here once it no longer lists it, and sent it again when it
        // lists it with a higher gen)
        let mut done = read_done(&self.pull.files.done);
        let had = done.len();
        done.retain(|d| items.iter().any(|i| i["offer_id"] == d["offer_id"] && gen(i) <= gen(d)));
        if done.len() != had {
            write_done(&self.pull.files.done, &done);
        }
        // (and what ended here is never put back)
        let item = items.into_iter().find(|i| {
            i["offer_id"].as_str().is_some_and(|id| !id.trim().is_empty()) && !done.iter().any(|d| d["offer_id"] == i["offer_id"])
        });
        match item {
            Some(mut item) => {
                if item["mac_name"].is_null() {
                    item["mac_name"] = v["mac_name"].clone();
                }
                if self.staged_offer.as_ref().is_some_and(|o| item["offer_id"] == o.offer_id.as_str()) {
                    self.refresh_card(&item);
                } else {
                    self.new_card(&item);
                }
            }
            None => self.unlisted_card(),
        }
        self.auto_accept_system();
        self.step_pull(Instant::now());
        self.say_card();
    }

    /// Settings › Agent › "Install system changes without asking" (off unless turned on): a
    /// change to the running system the Mac lists is taken as if Install had been tapped, also
    /// while the Mac still builds it. The owner is still asked about the Mac's key the first time
    /// (`pull_enrolled`). One that failed is not taken again by itself, and a whole system
    /// (`os_full`, which has no pulled card) always asks.
    fn auto_accept_system(&mut self) {
        if !self.auto_system {
            return;
        }
        let ready = self.staged_offer.as_ref().is_some_and(|o| o.raw_kind == "os_overlay" && o.pull.as_ref().is_some_and(|c| c.phase == "ready"));
        if ready {
            println!("agent: a system change installs without asking (Settings)");
            self.accept_pull();
        }
    }

    /// The card's item again: the Mac's part is taken, the phone's stays.
    fn refresh_card(&mut self, item: &Value) {
        // (the owner sent a whole system again on the Mac: its card starts over here, as a new
        // offer of it does, unless it is on its way or waits for its restart)
        let again = self.staged_offer.as_ref().is_some_and(|o| o.raw_kind == "os_full" && o.listed.is_some_and(|l| gen(item) > l));
        if again && self.os_install.is_none() && !self.os_restart_waits() {
            return self.new_card(item);
        }
        let Some(cur) = self.staged_offer.as_mut() else { return };
        if cur.raw_kind == "os_full" {
            // (a whole system has its own way, os_install.rs: only how its build goes is the Mac's,
            // and which time it sent it)
            let listed = Some(cur.listed.unwrap_or(0).max(gen(item)));
            if cur.listed != listed {
                cur.listed = listed;
                cur.persist();
            }
            // (the Mac says the same at every hello: only news is taken, or a failed build would
            // buzz each time)
            if let Some(b @ ("building" | "failed")) = item["build"].as_str() {
                let pct = item["pct"].as_u64().map(|p| p.min(100) as u8);
                let news = cur.state != b || (b == "building" && pct.is_some_and(|p| p != cur.pct)) || crate::said(item).is_some_and(|w| w != cur.summary);
                if news {
                    let mut said = item.clone();
                    said["state"] = b.into();
                    self.receive_offer_status(&said);
                }
            }
            return;
        }
        let raw_kind = cur.raw_kind.clone();
        let card = cur.pull.get_or_insert_with(|| Card::new(item, &raw_kind));
        let before = card.sha256().map(String::from);
        // (the owner sent it again on the Mac: it starts over here)
        let again = gen(item) > card.gen;
        card.refresh(item, &raw_kind);
        if again {
            card.set("ready", 0, "");
        }
        card.settle();
        if let Some(title) = item["title"].as_str().map(str::trim).filter(|t| !t.is_empty()) {
            cur.title = title.into();
        }
        // another build of it, or the same sent again: what came of the one before is no use
        if again || (before.is_some() && before.as_deref() != card.sha256()) {
            for sha in [before.as_deref(), card.sha256().filter(|_| again)].into_iter().flatten() {
                let _ = std::fs::remove_file(self.pull.files.partial(sha));
            }
            self.pull.transfer = None;
            if again {
                self.pull.approval = Approval::Unknown;
            }
        }
        self.show_card(true);
    }

    /// Another item: it becomes the card (`take_staged_offer`), and what was on its way of the one
    /// before stops, its bytes gone.
    fn new_card(&mut self, item: &Value) {
        let mut offer = item.clone();
        if item["build"] == "building" {
            offer["state"] = "building".into();
        }
        let before = self.staged_offer.as_ref().and_then(|o| o.pull.as_ref()?.sha256().map(String::from));
        if !self.take_staged_offer(&offer) {
            return;
        }
        if let Some(sha) = before {
            let _ = std::fs::remove_file(self.pull.files.partial(&sha));
        }
        self.pull.transfer = None;
        self.pull.approval = Approval::Unknown;
        let Some(cur) = self.staged_offer.as_mut() else { return };
        if cur.raw_kind == "os_full" {
            // (its own way, os_install.rs; put away here, the done list keeps it from coming back)
            cur.listed = Some(gen(item));
            if item["build"] == "failed" {
                // (the Mac cannot build or send it: the card says so from the start, not "Install")
                cur.state = "failed".into();
                cur.pct = 0;
                cur.summary = crate::said(item).unwrap_or_else(|| NOT_BUILT.into());
                self.offer_pub = Some(cur.compact_setting());
            }
            return cur.persist();
        }
        cur.pull = Some(Card::new(item, &cur.raw_kind));
        self.show_card(true);
    }

    /// The Mac no longer lists the card's item: it goes, unless its bytes are all here and it is
    /// being installed. A whole system's stays while it is on its way or waits for its restart,
    /// and so does what the phone says of one installed.
    fn unlisted_card(&mut self) {
        let Some(cur) = self.staged_offer.as_ref() else { return };
        if cur.raw_kind == "os_full" {
            let stays = self.os_install.is_some()
                || self.os_restart_waits()
                || matches!(cur.state.as_str(), "restart_ready" | "trying" | "rolled_back" | "went_back" | "unreachable");
            if !stays {
                self.cancel_os_install(false);
                self.clear_staged_offer();
            }
            return;
        }
        if cur.pull.as_ref().is_some_and(|c| c.phase == "installing") {
            return;
        }
        self.clear_staged_offer();
    }

    /// Home's card from the two parts (Home knows "building", "ready", "installing" and
    /// "failed"); written down when `write`. True when it shows something else now.
    fn show_card(&mut self, write: bool) -> bool {
        let away = self.session.is_none();
        let unasked = matches!(self.pull.approval, Approval::Later(_));
        let Some(cur) = self.staged_offer.as_mut() else { return false };
        let Some(card) = cur.pull.as_ref() else { return false };
        let (state, pct, summary) = match card.phase.as_str() {
            "failed" => ("failed", 0, card.message.clone()),
            "installing" => ("installing", card.pct, String::new()),
            "accepted" if unasked => ("installing", card.pct, UNLOCK.into()),
            "accepted" | "downloading" => ("installing", card.pct, if away { WAITING.into() } else { String::new() }),
            _ if card.build == "building" => ("building", card.build_pct, card.build_message.clone()),
            _ => ("ready", 0, card.summary.clone()),
        };
        let turned = cur.state != state || cur.pct != pct || cur.summary != summary;
        cur.state = state.into();
        cur.pct = pct;
        cur.summary = summary;
        cur.accepted = card.going();
        if write {
            cur.persist();
        }
        self.offer_pub = Some(cur.compact_setting());
        turned
    }

    /// `offer_status` for the card: of a pulled one, the phone's part.
    pub(crate) fn say_card(&mut self) {
        let Some(cur) = self.staged_offer.as_ref() else { return };
        let said = match &cur.pull {
            Some(c) => status(&cur.offer_id, &c.phase, c.pct, &c.message, Some(c.gen)),
            None if cur.raw_kind == "os_full" && (self.os_install.is_some() || self.os_restart_waits()) => return self.say_os_install(),
            None => status(&cur.offer_id, &cur.state, cur.pct, &cur.summary, cur.listed),
        };
        self.send_json(said);
    }

    /// A session is up: the Mac hears what ended here and where the card is, and the pull goes on
    /// from where its file ends.
    pub(crate) fn pull_session(&mut self) {
        for d in read_done(&self.pull.files.done) {
            let state = d["state"].as_str().unwrap_or("");
            let said = status(d["offer_id"].as_str().unwrap_or(""), state, if state == "installed" { 100 } else { 0 }, d["message"].as_str().unwrap_or(""), Some(gen(&d)));
            self.send_json(said);
        }
        if self.staged_offer.as_ref().is_some_and(|o| o.pull.is_some()) {
            self.show_card(true);
            self.say_card();
            self.step_pull(Instant::now());
        }
    }

    /// Home → Agent `offer_accept` of a pulled card: it is pulled once the Mac has it built.
    pub(crate) fn accept_pull(&mut self) {
        let Some(cur) = self.staged_offer.as_mut() else { return };
        let Some(card) = cur.pull.as_mut().filter(|c| !c.going()) else { return };
        // (nothing to pull when the Mac's build failed or its blob is not for this phone: it fails again)
        card.set("accepted", 0, "");
        card.settle();
        println!("agent: accept_offer {} ({}, pulled)", cur.offer_id, cur.raw_kind);
        let accept = json!({"t": "accept_offer", "offer_id": cur.offer_id, "kind": cur.raw_kind, "target_name": cur.target_name});
        self.send_json(accept);
        self.show_card(true);
        self.say_card();
        self.step_pull(Instant::now());
    }

    /// Home → Agent `offer_accept` of a card a Mac pushed, while no session is up: nobody hears the
    /// yes now, so the card waits for the connection (not "Installing…", which nothing is) and the
    /// yes is said once a session is up (`accept_waiting`).
    pub(crate) fn accept_later(&mut self) {
        let Some(cur) = self.staged_offer.as_mut() else { return };
        cur.accepted = true;
        cur.as_try = false;
        cur.state = "installing".into();
        cur.pct = 0;
        cur.summary = WAITING.into();
        // (a failure the Mac has not heard of is over: the owner asked again)
        cur.tell_failed = false;
        cur.persist();
        println!("agent: accept_offer {} ({}): waits for the connection", cur.offer_id, cur.raw_kind);
        self.offer_pub = Some(cur.compact_setting());
    }

    /// A session is up: the yes the owner gave while there was none is said now. True when it was.
    pub(crate) fn accept_waiting(&mut self) -> bool {
        if self.session.is_none() {
            return false;
        }
        let Some(cur) = self.staged_offer.as_mut().filter(|o| o.waits_for_link()) else { return false };
        cur.summary.clear();
        cur.persist();
        println!("agent: accept_offer {} ({}), now that the connection is back", cur.offer_id, cur.raw_kind);
        let accept = json!({"t": "accept_offer", "offer_id": cur.offer_id, "kind": cur.raw_kind, "target_name": cur.target_name});
        let said = json!({"t": "offer_status", "offer_id": cur.offer_id, "state": "installing", "pct": 0});
        self.offer_pub = Some(cur.compact_setting());
        self.send_json(accept);
        self.send_json(said);
        true
    }

    /// On every pass of the loop, and whenever something of the card changed: an accepted card
    /// with a blob is pulled, and installed once it is all here.
    pub(crate) fn step_pull(&mut self, now: Instant) {
        // (one begun is not pulled again: the runtime says how it went)
        if self.staged_offer.as_ref().is_some_and(|o| o.pull.as_ref().is_some_and(|c| c.applying.is_some())) {
            return self.settle_applying();
        }
        let Some((sha, size, overlay, key)) = self.staged_offer.as_ref().and_then(|o| {
            let card = o.pull.as_ref().filter(|c| c.going())?;
            Some((card.sha256().map(String::from), card.size(), o.raw_kind == "os_overlay", !card.pubkey.is_empty()))
        }) else {
            // (none accepted)
            self.pull.transfer = None;
            return;
        };
        // (the owner is asked about the Mac's key once they tapped Install, while the Mac still
        // builds, if the Mac has said its key by then)
        if overlay && (sha.is_some() || key) && !self.pull_enrolled(now) {
            return;
        }
        let Some(sha) = sha else {
            // (the Mac has not built it yet)
            self.pull.transfer = None;
            return;
        };
        if self.pull.transfer.as_ref().is_none_or(|t| t.sha256 != sha) {
            self.pull.transfer = Some(Transfer::open(self.pull.files.partial(&sha), &sha, size));
        }
        if self.session.is_none() {
            return self.pause_pull();
        }
        let Some(t) = self.pull.transfer.as_mut() else { return };
        if t.whole() {
            return self.finish_pull();
        }
        let need = t.ask(now);
        let pct = pct(t.have, t.size);
        if let Some(need) = need {
            self.send_json(need);
        }
        self.downloading(pct);
    }

    /// The card says how far it came, and the Mac hears each new percent.
    fn downloading(&mut self, pct: u8) {
        let Some(card) = self.staged_offer.as_mut().and_then(|o| o.pull.as_mut()) else { return };
        let turned = card.phase != "downloading";
        let moved = turned || card.pct != pct;
        card.set("downloading", pct, "");
        // (back from a pause, the card no longer waits)
        let back = self.staged_offer.as_ref().is_some_and(|o| o.summary == WAITING);
        if moved || back {
            self.show_card(turned || back);
        }
        if moved {
            self.say_card();
        }
    }

    /// The link went: the pull waits for the Mac where it is, and the card says so.
    pub(crate) fn pause_pull(&mut self) {
        if let Some(t) = self.pull.transfer.as_mut() {
            t.heard = None;
        }
        if self.staged_offer.as_ref().is_some_and(|o| o.pull.as_ref().is_some_and(|c| matches!(c.phase.as_str(), "accepted" | "downloading")) && o.summary != WAITING) {
            self.show_card(true);
        }
    }

    /// An overlay is only applied with the Mac's key enrolled: the owner is asked (Trusted UI, as
    /// `overlay_enroll`) and the answer waited for. A phone that cannot ask now (locked, asleep,
    /// showing something else) is not a refusal: it is asked again until it can. False while the
    /// key is not enrolled.
    fn pull_enrolled(&mut self, now: Instant) -> bool {
        if self.pull.transfer.is_some() {
            return true;
        }
        match self.pull.approval {
            Approval::Given => return true,
            Approval::Asked(since, last) => {
                if now.saturating_duration_since(last) < crate::OVERLAY_ENROLL_POLL_EVERY {
                    return false;
                }
                self.pull.approval = Approval::Asked(since, now);
            }
            Approval::Later(at) if now < at => return false,
            Approval::Later(_) | Approval::Unknown => {}
        }
        if self.overlay_status().0 {
            let unasked = matches!(self.pull.approval, Approval::Later(_));
            self.pull.approval = Approval::Given;
            if unasked {
                self.show_card(true);
            }
            return true;
        }
        if let Approval::Asked(since, _) = self.pull.approval {
            if now.saturating_duration_since(since) >= crate::OVERLAY_ENROLL_POLL_TIMEOUT {
                println!("agent: the Mac's overlay key was not approved");
                self.pull_failed(NOT_APPROVED);
            }
            return false;
        }
        let Some(cur) = self.staged_offer.as_ref() else { return false };
        let pubkey = cur.pull.as_ref().map(|c| c.pubkey.clone()).unwrap_or_default();
        let mac = cur.mac_name.replace(['\n', '\r'], " ");
        let answer = if pubkey.len() == 130 && pubkey.bytes().all(|b| b.is_ascii_hexdigit()) {
            crate::in_words((self.sys_hook)(&format!("overlay enroll {pubkey} {mac}")).trim())
        } else {
            "error invalid public key".into()
        };
        let unasked = matches!(self.pull.approval, Approval::Later(_));
        if answer.starts_with("ok") {
            println!("agent: overlay enroll ({mac}) for a pulled overlay -> {answer}");
            self.pull.approval = Approval::Asked(now, now);
            if unasked {
                self.show_card(true);
            }
        } else if answer.contains("locked") || answer.contains("busy") {
            // (runtime/open/trusted_ui.rs `request_overlay_enroll`: nobody was asked)
            if !unasked {
                println!("agent: overlay enroll ({mac}) for a pulled overlay -> {answer}: asked again once the phone can");
            }
            self.pull.approval = Approval::Later(now + ASK_AGAIN);
            if !unasked {
                self.show_card(true);
            }
        } else {
            println!("agent: overlay enroll ({mac}) for a pulled overlay -> {answer}");
            self.pull_failed(NOT_APPROVED);
        }
        false
    }

    /// `0x36`: a piece of the blob on its way.
    pub(crate) fn blob_piece(&mut self, body: &[u8]) {
        let now = Instant::now();
        let Some(t) = self.pull.transfer.as_mut() else { return };
        match t.piece(body, now) {
            Ok(true) => self.step_pull(now),
            Ok(false) => {}
            Err(e) => self.pull_failed(&plain(&format!("The phone could not keep it: {e}"))),
        }
    }

    /// `blob_missing`: the Mac no longer has what the card pulls.
    pub(crate) fn receive_blob_missing(&mut self, v: &Value) {
        let ours = self.staged_offer.as_ref().and_then(|o| o.pull.as_ref().filter(|c| c.going())?.sha256()).is_some_and(|s| v["sha256"] == s);
        if ours {
            self.pull_failed(GONE);
        }
    }

    /// All of it is here: checked, then installed as a pushed one is (`install_program`,
    /// `apply_overlay`). Installed, it goes from Home into the done list; failed, it stays for
    /// another try.
    fn finish_pull(&mut self) {
        let Some(t) = self.pull.transfer.take() else { return };
        if !t.sound() {
            let _ = std::fs::remove_file(&t.path);
            return self.pull_failed(DAMAGED);
        }
        let Some(cur) = self.staged_offer.as_mut() else { return };
        let Some(card) = cur.pull.as_mut() else { return };
        card.set("installing", 92, "");
        let blob = card.blob.clone().unwrap_or_default();
        if cur.raw_kind == "os_overlay" {
            // (kept before it is applied: the apply may end this Agent, `settle_applying`)
            card.applying = Some((blob["name"].as_str().unwrap_or("").trim().into(), blob["seq"].as_u64().unwrap_or(0)));
        }
        let gen = card.gen;
        let offer = cur.clone();
        self.show_card(true);
        self.say_card();
        let answer = if offer.raw_kind == "os_overlay" { self.apply_pulled_overlay(&offer, &blob, &t.path) } else { self.install_pulled_app(&offer, &blob, &t.path) };
        let _ = std::fs::remove_file(&t.path);
        println!("agent: pulled {} {} -> {answer}", offer.raw_kind, offer.offer_id);
        if answer.starts_with("ok") {
            self.clear_staged_offer();
            self.remember_done(&offer.offer_id, "installed", "", gen);
            self.poll_twin(true);
        } else {
            let why = plain(answer.strip_prefix("error ").unwrap_or(&answer));
            self.pull_failed(&why);
        }
        self.dirty = true;
    }

    fn install_pulled_app(&mut self, offer: &crate::StagedOffer, blob: &Value, path: &str) -> String {
        let name = offer.target_name.as_str();
        if !crate::secure_name(name) {
            return "error bad name".into();
        }
        let wire = match std::fs::read(path) {
            Ok(w) => w,
            Err(e) => return format!("error {e}"),
        };
        let bytes = blob["bytes"].as_u64().map_or(wire.len(), |b| b as usize);
        let deflate = blob["encoding"] == "deflate";
        // (not compressed, the bytes pulled are the program)
        let raw = blob["raw_sha256"].as_str().or(blob["sha256"].as_str().filter(|_| !deflate)).unwrap_or("");
        let (answer, package) = self.install_program(name, &offer.title, &wire, deflate, bytes, raw);
        self.installed_program(name, &offer.title, &answer, package);
        answer
    }

    fn apply_pulled_overlay(&mut self, offer: &crate::StagedOffer, blob: &Value, path: &str) -> String {
        let word = |k: &str| blob[k].as_str().unwrap_or("").trim().to_string();
        let (name, arch, base, sig) = (word("name"), word("arch"), word("base"), word("sig"));
        let seq = blob["seq"].as_u64().unwrap_or(0);
        if [&name, &arch, &base, &sig].iter().any(|w| w.is_empty() || !w.bytes().all(|b| b.is_ascii_graphic())) {
            return "error invalid overlay".into();
        }
        if let Err(e) = std::fs::rename(path, &self.overlay_stage_path) {
            return format!("error {e}");
        }
        let answer = self.apply_overlay(&name, &arch, &base, seq, &word("sha256"), &sig);
        if answer.starts_with("ok") {
            self.overlay_applied(&name, &offer.title, seq);
            self.status = format!("{} is installed", offer.title);
        } else {
            let _ = std::fs::remove_file(&self.overlay_stage_path);
            self.status = format!("Could not install {}", offer.title);
        }
        answer
    }

    /// At start: what the Agent before was installing when it ended. An overlay whose apply was
    /// begun is settled by what the runtime runs; an item whose bytes are all here is installed
    /// again from them (installing the same app twice does no harm). Anything else is pulled on
    /// from where its file ends, at the next session.
    pub(crate) fn settle_installing(&mut self) {
        let Some(cur) = self.staged_offer.as_ref() else { return };
        let Some(card) = cur.pull.as_ref().filter(|c| c.phase == "installing") else { return };
        if card.applying.is_some() {
            return self.settle_applying();
        }
        let Some(sha) = card.sha256() else { return };
        let t = Transfer::open(self.pull.files.partial(sha), sha, card.size());
        if t.whole() && card.again {
            // (the last start installing it ended too)
            let _ = std::fs::remove_file(&t.path);
            return self.pull_failed(INTERRUPTED);
        }
        if t.whole() {
            println!("agent: pulled {} {}: installing again from what came", cur.raw_kind, cur.offer_id);
            if let Some(cur) = self.staged_offer.as_mut() {
                if let Some(card) = cur.pull.as_mut() { card.again = true; }
                cur.persist();
            }
            self.pull.transfer = Some(t);
            self.finish_pull();
        }
    }

    /// An overlay's `overlay apply` was begun and its answer not heard: installed when the runtime
    /// runs that name at that seq (as if the answer were "ok"), else failed.
    pub(crate) fn settle_applying(&mut self) {
        let Some(cur) = self.staged_offer.clone() else { return };
        let Some((card, (name, seq))) = cur.pull.as_ref().and_then(|c| Some((c, c.applying.clone()?))) else { return };
        let _ = std::fs::remove_file(&self.overlay_stage_path);
        if overlay_runs(&(self.sys_hook)("overlay status"), &name, seq) {
            println!("agent: pulled overlay {}: {name} {seq} runs", cur.offer_id);
            self.overlay_applied(&name, &cur.title, seq);
            self.status = format!("{} is installed", cur.title);
            self.clear_staged_offer();
            self.remember_done(&cur.offer_id, "installed", "", card.gen);
            self.dirty = true;
        } else {
            println!("agent: pulled overlay {}: {name} {seq} does not run", cur.offer_id);
            self.pull_failed(INTERRUPTED);
        }
    }

    /// The card's item failed here: the card says why, and stays for another try.
    fn pull_failed(&mut self, why: &str) {
        self.drop_pull();
        let Some(card) = self.staged_offer.as_mut().and_then(|o| o.pull.as_mut()) else { return };
        card.set("failed", 0, why);
        violet::faceplate::feel::haptic("error");
        self.show_card(true);
        self.say_card();
    }

    /// What was on its way of the card stops, and its bytes go.
    pub(crate) fn drop_pull(&mut self) {
        self.pull.transfer = None;
        self.pull.approval = Approval::Unknown;
        if let Some(sha) = self.staged_offer.as_ref().and_then(|o| o.pull.as_ref()?.sha256()) {
            let _ = std::fs::remove_file(self.pull.files.partial(sha));
        }
    }

    /// At start: a partial file no card names (its card was replaced or lost while the Agent was
    /// down) is deleted, or up to 16 MiB of it would stay for good.
    pub(crate) fn sweep_pulls(&mut self) {
        let kept = self.staged_offer.as_ref().and_then(|o| o.pull.as_ref()?.sha256()).map(|sha| self.pull.files.partial(sha));
        let prefix = std::path::Path::new(&self.pull.files.prefix);
        let (Some(dir), Some(start)) = (prefix.parent(), prefix.file_name().and_then(|n| n.to_str())) else { return };
        for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let path = entry.path().display().to_string();
            if entry.file_name().to_str().is_some_and(|n| n.starts_with(start)) && kept.as_deref() != Some(path.as_str()) {
                println!("agent: {path}: a blob no card pulls");
                let _ = std::fs::remove_file(&path);
            }
        }
    }

    /// An item ended here: kept, and said, until the Mac no longer lists it (or lists it sent again,
    /// with a gen higher than `gen`).
    pub(crate) fn remember_done(&mut self, offer_id: &str, state: &str, message: &str, gen: u64) {
        let mut done = read_done(&self.pull.files.done);
        done.retain(|d| d["offer_id"] != offer_id);
        done.push(json!({"offer_id": offer_id, "state": state, "message": message, "gen": gen}));
        let over = done.len().saturating_sub(DONE_KEPT);
        done.drain(..over);
        write_done(&self.pull.files.done, &done);
        self.send_json(status(offer_id, state, if state == "installed" { 100 } else { 0 }, message, Some(gen)));
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::Receiver;
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use serde_json::{json, Value};

    use super::*;
    use crate::tests::{connected_agent, drain_json, paired_sessions};
    use crate::{link, Agent};

    /// What the Mac sends of a blob in one `0x36` record (`AgentModel.bulkPiece - 16` there).
    const PIECE: usize = 48 << 10;

    fn blob_of(data: &[u8]) -> (String, Value) {
        let sha = secure::hex(&secure::sha256(&[data]));
        (sha.clone(), json!({"sha256": sha, "size": data.len()}))
    }

    fn item(id: &str, kind: &str, blob: Option<Value>) -> Value {
        let build = if blob.is_some() { "ready" } else { "building" };
        json!({"offer_id": id, "kind": kind, "target_name": "dots", "title": "Dots", "summary": "Little dots", "revision": 1,
            "build": build, "pct": 40, "message": "Your Mac is building it", "blob": blob})
    }

    fn list(items: &[Value]) -> Value {
        json!({"t": "offer_list", "mac_name": "Studio Mac", "items": items})
    }

    fn piece(sha: &str, offset: u64, bytes: &[u8]) -> Vec<u8> {
        let mut r = vec![0x36];
        r.extend_from_slice(&secure::unhex(&sha[..16]).unwrap());
        r.extend_from_slice(&offset.to_le_bytes());
        r.extend_from_slice(bytes);
        r
    }

    fn needs(said: &[Value]) -> Vec<(u64, u64)> {
        said.iter().filter(|m| m["t"] == "blob_need").map(|m| (m["offset"].as_u64().unwrap(), m["len"].as_u64().unwrap())).collect()
    }

    fn states(said: &[Value], id: &str) -> Vec<String> {
        said.iter().filter(|m| m["t"] == "offer_status" && m["offer_id"] == id).map(|m| m["state"].as_str().unwrap().to_string()).collect()
    }

    /// The Mac answering every `blob_need` from `data`, until nothing more is asked; all the phone said.
    fn serve(a: &mut Agent, rx: &Receiver<Vec<u8>>, mac_s: &mut secure::Session, data: &[u8], sha: &str) -> Vec<Value> {
        let mut all = vec![];
        loop {
            let said = drain_json(rx, mac_s);
            let asked = needs(&said);
            all.extend(said);
            if asked.is_empty() {
                return all;
            }
            for (at, len) in asked {
                let end = (at + len) as usize;
                for (i, part) in data[at as usize..end].chunks(PIECE).enumerate() {
                    a.on_record(&piece(sha, at + (i * PIECE) as u64, part));
                }
            }
        }
    }

    fn have(a: &Agent) -> u64 {
        a.pull.transfer.as_ref().map_or(0, |t| t.have)
    }

    fn card(a: &Agent) -> &Card {
        a.staged_offer.as_ref().unwrap().pull.as_ref().unwrap()
    }

    /// Bytes that do not compress.
    fn data(n: usize) -> Vec<u8> {
        let mut x = 0x2545_f491_4f6c_dd1du64;
        (0..n).map(|_| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x as u8 }).collect()
    }

    /// A phone whose runtime installs what it is given: the commands, and the bytes `install` found.
    fn installing(a: &mut Agent) -> (Arc<Mutex<Vec<String>>>, Arc<Mutex<Vec<u8>>>) {
        let (cmds, got) = (Arc::new(Mutex::new(vec![])), Arc::new(Mutex::new(vec![])));
        let (c, g, stage) = (cmds.clone(), got.clone(), a.pull.files.app_stage.clone());
        a.sys_hook = Box::new(move |cmd| {
            c.lock().unwrap().push(cmd.to_string());
            if cmd.starts_with("install ") {
                *g.lock().unwrap() = std::fs::read(&stage).unwrap_or_default();
                "ok\n".into()
            } else {
                "error unexpected\n".into()
            }
        });
        (cmds, got)
    }

    #[test]
    fn the_card_follows_the_list_and_keeps_the_phones_part() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        // Building: Home shows the Mac's build, the Mac hears the phone's "ready".
        a.on_json(list(&[item("A1", "app", None)]));
        assert_eq!(a.offer_pub.as_deref(), Some("app|building|40|Dots"));
        assert_eq!(a.staged_offer.as_ref().unwrap().mac_name, "Studio Mac");
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "A1"), ["ready"]);
        // The owner accepts before it is built: the phone waits for the list that brings the blob.
        a.handle_agent_cmd("offer_accept");
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "accept_offer" && m["offer_id"] == "A1"));
        assert_eq!(states(&said, "A1"), ["accepted"]);
        assert_eq!(a.offer_pub.as_deref(), Some("app|installing|0|Dots"));
        assert!(needs(&said).is_empty());
        // The same item again, still building: the phone's part stays.
        a.on_json(list(&[item("A1", "app", None)]));
        assert_eq!(card(&a).phase, "accepted");
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "A1"), ["accepted"]);
        // Built: it is pulled at once.
        let bytes = data(1000);
        let (_, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        let said = drain_json(&rx, &mut mac_s);
        assert_eq!(needs(&said), [(0, 1000)]);
        assert_eq!(card(&a).phase, "downloading");
        assert_eq!(a.offer_pub.as_deref(), Some("app|installing|5|Dots"));
    }

    #[test]
    fn another_item_replaces_the_card_and_stops_its_download() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(600 << 10);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..PIECE]));
        let partial = a.pull.files.partial(&sha);
        assert_eq!(std::fs::metadata(&partial).unwrap().len(), PIECE as u64);
        let _ = drain_json(&rx, &mut mac_s);

        a.on_json(list(&[item("B2", "os_overlay", None)]));
        let cur = a.staged_offer.as_ref().unwrap();
        assert_eq!((cur.offer_id.as_str(), cur.kind.as_str(), cur.accepted), ("B2", "os", false));
        assert!(a.pull.transfer.is_none());
        assert!(!std::path::Path::new(&partial).exists());
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "B2"), ["ready"]);
        // (late pieces of the one before go nowhere)
        a.on_record(&piece(&sha, PIECE as u64, &bytes[PIECE..2 * PIECE]));
        assert!(!std::path::Path::new(&partial).exists());
    }

    #[test]
    fn an_empty_list_clears_the_card_unless_it_is_being_installed() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (_, blob) = blob_of(&data(10));
        a.on_json(list(&[item("A1", "app", Some(blob.clone()))]));
        a.on_json(list(&[]));
        assert!(a.staged_offer.is_none());
        assert_eq!(a.offer_pub.as_deref(), Some("-"));
        // Its bytes are all here and it is being installed: it finishes.
        a.on_json(list(&[item("A2", "app", Some(blob))]));
        a.staged_offer.as_mut().unwrap().pull.as_mut().unwrap().set("installing", 92, "");
        a.on_json(list(&[]));
        assert_eq!(a.staged_offer.as_ref().unwrap().offer_id, "A2");
        // A whole system's card waits for its own way (os_install.rs), not for the list.
        let (mut b, _rx, _mac_s, _, _, _) = connected_agent();
        b.on_json(list(&[json!({"offer_id": "S1", "kind": "os_full", "title": "System", "build": "ready"})]));
        b.staged_offer.as_mut().unwrap().state = "restart_ready".into();
        b.on_json(list(&[]));
        assert_eq!(b.staged_offer.as_ref().unwrap().offer_id, "S1");
        b.staged_offer.as_mut().unwrap().state = "ready".into();
        b.on_json(list(&[]));
        assert!(b.staged_offer.is_none());
        let _ = drain_json(&rx, &mut mac_s);
    }

    #[test]
    fn an_app_is_pulled_in_windows_and_installed_by_the_same_steps_as_a_pushed_one() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (cmds, got) = installing(&mut a);
        let program = data(700 << 10);
        let wire = miniz_oxide::deflate::compress_to_vec(&program, 6);
        let (sha, mut blob) = blob_of(&wire);
        blob["encoding"] = "deflate".into();
        blob["bytes"] = program.len().into();
        blob["raw_sha256"] = secure::hex(&secure::sha256(&[&program])).into();
        assert!(wire.len() as u64 > WINDOW, "more than one window");
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        let _ = drain_json(&rx, &mut mac_s);
        a.handle_agent_cmd("offer_accept");
        let said = serve(&mut a, &rx, &mut mac_s, &wire, &sha);
        let asked = needs(&said);
        assert_eq!(asked[0], (0, WINDOW.min(wire.len() as u64)));
        for w in asked.windows(2) {
            assert_eq!(w[1].0, w[0].0 + w[0].1, "each window starts where the last one ended");
        }
        assert!(asked.iter().all(|&(_, len)| len <= WINDOW));
        let st = states(&said, "A1");
        assert_eq!(st.first().map(String::as_str), Some("accepted"));
        assert!(st.contains(&"downloading".to_string()));
        assert_eq!(&st[st.len() - 2..], ["installing", "installed"]);
        // VZ1: the length, then the DEFLATE as it came
        let stored = got.lock().unwrap().clone();
        assert_eq!(&stored[..4], b"VZ1\0");
        assert_eq!(&stored[8..], &wire[..]);
        assert!(cmds.lock().unwrap().iter().any(|c| c == "install dots Dots"));
        assert!(a.staged_offer.is_none());
        assert!(!std::path::Path::new(&a.pull.files.partial(&sha)).exists());
        assert_eq!(a.built, Some(("dots".into(), "Dots".into())));
        let done = read_done(&a.pull.files.done);
        assert_eq!(done, [json!({"offer_id": "A1", "state": "installed", "message": "", "gen": 0})]);
    }

    #[test]
    fn pieces_not_the_next_ones_of_this_blob_are_left_out_and_a_quiet_mac_is_asked_again() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        assert_eq!(needs(&drain_json(&rx, &mut mac_s)), [(0, 1000)]);
        let other = "f".repeat(64);
        a.on_record(&piece(&other, 0, &bytes[..100]));
        a.on_record(&piece(&sha, 100, &bytes[100..200]));
        assert_eq!(have(&a), 0);
        a.on_record(&piece(&sha, 0, &bytes[..100]));
        a.on_record(&piece(&sha, 0, &bytes[..100]));
        assert_eq!(have(&a), 100);
        // (nor one that would run past the blob's end)
        a.on_record(&piece(&sha, 100, &[bytes[100..].to_vec(), vec![0; 1]].concat()));
        assert_eq!(have(&a), 100);
        // (nothing more is asked while the window comes)
        a.step_pull(Instant::now() + Duration::from_secs(14));
        assert!(needs(&drain_json(&rx, &mut mac_s)).is_empty());
        a.step_pull(Instant::now() + QUIET + Duration::from_secs(1));
        assert_eq!(needs(&drain_json(&rx, &mut mac_s)), [(100, 900)]);
    }

    #[test]
    fn a_lost_link_pauses_the_pull_and_the_next_hello_goes_on_from_the_file() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "os_overlay", Some(blob))]));
        a.pull.transfer = Some(Transfer::open(a.pull.files.partial(&sha), &sha, 1000)); // (enrolled)
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..400]));
        let shown = a.offer_pub.clone();
        assert_eq!(shown.as_deref(), Some("os|installing|39|Dots"));
        let _ = drain_json(&rx, &mut mac_s);

        a.on_net(link::Net::PeerDown);
        let cur = a.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.summary.as_str(), card(&a).phase.as_str()), ("installing", WAITING, "downloading"));
        assert_eq!(a.offer_pub, shown, "the same pct");
        a.step_pull(Instant::now());
        assert_eq!(a.staged_offer.as_ref().unwrap().summary, WAITING);

        let (phone_s, mut mac_s, _, _) = paired_sessions();
        a.session = Some(phone_s);
        a.pull_session();
        let said = drain_json(&rx, &mut mac_s);
        assert_eq!(needs(&said), [(400, 600)]);
        assert_eq!(states(&said, "A1"), ["downloading"]);
        assert_eq!(a.staged_offer.as_ref().unwrap().summary, "");
    }

    #[test]
    fn a_new_agent_keeps_an_accepted_card_and_goes_on_at_the_next_session() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..300]));
        let _ = drain_json(&rx, &mut mac_s);
        let kept = crate::StagedOffer::from_json(&a.staged_offer.as_ref().unwrap().to_json(), "").unwrap();
        let files = Files { done: a.pull.files.done.clone(), prefix: a.pull.files.prefix.clone(), app_stage: a.pull.files.app_stage.clone() };
        drop(a);

        let mut b = crate::test_agent();
        b.pull = Pulls::new(files);
        b.hydrate_offer(Some(kept));
        b.os_start();
        let cur = b.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), card(&b).phase.as_str()), ("installing", "downloading"));
        b.step_pull(Instant::now());
        assert_eq!(b.staged_offer.as_ref().unwrap().summary, WAITING);

        let (mut c, rx, mut mac_s, _, _, _) = connected_agent();
        c.pull = std::mem::replace(&mut b.pull, Pulls::new(Files::test()));
        c.staged_offer = b.staged_offer.take();
        let (cmds, _) = installing(&mut c);
        c.pull_session();
        let said = serve(&mut c, &rx, &mut mac_s, &bytes, &sha);
        assert_eq!(needs(&said)[0], (300, 700));
        assert!(c.staged_offer.is_none(), "installed");
        assert!(cmds.lock().unwrap().iter().any(|c| c == "install dots Dots"));
    }

    #[test]
    fn a_damaged_blob_fails_and_another_try_pulls_it_again() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        let mut wrong = bytes.clone();
        wrong[500] ^= 1;
        let said = serve(&mut a, &rx, &mut mac_s, &wrong, &sha);
        assert_eq!(states(&said, "A1").last().map(String::as_str), Some("failed"));
        assert!(said.iter().any(|m| m["t"] == "offer_status" && m["message"] == DAMAGED));
        assert_eq!(a.staged_offer.as_ref().unwrap().summary, DAMAGED);
        assert_eq!(a.offer_pub.as_deref(), Some("app|failed|0|Dots"));
        assert!(!std::path::Path::new(&a.pull.files.partial(&sha)).exists());
        // the owner tries again: from the start
        a.handle_agent_cmd("offer_accept");
        assert_eq!(needs(&drain_json(&rx, &mut mac_s)), [(0, 1000)]);
    }

    #[test]
    fn a_blob_the_mac_no_longer_has_fails_the_card() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (sha, blob) = blob_of(&data(1000));
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.on_json(json!({"t": "blob_missing", "sha256": sha}));
        assert_eq!(card(&a).phase, "ready", "not asked for: nothing failed");
        a.handle_agent_cmd("offer_accept");
        let _ = drain_json(&rx, &mut mac_s);
        a.on_json(json!({"t": "blob_missing", "sha256": "e".repeat(64)}));
        assert_eq!(card(&a).phase, "downloading");
        a.on_json(json!({"t": "blob_missing", "sha256": sha}));
        assert_eq!((card(&a).phase.as_str(), a.staged_offer.as_ref().unwrap().summary.as_str()), ("failed", GONE));
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "A1"), ["failed"]);
    }

    #[test]
    fn dismissing_deletes_what_came_and_the_done_list_says_it_until_the_mac_heard() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob.clone()))]));
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..300]));
        let partial = a.pull.files.partial(&sha);
        assert!(std::path::Path::new(&partial).exists());
        let _ = drain_json(&rx, &mut mac_s);
        a.handle_agent_cmd("offer_dismiss");
        assert!(a.staged_offer.is_none());
        assert!(!std::path::Path::new(&partial).exists());
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "dismiss_offer" && m["offer_id"] == "A1"));
        assert_eq!(states(&said, "A1"), ["dismissed"]);

        // The Mac still lists it (it had not heard): the card is not put back, and each hello says it.
        a.on_json(list(&[item("A1", "app", Some(blob.clone()))]));
        assert!(a.staged_offer.is_none());
        a.pull_session();
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "A1"), ["dismissed"]);
        // It no longer lists it: the entry goes.
        a.on_json(list(&[]));
        assert!(read_done(&a.pull.files.done).is_empty());
        a.pull_session();
        assert!(states(&drain_json(&rx, &mut mac_s), "A1").is_empty());

        // At most eight are kept, the oldest dropped first.
        for n in 0..10 {
            a.remember_done(&format!("D{n}"), "installed", "", 0);
        }
        let done = read_done(&a.pull.files.done);
        assert_eq!(done.len(), 8);
        assert_eq!(done[0]["offer_id"], "D2");
    }

    #[test]
    fn a_higher_gen_starts_the_card_over_and_brings_back_what_ended_here() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        let sent = |n: u64| {
            let mut i = item("A1", "app", Some(blob.clone()));
            i["gen"] = n.into();
            i
        };
        a.on_json(list(&[sent(1)]));
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..300]));
        let partial = a.pull.files.partial(&sha);
        assert!(std::path::Path::new(&partial).exists());
        let _ = drain_json(&rx, &mut mac_s);
        // The same gen again: the phone's part stays.
        a.on_json(list(&[sent(1)]));
        assert_eq!((card(&a).phase.as_str(), have(&a)), ("downloading", 300));
        let _ = drain_json(&rx, &mut mac_s);
        // Sent again on the Mac: ready, nothing on its way, the partial file gone.
        a.on_json(list(&[sent(2)]));
        assert_eq!((card(&a).phase.as_str(), card(&a).pct, card(&a).message.as_str(), card(&a).gen), ("ready", 0, "", 2));
        assert!(a.pull.transfer.is_none());
        assert!(!std::path::Path::new(&partial).exists());
        assert_eq!(a.offer_pub.as_deref(), Some("app|ready|0|Dots"));
        let said = drain_json(&rx, &mut mac_s);
        assert_eq!(states(&said, "A1"), ["ready"]);
        assert!(needs(&said).is_empty());

        // Dismissed at gen 2: the done list keeps the gen, and the same gen does not bring it back ...
        a.handle_agent_cmd("offer_dismiss");
        assert_eq!(read_done(&a.pull.files.done), [json!({"offer_id": "A1", "state": "dismissed", "message": "", "gen": 2})]);
        a.on_json(list(&[sent(2)]));
        assert!(a.staged_offer.is_none());
        a.on_json(list(&[sent(1)]));
        assert!(a.staged_offer.is_none());
        let _ = drain_json(&rx, &mut mac_s);
        // ... a higher one does, and the entry goes (the Mac is not told "dismissed" again).
        a.on_json(list(&[sent(3)]));
        assert_eq!((card(&a).phase.as_str(), card(&a).gen), ("ready", 3));
        assert!(read_done(&a.pull.files.done).is_empty());
        a.pull_session();
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "A1"), ["ready", "ready"]);
    }

    #[test]
    fn a_card_failed_only_by_the_macs_build_is_ready_again_once_it_builds() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let failed = |id: &str| {
            let mut i = item(id, "os_overlay", None);
            i["build"] = "failed".into();
            i["message"] = "It did not compile".into();
            i
        };
        a.on_json(list(&[failed("O1")]));
        assert_eq!((card(&a).phase.as_str(), card(&a).message.as_str(), card(&a).by_build), ("failed", "It did not compile", true));
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "O1"), ["failed"]);
        // Accepting it fails again at once.
        a.handle_agent_cmd("offer_accept");
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "O1"), ["failed"]);
        // The Mac builds it again (same gen): ready.
        a.on_json(list(&[item("O1", "os_overlay", None)]));
        assert_eq!((card(&a).phase.as_str(), card(&a).message.as_str(), card(&a).by_build), ("ready", "", false));
        assert_eq!(a.offer_pub.as_deref(), Some("os|building|40|Dots"));
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "O1"), ["ready"]);

        // A card that failed here stays failed whatever the Mac's build does.
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob.clone()))]));
        a.handle_agent_cmd("offer_accept");
        let mut wrong = bytes.clone();
        wrong[0] ^= 1;
        let _ = serve(&mut a, &rx, &mut mac_s, &wrong, &sha);
        assert_eq!(card(&a).message, DAMAGED);
        let mut f = failed("A1");
        f["kind"] = "app".into();
        a.on_json(list(&[f]));
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        assert_eq!((card(&a).phase.as_str(), card(&a).message.as_str()), ("failed", DAMAGED));
    }

    #[test]
    fn a_blob_this_phone_cannot_take_fails_the_card_at_once_and_on_each_accept() {
        let ready = |id: &str, kind: &str, blob: Value| {
            let mut i = item(id, kind, Some(blob));
            if i["blob"].is_null() {
                i["build"] = "ready".into();
            }
            i
        };
        let sha = "a".repeat(64);
        for (kind, blob, why) in [
            ("app", json!({"sha256": sha, "size": (8u64 << 20) + 1}), TOO_LARGE),
            // (small on the wire, but more than the phone inflates)
            ("app", json!({"sha256": sha, "size": 1000, "encoding": "deflate", "bytes": (8u64 << 20) + 1}), TOO_LARGE),
            ("os_overlay", json!({"sha256": sha, "size": crate::MAX_OVERLAY_BYTES as u64 + 1}), TOO_LARGE),
            ("app", json!({"sha256": "A".repeat(64), "size": 10}), UNREADABLE),
            ("app", json!({"sha256": sha, "size": 0}), UNREADABLE),
            ("os_overlay", Value::Null, UNREADABLE),
        ] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            a.on_json(list(&[ready("A1", kind, blob.clone())]));
            assert_eq!((card(&a).phase.as_str(), a.staged_offer.as_ref().unwrap().summary.as_str()), ("failed", why), "{kind} {blob}");
            let said = drain_json(&rx, &mut mac_s);
            assert!(said.iter().any(|m| m["t"] == "offer_status" && m["state"] == "failed" && m["message"] == why));
            // the owner accepts it: it fails again, and nothing waits for bytes
            a.handle_agent_cmd("offer_accept");
            let said = drain_json(&rx, &mut mac_s);
            assert_eq!(states(&said, "A1"), ["failed"]);
            assert!(needs(&said).is_empty());
            assert_eq!(card(&a).phase, "failed");
            assert!(a.pull.transfer.is_none());
        }
        // Accepted while it built, then a blob it cannot take: failed, not waiting.
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        a.on_json(list(&[item("A1", "app", None)]));
        a.handle_agent_cmd("offer_accept");
        let _ = drain_json(&rx, &mut mac_s);
        a.on_json(list(&[ready("A1", "app", json!({"sha256": sha, "size": (8u64 << 20) + 1}))]));
        assert_eq!((card(&a).phase.as_str(), card(&a).message.as_str()), ("failed", TOO_LARGE));
        assert_eq!(a.offer_pub.as_deref(), Some("app|failed|0|Dots"));
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "A1"), ["failed"]);
    }

    /// An overlay's runtime: whether this Mac's key is enrolled, what enroll answers, and what was applied.
    fn overlay_phone(a: &mut Agent, enroll: &'static str) -> (Arc<Mutex<bool>>, Arc<Mutex<Vec<String>>>, Arc<Mutex<Vec<u8>>>) {
        overlay_phone_saying(a, Arc::new(Mutex::new(enroll)))
    }

    /// The same, with an answer to `overlay enroll` that can change (the phone is unlocked).
    fn overlay_phone_saying(a: &mut Agent, enroll: Arc<Mutex<&'static str>>) -> (Arc<Mutex<bool>>, Arc<Mutex<Vec<String>>>, Arc<Mutex<Vec<u8>>>) {
        let (enrolled, cmds, applied) = (Arc::new(Mutex::new(false)), Arc::new(Mutex::new(vec![])), Arc::new(Mutex::new(vec![])));
        let (e, c, g) = (enrolled.clone(), cmds.clone(), applied.clone());
        a.overlay_stage_path = format!("{}overlay", a.pull.files.prefix);
        let stage = a.overlay_stage_path.clone();
        a.sys_hook = Box::new(move |cmd| {
            c.lock().unwrap().push(cmd.to_string());
            if cmd == "overlay status" {
                format!("enrolled={} mac=Studio arch=aarch64 base={} probation=0 active=none rollbacks=0\n", *e.lock().unwrap() as u8, "1".repeat(64))
            } else if cmd.starts_with("overlay enroll ") {
                (*enroll.lock().unwrap()).into()
            } else if cmd.starts_with("overlay apply ") {
                *g.lock().unwrap() = std::fs::read(&stage).unwrap_or_default();
                "ok pid=42\n".into()
            } else {
                "ok\n".into()
            }
        });
        (enrolled, cmds, applied)
    }

    fn overlay_blob(elf: &[u8]) -> (String, Value) {
        let (sha, mut blob) = blob_of(elf);
        for (k, v) in [("name", json!("home")), ("arch", json!("aarch64")), ("base", json!("1".repeat(64))), ("seq", json!(7)), ("sig", json!("3".repeat(128))), ("pubkey", json!(format!("04{}", "c".repeat(128))))] {
            blob[k] = v;
        }
        (sha, blob)
    }

    #[test]
    fn an_overlay_is_enrolled_first_then_pulled_and_applied() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (enrolled, cmds, applied) = overlay_phone(&mut a, "ok consent_required\n");
        let elf = data(5000);
        let (sha, blob) = overlay_blob(&elf);
        a.on_json(list(&[item("O1", "os_overlay", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        assert!(cmds.lock().unwrap().iter().any(|c| *c == format!("overlay enroll 04{} Studio Mac", "c".repeat(128))));
        assert!(needs(&drain_json(&rx, &mut mac_s)).is_empty(), "nothing pulled before the owner approves");
        // the owner approves on the Trusted UI
        *enrolled.lock().unwrap() = true;
        a.step_pull(Instant::now() + crate::OVERLAY_ENROLL_POLL_EVERY);
        let said = serve(&mut a, &rx, &mut mac_s, &elf, &sha);
        assert_eq!(needs(&said)[0], (0, 5000));
        assert!(cmds.lock().unwrap().iter().any(|c| *c == format!("overlay apply home aarch64 {} 7 {sha} {}", "1".repeat(64), "3".repeat(128))));
        assert_eq!(*applied.lock().unwrap(), elf);
        assert_eq!(states(&said, "O1").last().map(String::as_str), Some("installed"));
        assert!(a.staged_offer.is_none());
        assert_eq!(cmds.lock().unwrap().iter().filter(|c| c.starts_with("overlay enroll")).count(), 1);
        let _ = std::fs::remove_file(&a.overlay_stage_path);
    }

    #[test]
    fn an_overlay_whose_key_the_owner_refuses_fails() {
        // The Mac's key is not one (it goes into a command of the runtime's: never asked about) ...
        let (_, blob) = overlay_blob(&data(100));
        for key in [format!("04{} x", "c".repeat(126)), "04cc".into(), format!("04{}", "g".repeat(128)), String::new()] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            let (_, cmds, applied) = overlay_phone(&mut a, "ok consent_required\n");
            let mut bad = blob.clone();
            bad["pubkey"] = key.clone().into();
            a.on_json(list(&[item("O1", "os_overlay", Some(bad))]));
            a.handle_agent_cmd("offer_accept");
            assert_eq!((card(&a).phase.as_str(), a.staged_offer.as_ref().unwrap().summary.as_str()), ("failed", NOT_APPROVED), "{key}");
            assert_eq!(states(&drain_json(&rx, &mut mac_s), "O1").last().map(String::as_str), Some("failed"));
            assert!(cmds.lock().unwrap().iter().all(|c| !c.starts_with("overlay enroll")), "{key}");
            assert!(applied.lock().unwrap().is_empty());
        }
        // ... or the owner does not approve in time.
        let (mut b, rx, mut mac_s, _, _, _) = connected_agent();
        let (_, _, applied) = overlay_phone(&mut b, "ok consent_required\n");
        b.on_json(list(&[item("O1", "os_overlay", Some(blob))]));
        b.handle_agent_cmd("offer_accept");
        assert_eq!(card(&b).phase, "accepted");
        b.step_pull(Instant::now() + crate::OVERLAY_ENROLL_POLL_TIMEOUT + Duration::from_secs(1));
        assert_eq!((card(&b).phase.as_str(), b.staged_offer.as_ref().unwrap().summary.as_str()), ("failed", NOT_APPROVED));
        assert!(needs(&drain_json(&rx, &mut mac_s)).is_empty());
        assert!(applied.lock().unwrap().is_empty());
    }


    fn files_of(a: &Agent) -> Files {
        Files { done: a.pull.files.done.clone(), prefix: a.pull.files.prefix.clone(), app_stage: a.pull.files.app_stage.clone() }
    }

    #[test]
    fn what_the_phone_says_of_a_listed_item_carries_its_gen() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        let mut i = item("A1", "app", Some(blob));
        i["gen"] = 4.into();
        a.on_json(list(&[i.clone()]));
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..300]));
        let said = drain_json(&rx, &mut mac_s);
        let statuses: Vec<&Value> = said.iter().filter(|m| m["t"] == "offer_status").collect();
        assert!(statuses.len() >= 3, "{said:?}");
        assert!(statuses.iter().all(|m| m["gen"] == 4), "{said:?}");
        a.pull_session();
        assert!(drain_json(&rx, &mut mac_s).iter().filter(|m| m["t"] == "offer_status").all(|m| m["gen"] == 4));
        // Dismissed: the status, the dismiss_offer and the done list said at each hello carry it.
        a.handle_agent_cmd("offer_dismiss");
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "dismiss_offer" && m["offer_id"] == "A1" && m["gen"] == 4), "{said:?}");
        assert!(said.iter().any(|m| m["t"] == "offer_status" && m["state"] == "dismissed" && m["gen"] == 4));
        a.pull_session();
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "offer_status" && m["offer_id"] == "A1" && m["state"] == "dismissed" && m["gen"] == 4), "{said:?}");
    }

    #[test]
    fn a_listed_whole_system_put_away_here_is_not_brought_back_by_the_list() {
        let system = |gen: u64| json!({"offer_id": "S1", "kind": "os_full", "title": "System", "build": "ready", "gen": gen});
        // Put away while it is only offered ...
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        a.on_json(list(&[system(2)]));
        assert_eq!(a.staged_offer.as_ref().unwrap().listed, Some(2));
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "offer_status" && m["offer_id"] == "S1" && m["gen"] == 2), "{said:?}");
        a.handle_agent_cmd("offer_dismiss");
        assert!(a.staged_offer.is_none());
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "dismiss_offer" && m["offer_id"] == "S1" && m["gen"] == 2), "{said:?}");
        assert_eq!(read_done(&a.pull.files.done), [json!({"offer_id": "S1", "state": "dismissed", "message": "", "gen": 2})]);
        a.on_json(list(&[system(2)]));
        assert!(a.staged_offer.is_none(), "the same gen does not bring it back");
        a.on_json(list(&[system(3)]));
        assert_eq!(a.staged_offer.as_ref().map(|o| o.listed), Some(Some(3)), "sent again on the Mac");
        let _ = drain_json(&rx, &mut mac_s);

        // ... and once it ended here (the phone went back, or never reached the Mac): os_install.rs `dismiss_os_card`.
        for state in ["went_back", "rolled_back", "unreachable"] {
            let (mut b, rx, mut mac_s, _, _, _) = connected_agent();
            b.on_json(list(&[system(5)]));
            b.staged_offer.as_mut().unwrap().state = state.into();
            let _ = drain_json(&rx, &mut mac_s);
            b.handle_agent_cmd("offer_dismiss");
            assert!(b.staged_offer.is_none(), "{state}");
            let said = drain_json(&rx, &mut mac_s);
            assert!(said.iter().any(|m| m["t"] == "dismiss_offer" && m["offer_id"] == "S1" && m["gen"] == 5), "{state} {said:?}");
            assert_eq!(read_done(&b.pull.files.done)[0]["gen"], 5);
            b.on_json(list(&[system(5)]));
            assert!(b.staged_offer.is_none(), "{state}");
        }
        // Away from the Mac: only the done list, said at the next hello.
        let mut c = crate::test_agent();
        c.on_json(list(&[system(1)]));
        c.staged_offer.as_mut().unwrap().state = "went_back".into();
        c.handle_agent_cmd("offer_dismiss");
        assert_eq!(read_done(&c.pull.files.done)[0]["state"], "dismissed");
        // A card not from a list is put away as before, and nothing is kept.
        let (mut d, rx, mut mac_s, _, _, _) = connected_agent();
        d.on_json(json!({"t": "staged_offer", "offer_id": "S9", "kind": "os_full", "title": "System"}));
        d.handle_agent_cmd("offer_dismiss");
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().any(|m| m["t"] == "dismiss_offer" && m["offer_id"] == "S9" && m["gen"].is_null()), "{said:?}");
        assert!(read_done(&d.pull.files.done).is_empty());
    }

    /// An overlay's runtime whose apply ends the Agent (an overlay of the Agent itself), and whose
    /// status then says `active`.
    fn overlay_runtime(active: &'static str) -> Box<dyn FnMut(&str) -> String> {
        Box::new(move |cmd| {
            if cmd == "overlay status" {
                format!("enrolled=1 mac=Studio arch=aarch64 base={} probation=0 active={active} rollbacks=0\n", "1".repeat(64))
            } else if cmd.starts_with("overlay apply ") {
                panic!("the apply ended this Agent");
            } else {
                "ok\n".into()
            }
        })
    }

    #[test]
    fn an_overlay_apply_that_ends_the_agent_is_settled_by_what_the_runtime_runs() {
        for (active, installed) in [("home:7", true), ("dots:3,home:7", true), ("home:6", false), ("none", false)] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            a.overlay_stage_path = format!("{}overlay", a.pull.files.prefix);
            a.sys_hook = overlay_runtime(active);
            let elf = data(5000);
            let (sha, mut blob) = overlay_blob(&elf);
            let mut i = item("O1", "os_overlay", Some(blob.take()));
            i["gen"] = 3.into();
            a.on_json(list(&[i]));
            a.handle_agent_cmd("offer_accept");
            let ended = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| serve(&mut a, &rx, &mut mac_s, &elf, &sha)));
            assert!(ended.is_err(), "the apply ran");
            // What this Agent had kept when it ended: installing, the apply begun.
            let kept = crate::StagedOffer::from_json(&a.staged_offer.as_ref().unwrap().to_json(), "").unwrap();
            let was = kept.pull.as_ref().unwrap();
            assert_eq!((was.phase.as_str(), was.applying.clone()), ("installing", Some(("home".to_string(), 7))));
            let (files, stage) = (files_of(&a), a.overlay_stage_path.clone());
            drop(a);

            let mut b = crate::test_agent();
            b.pull = Pulls::new(files);
            b.overlay_stage_path = stage;
            let asked = Arc::new(Mutex::new(vec![]));
            let (log, mut runtime) = (asked.clone(), overlay_runtime(active));
            b.sys_hook = Box::new(move |cmd| {
                log.lock().unwrap().push(cmd.to_string());
                runtime(cmd)
            });
            b.hydrate_offer(Some(kept));
            assert!(asked.lock().unwrap().iter().all(|c| !c.starts_with("overlay apply")), "not applied again");
            if installed {
                assert!(b.staged_offer.is_none(), "{active}");
                assert_eq!(read_done(&b.pull.files.done), [json!({"offer_id": "O1", "state": "installed", "message": "", "gen": 3})]);
            } else {
                let cur = b.staged_offer.as_ref().unwrap();
                assert_eq!((card(&b).phase.as_str(), cur.summary.as_str(), card(&b).applying.clone()), ("failed", INTERRUPTED, None), "{active}");
                assert!(read_done(&b.pull.files.done).is_empty());
            }
            // the Mac hears it at the next session
            let (mut c, rx, mut mac_s, _, _, _) = connected_agent();
            c.pull = std::mem::replace(&mut b.pull, Pulls::new(Files::test()));
            c.staged_offer = b.staged_offer.take();
            c.pull_session();
            let said = drain_json(&rx, &mut mac_s);
            assert_eq!(states(&said, "O1"), [if installed { "installed" } else { "failed" }], "{active}");
            assert!(said.iter().filter(|m| m["t"] == "offer_status").all(|m| m["gen"] == 3));
            assert!(needs(&said).is_empty(), "nothing pulled again");
        }
    }

    #[test]
    fn an_app_installing_when_the_agent_ended_is_installed_again_from_its_file() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        // all of it came, and the Agent ended while it installed
        a.sys_hook = Box::new(|cmd| if cmd.starts_with("install ") { panic!("the Agent ended") } else { "ok\n".into() });
        let ended = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| serve(&mut a, &rx, &mut mac_s, &bytes, &sha)));
        assert!(ended.is_err());
        let kept = crate::StagedOffer::from_json(&a.staged_offer.as_ref().unwrap().to_json(), "").unwrap();
        assert_eq!(kept.pull.as_ref().unwrap().phase, "installing");
        let files = files_of(&a);
        assert_eq!(std::fs::metadata(files.partial(&sha)).unwrap().len(), 1000);
        drop(a);

        let mut b = crate::test_agent();
        b.pull = Pulls::new(files);
        let (cmds, got) = installing(&mut b);
        b.hydrate_offer(Some(kept));
        assert!(b.staged_offer.is_none(), "installed");
        assert_eq!(*got.lock().unwrap(), bytes);
        assert!(cmds.lock().unwrap().iter().any(|c| c == "install dots Dots"));
        assert!(!std::path::Path::new(&b.pull.files.partial(&sha)).exists());
        assert_eq!(read_done(&b.pull.files.done)[0]["state"], "installed");

        // The install again ends the Agent too: the start after that fails it, and installs nothing.
        let mut d = crate::test_agent();
        let files = files_of(&d);
        let mut was = Card::new(&item("A3", "app", Some(blob_of(&bytes).1)), "app");
        was.set("installing", 92, "");
        was.again = true;
        let mut offer = crate::StagedOffer::from_json(&item("A3", "app", None), "Studio Mac").unwrap();
        offer.pull = Some(was);
        std::fs::write(files.partial(&sha), &bytes).unwrap();
        let (cmds, _) = installing(&mut d);
        d.hydrate_offer(Some(offer));
        let card = d.staged_offer.as_ref().unwrap().pull.as_ref().unwrap();
        assert_eq!((card.phase.as_str(), card.again), ("failed", false));
        assert!(cmds.lock().unwrap().is_empty() && !std::path::Path::new(&files.partial(&sha)).exists());

        // Not all of it here: it is pulled on from where its file ends, at the next session.
        let mut c = crate::test_agent();
        let mut was = Card::new(&item("A2", "app", Some(blob_of(&bytes).1)), "app");
        was.set("installing", 92, "");
        let mut offer = crate::StagedOffer::from_json(&item("A2", "app", None), "Studio Mac").unwrap();
        offer.pull = Some(was);
        std::fs::write(c.pull.files.partial(&sha), &bytes[..10]).unwrap();
        let (cmds, _) = installing(&mut c);
        c.hydrate_offer(Some(offer));
        assert!(c.staged_offer.is_some() && cmds.lock().unwrap().is_empty());
        let _ = std::fs::remove_file(c.pull.files.partial(&sha));
    }

    /// (The first overlay from a Mac: the owner tapped Install, the Mac built for minutes, and the
    /// phone was asleep when the blob came. It said "Not approved on this phone", and nobody had
    /// been asked.) A phone that cannot ask now waits, and asks once it can.
    #[test]
    fn a_phone_that_cannot_ask_about_the_key_waits_and_asks_once_it_can() {
        for cannot in ["error locked or busy\n", "error busy\n"] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            let answer = Arc::new(Mutex::new(cannot));
            let (enrolled, cmds, applied) = overlay_phone_saying(&mut a, answer.clone());
            let asked = |cmds: &Arc<Mutex<Vec<String>>>| cmds.lock().unwrap().iter().filter(|c| c.starts_with("overlay enroll")).count();
            let elf = data(5000);
            let (sha, blob) = overlay_blob(&elf);
            a.on_json(list(&[item("O1", "os_overlay", Some(blob))]));
            let _ = drain_json(&rx, &mut mac_s);
            a.handle_agent_cmd("offer_accept");
            let start = Instant::now();
            let cur = a.staged_offer.as_ref().unwrap();
            assert_eq!((card(&a).phase.as_str(), cur.state.as_str(), cur.summary.as_str()), ("accepted", "installing", UNLOCK), "{cannot}");
            let said = drain_json(&rx, &mut mac_s);
            assert_eq!(states(&said, "O1"), ["accepted"], "not failed: {cannot}");
            assert!(needs(&said).is_empty());
            // (not on every pass of the loop)
            a.step_pull(start + Duration::from_millis(500));
            assert_eq!(asked(&cmds), 1);
            a.step_pull(start + ASK_AGAIN + Duration::from_secs(1));
            assert_eq!(asked(&cmds), 2);
            assert_eq!(card(&a).phase, "accepted");
            // the owner unlocks the phone: asked, and the card no longer says to unlock
            *answer.lock().unwrap() = "ok consent_required\n";
            let unlocked = start + 3 * ASK_AGAIN;
            a.step_pull(unlocked);
            assert_eq!(asked(&cmds), 3);
            assert_eq!(a.staged_offer.as_ref().unwrap().summary, "");
            assert!(drain_json(&rx, &mut mac_s).iter().all(|m| m["state"] != "failed"));
            *enrolled.lock().unwrap() = true;
            a.step_pull(unlocked + Duration::from_secs(1));
            let said = serve(&mut a, &rx, &mut mac_s, &elf, &sha);
            assert_eq!(states(&said, "O1").last().map(String::as_str), Some("installed"), "{cannot}");
            assert_eq!(*applied.lock().unwrap(), elf);
            assert_eq!(asked(&cmds), 3);
            let _ = std::fs::remove_file(&a.overlay_stage_path);
        }
    }

    /// The owner is asked about the Mac's key when they tap Install (docs/offer-pull.md), while the
    /// Mac still builds, when its item says the key by then.
    #[test]
    fn the_key_is_asked_about_at_install_while_the_mac_builds() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (enrolled, cmds, applied) = overlay_phone(&mut a, "ok consent_required\n");
        let asked = |cmds: &Arc<Mutex<Vec<String>>>| cmds.lock().unwrap().iter().filter(|c| c.starts_with("overlay enroll")).count();
        let elf = data(5000);
        let (sha, blob) = overlay_blob(&elf);
        let mut building = item("O1", "os_overlay", None);
        building["pubkey"] = blob["pubkey"].clone();
        a.on_json(list(&[building.clone()]));
        assert_eq!(asked(&cmds), 0, "not before the owner taps Install");
        let start = Instant::now();
        a.handle_agent_cmd("offer_accept");
        assert!(cmds.lock().unwrap().iter().any(|c| *c == format!("overlay enroll 04{} Studio Mac", "c".repeat(128))), "asked at the tap");
        *enrolled.lock().unwrap() = true;
        a.step_pull(start + Duration::from_secs(1));
        // (the runtime is not asked again on each pass while the Mac builds)
        let looked = cmds.lock().unwrap().len();
        a.step_pull(start + Duration::from_secs(5));
        a.on_json(list(&[building]));
        a.step_pull(start + Duration::from_secs(50));
        assert_eq!(cmds.lock().unwrap().len(), looked);
        assert_eq!(card(&a).phase, "accepted");
        let _ = drain_json(&rx, &mut mac_s);
        // built, long after: pulled and applied with nothing more to ask
        a.on_json(list(&[item("O1", "os_overlay", Some(blob))]));
        let said = serve(&mut a, &rx, &mut mac_s, &elf, &sha);
        assert_eq!(states(&said, "O1").last().map(String::as_str), Some("installed"));
        assert_eq!(*applied.lock().unwrap(), elf);
        assert_eq!(asked(&cmds), 1);
        let _ = std::fs::remove_file(&a.overlay_stage_path);

        // A Mac whose item has no key until its blob: asked when the blob comes.
        let (mut b, _rx, _mac_s, _, _, _) = connected_agent();
        let (_, cmds, _) = overlay_phone(&mut b, "ok consent_required\n");
        b.on_json(list(&[item("O1", "os_overlay", None)]));
        b.handle_agent_cmd("offer_accept");
        assert_eq!(asked(&cmds), 0);
        b.on_json(list(&[item("O1", "os_overlay", Some(overlay_blob(&elf).1))]));
        assert_eq!(asked(&cmds), 1);
        // A card kept across a restart keeps the key.
        assert_eq!(Card::from_json(&card(&b).to_json()).unwrap().pubkey, format!("04{}", "c".repeat(128)));
    }

    /// What the Mac names goes into the runtime's commands, word by word: a name that is not one
    /// word of the expected kind fails the card, and no command is made of it.
    #[test]
    fn names_from_the_mac_that_are_not_plain_words_make_no_command() {
        // An app's name.
        for name in ["../x y", "dots extra", "a/b", ""] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            let (cmds, _) = installing(&mut a);
            let bytes = data(1000);
            let (sha, blob) = blob_of(&bytes);
            let mut i = item("A1", "app", Some(blob));
            i["target_name"] = name.into();
            a.on_json(list(&[i]));
            a.handle_agent_cmd("offer_accept");
            let said = serve(&mut a, &rx, &mut mac_s, &bytes, &sha);
            assert_eq!(states(&said, "A1").last().map(String::as_str), Some("failed"), "{name:?}");
            assert_eq!(a.staged_offer.as_ref().unwrap().summary, "bad name", "{name:?}");
            assert!(cmds.lock().unwrap().iter().all(|c| !c.starts_with("install")), "{name:?}: {:?}", cmds.lock().unwrap());
        }
        // An overlay's name, arch, base and signature.
        for (field, word) in [("name", "ho me"), ("arch", "aarch64 x"), ("base", ""), ("sig", "33\t33"), ("name", "")] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            let (enrolled, cmds, applied) = overlay_phone(&mut a, "ok consent_required\n");
            *enrolled.lock().unwrap() = true;
            let elf = data(2000);
            let (sha, mut blob) = overlay_blob(&elf);
            blob[field] = word.into();
            a.on_json(list(&[item("O1", "os_overlay", Some(blob))]));
            a.handle_agent_cmd("offer_accept");
            let said = serve(&mut a, &rx, &mut mac_s, &elf, &sha);
            assert_eq!(states(&said, "O1").last().map(String::as_str), Some("failed"), "{field} {word:?}");
            assert_eq!(a.staged_offer.as_ref().unwrap().summary, "invalid overlay", "{field} {word:?}");
            assert!(cmds.lock().unwrap().iter().all(|c| !c.starts_with("overlay apply")), "{field} {word:?}");
            assert!(applied.lock().unwrap().is_empty());
            assert!(!std::path::Path::new(&a.pull.files.partial(&sha)).exists());
        }
    }

    /// The program inside is checked too, not only the bytes that came: inflated, it has the
    /// length and the SHA-256 the Mac named, or it is not installed.
    #[test]
    fn an_app_that_inflates_to_something_else_is_not_installed() {
        let program = data(3000);
        let wire = miniz_oxide::deflate::compress_to_vec(&program, 6);
        let raw = secure::hex(&secure::sha256(&[&program]));
        for (bytes, raw_sha, fine) in [(3000, raw.clone(), true), (2999, raw.clone(), false), (3000, "0".repeat(64), false), (3000, String::new(), false)] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            let (cmds, _) = installing(&mut a);
            let (sha, mut blob) = blob_of(&wire);
            blob["encoding"] = "deflate".into();
            blob["bytes"] = bytes.into();
            if !raw_sha.is_empty() {
                blob["raw_sha256"] = raw_sha.clone().into();
            }
            a.on_json(list(&[item("A1", "app", Some(blob))]));
            a.handle_agent_cmd("offer_accept");
            let said = serve(&mut a, &rx, &mut mac_s, &wire, &sha);
            let ran = cmds.lock().unwrap().iter().any(|c| c.starts_with("install "));
            assert_eq!(ran, fine, "{bytes} {raw_sha}");
            assert_eq!(states(&said, "A1").last().map(String::as_str), Some(if fine { "installed" } else { "failed" }));
            if !fine {
                let why = &a.staged_offer.as_ref().unwrap().summary;
                assert!(why.starts_with("the program arrived damaged"), "{why}");
                assert!(!std::path::Path::new(&a.pull.files.app_stage).exists());
            }
        }
        // Not compressed: the bytes pulled are the program, of the length it says.
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (cmds, _) = installing(&mut a);
        let (sha, mut blob) = blob_of(&program);
        blob["bytes"] = 2999.into();
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        let said = serve(&mut a, &rx, &mut mac_s, &program, &sha);
        assert_eq!(states(&said, "A1").last().map(String::as_str), Some("failed"));
        assert!(cmds.lock().unwrap().iter().all(|c| !c.starts_with("install ")));
    }

    /// (14 Dec: "Miniatures" was 11.8 MB.) An overlay may be up to 16 MiB, an app 8.
    #[test]
    fn an_overlay_between_the_apps_limit_and_its_own_is_taken() {
        let sha = "a".repeat(64);
        for (kind, size, refused) in [
            ("os_overlay", 12u64 << 20, ""),
            ("os_overlay", crate::MAX_OVERLAY_BYTES as u64, ""),
            ("os_overlay", crate::MAX_OVERLAY_BYTES as u64 + 1, TOO_LARGE),
            ("app", 8 << 20, ""),
            ("app", 12 << 20, TOO_LARGE),
        ] {
            let (mut a, _rx, _mac_s, _, _, _) = connected_agent();
            let mut blob = overlay_blob(b"x").1;
            blob["sha256"] = sha.clone().into();
            blob["size"] = size.into();
            a.on_json(list(&[item("O1", kind, Some(blob))]));
            assert_eq!((card(&a).refused.as_str(), card(&a).phase.as_str()), (refused, if refused.is_empty() { "ready" } else { "failed" }), "{kind} {size}");
            assert_eq!(card(&a).blob.is_some(), refused.is_empty(), "{kind} {size}");
        }
    }

    /// Retry on the Mac sends a whole system again (a higher gen): its card starts over, or the
    /// phone would answer "failed" to the Retry and the Mac would show it failed again at once.
    #[test]
    fn a_higher_gen_starts_a_whole_systems_card_over() {
        let system = |gen: u64| json!({"offer_id": "S1", "kind": "os_full", "title": "System", "summary": "A new look", "build": "ready", "gen": gen, "can_try": 1});
        for ended in ["failed", "went_back", "rolled_back", "unreachable", "building"] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            a.on_json(list(&[system(2)]));
            {
                let cur = a.staged_offer.as_mut().unwrap();
                (cur.state, cur.summary, cur.accepted, cur.as_try, cur.pct) = (ended.into(), "It did not fit".into(), true, true, 40);
            }
            let _ = drain_json(&rx, &mut mac_s);
            // The same gen again (each hello): the phone's part stays, and the Mac hears it.
            a.on_json(list(&[system(2)]));
            let cur = a.staged_offer.as_ref().unwrap();
            assert_eq!((cur.state.as_str(), cur.accepted, cur.listed), (ended, true, Some(2)), "{ended}");
            let said = drain_json(&rx, &mut mac_s);
            assert!(said.iter().any(|m| m["t"] == "offer_status" && m["state"] == ended && m["gen"] == 2), "{ended} {said:?}");
            // An older one that comes late changes nothing.
            a.on_json(list(&[system(1)]));
            assert_eq!(a.staged_offer.as_ref().unwrap().state, ended);
            let _ = drain_json(&rx, &mut mac_s);
            // Sent again on the Mac.
            a.on_json(list(&[system(3)]));
            let cur = a.staged_offer.as_ref().unwrap();
            assert_eq!((cur.state.as_str(), cur.pct, cur.summary.as_str(), cur.accepted, cur.as_try, cur.listed), ("ready", 0, "A new look", false, false, Some(3)), "{ended}");
            assert_eq!(a.offer_pub.as_deref(), Some("os|ready|0|System"));
            let said = drain_json(&rx, &mut mac_s);
            let told: Vec<_> = said.iter().filter(|m| m["t"] == "offer_status" && m["offer_id"] == "S1").collect();
            assert_eq!(told.len(), 1, "{said:?}");
            assert_eq!((told[0]["state"].as_str(), told[0]["gen"].as_u64()), (Some("ready"), Some(3)), "{ended}");
        }
        // A card not from a list (an older Mac's) that a list then names keeps its state.
        let (mut b, _rx, _mac_s, _, _, _) = connected_agent();
        b.on_json(json!({"t": "staged_offer", "offer_id": "S1", "kind": "os_full", "title": "System"}));
        b.staged_offer.as_mut().unwrap().state = "went_back".into();
        b.on_json(list(&[system(4)]));
        let cur = b.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.listed), ("went_back", Some(4)));
    }

    /// A whole system the Mac cannot send (its list says `build: failed`) is shown failed from the
    /// first list, not as one to install; and the same news at every hello buzzes once.
    #[test]
    fn a_whole_system_the_mac_cannot_send_is_failed_at_first_sight_and_buzzes_once() {
        use violet::faceplate::feel;
        let refused = |why: &str| json!({"offer_id": "S1", "kind": "os_full", "title": "System", "build": "failed", "message": why, "gen": 1});
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        feel::record(true);
        a.on_json(list(&[refused("This phone has no room for it")]));
        let cur = a.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.summary.as_str(), cur.listed), ("failed", "This phone has no room for it", Some(1)));
        assert_eq!(a.offer_pub.as_deref(), Some("os|failed|0|System"));
        assert_eq!(states(&drain_json(&rx, &mut mac_s), "S1"), ["failed"]);
        let _ = feel::take();
        // Each hello brings the same list: nothing new, no buzz.
        for _ in 0..3 {
            a.on_json(list(&[refused("This phone has no room for it")]));
            assert_eq!(feel::take(), Vec::<&str>::new());
            assert_eq!(states(&drain_json(&rx, &mut mac_s), "S1"), ["failed"]);
        }
        // Another reason is news, once.
        a.on_json(list(&[refused("Your Mac could not build it")]));
        assert_eq!(feel::take(), ["error"]);
        assert_eq!(a.staged_offer.as_ref().unwrap().summary, "Your Mac could not build it");
        a.on_json(list(&[refused("Your Mac could not build it")]));
        assert_eq!(feel::take(), Vec::<&str>::new());
        // With no words from the Mac, the card has its own.
        let (mut b, _rx, _mac_s, _, _, _) = connected_agent();
        b.on_json(list(&[json!({"offer_id": "S2", "kind": "os_full", "title": "System", "build": "failed"})]));
        assert_eq!(b.staged_offer.as_ref().unwrap().summary, NOT_BUILT);
        // A build under way says how far, and only a new percent is news.
        let building = |pct: u64| json!({"offer_id": "S3", "kind": "os_full", "title": "System", "build": "building", "pct": pct, "message": "Your Mac is building it"});
        b.on_json(list(&[building(10)]));
        b.on_json(list(&[building(30)]));
        assert_eq!(b.offer_pub.as_deref(), Some("os|building|30|System"));
        feel::record(false);
    }

    /// A partial file no card names is deleted at start; the card's own stays. And a pushed offer
    /// that takes the card's place takes what was pulled of it away.
    #[test]
    fn a_blob_no_card_pulls_is_not_left_behind() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        a.on_record(&piece(&sha, 0, &bytes[..300]));
        let _ = drain_json(&rx, &mut mac_s);
        let (own, stray) = (a.pull.files.partial(&sha), a.pull.files.partial(&"9".repeat(64)));
        std::fs::write(&stray, [0u8; 64]).unwrap();
        let kept = crate::StagedOffer::from_json(&a.staged_offer.as_ref().unwrap().to_json(), "").unwrap();
        let files = files_of(&a);
        drop(a);
        let mut b = crate::test_agent();
        b.pull = Pulls::new(files);
        b.hydrate_offer(Some(kept));
        assert!(!std::path::Path::new(&stray).exists());
        assert_eq!(std::fs::metadata(&own).unwrap().len(), 300);

        // An older Mac's `staged_offer` replaces the card: its partial file goes.
        let (mut c, rx, mut mac_s, _, _, _) = connected_agent();
        c.pull = std::mem::replace(&mut b.pull, Pulls::new(Files::test()));
        c.staged_offer = b.staged_offer.take();
        c.pull_session();
        assert_eq!(needs(&drain_json(&rx, &mut mac_s)), [(300, 700)]);
        c.on_json(json!({"t": "staged_offer", "offer_id": "B2", "kind": "app", "target_name": "other", "title": "Other"}));
        assert_eq!(c.staged_offer.as_ref().unwrap().offer_id, "B2");
        assert!(!std::path::Path::new(&own).exists());
        assert!(c.pull.transfer.is_none());
        c.on_record(&piece(&sha, 300, &bytes[300..]));
        assert!(!std::path::Path::new(&own).exists());
    }

    /// (17 Dec, a Moto G Play 2024 on 21, the Mac a 1.3.9 that pushes and was closed: a tap on its
    /// failed card sent the yes into nothing, and Home said "Installing…" over an empty bar for more
    /// than two minutes, also once the Mac was back.) No session: the card waits for the connection,
    /// through a link that drops again and an Agent that starts again, and the Mac hears the yes
    /// once, without `again` (which it takes only for an offer it has not answered), when one is up.
    #[test]
    fn a_yes_while_no_mac_is_connected_waits_and_is_said_when_one_is() {
        assert_eq!(WAITING, "Waiting for the connection…");
        for (kind, home, failed_first) in [("app", "app", true), ("os_overlay", "os", false), ("app", "app", false)] {
            let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
            a.overlay_stage_path = std::env::temp_dir().join(format!("agent-overlay-waits-{kind}-{}.stage", std::process::id())).display().to_string();
            a.on_json(json!({"t": "staged_offer", "offer_id": "P1", "kind": kind, "target_name": "dots", "title": "Dots", "summary": "Little dots"}));
            if failed_first {
                // (a first try the link dropped under: the card says it failed)
                a.handle_agent_cmd("offer_accept");
                a.on_net(link::Net::PeerDown);
                assert_eq!(a.offer_pub.clone().unwrap(), format!("{home}|failed|0|Dots"));
            } else {
                a.on_net(link::Net::PeerDown);
            }
            let _ = drain_json(&rx, &mut mac_s);
            assert!(a.session.is_none());

            a.handle_agent_cmd("offer_accept");
            let cur = a.staged_offer.as_ref().unwrap();
            assert_eq!((cur.state.as_str(), cur.pct, cur.summary.as_str(), cur.accepted, cur.tell_failed), ("installing", 0, WAITING, true, false), "{kind}");
            assert!(cur.waits_for_link() && cur.to_json()["waits"] == true, "Home is told it waits: {kind}");
            // the link drops again, the relay too: it still only waits
            a.on_net(link::Net::PeerDown);
            a.on_net(link::Net::Lost("socket reset".into()));
            assert!(a.staged_offer.as_ref().unwrap().waits_for_link(), "{kind}");
            // and an Agent that starts again keeps it so
            let kept = crate::StagedOffer::from_json(&a.staged_offer.as_ref().unwrap().to_json(), "").unwrap();
            let mut again = crate::test_agent();
            again.overlay_stage_path = a.overlay_stage_path.clone();
            again.hydrate_offer(Some(kept));
            assert!(again.staged_offer.as_ref().unwrap().waits_for_link(), "{kind}");
            assert_eq!(again.offer_pub.clone().unwrap(), format!("{home}|installing|0|Dots"));

            // back: the Mac hears the yes, once, and nothing of a failure
            let (phone_s, mut mac_s, _, _) = paired_sessions();
            a.session = Some(phone_s);
            a.os_session();
            let said = drain_json(&rx, &mut mac_s);
            let yes: Vec<_> = said.iter().filter(|m| m["t"] == "accept_offer").collect();
            assert_eq!(yes.len(), 1, "{kind}: {said:?}");
            assert_eq!((yes[0]["offer_id"].as_str(), yes[0]["kind"].as_str(), yes[0]["again"].is_null()), (Some("P1"), Some(kind), true));
            assert_eq!(states(&said, "P1"), ["installing"], "{kind}");
            let cur = a.staged_offer.as_ref().unwrap();
            assert_eq!((cur.state.as_str(), cur.summary.as_str(), cur.waits_for_link(), cur.to_json()["waits"] == false), ("installing", "", false, true));
            if kind == "app" {
                // (an app is sent at once: nothing more is said at the next hello, and what comes is installed)
                a.os_session();
                assert!(drain_json(&rx, &mut mac_s).iter().all(|m| m["t"] != "accept_offer"));
                a.on_json(json!({"t": "install", "name": "dots", "request": "P1", "size": 100}));
                assert_eq!(a.offer_pub.as_deref(), Some("app|installing|20|Dots"));
                // from here a link that goes is an install that failed, as before
                a.on_net(link::Net::PeerDown);
                assert_eq!(a.offer_pub.as_deref(), Some("app|failed|0|Dots"));
            }
            let _ = std::fs::remove_file(&a.overlay_stage_path);
        }
        // With a Mac connected a yes is said at once, as before.
        let (mut b, rx, mut mac_s, _, _, _) = connected_agent();
        b.on_json(json!({"t": "staged_offer", "offer_id": "P2", "kind": "app", "target_name": "dots", "title": "Dots"}));
        b.handle_agent_cmd("offer_accept");
        assert!(drain_json(&rx, &mut mac_s).iter().any(|m| m["t"] == "accept_offer" && m["offer_id"] == "P2"));
        assert!(!b.staged_offer.as_ref().unwrap().waits_for_link());
    }

    /// (17 Dec: the card said "No space left on device (os error 28)", and so did the Mac.) A lack of
    /// room is said in the owner's words on the card and to the Mac, for a pulled app and a pushed
    /// one; no failure carries the system's number for it.
    #[test]
    fn out_of_room_is_said_in_plain_words_to_the_card_and_the_mac() {
        assert_eq!(OUT_OF_ROOM, "Your phone is out of room. Remove an app, then try again.");
        for raw in ["No space left on device (os error 28)", "The phone could not keep it: No space left on device (os error 28)", " No space left on device "] {
            assert_eq!(plain(raw), OUT_OF_ROOM, "{raw}");
        }
        assert_eq!(plain("Permission denied (os error 13)"), "Permission denied");
        assert_eq!(plain("The phone could not keep it: Input/output error (os error 5)"), "The phone could not keep it: Input/output error");
        assert_eq!(unnumbered("The phone could not store the build. No space left on device (os error 28)"), "The phone could not store the build. No space left on device");
        for same in [DAMAGED, GONE, "bad name", "the program arrived damaged (10 of 20 bytes)"] {
            assert_eq!(plain(same), same);
        }
        let full = |a: &mut Agent| a.sys_hook = Box::new(|cmd| if cmd.starts_with("install ") { "error No space left on device (os error 28)\n".into() } else { "ok\n".into() });
        let numbered = |said: &[Value]| said.iter().any(|m| m.to_string().contains("os error"));

        // pulled
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        full(&mut a);
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        let said = serve(&mut a, &rx, &mut mac_s, &bytes, &sha);
        let cur = a.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.summary.as_str(), card(&a).message.as_str()), ("failed", OUT_OF_ROOM, OUT_OF_ROOM));
        let failed = said.iter().rfind(|m| m["t"] == "offer_status" && m["state"] == "failed").expect("the Mac hears it");
        assert_eq!(failed["message"], OUT_OF_ROOM);
        assert!(!numbered(&said), "{said:?}");

        // pushed
        let (mut b, rx, mut mac_s, _, _, _) = connected_agent();
        full(&mut b);
        b.on_json(json!({"t": "staged_offer", "offer_id": "P1", "kind": "app", "target_name": "dots", "title": "Dots"}));
        b.handle_agent_cmd("offer_accept");
        let program = data(300);
        b.on_json(json!({"t": "install", "name": "dots", "title": "Dots", "request": "P1", "size": program.len(), "sha256": secure::hex(&secure::sha256(&[&program]))}));
        let mut rec = vec![0x30u8, 0, 0, 0, 0];
        rec.extend_from_slice(&program);
        b.on_record(&rec);
        b.on_json(json!({"t": "install_end"}));
        let said = drain_json(&rx, &mut mac_s);
        let cur = b.staged_offer.as_ref().unwrap();
        assert_eq!((cur.state.as_str(), cur.summary.as_str()), ("failed", OUT_OF_ROOM));
        assert!(said.iter().any(|m| m["t"] == "installed" && m["ok"] == false && m["error"] == OUT_OF_ROOM), "{said:?}");
        assert!(said.iter().any(|m| m["t"] == "offer_status" && m["state"] == "failed" && m["message"] == OUT_OF_ROOM), "{said:?}");
        assert!(!numbered(&said), "{said:?}");
    }

    /// (17 Dec: "pd" was on Home and its card still said "Installing… 89%", with no Mac's name.)
    /// Home reads the card from the setting and the offer's file. An item that ended takes the
    /// setting down as it ends, before its file goes, not at the end of the Agent's pass.
    #[test]
    fn an_installed_item_takes_its_setting_down_before_its_file() {
        let (mut a, rx, mut mac_s, _, _, _) = connected_agent();
        let (cmds, _) = installing(&mut a);
        let bytes = data(1000);
        let (sha, blob) = blob_of(&bytes);
        a.on_json(list(&[item("A1", "app", Some(blob))]));
        a.handle_agent_cmd("offer_accept");
        let _ = serve(&mut a, &rx, &mut mac_s, &bytes, &sha);
        assert!(a.staged_offer.is_none(), "installed");
        let cmds = cmds.lock().unwrap().clone();
        let at = |what: &str| cmds.iter().position(|c| c == what).unwrap_or_else(|| panic!("{what} not asked: {cmds:?}"));
        assert!(at("install dots Dots") < at("set agent.offer -"), "{cmds:?}");
        assert_eq!(a.offer_pub.as_deref(), Some("-"));
        // (and so does one the owner put away)
        let (mut b, _rx, _mac_s, _, _, _) = connected_agent();
        let (cmds, _) = installing(&mut b);
        b.on_json(json!({"t": "staged_offer", "offer_id": "P1", "kind": "app", "target_name": "dots", "title": "Dots"}));
        b.handle_agent_cmd("offer_dismiss");
        assert!(cmds.lock().unwrap().iter().any(|c| c == "set agent.offer -"));
    }

    #[test]
    fn the_files_are_the_agents_own_and_a_kept_card_keeps_both_parts() {
        let files = Files::phone();
        for path in [&files.done, &files.prefix] {
            assert!(path.strip_prefix("/data/").is_some_and(|n| n.starts_with("agent.")), "{path}");
        }
        assert_eq!(files.partial(&"ab".repeat(32)), "/data/agent.pull.abababababababab");
        assert_eq!(pct(0, 100), 5);
        assert_eq!(pct(100, 100), 90);
        // A card kept across a restart keeps both parts.
        let (_, blob) = blob_of(b"x");
        let mut c = Card::new(&item("A1", "app", Some(blob)), "app");
        assert_eq!(Card::from_json(&c.to_json()), Some(c.clone()));
        c.applying = Some(("home".into(), 7));
        assert_eq!(Card::from_json(&c.to_json()), Some(c));
        assert!(overlay_runs("enrolled=1 active=dots:3,home:7 rollbacks=0", "home", 7));
        assert!(!overlay_runs("enrolled=1 active=home:70 rollbacks=0", "home", 7));
        assert!(!overlay_runs("enrolled=1 active=none rollbacks=0", "home", 7));
    }
    /// Settings › Agent › "Install system changes without asking": off unless turned on.
    #[test]
    fn a_system_change_is_taken_without_a_tap_only_with_the_setting_on_and_a_whole_system_never() {
        let accepts = |said: &[Value]| said.iter().filter(|m| m["t"] == "accept_offer").cloned().collect::<Vec<_>>();
        // off, as it is unless the owner turned it on: the card waits for Install
        let (mut a, rx, mut mac_s, ..) = connected_agent();
        assert!(!a.auto_system);
        a.on_json(list(&[item("O1", "os_overlay", None)]));
        assert!(!a.staged_offer.as_ref().unwrap().accepted);
        assert!(accepts(&drain_json(&rx, &mut mac_s)).is_empty());
        assert_eq!(card(&a).phase, "ready");

        // on: taken as if Install had been tapped, once
        let (mut b, rx, mut mac_s, ..) = connected_agent();
        b.auto_system = true;
        b.on_json(list(&[item("O1", "os_overlay", None)]));
        assert_eq!(accepts(&drain_json(&rx, &mut mac_s)), [json!({"t": "accept_offer", "offer_id": "O1", "kind": "os_overlay", "target_name": "dots"})]);
        assert!(b.staged_offer.as_ref().unwrap().accepted);
        assert_eq!(card(&b).phase, "accepted");
        b.on_json(list(&[item("O1", "os_overlay", None)]));
        assert!(accepts(&drain_json(&rx, &mut mac_s)).is_empty(), "the same list again asks for nothing more");

        // an app's card is not a system change, and a whole system always asks
        for listed in [item("A1", "app", None), json!({"offer_id": "S1", "kind": "os_full", "title": "System", "build": "ready"})] {
            let (mut c, rx, mut mac_s, ..) = connected_agent();
            c.auto_system = true;
            c.on_json(list(&[listed]));
            assert!(!c.staged_offer.as_ref().unwrap().accepted);
            assert!(accepts(&drain_json(&rx, &mut mac_s)).is_empty());
        }

        // one that failed is not taken again by itself
        let (mut d, rx, mut mac_s, ..) = connected_agent();
        d.auto_system = true;
        let mut failed = item("O2", "os_overlay", None);
        failed["build"] = "failed".into();
        d.on_json(list(&[failed.clone()]));
        d.on_json(list(&[failed]));
        assert!(accepts(&drain_json(&rx, &mut mac_s)).is_empty());
        assert_eq!(card(&d).phase, "failed");
    }
}
