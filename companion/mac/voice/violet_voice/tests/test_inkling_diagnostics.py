"""Native stderr survives the adapter's generic-error boundary."""
import os
from pathlib import Path
import subprocess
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


OOM_LINE = "Metal: Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)"


class DrainedWorkerTests(unittest.TestCase):
    """The path the real server takes: the session starts its worker through ``self.popen``, and the
    patch drains the worker's stderr on a thread. The fake drives a real child process. The real
    NativeSession (nanoattention's inkling_adapter.py) is not in this repository, so its shape here is
    what the patch assumes; a session of another shape must still start (the last test)."""

    def adapter(self, script, *, uses_popen=True):
        class Session:
            fail = True

            def __init__(self):
                self.process = None
                self.stderr = None  # nothing for the fallback to read: only the drain can see the error
                if uses_popen:
                    self.popen = subprocess.Popen

            def __enter__(self):
                if uses_popen:
                    self.process = self.popen([sys.executable, "-c", script], stdout=subprocess.DEVNULL)
                return self

            def close(self):
                if self.process is not None:
                    self.process.wait(10)

            def request(self, payload):
                if not self.fail:
                    return {"ok": True}
                if self.process is not None:
                    self.process.wait(10)
                raise RuntimeError("native JSONL exchange failed")

        class AdapterError(Exception):
            pass

        class Handler:
            def do_GET(self):
                self.fell_through = True

        adapter = SimpleNamespace(NativeSession=Session, AdapterError=AdapterError,
                                  base=SimpleNamespace(Handler=Handler))
        _patch_worker_diagnostics(adapter)
        return adapter

    def recorded(self, adapter):
        output = []
        handler = adapter.base.Handler()
        handler.path = "/violet/runtime-error"
        handler.authenticated = lambda: True
        handler.json_response = lambda status, body: output.append((status, body))
        handler.do_GET()
        return output

    def test_the_drain_sees_the_error_caps_the_tail_and_close_ends_it(self):
        # 200 KB of noise, then the error, on the child's stderr.
        script = f"import sys; sys.stderr.write('x' * 200000); sys.stderr.write({OOM_LINE!r}); sys.stderr.flush()"
        adapter = self.adapter(script)
        session = adapter.NativeSession().__enter__()
        self.assertIsNotNone(session.process.stderr, "the worker's stderr was not redirected to the drain")
        with self.assertRaises(adapter.AdapterError) as raised:
            session.request({})
        self.assertEqual(raised.exception.args, (METAL_OOM_MESSAGE, 502))
        self.assertEqual(len(session._diagnostic_tail), 65536)
        self.assertTrue(bytes(session._diagnostic_tail).endswith(OOM_LINE.encode()))
        self.assertEqual(self.recorded(adapter), [(200, {"error": METAL_OOM_MESSAGE, "code": "metal_out_of_memory"})])
        session.close()
        self.assertFalse(session._diagnostic_thread.is_alive())
        self.assertTrue(session._diagnostic_pipe.closed)
        self.assertIs(session.popen, subprocess.Popen)  # the session's own launcher is put back

    def test_a_later_success_clears_the_recorded_error(self):
        adapter = self.adapter(f"import sys; sys.stderr.write({OOM_LINE!r})")
        session = adapter.NativeSession().__enter__()
        self.addCleanup(session.close)
        with self.assertRaises(adapter.AdapterError):
            session.request({})
        self.assertEqual(self.recorded(adapter)[0][1]["code"], "metal_out_of_memory")
        session.fail = False
        self.assertEqual(session.request({}), {"ok": True})
        self.assertEqual(self.recorded(adapter), [(200, {"error": None, "code": None})])

    def test_a_worker_that_fails_for_another_reason_is_not_called_out_of_memory(self):
        adapter = self.adapter("import sys; sys.stderr.write('Session failed: MetalFailure')")
        session = adapter.NativeSession().__enter__()
        self.addCleanup(session.close)
        with self.assertRaisesRegex(RuntimeError, "native JSONL exchange"):
            session.request({})
        self.assertEqual(self.recorded(adapter), [(200, {"error": None, "code": None})])

    def test_a_session_without_popen_still_starts_and_fails_as_itself(self):
        adapter = self.adapter("", uses_popen=False)
        session = adapter.NativeSession()
        self.assertIs(session.__enter__(), session)
        self.assertFalse(hasattr(session, "_diagnostic_thread"))
        with self.assertRaisesRegex(RuntimeError, "native JSONL exchange"):
            session.request({})
        session.close()

    def test_other_paths_and_unauthenticated_requests_reach_the_adapter(self):
        adapter = self.adapter("")
        for path, authenticated in (("/v1/models", True), ("/violet/runtime-error", False)):
            handler = adapter.base.Handler()
            handler.path, handler.authenticated = path, lambda: authenticated
            handler.json_response = lambda *_: self.fail("answered by the patch")
            handler.do_GET()
            self.assertTrue(handler.fell_through)


class SpokenReplyTests(unittest.TestCase):
    """A spoken reply skips Inkling's thinking: the prompt is prefilled with the start of a text answer."""

    def adapter(self):
        from inkling_server import _patch_spoken_replies, ANSWER
        seen = {}

        class Tokenizer:
            def apply_chat_template(self, messages, **kwargs):
                return "PROMPT"

        class InklingBackend:
            def __init__(self):
                self.tokenizer = Tokenizer()

            def prepare(self, payload):
                seen["payload"] = dict(payload)
                return self.tokenizer.apply_chat_template([])

        base = SimpleNamespace(parse_completion=lambda text, tools, **kw: text)
        adapter = SimpleNamespace(InklingBackend=InklingBackend, base=base)
        _patch_spoken_replies(adapter)
        return adapter, InklingBackend(), seen, ANSWER

    def test_none_prefills_the_answer_and_the_parser_gets_it_back(self):
        adapter, backend, seen, answer = self.adapter()
        self.assertEqual(backend.prepare({"messages": [], "reasoning_effort": "none"}), "PROMPT" + answer)
        self.assertNotIn("reasoning_effort", seen["payload"])  # the pinned adapter refuses the key
        self.assertEqual(backend.prepare({"messages": []}), "PROMPT")  # only that request
        self.assertEqual(adapter.base.parse_completion("Paris.", None), answer + "Paris.")
        self.assertEqual(adapter.base.parse_completion(answer + "Hi", None), answer + "Hi")

    def test_tools_still_think(self):
        _, backend, _, _ = self.adapter()
        self.assertEqual(backend.prepare({"messages": [], "tools": [{}], "reasoning_effort": "none"}), "PROMPT")


if __name__ == "__main__":
    unittest.main()
