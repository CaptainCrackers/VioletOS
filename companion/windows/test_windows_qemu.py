import struct
import tempfile
import unittest
from pathlib import Path
from emulator import FRAME_ADDR, FRAME_BYTES, read_frame_snapshot
from emulator_audio import (
    AudioRing,
    SOUND_PAGE,
    SOUND_MAGIC,
    MIC_OFFSET,
    SPEAKER_OFFSET,
)
from emulator_keyboard import (
    KeyboardRing,
    HOST,
    GUEST,
    COMMANDS,
    EVENTS,
    MAGIC,
    VERSION,
)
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


class FrameSnapshotTests(unittest.TestCase):
    class RAM:
        def __init__(self, changes):
            self.sequence = 7
            self.changes = changes
            self.acks = []

        def word(self, address):
            assert address == FRAME_ADDR + FRAME_BYTES + 12
            return self.sequence

        def read(self, address, length):
            assert (address, length) == (FRAME_ADDR, FRAME_BYTES)
            pixels = bytes([self.sequence])
            if self.changes:
                self.changes -= 1
                self.sequence += 1
            return pixels

        def put(self, address, value):
            assert address == FRAME_ADDR + FRAME_BYTES + 16
            self.acks.append(value)

    def test_retries_changed_sequence_before_acknowledging(self):
        ram = self.RAM(changes=1)
        self.assertEqual(read_frame_snapshot(ram), (8, b"\x08"))
        self.assertEqual(ram.acks, [8])

    def test_never_acknowledges_unstable_frame(self):
        ram = self.RAM(changes=4)
        self.assertIsNone(read_frame_snapshot(ram))
        self.assertEqual(ram.acks, [])


class KeyboardTests(unittest.TestCase):
    class RAM:
        def __init__(self):
            self.data = {}

        def write(self, addr, content):
            for offset, byte in enumerate(content):
                self.data[addr + offset] = byte

        def read(self, addr, size):
            return bytes(self.data.get(addr + offset, 0) for offset in range(size))

        def put(self, addr, value):
            self.write(addr, struct.pack("<I", value))

    def test_ordered_utf8_and_key_acknowledgements(self):
        ram = self.RAM()
        keyboard = KeyboardRing(ram)
        self.assertFalse(keyboard.text("early"))
        ram.write(GUEST, struct.pack("<5I", MAGIC, VERSION, keyboard.session, 2, 2))
        self.assertTrue(keyboard.text("héllo"))
        self.assertTrue(keyboard.key("BackSpace"))
        self.assertTrue(keyboard.key("Return"))
        for i, expected in enumerate(
            ((3, 0, 0, "héllo".encode()), (4, 0x12A, 2, b""), (4, 0x128, 2, b""))
        ):
            keyboard.poll()
            header = struct.unpack("<IHHIIQHH", ram.read(COMMANDS + i * 512, 28))
            req, op, _, arg0, arg1, _, size, _ = header
            self.assertEqual(
                (op, arg0, arg1, ram.read(COMMANDS + i * 512 + 28, size)), expected
            )
            self.assertEqual(struct.unpack("<I", ram.read(HOST + 16, 4))[0], i + 1)
            ram.write(EVENTS + i * 256, struct.pack("<IHHIi", i + 1, 1, 0, req, 0))
            ram.put(GUEST + 24, i + 1)
            ram.put(GUEST + 28, i + 1)
            # The polling loop may immediately publish the next command.
        keyboard.poll()
        self.assertTrue(keyboard.idle)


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


class FakeSoundGuest:
    def __init__(self):
        self.memory = bytearray(11 * 4096)
        self.put(SOUND_PAGE + 8, SOUND_MAGIC)
        self.put(SOUND_PAGE + 24, 48000)
        self.put(SOUND_PAGE + 28, 8192)

    def read(self, address, size):
        start = address - SOUND_PAGE
        return bytes(self.memory[start : start + size])

    def write(self, address, data):
        start = address - SOUND_PAGE
        self.memory[start : start + len(data)] = data

    def put(self, address, value):
        self.write(address, struct.pack("<I", value))


class AudioRingTests(unittest.TestCase):
    def test_microphone_requires_guest_permission_and_wraps(self):
        guest = FakeSoundGuest()
        ring = AudioRing(guest)
        self.assertFalse(ring.wants_mic())
        ring.capture(b"abcd")
        self.assertEqual(ring.controls()[13], 0)
        guest.put(SOUND_PAGE + 12 * 4, 1)
        guest.put(SOUND_PAGE + 13 * 4, 4095)
        ring.capture(b"abcd")
        self.assertEqual(ring.controls()[13], 4097)
        self.assertEqual(guest.read(SOUND_PAGE + MIC_OFFSET + 8190, 2), b"ab")
        self.assertEqual(guest.read(SOUND_PAGE + MIC_OFFSET, 2), b"cd")

    def test_speaker_wrap_and_underrun(self):
        guest = FakeSoundGuest()
        ring = AudioRing(guest)
        guest.put(SOUND_PAGE + 5 * 4, 8191)
        self.assertEqual(ring.playback(1), bytes(4))
        guest.write(SOUND_PAGE + SPEAKER_OFFSET + 8191 * 4, b"abcd")
        guest.write(SOUND_PAGE + SPEAKER_OFFSET, b"efgh")
        guest.put(SOUND_PAGE + 5 * 4, 8193)
        self.assertEqual(ring.playback(3), b"abcdefgh" + bytes(4))
        self.assertEqual(ring.playback(1), bytes(4))


if __name__ == "__main__":
    unittest.main()
