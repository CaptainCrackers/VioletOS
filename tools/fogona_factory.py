#!/usr/bin/env python3
"""Explicit factory provisioning of blank inactive Fogona B firmware.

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

import fogona_repair as repair


def plan_factory(report, images):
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
        if not any(head):
            # Full-partition zero comparison also catches a zero header over stale payload.
            ranges[name] = bytes(blocks * 4096)
            total += blocks * 4096
            if name != 'boot_b':
                if len(images[name[:-2]]) > blocks * 4096:
                    raise repair.RepairError(f'Factory image exceeds {name}.')
                pending.append(name)
        elif name != 'boot_b' and head == images[name[:-2]][:4096].ljust(4096, b'\0'):
            ranges[name] = images[name[:-2]]
            total += len(ranges[name])
        else:
            raise repair.RepairError(f'{name} contains unknown firmware. Quarantine the handset.')
        if total > 768 * 1024 * 1024:
            raise repair.RepairError('Factory verification exceeds supported handset geometry.')
    return pending, ranges


def populate(serial, out, firmware, *, apply=False):
    images = repair.factory_images(firmware)
    api = repair.installer()
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    with repair.device_lock(serial):
        before = repair.probe(api, serial, out / 'before', images, verify_slots=('active',))
        pending, ranges = plan_factory(before, images)
        state = before['fastboot']
        checked = repair.probe(api, serial, out / 'prewrite', images, ranges=ranges,
                               verify_slots=('active',))
        if checked['fastboot'] != state:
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
            image.write_bytes(images[name[:-2]])
            if repair.snapshot(api, serial) != state:
                raise repair.RepairError('Handset state changed before factory write.')
            try:
                api.fastboot('-s', serial, 'flash', name, str(image), timeout=180)
            except Exception as exc:
                raise repair.RepairError(f'Factory setup stopped at {name}. Keep slot A active. '
                                         f'Inspect the evidence and run a new diagnosis before retrying. {exc}') from exc
        verified = repair.probe(api, serial, out / 'after', images,
                                ranges={f'{part}_b': data for part, data in images.items()},
                                verify_slots=('active',))
        if verified['fastboot'] != state:
            raise repair.RepairError('Handset state changed after factory write.')
        expected = {f'{part}_b' for part in images}
        if (set(verified.get('firmware_verified', [])) != {'a', 'b'}
                or not expected <= set(verified.get('verified_ranges', []))):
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


def verify_handoff(serial, out, firmware, bundle_a, bundle_b):
    boot_images = {}
    bundles = {}
    for slot, path in (('a', bundle_a), ('b', bundle_b)):
        boot_images[slot], bundles[slot] = release_image(path)
    images = repair.factory_images(firmware)
    api = repair.installer()
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    with repair.device_lock(serial):
        before = repair.probe(api, serial, out / 'before', images, verify_slots=('a', 'b'))
        require_handoff_state(before)
        ranges = handoff_ranges(before, images, boot_images)
        after = repair.probe(api, serial, out / 'verified', images, ranges=ranges,
                             verify_slots=('a', 'b'))
        require_handoff_state(after)
        if not set(ranges) <= set(after.get('verified_ranges', [])):
            raise repair.RepairError('Incomplete signed handoff readback.')
        if after['fastboot'] != before['fastboot']:
            raise repair.RepairError('Handset state changed during handoff verification.')
        receipt = {'serial': serial, 'release_bundles': bundles,
                   'factory_zip_sha256': repair.FACTORY_SHA256,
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
