"""Host fixtures for blank-slot factory setup. No device tools are invoked."""
from contextlib import ExitStack, nullcontext
import copy
import hashlib
from pathlib import Path
import tempfile
import struct
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import fogona_factory as factory


class BlankFactorySetup(unittest.TestCase):
    def fixture(self):
        images = {name: b'\x7fELF' + bytes([i+1]) * 4092
                  for i, name in enumerate(factory.repair.BOOTLOADERS + factory.repair.AUXILIARY)}
        boot = bytearray(4096)
        boot[:8] = b"ANDROID!"
        struct.pack_into("<I", boot, 40, 4)
        struct.pack_into("<I", boot, 20, 1584)
        parts = []
        for index, name in enumerate(sorted(factory.repair.REQUIRED)):
            head = images.get(name[:-2], bytes(boot)) if name.endswith('_a') else bytes(4096)
            parts.append({'index': index, 'name': name, 'blocks': 2, 'attr': 0, 'head': head.hex()})
        return images, {'fastboot': {'current-slot': 'a', 'slot-successful:a': 'yes',
                                   'slot-unbootable:a': 'no', 'slot-successful:b': 'no',
                                   'slot-unbootable:b': 'yes'}, 'parts': parts, 'firmware_verified': ['a']}

    def test_plan_only_blank_b_and_verifies_entire_partition(self):
        images, report = self.fixture()
        pending, ranges = factory.plan_factory(report, images)
        self.assertEqual(set(pending), {name+'_b' for name in images})
        self.assertNotIn('boot_b', pending)
        self.assertEqual(ranges['abl_b'], bytes(8192))
        self.assertEqual(ranges['boot_b'], bytes(8192))
        self.assertFalse(any(name.endswith('_a') for name in ranges))

    def test_exact_existing_firmware_is_verified_and_preserved(self):
        images, report = self.fixture()
        part = next(p for p in report['parts'] if p['name'] == 'abl_b')
        part['head'] = images['abl'].hex()
        pending, ranges = factory.plan_factory(report, images)
        self.assertNotIn('abl_b', pending)
        self.assertEqual(ranges['abl_b'], images['abl'] + bytes(4096))

    def test_unknown_headers_quarantine_before_plan(self):
        images, report = self.fixture()
        for name in ('abl_b', 'recovery_b', 'boot_b'):
            changed = copy.deepcopy(report)
            next(p for p in changed['parts'] if p['name'] == name)['head'] = bytes([9] * 4096).hex()
            with self.assertRaisesRegex(factory.repair.RepairError, 'Quarantine'):
                factory.plan_factory(changed, images)

    def test_requires_verified_working_a_and_unused_b(self):
        images, report = self.fixture()
        for field, value in [('current-slot', 'b'), ('slot-successful:a', 'no'),
                             ('slot-unbootable:a', 'yes'), ('slot-successful:b', 'yes')]:
            changed = copy.deepcopy(report)
            changed['fastboot'][field] = value
            with self.assertRaises(factory.repair.RepairError):
                factory.plan_factory(changed, images)
        report['firmware_verified'] = []
        with self.assertRaises(factory.repair.RepairError):
            factory.plan_factory(report, images)

    def run_population(self, *, apply, prewrite_error=None, write_error=None, missing_at=None):
        images, report = self.fixture()
        report.update(storage='error', storage_detail='missing-logical', ownership='unclaimed')
        images['boot'] = bytes.fromhex(next(p['head'] for p in report['parts'] if p['name'] == 'boot_a'))
        events = []
        state = dict(report['fastboot'])
        report['slot_map'] = {}
        def probe(*args, **kwargs):
            events.append(('probe', kwargs))
            if len(events) == 2 and prewrite_error:
                raise prewrite_error
            result = copy.deepcopy(report)
            result['fastboot'] = dict(state)
            result['verified_ranges'] = list(kwargs.get('ranges', {}))
            if len(events) > 2:
                result['firmware_verified'] = ['a', 'b']
            if args[2].name == missing_at:
                result['verified_ranges'].pop()
            return result
        def fastboot(*args, **kwargs):
            events.append(('flash', args))
            if write_error:
                raise write_error
            state['slot-unbootable:b'] = 'no'
        api = SimpleNamespace(fastboot=fastboot)
        with tempfile.TemporaryDirectory() as directory, ExitStack() as stack:
            stack.enter_context(patch.object(factory.repair, 'factory_images', return_value=images))
            stack.enter_context(patch.object(factory.repair, 'installer', return_value=api))
            stack.enter_context(patch.object(factory.repair, 'probe', side_effect=probe))
            stack.enter_context(patch.object(factory.repair, 'device_lock', return_value=nullcontext()))
            stack.enter_context(patch.object(factory.repair, 'snapshot', side_effect=lambda *a: dict(state)))
            # Full peer and table behaviour is covered in test_fogona_dual_slot.
            stack.enter_context(patch.object(factory, 'peer_images', return_value={}))
            stack.enter_context(patch.object(factory, 'torn_copies', return_value={}))
            stack.enter_context(patch.object(factory, 'require_switchable'))
            try:
                plan = factory.populate('spare', Path(directory) / 'receipt', Path('factory.zip'), apply=apply)
                return events, plan, None
            except factory.repair.RepairError as exc:
                return events, None, exc

    def test_dry_run_reads_all_ranges_and_never_writes(self):
        events, plan, error = self.run_population(apply=False)
        self.assertIsNone(error)
        self.assertEqual([e[0] for e in events], ['probe', 'probe'])
        self.assertIn('boot_b', events[1][1]['ranges'])
        self.assertFalse(plan['applied'])

    def test_zero_header_over_nonzero_payload_blocks_all_writes(self):
        events, plan, error = self.run_population(apply=True,
            prewrite_error=factory.repair.RepairError('Full image readback differs for abl_b'))
        self.assertIsNotNone(error)
        self.assertEqual([e[0] for e in events], ['probe', 'probe'])

    def test_missing_range_never_certifies_factory_setup(self):
        for step in ('prewrite', 'after'):
            events, plan, error = self.run_population(apply=True, missing_at=step)
            self.assertIsNone(plan)
            self.assertIn('Incomplete factory', str(error))
            if step == 'prewrite':
                self.assertFalse(any(e[0] == 'flash' for e in events))

    def test_write_failure_stops_without_activation_or_reboot(self):
        events, plan, error = self.run_population(apply=True, write_error=OSError('USB failed'))
        self.assertIn('Keep slot A active', str(error))
        self.assertEqual([e[0] for e in events], ['probe', 'probe', 'flash'])

    def test_apply_writes_only_blank_b_and_fresh_full_readback(self):
        events, plan, error = self.run_population(apply=True)
        self.assertIsNone(error)
        writes = [e[1] for e in events if e[0] == 'flash']
        self.assertEqual(len(writes), 18)
        self.assertTrue(all(args[:3] == ('-s', 'spare', 'flash') and args[3].endswith('_b')
                            and args[3] != 'boot_b' for args in writes))
        self.assertEqual(events[-1][0], 'probe')
        self.assertEqual(len(events[-1][1]['ranges']), 26)
        self.assertTrue(plan['readback_verified'])


