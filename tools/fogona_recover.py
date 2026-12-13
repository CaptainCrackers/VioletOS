#!/usr/bin/env python3
"""Recover empty B firmware on a dedicated Violet with two stored Violet images.

Dry-run first. Applying a reviewed plan repeats every read. Never selects a slot.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct

import fogona_repair as repair
from fogona_repair import RepairError
from phone_image import v4_payload_length

FIRMWARE = repair.BOOTLOADERS + repair.AUXILIARY
NAMES = tuple(f'{part}_{slot}' for slot in 'ab' for part in (*FIRMWARE, 'boot'))
# 4096-byte UFS blocks on the supported RETUS model, including image padding.
BLOCKS = {
    'xbl': 1280, 'xbl_config': 64, 'tz': 1024, 'rpm': 128, 'hyp': 128,
    'keymaster': 128, 'prov': 64, 'abl': 256, 'uefisecapp': 512,
    'devcfg': 32, 'qupfw': 20, 'storsec': 32, 'dtbo': 6144,
    'vendor_boot': 24576, 'vbmeta': 16, 'vbmeta_system': 16,
    'recovery': 25600, 'init_boot': 2048, 'boot': 24576,
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def violet_boot(data):
    try:
        v4_payload_length(data)
    except ValueError:
        return False
    size, ramdisk = struct.unpack_from('<II', data, 8)
    kernel = data[4096:4096 + size]
    # A stock init_boot must never shadow a Violet ramdisk.
    return (not ramdisk and kernel[56:60] == b'ARM\x64' and kernel[64:72] == b'FGIMAGE1'
            and hashlib.sha256(kernel[:72] + bytes(32) + kernel[104:]).digest() == kernel[72:104])


def verified_backup(directory, report, entry):
    name = entry['name']
    path = directory / (name + '.before.bin')
    info = report['backups'][name]
    size = BLOCKS[name[:-2]] * 4096
    if (entry['blocks'] != BLOCKS[name[:-2]] or info['bytes'] != size
            or path.is_symlink() or str(path.resolve()) != info['path'] or path.stat().st_size != size):
        raise RepairError(f'Unexpected geometry or backup file for {name}.')
    data = path.read_bytes()
    if (len(data) != size or sha(data) != info['sha256'] or data[:4096].hex() != entry['head']
            or name.startswith('boot_') and data[4096:8192].hex() != entry['image_head']):
        raise RepairError(f'Backup failed verification for {name}.')
    return data


def inspect(directory, report, serial, images):
    entries = {p['name']: p for p in report['parts']}
    if (report['serial'] != serial or report['storage'] != 'dedicated' or report['boot_lun'] != 1
            or len(report['parts']) != len(NAMES) or set(entries) != set(NAMES)
            or set(report['backups']) != set(NAMES) or set(images) != set(FIRMWARE)):
        raise RepairError('Need the identified dedicated phone, boot LUN 1 and all 38 backups.')
    repair.check_slot_state(report)
    state = report['fastboot']
    if (state['current-slot'] != 'a' or state['slot-successful:a'] != 'yes'
            or state['slot-unbootable:a'] != 'no' or state['slot-successful:b'] != 'no'
            or state['slot-unbootable:b'] != 'yes'):
        raise RepairError('Requires a successful active A and an unsuccessful, unbootable B.')
    issues = []
    if report.get('ownership') != 'violet':
        issues.append('Missing or inconclusive Violet userdata ownership')
    pending = []
    hashes = {}
    for name in NAMES:
        part, slot = name.rsplit('_', 1)
        entry = entries[name]
        data = verified_backup(directory, report, entry)
        hashes[name] = report['backups'][name]['sha256']
        if part == 'boot':
            if slot == 'b' and entry['attr'] != 0x80:
                issues.append('Unexpected unbootable B flags')
            if not violet_boot(data):
                issues.append(f'{name} lacks an intact, embedded Violet image')
            continue
        if entry['attr'] != (0x44 if slot == 'a' else 0):
            issues.append(f'{name} unexpected slot attributes')
        image = images[part]
        if not image or len(image) > len(data):
            issues.append(f'{name} unsupported firmware size')
        elif slot == 'a':
            if not data.startswith(image):
                issues.append(f'{name} differs from pinned firmware')
        elif data == bytes(len(data)):
            pending.append(name)
        elif data != image.ljust(len(data), b'\0'):
            issues.append(f'{name} has unknown nonblank contents')
    return dict(serial=serial, fastboot=state, boot_lun=1, storage='dedicated',
                ownership=report.get('ownership'), attributes={name: entries[name]['attr'] for name in NAMES},
                factory_zip_sha256=repair.FACTORY_SHA256, backup_sha256=hashes,
                entirely_zero=pending, partitions=[] if issues else pending, blockers=issues)


def save(path, value):
    tmp = path.with_suffix('.tmp')
    with tmp.open('w') as stream:
        json.dump(value, stream, indent=2)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    tmp.replace(path)


def recover(serial, out, firmware, apply=None):
    reviewed = json.loads(Path(apply).read_text()) if apply is not None else None
    images = repair.factory_images(firmware)
    api = repair.installer()
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    with repair.device_lock(serial):
        def audit(directory):
            report = repair.probe(api, serial, directory, images, backup_names=NAMES)
            return inspect(directory, report, serial, images)

        plan = audit(out / 'before')
        save(out / 'plan.json', plan)
        if plan['blockers']:
            raise RepairError('No writes permitted. ' + ', '.join(plan['blockers']))
        if apply is None:
            return plan
        if reviewed != plan:
            raise RepairError('Fresh audit differs from the reviewed dry run. Review a new plan.')
        if not plan['partitions']:
            return plan
        progress = dict(completed=[], in_progress=None, readback_verified=False)
        journal = out / 'writes.json'
        for name in plan['partitions']:
            image = images[name[:-2]]
            path = out / (name + '.img')
            with path.open('xb') as stream:
                stream.write(image)
            if repair.digest_file(path) != sha(image) or repair.snapshot(api, serial) != plan['fastboot']:
                raise RepairError(f'Image or phone changed before {name}. Keep A active.')
            progress['in_progress'] = name
            save(journal, progress)
            api.fastboot('-s', serial, 'flash', name, str(path), timeout=180)
            progress['completed'].append(name)
            progress['in_progress'] = None
            save(journal, progress)
        if repair.snapshot(api, serial) != plan['fastboot']:
            raise RepairError('Phone changed after flash. Keep A active.')
        after = audit(out / 'after')
        expected = dict(plan, partitions=[], entirely_zero=[], backup_sha256=dict(plan['backup_sha256']))
        for name in plan['partitions']:
            part = name[:-2]
            expected['backup_sha256'][name] = sha(images[part].ljust(BLOCKS[part] * 4096, b'\0'))
        if after != expected:
            raise RepairError('Post-write verification failed. Keep A active and review both reports.')
        progress['readback_verified'] = True
        save(journal, progress)
        return progress


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--serial', required=True)
    parser.add_argument('--firmware', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True, help='new private evidence directory')
    parser.add_argument('--apply', type=Path, metavar='REVIEWED_PLAN')
    args = parser.parse_args()
    try:
        result = recover(args.serial, args.out, args.firmware, args.apply)
        print(json.dumps(result, indent=2))
    except Exception as exc:
        parser.exit(1, f'{exc}\nStop. Keep A active and inspect {args.out}.\n')


if __name__ == '__main__':
    main()
