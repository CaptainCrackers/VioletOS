//! Host model of the prospective secure-record transaction. This fake is
//! deliberately independent of the ordinary disk and never built into an OS.
use crate::rollback::{self, DiskRecords, Error, Head, SecureHead, Slot};

#[derive(Clone)]
struct Record {
    scope: [u8; 32],
    generation: u64,
    bytes: Vec<u8>,
}

#[derive(Clone)]
struct Disk {
    slots: [Option<Record>; 2],
    fault: DiskFault,
    writes: usize,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DiskFault {
    None,
    BeforeWrite,
    TornWrite,
    AfterFlush,
    BadReadback,
}

fn index(slot: Slot) -> usize {
    match slot {
        Slot::First => 0,
        Slot::Second => 1,
    }
}

impl DiskRecords for Disk {
    fn read(&mut self, slot: Slot) -> Result<Option<Head>, Error> {
        Ok(self.slots[index(slot)].as_ref().map(|r| Head::of(r.scope, r.generation, &r.bytes)))
    }

    fn write_and_flush(&mut self, slot: Slot, head: Head, record: &[u8]) -> Result<(), Error> {
        self.writes += 1;
        if self.fault == DiskFault::BeforeWrite {
            return Err(Error::Backend);
        }
        let candidate = if self.fault == DiskFault::TornWrite {
            None
        } else if self.fault == DiskFault::BadReadback {
            Some(Record { scope: head.scope, generation: head.generation, bytes: b"changed after write".to_vec() })
        } else {
            Some(Record { scope: head.scope, generation: head.generation, bytes: record.to_vec() })
        };
        self.slots[index(slot)] = candidate;
        if matches!(self.fault, DiskFault::TornWrite | DiskFault::AfterFlush) {
            return Err(Error::Backend);
        }
        Ok(())
    }
}

struct Secure {
    head: Head,
    fault: SecureFault,
    advances: usize,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum SecureFault {
    None,
    Unavailable,
    BeforeAdvance,
    LostReply,
}

impl SecureHead for Secure {
    fn load(&mut self) -> Result<Head, Error> {
        if self.fault == SecureFault::Unavailable {
            return Err(Error::Backend);
        }
        Ok(self.head)
    }

