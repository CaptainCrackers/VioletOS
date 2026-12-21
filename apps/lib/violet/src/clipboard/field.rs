//! One-line text geometry in Faceplate points. The same clipped range drives
//! drawing, tap hit testing and the system menu's anchor in device pixels.
use super::Editor;
use crate::faceplate::{self as fp, Style, Typography};
use crate::{Canvas, Color, Rect};
use std::borrow::Cow;

pub struct Field {
    style: Style,
    left: f32,
    top: f32,
    width: f32,
    password: bool,
}

impl Field {
    /// The editable projection, in the same coordinate space as this field.
    pub fn layout<'a>(&self, fonts: &'a Typography) -> crate::editing::Layout<'a> {
        crate::editing::Layout {
            fonts,
            style: self.style,
            left: self.left,
            width: self.width,
            top: self.top,
            bottom: self.top + self.style.line,
            lines: &[],
            policy: if self.password {
                super::Policy::Password
            } else {
                super::Policy::Editable
            },
        }
    }

    pub fn new(style: Style, left: f32, top: f32, width: f32) -> Self {
        Self { style, left, top, width, password: false }
    }

    pub fn password(mut self, password: bool) -> Self {
        self.password = password;
        self
    }

    fn display<'a>(&self, text: &'a str) -> Cow<'a, str> {
        if self.password {
            Cow::Owned("•".repeat(text.chars().count()))
        } else if text.contains(['\n', '\r']) {
            // A draft may contain multiple lines. Project only for display.
            Cow::Owned(text.replace(['\n', '\r'], " "))
        } else {
            Cow::Borrowed(text)
        }
    }

    fn width_to(&self, f: &Typography, text: &str, byte: usize) -> f32 {
        let part = &text[..text.floor_char_boundary(byte.min(text.len()))];
        f.width(self.style, &self.display(part))
    }

    fn origin(&self, f: &Typography, editor: &Editor, text: &str) -> f32 {
        self.left - (self.width_to(f, text, editor.caret()) + 2.0 - self.width).max(0.0)
    }

    /// Return the closest insertion point on a line (a UTF-8 byte index).
    pub fn hit(&self, f: &Typography, editor: &Editor, text: &str, x: f32) -> usize {
        let dx = x - self.origin(f, editor, text);
        self.nearest(f, text, dx)
    }

    /// Also used on unscrolled visual lines of multiline editors.
    pub fn nearest(&self, f: &Typography, text: &str, dx: f32) -> usize {
        let (mut lo, mut hi) = (0, text.len());
        while lo < hi {
            let mid = text.floor_char_boundary((lo + hi) / 2);
            let next = text.ceil_char_boundary(mid + 1);
            let centre = (self.width_to(f, text, mid) + self.width_to(f, text, next)) / 2.0;
            if dx < centre {
                hi = mid;
            } else {
                lo = next;
            }
        }
        crate::editing::boundary(text, lo)
    }

    pub fn anchor(&self, f: &Typography, editor: &Editor, text: &str) -> Rect {
        let origin = self.origin(f, editor, text);
        let range = editor.selection();
        let right = self.left + self.width;
        let start = (origin + self.width_to(f, text, range.start)).clamp(self.left, right - 1.5);
        let end = (origin + self.width_to(f, text, range.end)).min(right);
        fp::bounds(start, self.top, (end - start).max(1.5), self.style.line)
    }

    pub fn draw(&self, cv: &mut Canvas, f: &Typography, editor: &Editor, text: &str, ink: Color) {
        let clip = cv.clip();
        cv.set_clip(clip.intersect(fp::bounds(self.left, self.top - 2.0, self.width, self.style.line + 4.0)));
        let rect = self.anchor(f, editor, text);
        if !editor.selection().is_empty() {
            cv.round_rect_alpha(rect, 3.0, ink, 0.17);
        }
        f.label(cv, self.style, &self.display(text), self.origin(f, editor, text), self.top, ink);
        if editor.selection().is_empty() {
            cv.fill(rect, ink);
        }
        cv.set_clip(clip);
    }
}
