"""Exercise the operator CLI from stock to readback without a physical phone."""
import contextlib
import copy
import io
from pathlib import Path
import json
import os
import sys
import tempfile
import unittest
from unittest.mock import patch

import fogona_factory as factory
import fogona_recover as recover
import fogona_repair as repair
import fogona_slots as slots
import test_fogona_factory as fixtures
from test_fogona_repair_redteam import add_peers, report_fixture


class Fixture(unittest.TestCase):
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
        add_peers(self.report, self.media, 2)
        self.release, self.image, public = fixtures.FactoryHandoff().bundle_fixture(self.base)
        self.events = []
        self.reject = False
        self.partial = []
        self.capacity = 8192
        import ota_bundle
        for obj, key, value in (
            (ota_bundle.sign, 'public_point', lambda _: public),
            (repair, 'factory_images', lambda path, include_boot=False:
             {k: v for k, v in self.images.items() if include_boot or k != 'boot'}),
            # The real lock and record, so a nested lock fails here as it would on a phone.
            (repair, 'shared_path', lambda serial, prefix, suffix: self.base / (prefix + serial + suffix)),
            (repair, 'probe', self.probe),
            (slots, 'swap_issues', lambda table: []),
            (slots, 'switch_problems', lambda before, after: list(self.partial)),
            (self.api, 'running_slot', lambda serial: ('_b/_b', '2')),
            (recover, 'BLOCKS', dict.fromkeys(recover.BLOCKS, 2)),
            (repair, 'snapshot', lambda *a: dict(self.state)),
            (self.api, 'partition_size', lambda *a: self.capacity),
            (self.api, 'flash_partition', self.flash),
            (self.api, 'fastboot', self.fastboot),
            (self.api, 'activate_slot_b', self.activate),
        ):
            swap = patch.object(obj, key, value)
            swap.start()
            self.addCleanup(swap.stop)

    def probe(self, api, serial, out, images=None, *, ranges=None, verify_slots=(), blank_b=False,
              backup_names=(), slot_map=False, b_may_close=False):
        self.assertEqual(serial, 'fixture')
        out.mkdir(parents=True)
        result = copy.deepcopy(self.report)
        result['backups'] = {}
        if slot_map:
            result['slot_map'] = {}
        for name in backup_names:
            path = out / (name + '.before.bin')
            path.write_bytes(self.media[name])
            result['backups'][name] = dict(path=str(path.resolve()), bytes=8192, all_zero=not any(self.media[name]),
                                           sha256=recover.sha(self.media[name]))
        for p in result['parts'] + result['extras']:
            data = self.media[p['name']]
            p.update(head=data[:4096].hex(), image_head=data[4096:].hex())
        expected = dict(ranges or {})
        if blank_b:
            expected['boot_b'] = bytes(8192)
        for slot in verify_slots:
            slot = self.state['current-slot'] if slot == 'active' else slot
            expected.update({f'{p}_{slot}': images[p] for p in repair.BOOTLOADERS})
        for name, data in expected.items():
            if not self.media[name].startswith(data):
                raise repair.RepairError('Readback differs for ' + name)
        result['verified_ranges'] = list(expected)
        result['firmware_verified'] = [s for s in 'ab' if all(
            any(expected.get(f'{p}_{s}', b'')) for p in repair.BOOTLOADERS)]
        (out / 'report.json').write_text(json.dumps(result))
        return result

    def flash(self, serial, name, path):
        self.assertEqual(serial, 'fixture')
        self.events.append(name)
        self.media[name] = Path(path).read_bytes().ljust(8192, b'\0')
        if name.endswith('_b'):
            self.state['slot-unbootable:b'] = 'no'

    def activate(self, serial, record):
        record()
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


