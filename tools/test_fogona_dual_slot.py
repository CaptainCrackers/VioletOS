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
        boot = next(p for p in self.report['parts'] if p['name'] == 'boot_b')
        boot['attr'] = boot['attr'] and recovery.OPEN  # an unused 0x00 stays 0x00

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

    def test_cut_copy_on_an_unused_b_is_finished_and_foreign_data_refused(self):
        boot = next(p for p in self.report['parts'] if p['name'] == 'boot_b')
        boot['attr'], self.variables['slot-unbootable:b'] = recovery.NEVER, 'no'
        for name in ('modem_b', 'xbl_b'):
            self.media[name] = self.media[name[:-2] + '_a'][:4096] + bytes(8191) + b'!'
            with self.subTest(name=name), self.assertRaises(repair.RepairError):
                self.populate('foreign-' + name)
            self.assertEqual(self.writes, [])
            self.media[name] = self.media[name[:-2] + '_a'][:4096] + bytes(8192)
        self.assertTrue(self.populate('finish')['readback_verified'])
        self.assertEqual(boot['attr'], recovery.NEVER)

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
                               apply=True, boot_passed=True, avbtool=None,
                               accept_first_boot_risk=False)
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

    def test_handoff_on_the_phones_own_firmware(self):
        self.existing_phone()
        for part in recovery.COPIED:
            self.media[part + '_b'] = self.media[part + '_a']
        for p in self.report['parts']:
            if p['name'][:-2] == 'boot':
                p['attr'] = 0x77 if p['name'] == 'boot_a' else 0x73
        self.variables.update({'slot-successful:b': 'yes', 'slot-unbootable:b': 'no'})
        boots = {Path(s): (self.media['boot_' + s][:8192], dict(version=20)) for s in 'ab'}
        evidence = dict(build=repair.JUNE_BUILD)
        # Nothing on this phone equals the ZIP.
        self.images = {k: b'\x7fELFzip'.ljust(8192, b'z') for k in self.images}

        def check(name, avbtool=Path('avbtool.py')):
            return factory.verify_handoff(self.serial, self.out / name, Path('fixture.zip'), Path('a'), Path('b'),
                                          avbtool=avbtool)
        with patch.object(factory, 'release_image', boots.__getitem__), patch.object(
                recovery, 'signatures', lambda *a: evidence), patch.object(recovery, 'require_space'):
            with self.assertRaisesRegex(repair.RepairError, 'unsigned partitions'):
                check('unreviewed')
            digests = {part + '_a': recovery.sha(self.media[part + '_a']) for part in recovery.COPIED}
            swap = patch.object(repair, 'JUNE_FIRMWARE_SHA256', factory.firmware_digest(digests))
            swap.start()
            self.addCleanup(swap.stop)
            receipt = check('good')
            self.assertEqual((receipt['stock_build'], receipt['firmware_sha256']),
                             (repair.JUNE_BUILD, factory.firmware_digest(digests)))
            self.assertNotIn('factory_zip_sha256', receipt)
            with self.assertRaises(repair.RepairError):
                check('zip', None)
            for name in ('tz_b', 'modem_b', 'cmnlib_b', 'init_boot_a', 'boot_a'):
                good = self.media[name]
                self.media[name] = good[:5000] + b'!' + good[5001:]
                with self.subTest(name), self.assertRaisesRegex(repair.RepairError, 'differs'):
                    check('changed-' + name)
                self.media[name] = good
            evidence.update(build='another')
            with self.assertRaisesRegex(repair.RepairError, 'not entirely'):
                check('build')
        self.assertEqual(self.writes, [])

    def test_unopened_b_may_be_closed_by_any_restart_of_the_setup_audit(self):
        self.report['storage'] = 'legacy'
        boot_b = next(p for p in self.report['parts'] if p['name'] == 'boot_b')
        images = {name[:-2]: data for name, data in self.media.items() if name.endswith('_a')}
        real = self.run_host

        def flag(value):
            boot_b['attr'] = value
            self.variables['slot-unbootable:b'] = 'yes' if value == recovery.CLOSED else 'no'

        def audit(name):
            return setup.audit(self.api, self.serial, self.out / name, images, images['boot'],
                               release_size=12288, volume=True, own=True, blank=True)[0]

        def restart(args, **kwargs):
            if 'reboot-bootloader' in args:
                flag(after)
            return real(args, **kwargs)
        for name, start, during, after in (
                ('never', 0, 0, 0), ('closed', 0x80, 0x80, 0x80), ('on-boot', 0, 0x80, 0x80), ('on-return', 0, 0, 0x80)):
            flag(start)
            self.on_boot = lambda: flag(during)
            with self.subTest(name), patch.object(repair.subprocess, 'run', restart):
                state = audit(name)
                self.assertEqual(state, repair.snapshot(self.api, self.serial))
                self.assertEqual(json.loads((self.out / name / 'report.json').read_text())['fastboot'], state)
        self.on_boot = lambda: None
        flag(0)
        after = 0x80
        # Every other reader session still requires an unchanged state.
        with patch.object(repair.subprocess, 'run', restart), self.assertRaisesRegex(repair.RepairError, 'state changed'):
            repair.probe(self.api, self.serial, self.out / 'strict')
        flag(0)
        self.on_boot = lambda: flag(0x80)
        with self.assertRaisesRegex(repair.RepairError, 'disagree'):
            repair.probe(self.api, self.serial, self.out / 'strict-on-boot')
        self.on_boot = lambda: None
        flag(recovery.OPEN)
        with self.assertRaisesRegex(repair.RepairError, 'B was written'):
            audit('open')
        self.assertEqual(self.writes, [])

    def test_blank_ranges_are_never_reported_as_firmware(self):
        ranges = {part + '_b': bytes(12288) for part in recovery.COPIED}
        report = repair.probe(self.api, self.serial, self.out / 'blank', self.images, ranges=ranges, verify_slots=('a',))
        self.assertEqual(report['firmware_verified'], ['a'])
        self.assertLessEqual(set(ranges), set(report['verified_ranges']))

    def test_wrong_identifiers_stop_before_ram_boot(self):
        for key, wrong in [('sku', 'XT2413-1'), ('ro.carrier', 'vzw'), ('serialno', 'another'),
                           ('product', 'ellis'), ('securestate', 'locked')]:
            with self.subTest(key=key), patch.dict(self.variables, {key: wrong}):
                with self.assertRaises(self.api.CliError):
                    self.populate(key)
                self.assertEqual((self.sessions, self.writes), (0, []))


if __name__ == '__main__':
    unittest.main()
