# Fogona hardware-root security roadmap

## Stage 1 — device-specific software sealing

Storage owns the current software device root and derives a Sentinel-only master using HMAC-SHA-256. A private Storage-to-Sentinel frame delivers it after authenticated volume unlock. The existing QEMU derivation stays compatible. Handset envelopes made with the former shared build secret must be rejected, followed by ordinary consent and authenticated installation to recreate state. See [Sentinel](../system/sentinel/README.md).

A copied handset disk containing the software root can reproduce this key. Full-device rollback is still possible, and the unlocked bootloader can run altered software. The code change must undergo a temporary boot trial and storage-preserving upgrade on both supported handset boards before physical deployment.

### Emulator acceptance, 2026-12-22

The signed AArch64 developer image (SHA-256 `cc2bf2860d8589e1199ca52d5edfb6a32b0b566f438c2d01f76b0b03fe65249d`) passed an upgrade and another authenticated Communications update. The previous network approval and microphone denial remained effective. The installed malicious-app probe could neither alter protected consent and update-source files nor bypass its denied and undeclared capabilities.

A PIN-protected fixture rejected an incorrect PIN and resumed with the correct one. A separate clone containing the encrypted disk from one emulator and the independent root of another remained locked with a storage error. A SHA-256 comparison showed the entire cloned disk remained byte-for-byte unchanged.

The pinned Rust 1.91.1 host test run passed 259 test groups with zero failures (four environment-dependent groups skipped). Each of the 4 KiB and 64 KiB integration configurations passed 699 tests, with two intentional skips per configuration. The capability verifier passed 23 tests, including mutations granting access to the derived key page. The Moto AArch64 component type-check also passed. Physical boot, key migration and power-cut acceptance remain required on the real handset.

## Hardware identity and preflight

Confirm the actual model, board, region, firmware build, bootloader, current slot and unlock state. Keep the matching factory package and recovery artifacts verified by digest. On the expected XT2413-2 RETUS (fogona), compare the bootloader and its AVB descriptors with [the existing investigation](fogona-bootloader-lock.md). The presence of owner-key-related strings in ABL is evidence of code, not evidence that owner-key enrollment and recovery work.

Use read-only Fastboot variables and existing VioletOS diagnostics for the initial inventory. No bootloader locking, OEM commands that change settings, RPMB key provisioning, eFuse writes, or arbitrary secure monitor calls are part of this inventory.

## Stage 2 — hardware-bound key service

The Storage root provider is the boundary for the future hardware service. `Root::provided` now explicitly accepts a platform-issued key or closes the volume without searching or creating a software root. Host tests exercise the shipped mount and encryption code against a synthetic secure-world model: missing, all-zero, foreign, unlocked, unverified, unauthorized-owner and downgraded keys fail without rewriting existing storage; an authorized newer boot reopens the same volume and retains Sentinel's master. The model does not implement the vendor's authenticated key service.  Investigate the shipped Qualcomm secure-world services, their supported protocol and the authorization conditions for key derivation. The existing fingerprint service's narrow SMC and RPMB capabilities are an example of isolation, not general access to a key service.

The required key service must authenticate the boot chain and owner-key identity in the secure world. It must create or unwrap a stable device-specific secret only under that identity and authorized boot state, across signed upgrades. A different device, an unverified boot, a different owner key or downgraded trusted software must be rejected. Use a documented or otherwise independently validated secure-world protocol, an isolated component and a narrow SMC allowlist. Keep key derivation and PIN attempts inside the trusted environment where possible.

Acceptance includes a key persistence test across signed upgrades; rejection of modified and unsigned boot images; rejection of foreign wrapped keys; and verification that copied flash is insufficient to recover protected data. Test synthetic failure and interrupted migration before designing any hardware-backed migration. Do not overwrite or silently replace an existing root on an unavailable key service.

See Android's [KeyMint root-of-trust requirements](https://source.android.com/docs/security/features/keystore/features), [version binding](https://source.android.com/docs/security/features/keystore/version-binding) and [attestation](https://source.android.com/docs/security/features/keystore/attestation) for reference properties. Vendor support and access from VioletOS remain unverified.

## Stage 3 — rollback protection

Fogona's UFS RPMB courier is currently restricted to Fingerprint. Its key-program operation is blocked. Investigate secure-world support for a separate authenticated application namespace, without changing the existing authentication key or fingerprint records.

Define a durable transaction protocol for consent revocations, Shield settings, permission source bindings, volume integrity and failed PIN attempts. Bind the authenticated generation to a trusted monotonic counter or secure record. Design crash recovery so power loss at each persistence boundary leaves a recoverable committed state or a closed volume, never resurrecting revoked permission. Test restored snapshots, counter advancement and exhaustion, replay, interrupted commits and malformed responses in a host model first. Hardware acceptance requires genuine secure-world-enforced freshness under whole-disk restoration.

