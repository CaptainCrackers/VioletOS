//! The Mac's chats, seen from the phone (docs/agent-protocol.md, "The Mac's chats on the phone").
//!
//! The chats live on the Mac. The Mac publishes their list (`chat_list`); the phone pulls the lines
//! it lacks of the one on screen (`chat_need` → `chat_part`) and sends lines into a chat
//! (`chat_say` → `chat_said`). Every message can be applied twice. Nothing here runs on a timer:
//! the phone asks again only when a list or a part shows that it lacks something.
//!
//! What it last saw is kept in `/data/agent.chats.json`, bound to the pairing, so the chats can be
//! read while the Mac is out of reach, and what was typed then goes out when it is back.
use serde_json::{json, Value};
use std::io::Write;

pub const PATH: &str = "/data/agent.chats.json";
/// The most the file may hold (the oldest chats' lines are dropped first).
pub const MAX_FILE: usize = 512 * 1024;
pub const MAX_LISTED: usize = 24;
pub const MAX_HELD: usize = 8;
pub const MAX_LINES: usize = 40;
pub const MAX_CARDS: usize = 8;
pub const MAX_OUTBOX: usize = 32;
pub const MAX_SAY: usize = 4096;
/// One line's text as the Mac sends it at most (it cuts longer ones and ends them with "…").
const MAX_LINE: usize = 6000;
/// What the waiting messages may take of the file, so that the rest always fits.
const MAX_OUTBOX_BYTES: usize = 384 * 1024;

pub const TOO_LONG: &str = "Message is too long.";
pub const TOO_MANY: &str = "Too many waiting messages. Connect your Mac before sending more.";
pub const OUT_OF_REACH: &str = "Your Mac is out of reach";
pub const SENDS_LATER: &str = "Sends when your Mac is back";
pub const SENDING: &str = "Sending…";
pub const SEND_AGAIN: &str = "Tap to send again";
pub const NEW_CHAT: &str = "New chat";
const NOT_SENT: &str = "Your Mac could not send this message.";

/// A chat as the Mac's list names it.
#[derive(Clone, Debug, PartialEq)]
pub struct Listed {
    pub id: String,
    pub title: String,
    /// How many lines it has, and the revision of its cards.
    pub n: usize,
    pub c: u64,
    /// When it last changed (seconds).
    pub at: u64,
    pub model: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Line {
    pub user: bool,
    pub text: String,
    pub at: u64,
    /// `mac`, `phone` or `voice`.
    pub via: String,
    /// The phone's message id of a line typed on a phone.
    pub mid: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Card {
    pub id: String,
    pub title: String,
    pub stage: String,
    pub words: String,
}

/// What the phone holds of one chat: its lines from `base` on, and its cards.
#[derive(Clone, Debug, PartialEq)]
struct Held {
    id: String,
    base: usize,
    lines: Vec<Line>,
    cards: Vec<Card>,
    c: u64,
}

impl Held {
    fn count(&self) -> usize {
        self.base + self.lines.len()
    }
}

/// A line typed here that the Mac has not shown back yet.
#[derive(Clone, Debug, PartialEq)]
pub struct Out {
    pub id: String,
    pub mid: String,
    pub text: String,
    /// Its chat was made on this phone and the Mac does not list it yet: the line says so (`new`),
    /// whatever chat is made here after it, so the Mac can make the chat when it takes the line.
    pub new: bool,
    /// The Mac's sentence when it refused it.
    pub error: String,
    /// The Mac said `ok` in this session: it leaves when its line arrives.
    sent: bool,
}

/// The reply being written in a chat. Never stored.
#[derive(Clone, Debug, PartialEq)]
pub struct Live {
    pub id: String,
    pub thinking: bool,
    pub text: String,
}

/// How a line of the chat on screen stands.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Mark {
    /// The Mac holds it.
    Held,
    /// Typed here, not shown back by the Mac yet: greyed.
    Waiting,
    /// The Mac refused it: marked, and a tap sends it again.
    Failed,
}

/// The chat on screen, for drawing.
#[derive(Clone, Debug, PartialEq, Default)]
pub struct View {
    pub title: String,
    pub lines: Vec<(bool, String)>,
    pub marks: Vec<Mark>,
}

#[derive(Clone, Debug, Default)]
pub struct Chats {
    /// The paired Mac last said `chats: 1`: which screen shows before the first hello.
    pub mac_chats: bool,
    pub current: Option<String>,
    pub list: Vec<Listed>,
    /// Oldest shown first.
    held: Vec<Held>,
    /// The chat the owner picked, or none (the Mac's current one is shown).
    pub open: Option<String>,
    /// A chat made here that the Mac does not list yet, and whether the Mac took a line of it.
    made: Option<String>,
    made_on_mac: bool,
    pub outbox: Vec<Out>,
    pub live: Option<Live>,
    /// The entry sent in this session whose `chat_said` has not come.
    in_flight: Option<String>,
    pub path: Option<String>,
}

fn hex16() -> String {
    super::secure::hex(&super::secure::random::<16>())
}

/// A new chat's id: a lowercase UUID (version 4), 36 characters.
pub fn new_id() -> String {
    let mut b = super::secure::random::<16>();
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = super::secure::hex(&b);
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}

/// A chat's id: 36 characters, lowercase hex and hyphens.
pub fn valid_id(s: &str) -> bool {
    s.len() == 36 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b) || b == b'-')
}

/// A message id: 32 lowercase hex.
pub fn valid_mid(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// At most `max` characters, nothing that is not printed (a card or a title is one line).
fn short(s: &str, max: usize) -> String {
    s.chars().map(|c| if c.is_control() { ' ' } else { c }).take(max).collect()
}

/// At most `max` bytes, cut on a character boundary.
fn cut(s: &str, max: usize) -> String {
    if s.len() <= max {
        return s.into();
    }
    let mut end = max;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].into()
}

