//! Pairing-scoped typed chat state. Stable turn IDs make reconnect retries safe.
use serde_json::{json, Value};
use std::io::Write;

pub const PATH: &str = "/data/agent.chat.json";
const MAX_PENDING: usize = 32;
const MAX_SEEN: usize = 96;

#[derive(Clone)]
pub struct Turn {
    pub id: String,
    pub text: String,
}

#[derive(Clone)]
pub struct Chat {
    pub conversation: String,
    pub reset_pending: bool,
    pub pending: Vec<Turn>,
    seen: Vec<String>,
    retired: Vec<String>,
    pub path: Option<String>,
    pub error: String,
}

fn id() -> String { super::secure::hex(&super::secure::random::<16>()) }
pub fn valid_id(s: &str) -> bool { (s.len() == 32 || s.len() == 36) && s.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-') }

impl Chat {
    pub fn new() -> Self {
        Self { conversation: id(), reset_pending: false, pending: Vec::new(), seen: Vec::new(), retired: Vec::new(), path: None, error: String::new() }
    }
    pub fn load(path: &str, pairing: &str) -> (Self, Vec<(bool, String)>) {
        let mut chat = Self::new();
        chat.path = Some(path.into());
        let mut lines = Vec::new();
        if let Ok(raw) = std::fs::read(path) {
            if raw.len() <= 2 * 1024 * 1024 {
                if let Ok(v) = serde_json::from_slice::<Value>(&raw) {
                    if v["pairing"].as_str() == Some(pairing) && v["conversation"].as_str().is_some_and(valid_id) {
                        chat.conversation = v["conversation"].as_str().unwrap().into();
                        chat.reset_pending = v["reset_pending"] == true;
                        chat.error = v["error"].as_str().unwrap_or("").chars().take(160).collect();
                        if let Some(items) = v["pending"].as_array() {
                            for t in items.iter().take(MAX_PENDING) {
                                if let (Some(id), Some(text)) = (t["id"].as_str(), t["text"].as_str()) {
                                    if valid_id(id) && !text.is_empty() && text.len() <= 4096 {
                                        chat.pending.push(Turn { id: id.into(), text: text.into() });
                                    }
                                }
                            }
                        }
                        if let Some(items) = v["retired"].as_array() {
                            chat.retired = items.iter().filter_map(Value::as_str).filter(|s| valid_id(s)).take(32).map(str::to_string).collect();
                        }
                        if let Some(items) = v["seen"].as_array() {
                            chat.seen = items.iter().filter_map(Value::as_str).filter(|s| s.len() <= 40).take(MAX_SEEN).map(str::to_string).collect();
                        }
                        if let Some(items) = v["lines"].as_array() {
                            for line in items.iter().rev().take(12).rev() {
                                if let (Some(user), Some(text)) = (line[0].as_bool(), line[1].as_str()) {
                                    if text.len() <= 16384 { lines.push((user, text.into())); }
                                }
                            }
                        }
                    }
                }
            }
        }
        (chat, lines)
    }
    pub fn save(&self, pairing: &str, lines: &[(bool, String)]) -> std::io::Result<()> {
        let Some(path) = &self.path else { return Ok(()) };
        let body = json!({"version":1,"pairing":pairing,"conversation":self.conversation,
            "reset_pending":self.reset_pending,"pending":self.pending.iter().map(|t|json!({"id":t.id,"text":t.text})).collect::<Vec<_>>(),
            "seen":self.seen,"retired":self.retired,"lines":lines.iter().rev().take(12).collect::<Vec<_>>().into_iter().rev().collect::<Vec<_>>(),"error":self.error});
        let next = format!("{path}.next");
        let mut file = std::fs::File::create(&next)?;
        file.write_all(body.to_string().as_bytes())?;
        drop(file);
        std::fs::rename(next, path)?;
        std::fs::File::open(path)?.sync_all()
    }
    pub fn enqueue(&mut self, text: String) -> Result<String, &'static str> {
        if text.is_empty() || text.len() > 4096 { return Err("Message is too long.") }
        if self.pending.len() >= MAX_PENDING { return Err("Too many waiting messages. Connect your Mac before sending more.") }
        let id = id();
        self.remember(format!("{id}:user"));
        self.pending.push(Turn { id: id.clone(), text });
        Ok(id)
    }
    pub fn known_ids(&self) -> Vec<String> {
        // Ask for missing outcomes only. Replaying a terminal failure after
        // a later successful send would bring back a dismissed error.
        let mut ids: Vec<String> = self.seen.iter()
            .filter_map(|s| s.strip_suffix(":user"))
            .filter(|id| !self.seen(id, false))
            .map(str::to_string).collect();
        for turn in &self.pending { if !ids.contains(&turn.id) { ids.push(turn.id.clone()); } }
        ids.into_iter().rev().take(64).collect()
    }
    pub fn acknowledge(&mut self, id: &str) -> bool {
        let old = self.pending.len();
        self.pending.retain(|t| t.id != id);
        old != self.pending.len()
    }
    pub fn seen(&self, id: &str, user: bool) -> bool { self.seen.contains(&format!("{id}:{}", if user { "user" } else { "agent" })) }
    pub fn remember_transcript(&mut self, id: &str, user: bool) { self.remember(format!("{id}:{}", if user { "user" } else { "agent" })); }
    fn remember(&mut self, key: String) {
        if !self.seen.contains(&key) { self.seen.push(key); }
        if self.seen.len() > MAX_SEEN { self.seen.remove(0); }
    }
    pub fn retired(&self, scope: &str) -> bool { self.retired.iter().any(|s| s == scope) }
    pub fn reset(&mut self) {
        self.retired.push(self.conversation.clone());
        if self.retired.len() > 32 { self.retired.remove(0); }
        self.conversation = id(); self.pending.clear(); self.seen.clear(); self.error.clear(); self.reset_pending = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn repeated_text_has_distinct_ids_and_queue_does_not_replace() {
        let mut c = Chat::new();
        let first = c.enqueue("hello".into()).unwrap();
        let second = c.enqueue("hello".into()).unwrap();
        assert_ne!(first, second); assert_eq!(c.pending.len(), 2);
        assert!(c.acknowledge(&first)); assert_eq!(c.pending[0].id, second);
        assert!(c.seen(&first, true)); assert!(!c.seen(&first, false));
    }
    #[test]
    fn maximum_bounded_state_roundtrips_with_json_escaping() {
        let path = std::env::temp_dir().join(format!("violet-chat-bound-{}", id()));
        let path = path.to_str().unwrap();
        let (mut c, _) = Chat::load(path, "pair");
        for _ in 0..32 { c.enqueue("\u{1}".repeat(4096)).unwrap(); }
        let lines = vec![(false, "\u{1}".repeat(16384)); 12];
        c.save("pair", &lines).unwrap();
        assert!(std::fs::metadata(path).unwrap().len() < 2 * 1024 * 1024);
        let (loaded, log) = Chat::load(path, "pair");
        assert_eq!(loaded.pending.len(), 32); assert_eq!(log, lines);
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn persisted_queue_and_echo_are_bound_to_pairing() {
        let path = std::env::temp_dir().join(format!("violet-chat-{}", id()));
        let path = path.to_str().unwrap();
        let (mut c, _) = Chat::load(path, "pair-a");
        let turn = c.enqueue("safe test".into()).unwrap();
        let lines = vec![(true, "safe test".into()), (false, "reply".into())];
        c.remember_transcript(&turn, false); c.save("pair-a", &lines).unwrap();
        let (loaded, log) = Chat::load(path, "pair-a");
        assert_eq!(loaded.conversation, c.conversation); assert_eq!(loaded.pending[0].id, turn);
        assert!(loaded.seen(&turn, true)); assert!(loaded.seen(&turn, false)); assert_eq!(log, lines);
        let (foreign, log) = Chat::load(path, "pair-b");
        assert!(foreign.pending.is_empty()); assert!(log.is_empty()); assert_ne!(foreign.conversation, c.conversation);
        std::fs::remove_file(path).unwrap();
    }
}
