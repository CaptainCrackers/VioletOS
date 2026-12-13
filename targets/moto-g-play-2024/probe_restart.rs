use crate::restart;

// The same PM6125 PON channels and Motorola restart sequence used by Power.
unsafe fn reg(base: usize, word: usize) -> *mut u32 { (base as *mut u32).add(word) }
fn barrier() { unsafe { core::arch::asm!("dsb sy", options(nostack, preserves_flags)) } }
fn pon_ready(base: usize) -> bool {
    for _ in 0..2048 {
        let status = unsafe { reg(base, 2).read_volatile() } & 15;
        if status != 0 { return status == 1; }
    }
    false
}
fn pon_read(offset: u8) -> Option<u8> {
    const BASE: usize = 0x03e04700;
    unsafe { reg(BASE, 0).write_volatile((1 << 27) | (u32::from(offset) << 4)); }
    barrier();
    pon_ready(BASE).then(|| unsafe { reg(BASE, 6).read_volatile() as u8 })
}
fn pon_write(offset: u8, value: u8) -> bool {
    const BASE: usize = 0x026e0000;
    unsafe { reg(BASE, 4).write_volatile(u32::from(value)); }
    barrier();
    unsafe { reg(BASE, 0).write_volatile(u32::from(offset) << 4); }
    barrier();
    pon_ready(BASE) && pon_read(offset) == Some(value)
}
#[no_mangle]
pub extern "C" fn reset_bootloader() -> i32 {
    if !restart::prepare(pon_read, pon_write) { return 0; }
    unsafe { (0x0c12565c as *mut u32).write_volatile(0x77665500); }
    barrier();
    1
}
