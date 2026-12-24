import importlib.util
import math
import socket
import subprocess
import time
import random
import struct
import sys
from array import array
import tempfile
import unittest
from pathlib import Path

if sys.platform != "win32":
    # The repository runner executes files directly; unittest discovery imports them.
    if __name__ == "__main__":

        @unittest.skip("Windows-only native QEMU host")
        class WindowsOnly(unittest.TestCase):
            def test_windows_host(self):
                pass

        unittest.main()
    raise unittest.SkipTest("Windows-only native QEMU host")

from emulator import FRAME_ADDR, FRAME_BYTES, HEIGHT, WIDTH, STUDIO_PREFS, apply_studio_preferences, home_indicator, home_swipe_reports, read_frame_snapshot
from emulator_audio import (
    AudioRing,
    EchoCanceller,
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
    CAP_TELEMETRY,
    TF_FOCUSED,
    TF_LOCKED,
)
from windows_qemu import (MemoryWindow, StateLock, SerialTransport, dpapi,
                         persistent_secret, serial_listener)


class FakeGuest:
    def __init__(self):
        self.data = bytearray(range(32))
        self.reads = 0

    def read(self, address, length):
        self.reads += 1
        return bytes(self.data[address : address + length])

    def write(self, address, data):
        self.data[address : address + len(data)] = data


class EchoCancellationTests(unittest.TestCase):
    def test_reverse_stream_downmixes_and_resamples(self):
        stereo = array("h", [1200, 600] * 480).tobytes()
        mono = array("h", EchoCanceller.render_reference(stereo))
        self.assertEqual(len(mono), 160)
        self.assertTrue(all(sample == 900 for sample in mono))

    @unittest.skipUnless(
        importlib.util.find_spec("aec_audio_processing"),
        "install emulator requirements",
    )
    def test_delayed_echo_is_reduced_and_overlapping_speech_survives(self):
        rng = random.Random(123)
        rate = 16000
        samples = 8 * rate
        far = [
            int(
                6000 * math.sin(i * 0.13) * math.sin(i * 0.017)
                + rng.uniform(-2500, 2500)
            )
            for i in range(samples)
        ]
        near = [
            int(4000 * math.sin(i * 0.19) * math.sin(i * 0.007)) if i >= 4 * rate else 0
            for i in range(samples)
        ]
        # Simulated room: direct path at 40 ms and a reflected path at 42 ms.
        mic = [
            int(0.65 * far[i - 640] if i >= 640 else 0)
            + int(0.17 * far[i - 672] if i >= 672 else 0)
            + near[i]
            for i in range(samples)
        ]
        canceller = EchoCanceller()
        output = array("h")
        for offset in range(0, samples, 160):
            reference = array(
                "h", (v for sample in far[offset : offset + 160] for v in [sample] * 6)
            )
            canceller.render(reference.tobytes(), 0.02)
            output.frombytes(
                canceller.capture(
                    array("h", mic[offset : offset + 160]).tobytes(), 0.02
                )
            )

        def rms(values):
            return math.sqrt(sum(v * v for v in values) / len(values))

        # After convergence, require at least 20 dB attenuation of echo alone.
        self.assertLess(
            rms(output[2 * rate : 4 * rate]), rms(mic[2 * rate : 4 * rate]) / 10
        )
        # Measure the independent near-end signal, allowing for filter latency.
        clean = output[6 * rate : 7 * rate : 4]
        clean_rms = rms(clean)
        self.assertGreater(clean_rms, rms(near[6 * rate : 7 * rate : 4]) * 0.5)
        correlations = []
        for lag in range(0, 321, 4):
            reference = near[6 * rate - lag : 7 * rate - lag : 4]
            correlations.append(
                sum(x * y for x, y in zip(clean, reference))
                / (len(clean) * clean_rms * rms(reference))
            )
        self.assertGreater(max(correlations), 0.8)
        self.assertEqual(len(output), len(mic))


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


