"""Offline end-to-end tests for companion/mac/voice/install_inkling.py."""
from __future__ import annotations

import fcntl
import hashlib
import io
import json
import os
import runpy
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parents[2] / "install_inkling.py"
COMMIT = "beca3c5560541bbbb98a94ff1c026d2e538391ff"
MODEL_REVISION = "9c0e2960609ba7cb40daf92c6f7bf8ed56e1dd62"


def git_blob_sha1(data: bytes) -> str:
    h = hashlib.sha1()
    h.update(f"blob {len(data)}\0".encode())
    h.update(data)
    return h.hexdigest()


def make_tar_gz(entries: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for name, content in entries.items():
            info = tarfile.TarInfo(name=name)
            info.size = len(content)
            info.mode = 0o755 if name.endswith("nano") else 0o644
            tar.addfile(info, io.BytesIO(content))
    return buf.getvalue()


class ProductionPins(unittest.TestCase):
    def test_write_failure_is_not_evidence_of_disk_full(self):
        classify = runpy.run_path(str(SCRIPT_PATH))["_classify_curl_error"]
        for reason, code in (("Permission denied", "access_denied"),
                             ("Read-only file system", "access_denied"),
                             ("Failed writing body", "write_error"),
                             ("", "write_error"), ("No space left on device", "disk_full")):
            error = classify(23, f"curl: (23) /private/path {reason}", "model", True)
            self.assertEqual(error.code, code)
            self.assertTrue(error.resumable)
            self.assertNotIn("/private/path", error.message)

    def test_runtime_hashes_are_full_sha256_values(self):
        installer = runpy.run_path(str(SCRIPT_PATH))
        for key in ("RUNTIME_SOURCE_SHA256", "RUNTIME_BINARY_SHA256"):
            self.assertRegex(installer[key], r"^[0-9a-f]{64}$", key)


class FixtureServer:
    def __init__(self):
        self.files: dict[str, bytes] = {}
        self.tree_json: bytes = b"[]"
        self.corrupt_once: set[str] = set()
        self.throttle_paths: dict[str, tuple[int, float]] = {}
        self.pause_paths: dict[str, tuple[int, threading.Event, threading.Event]] = {}
        self.range_requests: list[tuple[str, str]] = []
        self.lock = threading.Lock()

        fixture = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_GET(self):
                if self.path == "/tree":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(fixture.tree_json)))
                    self.end_headers()
                    self.wfile.write(fixture.tree_json)
                    return

                with fixture.lock:
                    data = fixture.files.get(self.path)
                    if data is None:
                        self.send_response(404)
                        self.end_headers()
                        return
                    if self.path in fixture.corrupt_once:
                        fixture.corrupt_once.remove(self.path)
                        data = b"X" * len(data)
                    throttle = fixture.throttle_paths.get(self.path)
                    pause_gate = fixture.pause_paths.get(self.path)

                range_hdr = self.headers.get("Range")
                start = 0
                if range_hdr and range_hdr.startswith("bytes="):
                    with fixture.lock:
                        fixture.range_requests.append((self.path, range_hdr))
                    spec = range_hdr.removeprefix("bytes=").split(",")[0]
                    lo, _, _ = spec.partition("-")
                    if lo:
                        start = int(lo)
                    if start >= len(data):
                        self.send_response(416)
                        self.send_header("Content-Range", f"bytes */{len(data)}")
                        self.end_headers()
                        return
                    slice_data = data[start:]
                    self.send_response(206)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Range", f"bytes {start}-{len(data) - 1}/{len(data)}")
                    self.send_header("Content-Length", str(len(slice_data)))
                    self.end_headers()
                else:
                    slice_data = data
                    self.send_response(200)
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Content-Length", str(len(slice_data)))
                    self.end_headers()

                try:
                    if pause_gate is not None:
                        burst_size, first_sent, release = pause_gate
                        self.wfile.write(slice_data[:burst_size])
                        self.wfile.flush()
                        first_sent.set()
                        release.wait(timeout=10.0)
                        if len(slice_data) > burst_size:
                            self.wfile.write(slice_data[burst_size:])
                            self.wfile.flush()
                    elif throttle is None:
                        self.wfile.write(slice_data)
                    else:
                        chunk_size, sleep_s = throttle
                        for off in range(0, len(slice_data), chunk_size):
                            self.wfile.write(slice_data[off : off + chunk_size])
                            self.wfile.flush()
                            time.sleep(sleep_s)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base_url(self) -> str:
        host, port = self.server.server_address
        return f"http://{host}:{port}"

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class TestInstallInkling(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="violet-inkling-test-")
        self.root = Path(self.tmp.name)
        self.assets = self.root / "assets"
        self.progress = self.root / "progress.json"
        self.srv = FixtureServer()

        self.runtime_bin_tar = make_tar_gz({
            "nano": b"#!/bin/sh\necho ok\n",
            "LICENSE": b"MIT\n",
        })
        self.runtime_src_tar = make_tar_gz({
            f"nanoattention-{COMMIT}/tools/inkling_adapter.py": b"# adapter\n",
        })
        self.srv.files["/runtime-bin.tar.gz"] = self.runtime_bin_tar
        self.srv.files["/runtime-src.tar.gz"] = self.runtime_src_tar

        self.ckpt_files = {
            "config.json": b'{"_name_or_path": "inkling-2-mini-test", "model_type": "qwen2"}',
            "tokenizer.json": b'{"version": "1.0"}',
            "chat_template.jinja": b"{{ messages }}",
            "model-00001-of-00001.safetensors": b"S" * (256 * 1024),
        }
        tree = []
        for name, data in self.ckpt_files.items():
            self.srv.files[f"/model/resolve/{MODEL_REVISION}/{name}"] = data
            if name.endswith(".safetensors"):
                tree.append({
                    "type": "file",
                    "path": name,
                    "size": len(data),
                    "lfs": {"oid": hashlib.sha256(data).hexdigest()},
                })
            else:
                tree.append({
                    "type": "file",
                    "path": name,
                    "size": len(data),
                    "oid": git_blob_sha1(data),
                })
        self.srv.tree_json = json.dumps(tree).encode("utf-8")

    def tearDown(self):
        for _, _, release in self.srv.pause_paths.values():
            release.set()
        self.srv.close()
        self.tmp.cleanup()

    def base_env(self) -> dict[str, str]:
        env = os.environ.copy()
        env.update({
            "VIOLET_INKLING_MODEL_URL": f"{self.srv.base_url}/model",
            "VIOLET_INKLING_TREE_URL": f"{self.srv.base_url}/tree",
            "VIOLET_INKLING_RUNTIME_BINARY_URL": f"{self.srv.base_url}/runtime-bin.tar.gz",
            "VIOLET_INKLING_RUNTIME_SOURCE_URL": f"{self.srv.base_url}/runtime-src.tar.gz",
            "VIOLET_INKLING_RUNTIME_BINARY_SHA256": hashlib.sha256(self.runtime_bin_tar).hexdigest(),
            "VIOLET_INKLING_RUNTIME_SOURCE_SHA256": hashlib.sha256(self.runtime_src_tar).hexdigest(),
            "VIOLET_INKLING_MIN_FREE_BYTES": "0",
        })
        return env

    def test_full_success_path_and_progress(self):
        res = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
            env=self.base_env(),
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        payload = json.loads(self.progress.read_text(encoding="utf-8"))
        self.assertEqual(payload["phase"], "completed")
        self.assertTrue((self.assets / "checkpoint" / "config.json").is_file())
        self.assertTrue((self.assets / "checkpoint" / "model-00001-of-00001.safetensors").is_file())
        self.assertTrue(os.access(self.assets / "nanoattention-0.3.76" / "nano", os.X_OK))
        self.assertTrue((self.assets / "nanoattention-0.3.76" / "tools" / "inkling_adapter.py").is_file())

    def test_checksum_failure_and_retry_recovery(self):
        self.srv.corrupt_once.add(f"/model/resolve/{MODEL_REVISION}/model-00001-of-00001.safetensors")
        fail = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
            env=self.base_env(),
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertNotEqual(fail.returncode, 0)
        payload = json.loads(self.progress.read_text(encoding="utf-8"))
        self.assertEqual(payload["phase"], "failed")
        self.assertEqual(payload["errorCode"], "checksum")
        self.assertIn("checksum", payload["error"].lower())
        self.assertFalse((self.assets / "checkpoint").exists())
        self.assertFalse((self.assets / ".checkpoint-download" / "model-00001-of-00001.safetensors").exists())

        # Retry recovers cleanly
        retry = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
            env=self.base_env(),
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertEqual(json.loads(self.progress.read_text(encoding="utf-8"))["phase"], "completed")
        self.assertTrue((self.assets / "checkpoint" / "config.json").is_file())

    def test_cancel_preserves_partial_and_resumes_with_range(self):
        weights_path = f"/model/resolve/{MODEL_REVISION}/model-00001-of-00001.safetensors"
        # Send 32 KB immediately and block on release event so SIGTERM deterministically hits mid-download.
        first_sent = threading.Event()
        release = threading.Event()
        self.srv.pause_paths[weights_path] = (32 * 1024, first_sent, release)

        proc = subprocess.Popen(
            [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
            env=self.base_env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        partial_file = self.assets / ".checkpoint-download" / "model-00001-of-00001.safetensors"
        self.assertTrue(first_sent.wait(timeout=10.0), "Timed out waiting for server burst")
        deadline = time.time() + 10.0
        saw_partial = False
        while time.time() < deadline:
            if partial_file.is_file() and partial_file.stat().st_size >= 16 * 1024:
                saw_partial = True
                break
            time.sleep(0.01)
        self.assertTrue(saw_partial, "Timed out waiting for partial safetensors download")

        proc.send_signal(signal.SIGTERM)
        try:
            _, stderr = proc.communicate(timeout=10)
        finally:
            release.set()
        self.assertEqual(proc.returncode, 130, stderr)
        payload = json.loads(self.progress.read_text(encoding="utf-8"))
        self.assertEqual(payload["phase"], "cancelled")
        self.assertTrue(payload["resumable"])
        self.assertTrue(partial_file.is_file() and partial_file.stat().st_size > 0)
        self.assertLess(partial_file.stat().st_size, len(self.ckpt_files["model-00001-of-00001.safetensors"]))

        # Resume without gate and verify HTTP Range request was used
        self.srv.pause_paths.pop(weights_path, None)
        resumed = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
            env=self.base_env(),
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(resumed.returncode, 0, resumed.stderr)
        self.assertTrue(
            any(path == weights_path for path, _ in self.srv.range_requests),
            f"Expected Range resume request for weights, got {self.srv.range_requests}",
        )
        self.assertTrue((self.assets / "checkpoint" / "model-00001-of-00001.safetensors").is_file())

    def test_duplicate_lock_and_disk_full(self):
        # 1. Duplicate install lock
        self.assets.mkdir(parents=True, exist_ok=True)
        lock_file = (self.assets / ".install-lock").open("a")
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            locked = subprocess.run(
                [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
                env=self.base_env(),
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(locked.returncode, 0)
            payload = json.loads(self.progress.read_text(encoding="utf-8"))
            self.assertEqual(payload["phase"], "failed")
            self.assertEqual(payload["errorCode"], "locked")
        finally:
            fcntl.flock(lock_file, fcntl.LOCK_UN)
            lock_file.close()

        # 2. Disk full check
        env = self.base_env()
        env["VIOLET_INKLING_SKIP_RUNTIME"] = "1"
        env["VIOLET_INKLING_MIN_FREE_BYTES"] = str(10**18)
        stage = self.assets / ".checkpoint-download"
        stage.mkdir(exist_ok=True)
        oversized = stage / "config.json"
        oversized.write_bytes(b"x" * 65536)
        disk_full = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), str(self.assets), "--progress-file", str(self.progress)],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertNotEqual(disk_full.returncode, 0)
        payload = json.loads(self.progress.read_text(encoding="utf-8"))
        self.assertEqual(payload["phase"], "failed")
        self.assertEqual(payload["errorCode"], "disk_full")
        self.assertIn("free disk space", payload["error"].lower())
        self.assertIn("GB available", payload["error"])
        self.assertFalse(oversized.exists())
        env["VIOLET_INKLING_MIN_FREE_BYTES"] = "0"
        retry = subprocess.run(disk_full.args, env=env, capture_output=True, timeout=15)
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertTrue((self.assets / "checkpoint/config.json").exists())


if __name__ == "__main__":
    unittest.main()
