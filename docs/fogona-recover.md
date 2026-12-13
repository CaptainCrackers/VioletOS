# Recover missing B firmware on an existing dedicated Violet

Use this only on an unlocked XT2413-2 RETUS with a **known working, successful
Violet A**, an unbootable B and two stored Violet kernels. For stock Android,
healthy devices, legacy storage or the three-part auxiliary repair, use the
[factory and repair guide](fogona-factory-and-repair.md). These procedures
do not substitute for each other.

Before rebooting, save the user's files and record pairing, saved network and
a retained item you can check later. Confirm the stored A build works after
a normal boot. A temporary RAM boot cannot establish this and will be lost
on restart. Record the serial from the bootloader, Fastboot slot state,
`version-bootloader` and `ro.build.fingerprint` including continuation lines.
Keep the phone charged, reserve it exclusively and disconnect all other
Fastboot phones. Use a private disk with at least 3 GiB free.

Set `serial` to that Fastboot serial and `factory_zip` as in the
[board guide](../targets/moto-g-play-2024/README.md#factory-zip-and-extracted-firmware).
The only approved archive here is U1TFS34.100-35-14-1-21. If the phone runs
another firmware build, use the dry run for diagnosis only. A different
release, including U1TF34.100-35-14/98d43, needs its own independently
verified archive and compatibility review. Do not mix firmware or bypass
the digest check.

## Read and review

From bootloader Fastboot, run from the checkout root with a new directory.

```sh
umask 077
python3 tools/fogona_recover.py --serial "$serial" --firmware "$factory_zip" \
  --out build/recover-plan
```

The session-specific RAM reader backs up all 38 boot-chain partitions and
returns to Fastboot. Keep `before/report.json`, the full binary backups and
`plan.json` private. These files exclude user files and radio calibration.
The tool rereads each backup, verifies size and SHA-256, checks the stored
Violet kernel stamps, checks the dedicated layout and ownership, and compares
all 18 A firmware payloads to the pinned ZIP. A kernel stamp checks integrity
only. It does not establish release signing or a successful boot.

Each B firmware partition must be entirely zero or exactly the factory
image with zero padding through the end of the partition. Only entirely
zero partitions can appear in the write list. A blocker invalidates the
entire plan. An empty write list does not prove a healthy B.

## Apply an independently reviewed dry run

Only proceed for an authorized unit after reviewing the complete list,
metadata, backups, recovery path and compatible firmware. Use a new directory.

```sh
python3 tools/fogona_recover.py --serial "$serial" --firmware "$factory_zip" \
  --out build/recover-write --apply build/recover-plan/plan.json
```

A new live read must reproduce the reviewed plan, including every backup
digest. The tool flashes only named B firmware partitions and rechecks
identity and slot state before each write. Neither boot image, A firmware,
GPT, user storage, modem state nor calibration is a flash target. A fresh
RAM read must match the expected bytes of all 38 partitions. Require
`writes.json` to show `readback_verified: true` for a nonempty repair.
This completes only the firmware repair. It never selects B.

On interruption or failure, keep A active. Inspect the last `in_progress`
entry and completed writes, retain all evidence and start a new dry run.
A fully written match will be skipped. A partial nonblank write requires
separate recovery review. Never retry a rejected activation or force it.
Return to the known working A through normal boot if its identity and
state remain intact. If A changed, stop for recovery review.

For stored boots, both successful marks, real touch, retained data and private
signed Settings updates in both directions, complete the
[acceptance procedure](fogona-factory-and-repair.md#update-and-boot-acceptance)
before considering the phone ready.

## Investigating an older release offline

If a populated unit differs from the pinned ZIP, preserve the failed plan.
For engineering review of the observed June 2025 RETUS build only, use the
following readers with its private backup directory. They do not open USB,
generate flash images, change the approved ZIP or authorize a repair.

```sh
audit=build/recover-plan/before
python3 tools/fogona_mbn_evidence.py --audit "$audit" --firmware "$factory_zip"
# Put AOSP avbtool.py on PYTHONPATH using the revision and hash in the script.
python3 tools/fogona_avb_evidence.py --audit "$audit" --serial "$serial" --firmware "$factory_zip"
```

The MBN reader checks ELF segment digests and signatures against certificates
from the reference firmware. It reports historical certificate failures even
when a signature verifies with the exact pinned leaf. The reference date is
taken from a build label and does not prove when the firmware was signed.
The AVB reader compares public keys, chain and payload descriptors. Review
boot differences, unchecked logical partition trees and rollback indices.
Neither check proves the release recipe, hardware rollback state, absence of
unit-specific dependencies or the ability of B to boot. Keep the phone on
its known working slot pending a compatible release and recovery review.
