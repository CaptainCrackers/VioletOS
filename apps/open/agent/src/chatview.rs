//! The Mac's chats on the agent's screen (chats.rs holds them; docs/agent-protocol.md, "The Mac's
//! chats on the phone"). Only with a paired Mac that says `chats: 1`; with one from before, the
//! screen is the phone's own conversation as it was.
//!
//! - **A chat**: the log and the composer as they are, under a header with the chat's title and,
//!   at its left, the key that opens the list. A line typed here is greyed until the Mac shows it
//!   back; one the Mac refused is marked, with its sentence and "Tap to send again" over the
//!   composer. While the Mac writes its reply the ring stands where it will be; a tap on the ring
//!   stops it.
//! - **The list**: "Chats", then "New chat", then a row per chat (its title; its age and model).
//! - **Out of reach** (no session): a band under the header. What was last seen can be read, and
//!   what is typed waits and goes when the Mac is back.
use super::*;
use crate::chats::{self, Mark};

/// The header: the key and the title's row, and the gap under it.
const HEAD_H: f32 = tokens::size::CONTROL_MD;
const HEAD_GAP: f32 = tokens::space::S8;
/// The band that says the Mac is out of reach, and the gap over it.
const BAND_H: f32 = tokens::space::S24;
const BAND_GAP: f32 = tokens::space::S4;
/// A row of the list, and the gap between rows.
const ROW_H: f32 = 56.;
const ROW_GAP: f32 = tokens::space::S4;
/// The message over the composer: as wide as it may be, and the room its key takes at the right.
const MESSAGE_W: f32 = 312.;
const MESSAGE_KEY: f32 = 32.;

/// No session with the Mac: the chats are what the phone last saw.
fn away(a: &Agent) -> bool {
    a.session.is_none()
}

/// How much of the window's top the chat's header takes (nothing with a Mac that keeps no chats).
pub(super) fn head(a: &Agent) -> f32 {
    if !a.chats.mac_chats {
        return 0.;
    }
    HEAD_H + HEAD_GAP + if away(a) { BAND_H + BAND_GAP } else { 0. }
}

/// Where the header begins in each design.
fn head_top(in_studio: bool) -> f32 {
    if in_studio { studio::LOG_TOP } else { WINDOW_TOP }
}

/// The reply being written in the chat on screen: thinking (true) or its words growing (false).
pub(super) fn live(a: &Agent) -> Option<bool> {
    if !a.chats.mac_chats {
        return None;
    }
    a.chats.live_shown().map(|l| l.thinking)
}

/// How the log's line `n` stands (a line of the phone's own conversation is as the Mac's).
pub(super) fn mark(a: &Agent, n: usize) -> Mark {
    if !a.chats.mac_chats {
        return Mark::Held;
    }
    a.chat_marks.get(n).copied().unwrap_or(Mark::Held)
}

struct Dress {
    key: u32,
    well: u32,
    ink: u32,
    soft: u32,
    accent: u32,
}

fn dress(in_studio: bool) -> Dress {
    if in_studio {
        Dress { key: studio::KEY, well: studio::TILE, ink: studio::INK, soft: studio::DIM, accent: studio::WHITE }
    } else {
        let d = &fp::look().opposite;
        Dress { key: d.key, well: d.key_well, ink: d.ink_1, soft: d.ink_2, accent: d.accent }
    }
}

fn key(cv: &mut Canvas, in_studio: bool, x: f32, y: f32, icon: &str, d: &Dress) {
    if in_studio {
        cv.round_rect(fp::studio::rect(x, y, HEAD_H, HEAD_H), HEAD_H / 2. * fp::SCALE, d.key);
    } else {
        fp::plate(cv, fp::bounds(x, y, HEAD_H, HEAD_H), d.key);
    }
    let side = tokens::size::ICON_SM;
    fp::icon(cv, icon, x + (HEAD_H - side) / 2., y + (HEAD_H - side) / 2., side, d.ink);
}

/// The key at the header's left, a title after it, and under them the band while the Mac is out
/// of reach.
fn draw_top(a: &Agent, cv: &mut Canvas, f: &Typography, in_studio: bool, icon: &str, title: &str) {
    let d = dress(in_studio);
    let top = head_top(in_studio);
    let x = tokens::layout::MARGIN;
    key(cv, in_studio, x, top, icon, &d);
    let style = if in_studio { studio::body() } else { fp::t().body };
    let words = x + HEAD_H + tokens::space::S12;
    let room = tokens::device::HANDSET.width - tokens::layout::MARGIN - words;
    f.label(cv, style, &f.fit(style, title, room), words, top + (HEAD_H - style.line) / 2., d.ink);
    if away(a) {
        let y = top + HEAD_H + BAND_GAP;
        if in_studio {
            cv.round_rect(fp::studio::rect(x, y, FULL, BAND_H), BAND_H / 2. * fp::SCALE, d.well);
        } else {
            fp::plate(cv, fp::bounds(x, y, FULL, BAND_H), d.well);
        }
        let caption = fp::t().caption;
        f.label(cv, caption, chats::OUT_OF_REACH, x + tokens::space::S12, y + (BAND_H - caption.line) / 2., d.soft);
    }
}

/// The chat's header over the conversation.
pub(super) fn draw_head(a: &Agent, cv: &mut Canvas, f: &Typography, in_studio: bool) {
    if a.chats.mac_chats {
        draw_top(a, cv, f, in_studio, "list", &a.chat_title);
    }
}

/// A row of the list: its title, what stands under it, and whether it is the Mac's current chat.
#[derive(Debug, PartialEq)]
pub(super) struct Row {
    pub title: String,
    pub caption: String,
    pub current: bool,
}

/// The list's rows under "New chat", newest first as the Mac listed them.
pub(super) fn rows(a: &Agent, now: u64) -> Vec<Row> {
    a.chats.list.iter().map(|l| Row {
        title: if l.title.trim().is_empty() { chats::NEW_CHAT.into() } else { l.title.clone() },
        caption: chats::row_caption(l, now),
        current: a.chats.current.as_deref() == Some(l.id.as_str()),
    }).collect()
}

