#!/usr/bin/env python3
"""Read-only Fogona slot audit and explicit inactive auxiliary-partition repair.

The audit RAM image exposes validated partition ranges without a write command.
Repair flashes only the selected inactive auxiliary partition, then compares the
entire factory image range from a fresh RAM boot. It never changes active slots.
"""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import plistlib
from pathlib import Path
import re
import secrets
import subprocess
import struct
import sys
import time
import zipfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
BOARD = ROOT / 'targets/moto-g-play-2024'
FACTORY_SHA256 = '4526020e38b50bf4d4916c290b28fd38518c57c25cfe6d52ee28c1cedfc5d99f'
JUNE_BUILD = 'U1TF34.100-35-14'  # the one other reviewed release, authenticated by fogona_recover
# fogona_factory.firmware_digest of its 25 partitions, byte for byte the same on two phones.
# It also covers the modem, DSP and other copies that the signature readers cannot check.
JUNE_FIRMWARE_SHA256 = 'c1ee1319f1e7ac11a4c29d5fda0fa98b729d24fcfae601da86b72d71037d6d08'
BOOTLOADERS = ('xbl', 'xbl_config', 'tz', 'rpm', 'hyp', 'keymaster', 'prov', 'abl', 'uefisecapp', 'devcfg', 'qupfw', 'storsec')
AUXILIARY = ('dtbo', 'vendor_boot', 'vbmeta', 'vbmeta_system', 'recovery', 'init_boot')
REPAIRABLE = ('init_boot', 'recovery', 'vbmeta_system')
REQUIRED = {f'{p}_{s}' for s in 'ab' for p in (*BOOTLOADERS, *AUXILIARY, 'boot')}
# Slotted, but absent from the OTA and bootloader slot checks. Reported when present.
EXTRAS = ('modem', 'fsg', 'dsp', 'bluetooth', 'logo', 'cmnlib', 'cmnlib64')
OPTIONAL = {f'{p}_{s}' for s in 'ab' for p in EXTRAS}

class RepairError(Exception):
    pass


def installer():
    # Reuse the installer's exact Motorola identity and Fastboot failure checks.
    name = 'fogona_installer'
    if name not in sys.modules:
        loader = importlib.machinery.SourceFileLoader(name, str(ROOT / 'violet-moto'))
        spec = importlib.util.spec_from_loader(name, loader)
        module = importlib.util.module_from_spec(spec)
        loader.exec_module(module)
        sys.modules[name] = module
    return sys.modules[name]


def digest_file(path):
    with Path(path).open('rb') as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
        return digest.hexdigest()