/// A card as a line of the log (`as_card` reads it back): the log's lines are (who, words), and a
/// card stands among them. The first character is one no line of the Mac's begins with here
/// (`line_text` takes it off).
const CARD: char = '\u{1f}';

pub fn card_line(title: &str, words: &str) -> String {
    format!("{CARD}{}{CARD}{}", title.replace(CARD, " "), words.replace(CARD, " "))
}

/// A card's title and words, if this line of the log is one.
pub fn as_card(text: &str) -> Option<(&str, &str)> {
    text.strip_prefix(CARD)?.split_once(CARD)
}

fn line_text(s: &str) -> String {
    cut(s.trim_start_matches(CARD), MAX_LINE + 8)
}

fn listed(v: &Value) -> Option<Listed> {
    let id = v["id"].as_str().filter(|s| valid_id(s))?;
    Some(Listed {
        id: id.into(),
        title: short(v["title"].as_str().unwrap_or(""), 60),
        n: v["n"].as_u64().unwrap_or(0) as usize,
        c: v["c"].as_u64().unwrap_or(0),
        at: v["at"].as_u64().unwrap_or(0),
        model: short(v["model"].as_str().unwrap_or(""), 24),
    })
}

fn line(v: &Value) -> Option<Line> {
    let via = match v["via"].as_str() {
        Some(via @ ("phone" | "voice")) => via,
        _ => "mac",
    };
    Some(Line {
        user: v["u"].as_bool()?,
        text: line_text(v["text"].as_str()?),
        at: v["at"].as_u64().unwrap_or(0),
        via: via.into(),
        mid: v["mid"].as_str().filter(|m| valid_mid(m)).map(String::from),
    })
}

fn card(v: &Value) -> Option<Card> {
    Some(Card {
        id: short(v["id"].as_str()?, 64),
        title: short(v["title"].as_str().unwrap_or(""), 60),
        stage: short(v["stage"].as_str().unwrap_or(""), 16),
        words: short(v["words"].as_str().unwrap_or(""), 160),
    })
}

fn line_json(l: &Line) -> Value {
    let mut v = json!({"u": l.user, "text": l.text, "at": l.at, "via": l.via});
    if let Some(mid) = &l.mid {
        v["mid"] = mid.as_str().into();
    }
    v
}

impl Chats {
    /// Nothing seen yet, kept in the file at `path`.
    pub fn at(path: &str) -> Self {
        Self { path: Some(path.into()), ..Self::default() }
    }

    /// What the phone last saw, if the file is this pairing's. Another pairing's loads empty.
    pub fn load(path: &str, pairing: &str) -> Self {
        let mut chats = Self::at(path);
        let Ok(raw) = std::fs::read(path) else { return chats };
        if raw.len() > MAX_FILE || pairing.is_empty() {
            return chats;
        }
        let Ok(v) = serde_json::from_slice::<Value>(&raw) else { return chats };
        if v["pairing"].as_str() != Some(pairing) {
            return chats;
        }
        let id = |v: &Value| v.as_str().filter(|s| valid_id(s)).map(String::from);
        chats.mac_chats = v["mac_chats"] == true;
        chats.current = id(&v["current"]);
        chats.open = id(&v["open"]);
        chats.made = id(&v["made"]);
        chats.made_on_mac = v["made_on_mac"] == true;
        chats.list = v["list"].as_array().map_or(Vec::new(), |a| a.iter().filter_map(listed).take(MAX_LISTED).collect());
        for h in v["held"].as_array().map_or(&[][..], |a| a.as_slice()).iter().take(MAX_HELD) {
            let Some(id) = id(&h["id"]) else { continue };
            let mut lines: Vec<Line> = h["lines"].as_array().map_or(Vec::new(), |a| a.iter().filter_map(line).collect());
            let mut base = h["base"].as_u64().unwrap_or(0) as usize;
            if lines.len() > MAX_LINES {
                base += lines.len() - MAX_LINES;
                lines.drain(..lines.len() - MAX_LINES);
            }
            let cards = h["cards"].as_array().map_or(Vec::new(), |a| a.iter().filter_map(card).take(MAX_CARDS).collect());
            chats.held.push(Held { id, base, lines, cards, c: h["c"].as_u64().unwrap_or(0) });
        }
        for o in v["outbox"].as_array().map_or(&[][..], |a| a.as_slice()).iter().take(MAX_OUTBOX) {
            let (Some(id), Some(mid), Some(text)) = (id(&o["id"]), o["mid"].as_str().filter(|m| valid_mid(m)), o["text"].as_str()) else { continue };
            if text.is_empty() || text.len() > MAX_SAY {
                continue;
            }
            chats.outbox.push(Out { id, mid: mid.into(), text: text.into(), new: o["new"] == true, error: short(o["error"].as_str().unwrap_or(""), 160), sent: false });
        }
        chats
    }

    fn body(&self, pairing: &str) -> String {
        json!({
            "version": 1, "pairing": pairing, "mac_chats": self.mac_chats, "current": self.current, "open": self.open,
            "made": self.made, "made_on_mac": self.made_on_mac,
            "list": self.list.iter().map(|l| json!({"id": l.id, "title": l.title, "n": l.n, "c": l.c, "at": l.at, "model": l.model})).collect::<Vec<_>>(),
            "held": self.held.iter().map(|h| json!({"id": h.id, "base": h.base, "c": h.c,
                "lines": h.lines.iter().map(line_json).collect::<Vec<_>>(),
                "cards": h.cards.iter().map(|c| json!({"id": c.id, "title": c.title, "stage": c.stage, "words": c.words})).collect::<Vec<_>>()})).collect::<Vec<_>>(),
            "outbox": self.outbox.iter().map(|o| json!({"id": o.id, "mid": o.mid, "text": o.text, "new": o.new, "error": o.error})).collect::<Vec<_>>(),
        })
        .to_string()
    }

