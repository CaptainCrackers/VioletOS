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

For a populated Violet whose B firmware is blank, follow
[populated-phone recovery](fogona-recover.md). Do not use new-stock setup or reset.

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
Motorola clears the inactive slot's successful and unbootable marks on any accepted write.
Only those transitions are accepted. A normal boot must earn the success mark again.
The plan lists completed Fastboot writes separately from fresh readback verification.
If interrupted, keep the original slot active. Retain backups and inspect a fresh report.
Never blindly replay a partial write or force a rejected activation. If the phone is stuck
at a red warning, return to Fastboot with Power and Volume Down. Verify identity, current
slot and prior good image evidence before selecting only the known working slot. A rejected
Motorola activation can be forced by a second attempt within 30 seconds. Stop on rejection.
Run a fresh audit and complete the real boot and update checks below before clearing a unit.

## New dedicated units

Use **`./violet-moto setup`** for a newly unlocked, unused 64 GB XT2413-2 RETUS.
The earlier manual route could stop after a single A flash. The old
`flash --factory-initialize` command now stops and directs the operator here.
`tools/moto.py`, `tools/violet_dev.py handset`, a development flash, Mac Preview
reset and Chariot key provisioning cannot complete factory setup.

1. Confirm stock Android A starts normally. Save anything wanted, check the SKU and
   serial on the phone and disconnect other phones. Keep the phone charged. Start
   in **bootloader Fastboot**, with A successful and bootable. Use the pinned ZIP
   from the board guide and one approved release-key-signed Fogona bundle. Keep
   the original ZIP and bundle for recovery. Run from the repository root.
   Replace the example serial and bundle path. Use a new private directory per phone.