def unpack_bootloader(data):
    # Motorola SINGLE_N_LONELY bundle, observed in pinned RETUS -21 archive.
    if data[:256] != b'SINGLE_N_LONELY'.ljust(256, b'\0'):
        raise RepairError('Unknown Motorola bootloader container.')
    files = {}
    offset = 256
    while offset + 256 <= len(data):
        header = data[offset:offset+256]
        if b'\0' not in header[:248]: raise RepairError('Unterminated bootloader member name.')
        raw_name, padding = header[:248].split(b'\0', 1)
        if any(padding): raise RepairError('Invalid bootloader member name padding.')
        name = raw_name.decode('ascii')
        size = struct.unpack_from('<Q', header, 248)[0]
        offset += 256
        if name == 'LONELY_N_SINGLE':
            if size or offset != len(data): raise RepairError('Invalid bootloader bundle footer.')
            return files
        if not re.fullmatch(r'[a-zA-Z0-9_.-]+', name) or name in files or not size or offset+size > len(data):
            raise RepairError('Invalid bootloader bundle extent.')
        files[name] = data[offset:offset+size]
        offset += ((size+4095)//4096)*4096
    raise RepairError('Missing bootloader bundle footer.')


def factory_images(path, *, include_boot=False):
    """Return only pinned archive bytes, never caller-provided extracted files."""
    payloads = AUXILIARY + (('boot',) if include_boot else ())
    images = {}
    with Path(path).open('rb') as source:
        before = os.fstat(source.fileno())
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1024*1024), b''):
            digest.update(block)
        if digest.hexdigest() != FACTORY_SHA256:
            raise RepairError('Factory ZIP SHA-256 differs from the pinned XT2413-2 RETUS -21 release.')
        source.seek(0)
        with zipfile.ZipFile(source) as archive:
            names = archive.namelist()
            if len(names) != len(set(names)):
                raise RepairError('Duplicate factory ZIP members.')
            members = [n for n in names if Path(n).name == 'bootloader.img']
            if len(members) != 1:
                raise RepairError('Expected exactly one bootloader.img in factory ZIP.')
            container = unpack_bootloader(archive.read(members[0]))
            xml = ET.fromstring(container['bootloader.default.xml'])
            for node in xml.iter('flash'):
                part = node.get('partition', '')
                filename = node.get('filename')
                if part not in BOOTLOADERS or part in images or filename not in container:
                    raise RepairError('Unexpected or duplicate factory bootloader recipe entry.')
                images[part] = container[filename]
            for part in payloads:
                members = [n for n in names if Path(n).name == part + '.img']
                if len(members) != 1:
                    raise RepairError(f'Expected exactly one {part}.img in factory ZIP.')
                images[part] = archive.read(members[0])
        after = os.fstat(source.fileno())
        if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_size, after.st_mtime_ns, after.st_ctime_ns):
            raise RepairError('Factory ZIP changed during verification.')
    if set(images) != set(BOOTLOADERS + payloads) or any(not b for b in images.values()):
        raise RepairError('Factory archive has an incomplete firmware image set.')
    return images


def parse_report(data):
    try:
        if len(data) != 4096:
            raise ValueError('expected exactly one 4 KiB report')
        raw, padding = data.split(b'\0', 1)
        if any(padding):
            raise ValueError('nonzero report padding')
        rows = raw.decode('ascii').splitlines()
        report = {'schema': 1, 'parts': [], 'extras': []}
        for row in rows:
            fields = row.split('\t')
            if fields[0] == 'error':
                raise ValueError('UFS or boot partition map unavailable')
            if fields[0] in ('part', 'extra') and len(fields) == 5:
                kind, index, name, blocks, attr = fields
                part = dict(index=int(index), name=name, blocks=int(blocks), attr=int(attr))
                allowed, low = (REQUIRED, 0) if kind == 'part' else (OPTIONAL, len(REQUIRED))
                if name not in allowed or not low <= part['index'] < low + len(allowed) or not 1 <= part['blocks'] <= 65536 or not 0 <= part['attr'] <= 255:
                    raise ValueError('invalid partition range')
                report['parts' if kind == 'part' else 'extras'].append(part)
            elif fields[0] == 'ownership' and len(fields) == 2 and fields[1] in ('unclaimed', 'violet', 'unknown'):
                if 'ownership' in report: raise ValueError('duplicate ownership')
                report['ownership'] = fields[1]
            elif fields[0] == 'storage' and len(fields) == 2 and fields[1] in ('dedicated', 'legacy', 'error', 'invalid-map', 'read-failed', 'missing-logical'):
                if 'storage' in report: raise ValueError('duplicate storage')
                if fields[1] in ('dedicated', 'legacy'):
                    report['storage'] = fields[1]
                else:
                    report['storage'] = 'error'
                    report['storage_detail'] = fields[1]
            elif fields[0] == 'boot_lun' and len(fields) == 2 and fields[1] in ('1', '2'):
                if 'boot_lun' in report: raise ValueError('duplicate boot LUN')
                report['boot_lun'] = int(fields[1])
            else:
                raise ValueError('unknown or failed report row')
        parts = report['parts']
        if set(p['name'] for p in parts) != REQUIRED or len(parts) != len(REQUIRED) or len({p['index'] for p in parts}) != len(parts):
            raise ValueError('incomplete or duplicate partition set')
        extras = report['extras']
        if len({p['name'] for p in extras}) != len(extras) or len({p['index'] for p in extras}) != len(extras):
            raise ValueError('duplicate extra partition')
        if 'storage' not in report or 'boot_lun' not in report:
            raise ValueError('missing report metadata')
        return report
    except (ValueError, UnicodeError) as exc:
        raise RepairError(f'Invalid RAM diagnostic report ({exc}).') from exc


