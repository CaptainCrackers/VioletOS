//! One-shot RAM image for an offline clean reinstall on Fogona.
#![no_std]
#![allow(dead_code)]
#[path = "../../services/storage/journal.rs"]
mod journal;
mod restart;
mod probe_restart;
mod storage_layout;
mod ufs;

#[cfg(all(storage_check, reset_apply))]
compile_error!("A storage check must never enable formatting");

extern "C" {
    fn live_modem_log(label: *const u8, value: u64);
    fn live_usb_poll();
}

fn report(label: &[u8], value: u64) {
    unsafe { live_modem_log(label.as_ptr(), value) }
}

#[cfg(not(storage_check))]
fn run() -> Result<(), &'static [u8]> {
    let mut host = ufs::Host::open()?;
    let capacity = host.capacity();
    let bytes: u64 = include!(env!("VIOLET_RESET_SIZE"));
    let layout = storage_layout::reset_layout(|s| host.sector(s), capacity, bytes)?;
    report(b"reset userdata bytes \0", bytes);
    report(b"reset format blocks \0", layout.format_blocks().count() as u64 + 1);
    #[cfg(reset_apply)]
    quick_format(&mut host, &layout)?;
    Ok(())
}

#[cfg(storage_check)]
fn run() -> Result<(), &'static [u8]> {
    let mut host = ufs::Host::open()?;
    let capacity = host.capacity();
    storage_layout::find_daily(|sector| host.sector(sector), capacity)?;
    Ok(())
}

#[cfg(reset_apply)]
fn quick_format(host: &mut ufs::Host, layout: &storage_layout::ResetLayout) -> Result<(), &'static [u8]> {
    const BLOCK: usize = 4096;
    let zero = [0u8; BLOCK];
    let mut checked = [0u8; BLOCK];
    for at in layout.format_blocks() {
        host.write_blocks(at, &zero).map_err(|_| b"metadata write failed" as &[u8])?;
        unsafe { live_usb_poll(); }
    }
    host.flush().map_err(|_| b"metadata flush failed" as &[u8])?;
    for at in layout.format_blocks() {
        host.read_blocks(at, &mut checked).map_err(|_| b"metadata readback failed" as &[u8])?;
        if checked != zero { return Err(b"metadata readback differs"); }
    }
    let mut claim = [0u8; BLOCK];
    claim[..storage_layout::CLAIM.len()].copy_from_slice(storage_layout::CLAIM);
    let at = layout.userdata.start;
    host.write_blocks(at, &claim).and_then(|_| host.flush()).and_then(|_| host.read_blocks(at, &mut checked))
        .map_err(|_| b"userdata claim failed" as &[u8])?;
    if checked != claim { return Err(b"userdata claim readback differs"); }
    Ok(())
}

#[no_mangle]
pub extern "C" fn reset_open() -> i32 {
    match run() {
        Ok(()) => 1,
        Err(reason) => {
            let mut label = [0u8; 96];
            let prefix = b"reset failed: ";
            label[..prefix.len()].copy_from_slice(prefix);
            let n = reason.len().min(label.len() - prefix.len() - 2);
            label[prefix.len()..prefix.len() + n].copy_from_slice(&reason[..n]);
            label[prefix.len() + n] = b' ';
            report(&label, 0);
            0
        }
    }
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    loop { core::hint::spin_loop(); }
}
