"""Independent adverse fixtures for the real Fogona diagnosis and repair tool.

Every hardware edge is fake. The asserted effects are flashes and evidence files.
"""
import copy
from contextlib import nullcontext
import importlib.util
import hashlib
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fogona_redteam_subject', Path(__file__).with_name('fogona_repair.py'))
repair_tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repair_tool)


def add_peers(report, media, blocks):
    """Slotted partitions outside the boot chain. cmnlib is blank on both, B starts blank."""
    report['extras'] = []
    for i, name in enumerate(sorted(repair_tool.OPTIONAL)):
        part, slot = name.rsplit('_', 1)
        data = bytes([128 + i]) * 5000 if slot == 'a' and not part.startswith('cmnlib') else b''
        media[name] = data.ljust(blocks * 4096, b'\0')
        report['extras'].append(dict(index=len(repair_tool.REQUIRED) + i, name=name, blocks=blocks, attr=0))


def report_fixture(active='a'):
    parts = []
    for index, name in enumerate(sorted(repair_tool.REQUIRED)):
        base = name[:-2]
        head = bytearray(4096)
        magic = (b'\x7fELF' if base in repair_tool.BOOTLOADERS else
                 b'\xd7\xb7\xab\x1e' if base == 'dtbo' else
                 b'VNDRBOOT' if base == 'vendor_boot' else
                 b'AVB0' if base.startswith('vbmeta') else b'ANDROID!')
        head[:len(magic)] = magic
        if base == 'boot':
            head[40:44] = (4).to_bytes(4, 'little')
        attr = (0x47 if name.endswith('_' + active) else 0x42) if base == 'boot' else 0
        image_head = bytearray(4096)
        image_head[56:60] = b'ARM\x64'
        image_head[64:72] = b'FGIMAGE1'
        image_head[72:104] = bytes([0x55]) * 32
        parts.append(dict(index=index, name=name, blocks=32, attr=attr,
                          head=head.hex(), image_head=image_head.hex(), status='factory-prefix-match'))
    state = {'current-slot': active, 'slot-successful:a': 'yes', 'slot-successful:b': 'yes',
             'slot-unbootable:a': 'no', 'slot-unbootable:b': 'no'}
    return dict(schema=1, parts=parts, storage='dedicated', boot_lun=1 if active == 'a' else 2,
                serial='redteam-spare', fastboot=state,
                firmware_verified=['a', 'b'],
                backups={f'{base}_{slot}': dict(all_zero=True, source_range_sha256=hashlib.sha256(bytes(4096)).hexdigest())
                         for base in repair_tool.REPAIRABLE for slot in 'ab'})


def wire_report(report):
    lines = [f"storage\t{report['storage']}", f"boot_lun\t{report['boot_lun']}"]
    lines += [f"part\t{p['index']}\t{p['name']}\t{p['blocks']}\t{p['attr']}" for p in report['parts']]
    lines += [f"extra\t{p['index']}\t{p['name']}\t{p['blocks']}\t{p['attr']}" for p in report.get('extras', ())]
    body = ('\n'.join(lines) + '\n').encode('ascii')
    return body + bytes(4096-len(body))