class HomeGestureTests(unittest.TestCase):
    def test_home_indicator_and_swipe(self):
        self.assertTrue(home_indicator(WIDTH // 2, HEIGHT - 10))
        self.assertFalse(home_indicator(0, HEIGHT - 10))
        self.assertFalse(home_indicator(WIDTH // 2, HEIGHT - 100))
        reports = home_swipe_reports()
        self.assertTrue(home_indicator(*reports[0][:2]))
        self.assertEqual(reports[-1], (0, 0, False))
        self.assertTrue(all(a[1] > b[1] for a, b in zip(reports[:-2], reports[1:-1])))
        self.assertTrue(all(report[2] for report in reports[:-1]))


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
        ram.write(GUEST, struct.pack("<5I", MAGIC, VERSION, keyboard.session, 2, 2 | CAP_TELEMETRY))
        self.recipient(ram, 42)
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

    @staticmethod
    def recipient(ram, pid, flags=TF_FOCUSED, sequence=2):
        ram.write(GUEST + 0x80, struct.pack("<III", sequence, flags, pid))
        ram.write(GUEST + 0xa0, b"notes\0".ljust(32, b"\0"))
        ram.write(GUEST + 0xc0, b"app\0".ljust(32, b"\0"))

    def test_paste_cancels_on_recipient_change_lock_and_focus_loss(self):
        for change in (lambda r, k: self.recipient(r, 43), lambda r, k: self.recipient(r, 42, TF_LOCKED), lambda r, k: self.recipient(r, 42, sequence=3), lambda r, k: k.cancel(), lambda r, k: r.put(GUEST + 8, k.session + 1)):
            ram = self.RAM()
            keyboard = KeyboardRing(ram)
            ram.write(GUEST, struct.pack("<5I", MAGIC, VERSION, keyboard.session, 2, 2 | CAP_TELEMETRY))
            self.recipient(ram, 42)
            self.assertTrue(keyboard.text("x" * 80))
            keyboard.poll()
            self.assertEqual(keyboard.head, 1)
            change(ram, keyboard)
            ram.write(EVENTS, struct.pack("<IHHIi", 1, 1, 0, 1, 0))
            ram.put(GUEST + 24, 1)
            ram.put(GUEST + 28, 1)
            keyboard.poll()
            self.assertEqual(keyboard.head, 1)
            self.assertFalse(keyboard.queue)


class PrivateSerialTests(unittest.TestCase):
    def test_only_expected_child_can_connect(self):
        with tempfile.TemporaryDirectory() as directory, serial_listener() as listener:
            address = listener.getsockname()
            # A local connection arrives first. It must be closed without
            # exposing the guest serial channel or supplying its input.
            with socket.create_connection(address) as unexpected:
                unexpected.settimeout(2)
                code = (
                    "import socket,sys; "
                    "s=socket.create_connection(('127.0.0.1',int(sys.argv[1]))); "
                    "s.sendall(b'child'); s.recv(6); s.close()"
                )
                # Windows venv launchers delegate to a second process. Start the
                # interpreter directly so the child PID actually owns the socket.
                child = subprocess.Popen([sys._base_executable, "-c", code, str(address[1])],
                                         creationflags=subprocess.CREATE_NO_WINDOW)
                try:
                    log = Path(directory) / "uart.log"
                    serial = SerialTransport(listener, child, log)
                    listener.close()
                    try:
                        try:
                            self.assertEqual(unexpected.recv(1), b"")
                        except (ConnectionResetError, TimeoutError):
                            pass  # Windows may reset or defer closing an unaccepted socket.
                        deadline = time.monotonic() + 5
                        while log.stat().st_size < 5 and time.monotonic() < deadline:
                            time.sleep(.02)
                        self.assertEqual(log.read_bytes(), b"child")
                        serial.send(b"report")
                        self.assertEqual(child.wait(timeout=5), 0)
                        serial.reader.join(timeout=2)
                    finally:
                        serial.close()
                    self.assertEqual(log.read_bytes(), b"child")
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()


class WindowsHostTests(unittest.TestCase):
    def test_authenticated_tree_rejects_modified_or_extra_runtime_files(self):
        from emulator_trust import seal_tree, verify_tree, tree_digest
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "qemu.exe").write_bytes(b"verified executable")
            (root / "runtime.dll").write_bytes(b"verified library")
            with patch.dict("emulator_trust.PINNED_TREES", {"qemu": tree_digest(root)}):
                seal_tree(root, "qemu", "pinned archive")
                self.assertEqual(verify_tree(root, "qemu", "pinned archive"), "pinned archive")
                (root / "runtime.dll").write_bytes(b"replaced library")
                with self.assertRaises(ValueError):
                    verify_tree(root, "qemu", "pinned archive")
                (root / "runtime.dll").write_bytes(b"verified library")
                (root / "injected.dll").write_bytes(b"unexpected library")
                with self.assertRaises(ValueError):
                    verify_tree(root, "qemu", "pinned archive")

    def test_custom_image_cannot_claim_existing_profile(self):
        from emulator import bind_profile

        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            persistent_secret(state / "root-key.dpapi", 32)
            (state / "emulator.disk").touch()
            with self.assertRaises(ValueError):
                bind_profile(state, "custom-image")
            bind_profile(state, "official")
            with self.assertRaises(ValueError):
                bind_profile(state, "custom-image")

    def test_guest_board_bounds_and_rollback_floor(self):
        import hashlib
        import json
        from emulator import image_bundle, machine_args
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            image = root / "image"
            image.mkdir()
            plan = {"board": "qemu64", "cores": 4, "image": "qemu64.bin", "load": 0x48000000, "entry": 0x48000000}
            manifest = {"schemaVersion": 1, "arch": "aarch64", "memory": "1G", "board": "qemu64", "machine": "virt,gic-version=3", "cpu": "cortex-a53", "cores": 4, "imageDir": "image", "imagePlan": "image/qemu64.json", "initfs": "image/initfs.cpio"}
            def write_bundle():
                (image / "qemu64.json").write_text(json.dumps(plan), encoding="utf-8")
                manifest["sha256"] = {key: hashlib.sha256((image / name).read_bytes()).hexdigest() for key, name in (("imagePlan", "qemu64.json"), ("image", "qemu64.bin"), ("initfs", "initfs.cpio"))}
                (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            (image / "qemu64.bin").write_bytes(b"image")
            (image / "initfs.cpio").write_bytes(b"initfs")
            write_bundle()
            (image / "rollback-floor").write_text("7", encoding="ascii")
            with patch("emulator.ensure_disk"):
                args = machine_args(root, root, 12345)
            self.assertIn(f"loader,addr={0x47870004},data=7,data-len=4", args)
            (image / "rollback-floor").write_text("4294967296", encoding="ascii")
            with self.assertRaises(ValueError):
                machine_args(root, root, 12345)
            plan["entry"] = 0x48001000
            write_bundle()
            with self.assertRaises(ValueError):
                image_bundle(root)
            plan["entry"] = 0x48000000
            (image / "qemu64.bin").write_bytes(b"x" * (0x1000000 + 1))
            write_bundle()
            with self.assertRaises(ValueError):
                image_bundle(root)

    def test_existing_disk_without_key_is_never_given_new_secret(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "root-key.dpapi"
            with self.assertRaises(ValueError):
                persistent_secret(path, 32, existing=True)
            self.assertFalse(path.exists())

    def test_unexpected_disk_type_is_rejected(self):
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            (state / "emulator.disk").mkdir()
            with self.assertRaises(ValueError):
                StateLock(state)

    def test_studio_preferences_retry_after_initial_refusal(self):
        from types import SimpleNamespace
        from unittest.mock import Mock, patch

        guest = SimpleNamespace(ram=FakeGuest(), process=Mock())
        guest.process.poll.return_value = None
        with patch("emulator.push_memory", side_effect=[False, True]) as push, patch("emulator.time.sleep"):
            apply_studio_preferences(guest)
        self.assertEqual(push.call_count, 2)
        for call in push.call_args_list:
            self.assertEqual(call.args[1:], ("data/twin_prefs.blob", STUDIO_PREFS))

    def test_first_boot_reopens_guest_after_preferences_refused(self):
        from emulator import main, StudioPreferencesRefused
        from unittest.mock import Mock, patch

        first, second = Mock(), Mock()
        second.frame.return_value = (1, Mock())
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder)
            args = ["emulator.py", "--state", folder, "--screenshot", str(state / "screen.png")]
            with patch("sys.argv", args), patch("emulator.resolve_launch", return_value=(None, None, state, "official")), patch("emulator.Emulator", side_effect=[first, second]), patch(
                "emulator.apply_studio_preferences", side_effect=[StudioPreferencesRefused(), None]
            ) as apply, patch("emulator.time.sleep"):
                main()
            self.assertEqual(apply.call_count, 2)
            self.assertFalse((state / "studio-pending").exists())
            first.close.assert_called_once()
            second.close.assert_called_once()
            second.frame.return_value[1].save.assert_called_once()

    def test_reads_and_writes_remain_live(self):
        guest = FakeGuest()
        view = MemoryWindow(guest, 4, 16)
        self.assertEqual(view[0:4], b"\x04\x05\x06\x07")
        self.assertEqual(view[4], 8)
        self.assertEqual(guest.reads, 2)
        view[2:4] = b"XY"
        self.assertEqual(view[2:4], b"XY")
        self.assertEqual(guest.data[6:8], b"XY")
        guest.data[8] = 0xA5
        self.assertEqual(view[4], 0xA5)
        self.assertEqual(guest.reads, 4)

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