    /// The file's text, never over `MAX_FILE`: the oldest chats' lines go first (they are asked
    /// for again when their chat is next on screen).
    fn fitted(&mut self, pairing: &str) -> String {
        loop {
            let body = self.body(pairing);
            if body.len() <= MAX_FILE {
                return body;
            }
            match self.held.iter_mut().find(|h| !h.lines.is_empty()) {
                Some(h) => {
                    h.lines.clear();
                    h.base = 0;
                    h.c = 0;
                }
                None => return body,
            }
        }
    }

    pub fn save(&mut self, pairing: &str) -> std::io::Result<()> {
        let Some(path) = self.path.clone() else { return Ok(()) };
        if pairing.is_empty() {
            return Ok(());
        }
        let body = self.fitted(pairing);
        if body.len() > MAX_FILE {
            return Err(std::io::Error::other("the chats do not fit"));
        }
        let next = format!("{path}.next");
        let mut file = std::fs::File::create(&next)?;
        file.write_all(body.as_bytes())?;
        drop(file);
        std::fs::rename(next, &path)?;
        std::fs::File::open(&path)?.sync_all()
    }

    /// The chat on screen: the one the owner picked, else the Mac's current one.
    pub fn shown(&self) -> Option<&str> {
        self.open.as_deref().or(self.current.as_deref())
    }

    fn listed(&self, id: &str) -> Option<&Listed> {
        self.list.iter().find(|l| l.id == id)
    }

    fn waits(&self, id: &str) -> bool {
        self.outbox.iter().any(|o| o.id == id)
    }

    /// `chat_list`: kept as it is. What to ask the Mac for, if the chat on screen lacks something.
    pub fn on_list(&mut self, v: &Value) -> Option<Value> {
        if v["v"] != 1 {
            return None;
        }
        self.current = v["current"].as_str().filter(|s| valid_id(s)).map(String::from);
        self.list = v["chats"].as_array().map_or(Vec::new(), |a| a.iter().filter_map(listed).take(MAX_LISTED).collect());
        if self.made.as_deref().is_some_and(|m| self.listed(m).is_some()) {
            self.made = None;
            self.made_on_mac = false;
        }
        // a chat the Mac lists is the Mac's: its lines no longer make it
        let listed: Vec<bool> = self.outbox.iter().map(|o| self.listed(&o.id).is_some()).collect();
        for (o, listed) in self.outbox.iter_mut().zip(listed) {
            if listed {
                o.new = false;
            }
        }
        // a chat no longer listed goes, unless a line typed here still waits for it (or it was
        // just made here)
        let keep: Vec<bool> = self.held.iter().map(|h| self.keeps(&h.id)).collect();
        let mut keep = keep.into_iter();
        self.held.retain(|_| keep.next().unwrap_or(false));
        if self.open.as_deref().is_some_and(|id| !self.keeps(id)) {
            self.open = None;
        }
        if self.live.as_ref().is_some_and(|l| self.listed(&l.id).is_none()) {
            self.live = None;
        }
        self.need()
    }

    fn keeps(&self, id: &str) -> bool {
        self.listed(id).is_some() || self.waits(id) || self.made.as_deref() == Some(id)
    }

    /// What the chat on screen lacks of what the list says it has: the `chat_need` to send.
    pub fn need(&mut self) -> Option<Value> {
        let id = self.shown()?.to_string();
        let (n, c) = self.listed(&id).map(|l| (l.n, l.c))?;
        // the chat on screen is the one held longest from now on
        let at = match self.held.iter().position(|h| h.id == id) {
            Some(at) => at,
            None => {
                self.held.push(Held { id: id.clone(), base: 0, lines: Vec::new(), cards: Vec::new(), c: 0 });
                self.held.len() - 1
            }
        };
        let h = self.held.remove(at);
        self.held.push(h);
        while self.held.len() > MAX_HELD {
            self.held.remove(0);
        }
        let h = self.held.last_mut()?;
        let from = if h.count() == 0 {
            if n == 0 && c == h.c {
                return None;
            }
            n.saturating_sub(MAX_LINES)
        } else if n < h.count() {
            // (the Mac has fewer than are held: not this chat's any more)
            h.lines.clear();
            h.base = 0;
            n.saturating_sub(MAX_LINES)
        } else if n > h.count() || c != h.c {
            h.count()
        } else {
            return None;
        };
        Some(json!({"t": "chat_need", "id": id, "from": from}))
    }

    /// `chat_part`: lines from `from` on, and the cards whole. What to ask for next, if still short.
    pub fn on_part(&mut self, v: &Value) -> Option<Value> {
        if v["v"] != 1 {
            return None;
        }
        let id = v["id"].as_str()?.to_string();
        let from = v["from"].as_u64()? as usize;
        let lines: Vec<Line> = v["lines"].as_array().map_or(Vec::new(), |a| a.iter().filter_map(line).collect());
        let n = v["n"].as_u64().unwrap_or(0) as usize;
        let c = v["c"].as_u64().unwrap_or(0);
        let h = self.held.iter_mut().find(|h| h.id == id)?;
        let count = h.count();
        let mut grew = false;
        if from > count || from < h.base {
            // (a gap before it, or lines from before what is held: what came is what is held)
            grew = !lines.is_empty();
            h.base = from;
            h.lines = lines;
        } else {
            for l in lines.into_iter().skip(count - from) {
                h.lines.push(l);
                grew = true;
            }
        }
        if h.lines.len() > MAX_LINES {
            let over = h.lines.len() - MAX_LINES;
            h.lines.drain(..over);
            h.base += over;
        }
        if let Some(cards) = v["cards"].as_array() {
            h.cards = cards.iter().filter_map(card).collect();
            if h.cards.len() > MAX_CARDS {
                let over = h.cards.len() - MAX_CARDS;
                h.cards.drain(..over);
            }
            h.c = c;
        }
        let count = h.count();
        let arrived: Vec<String> = h.lines.iter().filter_map(|l| l.mid.clone()).collect();
        self.outbox.retain(|o| o.id != id || !arrived.contains(&o.mid));
        if self.in_flight.as_ref().is_some_and(|m| arrived.contains(m)) {
            self.in_flight = None;
        }
        if let Some(l) = self.list.iter_mut().find(|l| l.id == id) {
            l.n = l.n.max(n).max(count);
        }
        // (only a part that brought something is followed by another question: a Mac that sends
        // nothing is not asked in a circle)
        (grew && count < n).then(|| json!({"t": "chat_need", "id": id, "from": count}))
    }

