"""Exercise the live diagnosis and flash control flow against a tiny in-memory UFS."""
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
import hashlib
import json
import struct
import tempfile
import unittest
from unittest.mock import patch

import fogona_factory as factory
import fogona_recover as recovery
import fogona_setup as setup
import fogona_repair as repair
import fogona_slots as slots
from test_fogona_repair_redteam import add_peers, report_fixture, wire_report


class DualSlotTests(unittest.TestCase):
    serial = 'fixture-only'

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.out = Path(tmp.name)
        self.report = report_fixture()
        self.report['storage'] = 'missing-logical'
        self.ownership = 'unclaimed'
        self.variables = {
            **self.report['fastboot'], 'slot-successful:b': 'no', 'slot-unbootable:b': 'yes',
            'product': 'fogona', 'sku': 'XT2413-2', 'ro.carrier': 'retus', 'serialno': self.serial,
            'is-userspace': 'no', 'securestate': 'flashing_unlocked',
            'running-bl-slot': '_a/_a', 'running-boot-lun': '1',
            'partition-size:boot_a': '0x3000', 'partition-size:boot_b': '0x3000',
        }
        self.images = {}
        self.media = {}
        self.writes = []
        self.sessions = 0
        self.on_boot = lambda: None
        for p in self.report['parts']:
            name = p['name']
            p['blocks'] = 3
            if name.endswith('_a') and name != 'boot_a':
                p['attr'] = 0x44
            if name == 'boot_b':
                p['attr'] = 0x80
            if name.endswith('_a'):
                # Two blocks in each payload so a good prefix alone never suffices.
                image = bytes.fromhex(p['head']) + bytes([1 + p['index']]) * 4096
                self.images[name[:-2]] = image
                self.media[name] = image + bytes(4096)
            else:
                self.media[name] = bytes(3 * 4096)
        add_peers(self.report, self.media, 3)
        self.switch_issues = []
        self.api = repair.installer()
        for obj, key, value in [
            (repair, 'factory_images', self.factory_images),
            (repair, 'device_lock', lambda serial: nullcontext()),
            (repair, 'activation_record', lambda serial: self.out / 'activation-record.json'),
            (slots, 'read_map', self.slot_map),
            (slots, 'swap_issues', lambda table: list(self.switch_issues)),
            (recovery, 'BLOCKS', dict.fromkeys(recovery.BLOCKS, 3)),
            (repair, 'locate_diagnostic', lambda session: None),
            (repair, 'usb_read', self.read),
            (repair, 'transport_env', lambda host: {}),
            (repair, 'time', SimpleNamespace(sleep=lambda seconds: None)),
            (repair, 'subprocess', SimpleNamespace(run=self.run_host)),
            (self.api, 'fastboot', self.fastboot),
            (self.api, 'wait_for_bootloader', lambda serial: None),
        ]:
            swap = patch.object(obj, key, value)
            swap.start()
            self.addCleanup(swap.stop)

    def factory_images(self, path, *, include_boot=False):
        return {k: v for k, v in self.images.items() if include_boot or k != 'boot'}

    def slot_map(self, read):
        return {'luns': {'3': {p['name']: dict(blocks=p['blocks'], attr=p['attr'])
                               for p in self.report['parts'] + self.report['extras']}}}

    def run_host(self, args, **kwargs):
        self.assertIn(args[-1] if 'reboot-bootloader' in args else Path(args[1]).name,
                      ('build_backup.py', 'reboot-bootloader'))
        return SimpleNamespace(returncode=0)

    def read(self, host, start, count):
        if start == 0:
            row = f'ownership\t{self.ownership}\n'.encode()
            return row + wire_report(self.report)[:-len(row)]
        name = (self.report['parts'] + self.report['extras'])[(start >> 16) - 1]['name']
        offset = (start & 65535) * 4096
        data = self.media[name][offset:offset + count * 4096]
        self.assertEqual(len(data), count * 4096)
        return data

    def fastboot(self, *args, **kwargs):
        if args == ('devices',):
            return SimpleNamespace(stdout=f'{self.serial}\tfastboot\n')
        self.assertEqual(args[:2], ('-s', self.serial))
        if args[2] == 'getvar':
            return SimpleNamespace(stdout=f'{args[3]}: {self.variables[args[3]]}\n', returncode=0)
        if args[2] == 'boot':
            self.sessions += 1
            self.on_boot()
            return
        self.assertEqual(args[2], 'flash')
        name = args[3]
        self.writes.append(name)
        self.assertIn(name, {f'{part}_b' for part in recovery.COPIED})
        data = Path(args[4]).read_bytes()
        self.assertEqual(data.ljust(len(self.media[name]), b'\0'), self.media[name[:-2] + '_a'])
        self.media[name] = data.ljust(len(self.media[name]), b'\0')
        self.reopen()

    def reopen(self):
        """Motorola clears B's unbootable mark after any accepted B write."""
        self.variables['slot-unbootable:b'] = 'no'
        next(p for p in self.report['parts'] if p['name'] == 'boot_b')['attr'] = recovery.OPEN

    def populate(self, evidence='plan'):
        return factory.populate(self.serial, self.out / evidence, Path('fixture.zip'), apply=True)

    def test_interrupted_stock_resumes_only_missing_images(self):
        self.media['tz_b'] = self.media['tz_a']
        self.assertTrue(self.populate()['readback_verified'])
        expected = {part + '_b' for part in recovery.COPIED} - {'tz_b', 'cmnlib_b', 'cmnlib64_b'}
        self.assertCountEqual(self.writes, expected)
        self.assertTrue(self.populate('second')['readback_verified'])
        self.assertCountEqual(self.writes, expected)

    def test_hidden_last_block_or_a_payload_mismatch_blocks_every_flash(self):
        for name in ('boot_b', 'xbl_b', 'recovery_b', 'boot_a', 'init_boot_a', 'vbmeta_a', 'tz_a'):
            with self.subTest(name=name):
                original = self.media[name]
                i = (8192 if name.endswith('_a') else len(original)) - 1
                self.media[name] = original[:i] + bytes([original[i] ^ 1]) + original[i+1:]
                with self.assertRaises(repair.RepairError):
                    self.populate(name)
                self.assertEqual(self.writes, [])
                self.media[name] = original

    def test_map_change_between_sessions_cancels_factory_write(self):
        def change():
            if self.sessions == 2:
                self.report['storage'] = 'dedicated'
        self.on_boot = change
        with self.assertRaises(repair.RepairError):
            self.populate()
        self.assertEqual(self.writes, [])

    def test_growing_destination_cannot_escape_the_complete_blank_check(self):
        def change():
            if self.sessions == 2:
                part = next(p for p in self.report['parts'] if p['name'] == 'recovery_b')
                part['blocks'] += 1
                self.media['recovery_b'] += bytes(4095) + b'!'
        self.on_boot = change
        with self.assertRaises(repair.RepairError):
            self.populate()
        self.assertEqual(self.writes, [])

    def test_changed_identity_after_first_write_stops_the_batch(self):
        original = self.fastboot

        def change(*args, **kwargs):
            result = original(*args, **kwargs)
            if self.writes:
                self.variables['serialno'] = 'different'
            return result

        with patch.object(self.api, 'fastboot', change), self.assertRaises(self.api.CliError):
            self.populate()
        self.assertEqual(len(self.writes), 1)

    def test_missing_volume_with_prior_claim_or_unreadable_marker(self):
        for owner in ('violet', 'unknown'):
            self.ownership = owner
            with self.subTest(owner=owner), self.assertRaises(repair.RepairError):
                self.populate(owner)
            self.assertEqual(self.writes, [])

    def existing_phone(self):
        self.report['storage'] = 'dedicated'
        self.ownership = 'violet'
        # The stored builds are distinct, each with a valid computed kernel stamp.
        for name in ('boot_a', 'boot_b'):
            header = bytearray(self.images['boot'][:4096])
            struct.pack_into('<I', header, 8, 4096)
            struct.pack_into('<I', header, 20, 1584)
            kernel = bytearray(4096)
            kernel[56:60] = b'ARM\x64'
            kernel[64:72] = b'FGIMAGE1'
            kernel[104:110] = name.encode()
            kernel[72:104] = hashlib.sha256(kernel).digest()
            self.media[name] = bytes(header + kernel) + bytes(4096)

    def test_lost_connection_after_each_write_resumes(self):
        media, variables = dict(self.media), dict(self.variables)
        total = len(factory.populate(self.serial, self.out / 'count', Path('fixture.zip'))['partitions'])
        real = self.fastboot
        for stop in range(1, total + 1):
            with self.subTest(stop=stop):
                self.media, self.variables, self.writes = dict(media), dict(variables), []
                next(p for p in self.report['parts'] if p['name'] == 'boot_b')['attr'] = recovery.CLOSED

                def lost(*args, **kwargs):
                    result = real(*args, **kwargs)
                    if args[2:3] == ('flash',) and len(self.writes) == stop:
                        raise OSError('reply lost')
                    return result
                with patch.object(self.api, 'fastboot', lost), self.assertRaises(repair.RepairError):
                    self.populate(f'lost-{stop}')
                self.assertEqual(len(self.writes), stop)
                self.assertTrue(self.populate(f'resume-{stop}')['readback_verified'])
                self.assertEqual(len(self.writes), total)

    def test_copy_cut_inside_a_partition_is_rewritten(self):
        for name in ('modem_b', 'dsp_b', 'xbl_b', 'recovery_b'):
            with self.subTest(name=name):
                saved = self.media[name]
                self.media[name] = self.media[name[:-2] + '_a'][:4096] + bytes(8192)
                boot = next(p for p in self.report['parts'] if p['name'] == 'boot_b')
                boot['attr'], self.variables['slot-unbootable:b'] = recovery.CLOSED, 'yes'
                with self.assertRaises(repair.RepairError):
                    self.populate('closed-' + name)
                self.assertEqual(self.writes, [])
                self.reopen()
                self.assertIn(name, factory.populate(self.serial, self.out / name, Path('fixture.zip'))['partitions'])
                self.media[name] = saved
        self.media['modem_b'] = self.media['modem_a'][:4096] + bytes(8192)
        self.assertTrue(self.populate('finish')['readback_verified'])

    def test_unknown_modem_or_incomplete_switch_blocks_every_flash(self):
        for name in ('modem_b', 'fsg_b', 'cmnlib_b'):
            original = self.media[name]
            self.media[name] = original[:-1] + b'!'
            with self.subTest(name=name), self.assertRaisesRegex(repair.RepairError, 'Quarantine'):
                self.populate(name)
            self.media[name] = original
        self.switch_issues = ['tz_b lacks the inactive type']
        with self.assertRaisesRegex(repair.RepairError, 'incomplete'):
            self.populate('table')
        self.assertEqual(self.writes, [])

    def test_setup_rejects_undersized_blank_destination_before_flash(self):
        self.existing_phone()
        image = self.media['boot_a']
        for part in recovery.FIRMWARE:
            self.media[part + '_b'] = self.media[part + '_a']
        self.media['boot_b'] = bytes(8192)
        next(p for p in self.report['parts'] if p['name'] == 'boot_b')['blocks'] = 2
        self.variables['partition-size:boot_b'] = '0x2000'
        args = SimpleNamespace(serial=self.serial, firmware=Path('fixture.zip'), step='install-b')
        with self.assertRaises(repair.RepairError):
            setup.boot_step(args, self.out, image, self.fail)
        self.assertEqual(self.writes, [])

    def test_setup_does_not_replay_a_refused_b_activation(self):
        self.existing_phone()
        image = self.media['boot_a'][:8192]
        for part in recovery.COPIED:
            self.media[part + '_b'] = self.media[part + '_a']
        self.media['boot_b'] = bytes(12288)
        args = SimpleNamespace(serial=self.serial, firmware=Path('fixture.zip'), out=self.out,
                               release_bundle=Path('release.vota'), step='install-b',
                               apply=True, boot_passed=True)
        receipt = dict(version=20, image_sha256=hashlib.sha256(image).hexdigest())
        state = dict(serial=self.serial, schema=setup.SCHEMA, firmware=repair.FACTORY_SHA256, release=receipt,
                     next='install-b', history=[])
        setup.checkpoint(self.out / 'setup.json', state)

        def refused(*cmd, **kwargs):
            if cmd[2:3] == ('flash',):
                self.assertEqual(cmd[:4], ('-s', self.serial, 'flash', 'boot_b'))
                self.assertEqual(Path(cmd[4]).read_bytes(), image)
                self.writes.append(cmd[3])
                self.media['boot_b'] = image.ljust(12288, b'\0')
                return SimpleNamespace(stdout='ok')
            if cmd[2:3] == ('set_active',):
                self.assertEqual(cmd, ('-s', self.serial, 'set_active', 'b'))
                self.writes.append('set_active')
                raise self.api.CliError('activation refused')
            return self.fastboot(*cmd, **kwargs)

        with patch.object(self.api, 'fastboot', refused), patch.object(
                factory, 'release_image', return_value=(image, receipt)):
            with self.assertRaises(self.api.CliError):
                setup.run(args)
            self.assertTrue(json.loads((self.out / 'setup.json').read_text())['activating'])
            sessions = self.sessions
            with self.assertRaises(repair.RepairError):
                setup.run(args)
            self.assertEqual(self.sessions, sessions)
            self.assertEqual(self.writes, ['boot_b', 'set_active'])

    def test_wrong_identifiers_stop_before_ram_boot(self):
        for key, wrong in [('sku', 'XT2413-1'), ('ro.carrier', 'vzw'), ('serialno', 'another'),
                           ('product', 'ellis'), ('securestate', 'locked')]:
            with self.subTest(key=key), patch.dict(self.variables, {key: wrong}):
                with self.assertRaises(self.api.CliError):
                    self.populate(key)
                self.assertEqual((self.sessions, self.writes), (0, []))


if __name__ == '__main__':
    unittest.main()
