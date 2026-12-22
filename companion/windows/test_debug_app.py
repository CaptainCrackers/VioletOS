import struct
import unittest
from types import SimpleNamespace

from debug_app import LOG_SIZE, diagnostic_from_log, guest_log_since


class DebugAppTests(unittest.TestCase):
    def test_fresh_diagnostics_only(self):
        self.assertIsNone(diagnostic_from_log("Agent connected\napp ready"))
        diagnostic = "Traceback (most recent call last):\n  File main.py, line 2\nNameError: missing\n"
        self.assertEqual(diagnostic_from_log("guest started\n" + diagnostic), diagnostic)
        self.assertEqual(diagnostic_from_log("misc\nRuntimeError: broken\n"), "RuntimeError: broken")
        self.assertIn("exited", diagnostic_from_log("[open] started /bin/python3 as pid 5\npython3 (pid 5) exited with status 0\n"))

    def test_log_cursor_reads_only_new_bytes(self):
        raw = bytearray(LOG_SIZE)
        struct.pack_into("<I", raw, 4, 9)
        raw[8:17] = b"old fresh"
        guest = SimpleNamespace(ram=SimpleNamespace(read=lambda *_: bytes(raw)))
        self.assertEqual(guest_log_since(guest, 4), (9, "fresh"))
        self.assertEqual(guest_log_since(guest, 9), (9, ""))

    def test_wrapped_log_cursor(self):
        raw = bytearray(LOG_SIZE)
        capacity = LOG_SIZE - 8
        count = capacity + 3
        struct.pack_into("<I", raw, 4, count)
        raw[-2:] = b"ab"
        raw[8:11] = b"cde"
        guest = SimpleNamespace(ram=SimpleNamespace(read=lambda *_: bytes(raw)))
        self.assertEqual(guest_log_since(guest, count - 5), (count, "abcde"))


if __name__ == "__main__":
    unittest.main()
