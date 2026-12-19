"""Install the pinned Inkling checkpoint and Apple Silicon runtime for Violet."""
from __future__ import annotations

import argparse
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

COMMIT = "beca3c5560541bbbb98a94ff1c026d2e538391ff"
VERSION = "0.3.76"
MODEL_URL = "https://huggingface.co/mlx-community/Inkling-2-Mini-4bit"
MODEL_REVISION = "9c0e2960609ba7cb40daf92c6f7bf8ed56e1dd62"
RUNTIME_BINARY_SHA256 = "05e0cd457c86f947d4d37fa9d0b40138a76e777a9a8cd14d9f42f7487dbaf11e"
RUNTIME_SOURCE_SHA256 = "f9dce5ffb36caab48687d15f7db3b1c6f210178a4e9dd798a4a4ee9a0b3d5279"


class InstallError(Exception):
    def __init__(self, message: str, code: str = "unknown", resumable: bool = False):
        super().__init__(message)
        self.message = message
        self.code = code
        self.resumable = resumable


class InstallCancelled(Exception):
    pass


class ProgressReporter:
    def __init__(self, path: Path | None):
        self.path = path
        self.last_payload: dict | None = None

    def emit(
        self,
        *,
        phase: str,
        title: str,
        detail: str | None = None,
        downloaded_bytes: int | None = None,
        total_bytes: int | None = None,
        bytes_per_second: float | None = None,
        current_file: str | None = None,
        completed_files: int | None = None,
        total_files: int | None = None,
        resumable: bool = False,
        error: str | None = None,
        error_code: str | None = None,
    ) -> None:
        payload: dict = {
            "phase": phase,
            "title": title,
            "resumable": resumable,
            "timestamp": time.time(),
        }
        if detail is not None:
            payload["detail"] = detail
        if downloaded_bytes is not None:
            payload["downloadedBytes"] = int(downloaded_bytes)
        if total_bytes is not None:
            payload["totalBytes"] = int(total_bytes)
        if bytes_per_second is not None and bytes_per_second >= 0:
            payload["bytesPerSecond"] = round(float(bytes_per_second), 1)
        if current_file is not None:
            payload["currentFile"] = current_file
        if completed_files is not None:
            payload["completedFiles"] = int(completed_files)
        if total_files is not None:
            payload["totalFiles"] = int(total_files)
        if error is not None:
            payload["error"] = error
        if error_code is not None:
            payload["errorCode"] = error_code

        self.last_payload = payload
        if self.path is None:
            return
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix(self.path.suffix + ".tmp")
            tmp.write_text(json.dumps(payload), encoding="utf-8")
            tmp.replace(self.path)
        except OSError:
            pass


_active_proc: subprocess.Popen | None = None
_cancel_requested = False


def _handle_cancel_signal(signum, _frame):
    global _cancel_requested
    _cancel_requested = True
    proc = _active_proc
    if proc is not None and proc.poll() is None:
        try:
            proc.terminate()
        except OSError:
            pass
    raise InstallCancelled()


def _check_cancelled():
    if _cancel_requested:
        raise InstallCancelled()


ACCESS_ERROR = "Violet cannot write to the Inkling folder. Check folder permissions and retry."