def valid_header(name, head):
    if len(head) != 4096: return False
    part = name[:-2]
    if part in BOOTLOADERS: return head.startswith(b'\x7fELF')
    if part == 'dtbo': return head.startswith(b'\xd7\xb7\xab\x1e')
    if part == 'vendor_boot': return head.startswith(b'VNDRBOOT')
    if part.startswith('vbmeta'): return head.startswith(b'AVB0')
    if part in ('boot', 'recovery', 'init_boot'):
        return head.startswith(b'ANDROID!') and (part != 'boot' or int.from_bytes(head[40:44], 'little') == 4)
    return False


def inspect_report(report, require_dedicated=False, install_slot=None):
    if install_slot not in (None, 'a', 'b'): raise RepairError('Invalid installation slot.')
    if report['storage'] == 'error' or require_dedicated and report['storage'] != 'dedicated':
        raise RepairError('Storage is missing, invalid, or unsuitable for this installation. Diagnose storage separately without erasing it.')
    if set(p['name'] for p in report['parts']) != REQUIRED:
        raise RepairError('Incomplete partition report.')
    bad = [p['name'] for p in report['parts'] if p['name'] != f'boot_{install_slot}' and not valid_header(p['name'], bytes.fromhex(p['head']))]
    if bad: raise RepairError('Missing or invalid headers in ' + ', '.join(bad))


def check_slot_state(report):
    state = report['fastboot']
    active = state['current-slot']
    for slot in 'ab':
        p = next(p for p in report['parts'] if p['name'] == f'boot_{slot}')
        attr = p['attr']
        if bool(attr & 0x04) != (slot == active) or bool(attr & 0x40) != (state[f'slot-successful:{slot}'] == 'yes') or bool(attr & 0x80) != (state[f'slot-unbootable:{slot}'] == 'yes'):
            raise RepairError('Fastboot and RAM GPT slot attributes disagree.')
        if slot == active and (attr & 0x80 or not attr & 3):
            raise RepairError('Active slot GPT attributes are not bootable.')


def shared_path(serial, prefix, suffix):
    """One file per phone for every worktree of this clone."""
    common = subprocess.check_output(['git', '-C', str(ROOT), 'rev-parse', '--path-format=absolute', '--git-common-dir'], text=True).strip()
    return Path(common) / (prefix + hashlib.sha256(serial.encode()).hexdigest() + suffix)


def activation_record(serial):
    return shared_path(serial, 'fogona-activation-', '.json')


def require_unattempted(serial):
    path = activation_record(serial)
    if path.exists():
        raise RepairError(f'B activation was already attempted on this phone. Never repeat it. Stop for recovery review. Record: {path}')


