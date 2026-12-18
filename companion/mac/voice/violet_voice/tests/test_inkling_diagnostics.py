"""Native stderr survives the adapter's generic-error boundary."""
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from inkling_server import _patch_worker_diagnostics, METAL_OOM_MESSAGE


class DiagnosticsTests(unittest.TestCase):
    def adapter(self, diagnostic):
        class Session:
            def request(self, payload):
                raise RuntimeError("native JSONL exchange failed")
        class AdapterError(Exception):
            pass
        class Handler:
            def do_GET(self):
                pass
        adapter = SimpleNamespace(NativeSession=Session, AdapterError=AdapterError,
                                  base=SimpleNamespace(Handler=Handler))
        _patch_worker_diagnostics(adapter)
        session = Session()
        session.stderr = tempfile.TemporaryFile()
        session.stderr.write(diagnostic)
        session.stderr.flush()
        self.addCleanup(session.stderr.close)
        return adapter, session

    def test_confirmed_oom_is_specific_and_status_persists(self):
        adapter, session = self.adapter(b"Metal: Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)")
        offset = session.stderr.tell()
        with self.assertRaisesRegex(adapter.AdapterError, "Metal: Insufficient Memory"):
            session.request({})
        self.assertEqual(session.stderr.tell(), offset)
        output = []
        handler = adapter.base.Handler()
        handler.path = "/violet/runtime-error"
        handler.authenticated = lambda: True
        handler.json_response = lambda status, body: output.append((status, body))
        handler.do_GET()
        self.assertEqual(output, [(200, {"error": METAL_OOM_MESSAGE, "code": "metal_out_of_memory"})])

    def test_generic_metal_failure_is_not_called_oom(self):
        adapter, session = self.adapter(b"Session failed: MetalFailure")
        with self.assertRaisesRegex(RuntimeError, "native JSONL exchange"):
            session.request({})


if __name__ == "__main__":
    unittest.main()
