"""Synthetic on-disk partitions. Never invoke Fastboot or a USB reader."""
from contextlib import ExitStack, nullcontext
import hashlib
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

import fogona_recover as recovery
from fogona_recover import RepairError


class RecoveryFixture(unittest.TestCase):
    serial = 'TESTONLY'

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.images = {part: bytes([i + 1]) * 4750 for i, part in enumerate(recovery.FIRMWARE)}
        kernel = bytearray(4096)
        kernel[56:60] = b'ARM\x64'
        kernel[64:72] = b'FGIMAGE1'
        kernel[72:104] = hashlib.sha256(kernel).digest()
        head = bytearray(4096)
        head[:8] = b'ANDROID!'
        struct.pack_into('<I', head, 8, len(kernel))
        struct.pack_into('<I', head, 20, 1584)
        struct.pack_into('<I', head, 40, 4)
        self.data = {name: (bytes(head + kernel) if name.startswith('boot_') else
                           self.images[name[:-2]].ljust(8192, b'\0') if name.endswith('_a')
                           else bytes(8192)) for name in recovery.NAMES}
        self.state = {'current-slot': 'a', 'slot-successful:a': 'yes', 'slot-successful:b': 'no',
                      'slot-unbootable:a': 'no', 'slot-unbootable:b': 'yes'}
        self.writes = []
        stack.enter_context(patch.dict(recovery.BLOCKS, dict.fromkeys(recovery.BLOCKS, 2)))
        for name, value in [('installer', lambda: self), ('probe', self.probe),
                            ('device_lock', lambda _: nullcontext()), ('factory_images', lambda _: self.images),
                            ('snapshot', lambda *_: self.state.copy())]:
            stack.enter_context(patch.object(recovery.repair, name, value))

    def probe(self, api, serial, directory, images, backup_names):
        directory.mkdir()
        report = dict(serial=serial, boot_lun=1, storage='dedicated', ownership='violet', fastboot=self.state.copy(),
                      parts=[], backups={})
        for index, name in enumerate(backup_names):
            data = self.data[name]
            path = directory / (name + '.before.bin')
            path.write_bytes(data)
            attr = {'boot_a': 119, 'boot_b': 128}.get(name, 68 if name.endswith('_a') else 0)
            report['parts'].append(dict(index=index, name=name, blocks=2, attr=attr,
                                        head=data[:4096].hex(), image_head=data[4096:].hex()))
            report['backups'][name] = dict(path=str(path.resolve()), bytes=len(data),
                                          sha256=recovery.sha(data))
        return report

    def fastboot(self, selector, serial, command, name, path, timeout):
        self.assertEqual((selector, serial, command), ('-s', self.serial, 'flash'))
        self.assertIn(name, {p + '_b' for p in recovery.FIRMWARE})
        self.assertEqual(self.data[name], bytes(8192))
        self.writes.append(name)
        self.data[name] = Path(path).read_bytes().ljust(8192, b'\0')

    def run_recovery(self, folder='plan', apply=None):
        return recovery.recover(self.serial, self.root / folder, 'pinned.zip', apply)

    def apply(self):
        return self.run_recovery('apply', self.root / 'plan/plan.json')


class RecoveryTests(RecoveryFixture):
    def test_repair_and_verified_skip(self):
        self.data['abl_b'] = self.data['abl_a']
        plan = self.run_recovery()
        self.assertEqual(len(plan['partitions']), 17)
        self.assertNotIn('abl_b', plan['partitions'])
        self.assertFalse(self.writes)
        self.assertTrue(self.apply()['readback_verified'])
        self.assertEqual(plan['partitions'], self.writes)
        self.assertEqual(self.run_recovery('again')['partitions'], [])

    def test_nonblank_tail_mismatched_a_and_ramdisk(self):
        self.data['abl_b'] = bytes(8191) + b'x'
        self.data['tz_a'] = self.data['tz_a'][:4749] + b'x' + bytes(3442)
        self.data['boot_b'] = self.data['boot_b'][:12] + b'x' + self.data['boot_b'][13:]
        with self.assertRaisesRegex(RepairError, 'tz_a.*abl_b.*boot_b'):
            self.run_recovery()
        self.assertFalse(self.writes)

    def test_stale_plan(self):
        self.run_recovery()
        self.data['rpm_b'] = self.data['rpm_a']
        with self.assertRaisesRegex(RepairError, 'differs'):
            self.apply()
        self.assertFalse(self.writes)

    def test_ownership_unknown_or_wrong_mode_stops_before_write(self):
        self.run_recovery()
        for field, value in [('ownership', 'unknown'), ('ownership', 'unclaimed'),
                             ('storage', 'legacy'), ('boot_lun', 2), ('serial', 'another')]:
            def altered(*args, **kwargs):
                return dict(self.probe(*args, **kwargs), **{field: value})
            with self.subTest(field=field, value=value), patch.object(recovery.repair, 'probe', altered):
                with self.assertRaises(RepairError):
                    self.run_recovery(f'{field}-{value}', self.root / 'plan/plan.json')
        self.assertFalse(self.writes)

    def test_healthy_peer_cannot_receive_repair(self):
        self.state.update({'slot-successful:b': 'yes', 'slot-unbootable:b': 'no'})
        with self.assertRaises(RepairError):
            self.run_recovery()
        self.assertFalse(self.writes)

    def test_nonzero_padding_after_matching_payload_is_preserved(self):
        self.data['tz_b'] = self.data['tz_a'][:-1] + b'x'
        with self.assertRaisesRegex(RepairError, 'tz_b'):
            self.run_recovery()
        self.assertFalse(self.writes)

    def test_bad_backup(self):
        def broken(*args, **kwargs):
            report = self.probe(*args, **kwargs)
            Path(report['backups']['boot_b']['path']).write_bytes(bytes(8192))
            return report
        with patch.object(recovery.repair, 'probe', broken), self.assertRaisesRegex(RepairError, 'verification'):
            self.run_recovery()

    def test_interrupted_flash_stops_and_replans(self):
        self.run_recovery()
        flash = self.fastboot
        def interrupt(*args, **kwargs):
            if self.writes:
                raise OSError('detached')
            flash(*args, **kwargs)
        with patch.object(self, 'fastboot', interrupt), self.assertRaises(OSError):
            self.apply()
        self.assertEqual(len(self.writes), 1)
        self.assertNotIn(self.writes[0], self.run_recovery('resume')['partitions'])

    def test_damaged_readback(self):
        self.run_recovery()
        with patch.object(self, 'fastboot'), self.assertRaisesRegex(RepairError, 'Post-write'):
            self.apply()


if __name__ == '__main__':
    unittest.main()
