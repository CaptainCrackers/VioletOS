#!/usr/bin/env python3
"""Check a trusted station's three signed-release readbacks and operator log offline."""
import argparse
import hashlib
import json
from pathlib import Path
import re

import fogona_factory as factory
import fogona_repair as repair


def require(condition, message):
    if not condition:
        raise repair.RepairError(message)


def load_record(path):
    raw = path.read_bytes()
    return json.loads(raw), hashlib.sha256(raw).hexdigest()


def read_stage(directory, serial):
    receipt, digest = load_record(directory / 'handoff.json')
    report, report_hash = load_record(directory / 'verified' / 'report.json')
    require(receipt['serial'] == report['serial'] == serial and
            receipt['report_sha256'] == report_hash, 'Wrong unit or readback digest.')
    if 'stock_build' in receipt:
        firmware = receipt['firmware_sha256']
        require(receipt['stock_build'] == repair.JUNE_BUILD and 'factory_zip_sha256' not in receipt and
                firmware == repair.JUNE_FIRMWARE_SHA256, 'Unreviewed firmware release.')
    else:
        firmware = receipt['factory_zip_sha256']
        require(firmware == repair.FACTORY_SHA256, 'Wrong factory ZIP.')
    factory.require_handoff_state(report)
    require(report.get('ownership') == 'violet', 'Unverified storage ownership.')
    repair.check_slot_state(report)
    active = report['fastboot']['current-slot']
    require(active in ('a', 'b') and report['boot_lun'] == (1 if active == 'a' else 2),
            'Active boot LUN mismatch.')
    required = {f'{part}_{slot}' for slot in 'ab' for part in (*repair.AUXILIARY, 'boot')}
    require(len(report['parts']) == len(repair.REQUIRED) and
            set(report['verified_ranges']) == repair.REQUIRED and
            set(receipt['full_readback_verified']) == required, 'Incomplete firmware readback.')
    bundles = receipt['release_bundles']
    for slot in 'ab':
        bundle = bundles[slot]
        require(type(bundle['version']) is int and bundle['version'] > 0 and
                type(bundle['key_id']) is int and bundle['key_id'] == 1 and
                all(re.fullmatch('[a-f0-9]{64}', bundle[k]) for k in ('bundle_sha256', 'image_sha256')),
                'Missing official release identity.')
    return active, bundles, digest, firmware


CHECKS = ('settings_update', 'stored_restart', 'saved_item', 'physical_touch',
          'wifi_reconnect', 'wifi_request', 'lte_request', 'wifi_restored')


def verify(serial, stages, evidence):
    require(len(stages) == 3, 'Need initial, first update and return update records.')
    log, log_hash = load_record(evidence)
    require(log['serial'] == serial and isinstance(log['operator'], str) and log['operator'].strip()
            and len(log['updates']) == 2, 'Missing operator or wrong unit/update count.')
    initial, previous, digest, firmware = read_stage(stages[0], serial)
    hashes = [digest]
    source = initial
    for directory, observation in zip(stages[1:], log['updates']):
        active, bundles, digest, found = read_stage(directory, serial)
        require(found == firmware, 'Firmware changed between readbacks.')
        require(active != source and bundles[source] == previous[source],
                'Update failed to switch slots or changed its fallback.')
        version = bundles[active]['version']
        require(version > max(b['version'] for b in previous.values()) and
                all(bundles[active]['image_sha256'] != b['image_sha256'] for b in previous.values()),
                'Expected a newer, distinct signed image.')
        require(observation['slot'] == active and observation['version'] == version and
                observation['receipt_sha256'] == digest and
                all(observation.get(k) is True for k in CHECKS),
                'Missing, failed or mismatched operator observations.')
        hashes.append(digest)
        source, previous = active, bundles
    return {'serial': serial, 'operator': log['operator'], 'observations_sha256': log_hash,
            'handoff_sha256': hashes, 'final_slot': source, 'release_bundles': previous}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--serial', required=True)
    for name in ('handoff', 'first', 'second', 'evidence', 'out'):
        parser.add_argument('--' + name, type=Path, required=True)
    args = parser.parse_args()
    try:
        result = verify(args.serial, [args.handoff, args.first, args.second], args.evidence)
        args.out.mkdir(mode=0o700, parents=True, exist_ok=False)
        (args.out / 'accepted.json').write_text(json.dumps(result, indent=2) + '\n')
    except (repair.RepairError, OSError, ValueError, KeyError, TypeError, AttributeError, StopIteration) as exc:
        parser.exit(1, f'No handoff. Check evidence or output path ({exc}).\n')
    print(f'{args.serial} passed both directions with operator observations. Keep all evidence.')


if __name__ == '__main__':
    main()
