# Moto G Play 2024 factory acceptance and USB recovery

Applies only to unlocked XT2413-2, fogona, RETUS. Use the exact
[Android 14 U1TFS34.100-35-14-1-21 archive and build prerequisites](../targets/moto-g-play-2024/README.md#factory-zip-and-extracted-firmware).
Run from the repository root with Python 3.11+, Rust with aarch64-unknown-none,
the Android NDK, Platform-Tools, OpenSSL, libusb and pkg-config. Keep the full ZIP
and the signed Violet bundles. A loose collection of extracted images cannot establish provenance.

**Hold the next broad update for unverified units.** The running OS decides whether it is safe
to install its successor. Public 18 lacks the expanded checks. Sending it a newer bundle
cannot make the earlier installer perform them. Identify units by factory evidence, not
OS version or purchase date. Audit uncertain phones by USB before offering them the update.
Where rollout cannot distinguish them, hold the general feed. Record both directions
on the candidate before promotion. Do not publish test feeds or developer keys.

## What failed

On one OS 15 phone, missing `violetdata` blocked persistence and the successful boot mark.
After storage was restored, Settings staged signed 18 from A to B. The bootloader rejected
B even when the same image was flashed directly. A booted it. The RAM audit found zero
first blocks for `init_boot_b`, `recovery_b` and `vbmeta_system_b`. Restoring the three
together let B boot twice. This does not identify a single causal partition or prove a
post-repair OTA. [Earlier bring-up](../targets/moto-g-play-2024/README.md#boot-slots-and-handset-acceptance)
also found phones with all twelve B bootloader payloads blank. The old A-only fallback
procedure could leave an apparently working phone with an unusable update target.
A previous B to A success cannot validate A to B.

A second dedicated handset had both successful marks, a normal B boot, working Wi-Fi
and a matching `vbmeta_system_b` prefix despite a completely blank 8 MiB `init_boot_b`
and 100 MiB `recovery_b`. Both sets of twelve bootloader ranges matched the pinned ZIP.
Its A recovery and init_boot ramdisk sizes differed from the pinned release. Preserve
those nonblank images. This narrows the first incident without proving which file
caused the rejection. The completeness check deliberately flags the second phone too.

## Existing phones

1. Reserve one handset. Save the user's files, recovery image and current slot details.
   Verify the serial on the device's Fastboot screen and with `fastboot devices`.
   A USB port and the generic VioletOS serial do not identify a phone.
   Keep the phone charged and use a reliable cable. Close other tools operating on it.
   Start in bootloader Fastboot, with only that phone in Fastboot. Choose a **new** private
   evidence directory per run. Use the factory_zip variable from the board guide.
2. Run the read-only audit. It temporarily boots a session-specific reader and returns
   to Fastboot. It does not format, change slots or write to the phone's storage.
   The report contains boot metadata. Protect it and backup images as private records.

```sh
umask 077
fastboot -s "$serial" getvar current-slot
python3 tools/fogona_repair.py --serial "$serial" --out build/audit-01 diagnose
```

3. Check `report.json` for storage, boot LUN, both sets of slot attributes and 38 named
   partitions. An audit can save a report and still exit with a failure. Without a ZIP,
   valid headers alone cannot detect truncated firmware. Repeat with
   `--firmware "$factory_zip"` before `diagnose` for full comparison of the twelve
   bootloader image ranges on each side. A prefix match only covers the first 4 KiB.
   Require a successful, bootable active Violet slot and consistent Fastboot, UFS and GPT
   evidence before any repair. On ambiguous identity, read failure, partial metadata,
   mismatched firmware or a failed return to Fastboot, stop. Do not activate the suspect slot.
4. Treat storage separately. A dedicated phone needs v2 plus userdata. Legacy includes v1
   and the smaller dual-boot layout. On error, `storage_detail` distinguishes a missing logical entry
   (`missing-logical`), an invalid layout (`invalid-map`) and an I/O failure (`read-failed`).
   A missing entry does not prove that old data is gone. Preserve both volumes. Review the live partition maps and the
   [storage guide](../targets/moto-g-play-2024/README.md#storage).
   Only confirmed absence, adequate space, no snapshot merge, a known recovery path
   and authorization to allocate permit creating a missing logical volume in fastbootd.
   If a previous allocation or encrypted data may exist, stop for recovery review before
   creating anything. Never use reset, erase userdata or replace a claim marker as a diagnostic.
   The [legacy backup](../targets/moto-g-play-2024/storage-migration.md) covers only 500 MiB.
5. For a proven A fallback and the three incident failures on B, preview the exact repair.
   Select only affected parts. Swap the target only if B is the proven fallback.
   The tool backs up selected inactive partitions and accepts only entirely zero destinations
   or already matching bytes. It skips matches and refuses unknown nonblank contents,
   including an intentional empty-ramdisk init_boot stub that differs from stock.
   Restoring stock init_boot is blocked when boot carries a separate ramdisk.

```sh
python3 tools/fogona_repair.py --serial "$serial" --firmware "$factory_zip" \
  --out build/repair-plan-01 repair --target b \
  --part init_boot --part recovery --part vbmeta_system
```

Review the plan and private backups. For an authorized repair, repeat the command with a
new output directory and append `--apply`. The tool rechecks the live phone and compares the
written image ranges from a fresh RAM boot. No slot activation or boot image flash is included.
Motorola can clear the inactive slot's successful mark on an auxiliary write.
Only that transition is accepted after a successful write. A normal boot must earn it again.
The plan lists completed Fastboot writes separately from fresh readback verification.
If interrupted, keep the original slot active. Retain backups and inspect a fresh report.
Never blindly replay a partial write or force a rejected activation. If the phone is stuck
at a red warning, return to Fastboot with Power and Volume Down. Verify identity, current
slot and prior good image evidence before selecting only the known working slot. A rejected
Motorola activation can be forced by a second attempt within 30 seconds. Stop on rejection.
Run a fresh audit and complete the real boot and update checks below before clearing a unit.

## New dedicated units

Only use this path on new stock authorized for conversion. Keep Android A working while
checking firmware and creating the logical volume. The factory commands require full
firmware provenance. A normal developer flash, a Chariot key, or a working Home screen
cannot certify a shipment. The A-only developer tools `tools/moto.py` and
`tools/violet_dev.py handset` do not provision the other slot.

1. With a proven Android A and unused blank boot B, preview the B firmware plan before
   changing storage. Existing exact firmware is kept. The full blank checks include
   boot B. Unexpected data requires a reviewed plan. On an already populated handset
   use the audit route instead.

```sh
./violet-moto factory-populate --serial "$serial" --firmware "$factory_zip" --out build/new-plan
```

2. Review the plan. Repeat with `--out build/new-write --apply` only for approved
   blanks. Require complete readback, A still selected and unchanged, and both bootloader
   sets verified. This command leaves both OS boot partitions and storage alone.
3. Follow the [dedicated storage instructions](../targets/moto-g-play-2024/README.md#violetos-only-first-install-on-a-64-gb-g-play)
   to allocate 500 MiB and initialize the v2 layout. **The new-phone userdata claim destroys
   Android user data.** After the claim, keep the phone in Fastboot or VioletOS.
   Run the RAM trial with the approved release. Check Home, touch and storage.

```sh
./violet-moto trial --serial "$serial" --release-bundle "$bundle_a"
```

4. Return to bootloader Fastboot between steps. Confirm serial, active slot and healthy
   boot each time. Use the same approved bundle for both slots unless testing a release pair.
   The installer verifies the release signature and extracts the boot image before flashing.

```sh
./violet-moto flash --factory-initialize --serial "$serial" --firmware "$factory_zip" \
  --slot a --release-bundle "$bundle_a" --skip-provision --apply
```

After A boots normally, verify its mark and restart it once. Only then install B.

```sh
./violet-moto flash --serial "$serial" --firmware "$factory_zip" \
  --slot b --release-bundle "$bundle_b" --skip-provision --apply
```

5. After B boots normally, verify it again after a restart. Confirm both successful marks,
   the expected signed release images and the dedicated storage layout before handoff.

```sh
./violet-moto factory-check --serial "$serial" --firmware "$factory_zip" \
  --bundle-a "$bundle_a" --bundle-b "$bundle_b" --out build/acceptance
```

Use the actual installed signed bundles for each slot, including when they differ.
Keep the report with the unit and record the checks below. Provision customer credentials
only through the separately authorized station workflow.

None of these steps needs **Settings › USB access**: they use Fastboot or an image of their
own in RAM. The station's key needs it neither, on a phone nobody has set up (no passcode, no
paired Mac, no key yet), so provision before the first setup. On any other phone
`./violet-moto provision` says what to turn on, and the same goes for `fogona-host log`,
screenshots and touches during the checks below. Turn USB access off again, or erase the
phone, before handoff: it stays on after a restart. See [USB access](../targets/moto-g-play-2024/README.md#usb-access).

## Update and boot acceptance

For software qualification, use a reserved dedicated spare with recovery copies for both
boot images. Use a private HTTPS feed and three increasing versions built with one isolated
signing key and the same test CA. See [local OTA setup](developing-on-your-violet.md#ab-slots-rollback-protection-and-testing-your-own-otas)
and [feed tools](../tools/ota_feed.py). Verify each bundle against the starting image's pinned
keys and board before offering it. A developer-signed round trip qualifies the test path only.
Use production-signed images for factory acceptance. Never install a test CA or a development
build on a customer device.

- Record serial, starting version, active slot and both successful marks. Save a recognizable
  non-sensitive item, confirm saved Wi-Fi and record a working cellular data baseline with a SIM.
- In **Settings → Updates**, install the next signed version and tap Restart. Confirm version,
  expected opposite slot, saved item, Wi-Fi reconnect and a real network request. Test LTE
  with Wi-Fi off, then restore Wi-Fi. Check hardware touch before injecting any USB input.
  Have a person swipe Home, open Settings and type. Confirm press and release and zero errors.
- Enter bootloader Fastboot. Check the selected slot independently and inspect both marks.
  Reboot normally and repeat the checks. Run the second update in the reverse direction,
  recording the same evidence. Keep the original working fallback if any check fails.

```sh
fastboot -s "$serial" getvar current-slot
fastboot -s "$serial" getvar slot-successful:a
fastboot -s "$serial" getvar slot-successful:b
fastboot -s "$serial" getvar slot-unbootable:a
fastboot -s "$serial" getvar slot-unbootable:b
```

A RAM boot, a stored success bit, simulated failure or injected tap cannot establish a
fresh physical boot and touchscreen pass. Quarantine incomplete units and keep the feed
on hold for affected phones pending review. Record the final installed versions and
restore the agreed release channel after lab testing.
