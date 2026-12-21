//! Durable typed-message receipts. The queue is saved before a receipt is sent
//! and before a request is dispatched, so a crash cannot rerun a possibly
//! completed turn.
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub enum Outcome {
    Queued,
    Running,
    Done(String),
    Failed(String),
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Turn {
    pub id: String,
    pub text: String,
    pub outcome: Outcome,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Journal {
    pub scope: String,
    pub retired: Vec<String>,
    pub turns: Vec<Turn>,
}

pub fn valid_id(id: &str) -> bool {
    (id.len() == 32 || id.len() == 36) && id.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
}

pub fn receipt(scope: &str, id: &str, error: Option<&str>) -> Value {
    let mut packet = json!({"t":"typed_status", "conversation_id":scope, "message_id":id, "status":if error.is_some(){"error"}else{"accepted"}});
    if let Some(error) = error {
        packet["error"] = json!(error);
    }
    packet
}

pub fn reset_receipt(scope: &str, error: Option<&str>) -> Value {
    let mut packet = json!({"t":"conversation_status", "conversation_id":scope,"status":if error.is_some(){"error"}else{"accepted"}});
    if let Some(error) = error {
        packet["error"] = json!(error);
    }
    packet
}

pub fn state(scope: &str, state: &str) -> Value {
    json!({"t":"state", "conversation_id":scope,"state":state})
}

pub fn transcript(scope: &str, id: &str, text: &str) -> Value {
    json!({"t":"transcript","conversation_id":scope,"message_id":id,"who":"agent","text":text,"final":true})
}

impl Journal {
    pub fn validate_reset(&self, scope: &str) -> Result<(), &'static str> {
        if !valid_id(scope) {
            return Err("Invalid conversation identifier.");
        }
        if self.scope == scope {
            return Ok(());
        }
        if self.retired.iter().any(|id| id == scope) {
            return Err("That conversation has already ended.");
        }
        Ok(())
    }

    pub fn reset(&mut self, scope: &str) -> Result<(), &'static str> {
        self.validate_reset(scope)?;
        if self.scope == scope {
            return Ok(());
        }
        if !self.scope.is_empty() {
            self.retired.push(std::mem::take(&mut self.scope));
        }
        self.scope = scope.to_owned();
        self.turns.clear();
        Ok(())
    }

    pub fn accept(&mut self, scope: &str, id: &str, text: &str) -> Result<(), &'static str> {
        if scope != self.scope || !valid_id(scope) || !valid_id(id) {
            return Err("Conversation or message identifier is invalid.");
        }
        if text.is_empty() || text.len() > 4096 {
            return Err("Message is empty or too long.");
        }
        if let Some(existing) = self.turns.iter().find(|t| t.id == id) {
            return if existing.text == text {
                Ok(())
            } else {
                Err("This message identifier was already used for different text.")
            };
        }
        if self.turns.len() >= 2048 {
            return Err("Conversation storage is full. Start a new conversation.");
        }
        if self
            .turns
            .iter()
            .filter(|t| matches!(t.outcome, Outcome::Queued | Outcome::Running))
            .count()
            >= 32
        {
            return Err("Too many waiting messages.");
        }
        self.turns.push(Turn {
            id: id.to_owned(),
            text: text.to_owned(),
            outcome: Outcome::Queued,
        });
        Ok(())
    }

    pub fn responses(&self, id: &str) -> Vec<Value> {
        let Some(turn) = self.turns.iter().find(|t| t.id == id) else {
            return Vec::new();
        };
        match &turn.outcome {
            Outcome::Failed(error) => vec![receipt(&self.scope, id, Some(error))],
            Outcome::Done(text) => vec![
                receipt(&self.scope, id, None),
                transcript(&self.scope, id, text),
            ],
            _ => vec![receipt(&self.scope, id, None)],
        }
    }

    pub fn dispatch(&mut self) -> Option<Turn> {
        if self.turns.iter().any(|t| t.outcome == Outcome::Running) {
            return None;
        }
        let next = self
            .turns
            .iter_mut()
            .find(|t| t.outcome == Outcome::Queued)?;
        next.outcome = Outcome::Running;
        Some(next.clone())
    }

    pub fn finish(&mut self, scope: &str, id: &str, outcome: Outcome) -> bool {
        if scope != self.scope {
            return false;
        }
        let Some(turn) = self
            .turns
            .iter_mut()
            .find(|t| t.id == id && t.outcome == Outcome::Running)
        else {
            return false;
        };
        turn.outcome = outcome;
        true
    }

    pub fn recover(&mut self) -> bool {
        let mut changed = false;
        for turn in &mut self.turns {
            if turn.outcome == Outcome::Running {
                turn.outcome = Outcome::Failed(
                    "Windows companion restarted during this turn. Please send it again.".into(),
                );
                changed = true;
            }
        }
        changed
    }

    pub fn context(&self, current: &Turn) -> String {
        let mut history = Vec::new();
        for turn in self
            .turns
            .iter()
            .rev()
            .filter(|t| matches!(t.outcome, Outcome::Done(_)))
            .take(12)
        {
            if let Outcome::Done(reply) = &turn.outcome {
                history.push(format!("User: {}\nAssistant: {}", turn.text, reply));
            }
        }
        history.reverse();
        history.push(format!("User: {}", current.text));
        history.join("\n\n")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const A: &str = "11111111111111111111111111111111";
    const B: &str = "22222222222222222222222222222222";
    const C: &str = "33333333333333333333333333333333";
    #[test]
    fn durable_receipts_replay_and_reject_changed_text() {
        let mut journal = Journal::default();
        journal.reset(A).unwrap();
        journal.accept(A, B, "hello").unwrap();
        journal.accept(A, B, "hello").unwrap();
        assert!(journal.accept(A, B, "different").is_err());
        assert_eq!(journal.turns.len(), 1);
        assert_eq!(journal.dispatch().unwrap().id, B);
        assert!(journal.dispatch().is_none());
        assert!(journal.finish(A, B, Outcome::Done("hi".into())));
        let saved = serde_json::to_vec(&journal).unwrap();
        let loaded: Journal = serde_json::from_slice(&saved).unwrap();
        assert_eq!(loaded.responses(B)[1]["text"], "hi");
    }
    #[test]
    fn interrupted_turn_and_retired_scope_cannot_run_twice() {
        let mut journal = Journal::default();
        journal.reset(A).unwrap();
        journal.accept(A, B, "hello").unwrap();
        journal.dispatch();
        assert!(journal.recover());
        assert_eq!(journal.responses(B)[0]["status"], "error");
        assert!(journal.dispatch().is_none());
        journal.reset(C).unwrap();
        assert!(journal.reset(A).is_err());
        assert!(!journal.finish(A, B, Outcome::Done("late".into())));
    }
}
