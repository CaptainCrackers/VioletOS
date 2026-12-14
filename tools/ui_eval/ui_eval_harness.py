#!/usr/bin/env python3
"""Non-Fragile, Zero-LLM-Per-Tap Human-UI Eval Harness for VioletOS-v2-combined.

Zero external dependencies (Python 3.9+ stdlib + native macOS `swiftc` AX driver).
Zero hardcoded coordinates. Zero `sleep(N)` synchronization.
"""

from __future__ import annotations

import colorsys
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import time
import urllib.parse
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

_TOOLS = str(Path(__file__).resolve().parents[1])
if _TOOLS not in sys.path:
    sys.path.append(_TOOLS)
import usb_access  # noqa: E402


# ---------------------------------------------------------------------------
# State-Driven Synchronization (Zero sleep(N))
# ---------------------------------------------------------------------------

class WaitTimeoutError(TimeoutError):
    """Raised when a state-driven predicate fails to become true before deadline."""


def wait_until(
    predicate: Callable[[], Any],
    *,
    timeout_s: float = 15.0,
    poll_interval_s: float = 0.05,
    description: str = "condition",
    diagnostics: Optional[Callable[[], Any]] = None,
) -> Any:
    """Poll `predicate()` with a monotonic clock until it returns a truthy value."""
    deadline = time.monotonic() + timeout_s
    last_exc: Optional[Exception] = None
    while True:
        try:
            res = predicate()
            if res:
                return res
        except Exception as exc:
            last_exc = exc
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            diag = None
            if diagnostics is not None:
                try:
                    diag = diagnostics()
                except Exception as derr:
                    diag = f"<diagnostics failed: {derr}>"
            msg = f"Timed out after {timeout_s:.2f}s waiting for {description}"
            if last_exc is not None:
                msg += f" (last error: {last_exc!r})"
            if diag is not None:
                msg += f" | diagnostics={json.dumps(diag, default=str)}"
            raise WaitTimeoutError(msg)
        time.sleep(min(poll_interval_s, remaining))


# ---------------------------------------------------------------------------
# Mac AXUIElement Client (wraps compiled `violet_ax_driver.swift` daemon)
# ---------------------------------------------------------------------------

class MacAXError(RuntimeError):
    pass


def launch_preview_background(
    app_bundle: Path,
    *,
    support_dir: Optional[Path] = None,
    extra_args: Optional[List[str]] = None,
) -> subprocess.CompletedProcess[str]:
    """Launch Violet Agent Preview passively in the background (`open -g -n`)
    so automated tests never pop windows on top of the user's active screen."""
    cmd: List[str] = ["open", "-g", "-n", str(app_bundle)]
    app_args: List[str] = []
    if support_dir is not None:
        app_args.extend(["--support-dir", str(support_dir)])
    if extra_args:
        app_args.extend(extra_args)
    if app_args:
        cmd.append("--args")
        cmd.extend(app_args)
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