class ReportAdversarialTests(unittest.TestCase):
    def test_valid_report_preserves_units_and_indices(self):
        expected = report_fixture()
        parsed = repair_tool.parse_report(wire_report(expected))
        self.assertEqual(len(parsed['parts']), len(repair_tool.REQUIRED))
        self.assertTrue(all(p['blocks'] == 32 for p in parsed['parts']))
        self.assertEqual(parsed['boot_lun'], 1)

    def test_duplicate_missing_alias_or_failed_rows_are_rejected(self):
        original = report_fixture()
        wire = wire_report(original)
        variants = [wire[:-1], wire + bytes(1)]
        missing = copy.deepcopy(original)
        missing['parts'].pop()
        variants.append(wire_report(missing))
        duplicate = copy.deepcopy(original)
        duplicate['parts'][-1] = duplicate['parts'][0]
        variants.append(wire_report(duplicate))
        alias = copy.deepcopy(original)
        alias['parts'][-1]['index'] = alias['parts'][0]['index']
        variants.append(wire_report(alias))
        variants.append(b'error\tGPT disagreement\n' + bytes(4073))
        bad_padding = bytearray(wire_report(original))
        bad_padding[-1] = 1
        variants.append(bytes(bad_padding))
        for data in variants:
            with self.subTest(data=data[:60]):
                with self.assertRaises(repair_tool.RepairError):
                    repair_tool.parse_report(data)

    def test_unknown_zero_and_oversized_partition_ranges_are_rejected(self):
        for field, value in [('blocks', 0), ('blocks', 65537), ('index', -1),
                             ('index', len(repair_tool.REQUIRED)), ('attr', 256), ('name', 'userdata')]:
            report = report_fixture()
            report['parts'][0][field] = value
            with self.subTest(field=field, value=value):
                with self.assertRaises(repair_tool.RepairError):
                    repair_tool.parse_report(wire_report(report))

    def test_storage_failures_are_distinct_and_never_pass(self):
        for reason in ('missing-logical', 'read-failed', 'invalid-map'):
            report = report_fixture()
            report['storage'] = reason
            parsed = repair_tool.parse_report(wire_report(report))
            self.assertEqual(parsed['storage_detail'], reason)
            with self.assertRaises(repair_tool.RepairError):
                repair_tool.inspect_report(parsed)

    def test_legacy_storage_is_preserved_but_does_not_pass_dedicated_handoff(self):
        report = report_fixture()
        report['storage'] = 'legacy'
        repair_tool.inspect_report(report)
        with self.assertRaises(repair_tool.RepairError):
            repair_tool.inspect_report(report, require_dedicated=True)

    def test_install_exempts_only_the_selected_boot_image(self):
        for slot in 'ab':
            report = report_fixture()
            selected = next(p for p in report['parts'] if p['name'] == 'boot_' + slot)
            selected['head'] = bytes(4096).hex()
            repair_tool.inspect_report(report, install_slot=slot)
            other = next(p for p in report['parts'] if p['name'] == 'recovery_' + slot)
            other['head'] = bytes(4096).hex()
            with self.assertRaises(repair_tool.RepairError):
                repair_tool.inspect_report(report, install_slot=slot)


