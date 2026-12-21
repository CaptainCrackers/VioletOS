import tempfile
import unittest
from pathlib import Path
from windows_qemu import MemoryWindow, StateLock, dpapi, persistent_secret


class FakeGuest:
    def __init__(self):
        self.data = bytearray(range(32))
        self.reads = 0

    def read(self, address, length):
        self.reads += 1
        return bytes(self.data[address : address + length])

    def write(self, address, data):
        self.data[address : address + len(data)] = data


class WindowsHostTests(unittest.TestCase):
    def test_snapshot_batches_headers_and_writes_remain_visible(self):
        guest = FakeGuest()
        view = MemoryWindow(guest, 4, 16)
        view.begin_poll(0, 8)
        self.assertEqual(view[0:4], b"\x04\x05\x06\x07")
        self.assertEqual(view[4], 8)
        self.assertEqual(guest.reads, 1)
        view[2:4] = b"XY"
        self.assertEqual(view[2:4], b"XY")
        self.assertEqual(guest.data[6:8], b"XY")
        guest.data[8] = 0xA5
        view.begin_poll(0, 8)
        self.assertEqual(view[4], 0xA5)
        self.assertEqual(guest.reads, 2)

    def test_memory_window_rejects_out_of_range_and_resizing(self):
        view = MemoryWindow(FakeGuest(), 4, 16)
        for index in (slice(-1, 2), slice(0, 17), slice(0, 10, 2), 16):
            with self.assertRaises((ValueError, IndexError)):
                _ = view[index]
        with self.assertRaises(ValueError):
            view[0:4] = b"too long"

    def test_dpapi_and_persistent_state(self):
        fixture = b"synthetic test data"
        encrypted = dpapi(fixture, True)
        self.assertNotEqual(encrypted, fixture)
        self.assertEqual(dpapi(encrypted, False), fixture)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "root.dpapi"
            first = persistent_secret(path, 32)
            self.assertEqual(persistent_secret(path, 32), first)
            self.assertNotIn(first, path.read_bytes())

    def test_state_lock_excludes_other_handles(self):
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            with StateLock(state):
                with self.assertRaises(RuntimeError):
                    StateLock(state)
            with StateLock(state):
                pass


if __name__ == "__main__":
    unittest.main()
