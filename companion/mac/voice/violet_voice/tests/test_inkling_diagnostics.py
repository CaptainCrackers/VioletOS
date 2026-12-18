"""Native stderr survives the adapter's generic-error boundary."""
import json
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
    """A spoken reply skips Inkling's thinking and leaves token by token."""

    def adapter(self):
        from inkling_server import _patch_spoken_replies, ANSWER
        seen = {}

        class Tokenizer:
            def apply_chat_template(self, messages, **kwargs):
                return "PROMPT"

            def decode(self, ids, **kwargs):
                return "".join(chr(t) for t in ids)

        class Handler:
            def do_GET(self):
                pass

            def do_POST(self):
                pass

        class InklingBackend:
            def __init__(self):
                self.tokenizer = Tokenizer()

            def prepare(self, payload):
                seen["payload"] = dict(payload)
                return dict(text=self.tokenizer.apply_chat_template([]))

            def execute(self, plan):
                if hasattr(self, "run"):
                    return self.run(plan)
                return "buffered"

        def sse_events(result, include_usage=True):
            yield dict(choices=[dict(delta=dict(role="assistant"))])
            yield dict(choices=[dict(delta=dict(content=result["choices"][0]["message"]["content"]))])
            yield dict(choices=[dict(delta={}, finish_reason="stop")])

        base = SimpleNamespace(parse_completion=lambda text, tools, **kw: dict(content=text, finish_reason="stop"), Handler=Handler,
                               sse_events=sse_events, MODEL_ID="flint", NATIVE_CHUNK=65536, AdapterError=RuntimeError)
        adapter = SimpleNamespace(InklingBackend=InklingBackend, base=base)
        class Session:
            def request(self, payload):
                raise RuntimeError("worker failed")
        adapter.NativeSession = Session
        adapter.AdapterError = RuntimeError
        _patch_worker_diagnostics(adapter)
        _patch_spoken_replies(adapter)
        return adapter, InklingBackend(), seen, ANSWER

    def test_batch_retry(self):
        for mode in ("success", "twice", "partial", "other", "cancel"):
            with self.subTest(mode=mode):
                adapter, backend, seen, _ = self.adapter()
                backend.command = ["nano", "--context", "32768", "--knob", "batch=1024"]
                backend.closed = False
                calls = []

                def run(plan):
                    calls.append(backend.command[-1])
                    self.assertIsNone(adapter.violet_diagnostics["code"])
                    self.assertEqual(plan["violet_payload"]["messages"], ["full prompt"])
                    if len(calls) == 2 and mode == "success":
                        return "ok"
                    if mode == "other":
                        raise RuntimeError("unrelated")
                    plan["violet_sent"] = mode == "partial"
                    backend.closed = mode == "cancel"
                    worker = adapter.NativeSession()
                    worker._diagnostic_tail = OOM_LINE.encode()
                    worker.request({})

                backend.run = run
                plan = backend.prepare({"messages": ["full prompt"]})
                if mode == "success":
                    self.assertEqual(backend.execute(plan), "ok")
                    self.assertEqual(backend.command, ["nano", "--context", "32768", "--knob", "batch=512"])
                else:
                    with self.assertRaises(RuntimeError):
                        backend.execute(plan)
                twice = mode in ("success", "twice")
                self.assertEqual(calls, ["batch=1024", "batch=512"] if twice else ["batch=1024"])
                error = None if mode in ("success", "other") else "metal_out_of_memory"
                self.assertEqual(adapter.violet_diagnostics["code"], error)

    def test_none_prefills_the_answer_and_the_parser_gets_it_back(self):
        adapter, backend, seen, answer = self.adapter()
        self.assertEqual(backend.prepare({"messages": [], "reasoning_effort": "none"})["text"], "PROMPT" + answer)
        self.assertNotIn("reasoning_effort", seen["payload"])  # the pinned adapter refuses the key
        self.assertEqual(backend.prepare({"messages": []})["text"], "PROMPT")  # only that request
        self.assertEqual(adapter.base.parse_completion("Paris.", None)["content"], answer + "Paris.")
        self.assertEqual(adapter.base.parse_completion(answer + "Hi", None)["content"], answer + "Hi")

    def test_tools_still_think(self):
        _, backend, _, _ = self.adapter()
        plan = backend.prepare({"messages": [], "tools": [{}], "reasoning_effort": "none"})
        self.assertEqual(plan["text"], "PROMPT")
        self.assertEqual(backend.execute(plan), "buffered")

    def test_a_streamed_reply_leaves_in_steps_and_equals_one_long_request(self):
        import inkling_server
        adapter, backend, _, _ = self.adapter()
        reply = [ord(c) for c in "Paris is lovely."] + [0]  # 0: EOS

        class Worker:
            def __init__(self):
                self.cache, self.out, self.calls = 0, 0, []

            def request(self, r):
                self.calls.append(r)
                if r["reset"]:
                    self.cache, self.out = 0, 0
                if r["tokens"] and self.out:
                    assert r["tokens"] == [reply[self.out]], "fed the greedy token"
                    self.out += 1
                before = self.cache
                tokens = reply[self.out:self.out + r["max_tokens"]]
                self.out += len(tokens)
                self.cache = before + len(r["tokens"]) + len(tokens)
                logits = None
                if r["return_logits"] and self.out < len(reply):
                    logits = [0.0] * 128
                    logits[reply[self.out]] = 1.0
                return dict(tokens=tokens, cache_after=self.cache, final_logits=logits,
                            prefill_seconds=0.0, decode_seconds=0.0)

        sent = []
        handler = SimpleNamespace(wfile=SimpleNamespace(write=lambda b: sent.append(b), flush=lambda: None))
        backend.worker, backend.closed, backend.epoch, backend.eos = Worker(), False, 0, {0}
        backend.sequence, backend.failures, backend.abort = 0, 0, lambda: None
        plan = dict(violet_stream=handler, epoch=0, reused=0, suffix=[1, 2, 3], budget=64, reset=True,
                    ids=[1, 2, 3], tools=None)
        result = backend.execute(plan)
        deltas = [json.loads(b.decode()[5:])["choices"][0]["delta"]["content"] for b in sent]
        self.assertEqual("".join(deltas), "Paris is lovely.")
        self.assertEqual(deltas[0], "Paris is lovely."[:inkling_server.FIRST_TOKENS])
        self.assertGreater(len(deltas), 1)
        self.assertTrue(result["choices"][0]["message"]["content"].endswith("Paris is lovely."))
        self.assertEqual(backend.cached_ids, [1, 2, 3] + reply)
        # what the client was already sent is not sent again at the end
        events = list(adapter.base.sse_events(result))
        self.assertFalse(any("content" in e["choices"][0]["delta"] for e in events))


if __name__ == "__main__":
    unittest.main()
