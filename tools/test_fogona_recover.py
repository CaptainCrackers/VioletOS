"""Rebuild B against an in-memory phone with Motorola's real slot-flag behaviour.

Every successful write to a B partition opens boot_b (0x80 to 0x3b). Nothing
here invokes Fastboot or USB.
"""
from contextlib import ExitStack, nullcontext
import hashlib
import json
from pathlib import Path
import struct
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import fogona_recover as recover
import fogona_slots as slots
from fogona_repair import RepairError

SIZE = 3 * 4096


def violet(tag):
    kernel = bytearray(4096)
    kernel[56:60], kernel[64:72], kernel[104:104 + len(tag)] = b'ARM\x64', b'FGIMAGE1', tag
    kernel[72:104] = hashlib.sha256(kernel).digest()
    head = bytearray(4096)
    head[:8] = b'ANDROID!'
    for at, value in ((8, 4096), (20, 1584), (40, 4)):
        struct.pack_into('<I', head, at, value)
    return bytes(head + kernel)


class Fixture(unittest.TestCase):
    serial = 'TESTONLY'
    CliError = RuntimeError

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.new = violet(b'new')
        self.media = {}
        for i, part in enumerate(recover.COPIED):
            self.media[part + '_a'] = bytes([i + 1]) * 8000 + bytes(SIZE - 8000)
            self.media[part + '_b'] = bytes(SIZE)
        for part in ('cmnlib', 'cmnlib64'):
            self.media[part + '_a'] = bytes(SIZE)
        self.media['boot_a'] = violet(b'running').ljust(SIZE, b'\0')
        self.media['boot_b'] = violet(b'ancient').ljust(SIZE, b'\0')
        self.active, self.good_a, self.good_b, self.flag_b = 'a', 'yes', 'no', recover.CLOSED
        self.issues, self.ownership, self.storage, self.log = [], 'violet', 'dedicated', []
        self.partial, self.running = [], ('_b/_b', '2')
        self.fault = lambda name, data: data
        self.authentic = lambda *args: {'fixture': True}
        stack.enter_context(patch.object(recover.os, 'fsync'))  # hundreds of fixture journals
        for target, name, value in [
                (recover.repair, 'installer', lambda: self), (recover.repair, 'probe', self.probe),
                (recover.repair, 'device_lock', lambda _: nullcontext()),
                (recover.repair, 'activation_record', lambda serial: self.root / 'activation-record.json'),
                (recover.repair, 'snapshot', lambda *_: self.state()),
                (recover, 'signatures', lambda *a: self.authentic(*a)),
                (recover, 'approved_image', lambda args: self.new),
                (slots, 'swap_issues', lambda _: list(self.issues)),
                (slots, 'switch_problems', lambda before, after: list(self.partial))]:
            stack.enter_context(patch.object(target, name, value))
        stack.enter_context(patch.dict(recover.BLOCKS, dict.fromkeys(recover.BLOCKS, 3)))

    def state(self):
        return {'current-slot': self.active, 'slot-successful:a': self.good_a, 'slot-successful:b': self.good_b,
                'slot-unbootable:a': 'no', 'slot-unbootable:b': 'yes' if self.flag_b & 0x80 else 'no'}

    def attr(self, name):
        if name == 'boot_a':
            return 0x77 if self.good_a == 'yes' else 0x37
        if name == 'boot_b':
            return self.flag_b | (0x40 if self.good_b == 'yes' else 0)
        return 0x44 if name.endswith('_a') else 0

    def probe(self, api, serial, directory, images=None, ranges=None, backup_names=(), slot_map=False):
        self.log.append('audit')
        directory.mkdir()
        report = dict(serial=serial, boot_lun=1, storage=self.storage, ownership=self.ownership,
                      fastboot=self.state(), parts=[], extras=[], backups={}, slot_map={'luns': {}}, verified_ranges=[])
        for i, name in enumerate(recover.ALL):
            kind = 'extras' if name[:-2] in recover.EXTRAS else 'parts'
            report[kind].append(dict(index=i, name=name, blocks=3, attr=self.attr(name),
                                     head=self.media[name][:4096].hex(), image_head=self.media[name][4096:8192].hex()))
        for name in backup_names:
            path = directory / (name + '.before.bin')
            path.write_bytes(self.media[name])
            report['backups'][name] = dict(path=str(path.resolve()), bytes=SIZE, sha256=recover.sha(self.media[name]),
                                           all_zero=not any(self.media[name]))
        for name, wanted in (ranges or {}).items():
            if self.media[name][:len(wanted)] != wanted:
                raise RepairError('Full image readback differs')
            report['verified_ranges'].append(name)
        return report

    def fastboot(self, flag, serial, command, name, path, timeout):
        self.assertEqual((flag, serial, command), ('-s', self.serial, 'flash'))
        self.assertTrue(name.endswith('_b'), name)
        self.assertEqual(self.active, 'a')
        self.log.append(name)
        data = self.fault(name, Path(path).read_bytes())
        self.media[name] = data + self.media[name][len(data):]
        self.flag_b = recover.OPEN

    def activate_slot_b(self, serial, record):
        record()
        self.log.append('set_active')
        self.active, self.flag_b = 'b', 0x3f

    def running_slot(self, serial):
        return self.running

    def step(self, step, out, reviewed=None, **kwargs):
        args = SimpleNamespace(serial=self.serial, firmware=None, avbtool=None, out=self.root / out, step=step,
                               reviewed=reviewed and self.root / reviewed, accept_first_boot_risk=False, **{})
        vars(args).update(kwargs)
        return getattr(recover, step)(args, self.new)

    def flashed(self):
        return [entry for entry in self.log if entry not in ('audit', 'set_active')]


