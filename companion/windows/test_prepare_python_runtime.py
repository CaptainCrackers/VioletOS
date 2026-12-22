import gzip
import struct
import unittest

from prepare_python_runtime import package_from_initfs


def record(name, data=b"", mode=0o100644):
    encoded = name.encode() + b"\0"
    values = (0, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(encoded), 0)
    header = b"070701" + b"".join(f"{value:08x}".encode() for value in values)
    prefix = header + encoded
    return prefix + bytes(-len(prefix) % 4) + data + bytes(-len(data) % 4)


def fixture():
    binary = bytearray(64)
    binary[:6] = b"\x7fELF\x02\x01"
    binary[18:20] = b"\xb7\x00"
    return b"".join((record("bin", mode=0o040755), record("lib", mode=0o040755),
                    record("lib/python3.12", mode=0o040755), record("bin/python3", binary, 0o100755),
                    record("lib/python3.12/violet-https-v1", b"1\n"),
                    record("lib/python3.12/violet.py", b"sdk"), record("lib/python3.12/violet_font.bin", b"font"),
                    record("lib/python3.12/os.py", b"stdlib"), record("apps/private", b"ignored")))


class RuntimePackageTest(unittest.TestCase):
    def test_extracts_only_python(self):
        archive = fixture() + record("TRAILER!!!", mode=0)
        data = package_from_initfs(archive)
        self.assertEqual(data[:4], b"VGZ1")
        self.assertEqual(struct.unpack("<I", data[4:8])[0], len(data) - 8)
        raw = gzip.decompress(data[8:])
        self.assertIn(b"bin/python3\0", raw)
        self.assertNotIn(b"apps/private", raw)
        self.assertNotIn(b"ignored", raw)
        self.assertEqual(data, package_from_initfs(archive))

    def test_rejects_truncated_or_unsafe_records(self):
        with self.assertRaises(ValueError):
            package_from_initfs(fixture())
        with self.assertRaises(ValueError):
            package_from_initfs(fixture() + record("lib/python3.12/../outside", b"unsafe") + record("TRAILER!!!", mode=0))
        with self.assertRaises(ValueError):
            package_from_initfs(fixture() + record("lib/python3.12/violet.py", b"duplicate") + record("TRAILER!!!", mode=0))


if __name__ == "__main__":
    unittest.main()
