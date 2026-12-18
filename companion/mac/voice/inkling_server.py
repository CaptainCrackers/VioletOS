"""Launch Violet's pinned Inkling adapter for the lifetime of the Mac app."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import threading
import time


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


METAL_OOM_MESSAGE = "Inkling ran out of GPU memory (Metal: Insufficient Memory)."


def _patch_worker_diagnostics(adapter) -> None:
    """Preserve a confirmed GPU failure before NativeSession closes its tempfile."""
    session = adapter.NativeSession
    original_request = session.request
    original_get = adapter.base.Handler.do_GET
    state = {"error": None, "code": None}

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
                state.update(error=METAL_OOM_MESSAGE, code="metal_out_of_memory")
                print(json.dumps(dict(event="runtime_error", **state)), flush=True)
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


def _patch_spoken_replies(adapter) -> None:
    """`"reasoning_effort": "none"` on a request without tools: Inkling answers at once, without thinking.

    The pinned adapter renders thinking effort "low", and even "none" still thinks for ~200 tokens, 2-8 s
    before the first spoken word (its SSE is buffered, so the whole reply waits). For a spoken reply the
    prompt is prefilled with the start of a text answer, as the voice server's warm turns were designed for.
    The answer's opening tokens are then part of the prompt, so the parser is given them back.
    """
    backend = getattr(adapter, "InklingBackend", None)
    if backend is None or not hasattr(backend, "prepare"):
        return
    original = backend.prepare
    lock = threading.Lock()

    def prepare(self, payload):
        effort = payload.pop("reasoning_effort", None) if isinstance(payload, dict) else None
        if effort != "none" or payload.get("tools"):
            return original(self, payload)
        with lock:
            render = self.tokenizer.apply_chat_template

            def answering(*args, **kwargs):
                return render(*args, **kwargs) + ANSWER

            self.tokenizer.apply_chat_template = answering
            try:
                return original(self, payload)
            finally:
                del self.tokenizer.apply_chat_template

    parse = adapter.base.parse_completion

    def parse_completion(text, tools, *args, **kwargs):
        if isinstance(text, str) and not text.startswith("<|message_model|>"):
            text = ANSWER + text
        return parse(text, tools, *args, **kwargs)

    backend.prepare = prepare
    adapter.base.parse_completion = parse_completion


def stop_with_parent(parent: int) -> None:
    while os.getppid() == parent:
        time.sleep(0.5)
    os.kill(os.getpid(), signal.SIGTERM)


def main() -> None:
    parent = os.getppid()
    adapter_path = Path(sys.argv.pop(1)).resolve()
    sys.path.insert(0, str(adapter_path.parent))
    import inkling_adapter

    _patch_quantized_knobs(inkling_adapter)
    _patch_worker_diagnostics(inkling_adapter)
    _patch_spoken_replies(inkling_adapter)

    # A quick restart must be able to bind while prior connections are in TIME_WAIT.
    inkling_adapter.AdapterServer.allow_reuse_address = True
    threading.Thread(target=stop_with_parent, args=(parent,), daemon=True).start()
    inkling_adapter.main()


if __name__ == "__main__":
    main()
