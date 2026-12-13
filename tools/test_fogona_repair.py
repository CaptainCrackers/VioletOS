"""Host fixtures for the pinned archive parser and targeted repair write boundary."""
import hashlib
import importlib.util
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import Mock, patch
import zipfile

spec = importlib.util.spec_from_file_location('fogona_repair', Path(__file__).with_name('fogona_repair.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


def bundle(files):
    data = b'SINGLE_N_LONELY'.ljust(256, b'\0')
    for name, payload in files.items():
        data += name.encode().ljust(248, b'\0') + len(payload).to_bytes(8, 'little')
        data += payload.ljust((len(payload)+4095)//4096*4096, b'\0')
    return data + b'LONELY_N_SINGLE'.ljust(256, b'\0')


def head(name):
    part = name[:-2]
    if part in m.BOOTLOADERS: return b'\x7fELF'.ljust(4096,b'\0')
    if part == 'dtbo': return b'\xd7\xb7\xab\x1e'.ljust(4096,b'\0')
    if part == 'vendor_boot': return b'VNDRBOOT'.ljust(4096,b'\0')
    if part.startswith('vbmeta'): return b'AVB0'.ljust(4096,b'\0')
    data = bytearray(4096)
    data[:8] = b'ANDROID!'
    data[40:44] = (4).to_bytes(4,'little')
    return bytes(data)


def good_report(images):
    parts = []
    for i,name in enumerate(sorted(m.REQUIRED)):
        image = bytearray(4096)
        image[56:60] = b'ARM\x64'
        image[64:72] = b'FGIMAGE1'
        image[72:104] = b'x'*32
        parts.append({'name':name,'index':i,'blocks':2,'attr':0x47 if name.endswith('_a') else 0x42,'head':head(name).hex(),'image_head':image.hex()})
    return {'schema':1,'serial':'fixture','parts':parts,'firmware_verified':['a','b'],'storage':'dedicated',
        'fastboot':{'current-slot':'a','slot-successful:a':'yes','slot-successful:b':'yes','slot-unbootable:a':'no','slot-unbootable:b':'no'},
        'backups':{f'{p}_b':{'all_zero':True,'source_range_sha256':hashlib.sha256(b'\0'*len(images[p])).hexdigest()} for p in m.REPAIRABLE}}


class ArchiveTests(unittest.TestCase):
    def test_diagnostic_image_cannot_combine_reset_or_format_flags(self):
        spec = importlib.util.spec_from_file_location('read_only_builder', m.BOARD/'build_backup.py')
        builder = importlib.util.module_from_spec(spec)
        with patch.object(sys, 'path', [str(m.BOARD), *sys.path]), patch.dict(sys.modules):
            spec.loader.exec_module(builder)
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)/'forbidden'
            for opts in [dict(reset_id='0'*16), dict(apply=True), dict(check_storage=True),
                         dict(userdata_bytes=4096)]:
                with self.assertRaises(ValueError):
                    builder.build(out, diagnose_id='1'*16, **opts)
            self.assertFalse(out.exists())

    def test_real_bundle_structure(self):
        files = {'index.xml':b'index','bootloader.default.xml':b'<recipe/>','xbl.elf':b'\x7fELF'*1200}
        self.assertEqual(m.unpack_bootloader(bundle(files)), files)

    def test_bad_magic_and_truncated_extent(self):
        for data in (b'BAD', bundle({'xbl.elf':b'abc'})[:-300]):
            with self.subTest(data=len(data)), self.assertRaises(m.RepairError): m.unpack_bootloader(data)

    def test_duplicate_member_refused(self):
        value = bundle({'xbl.elf':b'abc'})
        value = value[:-256] + value[256:]
        with self.assertRaises(m.RepairError): m.unpack_bootloader(value)

    def test_factory_uses_container_recipe_and_whole_zip_hash(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/'factory.zip'
            recipe = '<recipe>' + ''.join(f'<flash partition="{p}" filename="{p}.elf"/>' for p in m.BOOTLOADERS) + '</recipe>'
            files = {'bootloader.default.xml':recipe.encode(), **{p+'.elf':b'\x7fELF'+p.encode() for p in m.BOOTLOADERS}}
            with zipfile.ZipFile(path,'w') as archive:
                archive.writestr('bootloader.img',bundle(files))
                for p in m.AUXILIARY: archive.writestr(p+'.img',p.encode())
            with patch.object(m,'FACTORY_SHA256',m.digest_file(path)):
                images = m.factory_images(path)
            self.assertEqual(set(images), set(m.BOOTLOADERS+m.AUXILIARY))
            self.assertEqual(images['xbl'],files['xbl.elf'])
            with self.assertRaises(m.RepairError): m.factory_images(path)

    def test_hash_streams_and_matches_standard(self):
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'large';data=b'test'*300000;path.write_bytes(data)
            self.assertEqual(m.digest_file(path),hashlib.sha256(data).hexdigest())


class USBSelectionTests(unittest.TestCase):
    def test_registry_selects_only_current_session_product(self):
        devices = [{'USB Product Name':'VioletOS Fogona','idVendor':0x1209,'idProduct':1,'locationID':111},
                   {'USB Product Name':'VioletOS Diagnose abc','idVendor':0x1209,'idProduct':1,'locationID':222},
                   {'USB Product Name':'VioletOS Diagnose abc','idVendor':0x1234,'idProduct':1,'locationID':333}]
        self.assertEqual(m.registry_locations([{'IORegistryEntryChildren':devices}], 'VioletOS Diagnose abc'), [222])

    def test_registry_rejects_invalid_location(self):
        with self.assertRaises(m.RepairError):
            m.registry_locations([{'USB Product Name':'VioletOS Diagnose abc','idVendor':0x1209,'idProduct':1,'locationID':'stale'}], 'VioletOS Diagnose abc')

    def test_mac_transport_uses_saved_live_location(self):
        with tempfile.TemporaryDirectory() as d, patch.object(m.sys,'platform','darwin'), patch.dict(m.os.environ,{'VIOLET_DIAGNOSE_LOCATION':'999','FOGONA_LOCATION':'111'}):
            (Path(d)/'usb-location').write_text('222')
            self.assertEqual(m.transport_env(Path(d)/'diagnose-host')['VIOLET_DIAGNOSE_LOCATION'],'222')

    def test_mac_transport_refuses_missing_live_location(self):
        with tempfile.TemporaryDirectory() as d, patch.object(m.sys,'platform','darwin'), patch.dict(m.os.environ,{'VIOLET_DIAGNOSE_LOCATION':'999'}):
            with self.assertRaises(FileNotFoundError):m.transport_env(Path(d)/'diagnose-host')


class RepairTests(unittest.TestCase):
    def setUp(self):
        self.images={p:b'factory-'+p.encode() for p in m.BOOTLOADERS+m.AUXILIARY}
        self.report=good_report(self.images)
        self.api=Mock()
        self.api.fastboot_devices.return_value=['fixture']
        self.api.getvar.side_effect=lambda s,k:self.report['fastboot'][k]

    def run_repair(self, *, after=None, mutate=None, apply=True, parts=('init_boot',), target='b'):
        if mutate: mutate(self.report)
        with tempfile.TemporaryDirectory() as d, patch.object(m,'factory_images',return_value=self.images), patch.object(m,'installer',return_value=self.api), patch.object(m,'device_lock'), patch.object(m,'snapshot',return_value=self.report['fastboot']), patch.object(m,'probe',side_effect=[self.report, dict(self.report, **(after if after is not None else {'verified_ranges':['init_boot_b']}))]) as probe:
            result=m.repair('fixture',Path(d)/'repair','source.zip',target,parts,apply)
            return result,probe

    def test_motorola_clears_only_inactive_success_after_flash(self):
        state = self.report['fastboot']
        cleared = dict(state, **{'slot-successful:b': 'no'})
        self.assertEqual(m.post_flash_state(state, cleared, 'b'), cleared)
        self.assertEqual(m.post_flash_state(cleared, cleared, 'b'), cleared)
        for k, v in [('current-slot', 'b'), ('slot-successful:a', 'no'),
                     ('slot-unbootable:a', 'yes'), ('slot-unbootable:b', 'yes')]:
            with self.assertRaises(m.RepairError):
                m.post_flash_state(state, dict(cleared, **{k:v}), 'b')
        with self.assertRaises(m.RepairError):
            m.post_flash_state(cleared, state, 'b')

    def test_inactive_success_clears_after_first_of_two_then_readback(self):
        state = self.report['fastboot']
        cleared = dict(state, **{'slot-successful:b': 'no'})
        writes = ['init_boot_b','recovery_b']
        after = dict(self.report, fastboot=cleared, verified_ranges=writes)
        with tempfile.TemporaryDirectory() as d, patch.object(m, 'factory_images', return_value=self.images), \
                patch.object(m, 'installer', return_value=self.api), patch.object(m, 'device_lock'), \
                patch.object(m, 'snapshot', side_effect=[state,state,cleared,cleared,cleared]), \
                patch.object(m, 'probe', side_effect=[self.report, after]):
            plan = m.repair('fixture', Path(d)/'repair','source.zip','b',['init_boot','recovery'], True)
        self.assertTrue(plan['target_success_cleared'])
        self.assertTrue(plan['readback_verified'])
        self.assertEqual(plan['completed_writes'], writes)

    def test_teardown_timeout_requires_ack_and_unchanged_exact_phone(self):
        state = self.report['fastboot']
        for output, observed, ok in [(None, state, False), (b'reboot-accepted\n', {}, False),
                                     (b'reboot-accepted\n', state, True)]:
            timeout = m.subprocess.TimeoutExpired('host', 10, output=output)
            with patch.object(m, 'transport_env', return_value={}), patch.object(
                    m.subprocess, 'run', side_effect=timeout), patch.object(
                    m, 'snapshot', return_value=observed) as snapshot:
                if ok:
                    m.return_to_fastboot(self.api, 'host', 'fixture', state)
                    snapshot.assert_called_once_with(self.api, 'fixture')
                else:
                    with self.assertRaises(m.RepairError):
                        m.return_to_fastboot(self.api, 'host', 'fixture', state)

    def test_dry_run_cannot_flash(self):
        result,probe=self.run_repair(apply=False)
        self.assertFalse(result['applied'])
        self.assertEqual(result['partitions'],['init_boot_b'])
        self.api.fastboot.assert_not_called()
        self.assertEqual(probe.call_args.kwargs['verify_slots'],('a','b'))

    def test_allowlist_and_duplicate_requests_rejected_before_probe(self):
        for parts in (('boot',),('userdata',),('init_boot','init_boot')):
            with self.subTest(parts=parts), self.assertRaises(m.RepairError): self.run_repair(parts=parts)
        self.api.fastboot.assert_not_called()

    def test_only_selected_inactive_blank_written_and_full_readback_requested(self):
        result,probe=self.run_repair()
        self.assertTrue(result['readback_verified'])
        args=self.api.fastboot.call_args.args
        self.assertEqual(args[:4],('-s','fixture','flash','init_boot_b'))
        self.assertEqual(probe.call_count,2)
        self.assertEqual(probe.call_args.args[4],{'init_boot_b':self.images['init_boot']})

    def test_changed_slot_or_incomplete_readback_never_certifies_repair(self):
        for after in ({}, {'verified_ranges':['init_boot_a']},
                      {'verified_ranges':['init_boot_b'], 'storage':'error'},
                      {'verified_ranges':['init_boot_b'], 'fastboot':{'current-slot':'b'}}):
            with self.subTest(after=after), self.assertRaisesRegex(m.RepairError,'readback incomplete'):
                self.run_repair(after=after)

    def test_matching_image_skips_write(self):
        result,_=self.run_repair(mutate=lambda r:r['backups']['init_boot_b'].update(source_range_sha256=hashlib.sha256(self.images['init_boot']).hexdigest(),all_zero=False))
        self.assertEqual(result['partitions'],[])
        self.assertEqual(result['already_matching'],['init_boot_b'])
        self.api.fastboot.assert_not_called()

    def test_nonblank_unmatched_refused(self):
        with self.assertRaisesRegex(m.RepairError,'nonblank'):
            self.run_repair(mutate=lambda r:r['backups']['init_boot_b'].update(all_zero=False))
        self.api.fastboot.assert_not_called()

    def test_active_target_refused(self):
        with self.assertRaises(m.RepairError):self.run_repair(target='a')
        self.api.fastboot.assert_not_called()

    def test_incomplete_cohort_storage_error_and_nonviolet_fallback_refused(self):
        for mutate in (lambda r:r.update(firmware_verified=['a']), lambda r:r.update(storage='error'), lambda r:next(p for p in r['parts'] if p['name']=='boot_a').update(image_head='00'*4096)):
            self.setUp()
            with self.subTest(mutate=mutate),self.assertRaises(m.RepairError): self.run_repair(mutate=mutate)
            self.api.fastboot.assert_not_called()

    def test_partial_flash_failure_stops_without_changing_active_slot(self):
        self.api.fastboot.side_effect=RuntimeError('remote FAILED')
        with self.assertRaisesRegex(m.RepairError,'Keep active slot A'):
            self.run_repair(parts=('init_boot','recovery'))
        self.assertEqual(self.api.fastboot.call_count,1)

if __name__=='__main__':unittest.main()
