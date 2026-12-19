#!/usr/bin/env python3
"""Rebuild a blank B slot on an existing Violet from the same phone's own A slot.

For populated phones first set up for one slot. A may hold the pinned factory
release or a reviewed June 2025 or February 2026 build. Others need a reviewed reader.
Three separate steps, each with a fresh full audit: plan, write, activate. The
approved Violet image goes into B first, because Motorola marks B bootable
again after any write to it. A, storage, radio state and GPT are never written.
"""
import argparse
import hashlib
import importlib
import json
import os
from pathlib import Path
import struct
import shutil
import sys
import tempfile
import types

import fogona_repair as repair
import fogona_slots as slots
from fogona_repair import EXTRAS, RepairError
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
    'modem': 46080, 'fsg': 16384, 'dsp': 16384, 'bluetooth': 256, 'logo': 4096,
    'cmnlib': 128, 'cmnlib64': 128,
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


def save(path, value):
    tmp = path.with_suffix('.tmp')
    with tmp.open('w') as stream:
        json.dump(value, stream, indent=2)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    tmp.replace(path)


# AOSP platform/external/avb avbtool.py, tag android-15.0.0_r1
AVBTOOL_SHA256 = '78a50c8620985709f2e131cf948dcd66ecc43f09ed735e09d75751a7e21e4eb8'
ALL = NAMES + tuple(f'{part}_{slot}' for slot in 'ab' for part in EXTRAS)
# Violet's update check and Motorola's switch both refuse a B without abl, so abl goes last.
COPIED = EXTRAS + tuple(part for part in FIRMWARE if part != 'abl') + ('abl',)
# boot_b flags. An unused stock B has 0x00, and writes leave it there until set_active.
# A B marked unbootable has 0x80, and any accepted B write turns that into 0x3b.
NEVER, CLOSED, OPEN = 0x00, 0x80, 0x3b
# Unbootable with retry bits retained. Only inspect() may authorize this starting state.
CLOSED_RETRIES = 0xb8
# Full padded images in BOOTLOADERS order, including unsigned Motorola trailers.
FEB_BOOTLOADERS = '33d59bc90020bd1729b04771e664c0ed087f0cfee326668234091475af252cea'