class FactoryHandoff(unittest.TestCase):
    def test_handoff_ranges_require_full_auxiliary_payloads_and_exact_stub(self):
        images, report = BlankFactorySetup().fixture()
        for part in report['parts']:
            if part['name'][:-2] in images:
                part['head'] = images[part['name'][:-2]].hex()
        stub = bytearray(4096)
        stub[:8] = b'ANDROID!'
        struct.pack_into('<I', stub, 20, 1584)
        struct.pack_into('<I', stub, 40, 4)
        next(p for p in report['parts'] if p['name'] == 'init_boot_b')['head'] = stub.hex()
        ranges = factory.handoff_ranges(report, images, {'a': b'A'*8192, 'b': b'B'*8192})
        self.assertEqual(ranges['boot_a'], b'A'*8192)
        self.assertEqual(ranges['boot_b'], b'B'*8192)
        self.assertEqual(ranges['init_boot_b'], bytes(stub))
        self.assertEqual(len(ranges), 14)
        next(p for p in report['parts'] if p['name'] == 'recovery_a')['head'] = bytes(4096).hex()
        with self.assertRaisesRegex(factory.repair.RepairError, 'Quarantine'):
            factory.handoff_ranges(report, images, {'a': b'A'*8192, 'b': b'B'*8192})

    def bundle_fixture(self, directory, *, key_id=1, version=18, note_version=18, mark=b''):
        import ota_bundle
        sign = ota_bundle.sign
        key = sign.developer_key(Path(directory))
        public = sign.public_point(key)
        signer = sign.Signer('fogona', key_id, {key_id: public}, private=key)
        kernel = bytearray(4096)
        kernel[56:60] = b'ARM\x64'
        kernel[64:72] = b'FGIMAGE1'
        kernel[160:172] = ota_bundle.VERSION_NOTE
        struct.pack_into('<2I', kernel, 172, note_version, note_version ^ 0xffffffff)
        kernel[512:512 + len(mark)] = mark
        kernel[72:104] = hashlib.sha256(kernel[:72]+bytes(32)+kernel[104:]).digest()
        header = bytearray(4096)
        header[:8] = b'ANDROID!'
        struct.pack_into('<4I', header, 8, len(kernel), 0, 0, 1584)
        struct.pack_into('<I', header, 40, 4)
        image = bytes(header + kernel)
        with patch.object(ota_bundle, 'TEST_MARK', b'signed by something older'):
            data = ota_bundle.bundle(signer, version, ota_bundle.LAYOUT_ANDROID_V4, image, check_version=False)
        path = Path(directory) / 'test.vota'
        path.write_bytes(data)
        return path, image, public

    def test_signed_image_verifies_with_only_release_root(self):
        import ota_bundle
        with tempfile.TemporaryDirectory() as directory:
            path, expected, test_root = self.bundle_fixture(directory)
            with patch.object(ota_bundle.sign, 'public_point', return_value=test_root) as root:
                image, receipt = factory.release_image(path)
                self.assertEqual(image, expected)
                self.assertEqual(receipt['version'], 18)
                self.assertEqual(root.call_args.args[0], factory.repair.ROOT / 'image/keys/release-root.pub.pem')

    def test_developer_bundle_and_wrong_root_are_rejected(self):
        import ota_bundle
        with tempfile.TemporaryDirectory() as directory:
            path, image, public = self.bundle_fixture(directory, key_id=2)
            with self.assertRaisesRegex(factory.repair.RepairError, 'key 1'):
                factory.release_image(path)
        with tempfile.TemporaryDirectory() as directory:
            path, image, public = self.bundle_fixture(directory)
            with self.assertRaisesRegex(ValueError, 'signature'):
                factory.release_image(path)

    def test_a_test_image_is_no_release_whoever_signed_it(self):
        import ota_bundle
        with tempfile.TemporaryDirectory() as directory:
            path, image, test_root = self.bundle_fixture(directory, mark=ota_bundle.TEST_MARK)
            with patch.object(ota_bundle.sign, 'public_point', return_value=test_root):
                with self.assertRaisesRegex(factory.repair.RepairError, 'test image'):
                    factory.release_image(path)

    def test_signed_version_mismatch_is_rejected(self):
        import ota_bundle
        with tempfile.TemporaryDirectory() as directory:
            path, image, test_root = self.bundle_fixture(directory, version=19, note_version=18)
            with patch.object(ota_bundle.sign, 'public_point', return_value=test_root):
                with self.assertRaisesRegex(factory.repair.RepairError, 'version'):
                    factory.release_image(path)


if __name__ == '__main__':
    unittest.main()
