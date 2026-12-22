//! One-way, write-once key publication from Storage to Sentinel.
//! Both mappings refer to the same zero-initialized, cacheable frame.
//! Only Storage may write. Release/acquire orders the immutable key bytes.
use core::sync::atomic::{AtomicU32, Ordering};

const READY: u32 = 0x314b_5356; // VSK1
const KEY_OFFSET: usize = 4;

/// The caller must supply a live, aligned key page.
pub unsafe fn ready(page: *const u8) -> bool {
    (*(page as *const AtomicU32)).load(Ordering::Acquire) == READY
}

/// Only the sole Storage thread may publish, into its writable mapping.
pub unsafe fn publish(page: *mut u8, key: &[u8; 32]) {
    if ready(page) || key.iter().all(|&b| b == 0) {
        return;
    }
    for (i, &byte) in key.iter().enumerate() {
        page.add(KEY_OFFSET + i).write_volatile(byte);
    }
    (*(page as *const AtomicU32)).store(READY, Ordering::Release);
}

/// The caller must supply Sentinel's read-only mapping (or a test page).
pub unsafe fn read(page: *const u8) -> Option<[u8; 32]> {
    if !ready(page) {
        return None;
    }
    let mut key = [0; 32];
    for (i, byte) in key.iter_mut().enumerate() {
        *byte = page.add(KEY_OFFSET + i).read_volatile();
    }
    key.iter().any(|&b| b != 0).then_some(key)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_published_nonzero_key_is_read_and_it_cannot_be_replaced() {
        let mut words = [0u32; 10];
        let page = words.as_mut_ptr().cast::<u8>();
        unsafe {
            assert_eq!(read(page), None);
            page.add(KEY_OFFSET).write_volatile(42);
            assert_eq!(read(page), None);
            publish(page, &[0; 32]);
            assert_eq!(read(page), None);
            publish(page, &[19; 32]);
            assert_eq!(read(page), Some([19; 32]));
            publish(page, &[20; 32]);
            assert_eq!(read(page), Some([19; 32]));
        }
    }
}