def _classify_curl_error(returncode: int, stderr_text: str, label: str, resumable: bool) -> InstallError:
    if _cancel_requested or returncode in (-signal.SIGTERM, -signal.SIGINT, 130, 143):
        raise InstallCancelled()
    lower = stderr_text.lower()
    if returncode in (6, 7) or "could not resolve host" in lower or "failed to connect" in lower:
        return InstallError(
            "Unable to reach the download server. Check your internet connection and retry.",
            code="offline",
            resumable=resumable,
        )
    if returncode == 28 or "timed out" in lower or "operation too slow" in lower:
        return InstallError(
            f"The download timed out while fetching {label}. Check your connection and retry.",
            code="offline",
            resumable=resumable,
        )
    if "no space left on device" in lower or "enospc" in lower:
        return InstallError(
            "Not enough free disk space to finish downloading Inkling 2 Mini. Free up space and retry.",
            code="disk_full",
            resumable=resumable,
        )
    if any(reason in lower for reason in ("permission denied", "operation not permitted", "read-only file system")):
        return InstallError(ACCESS_ERROR, code="access_denied", resumable=resumable)
    # curl 23 covers any local write failure, including a closed pipe.
    if returncode == 23 or "failed writing" in lower:
        return InstallError(
            "Could not save the Inkling download. Check that the model folder is writable and retry.",
            code="write_error",
            resumable=resumable,
        )
    if returncode == 22 or "the requested url returned error" in lower:
        return InstallError(
            f"The download server returned an error for {label}. Retry in a moment.",
            code="http_error",
            resumable=resumable,
        )
    if returncode in (18, 56, 52, 35) or "connection reset" in lower:
        return InstallError(
            f"The connection was interrupted while downloading {label}. Retry to resume.",
            code="offline",
            resumable=resumable,
        )
    return InstallError(
        f"Download failed for {label}. Retry to continue.",
        code="http_error",
        resumable=resumable,
    )


def digest_file(path: Path, algorithm: str, prefix: bytes = b"") -> str:
    digest = hashlib.new(algorithm)
    digest.update(prefix)
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            _check_cancelled()
            digest.update(chunk)
    return digest.hexdigest()


def _run_curl(
    args: list[str],
    *,
    label: str,
    resumable: bool,
    watch_path: Path | None = None,
    on_poll=None,
) -> None:
    global _active_proc
    _check_cancelled()
    with tempfile.TemporaryFile(mode="w+b") as err_file:
        proc = subprocess.Popen(
            ["/usr/bin/curl", *args],
            stdout=subprocess.DEVNULL,
            stderr=err_file,
        )
        _active_proc = proc
        try:
            while True:
                rc = proc.poll()
                if on_poll is not None:
                    on_poll(watch_path)
                if rc is not None:
                    break
                if _cancel_requested:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                    raise InstallCancelled()
                time.sleep(0.2)
            if rc != 0:
                err_file.seek(0)
                stderr_text = err_file.read().decode("utf-8", errors="replace").strip()
                raise _classify_curl_error(rc, stderr_text, label, resumable=resumable)
        except InstallCancelled:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
            raise
        finally:
            if _active_proc is proc:
                _active_proc = None


def unpack(
    url: str,
    digest: str | None,
    directory: Path,
    destination: Path,
    prefix: str,
    include,
    reporter: ProgressReporter,
    label: str,
) -> None:
    archive = directory / "download.tar.gz"
    reporter.emit(
        phase="downloading",
        title="Downloading Inkling runtime",
        detail=f"Downloading {label}…",
        current_file=label,
    )
    _run_curl(
        [
            "--fail", "--silent", "--show-error", "--location",
            "--retry", "3", "--output", str(archive), url,
        ],
        label=label,
        resumable=False,
    )
    reporter.emit(
        phase="verifying",
        title="Verifying Inkling runtime",
        detail=f"Checking {label}…",
        current_file=label,
    )
    if digest and digest_file(archive, "sha256") != digest:
        raise InstallError(
            f"Verification failed for {label} (checksum mismatch). Retry to download it again.",
            code="checksum",
            resumable=False,
        )
    reporter.emit(
        phase="installing",
        title="Installing Inkling runtime",
        detail=f"Extracting {label}…",
        current_file=label,
    )
    with tarfile.open(archive) as tar:
        for member in tar:
            _check_cancelled()
            if not member.name.startswith(prefix):
                continue
            relative = Path(member.name.removeprefix(prefix))
            if not member.isfile() or relative.is_absolute() or ".." in relative.parts or not include(str(relative)):
                continue
            path = destination / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(member) as source, path.open("wb") as target:
                shutil.copyfileobj(source, target)