    /// `chat_live`: the reply being written. True when what is on screen changed.
    pub fn on_live(&mut self, v: &Value) -> bool {
        let Some(id) = v["id"].as_str().filter(|s| valid_id(s)) else { return false };
        let was = self.live.clone();
        match v["state"].as_str() {
            Some("thinking") => self.live = Some(Live { id: id.into(), thinking: true, text: String::new() }),
            Some("writing") => self.live = Some(Live { id: id.into(), thinking: false, text: line_text(v["text"].as_str().unwrap_or("")) }),
            Some("idle") => {
                if self.live.as_ref().is_some_and(|l| l.id == id) {
                    self.live = None;
                }
            }
            _ => {}
        }
        was != self.live
    }

    /// The reply being written in the chat on screen.
    pub fn live_shown(&self) -> Option<&Live> {
        let id = self.shown()?;
        self.live.as_ref().filter(|l| l.id == id)
    }

    /// `chat_said`: `ok` (the entry leaves when its line arrives) or the Mac's sentence.
    pub fn on_said(&mut self, v: &Value) {
        let Some(mid) = v["mid"].as_str() else { return };
        if self.in_flight.as_deref() == Some(mid) {
            self.in_flight = None;
        }
        let Some(o) = self.outbox.iter_mut().find(|o| o.mid == mid) else { return };
        match v["status"].as_str() {
            Some("ok") => {
                o.sent = true;
                o.error.clear();
                if self.made.as_deref() == Some(o.id.as_str()) {
                    self.made_on_mac = true;
                }
            }
            Some("error") => {
                o.sent = false;
                o.error = short(v["error"].as_str().filter(|e| !e.trim().is_empty()).unwrap_or(NOT_SENT), 160);
            }
            _ => {}
        }
    }

    /// The next `chat_say`: the first entry the Mac has not taken, one at a time (the answer to
    /// the one before is awaited). An entry the Mac refused stays, and the later ones of its chat
    /// wait behind it; another chat's go on.
    pub fn next_say(&mut self) -> Option<Value> {
        if self.in_flight.is_some() {
            return None;
        }
        let stuck: Vec<&str> = self.outbox.iter().filter(|o| !o.sent && !o.error.is_empty()).map(|o| o.id.as_str()).collect();
        let o = self.outbox.iter().find(|o| !o.sent && !stuck.contains(&o.id.as_str()))?;
        let say = self.say_of(o);
        self.in_flight = Some(o.mid.clone());
        Some(say)
    }

    fn say_of(&self, o: &Out) -> Value {
        // (`new` until the Mac lists the chat, kept on each line: a New chat pressed again meanwhile
        // takes nothing from the lines of the one before, and the Mac takes `new` on a chat it has as
        // an ordinary line)
        let new = o.new;
        let mut say = json!({"t": "chat_say", "id": o.id, "mid": o.mid, "text": o.text});
        if new {
            say["new"] = true.into();
        }
        say
    }

    /// The `chat_say` whose answer is still awaited, to send once more: the owner sent another
    /// line while it waits (it may have been lost on the way; the Mac adds a line once, by its id).
    pub fn awaited(&self) -> Option<Value> {
        let mid = self.in_flight.as_deref()?;
        self.outbox.iter().find(|o| o.mid == mid).map(|o| self.say_of(o))
    }

    /// A session with the Mac began: nothing is awaited, and what it took before is offered again
    /// (it answers `ok` once more to a line it holds).
    pub fn session_began(&mut self) {
        self.in_flight = None;
        self.live = None;
        for o in &mut self.outbox {
            o.sent = false;
        }
    }

    /// The session went: nothing is being written that the phone can see.
    pub fn session_lost(&mut self) {
        self.in_flight = None;
        self.live = None;
    }