class MacAXClient:
    """Persistent NDJSON client for `violet_ax_driver.swift` (<2ms per AX query)."""

    def __init__(
        self,
        *,
        app_name: Optional[str] = "Violet Agent",
        bundle_id: Optional[str] = None,
        pid: Optional[int] = None,
        driver_src: Optional[Path] = None,
        driver_bin: Optional[Path] = None,
    ) -> None:
        self.app_name = app_name
        self.bundle_id = bundle_id
        self.pid = pid
        here = Path(__file__).resolve().parent
        self.driver_src = driver_src or (here / "violet_ax_driver.swift")
        self.driver_bin = driver_bin or Path("/tmp/violet-ui-eval-ax-driver")
        self._proc: Optional[subprocess.Popen[str]] = None

    def ensure_compiled(self) -> Path:
        self.driver_bin.parent.mkdir(parents=True, exist_ok=True)
        needs_build = (
            not self.driver_bin.exists()
            or self.driver_bin.stat().st_mtime < self.driver_src.stat().st_mtime
        )
        if needs_build:
            cmd = ["swiftc", "-O", str(self.driver_src), "-o", str(self.driver_bin)]
            proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
            if proc.returncode != 0:
                raise MacAXError(f"Failed to compile AX driver: {proc.stderr.strip()}")
        return self.driver_bin

    def start(self) -> "MacAXClient":
        if self._proc is None or self._proc.poll() is not None:
            bin_path = self.ensure_compiled()
            self._proc = subprocess.Popen(
                [str(bin_path), "daemon"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
        return self

    def close(self) -> None:
        if self._proc is not None:
            try:
                if self._proc.stdin:
                    self._proc.stdin.close()
                self._proc.wait(timeout=2.0)
            except Exception:
                self._proc.kill()
            finally:
                self._proc = None

    def __enter__(self) -> "MacAXClient":
        return self.start()

    def __exit__(self, *_: Any) -> None:
        self.close()

    def _request(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        self.start()
        assert self._proc is not None and self._proc.stdin and self._proc.stdout
        req = dict(payload)
        if self.pid is not None and "pid" not in req:
            req["pid"] = self.pid
        if self.bundle_id and "bundleId" not in req:
            req["bundleId"] = self.bundle_id
        if self.app_name and "app" not in req:
            req["app"] = self.app_name
        self._proc.stdin.write(json.dumps(req) + "\n")
        self._proc.stdin.flush()
        line = self._proc.stdout.readline()
        if not line:
            err = self._proc.stderr.read() if self._proc.stderr else ""
            raise MacAXError(f"AX driver daemon exited unexpectedly: {err.strip()}")
        return json.loads(line)

    def check_trust(self) -> Dict[str, Any]:
        return self._request({"cmd": "check-trust"})

    def windows(self) -> List[Dict[str, Any]]:
        res = self._request({"cmd": "windows"})
        if not res.get("ok"):
            raise MacAXError(res.get("message", str(res)))
        return res["windows"]

    def move_resize(self, x: float, y: float, w: float, h: float) -> Dict[str, Any]:
        res = self._request({"cmd": "move-resize", "x": float(x), "y": float(y), "w": float(w), "h": float(h)})
        if not res.get("ok"):
            raise MacAXError(res.get("message", str(res)))
        return res

    def find(self, *, ax_id: Optional[str] = None, role: Optional[str] = None, title: Optional[str] = None) -> List[Dict[str, Any]]:
        res = self._request({"cmd": "find", "id": ax_id, "role": role, "title": title})
        if not res.get("ok"):
            raise MacAXError(res.get("message", str(res)))
        return res["elements"]

    def click(self, ax_id: Optional[str] = None, *, role: Optional[str] = None, title: Optional[str] = None) -> Dict[str, Any]:
        res = self._request({"cmd": "click", "id": ax_id, "role": role, "title": title})
        if not res.get("ok"):
            raise MacAXError(f"click({ax_id}) failed: {res}")
        return res

    def set_text(self, ax_id: str, text: str, *, press_return: bool = False) -> Dict[str, Any]:
        res = self._request({"cmd": "set-text", "id": ax_id, "text": text, "pressReturn": press_return})
        if not res.get("ok"):
            raise MacAXError(f"set_text({ax_id}) failed: {res}")
        return res

    def read(self, ax_id: str) -> Dict[str, Any]:
        res = self._request({"cmd": "read", "id": ax_id})
        if not res.get("ok"):
            raise MacAXError(f"read({ax_id}) failed: {res}")
        return res["element"]

    def wait_for(
        self,
        ax_id: str,
        *,
        timeout_s: float = 10.0,
        gone: bool = False,
        expect_value: Optional[str] = None,
    ) -> Dict[str, Any]:
        res = self._request({
            "cmd": "wait",
            "id": ax_id,
            "timeoutMs": int(timeout_s * 1000),
            "gone": gone,
            "expectValue": expect_value,
        })
        if not res.get("ok"):
            raise WaitTimeoutError(f"wait_for({ax_id}, gone={gone}) failed: {res}")
        return res


# ---------------------------------------------------------------------------
# Pure-Python Stdlib PNG Decoder & Semantic Region Color Assertions
# ---------------------------------------------------------------------------

def press_confirmation(ax: MacAXClient, title: str, *, timeout_s: float = 6.0) -> None:
    """Press the named confirmation button through AX without a pointer fallback."""
    wait_until(
        lambda: ax.find(role="AXButton", title=title),
        timeout_s=timeout_s,
        description=f"confirmation button {title!r}",
    )
    ax.click(role="AXButton", title=title)


def press_phone_panel_menu_item(
    ax: MacAXClient, item_id: str, *, confirmation: Optional[str] = None
) -> None:
    """Open Preview's More menu, then activate an explicit action and its confirmation."""
    ax.click("phone_panel.more")
    ax.wait_for(item_id, timeout_s=6.0)
    ax.click(item_id)
    if confirmation is not None:
        press_confirmation(ax, confirmation)


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def decode_png_rgb(png_bytes: bytes) -> Tuple[int, int, bytes]:
    """Decode an 8-bit non-interlaced RGB or RGBA PNG into (width, height, rgb_bytes)."""
    if png_bytes[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Not a valid PNG header")
    pos = 8
    width = height = bit_depth = color_type = 0
    idat_chunks: List[bytes] = []
    while pos + 8 <= len(png_bytes):
        length, ctype = struct.unpack(">I4s", png_bytes[pos:pos + 8])
        data = png_bytes[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(">IIBBBBB", data)
            if bit_depth != 8 or color_type not in (2, 6) or comp != 0 or filt != 0 or interlace != 0:
                raise ValueError(f"Unsupported PNG format: depth={bit_depth} color={color_type} interlace={interlace}")
        elif ctype == b"IDAT":
            idat_chunks.append(data)
        elif ctype == b"IEND":
            break
    bpp = 3 if color_type == 2 else 4
    stride = width * bpp
    raw = zlib.decompress(b"".join(idat_chunks))
    expected = height * (1 + stride)
    if len(raw) != expected:
        raise ValueError(f"PNG decompressed size mismatch: got {len(raw)}, expected {expected}")

    prev = bytearray(stride)
    out = bytearray(width * height * 3)
    out_pos = 0
    in_pos = 0
    for _ in range(height):
        ftype = raw[in_pos]
        in_pos += 1
        row = bytearray(raw[in_pos:in_pos + stride])
        in_pos += stride
        if ftype == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                up = prev[i]
                up_left = prev[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + _paeth(left, up, up_left)) & 0xFF
        elif ftype != 0:
            raise ValueError(f"Unknown PNG filter type {ftype}")

        if bpp == 3:
            out[out_pos:out_pos + stride] = row
            out_pos += stride
        else:
            for i in range(0, stride, 4):
                out[out_pos] = row[i]
                out[out_pos + 1] = row[i + 1]
                out[out_pos + 2] = row[i + 2]
                out_pos += 3
        prev = row
    return width, height, bytes(out)


def encode_png_rgb(width: int, height: int, rgb: bytes) -> bytes:
    """Minimal RGB PNG encoder (used by tests and debug snapshot writers)."""
    def chunk(ctype: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

    raw = bytearray()
    row_bytes = width * 3
    for y in range(height):
        raw.append(0)
        raw.extend(rgb[y * row_bytes:(y + 1) * row_bytes])
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 4)) + chunk(b"IEND", b"")


HUE_RANGES_DEG: Dict[str, Tuple[float, float]] = {
    "red": (345.0, 15.0),
    "orange": (15.0, 42.0),
    "yellow": (42.0, 72.0),
    "green": (72.0, 165.0),
    "cyan": (165.0, 200.0),
    "blue": (200.0, 255.0),
    "violet": (255.0, 305.0),
    "pink": (305.0, 345.0),
}


def classify_hue(h_deg: float, s: float, v: float) -> str:
    if v < 0.14:
        return "black"
    if s < 0.14:
        return "white" if v > 0.85 else "neutral"
    h = h_deg % 360.0
    for name, (lo, hi) in HUE_RANGES_DEG.items():
        if lo > hi:
            if h >= lo or h < hi:
                return name
        elif lo <= h < hi:
            return name
    return "neutral"


@dataclass
class RegionColorSummary:
    dominant_bucket: str
    median_hsv: Tuple[float, float, float]
    dominant_fraction: float
    sample_count: int


def analyze_tile_fill_color(
    png_bytes: bytes,
    rect_xywh: Tuple[int, int, int, int],
    *,
    display_size: Tuple[int, int] = (720, 1600),
) -> RegionColorSummary:
    """Sample interior pixels of a semantic tile rect, immune to text/icon/corner contamination."""
    w, h, rgb = decode_png_rgb(png_bytes)
    sx = w / float(display_size[0])
    sy = h / float(display_size[1])
    rx, ry, rw, rh = rect_xywh
    x0 = max(0, int((rx + rw * 0.15) * sx))
    x1 = min(w, int((rx + rw * 0.85) * sx))
    y0 = max(0, int((ry + rh * 0.18) * sy))
    y1 = min(h, int((ry + rh * 0.82) * sy))
    if x1 <= x0 or y1 <= y0:
        raise ValueError(f"Empty inset region for rect {rect_xywh} in {w}x{h} image")

    step_x = max(1, (x1 - x0) // 24)
    step_y = max(1, (y1 - y0) // 24)
    buckets: Dict[str, List[Tuple[float, float, float]]] = {}
    total = 0
    for py in range(y0, y1, step_y):
        row_off = py * w * 3
        for px in range(x0, x1, step_x):
            off = row_off + px * 3
            r, g, b = rgb[off] / 255.0, rgb[off + 1] / 255.0, rgb[off + 2] / 255.0
            hh, ss, vv = colorsys.rgb_to_hsv(r, g, b)
            h_deg = hh * 360.0
            bucket = classify_hue(h_deg, ss, vv)
            buckets.setdefault(bucket, []).append((h_deg, ss, vv))
            total += 1

    dom_bucket, samples = max(buckets.items(), key=lambda kv: len(kv[1]))
    samples_sorted_h = sorted(p[0] for p in samples)
    samples_sorted_s = sorted(p[1] for p in samples)
    samples_sorted_v = sorted(p[2] for p in samples)
    mid = len(samples) // 2
    return RegionColorSummary(
        dominant_bucket=dom_bucket,
        median_hsv=(round(samples_sorted_h[mid], 1), round(samples_sorted_s[mid], 3), round(samples_sorted_v[mid], 3)),
        dominant_fraction=round(len(samples) / float(max(1, total)), 3),
        sample_count=total,
    )


def assert_tile_color(
    png_bytes: bytes,
    rect_xywh: Tuple[int, int, int, int],
    *,
    target_hue: str,
    min_fraction: float = 0.55,
    display_size: Tuple[int, int] = (720, 1600),
) -> RegionColorSummary:
    summary = analyze_tile_fill_color(png_bytes, rect_xywh, display_size=display_size)
    if summary.dominant_bucket != target_hue or summary.dominant_fraction < min_fraction:
        raise AssertionError(
            f"Tile color mismatch for rect={rect_xywh}: expected hue='{target_hue}' (>={min_fraction:.0%}), "
            f"got '{summary.dominant_bucket}' ({summary.dominant_fraction:.1%}, median HSV={summary.median_hsv})"
        )
    return summary


# ---------------------------------------------------------------------------
# VioletOS Emulator Control Socket Client (HTTP/1.1 over Unix Domain Socket)
# ---------------------------------------------------------------------------

class EmulatorControlClient:
    """Talks to `EmulatorControlServer` over `control.sock` with bearer auth & semantic UI helpers."""

    def __init__(self, socket_path: str, auth_token: Optional[str] = None) -> None:
        self.socket_path = socket_path
        self.auth_token = auth_token

    @classmethod
    def from_control_json(cls, control_json_path: Path) -> "EmulatorControlClient":
        meta = json.loads(control_json_path.read_text(encoding="utf-8"))
        return cls(meta["socketPath"], auth_token=meta.get("authToken"))

    @classmethod
    def from_support_dir(cls, support_dir: Path) -> "EmulatorControlClient":
        return cls.from_control_json(support_dir / "emulator" / "control.json")

    def request(
        self,
        method: str,
        path: str,
        body: Optional[Dict[str, Any]] = None,
        timeout_s: float = 15.0,
    ) -> Tuple[int, bytes, str]:
        payload = json.dumps(body).encode("utf-8") if body is not None else b""
        hdrs = [
            f"{method.upper()} {path} HTTP/1.1",
            "Host: localhost",
            "Connection: close",
            f"Content-Length: {len(payload)}",
        ]
        if self.auth_token:
            hdrs.append(f"Authorization: Bearer {self.auth_token}")
        if body is not None:
            hdrs.append("Content-Type: application/json")
        raw_req = ("\r\n".join(hdrs) + "\r\n\r\n").encode("utf-8") + payload

        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout_s)
            sock.connect(self.socket_path)
            sock.sendall(raw_req)
            chunks: List[bytes] = []
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                chunks.append(data)
        raw_resp = b"".join(chunks)
        sep = raw_resp.find(b"\r\n\r\n")
        if sep < 0:
            raise RuntimeError("Malformed HTTP response from control.sock")
        head = raw_resp[:sep].decode("utf-8", errors="replace").split("\r\n")
        status = int(head[0].split(" ")[1])
        ctype = ""
        for line in head[1:]:
            if line.lower().startswith("content-type:"):
                ctype = line.split(":", 1)[1].strip().lower()
        return status, raw_resp[sep + 4:], ctype

    def get_json(self, path: str, timeout_s: float = 15.0) -> Dict[str, Any]:
        status, body, _ = self.request("GET", path, timeout_s=timeout_s)
        obj = json.loads(body.decode("utf-8"))
        if status >= 400 or not obj.get("ok", True):
            raise RuntimeError(f"GET {path} -> HTTP {status}: {obj}")
        return obj

    def post_json(self, path: str, payload: Optional[Dict[str, Any]] = None, timeout_s: float = 30.0) -> Dict[str, Any]:
        status, body, _ = self.request("POST", path, payload or {}, timeout_s=timeout_s)
        obj = json.loads(body.decode("utf-8"))
        if status >= 400 or not obj.get("ok", True):
            raise RuntimeError(f"POST {path} -> HTTP {status}: {obj}")
        return obj

    def status(self) -> Dict[str, Any]:
        return self.get_json("/v1/status")

    def shm_stats(self) -> Dict[str, Any]:
        return self.get_json("/v1/shm/stats")

    def screenshot_png(self, source: str = "ram") -> bytes:
        qs = urllib.parse.urlencode({"source": source, "format": "png"})
        status, body, _ = self.request("GET", f"/v1/screenshot?{qs}")
        if status >= 400:
            raise RuntimeError(f"Screenshot failed ({status}): {body[:200]!r}")
        return body

    def ui_tree(self) -> Dict[str, Any]:
        return self.get_json("/v1/ui/tree")

    def tap_element(
        self,
        *,
        element_id: Optional[str] = None,
        package: Optional[str] = None,
        label: Optional[str] = None,
        hold_ms: int = 60,
    ) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"holdMs": hold_ms}
        if element_id:
            payload["element"] = element_id
        if package:
            payload["package"] = package
        if label:
            payload["label"] = label
        return self.post_json("/v1/ui/tap", payload)

    def region_color(
        self,
        *,
        element_id: Optional[str] = None,
        package: Optional[str] = None,
        label: Optional[str] = None,
        rect: Optional[List[int]] = None,
    ) -> Dict[str, Any]:
        payload: Dict[str, Any] = {}
        if element_id:
            payload["element"] = element_id
        if package:
            payload["package"] = package
        if label:
            payload["label"] = label
        if rect is not None:
            payload["rect"] = rect
        return self.post_json("/v1/ui/region-color", payload)

    def wait_active_app(self, app_name: str, *, timeout_s: float = 10.0) -> Dict[str, Any]:
        def check() -> Optional[Dict[str, Any]]:
            t = self.ui_tree()
            return t if t.get("active_app") == app_name else None

        return wait_until(
            check,
            timeout_s=timeout_s,
            description=f"active_app == '{app_name}'",
            diagnostics=self.ui_tree,
        )


# ---------------------------------------------------------------------------
# Physical Fogona Handset Client (Non-Destructive USB / fogona-host Helper)
# ---------------------------------------------------------------------------

class FogonaDeviceClient:
    """Safe, non-destructive helper for a physical Fogona handset via `fogona-host` / USB diag."""

    def __init__(self, location_hex: str, fogona_host_bin: Optional[Path] = None) -> None:
        self.location_hex = location_hex
        self.fogona_host_bin = fogona_host_bin or self._find_fogona_host()

    @staticmethod
    def _find_fogona_host() -> Optional[Path]:
        candidates = [
            Path("build/fogona/fogona-host"),
            Path("/usr/local/bin/fogona-host"),
        ]
        for c in candidates:
            if c.exists():
                return c
        return None

    def run_cmd(self, *args: str, timeout_s: float = 15.0) -> subprocess.CompletedProcess[str]:
        if not self.fogona_host_bin or not self.fogona_host_bin.exists():
            raise FileNotFoundError("fogona-host binary not found; pass --fogona-host")
        cmd = [str(self.fogona_host_bin), "--location", self.location_hex, *args]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout_s, check=False)
        refused = usb_access.refusal(proc.returncode, proc.stderr)
        if refused:
            raise usb_access.Refused(refused)
        return proc

    def require_access(self) -> None:
        """Stop before the first step when the phone will not be read or touched."""
        needed = usb_access.needed(self.run_cmd("status").stdout, glass=True)
        if needed:
            raise usb_access.Refused(needed)

    def status(self) -> Dict[str, Any]:
        proc = self.run_cmd("status")
        return {
            "ok": proc.returncode == 0,
            "returncode": proc.returncode,
            "stdout": proc.stdout.strip(),
            "stderr": proc.stderr.strip(),
        }

    def screenshot(self, out_path: Path) -> Path:
        out_path = Path(out_path)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        proc = self.run_cmd("screenshot", str(out_path))
        if proc.returncode != 0 or not out_path.exists():
            raise RuntimeError(f"fogona-host screenshot failed: {proc.stderr.strip() or proc.stdout.strip()}")
        # fogona-host writes raw P6 PPM regardless of filename extension; convert to real PNG when requested.
        if out_path.suffix.lower() == ".png" and out_path.read_bytes()[:2] == b"P6":
            ppm_tmp = out_path.with_suffix(".ppm")
            out_path.replace(ppm_tmp)
            try:
                conv = subprocess.run(
                    ["sips", "-s", "format", "png", str(ppm_tmp), "--out", str(out_path)],
                    capture_output=True,
                    text=True,
                    timeout=15.0,
                    check=False,
                )
                if conv.returncode != 0 or not out_path.exists():
                    raise RuntimeError(f"sips PPM->PNG failed: {conv.stderr.strip() or conv.stdout.strip()}")
            finally:
                ppm_tmp.unlink(missing_ok=True)
        return out_path


# ---------------------------------------------------------------------------
# Orphan Process Verification Helper (Red-Team #7)
# ---------------------------------------------------------------------------

def pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def verify_no_orphans_after_kill9(app_pid: int, tracked_child_pids: List[int], *, timeout_s: float = 8.0) -> None:
    """Send SIGKILL to an isolated test instance and prove zero orphan children survive."""
    os.kill(app_pid, signal.SIGKILL)
    wait_until(
        lambda: not pid_alive(app_pid) and all(not pid_alive(cp) for cp in tracked_child_pids),
        timeout_s=timeout_s,
        poll_interval_s=0.1,
        description=f"app {app_pid} and children {tracked_child_pids} to exit after SIGKILL",
        diagnostics=lambda: {
            "app_alive": pid_alive(app_pid),
            "children_alive": [cp for cp in tracked_child_pids if pid_alive(cp)],
        },
    )
