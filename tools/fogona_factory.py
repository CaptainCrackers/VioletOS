#!/usr/bin/env python3
"""Explicit factory provisioning of blank inactive Fogona B firmware.

Boot-chain images come from the pinned factory ZIP. The modem, DSP and other
slotted partitions are copied from the same phone's stock A.

Every byte of each blank destination is checked before the first write. Existing
factory images are verified and retained. Slot A, boot_b and storage stay intact.
"""
import argparse
import hashlib
import struct
import tempfile
import json
from pathlib import Path
import subprocess
import sys

import fogona_recover as recover
import fogona_repair as repair
import fogona_slots as slots

PEERS = tuple(f'{part}_{slot}' for slot in 'ab' for part in repair.EXTRAS)


def plan_factory(report, images, torn=None):
    """torn holds the bytes of B copies that an earlier populate left unfinished."""
    state = report['fastboot']
    if (state.get('current-slot') != 'a' or state.get('slot-successful:a') != 'yes'
            or state.get('slot-unbootable:a') != 'no'):
        raise repair.RepairError('Factory provisioning requires active, successful, bootable slot A.')
    if state.get('slot-successful:b') != 'no':
        raise repair.RepairError('Slot B already has a successful boot. Use targeted diagnosis and repair.')
    if 'a' not in report.get('firmware_verified', []):
        raise repair.RepairError('The entire slot A bootloader cohort must match the pinned factory firmware.')
    if set(images) != set(repair.BOOTLOADERS + repair.AUXILIARY):
        raise repair.RepairError('Incomplete factory firmware source.')
    entries = {p['name']: p for p in report['parts']}
    if len(entries) != len(report['parts']) or set(entries) != repair.REQUIRED:
        raise repair.RepairError('Incomplete or duplicate diagnostic partition entries.')
    if not repair.valid_header('boot_a', bytes.fromhex(entries['boot_a']['head'])):
        raise repair.RepairError('Slot A has no valid fallback boot header.')
    ranges = {}
    pending = []
    total = 0
    # A blank boot_b identifies this as initial factory setup. It is never written here.
    for name in [*(f'{part}_b' for part in images), 'boot_b']:
        entry = entries[name]
        blocks = entry['blocks']
        if type(blocks) is not int or not 0 < blocks <= 65536:
            raise repair.RepairError(f'Unsupported partition bounds for {name}.')
        head = bytes.fromhex(entry['head'])
        if len(head) != 4096:
            raise repair.RepairError(f'Missing complete header for {name}.')
        if name in (torn or {}):
            ranges[name] = torn[name]
            total += len(torn[name])
            pending.append(name)
        elif not any(head):
            # Full-partition zero comparison also catches a zero header over stale payload.
            ranges[name] = bytes(blocks * 4096)
            total += blocks * 4096
            if name != 'boot_b':
                if len(images[name[:-2]]) > blocks * 4096:
                    raise repair.RepairError(f'Factory image exceeds {name}.')
                pending.append(name)
        elif name != 'boot_b' and head == images[name[:-2]][:4096].ljust(4096, b'\0'):
            ranges[name] = images[name[:-2]].ljust(blocks * 4096, b'\0')
            total += len(ranges[name])
        else:
            raise repair.RepairError(f'{name} contains unknown firmware. Quarantine the handset.')
        if total > 768 * 1024 * 1024:
            raise repair.RepairError('Factory verification exceeds supported handset geometry.')
    return pending, ranges


def require_unused_storage(report):
    if (report.get('storage') != 'error' or report.get('storage_detail') != 'missing-logical'
            or report.get('ownership') != 'unclaimed'):
        raise repair.RepairError('Expected new stock with no violetdata or prior Violet claim. '
                                 'Use existing-phone diagnosis and preserve storage.')


def geometry(report, *, reopened=False):
    """Motorola reopens an unbootable boot_b on any B write. Accept only that flag change."""
    found = {p['name']: (p['blocks'], p['attr']) for p in report['parts']}
    if reopened:
        blocks, attr = found['boot_b']
        if attr not in (0, recover.CLOSED, recover.OPEN):
            raise repair.RepairError('Unexpected boot_b flags.')
        found['boot_b'] = blocks
    return found


def torn_copies(directory, report, wanted):
    """Copies of B that hold only blank or intended blocks after a cut. {name: bytes}."""
    entries = {p['name']: p for p in report['parts'] + report['extras']}
    if report_flags(report) not in (recover.NEVER, recover.OPEN):
        return {}
    found = {}
    for name, image in wanted.items():
        data = recover.verified_backup(directory, report, entries[name])
        if recover.condition(data, image.ljust(len(data), b'\0')) == 'torn':
            found[name] = data
    return found


