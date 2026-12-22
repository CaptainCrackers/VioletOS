import io
import json
from pathlib import Path
import struct
import tempfile
import time
import unittest

from embedded_emulator import FRAME_BYTES, FRAME_HEADER, FrameBuffer, MAX_INPUT_LINE, read_input


class EmbeddedProtocolTests(unittest.TestCase):
    def test_large_unicode_and_recovery_after_oversize(self):
        large = json.dumps({"kind": "text", "text": "😀" * 4096}, ensure_ascii=False).encode() + b"\n"
        self.assertGreater(len(large), 16384)
        valid = b'{"kind":"home"}\n'
        stream = io.BytesIO(large + b"x" * (MAX_INPUT_LINE + 100) + b"\n" + valid)
        self.assertEqual(read_input(stream), large)
        self.assertEqual(read_input(stream), b"")
        self.assertEqual(read_input(stream), valid)
        self.assertIsNone(read_input(stream))

    def test_partial_input_waits_without_losing_record(self):
        stream = io.BytesIO(b'{"kind":"home"}')
        self.assertIsNone(read_input(stream))
        self.assertEqual(stream.tell(), 0)
        stream.seek(0, 2)
        stream.write(b"\n")
        stream.seek(0)
        self.assertEqual(read_input(stream), b'{"kind":"home"}\n')

    def test_raw_frames_are_published_in_alternating_slots(self):
        class Frame:
            def __init__(self, byte):
                self.data = bytes([byte]) * FRAME_BYTES
            def tobytes(self):
                return self.data
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "frame.raw"
            frames = FrameBuffer(path)
            try:
                for sequence, value in [(1, 31), (2, 75), (3, 109)]:
                    frames.publish(Frame(value))
                    with path.open("rb") as stream:
                        generation, slot = struct.unpack("<QQ", stream.read(FRAME_HEADER))
                        self.assertEqual(generation, sequence)
                        stream.seek(FRAME_HEADER + slot * FRAME_BYTES)
                        self.assertEqual(stream.read(FRAME_BYTES), bytes([value]) * FRAME_BYTES)
            finally:
                frames.close()


if __name__ == "__main__":
    unittest.main()
