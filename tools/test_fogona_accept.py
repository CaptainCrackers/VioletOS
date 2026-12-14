"""No USB, network or real signing keys are used."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

import fogona_accept as accept
from test_fogona_repair_redteam import report_fixture


def write(path, value):
    raw = json.dumps(value).encode()
    path.write_bytes(raw)
    return hashlib.sha256(raw).hexdigest()


class Acceptance(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.stages = [root / str(i) for i in range(3)]
        self.evidence = root / 'log.json'
        self.serial = 'redteam-spare'
        self.log = dict(serial=self.serial, operator='Test operator', updates=[])
        bundles = {}
        for i, directory in enumerate(self.stages):
            active = 'bab'[i]
            (directory / 'verified').mkdir(parents=True)
            report = report_fixture(active)
            report['ownership'] = 'violet'
            report['verified_ranges'] = sorted(accept.repair.REQUIRED)
            report_hash = write(directory / 'verified/report.json', report)
            bundles[active] = dict(key_id=1, version=i + 19, image_sha256=str(i+1)*64,
                                   bundle_sha256=str(i+4)*64)
            if i == 0:
                bundles['a'] = bundles['b']
            receipt = dict(serial=self.serial, report_sha256=report_hash,
                           release_bundles=bundles, factory_zip_sha256=accept.repair.FACTORY_SHA256,
                           full_readback_verified=[name for name in report['verified_ranges']
                                                   if name[:-2] not in accept.repair.BOOTLOADERS])
            digest = write(directory / 'handoff.json', receipt)
            if i:
                self.log['updates'].append(dict(slot=active, version=i+19, receipt_sha256=digest,
                                                **dict.fromkeys(accept.CHECKS, True)))

    def verify(self):
        write(self.evidence, self.log)
        return accept.verify(self.serial, self.stages, self.evidence)

    def test_both_directions(self):
        self.assertEqual(self.verify()['final_slot'], 'b')

    def test_no_replay_or_wrong_unit(self):
        original = self.stages[2]
        self.stages[2] = self.stages[1]
        with self.assertRaises(accept.repair.RepairError):
            self.verify()
        self.stages[2] = original
        self.serial = 'wrong'
        self.log['serial'] = self.serial
        with self.assertRaises(accept.repair.RepairError):
            self.verify()

    def test_missing_or_failed_observation(self):
        for obs in self.log['updates']:
            for key in accept.CHECKS:
                for value in (False, 'yes', 1):
                    obs[key] = value
                    with self.assertRaises(accept.repair.RepairError):
                        self.verify()
                obs[key] = True

    def test_own_firmware_must_be_the_reviewed_build_and_never_change(self):
        def rewrite(*firmware):
            for i, (directory, digest) in enumerate(zip(self.stages, firmware)):
                receipt = json.loads((directory / 'handoff.json').read_text())
                for key in ('stock_build', 'firmware_sha256', 'factory_zip_sha256'):
                    receipt.pop(key, None)
                receipt.update(digest)
                found = write(directory / 'handoff.json', receipt)
                if i:
                    self.log['updates'][i - 1]['receipt_sha256'] = found
        june = dict(stock_build=accept.repair.JUNE_BUILD, firmware_sha256=accept.repair.JUNE_FIRMWARE_SHA256)
        pinned = dict(factory_zip_sha256=accept.repair.FACTORY_SHA256)
        rewrite(june, june, june)
        self.assertEqual(self.verify()['final_slot'], 'b')
        for bad in (dict(june, firmware_sha256='b' * 64), dict(june, stock_build='another'),
                    dict(june, **pinned), dict(june, firmware_sha256='short'), pinned, {}):
            rewrite(june, june, bad)
            with self.subTest(bad=bad), self.assertRaises((accept.repair.RepairError, KeyError)):
                self.verify()
        # Three readbacks that agree with each other are not enough.
        for bad in (dict(june, firmware_sha256='b' * 64), dict(factory_zip_sha256='c' * 64)):
            rewrite(bad, bad, bad)
            with self.subTest(all=bad), self.assertRaises(accept.repair.RepairError):
                self.verify()

    def test_bad_readback(self):
        path = self.stages[1] / 'verified/report.json'
        report = json.loads(path.read_text())
        report['verified_ranges'].remove('tz_a')
        digest = write(path, report)
        with self.assertRaises(accept.repair.RepairError):
            self.verify()
        path = self.stages[1] / 'handoff.json'
        receipt = json.loads(path.read_text())
        receipt['report_sha256'] = digest
        self.log['updates'][0]['receipt_sha256'] = write(path, receipt)
        with self.assertRaises(accept.repair.RepairError):
            self.verify()

    def test_changed_fallback_or_downgrade(self):
        path = self.stages[2] / 'handoff.json'
        original = path.read_text()
        for slot, field, value in [('a', 'bundle_sha256', 'c'*64), ('b', 'version', 18),
                                   ('b', 'key_id', 2), ('b', 'image_sha256', '2'*64)]:
            receipt = json.loads(original)
            receipt['release_bundles'][slot][field] = value
            self.log['updates'][1]['receipt_sha256'] = write(path, receipt)
            self.log['updates'][1]['version'] = receipt['release_bundles']['b']['version']
            with self.assertRaises(accept.repair.RepairError):
                self.verify()


if __name__ == '__main__':
    unittest.main()