    fn compare_and_advance(&mut self, previous: Head, next: Head) -> Result<(), Error> {
        if previous != self.head || previous.scope != next.scope || previous.generation.checked_add(1) != Some(next.generation)
            || self.fault == SecureFault::BeforeAdvance {
            return Err(Error::Backend);
        }
        self.advances += 1;
        self.head = next;
        if self.fault == SecureFault::LostReply {
            return Err(Error::Backend);
        }
        Ok(())
    }
}

const SCOPE: [u8; 32] = [19; 32];

fn fixture() -> (Secure, Disk) {
    let bytes = b"permission=allowed; pin_failures=0; shield=strict";
    let secure = Secure { head: Head::of(SCOPE, 1, bytes), fault: SecureFault::None, advances: 0 };
    let disk = Disk {
        slots: [Some(Record { scope: SCOPE, generation: 1, bytes: bytes.to_vec() }), None],
        fault: DiskFault::None,
        writes: 0,
    };
    (secure, disk)
}

const REVOKED: &[u8] = b"permission=denied; pin_failures=1; shield=strict";

#[test]
fn power_loss_before_secure_commit_keeps_only_the_previous_state() {
    for fault in [DiskFault::BeforeWrite, DiskFault::TornWrite, DiskFault::AfterFlush, DiskFault::BadReadback] {
        let (mut secure, mut disk) = fixture();
        let before = secure.head;
        disk.fault = fault;
        assert!(rollback::commit(&mut secure, &mut disk, REVOKED).is_err());
        assert_eq!(secure.advances, 0);
        disk.fault = DiskFault::None;
        assert_eq!(rollback::recover(&mut secure, &mut disk), Ok((before, Slot::First)));
        let new = rollback::commit(&mut secure, &mut disk, REVOKED).unwrap();
        assert_eq!(new, Head::of(SCOPE, 2, REVOKED));
        assert_eq!(rollback::recover(&mut secure, &mut disk), Ok((new, Slot::Second)));
    }
}

#[test]
fn power_loss_at_secure_commit_recovers_by_the_trusted_head() {
    for fault in [SecureFault::BeforeAdvance, SecureFault::LostReply] {
        let (mut secure, mut disk) = fixture();
        let before = secure.head;
        secure.fault = fault;
        assert_eq!(rollback::commit(&mut secure, &mut disk, REVOKED), Err(Error::CommitUncertain));
        secure.fault = SecureFault::None;
        let expected = if fault == SecureFault::BeforeAdvance {
            (before, Slot::First)
        } else {
            (Head::of(SCOPE, 2, REVOKED), Slot::Second)
        };
        assert_eq!(rollback::recover(&mut secure, &mut disk), Ok(expected));
    }
}

#[test]
fn whole_disk_rollback_and_same_generation_substitution_fail_closed() {
    let (mut secure, mut disk) = fixture();
    let mut old_disk = disk.clone();
    let new = rollback::commit(&mut secure, &mut disk, REVOKED).unwrap();
    assert_eq!(rollback::recover(&mut secure, &mut old_disk), Err(Error::NoMatchingRecord));
    for (generation, bytes) in [(2, b"permission=allowed".as_slice()), (3, REVOKED), (1, REVOKED)] {
        let mut tampered = disk.clone();
        tampered.slots[1] = Some(Record { scope: SCOPE, generation, bytes: bytes.to_vec() });
        assert_eq!(rollback::recover(&mut secure, &mut tampered), Err(Error::NoMatchingRecord));
    }
    assert_eq!(rollback::recover(&mut secure, &mut disk), Ok((new, Slot::Second)));
}

#[test]
fn a_second_device_cannot_supply_the_current_record_and_replay_cannot_advance() {
    let (mut secure, mut disk) = fixture();
    let foreign = Head::of([20; 32], 1, b"permission=allowed; pin_failures=0; shield=strict");
    let mut other = Secure { head: foreign, fault: SecureFault::None, advances: 0 };
    assert_eq!(rollback::recover(&mut other, &mut disk), Err(Error::NoMatchingRecord));
    let old = secure.head;
    let new = rollback::commit(&mut secure, &mut disk, REVOKED).unwrap();
    assert!(secure.compare_and_advance(old, Head::of(SCOPE, 2, b"forged update")).is_err());
    assert!(secure.compare_and_advance(new, old).is_err());
    assert_eq!(secure.head, new);
}

#[test]
fn missing_secure_service_or_exhausted_generation_never_writes_disk() {
    let (mut secure, mut disk) = fixture();
    secure.fault = SecureFault::Unavailable;
    assert_eq!(rollback::commit(&mut secure, &mut disk, REVOKED), Err(Error::Backend));
    assert_eq!(disk.writes, 0);
    secure.fault = SecureFault::None;
    let bytes = b"last valid record";
    secure.head = Head::of(SCOPE, u64::MAX, bytes);
    disk.slots[0] = Some(Record { scope: SCOPE, generation: u64::MAX, bytes: bytes.to_vec() });
    assert_eq!(rollback::commit(&mut secure, &mut disk, REVOKED), Err(Error::GenerationExhausted));
    assert_eq!(disk.writes, 0);
}

#[test]
fn losing_the_new_record_after_trusted_commit_never_resurrects_revoked_consent() {
    let (mut secure, mut disk) = fixture();
    rollback::commit(&mut secure, &mut disk, REVOKED).unwrap();
    disk.slots[1] = None;
    assert_eq!(rollback::recover(&mut secure, &mut disk), Err(Error::NoMatchingRecord));
    assert_eq!(rollback::commit(&mut secure, &mut disk, b"old permission"), Err(Error::NoMatchingRecord));
}

#[test]
fn repeated_commits_alternate_slots_and_cannot_recover_an_older_snapshot() {
    let (mut secure, mut disk) = fixture();
    let head2 = rollback::commit(&mut secure, &mut disk, REVOKED).unwrap();
    let mut snapshot = disk.clone();
    let update = b"permission=denied; pin_failures=2; shield=strict";
    disk.fault = DiskFault::AfterFlush;
    assert_eq!(rollback::commit(&mut secure, &mut disk, update), Err(Error::Backend));
    assert_eq!(rollback::recover(&mut secure, &mut disk), Ok((head2, Slot::Second)));
    disk.fault = DiskFault::None;
    let head3 = rollback::commit(&mut secure, &mut disk, update).unwrap();
    assert_eq!(head3, Head::of(SCOPE, 3, update));
    assert_eq!(rollback::recover(&mut secure, &mut disk), Ok((head3, Slot::First)));
    assert_eq!(rollback::recover(&mut secure, &mut snapshot), Err(Error::NoMatchingRecord));

    let foreign = Head::of([20; 32], 4, update);
    assert!(secure.compare_and_advance(head3, foreign).is_err());
    assert_eq!(secure.head, head3);
}
