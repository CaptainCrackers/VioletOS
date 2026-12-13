"""Exercise the operator CLI from stock to readback without a physical phone."""
import contextlib
import copy
import io
from pathlib import Path
import json
import sys
import tempfile
import unittest
from unittest.mock import patch

import fogona_factory as factory
import fogona_repair as repair
import test_fogona_factory as fixtures
from test_fogona_repair_redteam import report_fixture


class Setup(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.out = self.base / 'evidence'
        self.api = repair.installer()
        self.images, self.report = fixtures.BlankFactorySetup().fixture()
        headers = {p['name']: p['head'] for p in report_fixture()['parts']}
        for p in self.report['parts']:
            if p['name'].endswith('_a') and p['name'] != 'boot_a':
                p['head'] = headers[p['name']]
                self.images[p['name'][:-2]] = bytes.fromhex(p['head'])
        self.report.update(storage='error', storage_detail='missing-logical', serial='fixture',
                           ownership='unclaimed')
        self.state = self.report['fastboot']
        self.media = {p['name']: bytes.fromhex(p['head']) + bytes(4096) for p in self.report['parts']}
        self.images['boot'] = self.media['boot_a']
        self.release, self.image, public = fixtures.FactoryHandoff().bundle_fixture(self.base)
        self.events = []
        self.reject = False
        self.capacity = 8192
        import ota_bundle
        for obj, key, value in (
            (ota_bundle.sign, 'public_point', lambda _: public),
            (repair, 'factory_images', lambda path, include_boot=False:
             {k: v for k, v in self.images.items() if include_boot or k != 'boot'}),
            (repair, 'device_lock', lambda serial: contextlib.nullcontext()),
            (repair, 'probe', self.probe),
            (repair, 'snapshot', lambda *a: dict(self.state)),
            (self.api, 'partition_size', lambda *a: self.capacity),
            (self.api, 'flash_partition', self.flash),
            (self.api, 'fastboot', self.fastboot),
            (self.api, 'activate_slot_b', self.activate),
        ):
            swap = patch.object(obj, key, value)
            swap.start()
            self.addCleanup(swap.stop)

    def probe(self, api, serial, out, images, *, ranges=None, verify_slots=(), blank_b=False):
        self.assertEqual(serial, 'fixture')
        out.mkdir(parents=True)
        result = copy.deepcopy(self.report)
        for p in result['parts']:
            data = self.media[p['name']]
            p.update(head=data[:4096].hex(), image_head=data[4096:].hex())
        expected = dict(ranges or {})
        if blank_b:
            expected['boot_b'] = bytes(8192)
        for name, data in expected.items():
            if not self.media[name].startswith(data):
                raise repair.RepairError('Readback differs for ' + name)
        result['verified_ranges'] = list(expected)
        result['firmware_verified'] = [s for s in 'ab' if all(
            self.media[p + '_' + s].startswith(self.images[p]) for p in repair.BOOTLOADERS)]
        (out / 'report.json').write_text(json.dumps(result))
        return result

    def flash(self, serial, name, path):
        self.assertEqual(serial, 'fixture')
        self.events.append(name)
        self.media[name] = Path(path).read_bytes().ljust(8192, b'\0')

    def activate(self, serial):
        self.events.append('select-b')
        if self.reject:
            raise self.api.CliError('activation refused')
        self.state.update({'current-slot': 'b', 'slot-unbootable:b': 'no'})

    def fastboot(self, *cmd, **kwargs):
        self.assertEqual(cmd[:2], ('-s', 'fixture'))
        if cmd[2] == 'flash':
            self.flash(cmd[1], *cmd[3:])
        else:
            self.assertIn(cmd[2], ('boot', 'reboot'))
            self.events.append(cmd[2])

    def cli(self, *flags, ok=True, serial='fixture'):
        argv = ['violet-moto', 'setup', '--serial', serial, '--out', str(self.out),
                '--firmware', 'fixture.zip', '--release-bundle', str(self.release), *flags]
        output = io.StringIO()
        with patch.object(sys, 'argv', argv), contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            status = self.api.main()
        self.assertEqual(status, 0 if ok else 1, output.getvalue())
        return output.getvalue()

    def to_trial(self):
        self.cli()
        self.assertEqual(self.events, [])
        self.cli('--step', 'populate', '--apply')
        self.assertEqual(len(self.events), 18)
        self.assertTrue(all(name.endswith('_b') and name != 'boot_b' for name in self.events))
        headers = {p['name']: p['head'] for p in report_fixture()['parts']}
        for p in self.report['parts']:
            if p['name'].endswith('_a') and p['name'] != 'boot_a':
                p['head'] = headers[p['name']]
                self.images[p['name'][:-2]] = bytes.fromhex(p['head'])
        self.report.update(storage='legacy')
        self.cli('--step', 'check-volume')
        headers = {p['name']: p['head'] for p in report_fixture()['parts']}
        for p in self.report['parts']:
            if p['name'].endswith('_a') and p['name'] != 'boot_a':
                p['head'] = headers[p['name']]
                self.images[p['name'][:-2]] = bytes.fromhex(p['head'])
        self.report.update(storage='dedicated', ownership='violet')
        self.cli('--step', 'trial')

    def to_b(self):
        self.to_trial()
        self.cli('--step', 'install-a', '--apply', '--boot-passed')
        self.cli('--step', 'restart-a', '--boot-passed')

    def test_stored_boot_order_and_final_hold(self):
        self.to_b()
        self.cli('--step', 'install-b', '--apply', '--boot-passed')
        self.cli('--step', 'restart-b', '--boot-passed', ok=False)
        self.state['slot-successful:b'] = 'yes'
        self.cli('--step', 'restart-b', '--boot-passed')
        self.assertEqual(self.events[18:], ['boot', 'boot_a', 'reboot', 'reboot', 'boot_b',
                                            'select-b', 'reboot', 'reboot'])
        self.state['current-slot'] = 'a'
        self.assertIn('fallback', self.cli('--step', 'check', '--boot-passed', ok=False))
        self.state['current-slot'] = 'b'
        self.assertIn('HOLD', self.cli('--step', 'check', '--boot-passed'))
        self.assertIn('HOLD', self.cli())
        self.assertEqual(len(list(self.out.glob('check-*/handoff.json'))), 1)

    def test_rejected_activation_is_never_reissued(self):
        self.to_b()
        self.reject = True
        for _ in range(2):
            self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False)
        self.assertEqual(self.events.count('select-b'), 1)
        self.assertEqual(self.events[-1], 'select-b')

    def test_setup_resume_is_bound_to_serial_and_step(self):
        self.cli('--apply', ok=False)
        self.cli()
        self.cli(serial='wrong', ok=False)
        self.cli('--step', 'install-a', '--apply', '--boot-passed', ok=False)
        self.cli('--step', 'populate', ok=False)
        self.assertIn('populate', self.cli())
        self.assertEqual(self.events, [])

    def test_blank_peer_rechecked_before_install(self):
        self.to_b()
        self.media['boot_b'] = bytes(8191) + b'?'
        self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False)
        self.assertNotIn('boot_b', self.events)
        self.assertNotIn('select-b', self.events)

    def test_failed_a_mark_prevents_b_install(self):
        self.to_b()
        self.state['slot-successful:a'] = 'no'
        self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False)
        self.assertNotIn('boot_b', self.events)

    def test_prior_claim_and_changed_stock_block_android_replacement(self):
        self.to_trial()
        self.cli('--step', 'install-a', '--apply', ok=False)
        self.report['ownership'] = 'unknown'
        self.cli('--step', 'install-a', '--apply', '--boot-passed', ok=False)
        self.report['ownership'] = 'violet'
        self.media['boot_a'] = self.media['boot_a'][:-1] + b'?'
        self.cli('--step', 'install-a', '--apply', '--boot-passed', ok=False)
        self.assertNotIn('boot_a', self.events)

    def test_capacity_mismatch_blocks_population(self):
        self.capacity = 4096
        self.cli(ok=False)
        self.assertFalse(self.events)

    def test_separate_ramdisk_is_incompatible_with_stock_init_boot(self):
        with patch.object(factory, 'release_image', return_value=(bytes(12) + b'\x01', {})):
            self.assertIn('ramdisk', self.cli(ok=False))
        self.assertFalse(self.events)


if __name__ == '__main__':
    unittest.main()