def install_runtime(environment: Path, reporter: ProgressReporter) -> None:
    if os.environ.get("VIOLET_INKLING_SKIP_RUNTIME") == "1":
        return
    if os.environ.get("VIOLET_NANO_BINARY") and os.environ.get("VIOLET_NANO_ADAPTER"):
        return
    runtime = environment / f"nanoattention-{VERSION}"
    if os.access(runtime / "nano", os.X_OK) and (runtime / "tools/inkling_adapter.py").is_file():
        return
    if runtime.exists():
        raise InstallError(
            "An incomplete nanoattention runtime folder is already present. Remove it and retry.",
            code="incomplete_dir",
            resumable=False,
        )
    reporter.emit(
        phase="preparing",
        title="Preparing Inkling runtime",
        detail="Setting up nanoattention runtime…",
    )
    binary_url = os.environ.get(
        "VIOLET_INKLING_RUNTIME_BINARY_URL",
        f"https://github.com/justrach/nanoattention/releases/download/v{VERSION}/nano-aarch64-macos.tar.gz",
    )
    source_url = os.environ.get(
        "VIOLET_INKLING_RUNTIME_SOURCE_URL",
        f"https://codeload.github.com/justrach/nanoattention/tar.gz/{COMMIT}",
    )
    binary_sha = os.environ.get(
        "VIOLET_INKLING_RUNTIME_BINARY_SHA256",
        RUNTIME_BINARY_SHA256 if "VIOLET_INKLING_RUNTIME_BINARY_URL" not in os.environ else "",
    ) or None
    source_sha = os.environ.get(
        "VIOLET_INKLING_RUNTIME_SOURCE_SHA256",
        RUNTIME_SOURCE_SHA256 if "VIOLET_INKLING_RUNTIME_SOURCE_URL" not in os.environ else "",
    ) or None
    with tempfile.TemporaryDirectory(dir=environment) as stage:
        directory = Path(stage)
        prepared = directory / "runtime"
        unpack(
            binary_url,
            binary_sha,
            directory,
            prepared,
            "",
            lambda path: path in ("nano", "LICENSE", "THIRD_PARTY_NOTICES.md"),
            reporter,
            "nanoattention runtime",
        )
        (prepared / "nano").chmod(0o755)
        unpack(
            source_url,
            source_sha,
            directory,
            prepared,
            f"nanoattention-{COMMIT}/",
            lambda path: path.startswith(("tools/", "src/mega/presets/")),
            reporter,
            "nanoattention adapter",
        )
        prepared.rename(runtime)


def _model_base_url() -> str:
    return os.environ.get("VIOLET_INKLING_MODEL_URL", MODEL_URL).rstrip("/")


def checkpoint_files() -> list[dict]:
    base_url = _model_base_url()
    tree_url = os.environ.get("VIOLET_INKLING_TREE_URL")
    if not tree_url:
        tree_url = base_url.replace("huggingface.co/", "huggingface.co/api/models/") + "/tree/" + MODEL_REVISION
    try:
        with urllib.request.urlopen(tree_url, timeout=30) as response:
            files = json.load(response)
    except urllib.error.HTTPError as exc:
        raise InstallError(
            f"Could not fetch Inkling file list (HTTP {exc.code}). Retry in a moment.",
            code="http_error",
            resumable=False,
        ) from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise InstallError(
            "Unable to reach Hugging Face to prepare Inkling 2 Mini. Check your internet connection and retry.",
            code="offline",
            resumable=False,
        ) from exc
    except ValueError as exc:
        raise InstallError(
            "Received an unexpected response while checking Inkling files. Retry in a moment.",
            code="http_error",
            resumable=False,
        ) from exc
    return [
        item for item in files
        if item.get("type") == "file"
        and Path(item["path"]).name == item["path"]
        and item["path"].endswith((".safetensors", ".json", ".jinja"))
    ]


def _has_partial_files(stage: Path) -> bool:
    if not stage.is_dir():
        return False
    try:
        return any(p.is_file() and p.stat().st_size > 0 for p in stage.iterdir())
    except OSError:
        return False