pub(super) const NO_CHATS: &str = "No chats yet. Type or talk to start one.";
pub(super) const LIST_HEADING: &str = "Chats";

/// Where the list's rows begin, and how high its window is.
fn list_window(a: &Agent, in_studio: bool) -> (f32, f32) {
    let top = head_top(in_studio) + head(a);
    (top, (tokens::device::HANDSET.height - tokens::space::S24 - top).max(0.))
}

/// The list of chats, in place of the conversation: the key that closes it and "Chats", then "New
/// chat" and a row per chat.
pub(super) fn draw_list(a: &Agent, cv: &mut Canvas, f: &Typography, in_studio: bool) {
    let edit = &a.composer;
    edit.first_ring.borrow_mut().hide();
    edit.pending_ring.borrow_mut().hide();
    let d = dress(in_studio);
    draw_top(a, cv, f, in_studio, "chevron-left", LIST_HEADING);
    let (top, view) = list_window(a, in_studio);
    let rows = rows(a, crate::now_ms() / 1000);
    let total = (ROW_H + ROW_GAP) * (1 + rows.len()) as f32;
    // (it follows the finger between its two ends)
    let at = edit.list_at.get().clamp(0., (total - view).max(0.));
    edit.list_at.set(at);
    let (x, w) = (tokens::layout::MARGIN, FULL);
    let (body, caption) = (if in_studio { studio::body() } else { fp::t().body }, fp::t().caption);
    let side = tokens::size::ICON_SM;
    cv.set_clip(fp::bounds(x, top, w, view));
    let plate = |cv: &mut Canvas, y: f32| {
        if in_studio {
            cv.round_rect(fp::studio::rect(x, y, w, ROW_H), 16. * fp::SCALE, d.well);
        } else {
            fp::plate(cv, fp::bounds(x, y, w, ROW_H), d.key);
        }
    };
    let pad = tokens::space::S16;
    let mut y = top - at;
    plate(cv, y);
    fp::icon(cv, "plus", x + pad, y + (ROW_H - side) / 2., side, d.ink);
    f.label(cv, body, chats::NEW_CHAT, x + pad + side + tokens::space::S12, y + (ROW_H - body.line) / 2., d.ink);
    y += ROW_H + ROW_GAP;
    if rows.is_empty() {
        for (i, row) in fp::parts::wrap(f, caption, NO_CHATS, w - 2. * pad).iter().enumerate() {
            f.label(cv, caption, row, x + pad, y + tokens::space::S12 + caption.line * i as f32, d.soft);
        }
    }
    for row in &rows {
        if y + ROW_H > top && y < top + view {
            plate(cv, y);
            let room = w - 2. * pad - if row.current { side + tokens::space::S12 } else { 0. };
            let words = y + (ROW_H - body.line - caption.line) / 2.;
            f.label(cv, body, &f.fit(body, &row.title, room), x + pad, words, d.ink);
            f.label(cv, caption, &f.fit(caption, &row.caption, room), x + pad, words + body.line, d.soft);
            if row.current {
                fp::icon(cv, "check", x + w - pad - side, y + (ROW_H - side) / 2., side, d.accent);
            }
        }
        y += ROW_H + ROW_GAP;
    }
    cv.reset_clip();
    if !in_studio {
        fp::home_indicator(cv);
    }
    draw_notice(a, cv, f, &fp::look().opposite, !fp::look().dark);
}

/// The message over the composer, in rows: one line as it always was; with the Mac's chats a
/// refused line's sentence whole and "Tap to send again" under it, and then a key that puts the
/// line away.
fn message_rows(a: &Agent, f: &Typography) -> (Vec<String>, bool) {
    let message = &a.composer.message;
    let caption = fp::t().caption;
    let failed = a.chats.mac_chats && a.chats.failed().is_some() && message.contains(chats::SEND_AGAIN);
    if !failed {
        return (vec![f.fit(caption, message, MESSAGE_W)], false);
    }
    let mut rows: Vec<String> = message.split('\n').flat_map(|part| fp::parts::wrap(f, caption, part, MESSAGE_W - MESSAGE_KEY)).collect();
    if rows.len() > 4 {
        rows.drain(1..rows.len() - 3);
    }
    (rows, true)
}

/// Where the message's rows begin over a composer whose plate begins at `top`.
fn message_top(top: f32, rows: usize) -> f32 {
    top - 22. - fp::t().caption.line * rows.saturating_sub(1) as f32
}

/// How much of the conversation's foot a refused line's message takes (its rows past the first):
/// the conversation ends over it, so its last line can be read.
pub(super) fn message_room(a: &Agent, f: &Typography) -> f32 {
    match message_rows(a, f) {
        (rows, true) => 22. + tokens::space::S4 + fp::t().caption.line * rows.len().saturating_sub(1) as f32,
        _ => 0.,
    }
}

pub(super) fn draw_message(a: &Agent, cv: &mut Canvas, f: &Typography, top: f32, ink: u32, ground: u32) {
    if a.composer.message.is_empty() {
        return;
    }
    let caption = fp::t().caption;
    let (rows, failed) = message_rows(a, f);
    let y = message_top(top, rows.len());
    if failed {
        // (over the conversation's foot: on the page's own ground, so it can be read)
        cv.fill(fp::bounds(tokens::layout::MARGIN, y - tokens::space::S4, FULL, top - y), ground);
        fp::icon(cv, "close", tokens::layout::MARGIN + FULL - 24., y + 2., 12., ink);
    }
    for (i, row) in rows.iter().enumerate() {
        f.label(cv, caption, row, 24., y + caption.line * i as f32, ink);
    }
}

impl Agent {
    fn chat_pairing(&self) -> String {
        self.saved.screenshot_pairing().unwrap_or_default()
    }

    pub(crate) fn persist_chats(&mut self) -> bool {
        let pairing = self.chat_pairing();
        if let Err(error) = self.chats.save(&pairing) {
            println!("agent: could not save the chats: {error}");
            return false;
        }
        true
    }