class RebuildTests(Fixture):
    def full_write(self):
        self.step('plan', 'plan')
        return self.step('write', 'write', 'plan/plan.json')

    def test_plan_never_writes_and_orders_the_new_image_first(self):
        plan = self.step('plan', 'plan')
        self.assertEqual(self.flashed(), [])
        names = [w['partition'] for w in plan['writes']]
        self.assertEqual(names[0], 'boot_b')
        self.assertCountEqual(names[1:], [p + '_b' for p in recover.COPIED if not p.startswith('cmnlib')])
        self.assertEqual(plan['blank_on_both'], ['cmnlib', 'cmnlib64'])

    def test_write_survives_motorola_reopening_b(self):
        before = {n: v for n, v in self.media.items() if n.endswith('_a')}
        self.assertTrue(self.full_write()['readback_verified'])
        self.assertEqual(self.flag_b, recover.OPEN)
        self.assertEqual(self.media['boot_b'], self.new.ljust(SIZE, b'\0'))
        for part in recover.COPIED:
            self.assertEqual(self.media[part + '_b'], self.media[part + '_a'])
        self.assertEqual(before, {n: v for n, v in self.media.items() if n.endswith('_a')})
        self.assertNotIn('set_active', self.log)
        # The old image is proven gone before any firmware arrives.
        self.assertEqual(self.log[self.log.index('boot_b') + 1], 'audit')

    def test_lost_connection_at_every_write_resumes_without_touching_a(self):
        total = len(self.step('plan', 'count')['writes'])
        pristine, flag = dict(self.media), self.flag_b
        for stop in range(total):
            for half in (False, True) if stop in (0, 1, total - 1) else (stop % 2 == 0,):
                with self.subTest(stop=stop, half=half):
                    self.media, self.flag_b, self.log = dict(pristine), flag, []

                    def fault(name, data):
                        if len(self.flashed()) == stop + 1:
                            if half:
                                self.media[name] = data[:4096] + self.media[name][4096:]
                                self.flag_b = recover.OPEN
                            raise OSError('detached')
                        return data
                    self.fault = fault
                    tag = f'{stop}-{half}'
                    self.step('plan', 'p' + tag)
                    with self.assertRaises(OSError):
                        self.step('write', 'w' + tag, f'p{tag}/plan.json')
                    journal = json.loads((self.root / f'w{tag}/writes.json').read_text())
                    self.assertEqual(journal['in_progress'], self.flashed()[-1])
                    self.assertFalse(journal['readback_verified'])
                    self.fault = lambda name, data: data
                    self.step('plan', 'q' + tag)
                    self.assertTrue(self.step('write', 'x' + tag, f'q{tag}/plan.json')['readback_verified'])
                    self.assertEqual({n for n in self.flashed() if n.endswith('_a')}, set())

    def test_healthy_finished_b_has_nothing_to_write(self):
        self.full_write()
        self.assertEqual(self.step('plan', 'again')['writes'], [])
        self.good_b = 'yes'
        with self.assertRaisesRegex(RepairError, 'booted successfully'):
            self.step('plan', 'healthy')

    def test_blockers_empty_the_write_list(self):
        def altered(name, at=5000):
            data = bytearray(self.media[name])
            data[at] ^= 0xff
            self.media[name] = bytes(data)
        for label, change in [
                ('unknown', lambda: altered('tz_b')), ('tail', lambda: altered('modem_b', SIZE - 1)),
                ('running', lambda: altered('boot_a')), ('missing', lambda: self.media.update(abl_a=bytes(SIZE))),
                ('extra', lambda: altered('cmnlib_b')), ('table', lambda: self.issues.append('tz_b lacks type'))]:
            with self.subTest(label):
                saved, issues = dict(self.media), list(self.issues)
                change()
                plan = self.step('plan', label)
                self.assertTrue(plan['blockers'])
                self.assertEqual(plan['writes'], [])
                with self.assertRaisesRegex(RepairError, 'No writes'):
                    self.step('write', label + '-w', label + '/plan.json')
                self.media, self.issues = saved, issues
        self.assertEqual(self.flashed(), [])

    def test_wrong_phone_storage_or_unproven_fallback(self):
        cases = [('ownership', 'unknown'), ('ownership', 'unclaimed'), ('storage', 'legacy'),
                 ('good_a', 'no'), ('active', 'b'), ('flag_b', 0x37)]
        for field, value in cases:
            original = getattr(self, field)
            setattr(self, field, value)
            with self.subTest(field=field, value=value), self.assertRaises((RepairError, StopIteration)):
                self.step('plan', f'{field}-{value}')
            setattr(self, field, original)
        self.assertEqual(self.flashed(), [])

    def test_forged_source_is_refused(self):
        def refuse(*args):
            raise RepairError('A firmware could not be authenticated.')
        self.authentic = refuse
        with self.assertRaisesRegex(RepairError, 'authenticated'):
            self.step('plan', 'forged')

    def test_stale_or_foreign_plan(self):
        self.step('plan', 'plan')
        path = self.root / 'plan/plan.json'
        good = path.read_text()
        path.write_text(json.dumps(dict(json.loads(good), serial='ANOTHER')))
        with self.assertRaisesRegex(RepairError, 'differs'):
            self.step('write', 'foreign', 'plan/plan.json')
        path.write_text(good)
        self.media['boot_a'] = violet(b'updated').ljust(SIZE, b'\0')
        with self.assertRaisesRegex(RepairError, 'differs'):
            self.step('write', 'stale', 'plan/plan.json')
        self.assertEqual(self.flashed(), [])

    def test_silent_write_damage_is_caught_before_activation(self):
        for name in ('boot_b', 'xbl_b', 'recovery_b'):
            with self.subTest(name):
                self.setUp()
                self.fault = lambda n, data: data[:-1] + b'!' if n == name else data
                self.step('plan', 'plan')
                with self.assertRaises(RepairError):
                    self.step('write', 'write', 'plan/plan.json')
                if name == 'boot_b':
                    self.assertEqual(self.flashed(), ['boot_b'])

    def test_slot_change_during_the_batch_stops_it(self):
        def fault(name, data):
            if name == 'tz_b':
                self.good_a = 'no'
            return data
        self.fault = fault
        self.step('plan', 'plan')
        with self.assertRaisesRegex(RepairError, 'Unexpected phone state'):
            self.step('write', 'write', 'plan/plan.json')
        self.assertEqual(self.flashed()[-1], 'tz_b')

    def test_activation_needs_the_decision_and_happens_once(self):
        self.full_write()
        with self.assertRaisesRegex(RepairError, 'owner'):
            self.step('activate', 'no', 'write/after.json')
        with self.assertRaisesRegex(RepairError, 'completed'):
            self.step('activate', 'early', 'plan/plan.json', accept_first_boot_risk=True)

        def lost(serial, record):
            record()
            self.log.append('set_active')
            raise OSError('reply lost')
        with patch.object(self, 'activate_slot_b', lost), self.assertRaises(OSError):
            self.step('activate', 'one', 'write/after.json', accept_first_boot_risk=True)
        with self.assertRaisesRegex(RepairError, 'already attempted'):
            self.step('activate', 'two', 'write/after.json', accept_first_boot_risk=True)
        self.assertEqual(self.log.count('set_active'), 1)

    def test_activation_proof_cannot_be_copied_or_replaced(self):
        self.full_write()
        self.step('plan', 'fresh')
        with self.assertRaisesRegex(RepairError, 'own directory'):
            self.step('activate', 'plan-as-proof', 'fresh/plan.json', accept_first_boot_risk=True)
        def lost(serial, record):
            record()
            raise OSError('reply lost')
        (self.root / 'copy').mkdir()
        (self.root / 'copy/after.json').write_bytes((self.root / 'write/after.json').read_bytes())
        with self.assertRaisesRegex(RepairError, 'own directory'):
            self.step('activate', 'copied', 'copy/after.json', accept_first_boot_risk=True)
        with patch.object(self, 'activate_slot_b', lost), self.assertRaises(OSError):
            self.step('activate', 'one', 'write/after.json', accept_first_boot_risk=True)
        # A later verified write must not reset the once-only rule.
        self.step('plan', 'later')
        with self.assertRaisesRegex(RepairError, 'already attempted'):
            self.step('write', 'later-write', 'later/plan.json')
        (self.root / 'copy/writes.json').write_bytes((self.root / 'write/writes.json').read_bytes())
        with self.assertRaisesRegex(RepairError, 'already attempted'):
            self.step('activate', 'again', 'copy/after.json', accept_first_boot_risk=True)

    def test_partial_switch_is_never_reported_as_activated(self):
        self.full_write()
        self.partial = ['tz types were not swapped']
        with self.assertRaisesRegex(RepairError, 'not verified.*tz types'):
            self.step('activate', 'partial', 'write/after.json', accept_first_boot_risk=True)
        self.assertFalse((self.root / 'partial/activated.json').exists())
        with self.assertRaisesRegex(RepairError, 'already attempted'):
            self.step('activate', 'again', 'write/after.json', accept_first_boot_risk=True)
        self.partial = []
        self.assertEqual(self.step('verify', 'proof', 'write/after.json')['current-slot'], 'b')
        self.running = ('_a/_b', '1')
        with self.assertRaisesRegex(RepairError, 'own bootloader'):
            self.step('verify', 'mixed', 'write/after.json')
        self.assertEqual(self.log.count('set_active'), 1)

    def test_proof_needs_a_recorded_activation(self):
        self.full_write()
        with self.assertRaisesRegex(RepairError, 'recorded activation'):
            self.step('verify', 'early', 'write/after.json')

    def test_check_before_the_command_does_not_use_the_attempt(self):
        self.full_write()
        with patch.object(self, 'activate_slot_b', side_effect=OSError('getvar timed out')), self.assertRaises(OSError):
            self.step('activate', 'early', 'write/after.json', accept_first_boot_risk=True)
        self.assertEqual(self.step('activate', 'retry', 'write/after.json', accept_first_boot_risk=True)['current-slot'], 'b')

    def test_failed_verification_leaves_no_proof(self):
        def fault(name, data):
            if name == 'tz_b':
                self.media['boot_a'] = self.media['boot_a'][:-1] + b'!'
            return data
        self.fault = fault
        self.step('plan', 'plan')
        with self.assertRaisesRegex(RepairError, 'Post-write'):
            self.step('write', 'write', 'plan/plan.json')
        self.assertFalse((self.root / 'write/after.json').exists())

    def test_no_attempt_is_recorded_before_the_command(self):
        self.full_write()
        with patch.object(recover.repair, 'snapshot', side_effect=OSError('cable moved')), self.assertRaises(OSError):
            self.step('activate', 'moved', 'write/after.json', accept_first_boot_risk=True)
        self.assertEqual(self.step('activate', 'retry', 'write/after.json', accept_first_boot_risk=True)['current-slot'], 'b')

    def test_b_fails_both_switch_checks_until_the_last_write(self):
        self.full_write()
        self.assertEqual(self.flashed()[0], 'boot_b')
        self.assertEqual(self.flashed()[-1], 'abl_b')

    def test_matching_boot_on_a_closed_b_is_reopened_first(self):
        # The image landed but the connection died before Motorola cleared the flag.
        self.media['boot_b'] = self.new.ljust(SIZE, b'\0')
        self.assertEqual(self.step('plan', 'plan')['writes'][0]['partition'], 'boot_b')
        self.step('write', 'write', 'plan/plan.json')
        self.assertEqual(self.flashed()[0], 'boot_b')

    def test_activation_rechecks_every_byte(self):
        self.full_write()
        self.media['hyp_b'] = bytes(SIZE)
        with self.assertRaisesRegex(RepairError, 'changed'):
            self.step('activate', 'bad', 'write/after.json', accept_first_boot_risk=True)
        self.media['hyp_b'] = self.media['hyp_a']
        self.assertEqual(self.step('activate', 'good', 'write/after.json', accept_first_boot_risk=True)['current-slot'], 'b')