def install_checkpoint(assets: Path, reporter: ProgressReporter) -> None:
    checkpoint = assets / "checkpoint"
    if (checkpoint / "config.json").is_file():
        return
    if checkpoint.exists():
        raise InstallError(
            "An incomplete Inkling checkpoint folder is already present. Remove it and retry.",
            code="incomplete_dir",
            resumable=False,
        )

    reporter.emit(
        phase="preparing",
        title="Preparing Inkling 2 Mini",
        detail="Checking required model files and free disk space…",
    )
    files = checkpoint_files()
    if not {item["path"] for item in files} >= {"config.json", "tokenizer.json", "chat_template.jinja"} or not any(
        item["path"].endswith(".safetensors") for item in files
    ):
        raise InstallError(
            "The pinned Inkling download is missing required model files.",
            code="http_error",
            resumable=False,
        )

    stage = assets / ".checkpoint-download"
    stage.mkdir(mode=0o700, exist_ok=True)
    total_bytes = sum(int(item["size"]) for item in files)
    existing_bytes = 0
    for item in files:
        target = stage / item["path"]
        if target.is_file():
            size = target.stat().st_size
            if size > int(item["size"]):
                target.unlink()
            else:
                existing_bytes += size
    reserve = int(os.environ.get("VIOLET_INKLING_MIN_FREE_BYTES", str(1 << 30)))
    required = total_bytes - existing_bytes + reserve
    free = shutil.disk_usage(stage).free
    if free < required:
        # Round required up and available down, in decimal GB like Finder.
        unit = 100_000_000
        raise InstallError(
            f"Not enough free disk space for Inkling 2 Mini. "
            f"{(required + unit - 1) // unit / 10:.1f} GB needed including reserve, "
            f"{free // unit / 10:.1f} GB available. Free up space and retry.",
            code="disk_full",
            resumable=_has_partial_files(stage),
        )

    base_url = _model_base_url()
    total_files = len(files)
    completed_bytes = 0
    last_sample_time = time.monotonic()
    last_sample_bytes = existing_bytes
    smoothed_bps: float | None = None

    for index, item in enumerate(files):
        _check_cancelled()
        name = item["path"]
        size = int(item["size"])
        target = stage / name
        print(f"Preparing {name}", flush=True)

        current_file_bytes = target.stat().st_size if target.is_file() else 0
        if current_file_bytes > size:
            target.unlink()
            current_file_bytes = 0

        if not target.is_file() or current_file_bytes < size:
            file_url = item.get("url") or f"{base_url}/resolve/{MODEL_REVISION}/{name}"

            def on_poll(watched: Path | None):
                nonlocal last_sample_time, last_sample_bytes, smoothed_bps
                now = time.monotonic()
                part = 0
                if watched is not None and watched.is_file():
                    try:
                        part = min(size, watched.stat().st_size)
                    except OSError:
                        part = 0
                done_now = min(total_bytes, completed_bytes + part)
                dt = now - last_sample_time
                if dt >= 0.4:
                    delta = max(0, done_now - last_sample_bytes)
                    inst = delta / dt
                    smoothed_bps = inst if smoothed_bps is None else (0.35 * inst + 0.65 * smoothed_bps)
                    last_sample_time = now
                    last_sample_bytes = done_now
                reporter.emit(
                    phase="downloading",
                    title="Downloading Inkling 2 Mini",
                    detail=f"Downloading {name} ({index + 1} of {total_files})",
                    downloaded_bytes=done_now,
                    total_bytes=total_bytes,
                    bytes_per_second=smoothed_bps,
                    current_file=name,
                    completed_files=index,
                    total_files=total_files,
                    resumable=True,
                )

            on_poll(target)
            _run_curl(
                [
                    "--fail", "--silent", "--show-error", "--location",
                    "--retry", "3", "--speed-time", "90", "--speed-limit", "1024",
                    "--continue-at", "-", "--output", str(target),
                    file_url,
                ],
                label=name,
                resumable=True,
                watch_path=target,
                on_poll=on_poll,
            )

        reporter.emit(
            phase="verifying",
            title="Verifying Inkling 2 Mini",
            detail=f"Verifying {name} ({index + 1} of {total_files})…",
            downloaded_bytes=min(total_bytes, completed_bytes + size),
            total_bytes=total_bytes,
            bytes_per_second=smoothed_bps,
            current_file=name,
            completed_files=index,
            total_files=total_files,
            resumable=True,
        )
        lfs = item.get("lfs")
        prefix = b"" if lfs else f"blob {size}\0".encode()
        expected = lfs["oid"] if lfs else item.get("oid")
        actual_size = target.stat().st_size if target.is_file() else -1
        if actual_size != size or (expected and digest_file(target, "sha256" if lfs else "sha1", prefix) != expected):
            try:
                target.unlink()
            except OSError:
                pass
            raise InstallError(
                f"Verification failed for {name} (checksum mismatch). Retry to download it again.",
                code="checksum",
                resumable=_has_partial_files(stage),
            )
        completed_bytes += size

    reporter.emit(
        phase="installing",
        title="Installing Inkling 2 Mini",
        detail="Finalizing verified Inkling files…",
        downloaded_bytes=total_bytes,
        total_bytes=total_bytes,
        completed_files=total_files,
        total_files=total_files,
        resumable=False,
    )
    stage.rename(checkpoint)


