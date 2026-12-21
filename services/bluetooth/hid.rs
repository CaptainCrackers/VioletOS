//! HID over GATT (the HID Service 1.0 and HOGP 1.0, with the HID 1.11
//! report descriptor format): the report map a keyboard or mouse serves,
//! parsed into the fields of each input report, and reports turned into
//! key presses, text and pointer motion. Pure.
//!
//! Keyboards: the eight modifier bits and the key array of usage page 7
//! (the boot protocol's layout is one case of it). Text is the US layout.
//! Mice: buttons (page 9), X, Y and the wheel (page 1). Consumer keys
//! (page 0x0c): volume up and down only.
use alloc::vec::Vec;

/// One field of an input report: where its bits are and what they mean.
#[derive(Clone, Debug, PartialEq)]
pub struct Field {
    pub report: u8,
    /// Bit offset in the report (after the report ID byte, if any).
    pub offset: u32,
    pub size: u32,
    pub count: u32,
    pub page: u16,
    /// Array fields: the usage of value v is min + v; variable fields: of item i, usages[i] (or min + i).
    pub usage_min: u32,
    pub usage_max: u32,
    pub usages: Vec<u32>,
    pub array: bool,
    pub relative: bool,
    pub logical_min: i32,
}

/// The input reports of a report map.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Map {
    pub fields: Vec<Field>,
    /// Whether reports carry an ID byte first.
    pub ids: bool,
}

fn item_value(d: &[u8], signed: bool) -> i64 {
    let mut v: u64 = 0;
    for (i, &b) in d.iter().enumerate() {
        v |= (b as u64) << (8 * i);
    }
    if signed && !d.is_empty() {
        let bits = 8 * d.len() as u32;
        if v >> (bits - 1) & 1 == 1 {
            return v as i64 - (1i64 << bits);
        }
    }
    v as i64
}

/// Parses a report map (HID 1.11 section 6.2.2). None for a malformed one.
pub fn parse(desc: &[u8]) -> Option<Map> {
    let mut map = Map::default();
    let (mut page, mut lmin, mut size, mut count, mut report) = (0u16, 0i32, 0u32, 0u32, 0u8);
    let mut stack: Vec<(u16, i32, u32, u32, u8)> = Vec::new();
    let (mut usages, mut umin, mut umax): (Vec<u32>, Option<u32>, Option<u32>) = (Vec::new(), None, None);
    // Bits used so far in each report ID's input report.
    let mut used: Vec<(u8, u32)> = Vec::new();
    let mut i = 0;
    while i < desc.len() {
        let prefix = desc[i];
        if prefix == 0xfe {
            // A long item: skipped.
            let n = *desc.get(i + 1)? as usize;
            i += 3 + n;
            continue;
        }
        let n = [0, 1, 2, 4][(prefix & 3) as usize];
        let data = desc.get(i + 1..i + 1 + n)?;
        i += 1 + n;
        let (kind, tag) = ((prefix >> 2) & 3, prefix >> 4);
        let u = item_value(data, false);
        match (kind, tag) {
            // Main items.
            (0, 8) => {
                // Input.
                let flags = u as u32;
                let at = used.iter().position(|e| e.0 == report).unwrap_or_else(|| {
                    used.push((report, 0));
                    used.len() - 1
                });
                let constant = flags & 1 != 0;
                if !constant && size > 0 && size <= 32 && count > 0 && count <= 64 && map.fields.len() < 32 {
                    // A usage without the page names it in the current page.
                    let full = |x: u32| if x >> 16 == 0 { (page as u32) << 16 | x } else { x };
                    let usages: Vec<u32> = usages.iter().map(|&x| full(x)).collect();
                    map.fields.push(Field {
                        report,
                        offset: used[at].1,
                        size,
                        count,
                        page,
                        usage_min: umin.map_or(0, full),
                        usage_max: umax.map_or(0, full),
                        usages,
                        array: flags & 2 == 0,
                        relative: flags & 4 != 0,
                        logical_min: lmin,
                    });
                }
                used[at].1 += size * count;
                usages.clear();
                umin = None;
                umax = None;
            }
            (0, _) => {
                // Output, Feature, Collection, End Collection: the locals go.
                usages.clear();
                umin = None;
                umax = None;
            }
            // Global items.
            (1, 0) => page = u as u16,
            (1, 1) => lmin = item_value(data, true) as i32,
            (1, 7) => size = u as u32,
            (1, 9) => count = u as u32,
            (1, 8) => {
                report = u as u8;
                map.ids = true;
            }
            (1, 10) => stack.push((page, lmin, size, count, report)),
            (1, 11) => (page, lmin, size, count, report) = stack.pop()?,
            (1, _) => {}
            // Local items.
            (2, 0) => {
                if usages.len() < 64 {
                    usages.push(if n == 4 { u as u32 } else { u as u32 & 0xffff });
                }
            }
            (2, 1) => umin = Some(if n == 4 { u as u32 } else { u as u32 & 0xffff }),
            (2, 2) => umax = Some(if n == 4 { u as u32 } else { u as u32 & 0xffff }),
            _ => {}
        }
    }
    Some(map)
}

