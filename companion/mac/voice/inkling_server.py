"""Launch Violet's pinned Inkling adapter for the lifetime of the Mac app."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import threading
import time
import uuid


def _is_quantized_checkpoint(checkpoint) -> bool:
    try:
        config = json.loads((Path(checkpoint) / "config.json").read_text())
    except Exception:
        return False
    return bool(config.get("quantization") or config.get("quantization_config"))


def _patch_quantized_knobs(inkling_adapter) -> None:
    """Disable bf16_linear_tile for quantized MLX Inkling checkpoints.

    nanoattention's inkling.json preset enables bf16_linear_tile=true for the
    BF16 dense projections of the official checkpoint, which produces
    NonFiniteLogits on mlx-community/Inkling-2-Mini-4bit.
    """
    orig_native_command = inkling_adapter.native_command

    def patched_native_command(binary, checkpoint, context, **kwargs):
        command = orig_native_command(binary, checkpoint, context, **kwargs)
        if _is_quantized_checkpoint(checkpoint):
            has_override = any(
                arg.startswith("bf16_linear_tile=")
                for i, arg in enumerate(command)
                if i > 0 and command[i - 1] == "--knob"
            )
            if not has_override:
                command = [*command, "--knob", "bf16_linear_tile=false"]
        return command

    inkling_adapter.native_command = patched_native_command


# The pinned adapter passes CHUNK to nano as its native prefill batch.
# This leaves both the context window and generation budget intact.
DEFAULT_BATCH = 1024
FALLBACK_BATCH = 512
METAL_OOM_MESSAGE = "Inkling ran out of GPU memory (Metal: Insufficient Memory)."


def _report_oom(adapter):
    state = adapter.violet_diagnostics
    state.update(error=METAL_OOM_MESSAGE, code="metal_out_of_memory")
    print(json.dumps(dict(event="runtime_error", **state)), flush=True)


def _patch_worker_diagnostics(adapter) -> None:
    """Preserve a confirmed GPU failure before NativeSession closes its tempfile."""
    session = adapter.NativeSession
    original_request = session.request
    original_get = adapter.base.Handler.do_GET
    state = {"error": None, "code": None}
    adapter.violet_diagnostics = state
    adapter.violet_request = threading.local()

    # Drain native stderr continuously into a bounded tail. The upstream
    # tempfile otherwise grows for the lifetime of a resident worker.
    original_enter = getattr(session, "__enter__", None)
    original_close = getattr(session, "close", None)

    def enter(self):
        popen = getattr(self, "popen", None)
        if not callable(popen):
            # A session that starts its worker some other way: leave it alone. request() then
            # reads the session's own stderr file, when it has one.
            return original_enter(self)
        self._diagnostic_tail = bytearray()
        self._diagnostic_oom = False

        def spawn(*args, **kwargs):
            kwargs["stderr"] = subprocess.PIPE
            process = popen(*args, **kwargs)
            if getattr(process, "stderr", None) is None:
                return process

            def drain():
                while True:
                    chunk = os.read(process.stderr.fileno(), 8192)
                    if not chunk:
                        break
                    self._diagnostic_tail.extend(chunk)
                    del self._diagnostic_tail[:-65536]
                    if (b"kIOGPUCommandBufferCallbackErrorOutOfMemory" in self._diagnostic_tail
                            or b"Metal: Insufficient Memory" in self._diagnostic_tail):
                        self._diagnostic_oom = True

            self._diagnostic_thread = threading.Thread(target=drain, daemon=True)
            self._diagnostic_thread.start()
            self._diagnostic_pipe = process.stderr
            return process

        self.popen = spawn
        try:
            return original_enter(self)
        finally:
            self.popen = popen

    def close(self, *args, **kwargs):
        try:
            return original_close(self, *args, **kwargs)
        finally:
            thread = getattr(self, "_diagnostic_thread", None)
            if thread is not None:
                thread.join(timeout=1)
            pipe = getattr(self, "_diagnostic_pipe", None)
            if pipe is not None:
                pipe.close()

    def request(self, payload):
        try:
            result = original_request(self, payload)
        except Exception:
            thread = getattr(self, "_diagnostic_thread", None)
            process = getattr(self, "process", None)
            if thread is not None and process is not None and process.poll() is not None:
                thread.join(timeout=1)
            diagnostic = bytes(getattr(self, "_diagnostic_tail", b""))
            if b"NonFiniteLogits" in diagnostic[-4096:]:
                adapter.violet_stale_worker = True
            if os.environ.get("VIOLET_INKLING_TRACE"):
                print(json.dumps(dict(event="worker_failed", error=repr(sys.exc_info()[1]),
                                      cause=repr(sys.exc_info()[1].__cause__),
                                      alive=process is not None and process.poll() is None,
                                      tail=diagnostic[-1500:].decode(errors="replace"))), flush=True)
            stderr = getattr(self, "stderr", None)
            if thread is None and stderr is not None:
                try:
                    # pread does not move the file offset shared with the native child.
                    size = os.fstat(stderr.fileno()).st_size
                    diagnostic = os.pread(stderr.fileno(), min(size, 65536), max(0, size - 65536))
                except (OSError, ValueError, AttributeError):
                    diagnostic = b""
            if (getattr(self, "_diagnostic_oom", False)
                    or b"kIOGPUCommandBufferCallbackErrorOutOfMemory" in diagnostic
                    or b"Metal: Insufficient Memory" in diagnostic):
                # The Mac polls this state even during generation. Don't report a
                # terminal failure while execute() can still recover the request.
                if getattr(adapter.violet_request, "active", False):
                    adapter.violet_request.oom = True
                else:
                    _report_oom(adapter)
                raise adapter.AdapterError(METAL_OOM_MESSAGE, 502) from None
            raise
        state.update(error=None, code=None)
        return result

    def do_get(self):
        if self.path == "/violet/runtime-error" and self.authenticated():
            self.json_response(200, dict(state))
        else:
            original_get(self)

    if original_enter is not None and original_close is not None:
        session.__enter__ = enter
        session.close = close
    session.request = request
    adapter.base.Handler.do_GET = do_get


ANSWER = "<|message_model|><|content_text|>"
FIRST_TOKENS = 12   # the first spoken words (a first chunk of ~6 words) leave after this many tokens
STEP_TOKENS = 16    # then in steps of this many


def _greedy(logits) -> int:
    best, at = float("-inf"), 0
    for i, value in enumerate(logits):
        if value > best:
            best, at = value, i
    return at


def _patch_spoken_replies(adapter) -> None:
    """`"reasoning_effort": "none"` on a request without tools: Inkling answers at once, and token by token.

    The pinned adapter renders thinking effort "low" (even "none" still thinks for ~200 tokens), and its SSE is
    buffered: the first spoken word waited for 2-8 s of thinking plus the whole reply. For a spoken reply:

    - the prompt is prefilled with the start of a text answer, so Inkling does not think;
    - a streamed reply is decoded in steps (FIRST_TOKENS, then STEP_TOKENS) and each step's text is sent
      as an SSE delta at once. The native session commits every token it generates and cannot resume
      without a new input token, so each step asks for the final logits and the next step is fed their
      greedy token: exactly the reply one long request would give (spoken replies are greedy).
    """
    backend = getattr(adapter, "InklingBackend", None)
    if backend is None or not hasattr(backend, "prepare"):
        return
    base = adapter.base
    original_prepare, original_execute = backend.prepare, backend.execute
    lock = threading.Lock()
    local = threading.local()

    def prepare(self, payload):
        asked = dict(payload) if isinstance(payload, dict) else payload
        plan = prepare_spoken(self, payload)
        if isinstance(plan, dict):
            plan["violet_payload"] = asked
        return plan

    def prepare_spoken(self, payload):
        effort = payload.pop("reasoning_effort", None) if isinstance(payload, dict) else None
        if effort != "none" or payload.get("tools"):
            return original_prepare(self, payload)
        with lock:
            render = self.tokenizer.apply_chat_template

            def answering(*args, **kwargs):
                return render(*args, **kwargs) + ANSWER

            self.tokenizer.apply_chat_template = answering
            try:
                plan = original_prepare(self, payload)
            finally:
                del self.tokenizer.apply_chat_template
        handler = getattr(local, "handler", None)
        if payload.get("stream") and handler is not None and not plan.get("suffix_images") \
                and not plan.get("prefix_images") and payload.get("temperature", 0) in (0, 0.0):
            plan["violet_stream"] = handler
        return plan

    def send(handler, result_id, text):
        event = dict(id=result_id, object="chat.completion.chunk", created=int(time.time()), model=base.MODEL_ID,
                     choices=[dict(index=0, delta=dict(content=text), finish_reason=None)])
        handler.wfile.write(("data: " + json.dumps(event, ensure_ascii=False) + "\n\n").encode())
        handler.wfile.flush()

    def execute(self, plan):
        # Retry only before any output reaches the user. The failed worker
        # has already been aborted, so prepare must rebuild the full prefix.
        request = adapter.violet_request
        adapter.violet_stale_worker = False
        request.active, request.oom = True, False
        try:
            try:
                return execute_once(self, plan)
            except Exception:
                if self.closed or plan.get("violet_sent") or not isinstance(plan.get("violet_payload"), dict):
                    raise
                if request.oom:
                    knob = f"batch={DEFAULT_BATCH}"
                    if knob not in self.command:
                        raise
                    self.command = [f"batch={FALLBACK_BATCH}" if arg == knob else arg for arg in self.command]
                    print(json.dumps(dict(event="inkling_batch_retry", batch=FALLBACK_BATCH)), flush=True)
                elif adapter.violet_stale_worker:
                    print(json.dumps(dict(event="stale_worker_retry")), flush=True)
                else:
                    raise
                request.oom = False
                again = prepare(self, dict(plan["violet_payload"]))
                if plan.get("violet_stream") is not None:
                    again["violet_stream"] = plan["violet_stream"]
                return execute_once(self, again)
        except Exception:
            if request.oom:
                _report_oom(adapter)
            raise
        finally:
            request.active = False

    def execute_once(self, plan):
        handler = plan.get("violet_stream")
        if handler is None:
            return original_execute(self, plan)
        if self.worker is None and not self.closed:
            self.worker = self.worker_factory(self.command, timeout=self.timeout).__enter__()
            self.worker_starts += 1
            try:
                self._warm()
            except BaseException:
                self.abort()
                raise
        self.active = True
        result_id = "chatcmpl-" + uuid.uuid4().hex
        try:
            if plan["epoch"] != self.epoch or self.closed:
                raise base.AdapterError("request cancelled", 499)
            before, suffix, budget = plan["reused"], plan["suffix"], plan["budget"]
            prefill_s = decode_s = 0.0
            response = None
            for at in range(0, len(suffix), base.NATIVE_CHUNK):
                chunk = suffix[at:at + base.NATIVE_CHUNK]
                final = at + len(chunk) == len(suffix)
                self.sequence += 1
                response = self.worker.request(dict(id=self.sequence, tokens=chunk,
                                                    max_tokens=min(FIRST_TOKENS, budget) if final else 0,
                                                    reset=plan["reset"] and at == 0, return_logits=final))
                if response.get("cache_after") != before + len(chunk) + len(response.get("tokens") or []):
                    raise base.AdapterError("native cache accounting mismatch", 502)
                before = response["cache_after"]
                prefill_s += response.get("prefill_seconds", 0.0)
                decode_s += response.get("decode_seconds", 0.0)
            committed = list(response["tokens"])  # in the KV cache
            if os.environ.get("VIOLET_INKLING_TRACE"):
                print(json.dumps(dict(event="spoken_first", reused=plan["reused"], suffix=len(suffix),
                                      prefill_s=round(prefill_s, 3), decode_s=round(decode_s, 3))), flush=True)
            generated = list(committed)
            sent = ""
            while True:
                eos = bool(generated) and generated[-1] in self.eos
                visible = generated[:-1] if eos else generated
                text = self.tokenizer.decode(visible, skip_special_tokens=False, clean_up_tokenization_spaces=False)
                ready = text.rstrip("\ufffd")  # a character still split across tokens waits
                if len(ready) > len(sent):
                    plan["violet_sent"] = True
                    send(handler, result_id, ready[len(sent):])
                    sent = ready
                if eos or len(generated) >= budget:
                    break
                if plan["epoch"] != self.epoch or self.closed:
                    raise base.AdapterError("request cancelled", 499)
                following = _greedy(response["final_logits"])
                generated.append(following)
                if following in self.eos or len(generated) >= budget:
                    continue  # said, never forwarded: the next turn's prompt starts after it
                self.sequence += 1
                step = min(STEP_TOKENS, budget - len(generated))
                response = self.worker.request(dict(id=self.sequence, tokens=[following], max_tokens=step,
                                                    reset=False, return_logits=True))
                if response.get("cache_after") != before + 1 + len(response.get("tokens") or []):
                    raise base.AdapterError("native cache accounting mismatch", 502)
                before = response["cache_after"]
                prefill_s += response.get("prefill_seconds", 0.0)
                decode_s += response.get("decode_seconds", 0.0)
                committed += [following, *response["tokens"]]
                generated += response["tokens"]
            self.cached_ids = plan["ids"] + committed
            self.needs_reset = False
            eos = bool(generated) and generated[-1] in self.eos
            text = self.tokenizer.decode(generated[:-1] if eos else generated, skip_special_tokens=False,
                                         clean_up_tokenization_spaces=False)
            parsed = base.parse_completion(text, plan["tools"], stopped=eos)
            message = dict(role="assistant", content=parsed["content"])
            if parsed.get("reasoning_content"):
                message["reasoning_content"] = parsed["reasoning_content"]
            return dict(id=result_id, object="chat.completion", created=int(time.time()), model=base.MODEL_ID,
                        choices=[dict(index=0, message=message, finish_reason=parsed["finish_reason"])],
                        usage=dict(prompt_tokens=len(plan["ids"]), completion_tokens=len(generated),
                                   total_tokens=len(plan["ids"]) + len(generated),
                                   prompt_tokens_details=dict(cached_tokens=plan["reused"])),
                        nanoattention=dict(cache_reset=plan["reset"], reused_prefix_tokens=plan["reused"],
                                           new_prefill_tokens=len(suffix), cache_after=before,
                                           prefill_seconds=prefill_s, decode_seconds=decode_s,
                                           effective_max_tokens=budget, sampling="greedy", streamed=True),
                        violet_streamed=True)
        except BaseException:
            self.failures += 1
            self.abort()
            raise
        finally:
            self.active = False

    sse_events = base.sse_events

    def events(result, include_usage=True):
        for event in sse_events(result, include_usage):
            if result.get("violet_streamed"):
                delta = (event.get("choices") or [{}])[0].get("delta") if event.get("choices") else None
                if delta and ("content" in delta or "reasoning_content" in delta):
                    continue  # already sent as it was decoded
            yield event

    post = base.Handler.do_POST

    def do_post(self):
        local.handler = self
        try:
            post(self)
        finally:
            local.handler = None

    parse = base.parse_completion

    def parse_completion(text, tools, *args, **kwargs):
        if isinstance(text, str) and not text.startswith("<|message_model|>"):
            text = ANSWER + text
        return parse(text, tools, *args, **kwargs)

    backend.prepare = prepare
    backend.execute = execute
    base.sse_events = events
    base.Handler.do_POST = do_post
    base.parse_completion = parse_completion


def stop_with_parent(parent: int) -> None:
    while os.getppid() == parent:
        time.sleep(0.5)
    os.kill(os.getpid(), signal.SIGTERM)


def main() -> None:
    parent = os.getppid()
    adapter_path = Path(sys.argv.pop(1)).resolve()
    sys.path.insert(0, str(adapter_path.parent))
    import inkling_adapter

    inkling_adapter.CHUNK = DEFAULT_BATCH
    _patch_quantized_knobs(inkling_adapter)
    _patch_worker_diagnostics(inkling_adapter)
    _patch_spoken_replies(inkling_adapter)

    # A quick restart must be able to bind while prior connections are in TIME_WAIT.
    inkling_adapter.AdapterServer.allow_reuse_address = True
    threading.Thread(target=stop_with_parent, args=(parent,), daemon=True).start()
    inkling_adapter.main()


if __name__ == "__main__":
    main()