def main() -> int:
    signal.signal(signal.SIGTERM, _handle_cancel_signal)
    signal.signal(signal.SIGINT, _handle_cancel_signal)

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("assets", type=Path)
    parser.add_argument("--progress-file", type=Path, default=None)
    args = parser.parse_args()

    progress_env = os.environ.get("VIOLET_INKLING_PROGRESS_PATH")
    progress_path = args.progress_file or (Path(progress_env) if progress_env else None)
    reporter = ProgressReporter(progress_path)

    stage = args.assets / ".checkpoint-download"

    try:
        args.assets.mkdir(mode=0o700, parents=True, exist_ok=True)
        reporter.emit(
            phase="preparing",
            title="Preparing Inkling 2 Mini",
            detail="Checking existing files…",
            resumable=_has_partial_files(stage),
        )
        with (args.assets / ".install-lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise InstallError(
                    "Another Inkling installation is already running.",
                    code="locked",
                    resumable=_has_partial_files(stage),
                ) from exc
            install_runtime(args.assets, reporter)
            install_checkpoint(args.assets, reporter)
        reporter.emit(
            phase="completed",
            title="Inkling 2 Mini installed",
            detail="Verified and ready to start.",
            resumable=False,
        )
        return 0
    except InstallCancelled:
        resumable = _has_partial_files(stage)
        reporter.emit(
            phase="cancelled",
            title="Inkling download cancelled",
            detail="Partial files were kept so you can resume." if resumable else "Download cancelled.",
            resumable=resumable,
            error_code="cancelled",
        )
        print("Inkling installation cancelled.", file=sys.stderr, flush=True)
        return 130
    except InstallError as exc:
        reporter.emit(
            phase="failed",
            title="Inkling installation failed",
            detail=exc.message,
            resumable=exc.resumable,
            error=exc.message,
            error_code=exc.code,
        )
        print(exc.message, file=sys.stderr, flush=True)
        return 1
    except OSError as exc:
        resumable = _has_partial_files(stage)
        if exc.errno == errno.ENOSPC:
            msg = "Not enough free disk space for Inkling 2 Mini. Free up space and retry."
            code = "disk_full"
        elif exc.errno in (errno.EACCES, errno.EPERM, errno.EROFS):
            msg, code = ACCESS_ERROR, "access_denied"
        else:
            msg = f"Could not write Inkling files: {exc.strerror or exc}."
            code = "unknown"
        reporter.emit(
            phase="failed",
            title="Inkling installation failed",
            detail=msg,
            resumable=resumable,
            error=msg,
            error_code=code,
        )
        print(msg, file=sys.stderr, flush=True)
        return 1
    except Exception as exc:
        resumable = _has_partial_files(stage)
        # Plain words for the row; the cause is for inkling-install.log.
        msg = "Inkling could not be installed. Try again."
        print(f"{type(exc).__name__}: {exc}", file=sys.stderr, flush=True)
        reporter.emit(
            phase="failed",
            title="Inkling installation failed",
            detail=msg,
            resumable=resumable,
            error=msg,
            error_code="unknown",
        )
        print(msg, file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