    /// The Mac's hello: it keeps the chats (`chats: 1`) or is one from before.
    pub(crate) fn chats_hello(&mut self, on: bool) {
        self.chats_session = on;
        if on != self.chats.mac_chats {
            self.set_chats_mode(on);
        }
        if on {
            // what was typed while it was away goes now, the first entry first
            self.chats.session_began();
            self.sync_chat_view();
            self.send_next_say();
        }
    }

    /// The session went: the chats stay as last seen.
    pub(crate) fn chats_lost(&mut self) {
        self.chats_session = false;
        self.chats.session_lost();
        self.sync_chat_view();
    }

    fn set_chats_mode(&mut self, on: bool) {
        let pairing = self.chat_pairing();
        self.chats.mac_chats = on;
        self.partial = None;
        self.chat_partial = false;
        self.composer.chat_list = false;
        self.composer.message.clear();
        self.composer.log.borrow_mut().at_end = true;
        if on {
            // what was typed for the phone's own conversation and never reached the Mac goes
            // into its chats; that conversation's file stays as it stood
            let waiting: Vec<String> = self.chat.pending.drain(..).map(|t| t.text).collect();
            self.pending_send = None;
            self.chat.error.clear();
            if let Err(error) = self.chat.save(&pairing, &self.lines) {
                println!("agent: could not save chat: {error}");
            }
            for text in waiting {
                let _ = self.chats.say(&text);
            }
            self.persist_chats();
            self.sync_chat_view();
        } else {
            // a Mac from before: the phone's own conversation again, with what still waited
            self.chat_marks.clear();
            self.chat_title.clear();
            self.lines.clear();
            if let Some(path) = self.chat.path.clone() {
                let (chat, lines) = crate::chat::Chat::load(&path, &pairing);
                self.chat = chat;
                self.lines = lines;
            }
            for o in std::mem::take(&mut self.chats.outbox) {
                if self.chat.enqueue(o.text.clone()).is_ok() {
                    self.lines.push((true, o.text));
                }
            }
            let n = self.lines.len();
            if n > 12 {
                self.lines.drain(..n - 12);
            }
            self.pending_send = self.chat.pending.last().map(|t| t.text.clone());
            self.persist_chats();
            self.persist_chat();
            self.dirty = true;
        }
    }

    /// `chat_list`, `chat_part`, `chat_live`, `chat_said`: only from a Mac whose hello of this
    /// session said it keeps the chats.
    pub(crate) fn receive_chats(&mut self, t: &str, v: &serde_json::Value) {
        if !self.chats_session {
            return;
        }
        let ask = match t {
            "chat_list" => self.chats.on_list(v),
            "chat_part" => self.chats.on_part(v),
            "chat_live" => {
                // (never stored)
                if self.chats.on_live(v) {
                    self.sync_chat_view();
                }
                return;
            }
            "chat_said" => {
                self.chats.on_said(v);
                None
            }
            _ => return,
        };
        if let Some(ask) = ask {
            self.send_json_sure(ask);
        }
        self.persist_chats();
        self.sync_chat_view();
        self.send_next_say();
    }

    /// The next waiting line goes to the Mac, if one may.
    fn send_next_say(&mut self) {
        if !self.chats_session || self.session.is_none() {
            return;
        }
        if let Some(say) = self.chats.next_say() {
            self.send_json_sure(say);
        }
    }

    /// The log shows the chat on screen: its lines, its cards, what was typed here and waits, and
    /// the reply being written.
    pub(crate) fn sync_chat_view(&mut self) {
        if !self.chats.mac_chats {
            return;
        }
        let view = self.chats.view();
        self.lines = view.lines;
        self.chat_marks = view.marks;
        self.chat_title = view.title;
        match self.chats.live_shown() {
            Some(l) if !l.thinking => {
                self.partial = Some(l.text.clone());
                self.chat_partial = true;
            }
            _ if self.chat_partial => {
                self.partial = None;
                self.chat_partial = false;
            }
            _ => {}
        }
        // another chat on screen: it rests at its end, and nothing of it comes in as just sent
        let shown = self.chats.shown().map(String::from);
        if shown != self.composer.chat_shown {
            self.composer.chat_shown = shown;
            self.composer.log.borrow_mut().at_end = true;
            self.composer.lines_seen.set(None);
            self.composer.you_in.set(None);
        }
        self.composer.message = self.chat_message();
        self.dirty = true;
    }

    /// What stands over the composer with the Mac's chats.
    pub(super) fn chat_message(&self) -> String {
        if let Some(o) = self.chats.failed() {
            format!("{}\n{}", o.error, chats::SEND_AGAIN)
        } else if self.chats.unsent() {
            if self.session.is_none() || !self.chats_session { chats::SENDS_LATER.into() } else { chats::SENDING.into() }
        } else {
            String::new()
        }
    }

    /// What was typed goes into the chat on screen: shown at once, greyed, and sent when the Mac
    /// can be reached.
    pub(super) fn submit_chat(&mut self, request: String) {
        self.cancel_dictation();
        let before = self.chats.clone();
        if let Err(error) = self.chats.say(&request) {
            self.composer.message = error.into();
            self.dirty = true;
            return;
        }
        if !self.persist_chats() {
            self.chats = before;
            self.composer.message = "Could not save your message. Try Send again.".into();
            self.dirty = true;
            return;
        }
        fp::feel::haptic("press");
        self.composer.typing = false;
        self.composer.draft.clear();
        self.composer.attachments.clear();
        self.composer.log.borrow_mut().at_end = true;
        // (a line still waiting for the Mac's answer goes once more with this one: no timer
        // sends it again, the owner's next line does)
        if let Some(awaited) = self.chats.awaited().filter(|_| self.chats_session && self.session.is_some()) {
            self.send_json_sure(awaited);
        }
        self.send_next_say();
        self.sync_chat_view();
    }

