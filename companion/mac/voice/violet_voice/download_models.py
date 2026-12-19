"""Download the local voice models (VAD, ASR, smart-turn, Phonon TTS) and report progress to the Mac app."""
from __future__ import annotations

import errno
import json
import os
import signal
import sys
import time
from pathlib import Path

from huggingface_hub import snapshot_download
from tqdm import tqdm

if __package__:
    from .speech_models import MODELS
    from .voice_catalog import VOICES, VOICE_REPO, VOICE_REVISION, verify_voice_file
else:
    from speech_models import MODELS
    from voice_catalog import VOICES, VOICE_REPO, VOICE_REVISION, verify_voice_file


class _Cancelled(Exception):
    pass


def _classify_exception(exc: Exception) -> tuple[str, str]:
    if isinstance(exc, OSError) and exc.errno == errno.ENOSPC:
        return ("Not enough free disk space to download voice models. Free up space and retry.", "disk_full")
    text = str(exc).lower()
    if any(tok in text for tok in ("no space left", "enospc")):
        return ("Not enough free disk space to download voice models. Free up space and retry.", "disk_full")
    if any(tok in text for tok in ("offline", "nodename nor servname", "name resolution", "failed to establish a new connection", "max retries exceeded", "timed out", "connectionerror")):
        return ("Unable to reach Hugging Face to download voice models. Check your internet connection and retry.", "offline")
    if any(tok in text for tok in ("401", "403", "404", "500", "502", "503", "504", "http")):
        return ("Hugging Face returned an error while downloading voice models. Retry in a moment.", "http_error")
    if any(tok in text for tok in ("checksum", "sha256", "etag", "corrupt")):
        return ("A voice model file failed verification. Retry to download it again.", "checksum")
    return ("The voice models could not be downloaded. Try again.", "unknown")  # the cause goes to stderr, in main


def main() -> int:
    progress_path = os.environ.get("VIOLET_MODEL_PROGRESS_PATH")
    path = Path(progress_path) if progress_path else None
    environment = Path(sys.prefix)
    stages = 3
    total_models = 5
    completed_ids: set[str] = set()

    def _on_signal(_signum, _frame):
        raise _Cancelled()

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)

    def report(
        title: str,
        step: int,
        *,
        phase: str = "downloading",
        model_id: str | None = None,
        detail: str | None = None,
        current: int | None = None,
        total: int | None = None,
        bytes_per_second: float | None = None,
        error: str | None = None,
        error_code: str | None = None,
    ) -> None:
        if path is None:
            return
        payload: dict = {
            "phase": phase,
            "title": title,
            "step": step,
            "stages": stages,
            "completedItems": len(completed_ids),
            "totalItems": total_models,
            "resumable": True,
            "timestamp": time.time(),
        }
        if model_id is not None:
            payload["modelId"] = model_id
        if detail is not None:
            payload["detail"] = detail
        if current is not None:
            payload["bytes"] = int(current)
            payload["downloadedBytes"] = int(current)
        if total is not None:
            payload["totalBytes"] = int(total)
        if bytes_per_second is not None and bytes_per_second >= 0:
            payload["bytesPerSecond"] = round(float(bytes_per_second), 1)
        if error is not None:
            payload["error"] = error
        if error_code is not None:
            payload["errorCode"] = error_code
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            temporary = path.with_suffix(path.suffix + ".tmp")
            temporary.write_text(json.dumps(payload), encoding="utf-8")
            temporary.replace(path)
        except OSError:
            pass

    def download(model_id: str, repo: str, title: str, step: int, patterns=None, revision=None) -> Path:
        class DownloadProgress(tqdm):
            def __init__(self, *args, **kwargs):
                kwargs["disable"] = False
                super().__init__(*args, **kwargs)
                self._violet_last_time = time.monotonic()
                self._violet_last_bytes = 0
                self._violet_bps = None

            def display(self, msg=None, pos=None):
                if self.unit != "B" or not self.total:
                    return
                now = time.monotonic()
                if self.n >= self.total or now - getattr(self, "_violet_update", 0) >= 0.25:
                    dt = now - self._violet_last_time
                    if dt >= 0.4:
                        delta = max(0, int(self.n) - self._violet_last_bytes)
                        inst = delta / dt
                        self._violet_bps = inst if self._violet_bps is None else (0.35 * inst + 0.65 * self._violet_bps)
                        self._violet_last_time = now
                        self._violet_last_bytes = int(self.n)
                    self._violet_update = now
                    report(
                        title,
                        step,
                        phase="downloading",
                        model_id=model_id,
                        detail=title,
                        current=int(self.n),
                        total=int(self.total),
                        bytes_per_second=self._violet_bps,
                    )

        report(title, step, phase="downloading", model_id=model_id, detail=title)
        options = {"tqdm_class": DownloadProgress} if path is not None else {}
        return Path(snapshot_download(repo, allow_patterns=patterns, revision=revision, **options))

    try:
        for index, (model_id, repo, title, step, patterns) in enumerate(MODELS):
            snapshot = download(model_id, repo, title, step, patterns,
                                revision=VOICE_REVISION if repo == VOICE_REPO else None)
            if repo == VOICE_REPO:
                for voice in VOICES.values():
                    verify_voice_file(voice, snapshot / f"voices/{voice}.safetensors")
            # Mark voice-tts complete only after both Phonon downloads succeed.
            if model_id != "voice-tts" or index == len(MODELS) - 1:
                completed_ids.add(model_id)

        report(
            "Verifying voice models",
            3,
            phase="verifying",
            detail="Finalizing voice model cache…",
        )
        (environment / ".violet-voice-models-ready").touch()
        report(
            "Voice models ready",
            3,
            phase="completed",
            detail="All 5 local voice models installed.",
        )
        return 0
    except _Cancelled:
        report(
            "Voice model download cancelled",
            2,
            phase="cancelled",
            detail="Cached files were kept so you can resume.",
            error_code="cancelled",
        )
        return 130
    except Exception as exc:
        message, code = _classify_exception(exc)
        report(
            "Voice model download failed",
            2,
            phase="failed",
            detail=message,
            error=message,
            error_code=code,
        )
        print(f"{message} [{code}] {type(exc).__name__}: {exc}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
