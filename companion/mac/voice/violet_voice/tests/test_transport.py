"""PhoneTransport unit tests: python3 -m unittest companion/mac/voice/violet_voice/tests/test_transport.py"""
import sys
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
try:  # numpy comes with the voice server's packages, not with a bare Python (CI)
    import numpy as np
except ImportError:
    np = None
if np:  # transport needs numpy; any other failure to import it is a failure, not a skip
    from violet_voice import frames, transport  # noqa: E402


@unittest.skipUnless(np, "needs numpy")
class PhoneTransportTest(unittest.TestCase):
    def setUp(self):
        self.sent = []
        frames.put = lambda kind, data: self.sent.append(kind)
        frames.event = lambda **e: self.sent.append(e)
        self.t = transport.PhoneTransport()
        self.reports = []
        self.t.on_client = self.reports.append

    def test_offline_speech_counts_as_played(self):
        self.t.send_audio(3, np.zeros(480, dtype=np.float32))
        self.assertEqual(self.reports, [{"type": "played", "seg": 3, "samples": 480, "done": True, "dropped": True}])

    def test_a_stop_answered_in_time_reaches_server(self):
        self.t.set_online(True)
        self.t.send_audio(1, np.zeros(480, dtype=np.float32))
        self.t.send_control({"type": "stop"})
        self.t.report({"type": "stopped", "seg": 1, "samples": 100})
        self.assertEqual(self.reports, [{"type": "stopped", "seg": 1, "samples": 100}])

    def test_a_late_stop_never_cuts_the_next_reply(self):
        self.t.set_online(True)
        self.t.send_audio(1, np.zeros(480, dtype=np.float32))
        self.t.send_control({"type": "stop"})
        self.t.send_audio(2, np.zeros(480, dtype=np.float32))
        self.t.report({"type": "stopped", "seg": -1, "samples": 0})
        self.assertEqual(self.reports, [])
        self.t.report({"type": "played", "seg": 2, "samples": 480, "done": True})
        self.assertEqual(self.reports, [{"type": "played", "seg": 2, "samples": 480, "done": True}])

    def test_a_slow_link_gets_its_stops_answered_here(self):
        self.t.set_online(True)
        self.t.send_audio(1, np.zeros(480, dtype=np.float32))
        self.t.send_control({"type": "stop"})
        transport.time.monotonic, real = (lambda: real() + 2.5), transport.time.monotonic
        try:
            self.t.report({"type": "stopped", "seg": 1, "samples": 100})
        finally:
            transport.time.monotonic = real
        self.assertEqual(self.reports, [{"type": "stopped", "seg": 1, "samples": 100}])
        self.assertGreater(self.t.stop_s, transport.SLOW_STOP_S)
        self.reports.clear()
        self.t.send_audio(2, np.zeros(480, dtype=np.float32))
        self.t.send_control({"type": "stop"})
        self.assertEqual(self.reports, [{"type": "stopped", "seg": -1, "samples": 0, "local": True}])
        self.t.report({"type": "stopped", "seg": 2, "samples": 50})
        self.assertEqual(len(self.reports), 1)
        self.assertLess(self.t.stop_s, transport.SLOW_STOP_S)
        self.reports.clear()
        self.t.send_control({"type": "stop"})
        self.assertEqual(self.reports, [])

    def test_microphone_arrives_in_listener_frames(self):
        got = []
        self.t.on_mic = got.append
        self.t.mic((np.ones(700, dtype="<i2") * 1000).tobytes())
        self.t.mic((np.ones(400, dtype="<i2") * 1000).tobytes())
        self.assertEqual([len(f) for f in got], [512, 512])

    def test_mic_frames_do_not_span_a_reconnect(self):
        received = []
        self.t.on_mic = received.append
        self.t.set_online(True)
        self.t.mic(np.full(256, 12345, dtype="<i2").tobytes())
        self.t.set_online(False)
        self.t.set_online(True)
        self.t.mic(np.zeros(512, dtype="<i2").tobytes())
        self.assertEqual(len(received), 1)
        self.assertFalse(received[0].any())

    def test_dropping_the_phone_stops_what_was_playing(self):
        self.t.set_online(True)
        self.t.set_online(False)
        self.assertEqual(self.reports, [{"type": "stopped", "seg": -1, "samples": 0, "reason": "disconnected"}])


@unittest.skipUnless(np, "needs numpy")
class ListenerConnectionTest(unittest.TestCase):
    def test_silence_needs_no_gpu_and_a_disconnect_releases_the_active_stream(self):
        from violet_voice.bus import Bus
        from violet_voice.listener import FRAME, Listener
        from violet_voice.runtime import Runtime

        runtime = Runtime(gpu=False)
        models, stream_started = Mock(), threading.Event()
        def call(command, **args):
            if command == "stream_reset" and args["active"]:
                stream_started.set()
            return {"deltas": [], "pending": False, "queued": 0}
        models.call.side_effect = call
        listener = Listener(runtime, Bus(), lambda event: None, models)
        listener._vad = Mock(side_effect=lambda frame: float(frame.max()))
        try:
            listener.start()
            listener._consume(np.zeros(20 * FRAME, dtype=np.float32))
            models.call.assert_not_called()
            self.assertIsNone(listener._job)
            listener._consume(np.ones(3 * FRAME, dtype=np.float32))
            self.assertTrue(stream_started.wait(2))
            listener.stop()
            models.call.assert_called_with("stream_reset", active=False)
            self.assertFalse(listener.in_speech)
            models.reset_mock()
            listener.start()
            listener._consume(np.zeros(20 * FRAME, dtype=np.float32))
            models.call.assert_not_called()
        finally:
            listener.stop()
            runtime.stop()


if __name__ == "__main__":
    unittest.main()