class Setup(Fixture):
    def to_trial(self):
        self.cli()
        self.assertEqual(self.events, [])
        self.cli('--step', 'populate', '--apply')
        self.assertEqual(len(self.events), 23)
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
        self.assertEqual(self.events[23:], ['boot', 'boot_a', 'reboot', 'reboot', 'boot_b',
                                            'select-b', 'reboot', 'reboot'])
        self.state['current-slot'] = 'a'
        self.assertIn('fallback', self.cli('--step', 'check', '--boot-passed', ok=False))
        self.state['current-slot'] = 'b'
        self.assertIn('HOLD', self.cli('--step', 'check', '--boot-passed'))
        self.assertIn('HOLD', self.cli())
        self.assertEqual(len(list(self.out.glob('check-*/handoff.json'))), 1)

    def test_partial_switch_never_reboots_into_b(self):
        self.to_b()
        self.partial = ['abl types were not swapped']
        self.assertIn('abl', self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False))
        self.assertEqual(self.events[-1], 'select-b')

    def test_proof_and_restart_can_repeat_without_a_second_switch(self):
        self.to_b()
        self.partial = ['reader did not enumerate']
        install = ('--step', 'install-b', '--apply', '--boot-passed')
        self.cli(*install, ok=False)
        self.cli('--step', 'restart-b', '--boot-passed', ok=False)
        self.partial = []
        real = self.fastboot

        def lost(*cmd, **kwargs):
            real(*cmd, **kwargs)
            raise self.api.CliError('reply lost')
        with patch.object(self.api, 'fastboot', lost):
            self.cli(*install, ok=False)
        self.assertEqual(self.events.count('select-b'), 1)
        self.state['slot-successful:b'] = 'yes'
        self.cli('--step', 'restart-b', '--boot-passed')

    def test_cut_a_install_resumes_from_stock_or_release_blocks_only(self):
        self.to_trial()
        install = ('--step', 'install-a', '--apply', '--boot-passed')
        real = self.probe

        def broken(api, serial, out, *args, **kwargs):
            if out.name == 'after':
                raise repair.RepairError('USB detached')
            return real(api, serial, out, *args, **kwargs)
        with patch.object(repair, 'probe', broken):
            self.cli(*install, ok=False)
        good = self.media['boot_a']
        self.state['slot-successful:a'] = 'no'
        self.media['boot_a'] = good[:4096] + b'?' * 4096
        self.assertIn('boot_a holds', self.cli(*install, ok=False))
        self.media['boot_a'] = good[:4096] + self.images['boot'][4096:]
        self.cli(*install)
        self.assertEqual((self.media['boot_a'], self.events[-1]), (good, 'reboot'))

    def test_checkpoint_from_the_older_tool_is_refused(self):
        self.cli()
        path = self.out / 'setup.json'
        state = json.loads(path.read_text())
        del state['schema']
        path.write_text(json.dumps(state))
        self.assertIn('tool version', self.cli(ok=False))

    def test_june_only_steps_are_refused_on_the_pinned_route(self):
        self.to_b()
        events = list(self.events)
        for step in (('plan-b', '--boot-passed'), ('fill-b', '--apply')):
            self.assertIn('Expected install-b', self.cli('--step', *step, ok=False))
        self.cli('--step', 'install-b', '--apply', '--boot-passed')
        self.assertIn('Expected restart-b', self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False))
        self.assertEqual(self.events, [*events, 'boot_b', 'select-b', 'reboot'])

    def test_missing_modem_stops_before_b_is_installed(self):
        self.to_b()
        self.media['modem_b'] = bytes(8192)
        self.assertIn('modem_b', self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False))
        self.assertNotIn('boot_b', self.events)

    def test_cut_b_install_resumes_to_a_single_activation(self):
        self.to_b()
        real = self.probe

        def broken(api, serial, out, *args, **kwargs):
            if out.name == 'after':
                raise repair.RepairError('USB detached')
            return real(api, serial, out, *args, **kwargs)
        with patch.object(repair, 'probe', broken):
            self.cli('--step', 'install-b', '--apply', '--boot-passed', ok=False)
        self.assertNotIn('select-b', self.events)
        self.media['boot_b'] = self.media['boot_b'][:4096] + bytes(4096)
        self.cli('--step', 'install-b', '--apply', '--boot-passed')
        self.assertEqual(self.events[-3:], ['boot_b', 'select-b', 'reboot'])

    def test_preview_can_be_refreshed_before_populate(self):
        self.cli()
        self.cli('--step', 'plan')
        self.cli('--step', 'populate', '--apply')
        self.cli('--step', 'plan', ok=False)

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