def record_activation(serial, evidence, also=lambda: None):
    """Durable before the command. Motorola forces a second request within 30 seconds.

    also is the caller's own checkpoint. If either cannot be saved, the attempt is not used."""
    require_unattempted(serial)
    path = activation_record(serial)
    with path.open('x') as stream:
        try:
            json.dump(dict(serial=serial, evidence=str(Path(evidence).resolve())), stream)
            stream.flush()
            os.fsync(stream.fileno())
            fd = os.open(path.parent, os.O_RDONLY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
            also()
        except BaseException as exc:
            path.unlink()
            raise RepairError('The activation attempt could not be recorded, so nothing was sent to the phone. '
                              f'Fix this computer and repeat the same step. {exc}') from exc


@contextmanager
def device_lock(serial):
    if not re.fullmatch(r'[a-zA-Z0-9_.:-]+', serial): raise RepairError('Invalid serial.')
    path = shared_path(serial, 'fogona-usb-', '.lock')
    with path.open('a') as lock:
        try: fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc: raise RepairError('Another diagnosis or repair owns this serial.') from exc
        yield


def snapshot(api, serial):
    if api.fastboot_devices() != [serial]:
        raise RepairError('RAM diagnosis requires this serial as the only Fastboot device. Disconnect other Fastboot phones.')
    api.require_device(serial)
    api.expect(serial, 'ro.carrier', 'retus')
    api.expect(serial, 'serialno', serial)
    keys = ('current-slot', 'slot-successful:a', 'slot-successful:b', 'slot-unbootable:a', 'slot-unbootable:b')
    state = {k: api.getvar(serial, k) for k in keys}
    if any(v not in ('yes', 'no') for k,v in state.items() if k != 'current-slot'):
        raise RepairError('Unknown Fastboot slot health state.')
    if state['current-slot'] not in ('a', 'b'):
        raise RepairError('Unknown active slot.')
    return state


def registry_locations(tree, product):
    found = []
    def walk(node):
        if isinstance(node, dict):
            if node.get('USB Product Name') == product and node.get('idVendor') == 0x1209 and node.get('idProduct') == 1:
                location = node.get('locationID')
                if not isinstance(location, int) or not 0 <= location <= 0xffffffff:
                    raise RepairError('Invalid diagnostic USB registry location.')
                found.append(location)
            for value in node.values(): walk(value)
        elif isinstance(node, list):
            for value in node: walk(value)
    walk(tree)
    return found


def locate_diagnostic(session):
    if sys.platform != 'darwin': return None
    deadline = time.monotonic()+30
    while time.monotonic() < deadline:
        raw = subprocess.check_output(['ioreg', '-p', 'IOUSB', '-l', '-a'], timeout=10)
        found = registry_locations(plistlib.loads(raw), 'VioletOS Diagnose '+session)
        if len(found) > 1: raise RepairError('Multiple matching diagnostic USB sessions.')
        if len(found) == 1: return found[0]
        time.sleep(0.2)
    raise RepairError('Unique diagnostic session did not appear in the USB registry.')


def transport_env(host):
    env = dict(os.environ)
    env.pop('VIOLET_DIAGNOSE_LOCATION', None)
    if sys.platform == 'darwin':
        location = (Path(host).parent / 'usb-location').read_text().strip()
        if not re.fullmatch(r'[0-9]+', location): raise RepairError('Invalid session USB location.')
        env['VIOLET_DIAGNOSE_LOCATION'] = location
    return env


def usb_read(host, start, count):
    result = subprocess.run([str(host), 'read', str(start), str(count)], capture_output=True, timeout=max(40, count * 6), env=transport_env(host))
    if result.returncode or len(result.stdout) != 4096 * count:
        raise RepairError('RAM diagnostic USB read failed or returned a short response.')
    return result.stdout


def probe(api, serial, out, images=None, ranges=None, verify_slots=(), backup_names=(), blank_b=False, slot_map=False, b_may_close=False):
    """b_may_close accepts Motorola marking a B that was never opened unbootable on this restart."""
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    state = snapshot(api, serial)
    session = secrets.token_hex(8)
    subprocess.run([sys.executable, str(BOARD / 'build_backup.py'), str(out), '--diagnose-id', session], check=True)
    if snapshot(api, serial) != state: raise RepairError('Phone state changed while building diagnostic.')
    api.fastboot('-s', serial, 'boot', str(out / 'boot.img'), timeout=180)
    host = out / 'diagnose-host'
    closed = dict(state, **{'slot-unbootable:b': 'yes'})
    time.sleep(5)
    location = locate_diagnostic(session)
    if location is not None: (out / 'usb-location').write_text(str(location))
    error = None
    try:
        raw_report = usb_read(host, 0, 1)
        (out / 'raw-report.bin').write_bytes(raw_report)
        report = parse_report(raw_report)
        if b_may_close and next(p['attr'] for p in report['parts'] if p['name'] == 'boot_b') == 0x80:
            state = closed
        report.update(serial=serial, fastboot=state)
        if report['boot_lun'] != (1 if state['current-slot'] == 'a' else 2):
            raise RepairError('UFS boot LUN disagrees with Fastboot active slot.')
        check_slot_state(report)
        for p in report['parts']:
            head = usb_read(host, (p['index']+1) << 16, 1)
            p['head'] = head.hex()
            if p['name'][:-2] == 'boot':
                if p['blocks'] < 2: raise RepairError('Boot partition is too short.')
                p['image_head'] = usb_read(host, ((p['index']+1) << 16) | 1, 1).hex()
            p['status'] = 'valid-header' if valid_header(p['name'], head) else 'bad-header'
            source = (images or {}).get(p['name'][:-2])
            if source is not None and valid_header(p['name'], head):
                p['status'] = 'factory-prefix-match' if head == source[:4096].ljust(4096, b'\0') else 'different-prefix'
        for p in report['extras']:
            p['head'] = usb_read(host, (p['index']+1) << 16, 1).hex()
        if slot_map:
            import fogona_slots
            with (out / 'partition-tables.bin').open('xb') as raw:
                def page(start, count):
                    data = usb_read(host, start, count)
                    raw.write(data)
                    return data
                report['slot_map'] = fogona_slots.read_map(page)
            listed = {n: e for table in report['slot_map']['luns'].values() for n, e in table.items()}
            for p in report['parts'] + report['extras']:
                if (listed[p['name']]['blocks'], listed[p['name']]['attr']) != (p['blocks'], p['attr']):
                    raise RepairError('Partition table and audit report disagree for ' + p['name'] + '.')
        report['backups'] = {}
        for name in backup_names:
            p = next((p for p in report['parts'] + report['extras'] if p['name'] == name), None)
            if p is None:
                raise RepairError(f'{name} is absent from the live partition table.')
            backup = out / (name + '.before.bin')
            digest = hashlib.sha256()
            prefix_digest = hashlib.sha256()
            source = (images or {}).get(name[:-2], b'')
            all_zero = True
            with backup.open('xb') as stream:
                for block in range(0, p['blocks'], 64):
                    data = usb_read(host, ((p['index']+1) << 16) | block, min(64, p['blocks']-block))
                    stream.write(data)
                    digest.update(data)
                    all_zero = all_zero and not any(data)
                    prefix_digest.update(data[:max(0, min(len(data), len(source)-block*4096))])
                stream.flush()
                os.fsync(stream.fileno())
            report['backups'][name] = {'path': str(backup.resolve()), 'sha256': digest.hexdigest(), 'bytes': p['blocks']*4096, 'all_zero': all_zero, 'source_range_sha256': prefix_digest.hexdigest()}
        all_ranges = dict(ranges or {})
        if blank_b:
            peer = next(p for p in report['parts'] if p['name'] == 'boot_b')
            if state['slot-successful:b'] != 'no' or any(bytes.fromhex(peer['head'])):
                raise RepairError('Factory initialization requires unused, blank boot_b.')
            all_ranges['boot_b'] = bytes(peer['blocks'] * 4096)
            all_ranges.update({f'{part}_b': images[part] for part in AUXILIARY})
        for slot in verify_slots:
            if slot == 'active': slot = state['current-slot']
            all_ranges.update({f'{p}_{slot}': images[p] for p in BOOTLOADERS})
        report['verified_ranges'] = []
        report['firmware_verified'] = []
        for name, expected in all_ranges.items():
            p = next(p for p in report['parts'] + report['extras'] if p['name'] == name)
            blocks = (len(expected)+4095)//4096
            if blocks > p['blocks']: raise RepairError('Image is larger than diagnostic partition bounds.')
            # Stream in small pieces so progress/failure cannot allocate huge USB buffers.
            actual = hashlib.sha256()
            for block in range(0, blocks, 64):
                data = usb_read(host, ((p['index']+1) << 16) | block, min(64, blocks-block))
                actual.update(data[:min(len(data), len(expected)-block*4096)])
            if actual.hexdigest() != hashlib.sha256(expected).hexdigest():
                raise RepairError(f'Full image readback differs for {name}. Active fallback was preserved.')
            report['verified_ranges'].append(name)
        # A range proven blank is not firmware.
        report['firmware_verified'] = [slot for slot in 'ab' if all(
            f'{p}_{slot}' in report['verified_ranges'] and any(all_ranges[f'{p}_{slot}']) for p in BOOTLOADERS)]
        (out / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        return report
    except BaseException as exc:
        error = exc
        (out / 'failure.txt').write_text(str(exc)+'\n')
        if 'report' in locals(): (out / 'report.json').write_text(json.dumps(report, indent=2)+'\n')
        raise
    finally:
        try:
            returned = return_to_fastboot(api, host, serial, state, closed if b_may_close else None)
            if returned != state and error is None:
                report['fastboot'] = returned
                (out / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
        except Exception as exc:
            if error is None:
                raise
            raise RepairError(f'{error} Also failed to verify the return to Fastboot: {exc}') from exc


def return_to_fastboot(api, host, serial, state, also=None):
    try:
        reboot = subprocess.run([str(host), 'reboot-bootloader'], capture_output=True,
                                timeout=10, env=transport_env(host))
        accepted = reboot.returncode == 0
    except subprocess.TimeoutExpired as exc:
        # macOS can block inside libusb_close after the request succeeded.
        accepted = exc.stdout == b'reboot-accepted\n'
    if not accepted:
        raise RepairError('Could not return RAM diagnostic to bootloader.')
    api.wait_for_bootloader(serial)
    found = snapshot(api, serial)
    if found not in (state, also):
        raise RepairError('Slot state changed during read-only RAM diagnostic.')
    return found


def diagnose(serial, out, firmware=None):
    images = factory_images(firmware) if firmware else None
    with device_lock(serial):
        return probe(installer(), serial, out, images, verify_slots=('a', 'b') if images else ())


def post_flash_state(before, observed, target):
    """Motorola reopens the rewritten peer, clearing its success and unbootable bits.

    This happens for any accepted flash on that slot, not only for boot."""
    if before.get('current-slot') == target or target not in ('a', 'b'):
        raise RepairError('Cannot reconcile a write to the active slot.')
    marks = [f'slot-successful:{target}', f'slot-unbootable:{target}']
    if (any(observed.get(k) not in (before[k], 'no') for k in marks)
            or {k: v for k, v in observed.items() if k not in marks}
            != {k: v for k, v in before.items() if k not in marks}):
        raise RepairError('Unexpected phone state after flash. Stop and inspect the original fallback.')
    return observed


def repair(serial, out, firmware, target, parts, apply=False):
    if target not in ('a', 'b') or not parts or len(set(parts)) != len(parts) or not set(parts) <= set(REPAIRABLE):
        raise RepairError('Select each of init_boot, recovery, vbmeta_system at most once.')
    images = factory_images(firmware)
    api = installer()
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    with device_lock(serial):
        before = probe(api, serial, out / 'before', images, verify_slots=('a','b'), backup_names=tuple(f'{p}_{target}' for p in parts))
        state = before['fastboot']
        active = state['current-slot']
        if target == active or state[f'slot-successful:{active}'] != 'yes' or state[f'slot-unbootable:{active}'] != 'no':
            raise RepairError('Repair requires an inactive target and a successful, bootable active fallback.')
        # Full immutable image ranges prove the active -21 firmware cohort.
        if set(before.get('firmware_verified', [])) != {'a', 'b'}:
            raise RepairError('Active firmware cohort is unverified. Stop for manual compatibility review.')
        if before['storage'] == 'error':
            raise RepairError('Storage diagnosis failed. Repair requires a readable existing storage layout.')
        boot = next(p for p in before['parts'] if p['name'] == f'boot_{active}')
        image_head = bytes.fromhex(boot.get('image_head', ''))
        if len(image_head) != 4096 or image_head[56:60] != b'ARM\x64' or image_head[64:72] != b'FGIMAGE1' or not any(image_head[72:104]):
            raise RepairError('Active fallback does not have a verified Violet image header.')
        skipped = {f'{p}_{target}' for p in parts}
        for p in before['parts']:
            if p['name'] not in skipped and not valid_header(p['name'], bytes.fromhex(p['head'])):
                raise RepairError('An unselected boot-chain partition is unhealthy. Stop for broader recovery review.')
        for part in parts:
            p = next(p for p in before['parts'] if p['name'] == f'{part}_{target}')
            if len(images[part]) > p['blocks']*4096:
                raise RepairError(f'Factory image exceeds {part} partition.')
        to_write = []
        matching = []
        for part in parts:
            backup = before['backups'][f'{part}_{target}']
            if backup['source_range_sha256'] == hashlib.sha256(images[part]).hexdigest():
                matching.append(part)
            elif backup['all_zero']:
                to_write.append(part)
            else:
                raise RepairError(f'{part}_{target} contains nonblank unmatched bytes. Preserve its backup and obtain a reviewed recovery plan.')
        if 'init_boot' in to_write:
            target_boot = next(p for p in before['parts'] if p['name'] == f'boot_{target}')
            if any(bytes.fromhex(target_boot['head'])[12:16]):
                raise RepairError('Target boot carries its own ramdisk. Stock init_boot would override it.')
        plan = {'serial': serial, 'active_fallback': active, 'target': target, 'partitions': [f'{p}_{target}' for p in to_write], 'already_matching': [f'{p}_{target}' for p in matching], 'factory_zip_sha256': FACTORY_SHA256, 'applied': False}
        plan.update(completed_writes=[], readback_verified=False, target_success_cleared=False)
        (out / 'plan.json').write_text(json.dumps(plan, indent=2)+'\n')
        if not apply or not to_write: return plan
        if snapshot(api, serial) != state: raise RepairError('Phone state changed before repair.')
        for part in to_write:
            path = out / (part + '.img')
            path.write_bytes(images[part])
            if snapshot(api, serial) != state: raise RepairError('Phone state changed during repair.')
            try:
                api.fastboot('-s', serial, 'flash', f'{part}_{target}', str(path), timeout=180)
            except Exception as exc:
                raise RepairError(f'Repair stopped during {part}_{target}. Keep active slot {active.upper()}. Rerun diagnosis before recovery. {exc}') from exc
            plan['completed_writes'].append(f'{part}_{target}')
            (out / 'plan.json').write_text(json.dumps(plan, indent=2)+'\n')
            observed = post_flash_state(state, snapshot(api, serial), target)
            if observed != state:
                plan['target_success_cleared'] = True
                (out / 'plan.json').write_text(json.dumps(plan, indent=2)+'\n')
            state = observed
        expected = {f'{p}_{target}': images[p] for p in parts}
        after = probe(api, serial, out / 'after', images, expected)
        if (after['fastboot'] != state or after['storage'] != before['storage']
                or set(after.get('verified_ranges', ())) != set(expected)):
            raise RepairError('Repair readback incomplete or phone state changed. Keep the original fallback and review both reports.')
        plan['applied'] = True
        plan['readback_verified'] = True
        (out / 'plan.json').write_text(json.dumps(plan, indent=2)+'\n')
        return plan


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--serial', required=True)
    parser.add_argument('--out', required=True, type=Path, help='new private evidence directory')
    parser.add_argument('--firmware', type=Path, help='exact pinned RETUS -21 factory ZIP')
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('diagnose')
    fix = commands.add_parser('repair')
    fix.add_argument('--target', choices=('a','b'), required=True)
    fix.add_argument('--part', choices=REPAIRABLE, action='append', required=True)
    fix.add_argument('--apply', action='store_true', help='perform only the printed inactive partition plan')
    args = parser.parse_args()
    try:
        if args.command == 'diagnose':
            report = diagnose(args.serial, args.out, args.firmware)
            print(f"Saved read-only diagnosis to {args.out / 'report.json'}")
            inspect_report(report)
        else:
            if args.firmware is None: raise RepairError('Repair requires --firmware with the exact pinned factory ZIP.')
            print(json.dumps(repair(args.serial, args.out, args.firmware, args.target, args.part, args.apply), indent=2))
    except Exception as exc:
        parser.exit(1, f'{exc}\n')

if __name__ == '__main__':
    main()