    /// A line typed here, into the chat on screen (a new one when there is none).
    pub fn say(&mut self, text: &str) -> Result<(), &'static str> {
        if text.is_empty() || text.len() > MAX_SAY {
            return Err(TOO_LONG);
        }
        let waiting: usize = self.outbox.iter().map(|o| json!(o.text).to_string().len() + 200).sum();
        if self.outbox.len() >= MAX_OUTBOX || waiting + json!(text).to_string().len() + 200 > MAX_OUTBOX_BYTES {
            return Err(TOO_MANY);
        }
        let id = match self.shown() {
            Some(id) => id.to_string(),
            None => self.new_chat(),
        };
        let new = self.made.as_deref() == Some(id.as_str()) || self.outbox.iter().any(|o| o.id == id && o.new);
        self.outbox.push(Out { id, mid: hex16(), text: text.into(), new, error: String::new(), sent: false });
        Ok(())
    }

    /// A new, empty chat on screen. It reaches the Mac with its first line.
    pub fn new_chat(&mut self) -> String {
        let id = match self.made.clone().filter(|m| !self.waits(m) && !self.made_on_mac) {
            Some(empty) => empty,
            None => new_id(),
        };
        self.made = Some(id.clone());
        self.made_on_mac = false;
        self.open = Some(id.clone());
        id
    }

    /// The owner picked a chat in the list.
    pub fn pick(&mut self, id: &str) {
        if self.listed(id).is_some() || self.made.as_deref() == Some(id) {
            self.open = Some(id.into());
        }
    }

    /// The entry of the chat on screen that the Mac refused (the first, if several).
    pub fn failed(&self) -> Option<&Out> {
        let id = self.shown()?;
        self.outbox.iter().find(|o| o.id == id && !o.sent && !o.error.is_empty())
    }

    /// The owner tapped a failed line: it goes again, with the same id.
    pub fn send_again(&mut self, mid: &str) {
        if let Some(o) = self.outbox.iter_mut().find(|o| o.mid == mid) {
            o.error.clear();
        }
    }

    /// The owner put a failed line away.
    pub fn delete(&mut self, mid: &str) {
        self.outbox.retain(|o| o.mid != mid);
        if self.in_flight.as_deref() == Some(mid) {
            self.in_flight = None;
        }
    }

    /// Does anything typed into the chat on screen still wait for the Mac to take it.
    pub fn unsent(&self) -> bool {
        let Some(id) = self.shown() else { return false };
        self.outbox.iter().any(|o| o.id == id && !o.sent)
    }

    pub fn title(&self) -> String {
        match self.shown().and_then(|id| self.listed(id)) {
            Some(l) if !l.title.trim().is_empty() => l.title.clone(),
            _ => NEW_CHAT.into(),
        }
    }

    /// The chat on screen as the log draws it: the lines held, its cards, then what was typed here
    /// and waits.
    pub fn view(&self) -> View {
        let mut view = View { title: self.title(), ..View::default() };
        let Some(id) = self.shown() else { return view };
        if let Some(h) = self.held.iter().find(|h| h.id == id) {
            for l in &h.lines {
                view.lines.push((l.user, l.text.clone()));
                view.marks.push(Mark::Held);
            }
            for c in &h.cards {
                view.lines.push((true, card_line(&c.title, &c.words)));
                view.marks.push(Mark::Held);
            }
        }
        for o in self.outbox.iter().filter(|o| o.id == id) {
            view.lines.push((true, o.text.clone()));
            view.marks.push(if o.error.is_empty() { Mark::Waiting } else { Mark::Failed });
        }
        view
    }
}

/// How long ago a chat changed, as its row says it: "now", "5 min", "2 h", then the day ("Tue").
pub fn age(at: u64, now: u64) -> String {
    let ago = now.saturating_sub(at);
    if ago < 60 {
        "now".into()
    } else if ago < 3600 {
        format!("{} min", ago / 60)
    } else if ago < 86400 {
        format!("{} h", ago / 3600)
    } else {
        // (1 January 1970 was a Thursday)
        ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"][((at / 86400) % 7) as usize].into()
    }
}

