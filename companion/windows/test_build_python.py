import tempfile
import unittest
from pathlib import Path
from build_python import build


class WindowsPythonBuildTests(unittest.TestCase):
    def test_builds_source_with_upstream_manifest_trailer(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "main.py").write_text("print('hello')\n", encoding="utf-8")
            (root / "manifest.txt").write_text("caps: audio-out # app beeps\n", encoding="utf-8")
            output = build(root, root / "out" / "hello", check=True)
            data = output.read_bytes()
            self.assertEqual(data, b"#!/bin/python3\nprint('hello')\ncaps: audio-out\n\x10\x00VMF1")

    def test_multifile_bundle_is_deterministic_and_checks_imports(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / "app"
            root.mkdir()
            (root / "main.py").write_text("from helper import VALUE\nassert VALUE == 'hello'\nassert open('asset.txt').read() == 'asset'\n", encoding="utf-8")
            (root / "helper.py").write_text("VALUE = 'hello'\n", encoding="utf-8")
            (root / "asset.txt").write_text("asset", encoding="utf-8")
            (root / "manifest.txt").write_text("caps: net # HTTP\n", encoding="utf-8")
            output = build(root, Path(folder) / "app.vbdl", check=True, bundle=True)
            data = output.read_bytes()
            self.assertTrue(data.startswith(b"VBDL1\0\0\0"))
            self.assertIn(b"helper.py", data)
            self.assertIn(b"asset.txt", data)
            self.assertIn(b"caps: net\n", data)
            self.assertEqual(data, build(root, output, bundle=True).read_bytes())

    def test_invalid_source_does_not_write_output(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "main.py").write_text("def broken(\n", encoding="utf-8")
            with self.assertRaises(SyntaxError):
                build(root, root / "out")
            self.assertFalse((root / "out").exists())

    def test_wrong_shebang_is_refused(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "main.py").write_text("#!/usr/bin/python3\nprint('hello')\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                build(root, root / "out")


if __name__ == "__main__":
    unittest.main()
