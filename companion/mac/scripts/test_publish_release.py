"""Publish release routing with fake GitHub and Preview. No network or publication."""
import hashlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts import publish_release as release


class Publishing(unittest.TestCase):
    def test_python_and_native_publish_the_exact_tested_bytes(self):
        for python in (True, False):
            with self.subTest(python=python), tempfile.TemporaryDirectory() as td:
                root = Path(td) / 'phones' / 'device' / 'workspace'
                source = root / ('python' if python else 'apps') / 'bunnybounce'
                source.mkdir(parents=True)
                (source / ('main.py' if python else 'Cargo.toml')).write_text('pass')
                artifact = root / 'target' / 'program'
                artifact.parent.mkdir()
                data = b'#!/bin/python3\nimport violet\n' if python else b'\x7fELF\x02\x01' + bytes(12) + b'\xb7\x00' + bytes(44)
                # The manifest trailer is the same one accepted by the phone.
                manifest = b'caps: net\n'
                if python:
                    data += manifest + len(manifest).to_bytes(2, 'little') + b'VMF1'
                artifact.write_bytes(data)
                uploaded = []
                def run(args, **kw):
                    output = {}
                    if args[1:3] == ['api', 'user']:
                        output = {'login': 'owner'}
                    elif 'agent_build.py' in str(args):
                        output = {'ok': True, 'path': str(artifact)}
                    elif 'violet_emu.py' in str(args):
                        self.assertIn(str(artifact.resolve()), args)
                        self.assertIn('--launch', args)
                        output = {'ok': True}
                    elif args[1:3] == ['release', 'create']:
                        file = Path(args[4])
                        uploaded.append(file.name)
                        self.assertEqual(file.read_bytes(), data)
                        checksum = Path(args[5]).read_text()
                        self.assertIn(hashlib.sha256(data).hexdigest(), checksum)
                    elif args[1] == 'api':
                        output = {'html_url': 'https://github.com/owner/bunnybounce/releases/test',
                                  'assets': [{'name': uploaded[0], 'browser_download_url': 'https://example.test/app'}]}
                    return SimpleNamespace(returncode=0, stdout=json.dumps(output), stderr='')
                with patch.object(release.subprocess, 'run', side_effect=run), patch.object(release, 'share_app', return_value={'ok': True, 'repository': 'owner/bunnybounce'}), patch('urllib.request.urlopen', return_value=io.BytesIO(data)):
                    result = release.publish(root, 'bunnybounce', '', 'owner/bunnybounce', gh='gh')
                self.assertTrue(result['ok'])
                self.assertEqual(uploaded, ['bunnybounce-violet.py' if python else 'bunnybounce-violet-aarch64.elf'])

    def test_invalid_python_is_rejected(self):
        for data in (b'', b'<html>error</html>', b'print(1)', b'#!/bin/python3\n\xff', b'#!/bin/python3\nbroken(', b'VMF1', b'#!/bin/python3\npass\n\xff\xffVMF1'):
            with self.subTest(data=data), self.assertRaises((ValueError, SyntaxError, UnicodeError)):
                release.validate_python(data)

if __name__ == '__main__':
    unittest.main()
