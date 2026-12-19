"""Rebuild B against an in-memory phone with Motorola's real slot-flag behaviour.

Every successful write to a B partition opens boot_b (0x80, or 0x00 when new, to 0x3b). Nothing
here invokes Fastboot or USB.
"""
from contextlib import ExitStack, nullcontext
import hashlib
import json
from pathlib import Path
import struct
import sys
import tempfile
from types import ModuleType, SimpleNamespace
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
        self.partial, self.running, self.opens = [], ('_b/_b', '2'), True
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
        if self.opens and self.flag_b != recover.NEVER:  # an unused 0x00 stayed 0x00 on a real phone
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

    def test_retained_retry_bits_require_exact_legacy_layout(self):
        self.flag_b = recover.CLOSED_RETRIES
        self.assertFalse(self.step('plan', 'wrong-build')['writes'])
        self.authentic = lambda *args: {'build': recover.repair.FEB_BUILD}
        self.assertFalse(self.step('plan', 'other-image')['writes'])
        self.media['boot_a'] = self.new.ljust(SIZE, b'\0')
        self.media['tz_b'] = self.media['tz_a']
        self.assertFalse(self.step('plan', 'nonblank')['writes'])
        self.media['tz_b'] = bytes(SIZE)
        with patch.dict(self.media, boot_b=bytes(SIZE)):
            self.assertFalse(self.step('plan', 'empty')['writes'])
        self.assertTrue(self.full_write()['readback_verified'])
        self.assertEqual(self.flashed()[0], 'boot_b')
        self.assertEqual(self.active, 'a')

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
        old = dict(self.media)
        new = dict(old, boot_b=bytes(SIZE))
        # A cut can come before the write, inside it, or inside it before B is marked open.
        cuts = [(old, recover.CLOSED, stop, half) for stop in range(total)
                for half in ((False, True) if stop in (0, 1, total - 1) else (stop % 2 == 0,))]
        cuts += [(media, flag, 0, 'unmarked') for media, flag in (
            (old, recover.CLOSED), (new, recover.CLOSED), (new, recover.NEVER))]
        cuts += [(new, recover.NEVER, stop, half) for stop in (0, 1, total - 1) for half in (False, True)]
        for case, (pristine, flag, stop, half) in enumerate(cuts):
            with self.subTest(flag=flag, stop=stop, half=half):
                self.media, self.flag_b, self.log = dict(pristine), flag, []

                def fault(name, data):
                    if len(self.flashed()) == stop + 1:
                        if half:
                            self.media[name] = data[:4096] + self.media[name][4096:]
                            self.flag_b = flag if half == 'unmarked' or flag == recover.NEVER else recover.OPEN
                        raise OSError('detached')
                    return data
                self.fault = fault
                tag = str(case)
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

    def test_unused_b_accepts_only_our_own_writes(self):
        self.flag_b, self.media['boot_b'] = recover.NEVER, bytes(SIZE)
        blank = dict(self.media)
        for name, data in (('boot_b', violet(b'ancient').ljust(SIZE, b'\0')), ('modem_b', self.media['modem_a']),
                           ('tz_b', self.media['tz_a'][:4096] + bytes(SIZE - 4096))):
            self.media[name] = data
            with self.subTest(name):
                self.assertIn('B holds data without the approved image', self.step('plan', name)['blockers'])
            self.media = dict(blank)
        # The flag never changes. The approved image alone lets a stopped fill continue without it.
        self.media['boot_b'] = self.new.ljust(SIZE, b'\0')
        self.media['tz_b'] = self.media['tz_a'][:4096] + bytes(SIZE - 4096)
        names = [w['partition'] for w in self.step('plan', 'resumed')['writes']]
        self.assertNotIn('boot_b', names)
        self.assertEqual((names[-1], len(names)), ('abl_b', 23))
        self.media['tz_b'] = b'?' * SIZE
        self.assertIn('tz_b has unknown nonblank contents', self.step('plan', 'foreign')['blockers'])
        self.media = dict(blank)
        self.step('plan', 'plan')
        self.assertTrue(self.step('write', 'write', 'plan/plan.json')['readback_verified'])
        self.assertEqual(self.flag_b, recover.NEVER)
        self.assertEqual(self.step('activate', 'go', 'write/after.json', accept_first_boot_risk=True)['current-slot'], 'b')

    def test_unused_b_marked_unbootable_during_the_fill_can_finish(self):
        self.flag_b, self.media['boot_b'] = recover.NEVER, bytes(SIZE)
        self.full_write()
        filled = dict(self.media)
        for cut in (False, True):
            with self.subTest(cut=cut):
                self.active, self.media, self.flag_b, self.log = 'a', dict(filled), recover.CLOSED, []
                if cut:
                    self.media['tz_b'] = self.media['tz_a'][:4096] + bytes(SIZE - 4096)
                self.step('plan', f'plan-{cut}')
                self.assertTrue(self.step('write', f'write-{cut}', f'plan-{cut}/plan.json')['readback_verified'])
                self.assertEqual(self.flashed(), ['boot_b', 'tz_b'] if cut else ['boot_b'])
                self.assertEqual(self.flag_b, recover.OPEN)
        self.step('activate', 'go', 'write-True/after.json', accept_first_boot_risk=True)

    def test_unbootable_b_must_still_be_opened_by_its_first_write(self):
        self.opens = False
        self.step('plan', 'plan')
        with self.assertRaisesRegex(RepairError, 'did not open B|not reopened'):
            self.step('write', 'write', 'plan/plan.json')
        self.assertEqual(self.flashed(), ['boot_b'])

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
        audits = self.log.count('audit')
        for step, reviewed in (('plan', None), ('write', 'plan/plan.json')):
            with self.assertRaisesRegex(RepairError, 'already attempted'):
                self.step(step, 'later-' + step, reviewed)
        # Not even a RAM boot is safe while a switch may be half done.
        self.assertEqual(self.log.count('audit'), audits)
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
    def run_signatures(self, tail=b'', avbtool=None, stock=False):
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
                return recover.signatures(folder, report, 'fixture.zip', avbtool, stock)

    def test_exact_pinned_release_needs_no_other_evidence(self):
        self.assertEqual(self.run_signatures(), {'pinned_release': recover.repair.FACTORY_SHA256})

    def test_anything_else_needs_the_exact_verifier(self):
        with self.assertRaisesRegex(RepairError, 'avbtool'):
            self.run_signatures(b'x')
        with self.assertRaisesRegex(RepairError, 'Unexpected avbtool'):
            self.run_signatures(b'x', __file__)

    def test_february_bootloader_digest_is_required_even_after_signature_checks(self):
        def analyze(*args):
            return dict(slot_a=dict(rollback_indices=[1, 1], payloads={}), build=recover.repair.FEB_BUILD)

        def verify(data, reference, directory, build):
            self.assertEqual(build, recover.repair.FEB_BUILD)
            return dict(verified_signatures=['oem'], historical_chain={'oem': 'verified'})

        readers = dict(fogona_mbn_evidence=SimpleNamespace(verify=verify),
                       fogona_avb_evidence=SimpleNamespace(analyze=analyze))
        with tempfile.TemporaryDirectory() as folder, patch.dict(sys.modules), patch.object(
                recover, 'importlib', SimpleNamespace(import_module=readers.__getitem__, reload=lambda m: m)):
            tool = Path(folder) / 'avbtool.py'
            tool.write_bytes(b'pass')
            expected = recover.sha(b''.join((bytes([i + 1]) * 5000 + b'x').ljust(SIZE, b'\0')
                                            for i in range(len(recover.repair.BOOTLOADERS))))
            with patch.object(recover, 'AVBTOOL_SHA256', recover.sha(b'pass')), patch.object(
                    recover, 'FEB_BOOTLOADERS', expected):
                proof = self.run_signatures(b'x', tool)
                self.assertEqual(set(proof['historical_chains']), set(recover.repair.BOOTLOADERS))
                with self.assertRaisesRegex(RepairError, 'February'):
                    self.run_signatures(b'y', tool)
                with self.assertRaisesRegex(RepairError, 'stock'):
                    self.run_signatures(b'x', tool, True)

    def test_stock_boot_check_reaches_the_avb_reader(self):
        asked = []

        def analyze(directory, serial, firmware, stock):
            asked.append(stock)
            if stock:
                raise ValueError('boot differs from signed hash')
            return dict(slot_a=dict(rollback_indices=[1, 1], payloads={}), build=recover.repair.JUNE_BUILD)
        readers = dict(fogona_mbn_evidence=SimpleNamespace(verify=lambda *a: dict(verified_signatures=['oem'])),
                       fogona_avb_evidence=SimpleNamespace(analyze=analyze))
        with tempfile.TemporaryDirectory() as folder, patch.dict(sys.modules), patch.object(
                recover, 'importlib', SimpleNamespace(import_module=readers.__getitem__, reload=lambda m: m)):
            tool = Path(folder) / 'avbtool.py'
            tool.write_bytes(b'pass')
            with patch.object(recover, 'AVBTOOL_SHA256', recover.sha(b'pass')):
                self.assertEqual(self.run_signatures(b'x', tool)['build'], recover.repair.JUNE_BUILD)
                with self.assertRaisesRegex(RepairError, 'boot differs'):
                    self.run_signatures(b'x', tool, True)
        self.assertEqual(asked, [False, True])

    def test_low_disk_space_stops_before_the_phone_is_used(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(
                recover.shutil, 'disk_usage', lambda _: SimpleNamespace(free=2 << 30)):
            recover.require_space(folder)
            with self.assertRaisesRegex(RepairError, 'GiB free'):
                recover.require_space(folder, writing=True)


class SignedBuild(unittest.TestCase):
    """The real AVB rules over a small model of avbtool's records, with real hashes."""

    def setUp(self):
        class Record:
            def __init__(self, **fields):
                vars(self).update(fields)

            def encode(self):
                return repr((type(self).__name__, sorted(vars(self).items()))).encode() + b'\n'

        class Words(Record):
            def __init__(self, raw=None, **fields):
                names = type(self).names
                super().__init__(**(fields or dict(zip(names, struct.unpack_from(f'<{len(names)}Q', raw)))))

            def encode(self):
                values = [getattr(self, name) for name in type(self).names]
                return struct.pack(f'<{len(values)}Q', *values).ljust(type(self).size, b'\0')
        self.avb = ModuleType('avbtool')
        for name in ('Hash', 'Hashtree', 'Property', 'ChainPartition'):
            setattr(self.avb, f'Avb{name}Descriptor', type(name, (Record,), {}))
        self.avb.AvbFooter = type('Footer', (Words,), dict(
            names=('original_image_size', 'vbmeta_offset', 'vbmeta_size'), size=64))
        self.avb.AvbVBMetaHeader = type('Header', (Words,), dict(
            names=('flags', 'algorithm_type', 'authentication_data_block_size', 'descriptors_offset',
                   'descriptors_size', 'auxiliary_data_block_size'), size=256))
        self.records = {}
        self.avb.parse_descriptors = lambda raw: [self.records[line] for line in raw.split(b'\n') if line]
        modules = patch.dict(sys.modules, avbtool=self.avb)
        modules.start()
        self.addCleanup(modules.stop)
        sys.modules.pop('fogona_avb_evidence', None)
        import fogona_avb_evidence
        self.evidence = fogona_avb_evidence
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.repeated = []
        self.names = dict(fogona_avb_evidence.JUNE)
        self.names['vbmeta', 'com.android.build.product.fingerprint'] = b'another name, also in the real build'

    def phone(self, change=lambda images: None):
        images, top = {}, []
        for part in sorted(self.evidence.PAYLOADS | {'boot'}):
            payload = part.encode() * 1000
            record = self.avb.AvbHashDescriptor(
                partition_name=part, image_size=len(payload), salt=b'salt', hash_algorithm='sha256',
                digest=hashlib.sha256(b'salt' + payload).digest())
            line = record.encode()
            self.records[line.strip()] = record
            top.append(record)
            header = self.avb.AvbVBMetaHeader(
                flags=0, algorithm_type=0, authentication_data_block_size=0, descriptors_offset=0,
                descriptors_size=len(line), auxiliary_data_block_size=len(line)).encode()
            blob = header + line
            footer = self.avb.AvbFooter(original_image_size=len(payload), vbmeta_offset=16384, vbmeta_size=len(blob))
            images[part] = bytearray((payload.ljust(16384, b'\0') + blob).ljust(24512, b'\0') + footer.encode())
        tables = dict(vbmeta=top + [self.avb.AvbChainPartitionDescriptor(
            partition_name='vbmeta_system', public_key=b'child', rollback_index_location=2)], vbmeta_system=[])
        for (table, key), value in [*self.names.items(), *self.repeated]:
            tables[table].append(self.avb.AvbPropertyDescriptor(key=key, value=value))
        images.update({name: bytearray(name.encode()) for name in tables})
        change(images)
        report = dict(serial='TESTONLY', backups={})
        for part, data in images.items():
            (self.root / (part + '_a.before.bin')).write_bytes(data)
            report['backups'][part + '_a'] = dict(bytes=len(data), sha256=recover.sha(data))
        (self.root / 'report.json').write_text(json.dumps(report))
        keys = dict(vbmeta=b'root', vbmeta_system=b'child')
        return images, lambda raw: (keys[raw.decode()], SimpleNamespace(rollback_index=1), tables[raw.decode()])

    def analyze(self, change=lambda images: None, stock=True):
        images, metadata = self.phone(change)
        with patch.object(self.evidence, 'signed_metadata', metadata), patch.object(
                self.evidence.repair, 'factory_images', lambda _: images):
            return self.evidence.analyze(self.root, 'TESTONLY', 'fixture.zip', stock)

    def test_stock_boot_is_authenticated_like_the_other_signed_images(self):
        result = self.analyze()
        self.assertEqual(result['build'], recover.repair.JUNE_BUILD)
        self.assertIn('boot', result['slot_a']['payloads'])
        self.assertNotIn('boot', self.analyze(stock=False)['slot_a']['payloads'])

        def flip(part, at):
            def change(images):
                images[part][at] ^= 1
            return change
        # Payload, blank gap, unsigned footer metadata and footer.
        for at in (10, 16000, 16384, 16700, 24000, 24513):
            with self.subTest(at=at), self.assertRaises((ValueError, KeyError)):
                self.analyze(flip('boot', at))
        self.analyze(flip('boot', 10), stock=False)  # Violet's own image is there during recover
        with self.assertRaisesRegex(ValueError, 'init_boot'):
            self.analyze(flip('init_boot', 10), stock=False)

    def test_february_recovery_only_and_no_mixed_names(self):
        self.names = dict(self.evidence.FEB)
        self.assertEqual(self.analyze(stock=False)['build'], recover.repair.FEB_BUILD)
        with self.assertRaisesRegex(ValueError, 'reviewed'):
            self.analyze(stock=True)
        for name in self.evidence.FEB:
            with patch.dict(self.names, {name: b'unexpected'}), self.assertRaisesRegex(ValueError, 'reviewed'):
                self.analyze(stock=False)

    def test_only_the_reviewed_june_names_are_accepted(self):
        good = dict(self.names)
        for name in self.evidence.JUNE:
            for value in (None, good[name].replace(b'-14/', b'-15/')):
                self.names = {k: v for k, v in good.items() if k != name}
                if value:
                    self.names[name] = value
                with self.subTest(name=name, value=value), self.assertRaisesRegex(ValueError, 'reviewed'):
                    self.analyze(stock=False)
        self.names, self.repeated = good, [(name, b'a second, conflicting value')]
        with self.assertRaisesRegex(ValueError, 'reviewed'):
            self.analyze(stock=False)


if __name__ == '__main__':
    unittest.main()
