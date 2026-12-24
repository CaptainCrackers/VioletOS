import json
import struct
import unittest
from types import SimpleNamespace

from emulator_smoke import (
    C64_MARKERS, COMMANDS, EVENTS, GUEST, HOST, LARGE_RESPONSE, LOG_CAPACITY, LOG_RING,
    MAGIC, VERSION, Control, check_c64, crash_records, read_log_delta,
)


class RAM:
    def __init__(self):
        self.data = {}
        self.command_seen = None
        self.response = {"ok": True}

    def write(self, address, data):
        self.data.update((address + i, value) for i, value in enumerate(data))

    def read(self, address, size):
        return bytes(self.data.get(address + i, 0) for i in range(size))

    def word(self, address):
        return struct.unpack("<I", self.read(address, 4))[0]

    def put(self, address, value):
        self.write(address, struct.pack("<I", value))
        if address != HOST + 0x10:
            return
        slot = COMMANDS + ((value - 1) % 128) * 512
        req, opcode, _, _, _, _, length, _ = struct.unpack("<IHHIIQHH", self.read(slot, 28))
        self.command_seen = opcode, self.read(slot + 28, length)
        body = json.dumps(self.response).encode()
        large = len(body) > 220
        if large:
            self.write(LARGE_RESPONSE, body)
            self.put(GUEST + 0x34, value)
        event = struct.pack("<IHHIiIIQHH", value, 1, int(large), req, 0, len(body) if large else 0, value if large else 0, 0, 0 if large else len(body), 0)
        self.write(EVENTS + ((value - 1) % 64) * 256, (event + (b"" if large else body)).ljust(256, b"\0"))
        self.put(GUEST + 24, value)
        self.put(GUEST + 28, value)


class SmokeTests(unittest.TestCase):
    def test_c64_requires_completion_and_own_clean_exit(self):
        marker = "\n".join(C64_MARKERS) + "\n"
        clean = "c64 (pid 9) exited with status 0"
        for missing in C64_MARKERS:
            with self.subTest(missing=missing), self.assertRaises(RuntimeError):
                check_c64(marker.replace(missing, "unexpected verdict") + clean, 9)
        self.assertIsNone(check_c64(marker + "other (pid 5) exited with status 0", 9))
        self.assertTrue(check_c64(marker + "c64 (pid 9) exited with status 0", 9))
        for log in ("c64 (pid 9) exited with status 0", marker + "c64 (pid 9) exited with status 1",
                    marker + "c64 (pid 9): fault 5 at pc 0x1111"):
            with self.subTest(log=log), self.assertRaises(RuntimeError):
                check_c64(log, 9)

    def test_control_reads_inline_and_large_responses(self):
        ram = RAM()
        ram.write(GUEST, struct.pack("<6I", MAGIC, VERSION, 42, 2, 4, 1))
        guest = SimpleNamespace(ram=ram, keyboard=SimpleNamespace(session=42), process=SimpleNamespace(poll=lambda: None))
        control = Control(guest)
        self.assertEqual(control.ready(), 1)
        self.assertEqual(control.command(5, "notes"), {"ok": True})
        self.assertEqual(ram.command_seen, (5, b"notes"))
        ram.response = {"apps": [{"name": "app" + str(i)} for i in range(20)]}
        self.assertEqual(control.command(7), ram.response)
        with self.assertRaises(ValueError):
            control.command(5, "../private")
        self.assertEqual(control.head, 2)

    def test_log_wrap_and_overwrite(self):
        ram = RAM()
        cursor = LOG_CAPACITY - 2
        ram.write(LOG_RING + cursor, b"ab")
        ram.write(LOG_RING, b"cd")
        ram.write(GUEST + 0x28, struct.pack("<Q", cursor + 4))
        self.assertEqual(read_log_delta(ram, cursor), (cursor + 4, "abcd", False))
        head, text, overrun = read_log_delta(ram, 0)
        self.assertTrue(overrun)
        self.assertEqual(len(text), LOG_CAPACITY)
        self.assertEqual(head, cursor + 4)

    def test_crash_records_exclude_other_apps_and_raw_text(self):
        text = "notes (pid 12): fault 5 at pc 0x1234\nsecret text\nnotes (pid 12) exited with status -1\nother (pid 3): fault 5 at pc 0x9999"
        self.assertEqual(crash_records(text, 12), [{"kind": "fault", "code": 5, "pc": "0x1234"}, {"kind": "exit", "status": -1}])


if __name__ == "__main__":
    unittest.main()
