"""The Mac's own warm-up of the shared speech models, against a fake daemon on a real socket."""
import io
import os
import shutil
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from violet_voice import warm
from violet_voice.model_daemon import Engine, ModelServer, WorkerConnection
from violet_voice.runtime import Runtime
from violet_voice.voice_identity import DEFAULT_VOICE


class FakeModels:
    def __init__(self, fail=None):
        self.calls = []
        self.fail = fail

    def load_listener(self):
        self.calls.append("listener")
        if self.fail == "listener":
            raise MemoryError("[metal] Insufficient Memory")

    def load_voice(self, voice):
        self.calls.append("voice:" + voice)
        if self.fail == "voice":
            raise ValueError(f"Unknown voice {voice!r}")
        return voice


class WarmTests(unittest.TestCase):
    def daemon(self, models):
        # sun_path is short: a private folder under /tmp, as the app makes
        directory = tempfile.mkdtemp(prefix="vw-", dir="/tmp")
        self.addCleanup(shutil.rmtree, directory, True)
        path = os.path.join(directory, "models.sock")
        runtime = Runtime(gpu=False)
        server = ModelServer(path, Engine(runtime, models))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def stop():
            server.shutdown()
            server.server_close()
            runtime.stop()
        self.addCleanup(stop)
        return path

    def test_loads_listener_then_the_default_voice_and_leaves_them_loaded(self):
        models = FakeModels()
        path = self.daemon(models)
        self.assertEqual(warm.main([path]), 0)
        self.assertEqual(models.calls, ["listener", "voice:" + DEFAULT_VOICE])
        # a later worker finds the daemon still serving: the warm-up's leaving ended nothing
        later = WorkerConnection.connect(path, timeout=2)
        self.addCleanup(later.close)
        self.assertEqual(later.call("load_voice", voice="zoey")["voice"], "zoey")

    def test_a_named_voice_is_the_one_loaded(self):
        models = FakeModels()
        self.assertEqual(warm.main([self.daemon(models), "ember"]), 0)
        self.assertEqual(models.calls[-1], "voice:ember")

    def test_a_load_that_fails_is_status_one_with_the_reason(self):
        for fail, said in (("listener", "Insufficient Memory"), ("voice", "Unknown voice")):
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(warm.main([self.daemon(FakeModels(fail=fail))]), 1)
            self.assertIn(said, err.getvalue())

    def test_no_daemon_fails_after_its_wait_and_does_not_hang(self):
        with self.assertRaises(OSError):
            warm.warm("/tmp/vw-nothing-here/models.sock", timeout=0.2)

    def test_no_socket_named_is_a_usage_error(self):
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(warm.main([]), 2)


if __name__ == "__main__":
    unittest.main()
