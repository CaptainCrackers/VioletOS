//! Shared text editing. The field owns the selection, the runtime owns the
//! menu, the clipboard and the one-use right to transfer the selection.
//! All offsets and limits here are UTF-8 bytes.
mod field;
mod hold;
pub use field::Field;
pub use hold::Hold;

use crate::{
    keyboard::{Key, Keyboard},
    Event, Rect,
};
use std::{
    fs::{File, OpenOptions},
    io::{Read, Write},
    ops::Range,
};
use unicode_segmentation::UnicodeSegmentation;

pub const LIMIT: usize = 16 * 1024;
const DEVICE: &str = "/dev/violet/clipboard";

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Policy {
    Editable,
    ReadOnly,
    Password,
    Link,
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u16)]
pub enum Action {
    SelectAll = 1,
    Copy,
    CopyAll,
    Cut,
    Paste,
    Undo,
    More,
}

impl Action {
    pub fn from_event(e: &Event) -> Option<Self> {
        if e.kind != crate::device::EDIT {
            return None;
        }
        Some(match e.code {
            1 => Self::SelectAll,
            2 => Self::Copy,
            3 => Self::CopyAll,
            4 => Self::Cut,
            5 => Self::Paste,
            6 => Self::Undo,
            7 => Self::More,
            _ => return None,
        })
    }
}

// No buffer on a descriptor and no read-to-EOF loop. Each grant is spent by
// one syscall. A short write, including a driver error, never completes a Cut.
trait Transfer {
    fn copy(&mut self, bytes: &[u8]) -> bool;
    fn paste(&mut self) -> Option<String>;
}

struct System;
impl Transfer for System {
    fn copy(&mut self, bytes: &[u8]) -> bool {
        OpenOptions::new()
            .write(true)
            .open(DEVICE)
            .and_then(|mut f| f.write(bytes))
            .ok()
            == Some(bytes.len())
    }
    fn paste(&mut self) -> Option<String> {
        let mut buf = vec![0; LIMIT];
        let n = File::open(DEVICE).ok()?.read(&mut buf).ok()?;
        buf.truncate(n);
        String::from_utf8(buf).ok().filter(|s| !s.is_empty())
    }
}

#[derive(Default)]
pub struct Editor {
    range: Range<usize>,
    undo: Option<(String, Range<usize>)>,
}

impl Editor {
    /// Start a new field, forgetting the previous field's undo.
    pub fn reset(&mut self, text: &str) {
        self.undo = None;
        self.range = text.len()..text.len();
    }

    pub fn caret(&self) -> usize {
        self.range.end
    }
    pub fn selection(&self) -> Range<usize> {
        self.range.clone()
    }
    pub fn select(&mut self, text: &str, r: Range<usize>) {
        let a = crate::editing::boundary(text, r.start);
        let b = crate::editing::boundary(text, r.end);
        self.range = a.min(b)..a.max(b);
    }

    pub fn word(&mut self, text: &str, at: usize) {
        let pos = crate::editing::boundary(text, at);
        let mut previous = 0..0;
        for (a, part) in text.split_word_bound_indices() {
            let b = a + part.len();
            if pos < b {
                self.range = if part.trim().is_empty() {
                    if pos == a {
                        previous
                    } else {
                        pos..pos
                    }
                } else {
                    a..b
                };
                return;
            }
            previous = a..b;
        }
        self.range = previous;
    }

    fn actions(&self, text: &str, policy: Policy) -> u16 {
        use Action::*;
        let mut mask = 0;
        let mut add = |a| mask |= 1 << a as u16;
        let editable = matches!(policy, Policy::Editable | Policy::Password);
        let selected = !self.range.is_empty() && text.get(self.range.clone()).is_some();
        if !text.is_empty() {
            if self.range != (0..text.len()) && policy != Policy::Link {
                add(SelectAll);
            }
            if policy != Policy::Password {
                if selected {
                    add(Copy);
                }
                if policy != Policy::Link {
                    add(CopyAll);
                }
                if selected && editable {
                    add(Cut);
                }
            }
        }
        if policy == Policy::Link {
            add(More);
        }
        if editable {
            add(Paste);
            if self.undo.is_some() && policy != Policy::Password {
                add(Undo);
            }
        }
        mask
    }

    /// Ask the system to present choices, without querying clipboard state.
    pub fn menu(&self, text: &str, policy: Policy, anchor: Rect) -> bool {
        let mut mask = self.actions(text, policy);
        if self.range == (0..text.len()) {
            mask &= !(1 << Action::CopyAll as u16);
        }
        crate::sys(&format!(
            "edit {mask} {} {} {} {}",
            anchor.x0, anchor.y0, anchor.x1, anchor.y1
        )) == "ok"
    }

    pub fn dismiss(&self) {
        let _ = crate::sys("edit 0");
    }

    /// Consume an edit event, even when the field forbids its action. A
    /// synthetic Event alone has no authority to transfer data.
    pub fn handle(&mut self, e: &Event, text: &mut String, max: usize, policy: Policy) -> bool {
        let Some(action) = Action::from_event(e) else {
            return false;
        };
        self.apply(action, text, max, policy, &mut System);
        true
    }