    /// A new chat: empty, on screen. It reaches the Mac with its first line.
    pub(super) fn chat_new(&mut self) {
        self.cancel_dictation();
        self.chats.new_chat();
        let edit = &mut self.composer;
        edit.chat_list = false;
        edit.draft.clear();
        edit.attachments.clear();
        edit.typing = false;
        self.persist_chats();
        self.sync_chat_view();
    }

    pub(super) fn chat_list_open(&mut self) {
        self.cancel_dictation();
        let edit = &mut self.composer;
        edit.chat_list = true;
        edit.list_at.set(0.);
        edit.typing = false;
        edit.menu = false;
        edit.attachment_menu = false;
        self.dirty = true;
    }

    /// The owner picked a chat in the list: it is on screen until they pick again.
    fn chat_pick(&mut self, id: &str) {
        self.chats.pick(id);
        self.composer.chat_list = false;
        if let Some(ask) = self.chats.need() {
            if self.chats_session && self.session.is_some() {
                self.send_json_sure(ask);
            }
        }
        self.persist_chats();
        self.sync_chat_view();
    }

    /// A tap with the Mac's chats shown (logical px): the list, the header's key, a refused line's
    /// message, or the ring of a reply being written. False: the tap is the composer's.
    pub(super) fn chat_tap(&mut self, lx: f32, ly: f32, f: &Typography) -> bool {
        if !self.chats.mac_chats {
            return false;
        }
        let in_studio = studio::on();
        let top = head_top(in_studio);
        let on_key = (tokens::layout::MARGIN - 4. ..tokens::layout::MARGIN + HEAD_H + 4.).contains(&lx) && (top - 4. ..top + HEAD_H + 4.).contains(&ly);
        if self.composer.chat_list {
            let (rows_top, view) = list_window(self, in_studio);
            if on_key {
                fp::feel::haptic("tick");
                self.composer.chat_list = false;
            } else if (rows_top..rows_top + view).contains(&ly) {
                let n = ((ly - rows_top + self.composer.list_at.get()) / (ROW_H + ROW_GAP)).floor() as usize;
                if n == 0 {
                    fp::feel::haptic("tick");
                    self.chat_new();
                } else if let Some(id) = self.chats.list.get(n - 1).map(|l| l.id.clone()) {
                    fp::feel::haptic("tick");
                    self.chat_pick(&id);
                }
            }
            self.dirty = true;
            return true;
        }
        let edit = &self.composer;
        if edit.menu || edit.attachment_menu || self.models.open {
            return false;
        }
        if on_key {
            fp::feel::haptic("tick");
            self.chat_list_open();
            return true;
        }
        // a refused line's message: the key at its right puts the line away, a tap on its words
        // sends it again (the same id)
        if let Some(mid) = self.chats.failed().map(|o| o.mid.clone()) {
            let (rows, failed) = message_rows(self, f);
            let plate = edit.plate_y(edit.field_rows(f).len());
            let y = message_top(plate, rows.len());
            if failed && (y - tokens::space::S4..plate).contains(&ly) && (tokens::layout::MARGIN..tokens::layout::MARGIN + FULL).contains(&lx) {
                fp::feel::haptic("tick");
                if lx >= tokens::layout::MARGIN + FULL - MESSAGE_KEY - tokens::space::S8 {
                    self.chats.delete(&mid);
                } else {
                    self.chats.send_again(&mid);
                }
                self.persist_chats();
                self.sync_chat_view();
                self.send_next_say();
                self.sync_chat_view();
                return true;
            }
        }
        // the ring of the reply being written: a tap stops it
        if live(self).is_some() {
            if let (Some(ring), Some(id)) = (edit.pending_drawn.get(), self.chats.shown().map(String::from)) {
                let slack = tokens::space::S8;
                if (ring.x - slack..ring.x + ring.side + slack).contains(&lx) && (ring.y - slack..ring.y + ring.side + slack).contains(&ly) {
                    fp::feel::haptic("press");
                    self.send_json_sure(serde_json::json!({"t": "chat_stop", "id": id}));
                    self.dirty = true;
                    return true;
                }
            }
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::{connected_agent, drain_json};
    use serde_json::{json, Value};

    const A: &str = "0a0a0a0a-0000-4000-8000-000000000001";
    const B: &str = "0b0b0b0b-0000-4000-8000-000000000002";

    fn screen() -> Canvas {
        Canvas::new(720, 1600)
    }

    /// How many pixels of `r` (logical px) are not the ground.
    fn drawn(cv: &Canvas, r: (f32, f32, f32, f32), ground: u32) -> usize {
        let r = fp::bounds(r.0, r.1, r.2, r.3);
        (r.y0..r.y1).flat_map(|y| (r.x0..r.x1).map(move |x| (x, y))).filter(|&(x, y)| cv.get(x, y) != ground).count()
    }

    fn list(current: &str, chats: &[(&str, &str, usize)]) -> Value {
        json!({"t": "chat_list", "v": 1, "current": current,
            "chats": chats.iter().map(|(id, title, n)| json!({"id": id, "title": title, "n": n, "c": 0, "at": 1734400300u64, "model": "ChatGPT"})).collect::<Vec<_>>()})
    }

    /// A paired phone whose Mac keeps the chats, in a session with it.
    fn with_chats() -> (Agent, std::sync::mpsc::Receiver<Vec<u8>>, crate::secure::Session) {
        let (mut a, rx, mut mac_s, ..) = connected_agent();
        a.on_json(json!({"t": "hello", "chats": 1}));
        drain_json(&rx, &mut mac_s);
        (a, rx, mac_s)
    }

    #[test]
    fn the_menu_reads_new_chat_and_chats_only_with_the_macs_chats() {
        let mut a = crate::test_agent();
        a.saved.peer = Some([9; 32]);
        assert_eq!(menu(&a), ["New conversation", "Unpair Mac", "Cancel"]);
        a.chats.mac_chats = true;
        assert_eq!(menu(&a), ["New chat", "Chats", "Unpair Mac", "Cancel"]);
        // its second row opens the list; its first begins a new chat of the Mac's
        a.composer.menu = true;
        a.compose_tap(400, 2 * (97 + 52 + 10), &Typography::load());
        assert!(a.composer.chat_list && !a.composer.menu);
        a.composer.chat_list = false;
        a.composer.menu = true;
        a.compose_tap(400, 2 * (97 + 10), &Typography::load());
        assert!(a.chats.open.is_some() && a.chat_title == "New chat");
    }

    #[test]
    fn the_list_draws_new_chat_and_a_row_for_each_chat_in_both_designs() {
        let _look = classic();
        for form in ["faceplate", "studio"] {
            violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[("form", form)]));
            let in_studio = studio::on();
            let f = Typography::load();
            let (mut a, _rx, _mac) = with_chats();
            a.on_json(list(A, &[(A, "Focus timer", 0), (B, "Tip calculator", 0)]));
            let now = 1734400300 + 5 * 60;
            assert_eq!(rows(&a, now), [
                Row { title: "Focus timer".into(), caption: "5 min · ChatGPT".into(), current: true },
                Row { title: "Tip calculator".into(), caption: "5 min · ChatGPT".into(), current: false },
            ]);
            let mut cv = screen();
            frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
            let ground = cv.get(2, 1500);
            let top = head_top(in_studio);
            // the conversation: its header's key and title, no band while the Mac is reached
            assert_eq!(head(&a), HEAD_H + HEAD_GAP);
            assert!(drawn(&cv, (tokens::layout::MARGIN, top, HEAD_H, HEAD_H), ground) > 500);
            assert!(drawn(&cv, (64., top, 200., HEAD_H), ground) > 100, "the title");
            // the key opens the list
            a.compose_tap(2 * 30, 2 * (top as i32 + 20), &f);
            assert!(a.composer.chat_list);
            let mut cv = screen();
            frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
            let rows_top = top + head(&a);
            for row in 0..3 {
                let y = rows_top + (ROW_H + ROW_GAP) * row as f32;
                assert!(drawn(&cv, (tokens::layout::MARGIN + 16., y + 8., 200., ROW_H - 16.), ground) > 300, "{form}: row {row}");
            }
            let under = rows_top + (ROW_H + ROW_GAP) * 3.;
            assert_eq!(drawn(&cv, (tokens::layout::MARGIN, under, FULL, ROW_H), ground), 0, "{form}: no fourth row");
            // a tap on the second chat's row puts it on screen, and asks for nothing it has
            a.compose_tap(2 * 100, 2 * (rows_top + (ROW_H + ROW_GAP) * 2. + 20.) as i32, &f);
            assert!(!a.composer.chat_list);
            assert_eq!(a.chats.open.as_deref(), Some(B));
            assert_eq!(a.chat_title, "Tip calculator");
            // "New chat" is the first row
            a.chat_list_open();
            a.compose_tap(2 * 100, 2 * (rows_top + 20.) as i32, &f);
            assert!(!a.composer.chat_list);
            assert_eq!(a.chat_title, "New chat");
            assert!(a.lines.is_empty());
        }
    }

