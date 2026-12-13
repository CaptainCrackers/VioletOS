# Private Mac pairing recovery review

The hotfix starts at released 1.3.6 source commit `73e7e5cfab0e8daa9d78a8ed3bc325164d2593c7`. It does not incorporate the later one-phone binding feature.

## Independent regression evidence

`companion/mac/Tests/PairingRecoveryHost.swift` executes the shipped `PhoneLink`, `Secure`, and `Saved` implementations. Only the relay transport is replaced with an in-memory implementation. It makes no Keychain requests and opens no sockets.

It checks both QR pairing directions, authentication of the existing Mac identity, rejection of a wrong QR secret and wrong phone identity, malformed handshakes, retry after network loss, callbacks from a retired relay in the same pairing room, cancellation of a displayed code, identity and phone persistence through Codable, encrypted records after restoring the saved pairing, trusted automatic reconnect, a relay factory that cannot open the endpoint, and malformed or unsupported relay URLs including embedded credentials and fragments.

The test was compiled against the released `PhoneLink.swift` and failed with “A retired relay completed a new pairing attempt.” It passed with the generation guard and invitation cleanup. This confirms a repaired transport bug. It does not establish that this bug caused the remote tester's failure.

The restored identity test checks serialized application data. Signed Keychain upgrades and camera use require separate evidence. The relay is simulated, so this test does not prove connectivity to the public relay or interoperability with a physical handset.

## Findings addressed during review

- Retired relay callbacks could complete a later attempt because `PhoneLink` retained invitation state and accepted callbacks after `stop()`. Invalidate generations before stopping the old relay and clear invitation state.
- A failed persistence operation must prevent attaching the newly paired phone or announcing local success. Retain the previous saved state and offer retry.
- Legacy Keychain authorization for reading and modifying can differ. User pairing completion must be allowed to request native authorization for the save. Background emulator work must remain quiet.
- Temporary process-wide Keychain interaction policy must share a lock with other Keychain clients, including Shield signing-key setup.
- A second process saving the same identity can change phone pairings or preferences. Reject stale records before saving. The separate-process read/write interval still requires an advisory lock or another atomic strategy for a complete guarantee.
- Encoding the same object twice must not establish an inconsistent byte baseline for stale-record detection. Reuse persisted bytes or compare a canonical representation.

## Pending one-phone binding integration

Commit `7ffa72a7ea569aa94f1315fbde985bd1de799e98` adds `Saved.inactivePhysicalPhones`, `PairedPhone.isEmulator`, physical binding migration and explicit replacement authorization. Preserve these fields and methods when integrating the new persistence engine. Call `migratePhysicalPhoneBinding()` from the shared decode/migration path, retaining its results in memory until a successful save. Remove the released-base guard that refuses records containing `inactivePhysicalPhones` once that field is understood by the integrated `Saved` type. The private hotfix refuses these newer records to prevent dropping archived profiles.

The pairing completion handler must use `acceptPairing(incoming, replacing: replacement)` from that commit, retain its save-before-state-change behavior, and call `reconcilePhysicalBinding()` only after persistence succeeds. Preserve replacement authorization across a retry, then clear it on cancellation or successful completion. The `canPairPhysicalPhone` guards still apply after reloading keys.

`PairSheet` conflicts because both changes replace its original QR-only contents with `PairingGuide`. Preserve the pending saved-phone selection guard, its replacement cancellation, and the hotfix's scanner and Keychain recovery states. Retain `cancelPhysicalPhoneReplacement()` while ensuring it also terminates the current pairing attempt. The hotfix `showCode(allowInteraction:)` signature must be used at user-action entry points.

Run the pending branch's `MultiPhoneStoreHost`, `DeviceCoexistenceHost`, and `PhoneTwinSyncHost` tests after integration, as well as the recovery tests. The private released-base build preserves the 1.3.6 behavior for existing multiple phone records.

The independent reviewer also recompiled and passed the existing `MultiPhoneRoutingHost` and `MultiPhoneStoreHost` tests and the new `PairingStoreRecoveryHost` against the final sources. A scratch integration of the pending `Saved` structs and hotfix persistence engine passed the pending commit’s `MultiPhoneStoreHost`; this checks model compatibility, while the HostModel and SwiftUI merge still requires the integration steps above.