def trim(data):
    """Drop the blank tail. The flashed tail must already be blank on B."""
    return data[:(len(data.rstrip(b'\0')) + 4095) // 4096 * 4096]


def condition(data, wanted):
    if data == wanted:
        return 'match'
    if not any(data):
        return 'blank'
    blank = bytes(4096)
    for i in range(0, len(data), 4096):
        block = data[i:i + 4096]
        if block != blank and block != wanted[i:i + 4096]:
            return 'unknown'
    return 'torn'


def check_peer_state(report, *, legacy=False):
    """A must be the proven fallback. Returns boot_b's flag."""
    repair.check_slot_state(report)
    state = report['fastboot']
    attr = {p['name']: p['attr'] for p in report['parts']}
    if (state['current-slot'] != 'a' or state['slot-successful:a'] != 'yes' or state['slot-unbootable:a'] != 'no'
            or report['boot_lun'] != 1):
        raise RepairError('Requires a successful, bootable, selected A.')
    if state['slot-successful:b'] != 'no':
        raise RepairError('B has booted successfully before. Use diagnosis, not a rebuild.')
    if legacy and attr['boot_b'] == CLOSED_RETRIES:
        return CLOSED_RETRIES
    if attr['boot_b'] not in (NEVER, CLOSED, OPEN):
        raise RepairError('Unexpected boot_b flags. Stop for recovery review.')
    return attr['boot_b']


def signatures(directory, report, firmware, avbtool, stock=False):
    """Authenticate every A source image against Motorola and Qualcomm keys.

    stock also requires Android's own signed boot image on A."""
    reference = repair.factory_images(firmware)
    entries = {p['name']: p for p in report['parts']}
    if all(verified_backup(directory, report, entries[part + '_a']) == image.ljust(BLOCKS[part] * 4096, b'\0')
           for part, image in reference.items()):
        return {'pinned_release': repair.FACTORY_SHA256}
    if avbtool is None:
        raise RepairError('A differs from the pinned release. Supply the pinned --avbtool to authenticate it.')
    source = Path(avbtool).read_bytes()
    if sha(source) != AVBTOOL_SHA256:
        raise RepairError('Unexpected avbtool.py. Use the pinned AOSP revision.')
    found = {}
    try:
        # Run the bytes just checked, never another avbtool.py beside them.
        module = sys.modules['avbtool'] = types.ModuleType('avbtool')
        exec(compile(source, 'avbtool.py', 'exec'), module.__dict__)
        mbn = importlib.import_module('fogona_mbn_evidence')
        avb = importlib.reload(importlib.import_module('fogona_avb_evidence'))
        result = avb.analyze(directory, report['serial'], firmware, stock)
        feb = result['build'] == repair.FEB_BUILD
        cohort = hashlib.sha256()
        with tempfile.TemporaryDirectory() as tmp:
            for part in repair.BOOTLOADERS:
                data = verified_backup(directory, report, entries[part + '_a'])
                cohort.update(data)
                if not feb and data == reference[part].ljust(len(data), b'\0'):
                    found[part] = ['pinned release']
                    continue
                proof = mbn.verify(data, reference[part], Path(tmp), result['build'])
                found[part] = proof['verified_signatures']
                if feb:
                    found.setdefault('historical_chains', {})[part] = proof['historical_chain']
        if feb and (stock or cohort.hexdigest() != FEB_BOOTLOADERS):
            raise RepairError('Unexpected February bootloader set or stock setup.')
    except Exception as exc:  # damaged input fails deep inside avbtool in many ways
        raise RepairError(f'A firmware could not be authenticated. {exc}') from exc
    found['avb_rollback_indices'] = result['slot_a']['rollback_indices']
    found['avb_payloads'] = sorted(result['slot_a']['payloads'])
    found['build'] = result['build']
    return found


def require_june(evidence):
    if evidence.get('build') != repair.JUNE_BUILD or ['pinned release'] in evidence.values():
        raise RepairError(f'A is not entirely {repair.JUNE_BUILD}. Use --avbtool only for that release.')


def inspect(directory, report, serial, boot_image, authenticate, stock=False):
    """Returns the plan and, separately, the image to write per B partition.

    stock is the first look at an unused phone with Android on A and nothing on B."""
    if stock:
        import fogona_factory  # it imports this module
        fogona_factory.require_unused_storage(report)
    if report['serial'] != serial or not stock and (
            report['storage'] != 'dedicated' or report.get('ownership') != 'violet'):
        raise RepairError('Requires the identified dedicated phone with Violet storage.')
    flag = check_peer_state(report, legacy=not stock)
    entries = {p['name']: p for p in report['parts'] + report['extras']}
    missing = sorted(set(ALL) - set(entries))
    if missing:
        raise RepairError('Missing slot partitions: ' + ', '.join(missing))
    data = {}
    for name in ALL:
        data[name] = verified_backup(directory, report, entries[name])
    issues = slots.swap_issues(report['slot_map'])
    for part in COPIED:
        for slot, attr in (('a', 0x44), ('b', 0)):
            if part in FIRMWARE and entries[f'{part}_{slot}']['attr'] != attr:
                issues.append(f'{part}_{slot} has unexpected attributes')
    if stock:
        issues += [f'{name} is not blank' for name in ALL if name.endswith('_b') and data[name].strip(b'\0')]
        if flag == OPEN:
            issues.append('B was written before')
    elif not violet_boot(data['boot_a']):
        issues.append('boot_a lacks an intact Violet image')
    evidence = authenticate(directory, report)
    if stock:
        require_june(evidence)
    images, conditions, absent = {}, {}, []
    wanted = boot_image.ljust(len(data['boot_b']), b'\0')
    feb = evidence.get('build') == repair.FEB_BUILD
    if feb and not data['boot_a'].startswith(boot_image):
        issues.append('February recovery requires the same approved Violet image as A')
    if flag == CLOSED_RETRIES:
        if not feb or not violet_boot(data['boot_b']) or any(any(data[p + '_b']) for p in FIRMWARE):
            issues.append('Unexpected 0xb8 state: need February A, intact Violet B and blank B firmware')
    # With 0x00 no flag shows our writes. The approved image, always complete first, does.
    ours = flag == OPEN or data['boot_b'] == wanted
    opened = ours and flag not in (CLOSED, CLOSED_RETRIES)
    if not stock and flag == NEVER and not ours and (
            condition(data['boot_b'], wanted) == 'unknown' or any(data[f'{part}_b'].strip(b'\0') for part in COPIED)):
        issues.append('B holds data without the approved image')
    if data['boot_b'] != wanted:
        conditions['boot_b'] = 'replace'
        images['boot_b'] = wanted
    for part in COPIED:
        source, target = data[part + '_a'], data[part + '_b']
        if not any(source):
            if part in FIRMWARE:
                issues.append(f'{part}_a is blank')
            elif any(target):
                issues.append(f'{part}_b is populated while {part}_a is blank')
            absent.append(part)
            continue
        found = condition(target, source)
        if found == 'match':
            continue
        if found == 'unknown' or found == 'torn' and not ours:
            issues.append(f'{part}_b has unknown nonblank contents')
            continue
        conditions[part + '_b'] = found
        images[part + '_b'] = trim(source)
    if ours and not opened:
        # A restart can mark an unused B unbootable. Writing boot_b again opens it.
        conditions['boot_b'] = 'reopen'
        images = dict(boot_b=wanted, **images)
    plan = dict(serial=serial, source='this phone, slot A', fastboot=report['fastboot'], opened=opened,
                attributes={n: entries[n]['attr'] for n in ALL}, slot_map=report['slot_map'],
                backup_sha256={n: report['backups'][n]['sha256'] for n in ALL},
                boot_image_sha256=sha(boot_image), signatures=evidence, blank_on_both=absent,
                writes=[] if issues else [dict(partition=n, found=conditions[n], bytes=len(images[n]),
                                               sha256=sha(images[n])) for n in images],
                blockers=issues)
    return plan, images


class Phone:
    def __init__(self, serial, out, firmware, avbtool, boot_image, stock=False):
        self.api, self.serial, self.out = repair.installer(), serial, Path(out)
        self.boot_image, self.stock = boot_image, stock
        self.authenticate = lambda directory, report: signatures(directory, report, firmware, avbtool, stock)

    def audit(self, label):
        directory = self.out / label
        report = repair.probe(self.api, self.serial, directory, backup_names=ALL, slot_map=True)
        return inspect(directory, report, self.serial, self.boot_image, self.authenticate, self.stock)

    def flash(self, name, image, journal):
        path = self.out / (name + '.img')
        with path.open('xb') as stream:
            stream.write(image)
        before = repair.snapshot(self.api, self.serial)
        if repair.digest_file(path) != sha(image) or before != journal['state']:
            raise RepairError(f'Image or phone changed before {name}. Keep A active.')
        journal['in_progress'] = name
        save(self.out / 'writes.json', journal)
        self.api.fastboot('-s', self.serial, 'flash', name, str(path), timeout=300)
        after = repair.snapshot(self.api, self.serial)
        if repair.post_flash_state(before, after, 'b')['slot-unbootable:b'] != 'no':
            raise RepairError(f'B was not reopened after {name}. Keep A active and stop.')
        journal.update(in_progress=None, state=after)
        journal['completed'].append(name)
        save(self.out / 'writes.json', journal)


def require_space(out, writing=False):
    audit = sum(BLOCKS[name[:-2]] for name in ALL) * 4096
    needed = (audit * 3 if writing else audit) + (64 << 20)
    if shutil.disk_usage(out).free < needed:
        raise RepairError(f'Needs {needed / 2**30:.1f} GiB free for private backups. Nothing was written.')


def start(args, boot_image):
    args.out.mkdir(parents=True, exist_ok=False, mode=0o700)
    require_space(args.out, args.step == 'write')
    return Phone(args.serial, args.out, args.firmware, args.avbtool, boot_image,
                 getattr(args, 'stock', False))


def plan(args, boot_image):
    """setup adds args.stock for an unused phone that still runs Android."""
    with repair.device_lock(args.serial):
        # Even a RAM boot is unsafe while a switch may be half done.
        repair.require_unattempted(args.serial)
        result, _ = start(args, boot_image).audit('before')
        save(args.out / 'plan.json', result)
        return result


def write(args, boot_image):
    reviewed = json.loads(args.reviewed.read_text())
    with repair.device_lock(args.serial):
        repair.require_unattempted(args.serial)
        phone = start(args, boot_image)
        current, images = phone.audit('before')
        save(args.out / 'plan.json', current)
        # The reviewed file went through JSON, so compare in that form.
        if json.loads(json.dumps(current)) != reviewed:
            raise RepairError('Fresh audit differs from the reviewed plan. Review a new plan.')
        if current['blockers']:
            raise RepairError('No writes permitted. ' + ', '.join(current['blockers']))
        journal = dict(completed=[], in_progress=None, state=current['fastboot'], readback_verified=False)
        if 'boot_b' in images:
            phone.flash('boot_b', images['boot_b'], journal)
            # Prove the old image is gone from the media before B gains firmware.
            seen = repair.probe(phone.api, args.serial, args.out / 'boot-check', ranges={'boot_b': images['boot_b']})
            if seen['verified_ranges'] != ['boot_b'] or seen['fastboot'] != journal['state']:
                raise RepairError('The new B image was not verified. Keep A active.')
            flag = check_peer_state(seen)
            if flag != OPEN and (flag, current['attributes']['boot_b']) != (NEVER, NEVER):
                raise RepairError('Motorola did not open B after its first write. Keep A active and stop.')
        for name, image in images.items():
            if name != 'boot_b':
                phone.flash(name, image, journal)
        after, left = phone.audit('after')
        save(args.out / 'unverified-after.json', after)
        before_a = {n: v for n, v in current['backup_sha256'].items() if n.endswith('_a')}
        if (after['blockers'] or left or after['fastboot'] != journal['state']
                or any(after['backup_sha256'][n] != v for n, v in before_a.items())
                or {n: v for n, v in after['attributes'].items() if n != 'boot_b'}
                != {n: v for n, v in current['attributes'].items() if n != 'boot_b'}):
            raise RepairError('Post-write verification failed. Keep A active and review both audits.')
        (args.out / 'unverified-after.json').replace(args.out / 'after.json')
        journal.update(readback_verified=True, after_sha256=repair.digest_file(args.out / 'after.json'))
        save(args.out / 'writes.json', journal)
        return journal


def activate(args, boot_image):
    """Select B once. A lost reply must never become Motorola's forced retry."""
    if not args.accept_first_boot_risk:
        raise RepairError('A failure before B reaches its own bootloader has no known automatic way back. '
                          'Obtain the owner\'s decision, then pass --accept-first-boot-risk.')
    journal = args.reviewed.parent / 'writes.json'
    journal = json.loads(journal.read_text()) if journal.exists() else {}
    if (not journal.get('readback_verified') or journal.get('in_progress')
            or journal.get('after_sha256') != repair.digest_file(args.reviewed)):
        raise RepairError('Use the after.json of a completed, verified write, in its own directory.')
    reviewed = json.loads(args.reviewed.read_text())
    if reviewed['blockers'] or reviewed['writes'] or not reviewed['opened']:
        raise RepairError('The verified write left B incomplete.')
    with repair.device_lock(args.serial):
        repair.require_unattempted(args.serial)
        phone = start(args, boot_image)
        current, _ = phone.audit('before')
        save(args.out / 'plan.json', current)
        if json.loads(json.dumps(current)) != reviewed:
            raise RepairError('The phone changed since the verified write. Stop for recovery review.')
        if repair.snapshot(phone.api, args.serial) != current['fastboot']:
            raise RepairError('Phone changed before activation.')

        mark = getattr(args, 'mark', lambda: None)  # setup's own checkpoint
        phone.api.activate_slot_b(args.serial, lambda: repair.record_activation(args.serial, args.out, mark))
        state = prove_switch(phone.api, args.serial, args.out / 'switched', current['slot_map'])
        save(args.out / 'activated.json', state)
        return state


def verify(args, boot_image):
    """Repeat only the read-only proof when activation reached B's Fastboot but its audit failed."""
    reviewed = json.loads(args.reviewed.read_text())
    with repair.device_lock(args.serial):
        phone = start(args, boot_image)
        if (reviewed['serial'] != args.serial or not repair.activation_record(args.serial).exists()
                or phone.api.running_slot(args.serial) != ('_b/_b', '2')):
            raise RepairError("Requires a recorded activation with B's own bootloader running.")
        state = prove_switch(phone.api, args.serial, args.out / 'switched', reviewed['slot_map'])
        save(args.out / 'activated.json', state)
        return state


def prove_switch(api, serial, directory, before):
    """B's bootloader is running. Start only the RAM reader on it and read the tables."""
    report = repair.probe(api, serial, directory, slot_map=True)
    problems = slots.switch_problems(before, report['slot_map'])
    state = report['fastboot']
    if state != {'current-slot': 'b', 'slot-successful:a': 'yes', 'slot-successful:b': 'no',
                 'slot-unbootable:a': 'no', 'slot-unbootable:b': 'no'}:
        problems.append('Unexpected slot state')
    if problems or repair.snapshot(api, serial) != state or api.running_slot(serial) != ('_b/_b', '2'):
        raise RepairError('The switch to B is not verified. Keep the phone in Fastboot. ' + ', '.join(problems))
    return state


def approved_image(args):
    import fogona_factory
    import ota_bundle
    if args.release_bundle:
        image, _ = fogona_factory.release_image(args.release_bundle)
    else:
        image = args.image.read_bytes()
        if not args.sha256 or sha(image) != args.sha256:
            raise RepairError('A prebuilt image needs its reviewed --sha256.')
    if (len(image) % 4096 or len(image) > BLOCKS['boot'] * 4096 or not violet_boot(image)
            or ota_bundle.image_version(image) < args.minimum_version):
        raise RepairError('Expected an intact Violet image without a ramdisk at or above --minimum-version.')
    return image


def arguments(parser):
    parser.add_argument('--serial', required=True, help='exact bootloader serial')
    parser.add_argument('--firmware', required=True, type=Path, help='pinned RETUS ZIP, used only as the signing reference')
    parser.add_argument('--avbtool', type=Path, help='pinned AOSP avbtool.py, needed when A is an older release')
    parser.add_argument('--out', required=True, type=Path, help='new private evidence directory')
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--release-bundle', type=Path, help='official signed Fogona .vota for B')
    source.add_argument('--image', type=Path, help='reviewed prebuilt Violet image for B')
    parser.add_argument('--sha256', help='digest of --image')
    parser.add_argument('--minimum-version', type=int, required=True, help='refuse an older Violet in B')
    parser.add_argument('--step', choices=('plan', 'write', 'activate', 'verify'), default='plan')
    parser.add_argument('--reviewed', type=Path, help='plan.json for write, after.json for activate and verify')
    parser.add_argument('--accept-first-boot-risk', action='store_true')


def run(args):
    if (args.step == 'plan') != (args.reviewed is None):
        raise RepairError('write needs a reviewed plan.json, activate and verify need a verified after.json, plan needs neither.')
    result = globals()[args.step](args, approved_image(args))
    print(json.dumps({k: v for k, v in result.items() if k not in ('slot_map', 'attributes')}, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    arguments(parser)
    args = parser.parse_args()
    try:
        run(args)
    except Exception as exc:
        parser.exit(1, f'{exc}\nStop. Keep A active and inspect {args.out}.\n')


if __name__ == '__main__':
    main()