    fn apply(&mut self, action: Action, text: &mut String, max: usize, policy: Policy, io: &mut impl Transfer) {
        use Action::*;
        if self.actions(text, policy) & (1 << action as u16) == 0 {
            return;
        }
        match action {
            SelectAll => self.range = 0..text.len(),
            Copy | CopyAll | Cut => {
                let src = if action == CopyAll {
                    text.as_str()
                } else {
                    &text[self.range.clone()]
                };
                if !src.is_empty() && src.len() <= LIMIT && io.copy(src.as_bytes()) && action == Cut {
                    self.replace(text, "", max);
                }
            }
            Paste => {
                if let Some(insert) = io.paste() {
                    self.replace(text, &insert, max);
                    if policy == Policy::Password {
                        self.undo = None;
                    }
                }
            }
            Undo => {
                self.undo(text);
            }
            More => {}
        }
    }

    pub fn undo(&mut self, text: &mut String) -> bool {
        let Some((value, range)) = self.undo.take() else {
            return false;
        };
        *text = value;
        self.range = range;
        true
    }

    pub fn replace(&mut self, text: &mut String, insert: &str, max: usize) -> bool {
        if text.get(self.range.clone()).is_none() || (self.range.is_empty() && insert.is_empty()) {
            return false;
        }
        let len = (text.len() - self.range.len()).saturating_add(insert.len());
        if len > max && len >= text.len() {
            return false;
        }
        self.undo = Some((text.clone(), self.range.clone()));
        let end = self.range.start + insert.len();
        text.replace_range(self.range.clone(), insert);
        let stop = crate::editing::boundary(text, end);
        let end = if stop == end {
            end
        } else {
            stop + text[stop..].graphemes(true).next().unwrap().len()
        };
        self.range = end..end;
        true
    }

    /// Use the existing keyboard's shift/page handling for on-screen and
    /// physical input and the same replacement path as Paste.
    pub fn press(&mut self, keys: &mut Keyboard, key: Key, text: &mut String, max: usize) -> bool {
        if key == Key::Back {
            if self.range.is_empty() {
                let Some((pos, _)) = text
                    .get(..self.caret())
                    .and_then(|s| s.grapheme_indices(true).next_back())
                else {
                    return false;
                };
                self.range.start = pos;
            }
            return self.replace(text, "", max);
        }
        let mut typed = String::new();
        if !keys.press(key, &mut typed, 4) {
            return false;
        }
        typed.is_empty() || self.replace(text, &typed, max)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Action::*;
    use Policy::*;

    #[derive(Default)]
    struct Fake {
        value: String,
        fail: bool,
        transfers: usize,
    }
    impl Transfer for Fake {
        fn copy(&mut self, bytes: &[u8]) -> bool {
            self.transfers += 1;
            if self.fail {
                return false;
            }
            self.value = std::str::from_utf8(bytes).unwrap().into();
            true
        }
        fn paste(&mut self) -> Option<String> {
            self.transfers += 1;
            (!self.value.is_empty()).then(|| self.value.clone())
        }
    }

    #[test]
    fn clipboard_transfer_is_exact_and_reversible() {
        let mut io = Fake::default();
        let mut e = Editor::default();
        for sample in [
            "🧑🏽‍🚀",
            "caf\u{e9} e\u{301}",
            "https://example.org/a%20b?q=x#y",
            "\n two\nlines \r\n",
        ] {
            let mut text = sample.to_string();
            e.reset(&text);
            e.apply(CopyAll, &mut text, LIMIT, ReadOnly, &mut io);
            assert!(io.value == sample);
            text = "🪷élan\n".into();
            e.reset(&text);
            e.select(&text, 4..9);
            e.apply(Paste, &mut text, LIMIT, Editable, &mut io);
            assert!(text == format!("🪷{sample}\n"));
            assert_eq!(e.caret(), 4 + sample.len());
            assert!(e.selection().is_empty());
            assert!(e.undo(&mut text));
            assert!(text == "🪷élan\n");
            assert_eq!(e.selection(), 4..9);
            e.select(&text, 4..4);
            e.apply(Paste, &mut text, LIMIT, Editable, &mut io);
            assert!(text == format!("🪷{sample}élan\n"));
            assert_eq!(e.caret(), 4 + sample.len());
        }
    }

    #[test]
    fn clipboard_field_policy_and_atomic_cut() {
        let mut e = Editor::default();
        let mut io = Fake::default();
        let mut text = String::from("café🌷");
        e.apply(SelectAll, &mut text, LIMIT, Editable, &mut io);
        for (policy, action) in [
            (Password, Copy),
            (Password, Cut),
            (Password, CopyAll),
            (ReadOnly, Cut),
            (ReadOnly, Paste),
        ] {
            e.apply(action, &mut text, LIMIT, policy, &mut io);
        }
        assert_eq!(io.transfers, 0);
        io.fail = true;
        e.apply(Cut, &mut text, LIMIT, Editable, &mut io);
        assert!(text == "café🌷" && e.selection() == (0..text.len()));
        io.fail = false;
        e.apply(Cut, &mut text, LIMIT, Editable, &mut io);
        assert!(text.is_empty() && io.value == "café🌷");
        assert!(e.undo(&mut text));
        e.select(&text, 0..0);
        e.apply(Paste, &mut text, 10, Editable, &mut io);
        assert!(text == "café🌷" && e.caret() == 0);
        for mut bad in [String::new(), "🌷".repeat(LIMIT / 4 + 1)] {
            let len = bad.len();
            e.select(&bad, 0..len);
            e.apply(Cut, &mut bad, LIMIT, Editable, &mut io);
            assert!(bad.len() == len && io.value == "café🌷");
        }
    }
}
