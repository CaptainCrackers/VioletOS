//! Experimental rollback-resistant transaction boundary. Built by host tests
//! only until a device authenticated secure-head service exists.
//!
//! A complete canonical state record is stored in one of two durable disk
//! slots. A secure service holds a generation and a digest, and can advance
//! that pair atomically only from its current value. Disk slots alone cannot
//! establish freshness. The secure service must protect its state against
//! rollback, impersonation, and writes by any other caller.
//!
//! The Storage service must serialize writers. A successful readback must
//! mean the candidate is durable across loss of power. An interrupted or
//! uncertain commit is recovered from the secure head, never by choosing the
//! highest generation on disk.

use crate::crypt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Head {
    /// Stable identity of the device/volume namespace, assigned and
    /// authenticated by the trusted service.
    pub scope: [u8; 32],
    pub generation: u64,
    pub digest: [u8; 32],
}

impl Head {
    /// Hash the complete canonical record in a distinct domain, including its
    /// generation. The caller's record format must cover every protected field.
    pub fn of(scope: [u8; 32], generation: u64, record: &[u8]) -> Self {
        Self {
            scope,
            generation,
            digest: crypt::sha256(&[b"violet trusted state v1", &scope, &generation.to_le_bytes(), record]),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Slot {
    First,
    Second,
}

impl Slot {
    fn other(self) -> Self {
        match self {
            Self::First => Self::Second,
            Self::Second => Self::First,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    Backend,
    NoMatchingRecord,
    ReadbackMismatch,
    GenerationExhausted,
    CommitUncertain,
}

pub trait SecureHead {
    /// Read the authenticated head from trusted, rollback-resistant storage.
    fn load(&mut self) -> Result<Head, Error>;

    /// The trusted service must atomically check the exact previous head
    /// and the next generation, then durably advance to the new head.
    /// Any error may have occurred after the durable commit.
    fn compare_and_advance(&mut self, previous: Head, next: Head) -> Result<(), Error>;
}

pub trait DiskRecords {
    /// Compute the head from the actual complete record read from this slot,
    /// never from an unauthenticated cached digest supplied by the disk.
    /// Return None for a missing, malformed, or unauthenticated record.
    fn read(&mut self, slot: Slot) -> Result<Option<Head>, Error>;

    /// Write the complete candidate into the inactive slot and flush it.
    fn write_and_flush(&mut self, slot: Slot, head: Head, record: &[u8]) -> Result<(), Error>;
}

/// The authorized state is exactly the one named by the secure head.
/// A torn or replayed disk that holds neither record must stay closed.
pub fn recover(secure: &mut impl SecureHead, disk: &mut impl DiskRecords) -> Result<(Head, Slot), Error> {
    let head = secure.load()?;
    for slot in [Slot::First, Slot::Second] {
        if disk.read(slot)? == Some(head) {
            return Ok((head, slot));
        }
    }
    Err(Error::NoMatchingRecord)
}

/// Commit a complete replacement record. The old slot stays intact until
/// after the secure commit. The next transaction may then overwrite it.
/// The caller must reload the secure head after an uncertain result.
pub fn commit(secure: &mut impl SecureHead, disk: &mut impl DiskRecords, record: &[u8]) -> Result<Head, Error> {
    let (previous, active) = recover(secure, disk)?;
    let generation = previous.generation.checked_add(1).ok_or(Error::GenerationExhausted)?;
    let next = Head::of(previous.scope, generation, record);
    let inactive = active.other();
    disk.write_and_flush(inactive, next, record)?;
    if disk.read(inactive)? != Some(next) {
        return Err(Error::ReadbackMismatch);
    }
    secure.compare_and_advance(previous, next).map_err(|_| Error::CommitUncertain)?;
    Ok(next)
}
