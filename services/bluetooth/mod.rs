//! The Bluetooth host (README.md). runtime/open/bluetooth.rs builds it
//! into the Open Runtime; tests/integration builds it for the Mac.
#[cfg(target_pointer_width = "64")]
pub mod classic;
pub mod crypto;
pub mod gatt;
pub mod hid;
pub mod host;
pub mod smp;
pub mod text;
