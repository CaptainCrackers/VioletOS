/// G.711 µ-law: 16 kHz speech in 8 bits a sample, half the bytes, fine for recognition.
pub fn mulaw(pcm: &[u8]) -> Vec<u8> {
    pcm.chunks_exact(2)
        .map(|b| {
            let v = i16::from_le_bytes([b[0], b[1]]) as i32;
            let sign = if v < 0 { 0x80 } else { 0 };
            let mag = (v.unsigned_abs().min(32635) + 0x84) as u32;
            let exp = (31 - mag.leading_zeros()).saturating_sub(7).min(7);
            let mant = (mag >> (exp + 3)) & 0x0f;
            !(sign | (exp << 4) as i32 | mant as i32) as u8
        })
        .collect()
}

/// G.711 µ-law back to s16le (the Mac's speech, record 0x24).
pub fn unmulaw(enc: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(enc.len() * 2);
    for &u in enc {
        let x = !u;
        let (exp, mant) = ((x >> 4) & 7, (x & 0x0f) as i32);
        let v = (((mant << 3) + 0x84) << exp) - 0x84;
        let v = if x & 0x80 != 0 { -v } else { v } as i16;
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}