def peer_images(directory, report):
    """Intended B copies of the slotted partitions outside the boot chain."""
    entries = {p['name']: p for p in report['extras']}
    if set(entries) != set(PEERS):
        raise repair.RepairError('Incomplete modem, DSP or auxiliary partition map.')
    found = {}
    for part in repair.EXTRAS:
        source, target = (recover.verified_backup(directory, report, entries[f'{part}_{slot}']) for slot in 'ab')
        state = recover.condition(target, source)
        if state == 'unknown' or state == 'torn' and report_flags(report) not in (recover.NEVER, recover.OPEN):
            raise repair.RepairError(f'{part}_b contains unknown contents. Quarantine the handset.')
        if any(source):
            found[part + '_b'] = source
    return found


def report_flags(report):
    return next(p['attr'] for p in report['parts'] if p['name'] == 'boot_b')


def require_peers(directory, report):
    for name, source in peer_images(directory, report).items():
        if report['backups'][name]['sha256'] != recover.sha(source):
            raise repair.RepairError(f'{name} is missing or incomplete. B is not ready to start.')


def require_switchable(report):
    issues = slots.swap_issues(report['slot_map'])
    if issues:
        raise repair.RepairError('Slot switching would be incomplete. ' + ', '.join(issues))


def check_capacity(api, serial, report, release_size):
    for name in ('boot_a', 'boot_b'):
        extent = next(p['blocks'] for p in report['parts'] if p['name'] == name) * 4096
        if not 0 < release_size <= extent or api.partition_size(serial, name) != extent:
            raise repair.RepairError(f'Insufficient or conflicting Fastboot/GPT capacity for {name}.')


def populate(serial, out, firmware, *, apply=False, approved=None, release_size=None):
    images = repair.factory_images(firmware, include_boot=True).copy()
    stock = {'boot_a': images.pop('boot')}
    stock.update({part + '_a': images[part] for part in repair.AUXILIARY})
    api = repair.installer()
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    with repair.device_lock(serial):
        before = repair.probe(api, serial, out / 'before', images, verify_slots=('active',),
                              backup_names=PEERS + tuple(part + '_b' for part in images), slot_map=True)
        require_unused_storage(before)
        require_switchable(before)
        peers = peer_images(out / 'before', before)
        torn = torn_copies(out / 'before', before, {**peers, **{part + '_b': image for part, image in images.items()}})
        pending, ranges = plan_factory(before, images, torn)
        blank = [name for name in peers if before['backups'][name]['all_zero'] or name in torn]
        ranges.update({name: torn.get(name, bytes(len(data))) if name in blank else data
                       for name, data in peers.items()})
        source = {name: images[name[:-2]] for name in pending}
        source.update({name: recover.trim(peers[name]) for name in blank})
        # A small image first, so an unbootable B is marked open before any long write can be cut.
        # abl goes last. Without it neither Motorola nor Violet can select B.
        pending = sorted(blank + pending, key=lambda name: (name == 'abl_b', len(source[name])))
        if release_size is not None:
            check_capacity(api, serial, before, release_size)
        if approved is not None and not set(pending) <= set(approved):
            raise repair.RepairError('New blank destinations since preview. Review a fresh stock plan.')
        ranges.update(stock)
        state = before['fastboot']
        checked = repair.probe(api, serial, out / 'prewrite', images, ranges=ranges,
                               verify_slots=('active',))
        require_unused_storage(checked)
        if checked['fastboot'] != state or geometry(checked) != geometry(before):
            raise repair.RepairError('Handset state changed during factory preflight.')
        if 'a' not in checked.get('firmware_verified', []) or not set(ranges) <= set(checked.get('verified_ranges', [])):
            raise repair.RepairError('Incomplete factory preflight readback.')
        # A fresh complete comparison precedes all writes, including dry-run plans.
        plan = {'serial': serial, 'active_fallback': 'a', 'target': 'b',
                'factory_zip_sha256': repair.FACTORY_SHA256, 'partitions': pending,
                'applied': False, 'readback_verified': False}
        plan_path = out / 'factory-plan.json'
        plan_path.write_text(json.dumps(plan, indent=2) + '\n')
        if not apply:
            return plan
        for name in pending:
            image = out / (name + '.img')
            image.write_bytes(source[name])
            if repair.digest_file(image) != hashlib.sha256(source[name]).hexdigest():
                raise repair.RepairError(f'Staged factory image changed for {name}.')
            if repair.snapshot(api, serial) != state:
                raise repair.RepairError('Handset state changed before factory write.')
            try:
                api.fastboot('-s', serial, 'flash', name, str(image), timeout=180)
            except Exception as exc:
                raise repair.RepairError(f'Factory setup stopped at {name}. Keep slot A active. '
                                         f'Inspect the evidence and run a new diagnosis before retrying. {exc}') from exc
            state = repair.post_flash_state(state, repair.snapshot(api, serial), 'b')
        expected = dict(ranges)
        for name in pending:
            expected[name] = source[name].ljust(len(ranges[name]), b'\0')
        verified = repair.probe(api, serial, out / 'after', images, ranges=expected,
                                verify_slots=('active',))
        require_unused_storage(verified)
        if (verified['fastboot'] != state
                or geometry(verified, reopened=True) != geometry(before, reopened=True)):
            raise repair.RepairError('Handset state changed after factory write.')
        if (set(verified.get('firmware_verified', [])) != {'a', 'b'}
                or not set(expected) <= set(verified.get('verified_ranges', []))):
            raise repair.RepairError('Incomplete factory firmware readback. Keep slot A active.')
        plan.update(applied=True, readback_verified=True)
        plan_path.write_text(json.dumps(plan, indent=2) + '\n')
        return plan