class OwnFirmware(Fixture):
    """Unused stock on the June 2025 build. B is filled from A, and only after A runs Violet."""
    install_b = ('--step', 'install-b', '--apply', '--accept-first-boot-risk')
    closes_b_at = None

    def setUp(self):
        super().setUp()
        self.avbtool = self.base / 'avbtool.py'
        self.avbtool.write_bytes(b'pinned verifier')
        self.evidence = dict(build=repair.JUNE_BUILD)
        self.stock_checks = []
        self.running = ('_a/_a', '1')
        self.report['boot_lun'] = 1
        self.flag_b = recover.NEVER  # read from a real unused phone, whose Fastboot says unbootable no
        self.state['slot-unbootable:b'] = 'no'
        # A's firmware is not the ZIP's. Any comparison with the ZIP must fail.
        self.images = {k: b'\x7fELFzip'.ljust(4096, b'z') for k in self.images}
        self.review_stock()

        def signatures(directory, report, firmware, avbtool, stock=False):
            self.assertEqual(avbtool, self.avbtool)
            self.stock_checks.append(stock)
            return dict(self.evidence)
        for obj, key, value in (
            (recover, 'AVBTOOL_SHA256', recover.sha(b'pinned verifier')),
            (recover, 'signatures', signatures),
            (self.api, 'running_slot', lambda serial: self.running),
        ):
            swap = patch.object(obj, key, value)
            swap.start()
            self.addCleanup(swap.stop)

    def probe(self, *args, **kwargs):
        self.events.append('audit')
        for p in self.report['parts']:
            name = p['name']
            p['attr'] = 0x44 if name.endswith('_a') else 0
            if name[:-2] == 'boot':
                slot = name[-1]
                p['attr'] = ((0x33 if slot == 'a' else self.flag_b) | 0x04 * (self.state['current-slot'] == slot)
                             | 0x40 * (self.state['slot-successful:' + slot] == 'yes'))
        self.attributes(self.report)
        return super().probe(*args, **kwargs)

    def attributes(self, report):
        pass

    def review_stock(self):
        """Treat what A holds now as the reviewed June firmware."""
        self.stock = dict(self.media)
        swap = patch.object(repair, 'JUNE_FIRMWARE_SHA256', factory.firmware_digest(
            {name: recover.sha(data) for name, data in self.media.items()}))
        swap.start()
        self.addCleanup(swap.stop)

    def set_b(self, flag):
        self.flag_b = flag
        self.state['slot-unbootable:b'] = 'yes' if flag == recover.CLOSED else 'no'

    def flash(self, serial, name, path):
        super().flash(serial, name, path)
        if name.endswith('_b') and self.flag_b != recover.NEVER:
            self.set_b(recover.OPEN)
        self.close_b(name)

    def fastboot(self, *cmd, **kwargs):
        super().fastboot(*cmd, **kwargs)
        self.close_b(cmd[2])

    def close_b(self, event):
        if event == self.closes_b_at and self.flag_b == recover.NEVER:
            self.set_b(recover.CLOSED)

    def activate(self, serial, record):
        super().activate(serial, record)
        self.running = ('_b/_b', '2')

    def cli(self, *flags, avbtool=True, **kwargs):
        return super().cli(*flags, *(('--avbtool', str(self.avbtool)) if avbtool else ()), **kwargs)

    def writes(self):
        return [e for e in self.events if e != 'audit']

    def to_volume(self):
        self.cli()
        self.assertEqual(self.events, ['audit'])
        self.report.update(storage='legacy')

    def to_trial(self):
        self.to_volume()
        # Both owner decisions are asked for before Android is erased.
        self.assertRegex(self.cli('--step', 'check-volume'), 'TWO owner decisions.*factory service tool')
        self.report.update(storage='dedicated', ownership='violet')
        self.cli('--step', 'trial')

    def to_plan_b(self):
        self.to_trial()
        self.cli('--step', 'install-a', '--apply', '--boot-passed')
        self.cli('--step', 'restart-a', '--boot-passed')

    def to_activation(self):
        self.to_plan_b()
        self.cli('--step', 'plan-b', '--boot-passed')
        self.cli('--step', 'fill-b', '--apply')

    def lose(self, *commands):
        """The command reaches the phone and its reply does not reach the station."""
        real = self.fastboot

        def lost(*cmd, **kwargs):
            real(*cmd, **kwargs)
            if cmd[2] in commands:
                raise self.api.CliError('reply lost')
        return patch.object(self.api, 'fastboot', lost)

    def test_whole_route_fills_b_last_and_from_a(self):
        self.to_plan_b()
        self.assertEqual(self.writes(), ['boot', 'boot_a', 'reboot', 'reboot'])
        self.assertFalse(any(any(v) for n, v in self.media.items() if n.endswith('_b')))
        self.cli('--step', 'plan-b', '--boot-passed')
        self.cli('--step', 'fill-b', '--apply')
        filled = self.writes()[4:]
        self.assertEqual((filled[0], filled[-1], len(filled)), ('boot_b', 'abl_b', 24))
        for part in recover.COPIED:
            self.assertEqual(self.media[part + '_b'], self.stock[part + '_a'])
            self.assertEqual(self.media[part + '_a'], self.stock[part + '_a'])
        self.cli(*self.install_b)
        self.assertEqual(self.writes()[-2:], ['select-b', 'reboot'])
        self.report['boot_lun'] = 2
        self.cli('--step', 'restart-b', '--boot-passed', ok=False)
        self.state['slot-successful:b'] = 'yes'
        self.cli('--step', 'restart-b', '--boot-passed')
        self.assertIn('HOLD', self.cli('--step', 'check', '--boot-passed'))
        receipt = json.loads(next(self.out.glob('check-*/handoff.json')).read_text())
        self.assertEqual(receipt['stock_build'], repair.JUNE_BUILD)
        self.assertNotIn('factory_zip_sha256', receipt)
        # Android's own boot image is authenticated once, while it is there.
        self.assertEqual((self.stock_checks[0], any(self.stock_checks[1:])), (True, False))

    def test_plan_refuses_a_used_or_different_phone(self):
        def used(name):
            return lambda: self.media.update({name: bytes(8191) + b'!'})
        cases = [('boot_b', used('boot_b')), ('modem_b', used('modem_b')), ('cmnlib_b', used('cmnlib_b')),
                 ('written before', lambda: self.set_b(recover.OPEN)),
                 ('Unexpected boot_b flags', lambda: setattr(self, 'flag_b', 0x38)),
                 ('booted successfully', lambda: self.state.update({'slot-successful:b': 'yes'})),
                 ('successful, bootable', lambda: self.state.update({'slot-successful:a': 'no'})),
                 ('no violetdata', lambda: self.report.update(storage='legacy')),
                 ('prior Violet claim', lambda: self.report.update(ownership='violet')),
                 ('not entirely', lambda: self.evidence.update(build='other')),
                 ('not entirely', lambda: self.evidence.update(tz=['pinned release'])),
                 # Nothing signs these two. Only the reviewed copy can refuse them.
                 ('unsigned partitions', lambda: self.media.update(modem_a=bytes(8191) + b'!')),
                 ('unsigned partitions', lambda: self.media.update(cmnlib_a=bytes(8191) + b'!')),
                 ('capacity', lambda: setattr(self, 'capacity', 4096)),
                 ('already attempted', lambda: repair.record_activation('fixture', self.base))]
        names = ('media', 'state', 'evidence', 'report', 'flag_b', 'capacity')
        for message, change in cases:
            with self.subTest(message):
                saved = copy.deepcopy({n: getattr(self, n) for n in names})
                change()
                self.assertIn(message, self.cli(ok=False))
                self.assertFalse((self.out / 'setup.json').exists())
                vars(self).update(saved)
                self.report['fastboot'] = self.state
        self.assertEqual((self.writes(), self.events.count('audit')), ([], len(cases) - 1))

    def test_unexpected_attributes_stop_the_plan_not_the_later_fill(self):
        def wrong(report):
            next(p for p in report['parts'] if p['name'] == 'tz_b')['attr'] = 0x44
        with patch.object(self, 'attributes', wrong):
            self.assertIn('tz_b has unexpected attributes', self.cli(ok=False))
        with patch.object(slots, 'swap_issues', lambda table: ['tz_b lacks the inactive type']):
            self.assertIn('inactive type', self.cli(ok=False))
        self.assertEqual(self.writes(), [])

    def test_release_that_cannot_be_copied_to_b_stops_before_the_phone_is_used(self):
        for image in (self.image + b'!', bytes(4096) + self.image[4096:]):
            with patch.object(factory, 'release_image', return_value=(image, {})):
                self.assertIn('cannot be copied to B', self.cli(ok=False))
        self.assertEqual(self.events, [])

    def test_route_and_verifier_are_fixed_by_the_plan(self):
        self.cli()
        self.assertIn('every call', self.cli(avbtool=False, ok=False))
        self.avbtool.write_bytes(b'another')
        self.assertIn('Unexpected avbtool', self.cli(ok=False))
        self.avbtool.write_bytes(b'pinned verifier')
        self.cli('--step', 'plan')
        self.cli('--step', 'populate', '--apply', ok=False)
        (self.out / 'setup.json').unlink()
        self.media.update({part + '_a': self.images[part] + bytes(4096) for part in recover.FIRMWARE})
        self.images['boot'] = self.media['boot_a']
        self.cli(avbtool=False)
        self.assertIn('every call', self.cli(ok=False))

    def test_android_update_in_b_or_changed_a_stops_before_and_after_the_claim(self):
        self.to_volume()
        for name in ('tz_b', 'logo_b', 'modem_a', 'boot_a'):
            good = self.media[name]
            self.media[name] = good[:-1] + b'!'
            self.assertIn(name, self.cli('--step', 'check-volume', ok=False))
            self.media[name] = good
        self.set_b(recover.OPEN)
        self.assertIn('B was written', self.cli('--step', 'check-volume', ok=False))
        self.set_b(recover.NEVER)
        self.cli('--step', 'check-volume')
        self.report.update(storage='dedicated', ownership='violet')
        for step in (('trial',), ('install-a', '--apply', '--boot-passed')):
            self.media['init_boot_b'] = bytes(8191) + b'!'
            self.cli('--step', *step, ok=False)
            self.media['init_boot_b'] = bytes(8192)
            if step == ('trial',):
                self.cli('--step', 'trial')
        self.assertEqual(self.writes(), ['boot'])

    def test_changed_saved_stock_is_refused(self):
        self.to_volume()
        path = next(self.out.glob('plan-*/before/tz_a.before.bin'))
        path.write_bytes(bytes(8192))
        self.assertIn('saved stock tz_a', self.cli('--step', 'check-volume', ok=False))
        path = self.out / 'setup.json'
        state = json.loads(path.read_text())
        del state['stock']['sha256']['modem_a']
        path.write_text(json.dumps(state))
        self.assertIn('Incomplete stock record', self.cli('--step', 'check-volume', ok=False))

    def test_changed_partition_size_is_refused(self):
        self.to_volume()
        next(p for p in self.report['parts'] if p['name'] == 'tz_b')['blocks'] += 1
        self.assertIn('partition sizes', self.cli('--step', 'check-volume', ok=False))

    def test_cut_a_install_resumes(self):
        self.to_trial()
        install = ('--step', 'install-a', '--apply', '--boot-passed')
        real = self.probe

        def broken(api, serial, out, *args, **kwargs):
            if out.name == 'after':
                raise repair.RepairError('USB detached')
            return real(api, serial, out, *args, **kwargs)
        with patch.object(repair, 'probe', broken):
            self.cli(*install, ok=False)
        self.state['slot-successful:a'] = 'no'
        self.media['boot_a'] = self.image[:4096] + self.stock['boot_a'][4096:]
        self.cli(*install)
        self.assertEqual((self.media['boot_a'], self.writes()[-1]), (self.image, 'reboot'))

    def test_cut_fill_needs_a_new_plan_and_skips_finished_copies(self):
        self.media['tz_a'] = self.media['tz_a'][:4096] + b'7' * 4096
        self.review_stock()
        self.to_plan_b()
        self.cli('--step', 'plan-b', '--boot-passed')
        fill = ('--step', 'fill-b', '--apply')
        real = self.fastboot

        def cut(*cmd, **kwargs):
            real(*cmd, **kwargs)
            if cmd[3:4] == ('tz_b',):
                self.media['tz_b'] = self.media['tz_b'][:4096] + bytes(4096)
                raise self.api.CliError('cable')
        with patch.object(self.api, 'fastboot', cut):
            self.assertIn('cable', self.cli(*fill, ok=False))
        self.assertNotIn('abl_b', self.events)
        self.assertIn('differs from the reviewed plan', self.cli(*fill, ok=False))
        self.cli(*self.install_b, ok=False)
        self.cli('--step', 'plan-b', '--boot-passed')
        self.cli(*fill)
        self.assertEqual(self.events.count('boot_b'), 1)
        self.assertEqual(self.media['tz_b'], self.stock['tz_a'])
        # A finished B can be planned and verified again without another write.
        before = self.writes()
        self.cli('--step', 'plan-b', '--boot-passed')
        self.cli(*fill)
        self.assertEqual(self.writes(), before)

    def test_changed_a_blocks_the_fill(self):
        self.to_plan_b()
        for name in ('modem_a', 'boot_a'):
            good = self.media[name]
            self.media[name] = good[:200] + b'!' + good[201:]
            self.cli('--step', 'plan-b', '--boot-passed', ok=False)
            self.media[name] = good
        self.media['tz_b'] = bytes(8191) + b'!'
        self.assertIn('B cannot be filled', self.cli('--step', 'plan-b', '--boot-passed', ok=False))
        self.assertNotIn('boot_b', self.events)

    def test_activation_needs_the_owner_decision(self):
        self.to_activation()
        self.assertIn('owner', self.cli('--step', 'install-b', '--apply', ok=False))
        self.assertIn('refused elsewhere', self.cli('--step', 'plan-b', '--boot-passed',
                                                    '--accept-first-boot-risk', ok=False))
        self.assertNotIn('select-b', self.events)

    def test_uncertain_activation_stops_every_step_before_the_phone_is_used(self):
        self.to_activation()
        self.reject = True
        self.cli(*self.install_b, ok=False)
        path = self.out / 'setup.json'
        marked = path.read_text()
        self.assertIn('activating', json.loads(marked))
        events = list(self.events)
        unmarked = json.loads(marked)
        del unmarked['activating']
        for text in (marked, json.dumps(unmarked)):  # either the marker or the record is enough
            path.write_text(text)
            for step in (('plan-b', '--boot-passed'), ('fill-b', '--apply'), ('restart-b', '--boot-passed'), ('plan',)):
                self.assertIn('never repeat', self.cli('--step', *step, ok=False).lower())
            self.assertIn('never repeat', self.cli(ok=False).lower())
            self.assertIn('own bootloader', self.cli(*self.install_b, ok=False))
        self.assertEqual(self.events, events)

    def test_lost_activation_reply_only_repeats_the_proof(self):
        self.to_activation()
        self.partial = ['reader did not enumerate']
        self.cli(*self.install_b, ok=False)
        self.assertEqual(self.writes()[-1], 'select-b')
        self.partial = []
        with self.lose('reboot'):
            self.cli(*self.install_b, ok=False)
        self.assertEqual((self.events.count('select-b'), self.writes()[-1]), (1, 'reboot'))
        self.state['slot-successful:b'] = 'yes'
        self.cli('--step', 'restart-b', '--boot-passed')

    def test_last_restart_that_never_arrived_is_sent_by_a_repeated_install(self):
        self.to_activation()
        real = self.fastboot

        def detached(*cmd, **kwargs):
            if cmd[2] == 'reboot':
                raise self.api.CliError('cable')
            real(*cmd, **kwargs)
        with patch.object(self.api, 'fastboot', detached):
            self.cli(*self.install_b, ok=False)
            self.assertIn('repeat install-b', self.cli())
            self.cli(*self.install_b, ok=False)
        self.cli('--step', 'restart-b', '--boot-passed', ok=False)
        self.assertEqual(self.writes()[-1], 'select-b')
        self.cli(*self.install_b)
        # Station software saw this reply, but the same holds if the phone did not act on it.
        self.cli(*self.install_b)
        self.assertEqual((self.writes()[-3:], self.events.count('select-b')), (['select-b', 'reboot', 'reboot'], 1))
        self.running = ('_a/_a', '1')  # Motorola fell back to A
        events = list(self.events)
        self.assertIn('own bootloader', self.cli(*self.install_b, ok=False))
        self.assertEqual(self.events, events)
        self.running = ('_b/_b', '2')
        record = repair.activation_record('fixture')
        kept = record.rename(self.base / 'kept')  # as seen from another clone
        self.assertIn('recorded activation', self.cli(*self.install_b, ok=False))
        kept.rename(record)
        self.state['slot-successful:b'] = 'yes'
        self.cli(*self.install_b, ok=False)
        self.cli('--step', 'restart-b', '--boot-passed')
        self.assertEqual(self.events.count('select-b'), 1)

    def test_attempt_that_could_not_be_recorded_is_not_used(self):
        self.to_activation()
        real, sync = self.activate, os.fsync
        # The record, its directory and then setup's own checkpoint.
        for failing in range(3):
            calls = iter(range(9))

            def full(fd):
                if next(calls) == failing:
                    raise OSError('disk full')
                sync(fd)

            def activate(serial, record):
                with patch.object(repair.os, 'fsync', full):
                    real(serial, record)
            with self.subTest(failing), patch.object(self.api, 'activate_slot_b', activate):
                self.assertIn('nothing was sent', self.cli(*self.install_b, ok=False))
                self.assertFalse(repair.activation_record('fixture').exists())
                self.assertIn('Next: install-b', self.cli())
        self.assertNotIn('select-b', self.events)
        self.cli(*self.install_b)
        self.assertEqual(self.events.count('select-b'), 1)

    def test_phone_change_after_the_proof_prevents_the_restart(self):
        self.to_activation()
        # The second round repeats only the proof.
        for step, change in (('activate', lambda: setattr(self, 'running', ('_b/_a', '2'))),
                             ('verify', lambda: self.state.update({'slot-unbootable:a': 'yes'}))):
            real = getattr(recover, step)

            def swapped(*args):
                state = real(*args)
                change()
                return state
            with self.subTest(step), patch.object(recover, step, swapped):
                self.assertIn('changed before reboot', self.cli(*self.install_b, ok=False))
            self.running = ('_b/_b', '2')
            self.state['slot-unbootable:a'] = 'no'
        self.assertEqual(self.writes()[-1], 'select-b')

    def test_final_check_still_requires_the_reviewed_firmware(self):
        self.to_activation()
        self.cli(*self.install_b)
        self.report['boot_lun'] = 2
        self.state['slot-successful:b'] = 'yes'
        self.cli('--step', 'restart-b', '--boot-passed')
        good = dict(self.media)
        self.media.update(dict.fromkeys(('modem_a', 'modem_b'), bytes(8191) + b'!'))
        self.assertIn('unsigned partitions', self.cli('--step', 'check', '--boot-passed', ok=False))
        self.media = good
        self.cli('--step', 'check', '--boot-passed')


class OwnFirmwareClosedByInstall(OwnFirmware):
    """Motorola marks the empty B unbootable (0x80) when boot_a is replaced."""
    closes_b_at = 'boot_a'


class OwnFirmwareClosedByViolet(OwnFirmware):
    """The mark changes when Violet first runs from A."""
    closes_b_at = 'boot'


if __name__ == '__main__':
    unittest.main()