class RepairAdversarialTests(unittest.TestCase):
    def invoke(self, report, target, parts, *, apply=True, failure=None):
        flashes = []
        def fastboot(*args, **kwargs):
            flashes.append(args)
            if failure:
                raise repair_tool.RepairError(failure)
        api = SimpleNamespace(fastboot=fastboot)
        images = {base: bytes.fromhex(next(p['head'] for p in report['parts'] if p['name'] == base + '_a'))
                  for base in (*repair_tool.BOOTLOADERS, *repair_tool.AUXILIARY)}
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / 'evidence'
            with patch.object(repair_tool, 'device_lock', return_value=nullcontext()), \
                 patch.object(repair_tool, 'factory_images', return_value=images), \
                 patch.object(repair_tool, 'installer', return_value=api), \
                 patch.object(repair_tool, 'probe', return_value=report), \
                 patch.object(repair_tool, 'snapshot', return_value=report['fastboot']):
                error = None
                try:
                    result = repair_tool.repair('redteam-spare', output, Path('verified.zip'), target, parts, apply)
                except repair_tool.RepairError as exc:
                    result, error = None, exc
                plan_path = output / 'plan.json'
                plan = json.loads(plan_path.read_text()) if plan_path.exists() else None
            return result, error, flashes, plan

    def test_active_or_unproven_fallback_never_flashes(self):
        for active in 'ab':
            report = report_fixture(active)
            _, error, flashes, _ = self.invoke(report, active, ['recovery'])
            self.assertIsNotNone(error)
            self.assertEqual(flashes, [])
            for key, value in [(f'slot-successful:{active}', 'no'), (f'slot-unbootable:{active}', 'yes')]:
                report = report_fixture(active)
                report['fastboot'][key] = value
                _, error, flashes, _ = self.invoke(report, 'b' if active == 'a' else 'a', ['recovery'])
                self.assertIsNotNone(error)
                self.assertEqual(flashes, [])

    def test_ram_gpt_cannot_disagree_with_fastboot_fallback(self):
        for attr in [0x80, 0x07, 0x40, 0x42]:
            report = report_fixture()
            next(p for p in report['parts'] if p['name'] == 'boot_a')['attr'] = attr
            with self.assertRaises(repair_tool.RepairError, msg=f'active GPT attr={attr:#x}'):
                repair_tool.check_slot_state(report)

    def test_unverified_cohort_and_oversized_factory_image_never_flash(self):
        report = report_fixture()
        report['firmware_verified'].clear()
        _, error, flashes, _ = self.invoke(report, 'b', ['recovery'])
        self.assertIsNotNone(error)
        self.assertEqual(flashes, [])
        report = report_fixture()
        next(p for p in report['parts'] if p['name'] == 'recovery_b')['blocks'] = 0
        _, error, flashes, _ = self.invoke(report, 'b', ['recovery'])
        self.assertIsNotNone(error)
        self.assertEqual(flashes, [])

    def test_missing_inactive_cohort_proof_never_flashes(self):
        report = report_fixture()
        report['firmware_verified'] = ['a']
        _, error, flashes, plan = self.invoke(report, 'b', ['recovery'])
        self.assertIsNotNone(error)
        self.assertEqual(flashes, [])
        self.assertIsNone(plan)

    def test_missing_storage_or_active_violet_stamp_never_flashes(self):
        for invalid in ['storage', 'image-size', 'arm64', 'stamp', 'digest']:
            report = report_fixture()
            boot = next(p for p in report['parts'] if p['name'] == 'boot_a')
            image = bytearray.fromhex(boot['image_head'])
            if invalid == 'storage':
                report['storage'] = 'error'
            elif invalid == 'image-size':
                image = image[:103]
            elif invalid == 'arm64':
                image[56:60] = bytes(4)
            elif invalid == 'stamp':
                image[64:72] = bytes(8)
            else:
                image[72:104] = bytes(32)
            boot['image_head'] = image.hex()
            _, error, flashes, plan = self.invoke(report, 'b', ['recovery'])
            self.assertIsNotNone(error, invalid)
            self.assertEqual(flashes, [])
            self.assertIsNone(plan)

    def test_init_boot_must_not_override_payload_ramdisk(self):
        report = report_fixture()
        target = next(p for p in report['parts'] if p['name'] == 'boot_b')
        head = bytearray.fromhex(target['head'])
        head[13] = 4
        target['head'] = head.hex()
        _, error, flashes, _ = self.invoke(report, 'b', ['init_boot'])
        self.assertIn('ramdisk', str(error))
        self.assertFalse(flashes)

    def test_nonblank_unknown_backup_cannot_be_overwritten(self):
        report = report_fixture()
        report['backups']['recovery_b']['all_zero'] = False
        _, error, flashes, plan = self.invoke(report, 'b', ['recovery'])
        self.assertIsNotNone(error)
        self.assertIn('nonblank unmatched', str(error))
        self.assertEqual(flashes, [])
        self.assertIsNone(plan)

    def test_exact_existing_image_is_retained(self):
        report = report_fixture()
        head = bytes.fromhex(next(p['head'] for p in report['parts'] if p['name'] == 'recovery_a'))
        report['backups']['recovery_b'] = dict(all_zero=False, source_range_sha256=hashlib.sha256(head).hexdigest())
        result, error, flashes, plan = self.invoke(report, 'b', ['recovery'])
        self.assertIsNone(error)
        self.assertEqual(flashes, [])
        self.assertEqual(plan['partitions'], [])
        self.assertEqual(plan['already_matching'], ['recovery_b'])
        self.assertFalse(plan['applied'])

    def test_plan_and_partial_flash_failure_preserve_active_slot(self):
        report = report_fixture()
        result, error, flashes, plan = self.invoke(report, 'b', ['recovery', 'init_boot'], apply=False)
        self.assertIsNone(error)
        self.assertFalse(result['applied'])
        self.assertEqual(flashes, [])
        _, error, flashes, plan = self.invoke(report, 'b', ['recovery', 'init_boot'], failure='remote write failure')
        self.assertIsNotNone(error)
        self.assertFalse(plan['applied'])
        self.assertEqual(len(flashes), 1)
        self.assertEqual(flashes[0][:4], ('-s', 'redteam-spare', 'flash', 'recovery_b'))
        self.assertFalse(any('set_active' in command or 'erase' in command for command in flashes))

    def test_duplicate_or_non_auxiliary_part_never_reaches_usb(self):
        for parts in [['recovery', 'recovery'], ['boot'], ['xbl'], ['userdata'], []]:
            _, error, flashes, plan = self.invoke(report_fixture(), 'b', parts)
            self.assertIsNotNone(error)
            self.assertEqual(flashes, [])
            self.assertIsNone(plan)