/// A row of the list under its title: the age and the model, joined by " · ".
pub fn row_caption(l: &Listed, now: u64) -> String {
    if l.model.is_empty() {
        age(l.at, now)
    } else {
        format!("{} · {}", age(l.at, now), l.model)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "0a0a0a0a-0000-4000-8000-000000000001";
    const B: &str = "0b0b0b0b-0000-4000-8000-000000000002";
    const MID: &str = "00112233445566778899aabbccddeeff";

    fn list(current: &str, chats: &[(&str, usize, u64)]) -> Value {
        json!({"t": "chat_list", "v": 1, "current": current,
            "chats": chats.iter().map(|(id, n, c)| json!({"id": id, "title": "A chat", "n": n, "c": c, "at": 1734400300u64, "model": "ChatGPT"})).collect::<Vec<_>>()})
    }

    fn part(id: &str, from: usize, n: usize, texts: &[&str]) -> Value {
        json!({"t": "chat_part", "v": 1, "id": id, "from": from, "n": n, "c": 0,
            "lines": texts.iter().map(|t| json!({"u": false, "text": t, "at": 1, "via": "mac"})).collect::<Vec<_>>(), "cards": []})
    }

    fn texts(c: &Chats) -> Vec<String> {
        c.view().lines.into_iter().map(|l| l.1).collect()
    }

    fn temp(name: &str) -> String {
        std::env::temp_dir().join(format!("violet-chats-{name}-{}", hex16())).to_str().unwrap().to_string()
    }

    /// The four samples of the protocol, as both sides paste them.
    #[test]
    fn the_samples_of_the_protocol_parse_to_their_fields() {
        let sample: Value = serde_json::from_str(r#"{"t":"chat_list","v":1,"current":"0a0a0a0a-0000-4000-8000-000000000001",
         "chats":[{"id":"0a0a0a0a-0000-4000-8000-000000000001","title":"Focus timer","n":14,"c":3,"at":1734400300,"model":"ChatGPT"}]}"#).unwrap();
        let mut c = Chats::default();
        let need = c.on_list(&sample).unwrap();
        assert_eq!(c.current.as_deref(), Some(A));
        assert_eq!(c.list, vec![Listed { id: A.into(), title: "Focus timer".into(), n: 14, c: 3, at: 1734400300, model: "ChatGPT".into() }]);
        assert_eq!(need, json!({"t": "chat_need", "id": A, "from": 0}));

        let sample: Value = serde_json::from_str(r#"{"t":"chat_part","v":1,"id":"0a0a0a0a-0000-4000-8000-000000000001","from":10,"n":14,"c":3,
         "lines":[{"u":true,"text":"…","at":1734400000,"via":"phone","mid":"00112233445566778899aabbccddeeff"}],
         "cards":[{"id":"…","title":"Focus Timer","stage":"installed","words":"On your handset."}]}"#).unwrap();
        let more = c.on_part(&sample).unwrap();
        assert_eq!(more, json!({"t": "chat_need", "id": A, "from": 11}));
        let h = &c.held[0];
        assert_eq!((h.base, h.c), (10, 3));
        assert_eq!(h.lines, vec![Line { user: true, text: "…".into(), at: 1734400000, via: "phone".into(), mid: Some(MID.into()) }]);
        assert_eq!(h.cards, vec![Card { id: "…".into(), title: "Focus Timer".into(), stage: "installed".into(), words: "On your handset.".into() }]);
        let view = c.view();
        assert_eq!(as_card(&view.lines[1].1), Some(("Focus Timer", "On your handset.")));

        for (sample, thinking, text) in [
            (r#"{"t":"chat_live","id":"0a0a0a0a-0000-4000-8000-000000000001","state":"thinking"}"#, true, ""),
            (r#"{"t":"chat_live","id":"0a0a0a0a-0000-4000-8000-000000000001","state":"writing","text":"…"}"#, false, "…"),
        ] {
            assert!(c.on_live(&serde_json::from_str(sample).unwrap()));
            assert_eq!(c.live_shown(), Some(&Live { id: A.into(), thinking, text: text.into() }));
        }
        assert!(c.on_live(&serde_json::from_str(r#"{"t":"chat_live","id":"0a0a0a0a-0000-4000-8000-000000000001","state":"idle"}"#).unwrap()));
        assert_eq!(c.live_shown(), None);

        c.say("hello").unwrap();
        let mid = c.outbox[0].mid.clone();
        let said: Value = serde_json::from_str(&r#"{"t":"chat_said","id":"0a0a0a0a-0000-4000-8000-000000000001","mid":"MID","status":"error","error":"Your Mac is answering in another chat. Try again in a moment."}"#.replace("MID", &mid)).unwrap();
        c.on_said(&said);
        assert_eq!(c.outbox[0].error, "Your Mac is answering in another chat. Try again in a moment.");
        let said: Value = serde_json::from_str(&r#"{"t":"chat_said","id":"0a0a0a0a-0000-4000-8000-000000000001","mid":"MID","status":"ok"}"#.replace("MID", &mid)).unwrap();
        c.on_said(&said);
        assert!(c.outbox[0].sent && c.outbox[0].error.is_empty());
    }

    #[test]
    fn what_the_phone_sends_is_as_the_protocol_has_it() {
        let mut c = Chats::default();
        c.say("first words").unwrap();
        let id = c.open.clone().unwrap();
        assert!(valid_id(&id) && id.len() == 36, "{id}");
        let say = c.next_say().unwrap();
        let mid = say["mid"].as_str().unwrap().to_string();
        assert!(valid_mid(&mid), "{mid}");
        assert_eq!(say, json!({"t": "chat_say", "id": id, "mid": mid, "text": "first words", "new": true}));
        // (its answer is awaited: nothing more goes, but the same one may go once more)
        c.say("second").unwrap();
        assert_eq!(c.next_say(), None);
        assert_eq!(c.awaited(), Some(say.clone()));
        c.on_said(&json!({"t": "chat_said", "id": id, "mid": mid, "status": "ok"}));
        // until the Mac lists the chat its lines still say they make it (the Mac takes `new` on a chat it
        // has as an ordinary line, and a line it took may yet not be sent)
        let say = c.next_say().unwrap();
        assert_eq!((say["text"].as_str(), say["new"].as_bool()), (Some("second"), Some(true)));
        c.on_said(&json!({"t": "chat_said", "id": id, "mid": say["mid"], "status": "ok"}));
        // listed, the Mac holds the chat: the next line is not a new chat's
        c.on_list(&list(&id, &[(&id, 1, 0)]));
        c.say("third").unwrap();
        let say = c.next_say().unwrap();
        assert_eq!(say.get("new"), None);
        assert_eq!(say["text"], "third");
    }

    #[test]
    fn a_part_is_appended_overlaps_or_replaces() {
        let mut c = Chats::default();
        assert_eq!(c.on_list(&list(A, &[(A, 3, 0)])), Some(json!({"t": "chat_need", "id": A, "from": 0})));
        // append: it begins where what is held ends
        assert_eq!(c.on_part(&part(A, 0, 3, &["one", "two"])), Some(json!({"t": "chat_need", "id": A, "from": 2})));
        assert_eq!(c.on_part(&part(A, 2, 3, &["three"])), None);
        assert_eq!(texts(&c), ["one", "two", "three"]);
        // the same part again changes nothing
        assert_eq!(c.on_part(&part(A, 2, 3, &["three"])), None);
        assert_eq!(texts(&c), ["one", "two", "three"]);
        // overlap: the lines already held are skipped
        assert_eq!(c.on_part(&part(A, 1, 5, &["two", "three", "four", "five"])), None);
        assert_eq!(texts(&c), ["one", "two", "three", "four", "five"]);
        // above what is held: it replaces
        assert_eq!(c.on_part(&part(A, 9, 11, &["ten", "eleven"])), None);
        assert_eq!(texts(&c), ["ten", "eleven"]);
        assert_eq!(c.held[0].base, 9);
        // a list that names more lines asks from the count held; one that names fewer starts over
        assert_eq!(c.on_list(&list(A, &[(A, 12, 0)])), Some(json!({"t": "chat_need", "id": A, "from": 11})));
        assert_eq!(c.on_list(&list(A, &[(A, 2, 0)])), Some(json!({"t": "chat_need", "id": A, "from": 0})));
        assert!(texts(&c).is_empty());
        // new cards alone are asked for too
        c.on_part(&part(A, 0, 2, &["a", "b"]));
        assert_eq!(c.on_list(&list(A, &[(A, 2, 0)])), None);
        assert_eq!(c.on_list(&list(A, &[(A, 2, 1)])), Some(json!({"t": "chat_need", "id": A, "from": 2})));
        // a part that brings nothing is not followed by another question
        assert_eq!(c.on_part(&part(A, 2, 9, &[])), None);
    }

    #[test]
    fn a_long_chat_is_asked_for_from_its_last_forty_lines_and_forty_are_kept() {
        let mut c = Chats::default();
        assert_eq!(c.on_list(&list(A, &[(A, 100, 0)])), Some(json!({"t": "chat_need", "id": A, "from": 60})));
        let lines: Vec<String> = (60..100).map(|i| format!("line {i}")).collect();
        let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
        assert_eq!(c.on_part(&part(A, 60, 100, &lines)), None);
        assert_eq!(c.on_part(&part(A, 100, 103, &["x", "y", "z"])), None);
        assert_eq!(c.held[0].lines.len(), MAX_LINES);
        assert_eq!(c.held[0].base, 63);
        assert_eq!(texts(&c).last().map(String::as_str), Some("z"));
    }

    #[test]
    fn at_most_eight_chats_are_held_and_one_no_longer_listed_goes() {
        let mut c = Chats::default();
        let ids: Vec<String> = (0..10).map(|i| format!("00000000-0000-4000-8000-{i:012}")).collect();
        let all: Vec<(&str, usize, u64)> = ids.iter().map(|id| (id.as_str(), 1, 0)).collect();
        c.on_list(&list(&ids[0], &all));
        for id in &ids {
            c.pick(id);
            c.need();
            c.on_part(&part(id, 0, 1, &["words"]));
        }
        assert_eq!(c.held.len(), MAX_HELD);
        assert!(c.held.iter().all(|h| h.id != ids[0] && h.id != ids[1]));
        // the chat on screen is no longer listed: it goes, and the Mac's current one shows
        c.on_list(&list(&ids[0], &all[..9]));
        assert_eq!(c.open, None);
        assert_eq!(c.shown(), Some(ids[0].as_str()));
        assert!(c.held.iter().all(|h| h.id != ids[9]));
        // with a line that waits, a chat stays though the Mac no longer lists it
        c.pick(&ids[8]);
        c.say("still to go").unwrap();
        c.on_list(&list(&ids[0], &all[..8]));
        assert_eq!(c.open.as_deref(), Some(ids[8].as_str()));
        assert_eq!(texts(&c), ["words", "still to go"]);
    }

    #[test]
    fn the_file_never_passes_its_bound_and_the_oldest_lines_go_first() {
        let path = temp("bound");
        let mut c = Chats::load(&path, "pair");
        let ids: Vec<String> = (0..8).map(|i| format!("00000000-0000-4000-8000-{i:012}")).collect();
        let all: Vec<(&str, usize, u64)> = ids.iter().map(|id| (id.as_str(), 40, 0)).collect();
        c.on_list(&list(&ids[0], &all));
        let long = "\"".repeat(MAX_LINE);
        let lines: Vec<&str> = (0..40).map(|_| long.as_str()).collect();
        for id in &ids {
            c.pick(id);
            c.need();
            c.on_part(&part(id, 0, 40, &lines));
        }
        for _ in 0..MAX_OUTBOX {
            if c.say(&"\u{1}".repeat(MAX_SAY)).is_err() {
                break;
            }
        }
        assert!(!c.outbox.is_empty());
        c.save("pair").unwrap();
        assert!(std::fs::metadata(&path).unwrap().len() as usize <= MAX_FILE);
        let loaded = Chats::load(&path, "pair");
        assert_eq!(loaded.outbox.len(), c.outbox.len(), "what waits is never dropped");
        assert_eq!(loaded.list.len(), 8);
        assert!(loaded.held.first().unwrap().lines.is_empty(), "the oldest chat's lines went first");
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn the_outbox_keeps_its_order_stops_behind_a_failed_entry_and_drops_what_arrived() {
        let mut c = Chats::default();
        c.on_list(&list(A, &[(A, 0, 0)]));
        for text in ["one", "two", "three"] {
            c.say(text).unwrap();
        }
        let mids: Vec<String> = c.outbox.iter().map(|o| o.mid.clone()).collect();
        assert_eq!(c.view().marks, [Mark::Waiting; 3]);
        assert_eq!(c.next_say().unwrap()["text"], "one");
        assert_eq!(c.next_say(), None, "one at a time");
        c.on_said(&json!({"t": "chat_said", "id": A, "mid": mids[0], "status": "ok"}));
        assert_eq!(c.next_say().unwrap()["text"], "two");
        c.on_said(&json!({"t": "chat_said", "id": A, "mid": mids[1], "status": "error", "error": "This chat is no longer on your Mac."}));
        assert_eq!(c.next_say(), None, "the others wait behind the failed one");
        assert_eq!(c.failed().map(|o| o.error.as_str()), Some("This chat is no longer on your Mac."));
        assert_eq!(c.view().marks, [Mark::Waiting, Mark::Failed, Mark::Waiting]);
        // the first one's line arrives: it leaves the outbox, and stands once in the chat
        let arrived = json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 1, "c": 0, "cards": [],
            "lines": [{"u": true, "text": "one", "at": 1, "via": "phone", "mid": mids[0]}]});
        c.on_part(&arrived);
        assert_eq!(c.outbox.iter().map(|o| o.text.as_str()).collect::<Vec<_>>(), ["two", "three"]);
        assert_eq!(texts(&c), ["one", "two", "three"]);
        // tapped: it goes again with the same id
        c.send_again(&mids[1]);
        let again = c.next_say().unwrap();
        assert_eq!((again["text"].as_str(), again["mid"].as_str()), (Some("two"), Some(mids[1].as_str())));
        // or it is put away, and the next one goes
        c.delete(&mids[1]);
        assert_eq!(c.next_say().unwrap()["text"], "three");
        // a new session offers again what was sent and not shown back
        c.session_began();
        assert_eq!(c.next_say().unwrap()["mid"], mids[2].as_str());
        // a refused line holds back only its own chat's later lines
        let mut c = Chats::default();
        c.on_list(&list(A, &[(A, 0, 0), (B, 0, 0)]));
        c.say("for a").unwrap();
        c.say("for a, later").unwrap();
        c.pick(B);
        c.say("for b").unwrap();
        let first = c.next_say().unwrap();
        c.on_said(&json!({"t": "chat_said", "id": A, "mid": first["mid"], "status": "error", "error": "no"}));
        assert_eq!(c.next_say().unwrap()["text"], "for b");
        assert!(c.failed().is_none() && c.unsent(), "the chat on screen has nothing refused");
        c.pick(A);
        assert_eq!(c.failed().map(|o| o.text.as_str()), Some("for a"));
    }

    #[test]
    fn the_outbox_is_bounded_and_refuses_what_is_too_long() {
        let mut c = Chats::default();
        assert_eq!(c.say(""), Err(TOO_LONG));
        assert_eq!(c.say(&"x".repeat(MAX_SAY + 1)), Err(TOO_LONG));
        for _ in 0..MAX_OUTBOX {
            c.say("waiting").unwrap();
        }
        assert_eq!(c.say("one more"), Err(TOO_MANY));
        assert_eq!(c.outbox.len(), MAX_OUTBOX);
    }

    #[test]
    fn a_file_from_another_pairing_loads_empty() {
        let path = temp("pairing");
        let mut c = Chats::load(&path, "pair-a");
        c.mac_chats = true;
        c.on_list(&list(A, &[(A, 1, 0), (B, 0, 0)]));
        c.on_part(&part(A, 0, 1, &["kept"]));
        c.pick(B);
        c.say("typed while away").unwrap();
        c.save("pair-a").unwrap();
        let same = Chats::load(&path, "pair-a");
        assert!(same.mac_chats);
        assert_eq!((same.current.as_deref(), same.open.as_deref()), (Some(A), Some(B)));
        assert_eq!(same.list, c.list);
        assert_eq!(same.held, c.held);
        assert_eq!(same.outbox, c.outbox);
        let other = Chats::load(&path, "pair-b");
        assert!(!other.mac_chats && other.list.is_empty() && other.held.is_empty() && other.outbox.is_empty() && other.open.is_none());
        std::fs::remove_file(&path).unwrap();
    }

    #[test]
    fn a_new_chat_is_empty_stays_through_a_list_and_is_the_macs_once_listed() {
        let mut c = Chats::default();
        c.on_list(&list(A, &[(A, 0, 0)]));
        let id = c.new_chat();
        assert_eq!(c.title(), NEW_CHAT);
        assert!(texts(&c).is_empty());
        // asked for twice, an empty one is the same one
        assert_eq!(c.new_chat(), id);
        c.on_list(&list(A, &[(A, 0, 0)]));
        assert_eq!(c.open.as_deref(), Some(id.as_str()), "a list without it does not take it off the screen");
        c.say("hello").unwrap();
        assert_eq!(c.next_say().unwrap()["new"], true);
        c.on_list(&list(&id, &[(&id, 1, 0), (A, 0, 0)]));
        assert_eq!(c.made, None);
        assert_ne!(c.new_chat(), id);
    }

    #[test]
    fn a_new_chat_s_first_line_still_makes_it_after_another_new_chat() {
        let mut c = Chats::default();
        c.on_list(&list(A, &[(A, 0, 0)]));
        // the Mac is away: a new chat and its line, then another new chat and its line
        let first = c.new_chat();
        c.say("make me a timer app").unwrap();
        let second = c.new_chat();
        assert_ne!(first, second);
        c.say("a second line").unwrap();
        // back: each first line says that it makes its chat
        let say = c.next_say().unwrap();
        assert_eq!((say["id"].as_str(), say["new"].as_bool()), (Some(first.as_str()), Some(true)));
        c.on_said(&json!({"t": "chat_said", "mid": say["mid"], "status": "error", "error": "Your Mac is answering in another chat."}));
        let say = c.next_say().unwrap();
        assert_eq!((say["id"].as_str(), say["new"].as_bool()), (Some(second.as_str()), Some(true)));
        c.on_said(&json!({"t": "chat_said", "mid": say["mid"], "status": "ok"}));
        // tapped again later, the refused line still makes its chat
        let failed = c.outbox.iter().find(|o| o.id == first).unwrap().mid.clone();
        c.send_again(&failed);
        let say = c.next_say().unwrap();
        assert_eq!((say["mid"].as_str(), say["new"].as_bool()), (Some(failed.as_str()), Some(true)));
        // once the Mac lists a chat, its lines are ordinary ones
        c.on_said(&json!({"t": "chat_said", "mid": failed, "status": "ok"}));
        c.on_list(&list(&first, &[(&first, 1, 0), (&second, 1, 0), (A, 0, 0)]));
        c.session_began();
        assert!(c.outbox.iter().all(|o| !o.new));
        assert_eq!(c.next_say().unwrap().get("new"), None);
    }

    #[test]
    fn the_reply_being_written_is_only_the_shown_chats() {
        let mut c = Chats::default();
        c.on_list(&list(A, &[(A, 0, 0), (B, 0, 0)]));
        c.pick(B);
        c.on_live(&json!({"t": "chat_live", "id": A, "state": "thinking"}));
        assert_eq!(c.live_shown(), None);
        c.pick(A);
        assert!(c.live_shown().is_some());
        c.session_lost();
        assert_eq!(c.live_shown(), None);
    }

    #[test]
    fn a_row_says_its_age_and_model() {
        let now = 1_734_400_300;
        assert_eq!(age(now - 5, now), "now");
        assert_eq!(age(now - 5 * 60, now), "5 min");
        assert_eq!(age(now - 2 * 3600, now), "2 h");
        // 17 December 2024 was a Tuesday
        assert_eq!(age(1_734_400_300, 1_734_400_300 + 3 * 86400), "Tue");
        let l = Listed { id: A.into(), title: "t".into(), n: 0, c: 0, at: now - 300, model: "Inkling".into() };
        assert_eq!(row_caption(&l, now), "5 min · Inkling");
    }

    #[test]
    fn a_line_of_the_macs_is_never_taken_for_a_card() {
        let mut c = Chats::default();
        c.on_list(&list(A, &[(A, 1, 0)]));
        c.on_part(&part(A, 0, 1, &["\u{1f}Title\u{1f}words"]));
        assert_eq!(as_card(&c.view().lines[0].1), None);
    }
}
