//! BR/EDR profiles. The AArch64 host uses the A2DP source and AVRCP.
//! RFCOMM and HFP are still exercised on the host only.
pub mod source;
mod avrcp;
pub mod avdtp;
pub mod hfp;
pub mod l2cap;
pub mod rfcomm;
pub mod sbc;