```sh
umask 077
fastboot devices
serial=SERIAL
bundle=/absolute/path/to/approved.vota
station="build/setup-$serial"
violet_stock_setup() {
  ./violet-moto setup --serial "$serial" --firmware "$factory_zip" \
    --release-bundle "$bundle" --out "$station" "$@"
}
violet_stock_setup
```

   **Older stock.** The steps below need the pinned release on A with a B that has never
   started. For A on exactly `U1TF34.100-35-14` (June 2025), follow
   [Unused stock on the June 2025 build](#unused-stock-on-the-june-2025-build) instead.
   Hold a unit on any other release. Do not take
   Android updates to reach the pinned build. They install to B and start it, which
   setup refuses. Do not flash a newer ZIP over older stock or return to an older release.

2. The first call is a read-only plan. It checks the device, A against pinned
   stock boot, auxiliary images and firmware, and both boot capacities. It requires
   no logical Violet volume, no detected Violet ownership marker, completely
   blank boot B and only blank or exact B firmware with zero padding. It also copies
   the modem, DSP and other slotted partitions from A for B, and checks that the
   partition tables allow a complete slot switch. These checks
   cannot establish ownership or prove the absence of old files. Stop for any
   uncertain history. Review the printed `factory-plan.json`. For approved
   blank B firmware only, run `violet_stock_setup --step populate --apply`.
   It rechecks the plan, writes only missing firmware and reads it back.
   A remains Android. The OS boot partitions and storage are still untouched.

3. Return to Android A and follow [logical allocation](../targets/moto-g-play-2024/README.md#storage)
   only. Review both `lpdump` layouts, free space and absence of any previous
   allocation. Verify the same serial, unlocked fastbootd and no active snapshot.
   Use `./violet-moto storage --serial "$serial"` and, when approved, repeat
   with `--apply`. Verify both layouts and the new 524288000-byte allocation
   in Android. Return to bootloader Fastboot and run
   `violet_stock_setup --step check-volume`. Stop if it cannot prove the new
   volume, unclaimed userdata and unchanged stock boot and firmware.

4. **Stop for separate owner authorization to destroy Android user data.**
   Setup never writes the ownership marker. Only on this confirmed new phone,
   enter userspace Fastboot (`fastboot -s "$serial" reboot fastboot`).
   Recheck `fastboot devices`, product, serial, unlocked state, current A,
   `is-userspace: yes`, `snapshot-update-status: none`, logical violetdata
   size 524288000 bytes and userdata size at least 50000004096 bytes.
   If any check fails, stop. Follow the
   [v2 marker instructions](../targets/moto-g-play-2024/README.md#violetos-only-first-install-on-a-64-gb-g-play)
   through **reboot bootloader** only. Do not return to Android, repeat a claim,
   use reset or boot a development image. Verify the same serial again.
   Run `violet_stock_setup --step trial`. It checks dedicated v2 storage
   before booting the approved release from RAM.

5. **Run one line at a time.** Before **each** command, personally check Home,
   touch on the glass, saved data and Wi-Fi on the preceding boot. For a stored
   boot, wait for a healthy mark. Record the result and return the same handset
   to bootloader Fastboot. `--boot-passed` records your observation. A successful
   diagnostic or injected touch cannot substitute for it. Only the first command
   below replaces Android A. B stays blank until A has run twice from storage.

```sh
violet_stock_setup --step install-a --apply --boot-passed
# Verify the first stored A boot, then return to Fastboot.
violet_stock_setup --step restart-a --boot-passed
# Verify the second stored A boot, then return to Fastboot.
violet_stock_setup --step install-b --apply --boot-passed
# Verify the first stored B boot, then return to Fastboot.
violet_stock_setup --step restart-b --boot-passed
# Verify the second stored B boot, then return to Fastboot.
violet_stock_setup --step check --boot-passed
```

6. The last call performs factory-check and also requires B still active.
   Keep its printed baseline directory. **Hold the unit** until
   [acceptance](fogona-acceptance.md) verifies both real signed Settings update
   directions and operator observations. Provision any customer credentials
   separately through the authorized station workflow.

**Interruption.** Keep the private directory. Recreate the shell function with
the same inputs and run `violet_stock_setup` without flags to see the next
checkpoint. Each step rechecks live state. A partially completed firmware batch
can resume after review with the same populate step. It skips exact matches,
refuses new destinations and stops on unknown data. A cut `install-a` or `install-b`
resumes with the same step and flags. If a volume, claim, flash
outcome is uncertain, keep the phone in Fastboot. Preserve the
reports and run the [existing-phone audit](#existing-phones) before deciding
how to recover. Do not start a new setup to clear an error. Never repeat a
rejected or ambiguous activation. A second request can force the switch. After an
uncertain activation do not audit or boot anything. Follow
[If activation stops](fogona-recover.md#if-activation-stops).

None of these steps needs **Settings › USB access**: they use Fastboot or an image of their
own in RAM. The station's key needs it neither, on a phone nobody has set up (no passcode, no
paired Mac, no key yet), so provision before the first setup. On any other phone
`./violet-moto provision` says what to turn on, and the same goes for `fogona-host log`,
screenshots and touches during the checks below. Turn USB access off again, or erase the
phone, before handoff: it stays on after a restart. See [USB access](../targets/moto-g-play-2024/README.md#usb-access).

## Unused stock on the June 2025 build

For an unlocked, unused XT2413-2 RETUS with Android `U1TF34.100-35-14` on A and an entirely
blank B. There is no factory ZIP for this build, so setup authenticates the phone's own A
against the keys in the pinned ZIP and the build names Motorola signed, Android's boot
image included. All 25 firmware partitions must also equal the reviewed June copy. B stays blank until Violet has started twice from A. Then B is
filled from that A with the tool in [Rebuild a blank B](fogona-recover.md).

On December 13, 2026 one unused phone went from stock Android through `check` with release 19.
It started from A and B twice each, both slots were marked successful, and the last read
matched. Those starts were checked over USB with injected taps. On that phone, a person's touch,
joining Wi-Fi, mobile data and signed Settings updates are still to be tested, so it is at
`acceptance` and is not released. The fill stopped once, after `boot_b`, because the tool then
expected flag `0x3b`. With that corrected, it continued without starting again.

The same rules apply as for [new dedicated units](#new-dedicated-units), including the
claim and the checks before each `--boot-passed`. Read its **Interruption** paragraph too,
but run the existing-phone audit it names **without `--firmware`**. These phones never match
the pinned ZIP, so that comparison fails on a healthy one.
Keep the phone offline without a SIM and turn off automatic system updates in Android's
developer options, because an update would install to B. Set `avbtool` as in
[Plan](fogona-recover.md#plan) and keep 12 GiB free on a private disk.

**Two owner decisions are needed before Android is erased.** The claim destroys Android user
data. Later, the first start of B is the only real test of its firmware. If B fails before
its own bootloader runs, no automatic way back is known and the phone may need a factory
service tool. An owner who declines the second one should keep Android, because a phone
with one working slot cannot be released.

```sh
umask 077
june_setup() {
  ./violet-moto setup --serial "$serial" --firmware "$factory_zip" \
    --avbtool "$avbtool" --release-bundle "$bundle" --out "$station" "$@"
}
june_setup
```

This first call writes nothing. It saves all 52 slotted partitions, then authenticates A and
requires a blank B that was never opened, no Violet volume or claim and partition tables that allow a
complete switch. Review `plan.json` in the printed directory. Its `writes` list shows what
B will receive much later. B's `boot_b` flag is `0x00` on a new phone and may become `0x80`
after A changes. Setup accepts both while B is blank.

If anything is refused, hold the unit. Do not loosen a check.

Modem, `fsg`, DSP, Bluetooth, logo and `cmnlib` are unsigned here. Only the reviewed copy,
which was identical on two phones, vouches for them. The large `super` partition is not checked.

Next allocate the logical volume as in step 3 of the standard route, return to bootloader
Fastboot and run the first line. Then get both decisions, make the claim as in step 4 and
continue. **Run one line at a time** and stop at any refusal.

```sh
june_setup --step check-volume
# Both owner decisions, then the separate v2 claim and reboot to bootloader Fastboot.
june_setup --step trial
# Verify the RAM trial, then return to Fastboot.
june_setup --step install-a --apply --boot-passed
# Verify the first stored A boot, then return to Fastboot.
june_setup --step restart-a --boot-passed
# Verify the second stored A boot, then return to Fastboot.
june_setup --step plan-b --boot-passed
# Have someone else review plan.json. The phone stays in Fastboot for the next two lines.
june_setup --step fill-b --apply
june_setup --step install-b --apply --accept-first-boot-risk
# Verify the first stored B boot, then return to Fastboot.
june_setup --step restart-b --boot-passed
# Verify the second stored B boot, then return to Fastboot.
june_setup --step check --boot-passed
```

Keep the printed baseline and complete [acceptance](fogona-acceptance.md), adding
`--avbtool "$avbtool"` to each `factory-check`. Keep the whole setup directory too. Its plan
is the record of what was on the phone.

- **If `fill-b` stops,** A is still selected. Run `plan-b`, review it and run `fill-b` again.
  Finished copies are kept.
- **If `install-b` stops** before selecting B, repeat it. Once the attempt is recorded, only
  `install-b` is accepted and it never selects B again. It repeats the read-only proof
  when B's own bootloader is running. Otherwise follow
  [If activation stops](fogona-recover.md#if-activation-stops).
- **If setup names `restart-b` but the phone never left Fastboot,** the switch was proven and only
  the last reboot was lost. Repeat `install-b`. It repeats the proof and sends that reboot.
- **If Violet never marks A successful,** the phone ends in A's Fastboot and setup refuses to go
  on. Check the serial and that `current-slot` is `a`. Put Android's own boot image back with
  the lines below, then stop for review. This way back has not been tried on a phone. Once
  userdata is claimed, Android would also need to format it.

```sh
saved=$(python3 - "$station" <<'PY'
import hashlib, json, pathlib, sys
station = pathlib.Path(sys.argv[1])
stock = json.loads((station / 'setup.json').read_text())['stock']
path = station / stock['evidence'] / 'before/boot_a.before.bin'
assert hashlib.sha256(path.read_bytes()).hexdigest() == stock['sha256']['boot_a'], 'Saved image changed'
print(path)
PY
) && fastboot -s "$serial" flash boot_a "$saved"
```

The [three-part repair](#existing-phones) compares with the pinned ZIP, so it refuses these
phones. B's first fill has been proven on one phone with this firmware whose `boot_b` held an
older Violet. This route has been replayed offline on the saved partitions of one real unused
phone. On that phone the first `boot_b` write left the flag at `0x00`.
If `fill-b` says that Motorola did not open B, keep A active and stop for review.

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