fn bits(r: &[u8], offset: u32, size: u32) -> u32 {
    let mut v = 0u32;
    for k in 0..size {
        let bit = offset + k;
        let byte = (bit / 8) as usize;
        if byte < r.len() && r[byte] >> (bit % 8) & 1 == 1 {
            v |= 1 << k;
        }
    }
    v
}
fn signed(v: u32, size: u32) -> i32 {
    if size < 32 && v >> (size - 1) & 1 == 1 {
        (v as i64 - (1i64 << size)) as i32
    } else {
        v as i32
    }
}

/// What one input report says, in usages (page << 16 | id).
#[derive(Debug, Default, PartialEq)]
pub struct Decoded {
    /// Usages held down: keys, modifiers, buttons, consumer keys.
    pub down: Vec<u32>,
    pub dx: i32,
    pub dy: i32,
    pub wheel: i32,
}

pub const KEYBOARD: u16 = 0x07;
pub const BUTTON: u16 = 0x09;
pub const DESKTOP: u16 = 0x01;
pub const CONSUMER: u16 = 0x0c;

impl Map {
    /// Decodes a report (as the Report characteristic carries it: without
    /// its ID, which the Report Reference descriptor gives as `id`).
    pub fn decode(&self, id: u8, r: &[u8]) -> Decoded {
        let mut d = Decoded::default();
        for f in self.fields.iter().filter(|f| f.report == id || !self.ids) {
            for k in 0..f.count {
                let v = bits(r, f.offset + k * f.size, f.size);
                if f.array {
                    // An index into the usage range (0 and the error codes 1-3 of page 7: nothing).
                    let value = (signed(v, f.size) - f.logical_min.min(0)) as u32;
                    let usage = if !f.usages.is_empty() {
                        match f.usages.get(value as usize) {
                            Some(&u) => u,
                            None => continue,
                        }
                    } else {
                        f.usage_min + value
                    };
                    if v != 0 && usage <= f.usage_max.max(f.usage_min) && !(f.page == KEYBOARD && (usage & 0xffff) < 4) {
                        d.down.push(usage);
                    }
                    continue;
                }
                let usage = f.usages.get(k as usize).copied().or(f.usages.last().copied().filter(|_| !f.usages.is_empty())).unwrap_or(f.usage_min + k);
                match (usage >> 16) as u16 {
                    DESKTOP => {
                        let s = if f.logical_min < 0 { signed(v, f.size) } else { v as i32 };
                        match usage & 0xffff {
                            0x30 => d.dx += s,
                            0x31 => d.dy += s,
                            0x38 => d.wheel += s,
                            _ => {}
                        }
                    }
                    _ if v != 0 && f.size == 1 => d.down.push(usage),
                    _ => {}
                }
            }
        }
        d
    }
}

/// The boot keyboard's report map (HID 1.11 Appendix B.1): what a keyboard
/// in boot protocol mode sends, for reports of the Boot Keyboard Input characteristic.
pub const BOOT_KEYBOARD: &[u8] = &[
    0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x08, 0x81, 0x01, 0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
    0xc0,
];

/// A key change for the app in front.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Key {
    /// The usage (page << 16 | id).
    pub usage: u32,
    pub down: bool,
    /// The character a press types, if it types one.
    pub text: Option<char>,
}

/// Keyboard page usages 0x04-0x38 on a US layout: (plain, shifted).
const US: &[u8; 106] = b"aAbBcCdDeEfFgGhHiIjJkKlLmMnNoOpPqQrRsStTuUvVwWxXyYzZ1!2@3#4$5%6^7&8*9(0)\n\n\0\0\x08\x08\t\t  -_=+[{]}\\|\0\0;:'\"`~,<.>/?";

/// The character usage `id` of page 7 types, with shift held or not.
pub fn typed(id: u32, shift: bool) -> Option<char> {
    if !(0x04..=0x38).contains(&id) {
        return None;
    }
    let c = US[((id - 4) * 2 + shift as u32) as usize];
    (c != 0).then_some(c as char)
}

/// Turns successive reports into presses and releases.
#[derive(Default)]
pub struct Keyboard {
    held: Vec<u32>,
}
impl Keyboard {
    pub fn report(&mut self, now: &[u32]) -> Vec<Key> {
        let mut out = Vec::new();
        // Shortcuts have a key event but must not also type their letter.
        let command = now.iter().any(|&u| matches!(u, 0x07_00e0 | 0x07_00e3 | 0x07_00e4 | 0x07_00e7));
        let shift = now.iter().any(|&u| u == 0x07_00e1 || u == 0x07_00e5);
        for &u in &self.held {
            if !now.contains(&u) {
                out.push(Key { usage: u, down: false, text: None });
            }
        }
        for &u in now {
            if !self.held.contains(&u) {
                let text = if !command && u >> 16 == KEYBOARD as u32 { typed(u & 0xffff, shift) } else { None };
                out.push(Key { usage: u, down: true, text });
            }
        }
        self.held = now.iter().copied().take(16).collect();
        out
    }
    pub fn clone_held(&self) -> Keyboard {
        Keyboard { held: self.held.clone() }
    }
    /// The link went: everything held is released.
    pub fn release(&mut self) -> Vec<Key> {
        self.report(&[])
    }
}
