"""Host-independent tests for the native app packaging boundary."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import build_native


class NativeBuildTests(unittest.TestCase):
    def test_rejects_missing_source_and_invalid_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with self.assertRaisesRegex(ValueError, "source folder"):
                build_native.build(root / "missing", root / "app.pkg", "aarch64")
            with self.assertRaisesRegex(ValueError, "output file"):
                build_native.build(root, root / "main.c", "aarch64")
            with self.assertRaisesRegex(ValueError, "only to Rust"):
                build_native.build(root, root / "app.pkg", "aarch64", "app")

    def test_rejects_mismatched_elf_without_overwriting_package(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "app.pkg"
            output.write_bytes(b"previous")
            with patch.object(build_native, "WINDOWS", root), patch.object(build_native, "c_binary", return_value=b"invalid"), patch.object(build_native.elf_check, "elf_arch", return_value="aarch32"):
                with self.assertRaisesRegex(ValueError, "matching ARM"):
                    build_native.build(root, output, "aarch64")
            self.assertEqual(output.read_bytes(), b"previous")

    def test_rust_link_flags_require_static_pie_and_relro(self):
        for arch in build_native.ARCHES.values():
            flags = build_native.rust_flags(arch, Path("lld"), Path("crt"), Path("seal.o"))
            for arg in ("link-arg=-pie", "link-arg=--no-dynamic-linker", "link-arg=-static", "link-arg=text", "link-arg=relro", "link-arg=seal.o"):
                self.assertIn(arg, flags)


if __name__ == "__main__":
    unittest.main()
