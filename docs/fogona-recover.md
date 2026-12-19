# Rebuild a blank B on an existing dedicated Violet

Use this only on an unlocked XT2413-2 RETUS that runs Violet from a **successful,
selected A** and has a B that never booted. It suits phones that were first set up
for one slot. For stock Android use [new-unit setup](fogona-factory-and-repair.md#new-dedicated-units),
which runs these same steps itself on the June 2025 build.
For two proven slots with a damaged `init_boot`, `recovery` or `vbmeta_system`, use the
[three-part repair](fogona-factory-and-repair.md#existing-phones). These procedures
do not substitute for each other.

## Why the source is the phone's own A

Every B firmware image is a copy of the same phone's A, so B starts on firmware this
hardware already runs. The tool authenticates A first. It accepts an exact match with
the pinned factory ZIP, or verifies each older image against the Motorola and Qualcomm
keys in that ZIP. It never writes a different release beside A. An older A is therefore
rebuilt at its own release. The reader recognizes the pinned release, June 2025 `U1TF34.100-35-14`
and February 2026 `U1TFS34.100-35-14-1-14`. Other builds stop for review.

For the February build, use the same approved Violet release as the one running on A.
Recovery verifies all eleven signed build fingerprints and the signed auxiliary payloads.
It verifies the twelve bootloader images against the factory trust anchors and checks
a digest of their full padded contents in `BOOTLOADERS` order. Review `historical_chains`
in the plan. The observed Qualcomm `qupfw` certificate was expired at the build date.
The verifier requires an exact pinned certificate chain for that exception and still
checks the image signature.

An older single-slot Violet can have `boot_b` marked unbootable with retries left
(`0xb8`) and an old Violet image. Recovery accepts that starting state only for
February firmware with an intact Violet B image and all 18 B bootloader and
auxiliary partitions entirely blank. After writing the approved image, recovery
requires the usual open flag (`0x3b`) before copying firmware. If Motorola leaves
a different flag, keep A selected and review the new report. This route does not
enable stock setup or certify a phone for handoff.

Do not flash the factory ZIP's full recipe to fill B. It rewrites the GPT and `super`,
which holds `violetdata`, erases radio state and user data, and writes only the active
slot. Never relock the bootloader. While it is unlocked, rollback indexes are not stored.

Modem, `fsg`, DSP, Bluetooth, logo and `cmnlib` are slotted too. Nothing signs those
copies here. They are compared byte for byte with the running A. A partition that is
blank on both slots stays blank.

## Risks to accept first

- Any accepted write to a B partition makes Motorola clear B's unbootable mark and give
  it new tries. The tool therefore writes the approved Violet image to `boot_b` first
  and verifies it before B gains any firmware. An old image can never start from B.
  An unused B has flag `0x00`, and a real phone kept it at `0x00` through that write. There
  the complete approved image in `boot_b`, not the flag, shows that later copies are ours.
  Any other data in an unused B is refused.
- The first boot of B is the only real test of its firmware. If B fails before its own
  bootloader runs, no automatic return to A is known and the phone may need a factory
  service tool. Get the owner's decision before `activate`.
- If B's bootloader runs but Violet does not, Motorola returns to A after B's tries run
  out. Once B is marked successful, that automatic return ends.

## Plan

Save the user's files and record pairing, the saved network and one item to check later.
Keep the phone charged, reserve it and disconnect other Fastboot phones. A temporary
RAM boot is lost on restart. Keep 8 GiB free on a private disk. Set `serial` from the
bootloader screen and `factory_zip` as in the
[board guide](../targets/moto-g-play-2024/README.md#factory-zip-and-extracted-firmware).
Set `bundle` to the approved release-key-signed Fogona `.vota` for B. Set `avbtool` to AOSP
`avbtool.py` from tag android-15.0.0_r1, whose digest is checked. Omit `--avbtool` only
when A is exactly the pinned release.

```sh
umask 077
rebuild() {
  ./violet-moto recover --serial "$serial" --firmware "$factory_zip" \
    --avbtool "$avbtool" --release-bundle "$bundle" --minimum-version 19 "$@"
}
rebuild --out build/recover-plan
```

A session-specific RAM reader copies all 52 slotted partitions to this computer, reads
both copies of four partition tables and the UFS boot units, then returns to Fastboot.
Nothing is written. `plan.json` lists each B write in order with its digest. Any blocker
empties that list. B's Violet image goes first and `abl` last, so neither Motorola nor a
Violet update can select an unfinished B. Do not install an update on A meanwhile. It stops on

- another serial, SKU or carrier, legacy storage or missing Violet ownership
- an A that is not selected, successful and bootable, or a B that has booted before
- a B partition with contents that are neither blank nor A's
- partition tables where Motorola's slot switch would skip a pair

Have someone else review the plan and the backups before writing.

## Write

```sh
rebuild --out build/recover-write --step write --reviewed build/recover-plan/plan.json
```

A fresh audit must reproduce the reviewed plan exactly. After the last write, another
full audit compares all 52 partitions and confirms that A did not change. Require
`readback_verified: true` in `writes.json`. B is not selected.

**If it stops or the cable comes out,** leave A selected. `writes.json` names the write in
progress. Make a new plan in a new directory. Finished copies are skipped. A partition that
was cut short is accepted only if each block is blank or already equals A's. Do not edit a plan.

## Activate once

With the owner's decision, and with nothing else changed on the phone, run the line below.
The attempt is recorded once per phone for this clone, whatever directory is used.

```sh
rebuild --out build/recover-activate --step activate \
  --reviewed build/recover-write/after.json --accept-first-boot-risk
```

This repeats the full audit and selects B a single time. It then restarts the phone into
**B's own Fastboot**, which starts no operating system and uses none of B's tries. There it
checks that B's XBL and bootloader are the ones running, starts only the RAM reader on B's
firmware and confirms that every partition pair was switched. Keep Power and Volume Down
within reach in case the phone does not return to Fastboot.

Only after `activated.json` exists, reboot normally and complete the
[acceptance procedure](fogona-factory-and-repair.md#update-and-boot-acceptance) with both
success marks, real touch, retained data, Wi-Fi, LTE and signed Settings updates in both
directions. A stays untouched until B has passed.

## If activation stops

Motorola replies OKAY even if part of the switch failed. Until the state is known, do not
send `reboot`, `continue` or `boot` and do not repeat `set_active b`. Each of those starts B
from storage, hides the fault or forces the switch. Keep the cable and charge in place. Read only

```sh
fastboot -s "$serial" getvar current-slot
fastboot -s "$serial" getvar slot-retry-count:b
fastboot -s "$serial" getvar running-bl-slot
fastboot -s "$serial" getvar running-boot-lun
```

`_b/_b` with `2` means B's bootloader is running and only the last check is missing. Repeat that
read-only check with `--step verify --reviewed build/recover-write/after.json` and a new `--out`.
It never selects a slot. `plan`, `write` and `activate` refuse the phone once an attempt is
recorded, before any RAM boot. In setup, repeat the `install-b` step for the same effect.
If setup without flags already names `restart-b` while these replies are `_b/_b` and `2` and
`slot-successful:b` is `no`, the switch was proven and only the last restart was lost. On the June
route repeat `install-b`. On the standard route send one `fastboot -s "$serial" reboot`.
If the tool said that nothing was sent, fix the cable and run `activate` again. `_a/_a`, `_a/_b` with `1`, or `_b/_a` with
`2` after the restart means a partial switch. With `current-slot: b`, a recovery reviewer can
return to A with one `set_active a`, then `reboot-bootloader`, and expect `_a/_a` with `1`.
That clears A's success mark, so A must boot and pass again. If `current-slot` is still `b`
afterwards, or was `a` before it, the partition types may be half written. Keep the phone powered
in Fastboot and stop, because no restart is safe. If any reply warns that bootloader
images are not valid, stop. If the phone shows nothing at all, B's firmware failed before its
bootloader and it needs a factory service tool. The failure cases were read from the
bootloader's code and have not been seen on a phone. The normal path has: on December 13, 2026
one XT2413-2 with `U1TF34.100-35-14` firmware and an entirely blank B was filled from its own A,
entered B's Fastboot with `_b/_b`, `2` and 7 tries left, booted B from storage, and then took
signed Settings updates from B to A and back with both success marks.

## Reading an older release offline

These readers explain an authentication failure. They use saved backups and never open USB.

```sh
audit=build/recover-plan/before
# For February add --build U1TFS34.100-35-14-1-14 to the MBN command.
python3 tools/fogona_mbn_evidence.py --audit "$audit" --firmware "$factory_zip"
# Put the same avbtool.py on PYTHONPATH.
python3 tools/fogona_avb_evidence.py --audit "$audit" --serial "$serial" --firmware "$factory_zip"
```

Signatures show who built an image. They do not prove that B can boot.