### Host-tested transaction boundary

The experimental [rollback transaction](../services/storage/rollback.rs) specifies a two-slot record protocol. The secure service represents each volume namespace by a stable authenticated scope, generation and complete canonical record digest. Only the exact head may be loaded from disk.

Storage serializes the updates, writes and flushes the candidate into the inactive slot, reads it back, and invokes the secure service's atomically checked advance. Power interruption before that advance selects the previous committed record. After the advance, even if the reply is lost, recovery must find the exact new record or refuse the volume. A counter value alone cannot authenticate a replacement at the same generation.

Host tests inject faults before, during and after the disk write, corrupted readback, secure-service loss and an uncertainty after secure commit. They simulate whole-disk rollback, same-generation substitution, foreign scopes, repeated commits, counter exhaustion, and loss of the committed record. This module is compiled by the Storage host tests only. Fogona's secure provider and integration with the actual metadata journal, key block and Sentinel envelopes still require hardware validation and protocol design.

## Stage 4 — owner-approved verified boot

The bootloader lock, secure-world boot identity and rollback protection must work together. Implement and test complete per-slot AVB metadata, covering the real boot and init_boot images and all required chained descriptors. Preserve the manufacturer rollback floors and build a signed A/B update protocol that writes, flushes and verifies the inactive slot before making it bootable.

### Offline per-slot metadata preparation

`tools/fogona_slot_vbmeta.py` accepts an A or B directory of exact authenticated payload prefixes named `boot_a.img`, `init_boot_a.img`, `vendor_boot_a.img`, `dtbo_a.img`, `recovery_a.img` and `vbmeta_system_a.img` (or the corresponding B files). It requires an existing owner RSA signing key, independently pinned AVB owner and system public keys, and explicit top and system rollback floors. It emits a new signed top-level metadata file and JSON evidence, with no device access. The child metadata signature and chain location are checked; its actual hashtree-covered partition contents must also be checked before physical deployment. The tool does not generate keys for enrollment, determine unknown hardware rollback floors, or modify the OTA format.

Example using hypothetical offline artifact paths and the observed stock reference floors, which must be confirmed against the actual device:

```sh
python tools/fogona_slot_vbmeta.py --slot a --inputs slot-inputs \
  --owner-key owner.pem --owner-public-key owner.avbpubkey \
  --system-public-key system.avbpubkey --rollback-index 16 \
  --rollback-floor 16 --system-floor 13 --output vbmeta_a.img
```

The generator's multi-partition and chain output is independently checked using the repository-pinned AOSP Android 15 AVB reference tool when `VIOLET_AVBTOOL` points to it. Incomplete or changed payloads, foreign signers, insufficient rollback floors, unexpected chain locations/keys, disabled verification flags and malformed signed descriptors are refused.

A sacrificial handset must pass owner-key enrollment, boot of both signed slots, rejection of altered and foreign-signed images, interrupted updates, signed recovery and successful return to a recoverable state. Verify the trusted boot identity against the secure-world service, including locked/unlocked transitions. The signed OS and its update authority must be recoverable after loss of a developer workstation. Only after these acceptance cases and the existing [Fogona lock plan](fogona-bootloader-lock.md) pass should enrollment or locking be offered to an owner.

Reference [AOSP device states](https://source.android.com/docs/security/features/verifiedboot/device-state) and [boot flow](https://source.android.com/docs/security/features/verifiedboot/boot-flow). Fogona-specific owner-key support is still an experimental question.

## Preparation acceptance, 2026-12-22

The signed AArch64 image (SHA-256 `d913956d506cba814b704c05b7b8d76dad4670bac6256175c8a7c213ff7dfea0`) refused a missing platform root on a blank 1 GiB emulator disk. The entire disk hash was unchanged. Supplying the valid root subsequently initialized the disk, and a further reboot reached Home. A separate fixture upgraded from Stage 1, installed another authenticated Communications update, retained network approval and microphone denial, and successfully reached the synthetic messaging service.

The clean pinned host run passed 259 test groups, zero failures (four environment-dependent groups skipped). Storage passed 122 tests, including the missing-key and secure-head fault models. Each integration configuration passed 699 tests with two intentional skips. The independent AVB suite ran 19 tests with 17 passes and two factory-image skips. It verified both generated root and child metadata with AOSP avbtool at the pinned Android 15 source digest. QEMU and Moto AArch64 component compilation passed.

Hardware root derivation, genuine secure-head persistence in RPMB, the full child hashtree payloads, owner-key enrollment and locked A/B OTA and recovery all remain physical acceptance work. No experiment enables these features in a release handset build.
