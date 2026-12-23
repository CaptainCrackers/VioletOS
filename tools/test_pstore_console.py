import struct
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from types import SimpleNamespace

import moto

from pstore_console import CAPACITY, MAGIC, REGION_SIZE, parse_console, sanitize


def region(head, size, data=b"", magic=MAGIC):
    return (struct.pack("<III", magic, head, size) + data).ljust(REGION_SIZE, b"\0")


class PstoreConsoleTests(unittest.TestCase):
    def test_empty_and_current_prefix(self):
        self.assertEqual(parse_console(region(0, 0, b"old")), "")
        self.assertEqual(parse_console(region(3, 3, b"newstale")), "new")

    def test_full_ring_wrap(self):
        data = b"end" + b"x" * (CAPACITY - 6) + b"beg"
        self.assertEqual(parse_console(region(3, CAPACITY, data)), data[3:].decode() + "end")

    def test_bad_header(self):
        for raw in (b"", region(0, 0, magic=0), region(0, CAPACITY + 1), region(1, 2)):
            with self.subTest(length=len(raw)), self.assertRaises(ValueError):
                parse_console(raw)

    def test_archive_offline_and_refuse_overwrite(self):
        with TemporaryDirectory() as directory:
            source = Path(directory) / "dump.bin"
            archive = Path(directory) / "console.txt"
            source.write_bytes(region(5, 5, b"crash"))
            moto.cmd_pstore("--from-file", str(source), "--output", str(archive))
            self.assertEqual(archive.read_text(encoding="utf-8"), "crash")
            with self.assertRaises(SystemExit):
                moto.cmd_pstore("--from-file", str(source), "--output", str(archive))

    def test_usb_archive_excludes_stderr_and_refusals(self):
        with TemporaryDirectory() as directory:
            host = Path(directory) / "host"
            host.touch()
            archive = Path(directory) / "console.txt"
            with patch.object(moto, "HOST", host), patch.object(moto, "HOST_SOURCE", host):
                with patch.object(moto.subprocess, "run", return_value=SimpleNamespace(
                        returncode=0, stdout=b"fault\n", stderr=b"Connected")):
                    moto.cmd_pstore("--output", str(archive))
                self.assertEqual(archive.read_text(encoding="utf-8"), "fault\n")
                with patch.object(moto.subprocess, "run", return_value=SimpleNamespace(
                        returncode=4, stdout=b"private", stderr=b"")), self.assertRaises(SystemExit):
                    moto.cmd_pstore("--output", str(archive.with_suffix(".refused")))
                self.assertFalse(archive.with_suffix(".refused").exists())

    def test_sanitization(self):
        self.assertEqual(sanitize(b"fault\n\t\xff\x1b[31m\0"), "fault\n\t\ufffd[31m")
        self.assertEqual(sanitize("a\u202eb".encode()), "ab")


if __name__ == "__main__":
    unittest.main()