class ProbeReadbackAdversarialTests(unittest.TestCase):
    def run_probe(self, *, corrupt_tail=False, boot_lun=None, peer=None):
        report = report_fixture()
        if peer:
            report['fastboot']['slot-successful:b'] = 'no'
            next(p for p in report['parts'] if p['name'] == 'boot_b').update(attr=2, head=bytes(4096).hex())
        if boot_lun is not None:
            report['boot_lun'] = boot_lun
        images = {base: bytes.fromhex(next(p['head'] for p in report['parts'] if p['name'] == base + '_a')) + bytes([0x5a]) * 4096
                  for base in repair_tool.BOOTLOADERS + repair_tool.AUXILIARY}
        reads = []
        def read(host, start, count):
            reads.append((start, count))
            if start == 0:
                return wire_report(report)
            index, offset = (start >> 16) - 1, start & 65535
            part = report['parts'][index]
            source = bytes.fromhex(part['head']) + bytes([0x5a]) * (4096 * (part['blocks'] - 1))
            if peer == 'blank' and part['name'] == 'boot_b':
                source = bytes(len(source))
            data = bytearray(source[offset * 4096:(offset + count) * 4096])
            if corrupt_tail and part['name'] == 'tz_a' and len(data) > 4096:
                data[-1] ^= 1
            return bytes(data)
        commands = []
        api = SimpleNamespace(fastboot=lambda *args, **kwargs: commands.append(args), wait_for_bootloader=lambda serial: None)
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary) / 'probe'
            with patch.object(repair_tool, 'locate_diagnostic', return_value=1234), \
                 patch.object(repair_tool, 'snapshot', return_value=report['fastboot']), \
                 patch.object(repair_tool, 'usb_read', side_effect=read), \
                 patch.object(repair_tool.subprocess, 'run', return_value=SimpleNamespace(returncode=0)), \
                 patch.object(repair_tool.time, 'sleep'):
                error = None
                try:
                    result = repair_tool.probe(api, report['serial'], out, images, verify_slots=('active',), blank_b=bool(peer))
                except repair_tool.RepairError as exc:
                    result, error = None, exc
                saved = json.loads((out / 'report.json').read_text()) if (out / 'report.json').exists() else {}
        return result, error, commands, reads, saved

    def test_factory_exception_requires_whole_blank_boot_peer(self):
        _, error, commands, _, _ = self.run_probe(peer='stale-tail')
        self.assertIn('boot_b', str(error))
        self.assertEqual([command[2] for command in commands], ['boot'])
        result, error, _, _, _ = self.run_probe(peer='blank')
        self.assertIsNone(error)
        self.assertTrue({'boot_b', 'recovery_b', 'init_boot_b'} <= set(result['verified_ranges']))

    def test_matching_first_block_with_corrupted_tail_cannot_certify_cohort(self):
        _, error, commands, reads, saved = self.run_probe(corrupt_tail=True)
        self.assertIsNotNone(error)
        self.assertIn('tz_a', str(error))
        self.assertFalse(saved.get('firmware_verified'))
        self.assertTrue(any(count == 2 for _, count in reads))
        self.assertEqual([command[2] for command in commands], ['boot'])

    def test_full_image_cohort_proof_reads_beyond_first_block(self):
        result, error, commands, reads, saved = self.run_probe()
        self.assertIsNone(error)
        self.assertEqual(result['firmware_verified'], ['a'])
        self.assertEqual(len(result['verified_ranges']), len(repair_tool.BOOTLOADERS))
        self.assertEqual(sum(count == 2 for _, count in reads), len(repair_tool.BOOTLOADERS))
        self.assertTrue(saved)
        self.assertEqual([command[2] for command in commands], ['boot'])

    def test_inconsistent_ufs_boot_selection_never_certifies_report(self):
        _, error, commands, _, saved = self.run_probe(boot_lun=2)
        self.assertIsNotNone(error)
        self.assertIn('boot LUN', str(error))
        self.assertFalse(saved.get('firmware_verified'))
        self.assertEqual([command[2] for command in commands], ['boot'])


if __name__ == '__main__':
    unittest.main()
