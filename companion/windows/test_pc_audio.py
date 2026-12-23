import struct
import time
import unittest

from pc_audio import LocalAudioRing


class LocalAudioTests(unittest.TestCase):
    def test_pause_resume_and_segment_receipt(self):
        ring = LocalAudioRing()
        ring.play(7, struct.pack("<hh", 100, -200))
        ring.control("pause")
        self.assertEqual(ring.playback(4), bytes(16))
        ring.control("resume")
        self.assertEqual(ring.playback(4), struct.pack("<8h", 100, 100, 100, 100, -200, -200, -200, -200))
        self.assertIsNone(ring.receipt())
        ring.completed_at = time.monotonic() - 1
        self.assertEqual(ring.receipt(), 7)
        self.assertIsNone(ring.receipt())

    def test_interruption_discards_old_samples_and_receipts(self):
        ring = LocalAudioRing()
        ring.play(9, struct.pack("<h", 123))
        ring.playback(2)
        ring.control("stop")
        self.assertIsNone(ring.receipt())
        self.assertEqual(ring.playback(2), bytes(8))
        ring.play(10, struct.pack("<h", 321))
        self.assertEqual(ring.playback(2), struct.pack("<4h", 321, 321, 321, 321))

    def test_capture_queue_is_bounded(self):
        ring = LocalAudioRing()
        for _ in range(100):
            ring.capture(bytes(640))
        self.assertEqual(ring.mic.qsize(), 32)


if __name__ == "__main__":
    unittest.main()