    #[test]
    fn with_no_chats_the_list_says_so() {
        let _look = classic();
        let f = Typography::load();
        let (mut a, _rx, _mac) = with_chats();
        assert!(rows(&a, 0).is_empty());
        a.chat_list_open();
        let mut cv = screen();
        frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
        let ground = cv.get(2, 1500);
        let under = WINDOW_TOP + head(&a) + ROW_H + ROW_GAP;
        assert!(drawn(&cv, (tokens::layout::MARGIN, under, FULL, 40.), ground) > 100, "{NO_CHATS}");
    }

    #[test]
    fn the_out_of_reach_band_draws_without_a_session_and_the_chats_can_be_read() {
        let _look = classic();
        for form in ["faceplate", "studio"] {
            violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[("form", form)]));
            let in_studio = studio::on();
            let f = Typography::load();
            let (mut a, _rx, _mac) = with_chats();
            a.on_json(list(A, &[(A, "Focus timer", 1)]));
            a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 1, "c": 0, "cards": [],
                "lines": [{"u": true, "text": "make me a focus timer", "at": 1, "via": "mac"}]}));
            let band = (tokens::layout::MARGIN, head_top(in_studio) + HEAD_H + BAND_GAP, FULL, BAND_H);
            let mut cv = screen();
            frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
            let ground = cv.get(2, 1500);
            let with_session = head(&a);
            assert_eq!(drawn(&cv, (band.0, band.1, band.2, 8.), ground), 0, "{form}: no band while the Mac is reached");
            // the Mac goes: the band stands under the header, and the chat last seen is still there
            a.on_net(crate::link::Net::PeerDown);
            assert!(a.session.is_none());
            assert_eq!(head(&a), with_session + BAND_H + BAND_GAP);
            let mut cv = screen();
            frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
            assert!(drawn(&cv, band, ground) > 2000, "{form}: the band");
            assert_eq!(a.lines, [(true, "make me a focus timer".to_string())]);
            assert_eq!(a.chat_title, "Focus timer");
            // what is typed is kept, greyed, and the composer says when it goes
            a.composer.draft = "and make it louder".into();
            a.typed_key(Key::Go);
            assert_eq!(a.lines.len(), 2);
            assert_eq!(mark(&a, 1), Mark::Waiting);
            assert_eq!(a.composer.message, "Sends when your Mac is back");
        }
    }

    #[test]
    fn a_refused_line_says_why_and_a_tap_sends_it_again_or_puts_it_away() {
        let _look = classic();
        let f = Typography::load();
        let (mut a, rx, mut mac_s) = with_chats();
        a.on_json(list(A, &[(A, "Focus timer", 0)]));
        drain_json(&rx, &mut mac_s);
        a.composer.draft = "hello".into();
        a.typed_key(Key::Go);
        let say = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "chat_say").unwrap();
        assert_eq!(a.composer.message, "Sending…");
        a.on_json(json!({"t": "chat_said", "id": A, "mid": say["mid"], "status": "error", "error": "Your Mac is answering in another chat. Try again in a moment."}));
        assert_eq!(a.composer.message, "Your Mac is answering in another chat. Try again in a moment.\nTap to send again");
        assert_eq!(mark(&a, 0), Mark::Failed);
        let mut cv = screen();
        frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
        // a tap on its words sends it again, with the same id
        let plate = a.composer.plate_y(a.composer.field_rows(&f).len());
        a.compose_tap(2 * 100, 2 * (plate as i32 - 20), &f);
        let again = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "chat_say").unwrap();
        assert_eq!(again["mid"], say["mid"]);
        assert_eq!(a.composer.message, "Sending…");
        // refused again: the key at the right puts it away
        a.on_json(json!({"t": "chat_said", "id": A, "mid": say["mid"], "status": "error", "error": "This chat is no longer on your Mac."}));
        a.compose_tap(2 * 340, 2 * (plate as i32 - 20), &f);
        assert!(a.chats.outbox.is_empty() && a.lines.is_empty());
        assert_eq!(a.composer.message, "");
    }

    #[test]
    fn the_reply_being_written_stands_with_its_ring_and_a_tap_on_the_ring_stops_it() {
        let _look = classic();
        let f = Typography::load();
        let (mut a, rx, mut mac_s) = with_chats();
        a.on_json(list(A, &[(A, "Focus timer", 1)]));
        a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 1, "c": 0, "cards": [],
            "lines": [{"u": true, "text": "hello", "at": 1, "via": "phone"}]}));
        drain_json(&rx, &mut mac_s);
        a.on_json(json!({"t": "chat_live", "id": A, "state": "thinking"}));
        assert_eq!(live(&a), Some(true));
        assert_eq!(pending(&a, &[(true, "hello")]), Some(1), "the ring alone, where the reply will be");
        a.on_json(json!({"t": "chat_live", "id": A, "state": "writing", "text": "Hi the"}));
        assert_eq!(a.partial.as_deref(), Some("Hi the"));
        assert_eq!(pending(&a, &[(true, "hello"), (false, "Hi the")]), Some(1), "the ring over its growing words");
        // drawn at rest, the ring takes a tap: the Mac is told to stop
        let mut cv = screen();
        let t0 = Instant::now();
        frame_at(&a, &mut cv, &f, &Fonts::load(), t0);
        frame_at(&a, &mut cv, &f, &Fonts::load(), t0 + std::time::Duration::from_secs(2));
        let ring = a.composer.pending_drawn.get().expect("the ring stands");
        a.compose_tap((2. * (ring.x + ring.side / 2.)) as i32, (2. * (ring.y + ring.side / 2.)) as i32, &f);
        assert_eq!(drain_json(&rx, &mut mac_s), vec![json!({"t": "chat_stop", "id": A})]);
        // the turn ends: the words are the chat's line once the Mac sends it, and the ring goes
        a.on_json(json!({"t": "chat_live", "id": A, "state": "idle"}));
        assert_eq!((a.partial.clone(), live(&a)), (None, None));
    }

    #[test]
    fn a_card_shows_its_title_and_the_macs_words_whole() {
        let _look = classic();
        for form in ["faceplate", "studio"] {
            violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[("form", form)]));
            let f = Typography::load();
            let (mut a, _rx, _mac) = with_chats();
            a.on_json(list(A, &[(A, "Focus timer", 1)]));
            a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 1, "c": 1,
                "lines": [{"u": true, "text": "make me a focus timer", "at": 1, "via": "mac"}],
                "cards": [{"id": "b1", "title": "Focus Timer", "stage": "installed", "words": "In Preview. Sent to your handset: tap Install there."}]}));
            let card = MissionCard::from_brief(&a.lines[1].1).unwrap();
            assert_eq!(card.title, "Focus Timer");
            assert_eq!(card.status(&a, false, true), "In Preview. Sent to your handset: tap Install there.");
            let rows = card.rows(&f, fp::t().label, card.status(&a, false, true), 200.);
            assert!(rows.len() >= 2 && rows.join(" ") == "In Preview. Sent to your handset: tap Install there.", "{rows:?}");
            let mut cv = screen();
            frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
        }
    }
    #[test]
    fn each_hello_says_the_phone_shows_the_macs_chats_and_where_its_builds_go() {
        let (mut a, rx, mut mac_s, ..) = connected_agent();
        a.say_hello();
        let hello = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "hello").unwrap();
        // (as they are unless the owner changed them: apps install, system changes ask)
        assert_eq!((&hello["chats"], &hello["auto_apps"], &hello["auto_system"]), (&json!(1), &json!(true), &json!(false)));
        // the phone's own conversation is still offered, for a Mac from before
        assert!(hello["typed_status"] == true && hello["conversation_id"].is_string());
        a.auto_apps = false;
        a.auto_system = true;
        a.say_hello();
        let hello = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "hello").unwrap();
        assert_eq!((&hello["auto_apps"], &hello["auto_system"]), (&json!(false), &json!(true)));
    }

    #[test]
    fn a_switch_turned_in_settings_is_told_to_the_mac_once() {
        let (mut a, rx, mut mac_s, ..) = connected_agent();
        a.apply_install_prefs(true, false);
        assert!(drain_json(&rx, &mut mac_s).is_empty(), "nothing changed");
        a.apply_install_prefs(false, false);
        assert_eq!(drain_json(&rx, &mut mac_s), vec![json!({"t": "install_prefs", "apps": false, "system": false})]);
        a.apply_install_prefs(false, true);
        assert_eq!(drain_json(&rx, &mut mac_s), vec![json!({"t": "install_prefs", "apps": false, "system": true})]);
        a.apply_install_prefs(false, true);
        assert!(drain_json(&rx, &mut mac_s).is_empty());
    }

    #[test]
    fn with_a_mac_from_before_a_typed_line_goes_as_typed_and_the_screen_is_as_it_was() {
        let _look = classic();
        let f = Typography::load();
        let (mut a, rx, mut mac_s, ..) = connected_agent();
        // (Violet Agent 1.3.9: its hello has no `chats`)
        a.on_json(json!({"t": "hello", "typed_status": true}));
        assert!(!a.chats.mac_chats && !a.chats_session);
        assert_eq!(head(&a), 0.);
        a.composer.draft = "hello".into();
        a.typed_key(Key::Go);
        let said = drain_json(&rx, &mut mac_s);
        assert_eq!(said.iter().filter(|v| v["t"] == "typed" && v["text"] == "hello").count(), 1);
        assert!(said.iter().all(|v| v["t"] != "chat_say"));
        assert_eq!(a.composer.message, "Sending…");
        // nothing of the Mac's chats is taken from it, and no tap is theirs
        a.on_json(list(A, &[(A, "Focus timer", 3)]));
        assert!(a.chats.list.is_empty() && drain_json(&rx, &mut mac_s).is_empty());
        assert!(!a.chat_tap(30., WINDOW_TOP + 20., &f));
        assert_eq!(menu(&a)[0], "New conversation");
        // its screen: nothing over the window's top (round 35), as before
        let mut cv = screen();
        frame_at(&a, &mut cv, &f, &Fonts::load(), Instant::now());
        let ground = fp::look().opposite.chassis;
        assert_eq!(drawn(&cv, (0., 0., 360., WINDOW_TOP), ground), 0);
    }

    #[test]
    fn with_the_macs_chats_a_typed_line_goes_as_chat_say_and_never_as_typed() {
        let (mut a, rx, mut mac_s) = with_chats();
        a.on_json(list(A, &[(A, "Focus timer", 0)]));
        drain_json(&rx, &mut mac_s);
        a.composer.draft = "make it louder".into();
        a.typed_key(Key::Go);
        let said = drain_json(&rx, &mut mac_s);
        assert!(said.iter().all(|v| v["t"] != "typed" && v["t"] != "new_conversation"), "{said:?}");
        let say: Vec<_> = said.iter().filter(|v| v["t"] == "chat_say").collect();
        assert_eq!(say.len(), 1);
        assert_eq!((say[0]["id"].as_str(), say[0]["text"].as_str(), say[0].get("new")), (Some(A), Some("make it louder"), None));
        assert!(crate::chats::valid_mid(say[0]["mid"].as_str().unwrap()));
        // shown at once, greyed; the loop's pass sends nothing of the old kind either
        assert_eq!(a.lines, [(true, "make it louder".to_string())]);
        assert_eq!(mark(&a, 0), Mark::Waiting);
        a.flush_pending_send();
        assert!(drain_json(&rx, &mut mac_s).is_empty());
        // the Mac took it, then shows it back: it is the chat's line, and nothing waits
        a.on_json(json!({"t": "chat_said", "id": A, "mid": say[0]["mid"], "status": "ok"}));
        assert_eq!(a.composer.message, "");
        a.on_json(list(A, &[(A, "Focus timer", 1)]));
        assert_eq!(drain_json(&rx, &mut mac_s), vec![json!({"t": "chat_need", "id": A, "from": 0})]);
        a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 1, "c": 0, "cards": [],
            "lines": [{"u": true, "text": "make it louder", "at": 1, "via": "phone", "mid": say[0]["mid"]}]}));
        assert!(a.chats.outbox.is_empty());
        assert_eq!(a.lines, [(true, "make it louder".to_string())]);
        assert_eq!(mark(&a, 0), Mark::Held);
    }

    #[test]
    fn a_list_that_names_more_lines_brings_one_chat_need() {
        let (mut a, rx, mut mac_s) = with_chats();
        a.on_json(list(A, &[(A, "Focus timer", 2), (B, "Tip calculator", 9)]));
        assert_eq!(drain_json(&rx, &mut mac_s), vec![json!({"t": "chat_need", "id": A, "from": 0})]);
        a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 2, "c": 0, "cards": [],
            "lines": [{"u": true, "text": "one", "at": 1, "via": "mac"}, {"u": false, "text": "two", "at": 2, "via": "mac"}]}));
        assert!(drain_json(&rx, &mut mac_s).is_empty());
        // the same list: nothing is lacking
        a.on_json(list(A, &[(A, "Focus timer", 2), (B, "Tip calculator", 9)]));
        assert!(drain_json(&rx, &mut mac_s).is_empty());
        a.on_json(list(A, &[(A, "Focus timer", 4), (B, "Tip calculator", 9)]));
        assert_eq!(drain_json(&rx, &mut mac_s), vec![json!({"t": "chat_need", "id": A, "from": 2})]);
        // a spoken exchange comes back as lines of the chat, like any other
        a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 2, "n": 4, "c": 0, "cards": [],
            "lines": [{"u": true, "text": "what time is it", "at": 3, "via": "voice"}, {"u": false, "text": "Noon.", "at": 4, "via": "voice"}]}));
        assert_eq!(a.lines.len(), 4);
        assert_eq!(a.lines[3], (false, "Noon.".to_string()));
    }

    #[test]
    fn without_a_session_a_line_waits_in_the_outbox_and_goes_once_at_the_next_hello() {
        let (mut a, rx, mut mac_s) = with_chats();
        a.on_json(list(A, &[(A, "Focus timer", 0)]));
        drain_json(&rx, &mut mac_s);
        // the Mac goes
        let session = a.session.take();
        a.chats_lost();
        a.composer.draft = "typed while away".into();
        a.typed_key(Key::Go);
        assert_eq!(a.chats.outbox.len(), 1);
        assert_eq!(a.composer.message, "Sends when your Mac is back");
        // back: nothing goes before its hello says it keeps the chats
        a.session = session;
        a.flush_pending_send();
        assert!(drain_json(&rx, &mut mac_s).is_empty());
        a.on_json(json!({"t": "hello", "chats": 1}));
        let said = drain_json(&rx, &mut mac_s);
        let say: Vec<_> = said.iter().filter(|v| v["t"] == "chat_say").collect();
        assert_eq!(say.len(), 1);
        assert_eq!(say[0]["text"], "typed while away");
        assert_eq!(a.composer.message, "Sending…");
        // a hello that comes again offers it again with the same id: the Mac adds it once
        a.on_json(json!({"t": "hello", "chats": 1}));
        let again = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "chat_say").unwrap();
        assert_eq!(again["mid"], say[0]["mid"]);
    }

    #[test]
    fn the_phones_own_conversation_messages_change_nothing_with_the_macs_chats() {
        let (mut a, rx, mut mac_s) = with_chats();
        a.on_json(list(A, &[(A, "Focus timer", 1)]));
        a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 1, "c": 0, "cards": [],
            "lines": [{"u": true, "text": "kept", "at": 1, "via": "mac"}]}));
        drain_json(&rx, &mut mac_s);
        let conversation = a.chat.conversation.clone();
        a.on_json(json!({"t": "new_conversation", "conversation_id": "0123456789abcdef0123456789abcdef"}));
        a.on_json(json!({"t": "typed_status", "conversation_id": conversation, "message_id": "0123456789abcdef0123456789abcdef", "status": "error", "error": "no"}));
        a.on_json(json!({"t": "conversation_status", "conversation_id": conversation, "status": "error", "error": "no"}));
        // a spoken turn's final words are not added here (they come back as lines of the chat)
        a.on_json(json!({"t": "transcript", "who": "user", "text": "spoken", "final": true}));
        a.on_json(json!({"t": "transcript", "who": "agent", "text": "answer", "final": true}));
        assert_eq!(a.chat.conversation, conversation);
        assert_eq!(a.lines, [(true, "kept".to_string())]);
        assert_eq!(a.composer.message, "");
        assert!(drain_json(&rx, &mut mac_s).is_empty());
        // its words as they come still show, as the voice view always had them
        a.on_json(json!({"t": "transcript", "who": "agent", "text": "ans", "final": false}));
        assert_eq!(a.partial.as_deref(), Some("ans"));
    }

    #[test]
    fn what_waited_for_a_mac_from_before_goes_into_the_chats_of_the_new_one_and_back() {
        let (mut a, rx, mut mac_s, ..) = connected_agent();
        a.on_json(json!({"t": "hello"}));
        a.composer.draft = "typed for the old Mac".into();
        a.typed_key(Key::Go);
        assert_eq!(a.chat.pending.len(), 1);
        drain_json(&rx, &mut mac_s);
        // the Mac was updated: its hello says it keeps the chats
        a.on_json(json!({"t": "hello", "chats": 1}));
        assert!(a.chats.mac_chats && a.chat.pending.is_empty());
        let say = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "chat_say").unwrap();
        assert_eq!((say["text"].as_str(), say["new"].as_bool()), (Some("typed for the old Mac"), Some(true)));
        assert_eq!(a.chat_title, "New chat");
        // and put back to the one before: what still waits is the phone's own again
        a.on_json(json!({"t": "hello", "typed_status": true}));
        assert!(!a.chats.mac_chats && a.chats.outbox.is_empty());
        assert_eq!(a.chat.pending.len(), 1);
        assert_eq!(a.lines, [(true, "typed for the old Mac".to_string())]);
        assert!(drain_json(&rx, &mut mac_s).iter().any(|v| v["t"] == "typed" && v["text"] == "typed for the old Mac"));
    }
    /// The screens of the Mac's chats, as pictures (`AGENT_SCREEN_OUT=dir cargo test -p agent pictures`).
    #[test]
    fn pictures_of_the_macs_chats() {
        let _look = classic();
        for form in ["faceplate", "studio"] {
            violet::faceplate::look::wear(violet::faceplate::look::settings_from(&[("form", form)]));
            let (f, fonts) = (Typography::load(), Fonts::load());
            let (mut a, rx, mut mac_s) = with_chats();
            let now = crate::now_ms() / 1000;
            a.on_json(json!({"t": "chat_list", "v": 1, "current": A, "chats": [
                {"id": A, "title": "Focus timer", "n": 3, "c": 1, "at": now - 20, "model": "ChatGPT"},
                {"id": B, "title": "Tip calculator for the restaurant on Friday", "n": 0, "c": 0, "at": now - 7200, "model": "Inkling"}]}));
            a.on_json(json!({"t": "chat_part", "v": 1, "id": A, "from": 0, "n": 3, "c": 1,
                "lines": [{"u": true, "text": "Make me a focus timer", "at": 1, "via": "mac"},
                    {"u": false, "text": "Building a focus timer with a start key and a bell.", "at": 2, "via": "mac"},
                    {"u": true, "text": "make the bell louder", "at": 3, "via": "voice"}],
                "cards": [{"id": "b1", "title": "Focus Timer", "stage": "installed", "words": "In Preview. Sent to your handset: tap Install there."}]}));
            a.composer.draft = "and add a pause key".into();
            a.typed_key(Key::Go);
            a.on_json(json!({"t": "chat_live", "id": A, "state": "writing", "text": "The bell is louder now"}));
            let shot = |a: &Agent, scene: &str| {
                let mut cv = screen();
                let t0 = Instant::now();
                frame_at(a, &mut cv, &f, &fonts, t0);
                frame_at(a, &mut cv, &f, &fonts, t0 + std::time::Duration::from_secs(2));
                super::super::tests::picture(&cv, &format!("{scene}-{form}"));
            };
            shot(&a, "chats-chat");
            let say = drain_json(&rx, &mut mac_s).into_iter().find(|v| v["t"] == "chat_say").unwrap();
            a.on_json(json!({"t": "chat_live", "id": A, "state": "idle"}));
            a.on_json(json!({"t": "chat_said", "id": A, "mid": say["mid"], "status": "error", "error": "Your Mac is answering in another chat. Try again in a moment."}));
            shot(&a, "chats-refused");
            a.on_net(crate::link::Net::PeerDown);
            shot(&a, "chats-away");
            a.chat_list_open();
            shot(&a, "chats-list");
            a.chat_new();
            shot(&a, "chats-new");
        }
    }
}