class SourceAuthentication(unittest.TestCase):
    def run_signatures(self, tail=b'', avbtool=None):
        with tempfile.TemporaryDirectory() as folder, patch.dict(recover.BLOCKS, dict.fromkeys(recover.BLOCKS, 3)):
            folder = Path(folder)
            images = {part: bytes([i + 1]) * 5000 for i, part in enumerate(recover.FIRMWARE)}
            report = dict(serial='TESTONLY', parts=[], backups={})
            for part, image in images.items():
                data = (image + tail).ljust(SIZE, b'\0')
                path = folder / (part + '_a.before.bin')
                path.write_bytes(data)
                report['parts'].append(dict(name=part + '_a', blocks=3, head=data[:4096].hex()))
                report['backups'][part + '_a'] = dict(path=str(path.resolve()), bytes=SIZE, sha256=recover.sha(data))
            with patch.object(recover.repair, 'factory_images', lambda _: images):
                return recover.signatures(folder, report, 'fixture.zip', avbtool)

    def test_exact_pinned_release_needs_no_other_evidence(self):
        self.assertEqual(self.run_signatures(), {'pinned_release': recover.repair.FACTORY_SHA256})

    def test_anything_else_needs_the_exact_verifier(self):
        with self.assertRaisesRegex(RepairError, 'avbtool'):
            self.run_signatures(b'x')
        with self.assertRaisesRegex(RepairError, 'Unexpected avbtool'):
            self.run_signatures(b'x', __file__)

    def test_low_disk_space_stops_before_the_phone_is_used(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(
                recover.shutil, 'disk_usage', lambda _: SimpleNamespace(free=2 << 30)):
            recover.require_space(folder)
            with self.assertRaisesRegex(RepairError, 'GiB free'):
                recover.require_space(folder, writing=True)


if __name__ == '__main__':
    unittest.main()
