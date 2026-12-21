//! The two open-runtime hosts share the same sender-bound wire format.
use crate::protocol::*;

pub fn send(
    pid: u32,
    path: &str,
    title: &str,
    installed: bool,
    route: u64,
    text: &str,
    large: bool,
    mut call: impl FnMut(Message) -> Message,
) {
    let name = path.strip_prefix("/apps/").unwrap_or("").split('/').next().unwrap_or("");
    let mut m = Message::new(EXECUTE, SCREEN_NOTICE, pid);
    m.arg = installed as u32 | (large as u32) << 1;
    for (d, b) in m.data[..20].iter_mut().zip(title.bytes()) {
        *d = if b.is_ascii_graphic() || b == b' ' { b } else { b'?' };
    }
    for (d, b) in m.data[20..].iter_mut().zip(name.bytes()) {
        *d = b;
    }
    m.tail = route.to_le_bytes();
    // Match the Inter atlas used for trusted prompts. Keep full UTF-8 in
    // history, never interpret control characters as field separators.
    let mut body = [0u8; 80];
    for (dst, c) in body.iter_mut().zip(text.chars()) {
        *dst = match c {
            ' '..='~' => c as u8,
            '’' => 0x92,
            '·' => 0xb7,
            c if c.is_whitespace() => b' ',
            _ => b'?',
        };
    }
    for (index, chunk) in body.chunks_exact(40).enumerate() {
        let mut part = Message::new(EXECUTE, SCREEN_NOTICE_TEXT, pid).with_arg(index as u32);
        part.put_text(chunk);
        if call(part).op != OK {
            return;
        }
    }
    call(m);
}