def release_image(path):
    import ota_bundle
    import phone_image
    from ota_bundle import sign
    path = Path(path)
    if not 512 < path.stat().st_size <= ota_bundle.FOGONA_BOOT_V4_MAX_BYTES + 512:
        raise repair.RepairError("Release bundle has an unsupported size.")
    data = path.read_bytes()
    key, version, target, layout, length, digest = ota_bundle.fields(data[:512])
    if (key != sign.RELEASE_KEY_ID or target != sign.TARGETS["fogona"]
            or layout != ota_bundle.LAYOUT_ANDROID_V4 or not 4096 < length <= ota_bundle.FOGONA_BOOT_V4_MAX_BYTES
            or len(data) != 512 + (length + 511) // 512 * 512):
        raise repair.RepairError("Expected a complete official Fogona release bundle signed by key 1.")
    trusted = {sign.RELEASE_KEY_ID: sign.public_point(repair.ROOT / "image/keys/release-root.pub.pem")}
    ota_bundle.verify(data, trusted, "fogona")
    image = data[512:512 + length]
    if ota_bundle.TEST_MARK in image:
        raise repair.RepairError("This is a test image (VIOLET_TEST_USB_PROMPTS), not a release.")
    if ota_bundle.image_version(image) != version or phone_image.v4_payload_length(image) != len(image):
        raise repair.RepairError("Signed image version or Android v4 size differs from its bundle.")
    with tempfile.TemporaryDirectory(prefix="fogona-release-check-") as directory:
        image_path = Path(directory) / "boot.img"
        image_path.write_bytes(image)
        if ota_bundle.fogona_image(image_path) != image:
            raise repair.RepairError("Release image has an unsupported boot layout.")
    kernel_size = struct.unpack_from("<I", image, 8)[0]
    kernel = image[4096:4096 + kernel_size]
    if hashlib.sha256(kernel[:72] + bytes(32) + kernel[104:]).digest() != kernel[72:104]:
        raise repair.RepairError("Release image's VioletOS build stamp is invalid.")
    return image, {"version": version, "image_sha256": hashlib.sha256(image).hexdigest(),
                   "bundle_sha256": hashlib.sha256(data).hexdigest(), "key_id": key}


def handoff_ranges(report, images, boot_images):
    entries = {p['name']: p for p in report['parts']}
    ranges = {f'boot_{slot}': data for slot, data in boot_images.items()}
    stub = bytearray(4096)
    stub[:8] = b'ANDROID!'
    struct.pack_into('<I', stub, 20, 1584)
    struct.pack_into('<I', stub, 40, 4)
    for slot in 'ab':
        for part in repair.AUXILIARY:
            name = f'{part}_{slot}'
            expected = images[part]
            head = bytes.fromhex(entries[name]['head'])
            if part == 'init_boot' and head == bytes(stub):
                expected = bytes(stub) + expected[4096:]
            elif head != expected[:4096].ljust(4096, b'\0'):
                raise repair.RepairError(f'{name} differs from the factory image or exact known init_boot stub. Quarantine the handset.')
            if len(expected) > entries[name]['blocks'] * 4096:
                raise repair.RepairError(f'Expected image exceeds {name}.')
            ranges[name] = expected
    for name, expected in ranges.items():
        if len(expected) > entries[name]['blocks'] * 4096:
            raise repair.RepairError(f'Expected release exceeds {name}.')
    return ranges


def require_handoff_state(report):
    repair.inspect_report(report, require_dedicated=True)
    if set(report.get('firmware_verified', [])) != {'a', 'b'}:
        raise repair.RepairError('Quarantine handset with unverified bootloader firmware.')
    for slot in 'ab':
        if (report['fastboot'].get(f'slot-successful:{slot}') != 'yes'
                or report['fastboot'].get(f'slot-unbootable:{slot}') != 'no'):
            raise repair.RepairError(f'Slot {slot.upper()} has no successful boot mark.')
        boot = next(p for p in report['parts'] if p['name'] == f'boot_{slot}')
        image = bytes.fromhex(boot.get('image_head', ''))
        if (len(image) != 4096 or image[56:60] != b'ARM\x64'
                or image[64:72] != b'FGIMAGE1' or not any(image[72:104])):
            raise repair.RepairError(f'Slot {slot.upper()} lacks a VioletOS Image build stamp.')


def firmware_digest(backups):
    """One digest for all 25 A firmware partitions. backups is {name: sha256}."""
    return recover.sha(''.join(f'{part}_a {backups[part + "_a"]}\n' for part in recover.COPIED).encode())


def require_june_copies(backups):
    """Signatures prove origin. Only this covers the unsigned modem, DSP and other copies."""
    if firmware_digest(backups) != repair.JUNE_FIRMWARE_SHA256:
        raise repair.RepairError(f'A differs from the reviewed {repair.JUNE_BUILD} firmware. The modem, DSP and '
                                 'other unsigned partitions count too. Hold for recovery review.')


def june_firmware(directory, report, firmware, avbtool):
    """Authenticate the live A, require an identical B and return A's images."""
    recover.require_june(recover.signatures(directory, report, firmware, avbtool))
    digests = {name: report['backups'][name]['sha256'] for name in recover.ALL}
    require_june_copies(digests)
    differ = [part + '_b' for part in recover.COPIED if digests[part + '_b'] != digests[part + '_a']]
    if differ:
        raise repair.RepairError("B differs from this phone's own A in " + ', '.join(differ) + '.')
    report['firmware_verified'] = ['a', 'b']
    entries = {p['name']: p for p in report['parts']}
    return ({part: recover.verified_backup(directory, report, entries[part + '_a']) for part in recover.FIRMWARE},
            {'stock_build': repair.JUNE_BUILD, 'firmware_sha256': firmware_digest(digests)})


def verify_handoff(serial, out, firmware, bundle_a, bundle_b, *, expected_active=None, avbtool=None):
    boot_images = {}
    bundles = {}
    for slot, path in (('a', bundle_a), ('b', bundle_b)):
        boot_images[slot], bundles[slot] = release_image(path)
    images = repair.factory_images(firmware)
    api = repair.installer()
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    with repair.device_lock(serial):
        if avbtool is None:
            before = repair.probe(api, serial, out / 'before', images, verify_slots=('a', 'b'), backup_names=PEERS)
            source = {'factory_zip_sha256': repair.FACTORY_SHA256}
        else:
            recover.require_space(out)
            before = repair.probe(api, serial, out / 'before', backup_names=recover.ALL)
            images, source = june_firmware(out / 'before', before, firmware, avbtool)
        require_handoff_state(before)
        require_peers(out / 'before', before)
        if expected_active is not None and before['fastboot']['current-slot'] != expected_active:
            raise repair.RepairError('Unexpected fallback after stored restart. Hold for recovery review.')
        ranges = handoff_ranges(before, images, boot_images)
        after = repair.probe(api, serial, out / 'verified', images, ranges=ranges,
                             verify_slots=('a', 'b'))
        require_handoff_state(after)
        if not set(ranges) <= set(after.get('verified_ranges', [])):
            raise repair.RepairError('Incomplete signed handoff readback.')
        if (after['fastboot'] != before['fastboot'] or geometry(before) != geometry(after)
                or any(r.get('ownership') != 'violet' for r in (before, after))):
            raise repair.RepairError('Handset state changed or storage ownership unverified during handoff.')
        receipt = {'serial': serial, 'release_bundles': bundles,
                   'report_sha256': repair.digest_file(out / 'verified' / 'report.json'),
                   **source,
                   'full_readback_verified': sorted(ranges),
                   'acceptance_pending': ['signed Settings OTA A to B and B to A receipts',
                                          'saved data', 'physical touch', 'Wi-Fi', 'LTE']}
        (out / 'handoff.json').write_text(json.dumps(receipt, indent=2) + '\n')
        return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--serial', required=True)
    parser.add_argument('--firmware', required=True, type=Path, help='exact pinned RETUS -21 factory ZIP')
    parser.add_argument('--out', required=True, type=Path, help='new directory for the complete evidence')
    parser.add_argument('--apply', action='store_true', help='populate only verified blank inactive B firmware')
    args = parser.parse_args()
    try:
        print(json.dumps(populate(args.serial, args.out, args.firmware, apply=args.apply), indent=2))
    except (repair.RepairError, OSError, ValueError, subprocess.SubprocessError) as exc:
        parser.exit(1, str(exc) + '\n')


if __name__ == '__main__':
    main()
