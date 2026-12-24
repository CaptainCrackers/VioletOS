//! Numeric Fogona warm-reset history. No console text crosses the Settings API.
extern crate alloc;
use alloc::string::String;
use core::fmt::Write;

const MAGIC: u32 = 0x3148_4356; // VCH1, crash_history.h
const SLOTS: usize = 8;
const WORDS: usize = 4 + SLOTS * 8;

fn describe(words: &[u32; WORDS], current: u32) -> Option<String> {
    let head = words[1] as usize;
    let count = words[2] as usize;
    if words[0] != MAGIC || head >= SLOTS || count > SLOTS || (count < SLOTS && head != count) {
        return None;
    }
    let mut check = 2166136261u32;
    for word in &words[4..] {
        for byte in word.to_le_bytes() {
            check = (check ^ u32::from(byte)).wrapping_mul(16777619);
        }
    }
    if words[3] != (check ^ (words[2] << 8) ^ words[1]) {
        return None;
    }
    let mut text = String::new();
    let mut previous = "Unknown";
    for step in 0..count {
        let slot = (head + SLOTS - 1 - step) % SLOTS;
        let start = 4 + slot * 8;
        let r = &words[start..start + 8];
        let reason = match r[1] {
            1 => "Service fault",
            2 => "Supervisor stop",
            3 => "Requested restart",
            4 => "Bootloader request",
            _ => return None,
        };
        if previous == "Unknown" && r[0] == current.wrapping_sub(1) {
            // An isolated service may recover. It is evidence of a fault,
            // never sufficient on its own to attribute a subsequent reset.
            previous = if r[1] == 1 { "Fault observed" } else { reason };
        }
        let pc = u64::from(r[4]) | (u64::from(r[5]) << 32);
        let lr = u64::from(r[6]) | (u64::from(r[7]) << 32);
        let _ = writeln!(text, "Boot {}|{}", r[0], reason);
        if r[1] == 1 {
            let _ = writeln!(text, "Service {}|Fault {}\nPC|{pc:#x}\nLR|{lr:#x}", r[2], r[3]);
        } else if r[1] == 2 {
            let _ = writeln!(text, "Caller|{lr:#x}");
        }
    }
    Some(alloc::format!("Last boot|{previous}\n{text}"))
}

#[cfg(fogona_usb_status)]
pub(super) fn command(clear: bool) -> String {
    use core::sync::atomic::AtomicU32;
    // fogona_supervisor.h maps this page only into the runtime and supervisor.
    // [sequence, epoch, clear request, reserved, fixed snapshot ...].
    let page = unsafe { &*(0x09b2_0000 as *const [AtomicU32; 4 + WORDS]) };
    exchange(page, clear)
}

#[cfg(any(test, fogona_usb_status))]
fn exchange(page: &[core::sync::atomic::AtomicU32; 4 + WORDS], clear: bool) -> String {
    use core::sync::atomic::{fence, Ordering};
    for _ in 0..3 {
        let seq = page[0].load(Ordering::Acquire);
        if seq == 0 || seq & 1 != 0 {
            continue;
        }
        if page[2].load(Ordering::Acquire) != 0 {
            return String::from("Clearing|Please wait\n");
        }
        let boot = page[1].load(Ordering::Relaxed);
        let snapshot = core::array::from_fn(|i| page[i + 4].load(Ordering::Relaxed));
        fence(Ordering::Acquire);
        if page[0].load(Ordering::Relaxed) == seq {
            if let Some(text) = describe(&snapshot, boot) {
                if clear {
                    // The supervisor clears only the generation we reviewed.
                    page[2].store(seq, Ordering::Release);
                    return String::from("ok\n");
                }
                return text;
            }
        }
    }
    String::from("error unavailable\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restart_reason_belongs_to_the_immediately_preceding_boot() {
        let mut data = [0; WORDS];
        data[..4].copy_from_slice(&[MAGIC, 1, 1, 0]);
        data[4..6].copy_from_slice(&[4, 3]);
        seal(&mut data);
        assert_eq!(describe(&data, 5).unwrap(), "Last boot|Requested restart\nBoot 4|Requested restart\n");
        assert!(describe(&data, 6).unwrap().starts_with("Last boot|Unknown"));
    }

    #[test]
    fn clear_only_requests_a_complete_snapshot() {
        use core::sync::atomic::{AtomicU32, Ordering::Relaxed};
        let page: [AtomicU32; 4 + WORDS] = core::array::from_fn(|_| AtomicU32::new(0));
        let mut data = [0; WORDS];
        data[0] = MAGIC;
        seal(&mut data);
        for (word, value) in page[4..].iter().zip(data) { word.store(value, Relaxed); }
        page[0].store(3, Relaxed);
        assert!(exchange(&page, true).starts_with("error"));
        assert_eq!(page[2].load(Relaxed), 0);
        page[0].store(4, Relaxed);
        assert!(exchange(&page, false).starts_with("Last boot"));
        assert_eq!(exchange(&page, true).trim(), "ok");
        assert_eq!(page[2].load(Relaxed), 4);
        assert!(exchange(&page, false).starts_with("Clearing"));
        page[2].store(0, Relaxed);
        page[7].fetch_xor(1, Relaxed);
        assert!(exchange(&page, true).starts_with("error"));
        assert_eq!(page[2].load(Relaxed), 0);
    }

    fn seal(data: &mut [u32; WORDS]) {
        let mut h = 2166136261u32;
        for w in &data[4..] {
            for b in w.to_le_bytes() {
                h = (h ^ u32::from(b)).wrapping_mul(16777619);
            }
        }
        data[3] = h ^ (data[2] << 8) ^ data[1];
    }

    #[test]
    fn empty_corrupt_and_unpublished() {
        let mut data = [0; WORDS];
        assert_eq!(describe(&data, 2), None);
        data[0] = MAGIC;
        seal(&mut data);
        assert_eq!(describe(&data, 2).unwrap(), "Last boot|Unknown\n");
        data[1] = 9;
        seal(&mut data);
        assert_eq!(describe(&data, 2), None);
        data[1] = 0;
        data[2] = 1;
        seal(&mut data);
        assert_eq!(describe(&data, 2), None);
    }

    #[test]
    fn wrap_reads_newest_first_without_inventing_a_reset_cause() {
        let mut data = [0; WORDS];
        data[..3].copy_from_slice(&[MAGIC, 1, 8]);
        for (i, row) in data[4..].chunks_exact_mut(8).enumerate() {
            row.copy_from_slice(&[i as u32, 1, 2, 5, 7, 1, 9, 2]);
        }
        seal(&mut data);
        let report = describe(&data, 1).unwrap();
        assert!(report.starts_with("Last boot|Fault observed\nBoot 0|Service fault\n"));
        assert!(report.contains("PC|0x100000007\nLR|0x200000009\nBoot 7|"));
        assert!(describe(&data, 10).unwrap().starts_with("Last boot|Unknown"));
        data[9] ^= 1;
        assert_eq!(describe(&data, 1), None);
    }
}
