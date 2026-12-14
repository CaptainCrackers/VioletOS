#!/usr/bin/env python3
"""Reusable on-device QA & regression evaluation tool for Ladybird + VioletGlass on Moto Fogona.

Examples:
  python3 tools/ladybird_device_eval.py --location 0x04100000 --out /tmp/lb-eval
  python3 tools/ladybird_device_eval.py --location 0x04100000 --suite quick --out /tmp/lb-quick
  python3 tools/ladybird_device_eval.py --list-devices

Safety:
  - If --location is omitted, auto-selects ONLY when exactly 1 Fogona device is attached.
    If >1 devices are attached, exits loudly listing all locations so you never hit the wrong phone.
  - Zero third-party Python dependencies (parses raw P6 PPM from fogona-host directly; converts
    to PNG via macOS `sips` when available).
  - Monotonic `open_log_wr` byte-offset streaming avoids line-anchor loss on repeated log lines.
"""
from __future__ import annotations

import argparse
import dataclasses
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable, Optional

import usb_access

# ---------------------------------------------------------------------------
# UI geometry (device coords 720x1600; screenshots are 360x800, 2x logical)
# Calibrated from apps/open/ladybird/src/chrome.rs and device screenshots.
# ---------------------------------------------------------------------------

ADDR_BAR = (260, 124)
GLASS_PILL = (568, 124)
TOP_RIGHT_BTN = (650, 124)  # Clear (X) while editing, Reload/Stop while browsing
BACK_BTN = (90, 1516)
FWD_BTN = (225, 1516)
HOME_BTN = (360, 1516)
TABS_BTN = (495, 1516)
MENU_BTN = (630, 1516)

# Calibrated QWERTY key centers on 720x1600 touch grid
_ROW0_X = [42, 112, 182, 254, 324, 394, 466, 536, 606, 678]
_ROW1_X = [77, 147, 219, 289, 359, 431, 501, 571, 643]
_ROW2_X = [147, 219, 289, 359, 431, 501, 571]

KEYS: dict[str, tuple[int, int]] = {}
for _i, _ch in enumerate("qwertyuiop"):
    KEYS[_ch] = (_ROW0_X[_i], 1220)
for _i, _ch in enumerate("asdfghjkl"):
    KEYS[_ch] = (_ROW1_X[_i], 1320)
for _i, _ch in enumerate("zxcvbnm"):
    KEYS[_ch] = (_ROW2_X[_i], 1420)
KEYS[" "] = (289, 1516)
KEYS["."] = (431, 1516)
KEYS["/"] = (501, 1516)
GO_KEY = (624, 1516)

# ---------------------------------------------------------------------------
# Image analysis (pure Python on P6 PPM — zero external dependencies)
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class ScreenMetrics:
    width: int
    height: int
    pill_state: str  # LIVE | NATIVE | EDITING | START | NOT_LADYBIRD | UNKNOWN
    pill_orange_bg: int
    pill_orange_ink: int
    pill_grey_bg: int
    pill_dark_ink: int
    pill_capsule_bg: int
    edit_underline_px: int
    loading_bar_px: int
    error_icon_px: int
    is_error_page: bool
    viewport_dominant_ratio: float
    viewport_distinct_buckets: int
    viewport_is_blank: bool
    viewport_sample: list[tuple[int, int, int]] = dataclasses.field(repr=False, default_factory=list)

    def to_dict(self) -> dict:
        d = dataclasses.asdict(self)
        d.pop("viewport_sample", None)
        return d


def read_ppm_rgb(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    if not data.startswith(b"P6"):
        raise ValueError(f"Expected P6 PPM at {path}")
    # Parse P6 header (skip comments/whitespace)
    idx = 2
    tokens: list[bytes] = []
    n = len(data)
    while len(tokens) < 3 and idx < n:
        while idx < n and data[idx] in b" \t\r\n":
            idx += 1
        if idx < n and data[idx] == ord("#"):
            while idx < n and data[idx] != ord("\n"):
                idx += 1
            continue
        start = idx
        while idx < n and data[idx] not in b" \t\r\n#":
            idx += 1
        tokens.append(data[start:idx])
    if len(tokens) < 3:
        raise ValueError(f"Malformed PPM header in {path}")
    w, h, maxv = int(tokens[0]), int(tokens[1]), int(tokens[2])
    if maxv != 255:
        raise ValueError(f"Unsupported PPM maxval {maxv}")
    # Exactly one whitespace byte separates maxval from raw RGB pixels
    idx += 1
    expected = w * h * 3
    rgb = data[idx : idx + expected]
    if len(rgb) < expected:
        raise ValueError(f"Truncated PPM data in {path}: got {len(rgb)}, need {expected}")
    return w, h, rgb


def analyze_rgb(w: int, h: int, rgb: bytes) -> ScreenMetrics:
    stride = w * 3

    def px(x: int, y: int) -> tuple[int, int, int]:
        off = y * stride + x * 3
        return rgb[off], rgb[off + 1], rgb[off + 2]

    # 1. Pill box in logical coords x=260..308, y=49..75 (normalized to 360x800)
    px0, px1 = int(w * 260 / 360), int(w * 309 / 360)
    py0, py1 = int(h * 49 / 800), int(h * 75 / 800)
    obg = oink = gbg = dink = cap = 0
    for y in range(py0, py1):
        row = y * stride
        for x in range(px0, px1):
            off = row + x * 3
            r, g, b = rgb[off], rgb[off + 1], rgb[off + 2]
            if r >= 230 and 190 <= g <= 232 and (r - b) >= 35:
                obg += 1
            elif r >= 205 and g <= 145 and b <= 85:
                oink += 1
            elif 208 <= r <= 236 and 206 <= g <= 232 and 202 <= b <= 228 and abs(r - b) <= 16:
                gbg += 1
            elif r <= 125 and g <= 125 and b <= 125:
                dink += 1
            elif r >= 235 and g >= 235 and b >= 225:
                cap += 1

    # Scale pixel thresholds relative to 360x800 reference
    area_scale = (w * h) / (360.0 * 800.0)
    s_obg = obg / area_scale
    s_oink = oink / area_scale
    s_gbg = gbg / area_scale
    s_dink = dink / area_scale
    s_cap = cap / area_scale

    # 2. Address editing underline at logical y=83
    uy = int(h * 83 / 800)
    edit_px = 0
    for x in range(int(w * 0.1), int(w * 0.9)):
        r, g, b = px(x, uy)
        if r >= 205 and g <= 145 and b <= 85:
            edit_px += 1
    s_edit = edit_px / (w / 360.0)

    # 3. Loading progress bar at logical y=85..87
    load_px = 0
    for y in range(int(h * 85 / 800), max(int(h * 88 / 800), int(h * 85 / 800) + 1)):
        for x in range(int(w * 0.04), int(w * 0.96)):
            r, g, b = px(x, y)
            if r >= 205 and g <= 145 and b <= 85:
                load_px += 1

    # 3b. Error/warning red icon in left side of address bar (logical x=20..44, y=50..74)
    err_px = 0
    for y in range(int(h * 50 / 800), int(h * 74 / 800)):
        row = y * stride
        for x in range(int(w * 20 / 360), int(w * 44 / 360)):
            off = row + x * 3
            r, g, b = rgb[off], rgb[off + 1], rgb[off + 2]
            if r >= 165 and g <= 70 and b <= 70:
                err_px += 1
    is_error_page = (err_px / area_scale) >= 18

    # Check top-bar brightness to detect dimmed scrim when a bottom sheet (Menu/Tabs/Security) is open
    top_luma_sum = 0
    top_luma_cnt = 0
    for y in range(int(h * 45 / 800), int(h * 80 / 800), 2):
        row = y * stride
        for x in range(int(w * 20 / 360), int(w * 340 / 360), 4):
            off = row + x * 3
            top_luma_sum += (rgb[off] + rgb[off + 1] + rgb[off + 2]) // 3
            top_luma_cnt += 1
    top_luma = top_luma_sum / max(top_luma_cnt, 1)

    # Check Ladybird warm beige chassis band above the top bar (logical y=10..32) to avoid mistaking
    # white-background apps (like Missions) for Ladybird's Start page.
    chassis_px = 0
    chassis_tot = 0
    for y in range(int(h * 10 / 800), int(h * 32 / 800), 2):
        row = y * stride
        for x in range(int(w * 20 / 360), int(w * 340 / 360), 4):
            off = row + x * 3
            r, g, b = rgb[off], rgb[off + 1], rgb[off + 2]
            chassis_tot += 1
            if 200 <= r <= 238 and 198 <= g <= 236 and 190 <= b <= 230:
                chassis_px += 1
    has_lb_chassis = (chassis_px / max(chassis_tot, 1)) >= 0.55

    # Classify top-bar state
    if top_luma < 140:
        pill_state = "SHEET_OPEN"
    elif s_edit >= 120:
        pill_state = "EDITING"
    elif s_obg >= 400 and s_oink >= 20:
        pill_state = "LIVE"
    elif s_obg < 50 and s_gbg >= 400 and s_dink >= 20 and s_cap >= 60:
        pill_state = "NATIVE"
    elif has_lb_chassis and s_cap >= 850 and s_obg < 50 and s_dink < 15:
        pill_state = "START"
    elif (not has_lb_chassis) or (s_cap < 60 and s_obg < 50 and s_dink < 15):
        pill_state = "NOT_LADYBIRD"
    else:
        pill_state = "UNKNOWN"

    # 4. Viewport blankness & coarse visual sample (logical x=10..350, y=94..720)
    vx0, vx1 = int(w * 10 / 360), int(w * 350 / 360)
    vy0, vy1 = int(h * 94 / 800), int(h * 720 / 800)
    step_x = max(1, (vx1 - vx0) // 48)
    step_y = max(1, (vy1 - vy0) // 72)
    hist: dict[tuple[int, int, int], int] = {}
    sample: list[tuple[int, int, int]] = []
    total = 0
    for y in range(vy0, vy1, step_y):
        row = y * stride
        for x in range(vx0, vx1, step_x):
            off = row + x * 3
            r, g, b = rgb[off], rgb[off + 1], rgb[off + 2]
            k = (r >> 4, g >> 4, b >> 4)
            hist[k] = hist.get(k, 0) + 1
            sample.append((r, g, b))
            total += 1
    dom_cnt = max(hist.values()) if hist else 0
    dom_ratio = dom_cnt / max(total, 1)
    distinct = len(hist)
    is_blank = (dom_ratio >= 0.985) or (distinct <= 3)

    return ScreenMetrics(
        width=w,
        height=h,
        pill_state=pill_state,
        pill_orange_bg=obg,
        pill_orange_ink=oink,
        pill_grey_bg=gbg,
        pill_dark_ink=dink,
        pill_capsule_bg=cap,
        edit_underline_px=edit_px,
        loading_bar_px=load_px,
        error_icon_px=err_px,
        is_error_page=is_error_page,
        viewport_dominant_ratio=round(dom_ratio, 4),
        viewport_distinct_buckets=distinct,
        viewport_is_blank=is_blank,
        viewport_sample=sample,
    )


def viewport_diff_pct(a: Optional[ScreenMetrics], b: Optional[ScreenMetrics]) -> float:
    if not a or not b or not a.viewport_sample or len(a.viewport_sample) != len(b.viewport_sample):
        return 0.0
    changed = 0
    for (r1, g1, b1), (r2, g2, b2) in zip(a.viewport_sample, b.viewport_sample):
        if abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2) >= 36:
            changed += 1
    return round(100.0 * changed / len(a.viewport_sample), 2)


# ---------------------------------------------------------------------------
# Structured Log Parser
# ---------------------------------------------------------------------------

RE_AGENT_GLASS_OK = re.compile(
    r"agent: glass (?P<method>GET|POST|PUT|DELETE) (?P<path>\S+) -> (?P<status>\d+) "
    r"\((?P<ms>\d+) ms(?:, (?P<bytes>\d+) B)?\)"
)
RE_AGENT_GLASS_TIMEOUT = re.compile(
    r"agent: glass (?P<method>GET|POST|PUT|DELETE) (?P<path>\S+) -> (?P<status>\d+) timeout \((?P<ms>\d+) ms\)"
)
RE_LB_NAVIGATE = re.compile(r"ladybird: navigate (?P<url>.+)$")
RE_LB_LINK = re.compile(r"ladybird: link (?P<href>.+?) -> (?P<target>.+)$")
RE_LB_BACK = re.compile(r"ladybird: back to (?P<url>.+)$")
RE_LB_GO = re.compile(r"ladybird: go (?P<typed>.+)$")
RE_LB_LOADED = re.compile(
    r"ladybird: loaded (?P<url>\S+) status=(?P<status>\d+) (?P<rest>.*)$"
)
RE_LB_FAILED = re.compile(r"ladybird: failed (?P<url>\S+) (?P<err>.+)$")
RE_LB_UNAVAIL = re.compile(r"ladybird: VioletGlass unavailable \((?P<err>[^)]+)\), (?P<action>.+)$")
RE_LB_TILE_OK = re.compile(
    r"ladybird: glass tile idx=(?P<idx>\d+) (?P<w>\d+)x(?P<h>\d+) y=(?P<y>\d+) h=(?P<th>\d+) seq=(?P<seq>\d+)"
)
RE_LB_TILE_ERR = re.compile(r"ladybird: glass tile idx=(?P<idx>\d+) error: (?P<err>.+)$")
RE_LB_REFRESHED = re.compile(
    r"ladybird: glass refreshed (?P<url>\S+) tiles=(?P<tiles>\d+) links=(?P<links>\d+) "
    r"height=(?P<height>\d+) mode=(?P<mode>\S+) seq=(?P<seq>\d+)"
)
RE_LB_TOGGLE = re.compile(r"ladybird: glass toggle -> (?P<mode>native|live) (?P<url>\S+)")
RE_LB_INTERACT_ERR = re.compile(r"ladybird: glass interaction error: (?P<err>.+)$")
RE_LB_SCROLL_ERR = re.compile(r"ladybird: glass scroll-frame error: (?P<err>.+)$")
RE_LB_SCROLLED = re.compile(r"ladybird: scrolled to (?P<px>-?\d+)")


@dataclasses.dataclass
class ParsedLogSummary:
    navigates: list[str] = dataclasses.field(default_factory=list)
    links: list[dict] = dataclasses.field(default_factory=list)
    backs: list[str] = dataclasses.field(default_factory=list)
    gos: list[str] = dataclasses.field(default_factory=list)
    loads: list[dict] = dataclasses.field(default_factory=list)
    refreshes: list[dict] = dataclasses.field(default_factory=list)
    failed: list[dict] = dataclasses.field(default_factory=list)
    fallbacks: list[dict] = dataclasses.field(default_factory=list)
    tile_ok: list[dict] = dataclasses.field(default_factory=list)
    tile_errors: list[dict] = dataclasses.field(default_factory=list)
    interaction_errors: list[str] = dataclasses.field(default_factory=list)
    toggles: list[dict] = dataclasses.field(default_factory=list)
    scrolls: list[int] = dataclasses.field(default_factory=list)
    agent_glass: list[dict] = dataclasses.field(default_factory=list)
    editing_address: bool = False
    raw_interesting: list[str] = dataclasses.field(default_factory=list)

    @property
    def http_504s(self) -> list[dict]:
        return [r for r in self.agent_glass if r["status"] == 504]

    @property
    def http_5xxs(self) -> list[dict]:
        return [r for r in self.agent_glass if r["status"] >= 500]

    @property
    def last_mode(self) -> str:
        # Consider the most recent loaded or refreshed event
        if self.loads:
            last = self.loads[-1]
            if last.get("glass") == "tiles":
                return "LIVE_TILES"
            if last.get("glass") == "canvas":
                return "LIVE_CANVAS"
            if last.get("bfcache"):
                return "BFCACHE"
            return "NATIVE"
        if self.refreshes:
            mode = self.refreshes[-1].get("mode", "")
            if mode == "canvas":
                return "LIVE_CANVAS"
            return "LIVE_TILES"
        if self.failed:
            return "FAILED"
        return "NO_LOAD"

    @property
    def last_url(self) -> str:
        if self.loads:
            return self.loads[-1]["url"]
        if self.refreshes:
            return self.refreshes[-1]["url"]
        if self.navigates:
            return self.navigates[-1]
        return ""

    def to_dict(self) -> dict:
        return {
            "last_mode": self.last_mode,
            "last_url": self.last_url,
            "navigates": self.navigates,
            "links": self.links,
            "backs": self.backs,
            "gos": self.gos,
            "loads": self.loads,
            "refreshes": self.refreshes,
            "failed": self.failed,
            "fallbacks": self.fallbacks,
            "tile_ok_count": len(self.tile_ok),
            "tile_errors": self.tile_errors,
            "interaction_errors": self.interaction_errors,
            "toggles": self.toggles,
            "scrolls": self.scrolls,
            "agent_glass": self.agent_glass,
            "http_504_count": len(self.http_504s),
            "raw_interesting": self.raw_interesting[-40:],
        }


def parse_log_lines(lines: list[str]) -> ParsedLogSummary:
    s = ParsedLogSummary()
    for line in lines:
        ln = line.strip()
        if not ln:
            continue
        if any(
            k in ln
            for k in (
                "ladybird:",
                "agent: glass",
                "VioletGlass",
                "fallback",
                "504",
                "503",
                "502",
            )
        ):
            s.raw_interesting.append(ln)

        if "ladybird: editing address" in ln:
            s.editing_address = True
            continue
        m = RE_AGENT_GLASS_TIMEOUT.search(ln)
        if m:
            s.agent_glass.append(
                {
                    "method": m.group("method"),
                    "path": m.group("path"),
                    "status": int(m.group("status")),
                    "ms": int(m.group("ms")),
                    "bytes": 0,
                    "timeout": True,
                }
            )
            continue
        m = RE_AGENT_GLASS_OK.search(ln)
        if m:
            s.agent_glass.append(
                {
                    "method": m.group("method"),
                    "path": m.group("path"),
                    "status": int(m.group("status")),
                    "ms": int(m.group("ms")),
                    "bytes": int(m.group("bytes")) if m.group("bytes") else 0,
                    "timeout": False,
                }
            )
            continue
        m = RE_LB_LOADED.search(ln)
        if m:
            rest = m.group("rest")
            gm = re.search(r"\bglass=(\S+)", rest)
            bm = re.search(r"\bbytes=(\d+)", rest)
            lm = re.search(r"\blinks=(\d+)", rest)
            s.loads.append(
                {
                    "url": m.group("url"),
                    "status": int(m.group("status")),
                    "glass": gm.group(1) if gm else None,
                    "bytes": int(bm.group(1)) if bm else None,
                    "links": int(lm.group(1)) if lm else None,
                    "bfcache": "bfcache" in rest.split(),
                    "raw": ln,
                }
            )
            continue
        m = RE_LB_REFRESHED.search(ln)
        if m:
            s.refreshes.append(
                {
                    "url": m.group("url"),
                    "tiles": int(m.group("tiles")),
                    "links": int(m.group("links")),
                    "height": int(m.group("height")),
                    "mode": m.group("mode"),
                    "seq": int(m.group("seq")),
                }
            )
            continue
        m = RE_LB_NAVIGATE.search(ln)
        if m:
            s.navigates.append(m.group("url"))
            continue
        m = RE_LB_LINK.search(ln)
        if m:
            s.links.append({"href": m.group("href"), "target": m.group("target")})
            continue
        m = RE_LB_BACK.search(ln)
        if m:
            s.backs.append(m.group("url"))
            continue
        m = RE_LB_GO.search(ln)
        if m:
            s.gos.append(m.group("typed"))
            continue
        m = RE_LB_FAILED.search(ln)
        if m:
            s.failed.append({"url": m.group("url"), "err": m.group("err")})
            continue
        m = RE_LB_UNAVAIL.search(ln)
        if m:
            s.fallbacks.append({"err": m.group("err"), "action": m.group("action")})
            continue
        m = RE_LB_TILE_ERR.search(ln)
        if m:
            s.tile_errors.append({"idx": int(m.group("idx")), "err": m.group("err")})
            continue
        m = RE_LB_TILE_OK.search(ln)
        if m:
            s.tile_ok.append(
                {
                    "idx": int(m.group("idx")),
                    "w": int(m.group("w")),
                    "h": int(m.group("h")),
                    "y": int(m.group("y")),
                    "seq": int(m.group("seq")),
                }
            )
            continue
        m = RE_LB_TOGGLE.search(ln)
        if m:
            s.toggles.append({"mode": m.group("mode"), "url": m.group("url")})
            continue
        m = RE_LB_INTERACT_ERR.search(ln)
        if m:
            s.interaction_errors.append(m.group("err"))
            continue
        m = RE_LB_SCROLL_ERR.search(ln)
        if m:
            s.interaction_errors.append(f"scroll: {m.group('err')}")
            continue
        m = RE_LB_SCROLLED.search(ln)
        if m:
            s.scrolls.append(int(m.group("px")))
            continue
    return s


# ---------------------------------------------------------------------------
# Fogona USB Host & Monotonic LogStream
# ---------------------------------------------------------------------------

RE_DEVICE_LINE = re.compile(
    r"location=(0x[0-9a-fA-F]+)\s+(?:\(\d+\)\s+)?port=(\S+)"
)
RE_OPEN_LOG_WR = re.compile(rb"open_log_wr\s+0x([0-9a-fA-F]+)")
RE_FAULT_LINE = re.compile(rb"^((?:last|open)_fault\d+)\s+(0x[0-9a-fA-F]+)", re.MULTILINE)


def find_fogona_host(explicit: Optional[str]) -> str:
    if explicit:
        p = Path(explicit)
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
        raise FileNotFoundError(f"fogona-host not executable at {explicit}")

    script_dir = Path(__file__).resolve().parent
    repo_root = script_dir.parent
    candidates = [
        repo_root / "build/sel4/fogona/fogona-host",
        repo_root.parent / "VioletOS/build/sel4/fogona/fogona-host",
        Path("/Users/bigdaddy/.gemini/antigravity/scratch/VioletOS/build/sel4/fogona/fogona-host"),
    ]
    for c in candidates:
        if c.is_file() and os.access(c, os.X_OK):
            return str(c)
    which = shutil.which("fogona-host")
    if which:
        return which
    raise FileNotFoundError(
        "Could not locate `fogona-host`. Pass --fogona-host /path/to/fogona-host."
    )


def list_fogona_devices(fh_bin: str) -> list[dict[str, str]]:
    p = subprocess.run([fh_bin, "list"], capture_output=True, text=True, timeout=10)
    out = (p.stdout or "") + "\n" + (p.stderr or "")
    devices: list[dict[str, str]] = []
    for line in out.splitlines():
        m = RE_DEVICE_LINE.search(line)
        if m:
            devices.append({"location": m.group(1).lower(), "port": m.group(2), "raw": line.strip()})
    return devices


def resolve_device_location(fh_bin: str, requested: Optional[str]) -> str:
    devices = list_fogona_devices(fh_bin)
    if requested:
        norm = requested.strip().lower()
        if not norm.startswith("0x"):
            norm = "0x" + norm
        # Normalize to 8-hex-digit canonical string
        norm_val = int(norm, 16)
        canon = f"0x{norm_val:08x}"
        matched = [d for d in devices if int(d["location"], 16) == norm_val]
        if not matched:
            avail = "\n".join(f"  - {d['raw']}" for d in devices) or "  (none)"
            raise RuntimeError(
                f"Requested Fogona device --location {canon} not found.\nConnected devices:\n{avail}"
            )
        return canon

    if len(devices) == 0:
        raise RuntimeError("No VioletOS Fogona devices detected via `fogona-host list`.")
    if len(devices) > 1:
        avail = "\n".join(f"  - {d['raw']}" for d in devices)
        raise RuntimeError(
            f"SAFETY REFUSAL: {len(devices)} Fogona devices connected! "
            f"Pass --location <hex> explicitly so you do not touch the wrong phone.\n"
            f"Connected devices:\n{avail}"
        )
    return devices[0]["location"]


class FogonaDevice:
    def __init__(self, fh_bin: str, location: str, out_dir: Path):
        self.fh_bin = fh_bin
        self.location = location
        self.out_dir = out_dir
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.has_sips = shutil.which("sips") is not None

        # Monotonic open_log_wr stream state
        self._last_wr: Optional[int] = None
        self._partial: bytes = b""
        self.dropped_bytes: int = 0
        self.last_faults: dict[str, str] = {}
        self.all_lines: list[str] = []

    def _run(self, *args: str, timeout: float = 15.0) -> Optional[subprocess.CompletedProcess[bytes]]:
        try:
            return subprocess.run(
                [self.fh_bin, "--location", self.location, *args],
                capture_output=True,
                timeout=timeout,
            )
        except subprocess.TimeoutExpired:
            return None

    def needed(self) -> Optional[str]:
        """What to do on the phone before it can be read and touched, or None."""
        p = self._run("status", timeout=10.0)
        return usb_access.needed(p.stdout, glass=True) if p is not None else None

    def poll_logs(self) -> list[str]:
        """Poll `status` and return newly written complete log lines since last poll."""
        raw = b""
        for attempt in range(3):
            p = self._run("status", timeout=10.0)
            if p is not None and b"open_log_wr" in p.stdout and b"--- open log ---" in p.stdout:
                raw = p.stdout
                break
            time.sleep(0.15 * (attempt + 1))
        if not raw:
            return []

        # Parse fault counters
        faults: dict[str, str] = {}
        for m in RE_FAULT_LINE.finditer(raw):
            faults[m.group(1).decode("ascii")] = m.group(2).decode("ascii")
        if faults:
            self.last_faults = faults

        m_wr = RE_OPEN_LOG_WR.search(raw)
        marker = b"--- open log ---\n"
        idx = raw.find(marker)
        if not m_wr or idx < 0:
            return []

        wr = int(m_wr.group(1), 16)
        log_buf = raw[idx + len(marker) :]

        if self._last_wr is None:
            # Anchor at current head; keep trailing partial line so next poll stitches cleanly
            self._last_wr = wr
            nl = log_buf.rfind(b"\n")
            self._partial = log_buf[nl + 1 :] if nl >= 0 else log_buf
            return []

        if wr == self._last_wr:
            return []

        if wr < self._last_wr:
            # Device rebooted or counter reset
            self._partial = b""
            new_bytes = log_buf
        else:
            diff = wr - self._last_wr
            if diff <= len(log_buf):
                new_bytes = log_buf[-diff:]
            else:
                self.dropped_bytes += diff - len(log_buf)
                # Drop leading truncated line after ring wrap
                self._partial = b""
                first_nl = log_buf.find(b"\n")
                new_bytes = log_buf[first_nl + 1 :] if first_nl >= 0 else log_buf

        self._last_wr = wr
        combined = self._partial + new_bytes
        parts = combined.split(b"\n")
        self._partial = parts[-1]
        complete = [p.decode("utf-8", errors="replace") for p in parts[:-1]]
        self.all_lines.extend(complete)
        return complete

    def mark_log_pos(self) -> int:
        self.poll_logs()
        return len(self.all_lines)

    def lines_since(self, pos: int) -> list[str]:
        self.poll_logs()
        return self.all_lines[pos:]

    def nonzero_faults(self) -> dict[str, str]:
        return {k: v for k, v in self.last_faults.items() if int(v, 16) != 0}

    def tap(self, x: int, y: int, hold: float = 0.065) -> None:
        self._run("touch", str(x), str(y), "1")
        time.sleep(hold)
        self._run("touch", str(x), str(y), "0")

    def swipe(self, x0: int, y0: int, x1: int, y1: int, steps: int = 5, dt: float = 0.03) -> None:
        for i in range(steps):
            t = i / max(steps - 1, 1)
            x = int(x0 + (x1 - x0) * t)
            y = int(y0 + (y1 - y0) * t)
            self._run("touch", str(x), str(y), "1")
            time.sleep(dt)
        self._run("touch", str(x1), str(y1), "0")

    def swipe_up(self, distance: int = 750) -> None:
        y0 = 1220
        y1 = max(320, y0 - distance)
        self.swipe(360, y0, 360, y1, steps=5, dt=0.03)

    def capture_screen(self, stem: str) -> tuple[Path, ScreenMetrics]:
        ppm = self.out_dir / f"{stem}.ppm"
        for attempt in range(3):
            p = self._run("screenshot", str(ppm), timeout=20.0)
            if p is not None and p.returncode == 0 and ppm.is_file() and ppm.stat().st_size > 10000:
                break
            time.sleep(0.3 * (attempt + 1))
        w, h, rgb = read_ppm_rgb(ppm)
        metrics = analyze_rgb(w, h, rgb)
        if self.has_sips:
            png = self.out_dir / f"{stem}.png"
            subprocess.run(
                ["sips", "-s", "format", "png", str(ppm), "--out", str(png)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            ppm.unlink(missing_ok=True)
            return png, metrics
        return ppm, metrics

    def probe_screen(self) -> ScreenMetrics:
        """Capture framebuffer into a temp PPM and analyze it (no PNG conversion overhead)."""
        ppm = self.out_dir / "_probe_tmp.ppm"
        for attempt in range(3):
            p = self._run("screenshot", str(ppm), timeout=20.0)
            if p is not None and p.returncode == 0 and ppm.is_file() and ppm.stat().st_size > 10000:
                break
            time.sleep(0.3 * (attempt + 1))
        w, h, rgb = read_ppm_rgb(ppm)
        ppm.unlink(missing_ok=True)
        return analyze_rgb(w, h, rgb)

    def dismiss_overlays(self) -> ScreenMetrics:
        """Dismiss any open bottom sheet or address-editing keyboard."""
        m = self.probe_screen()
        if m.pill_state == "SHEET_OPEN":
            # Tap dimmed top scrim to dismiss bottom sheet
            self.tap(360, 260)
            time.sleep(0.45)
            m = self.probe_screen()
        if m.pill_state == "EDITING":
            self.tap(*TOP_RIGHT_BTN)
            time.sleep(0.25)
            m = self.probe_screen()
            if m.pill_state == "EDITING":
                self.tap(*TOP_RIGHT_BTN)
                time.sleep(0.3)
                m = self.probe_screen()
        return m

    def ensure_ready(self) -> ScreenMetrics:
        """Wake screen if needed, dismiss overlays/keyboard if open, verify Ladybird is foreground."""
        m = self.dismiss_overlays()
        if m.pill_state == "NOT_LADYBIRD":
            raise RuntimeError(
                "Device is not currently in Ladybird (detected launcher/other app). "
                "Open Ladybird on the phone before running the eval."
            )
        return m

    def type_and_go(self, text: str) -> tuple[bool, list[str]]:
        """Tap address bar, verify EDITING state via framebuffer (0-lag!), type text, press Go."""
        pos = self.mark_log_pos()
        editing_ok = False
        for attempt in range(3):
            m = self.probe_screen()
            if m.pill_state == "SHEET_OPEN":
                self.tap(360, 260)
                time.sleep(0.4)
            elif m.pill_state == "EDITING":
                # Clear any leftover text by closing and re-opening empty address bar
                self.tap(*TOP_RIGHT_BTN)
                time.sleep(0.25)
                if self.probe_screen().pill_state == "EDITING":
                    self.tap(*TOP_RIGHT_BTN)
                    time.sleep(0.25)
            self.tap(*ADDR_BAR)
            time.sleep(0.4)
            m = self.probe_screen()
            if m.pill_state == "EDITING":
                editing_ok = True
                break
        if not editing_ok:
            return False, self.lines_since(pos)

        for ch in text.lower():
            if ch not in KEYS:
                raise ValueError(f"Unsupported key character {ch!r} in {text!r}")
            kx, ky = KEYS[ch]
            self.tap(kx, ky, hold=0.045)
            time.sleep(0.065)
        time.sleep(0.2)
        self.tap(*GO_KEY, hold=0.06)
        time.sleep(0.4)
        # Confirm keyboard dismissed
        m_after = self.probe_screen()
        if m_after.pill_state == "EDITING":
            # Retry Go once
            self.tap(*GO_KEY, hold=0.06)
            time.sleep(0.35)
        self.poll_logs()
        return True, self.lines_since(pos)

    def wait_for_settle(
        self,
        pos: int,
        timeout: float = 26.0,
        kind: str = "load",  # load | click | scroll | toggle
        settle_after_event: float = 1.6,
        before_metrics: Optional[ScreenMetrics] = None,
        expect_url_substr: Optional[str] = None,
    ) -> tuple[ParsedLogSummary, float]:
        """Hybrid framebuffer + open_log_wr settle waiter (immune to open_log pipe lag)."""
        t0 = time.monotonic()
        saw_loading = False
        quiet_since: Optional[float] = None
        last_probe = before_metrics

        while True:
            elapsed = time.monotonic() - t0
            self.poll_logs()
            m = self.probe_screen()
            is_loading = m.loading_bar_px >= 12
            if is_loading:
                saw_loading = True
                quiet_since = None

            if kind in ("load", "toggle"):
                # Wait at least 2.0s so loading bar / navigation starts, then settle once loading bar clears
                if elapsed >= 2.0 and not is_loading:
                    # If viewport is still blank right after load bar cleared (tiles still arriving), wait up to 5s
                    if not m.viewport_is_blank or m.is_error_page or elapsed >= 8.0:
                        if quiet_since is None:
                            quiet_since = time.monotonic()
                        if time.monotonic() - quiet_since >= settle_after_event:
                            break
                elif is_loading and elapsed >= timeout:
                    break
            elif kind == "click":
                changed = viewport_diff_pct(before_metrics, m) >= 2.0
                if (saw_loading or changed) and not is_loading and elapsed >= 1.8:
                    if not m.viewport_is_blank or m.is_error_page or elapsed >= 7.0:
                        if quiet_since is None:
                            quiet_since = time.monotonic()
                        if time.monotonic() - quiet_since >= settle_after_event:
                            break
                elif not saw_loading and not changed and elapsed >= min(timeout, 5.0):
                    break
            elif kind == "scroll":
                changed = viewport_diff_pct(last_probe, m) >= 1.0
                if not is_loading and not changed and elapsed >= 2.2:
                    break
                if elapsed >= min(timeout, 6.0):
                    break

            last_probe = m
            if elapsed >= timeout:
                break
            time.sleep(0.45)

        elapsed_visual = round(time.monotonic() - t0, 2)
        # Drain open_log briefly so the matching `ladybird: loaded` line catches up behind pipe lag
        drain_until = time.monotonic() + (3.2 if expect_url_substr or kind in ("load", "toggle") else 0.8)
        while time.monotonic() < drain_until:
            lines = self.lines_since(pos)
            s = parse_log_lines(lines)
            if expect_url_substr:
                if any(expect_url_substr.lower() in ld["url"].lower() for ld in s.loads):
                    break
            elif s.loads or s.refreshes or s.failed:
                break
            time.sleep(0.35)
        return parse_log_lines(self.lines_since(pos)), elapsed_visual


# ---------------------------------------------------------------------------
# Eval Steps & Assertions
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class StepSpec:
    id: str
    category: str
    desc: str
    expect_pill: str  # LIVE | NATIVE
    expect_log_modes: tuple[str, ...]  # e.g. ("LIVE_TILES", "LIVE_CANVAS") or ("ANY",)
    action: Callable[[FogonaDevice, dict], tuple[int, str, float]]  # returns (log_pos, wait_kind, timeout)
    require_non_blank: bool = True
    require_no_504: bool = True
    require_no_fallback: bool = True
    require_no_tile_err: bool = True
    require_url_contains: Optional[str] = None
    require_url_not_contains: Optional[str] = None
    require_visual_change_or_event: bool = False
    suites: tuple[str, ...] = ("full",)


@dataclasses.dataclass
class StepResult:
    index: int
    id: str
    category: str
    desc: str
    passed: bool
    reasons: list[str]
    elapsed_s: float
    expect_pill: str
    actual_pill: str
    log_mode: str
    last_url: str
    viewport_blank: bool
    viewport_diff_pct: float
    http_504_count: int
    tile_error_count: int
    fallback_count: int
    faults: dict[str, str]
    screenshot: str
    screen_metrics: dict
    log_summary: dict


def _try_candidate_taps(
    dev: FogonaDevice,
    candidates: list[tuple[int, int]],
    per_try_wait: float = 1.6,
) -> tuple[int, str, float]:
    """Try tapping candidate coordinates until framebuffer shows loading/change or logs show nav/tap."""
    pos = dev.mark_log_pos()
    before = dev.probe_screen()
    for idx, (x, y) in enumerate(candidates):
        dev.tap(x, y)
        time.sleep(per_try_wait)
        m = dev.probe_screen()
        s = parse_log_lines(dev.lines_since(pos))
        if (
            m.loading_bar_px >= 12
            or viewport_diff_pct(before, m) >= 3.0
            or s.navigates
            or s.links
            or s.loads
            or s.refreshes
            or any("/v1/tap" in r["path"] or "/v1/open" in r["path"] for r in s.agent_glass)
        ):
            return pos, "click", 20.0
        if idx == len(candidates) - 1:
            return pos, "click", 4.0
    return pos, "click", 8.0


def build_steps() -> list[StepSpec]:
    def act_nav(url: str, timeout: float = 26.5):
        def _fn(dev: FogonaDevice, _ctx: dict):
            pos = dev.mark_log_pos()
            ok, _ = dev.type_and_go(url)
            if not ok:
                return pos, "load", 3.0
            return pos, "load", timeout
        return _fn

    def act_scroll(dist: int = 750):
        def _fn(dev: FogonaDevice, _ctx: dict):
            pos = dev.mark_log_pos()
            dev.swipe_up(distance=dist)
            return pos, "scroll", 10.0
        return _fn

    def act_back():
        def _fn(dev: FogonaDevice, _ctx: dict):
            pos = dev.mark_log_pos()
            dev.tap(*BACK_BTN)
            return pos, "load", 18.0
        return _fn

    def act_tesla_hop1(dev: FogonaDevice, _ctx: dict):
        # First dismiss Tesla cookie modal if present (Reject at ~390, 1220), wait briefly, then tap Learn More / Menu
        pos = dev.mark_log_pos()
        # Tap Learn More button (520, 570) which sits above the cookie modal on Tesla hero;
        # fallback candidates: Schedule Demo (200, 570), Menu (635, 240), lower hero CTA (360, 650)
        return _try_candidate_taps(
            dev,
            [(520, 570), (360, 570), (635, 240), (360, 820)],
            per_try_wait=3.2,
        )

    def act_tesla_hop2(dev: FogonaDevice, _ctx: dict):
        return _try_candidate_taps(
            dev,
            [(360, 620), (360, 860), (220, 500), (500, 500)],
            per_try_wait=3.0,
        )

    def act_ford_hop1(dev: FogonaDevice, _ctx: dict):
        # Ford hero CTA / nav menu / vehicle link
        return _try_candidate_taps(
            dev,
            [(360, 760), (220, 620), (360, 960), (640, 240)],
            per_try_wait=3.2,
        )

    def act_ford_hop2(dev: FogonaDevice, _ctx: dict):
        return _try_candidate_taps(
            dev,
            [(360, 640), (360, 900), (240, 520), (500, 780)],
            per_try_wait=3.0,
        )

    def act_github_scroll_click(dev: FogonaDevice, _ctx: dict):
        dev.swipe_up(distance=650)
        time.sleep(1.5)
        return _try_candidate_taps(
            dev,
            [(360, 620), (360, 820), (220, 480), (500, 480)],
            per_try_wait=3.0,
        )

    def act_apple_hop1(dev: FogonaDevice, _ctx: dict):
        # Apple hero "Learn more" pill typically sits around y=560..760 center-left
        return _try_candidate_taps(
            dev,
            [(280, 640), (360, 720), (260, 540), (440, 640)],
            per_try_wait=3.2,
        )

    def act_ddg_result1(dev: FogonaDevice, _ctx: dict):
        # On DDG Lite for "ford bronco", Zero-click info sits above result 1 (`1. Official site` ~y=1240).
        pos = dev.mark_log_pos()
        before = dev.probe_screen()
        for (x, y) in [(240, 1240), (260, 1380), (240, 1100)]:
            dev.tap(x, y)
            time.sleep(1.2)
            m = dev.probe_screen()
            s = parse_log_lines(dev.lines_since(pos))
            if m.loading_bar_px >= 12 or viewport_diff_pct(before, m) >= 5.0 or s.links or s.navigates:
                return pos, "load", 26.0
        dev.swipe_up(distance=600)
        time.sleep(0.6)
        dev.tap(240, 560)
        return pos, "load", 26.0

    def act_hn_story1(dev: FogonaDevice, _ctx: dict):
        # Hacker News top story link sits near y=290..490 in device coords
        pos = dev.mark_log_pos()
        before = dev.probe_screen()
        for (x, y) in [(320, 310), (320, 360), (320, 420), (320, 490)]:
            dev.tap(x, y)
            time.sleep(1.2)
            m = dev.probe_screen()
            s = parse_log_lines(dev.lines_since(pos))
            if m.loading_bar_px >= 12 or viewport_diff_pct(before, m) >= 5.0 or s.links or s.navigates:
                return pos, "load", 26.0
        return pos, "load", 18.0

    def act_toggle_pill(dev: FogonaDevice, _ctx: dict):
        pos = dev.mark_log_pos()
        dev.tap(*GLASS_PILL)
        return pos, "toggle", 20.0

    def act_ensure_live_then_toggle_native(dev: FogonaDevice, ctx: dict):
        # Make sure we're on a Live page before testing Live -> Native pill toggle
        last_m: Optional[ScreenMetrics] = ctx.get("last_metrics")
        if not last_m or last_m.pill_state != "LIVE":
            p0 = dev.mark_log_pos()
            dev.type_and_go("apple.com")
            dev.wait_for_settle(p0, timeout=20.0, kind="load")
        pos = dev.mark_log_pos()
        dev.tap(*GLASS_PILL)
        return pos, "toggle", 18.0

    def act_post_toggle_click(dev: FogonaDevice, _ctx: dict):
        return _try_candidate_taps(
            dev,
            [(360, 620), (280, 720), (360, 860), (460, 540)],
            per_try_wait=3.0,
        )

    return [
        # ---- 1 & 2A: Tesla direct + multi-hop + scroll + back ----
        StepSpec(
            id="tesla_direct",
            category="direct_live",
            desc="Direct Live-First load: tesla.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES",),
            action=act_nav("tesla.com", 26.5),
            require_url_contains="tesla.com",
            suites=("quick", "full"),
        ),
        StepSpec(
            id="tesla_hop1_click",
            category="inside_click",
            desc="Click Learn More / CTA inside Live tesla.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_tesla_hop1,
            require_visual_change_or_event=True,
            suites=("quick", "full"),
        ),
        StepSpec(
            id="tesla_scroll",
            category="inside_click",
            desc="Scroll down inside Live tesla.com to load scrolled tiles",
            expect_pill="LIVE",
            expect_log_modes=("ANY",),
            action=act_scroll(750),
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        StepSpec(
            id="tesla_hop2_click",
            category="inside_click",
            desc="Tap second link/CTA inside scrolled Live tesla.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_tesla_hop2,
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        StepSpec(
            id="tesla_back",
            category="inside_click",
            desc="Press Back (<) on tesla.com — must stay Live (no stale Native)",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "BFCACHE", "NO_LOAD"),
            action=act_back(),
            suites=("quick", "full"),
        ),
        # ---- 1 & 2B: Ford direct + multi-hop + scroll + back ----
        StepSpec(
            id="ford_direct",
            category="direct_live",
            desc="Direct Live-First load: ford.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES",),
            action=act_nav("ford.com", 26.5),
            require_url_contains="ford.com",
            suites=("full",),
        ),
        StepSpec(
            id="ford_hop1_click",
            category="inside_click",
            desc="Tap nav/vehicle link inside Live ford.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_ford_hop1,
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        StepSpec(
            id="ford_scroll",
            category="inside_click",
            desc="Scroll down inside Live ford.com",
            expect_pill="LIVE",
            expect_log_modes=("ANY",),
            action=act_scroll(750),
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        StepSpec(
            id="ford_hop2_click",
            category="inside_click",
            desc="Tap second link inside Live ford.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_ford_hop2,
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        StepSpec(
            id="ford_back",
            category="inside_click",
            desc="Press Back (<) on ford.com — must stay Live",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "BFCACHE", "NO_LOAD"),
            action=act_back(),
            suites=("full",),
        ),
        # ---- 1 & 2C: GitHub direct + scroll & click ----
        StepSpec(
            id="github_direct",
            category="direct_live",
            desc="Direct Live-First load: github.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES",),
            action=act_nav("github.com", 26.5),
            require_url_contains="github.com",
            suites=("full",),
        ),
        StepSpec(
            id="github_scroll_click",
            category="inside_click",
            desc="Scroll & tap link/button inside Live github.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_github_scroll_click,
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        # ---- 1 & 2D: Apple direct + click + scroll ----
        StepSpec(
            id="apple_direct",
            category="direct_live",
            desc="Direct Live-First load: apple.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES",),
            action=act_nav("apple.com", 26.5),
            require_url_contains="apple.com",
            suites=("full",),
        ),
        StepSpec(
            id="apple_hop1_click",
            category="inside_click",
            desc="Tap product / Learn More link inside Live apple.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_apple_hop1,
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        StepSpec(
            id="apple_scroll",
            category="inside_click",
            desc="Scroll down inside Live apple.com",
            expect_pill="LIVE",
            expect_log_modes=("ANY",),
            action=act_scroll(750),
            require_visual_change_or_event=True,
            suites=("full",),
        ),
        # ---- 1E: TellViolet direct ----
        StepSpec(
            id="tellviolet_direct",
            category="direct_live",
            desc="Direct Live-First load: tellviolet.com",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS"),
            action=act_nav("tellviolet.com", 26.5),
            require_url_contains="tellviolet.com",
            suites=("full",),
        ),
        # ---- 3: Address-bar search -> DDG Lite (Native) -> Result #1 (Live) ----
        StepSpec(
            id="search_ddg",
            category="search_to_live",
            desc="Address-bar search 'ford bronco' -> DDG Lite (Native)",
            expect_pill="NATIVE",
            expect_log_modes=("NATIVE",),
            action=act_nav("ford bronco", 16.0),
            require_url_contains="duckduckgo.com",
            require_no_fallback=False,
            suites=("quick", "full"),
        ),
        StepSpec(
            id="search_ddg_result1",
            category="search_to_live",
            desc="Tap Result #1 on DDG Lite -> opens in Live with tiles",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES",),
            action=act_ddg_result1,
            require_url_not_contains="duckduckgo.com/l/",
            suites=("quick", "full"),
        ),
        # ---- 4: Native-default (HN) + external link-out (Live) ----
        StepSpec(
            id="hn_native",
            category="native_linkout",
            desc="Open news.ycombinator.com -> Native default",
            expect_pill="NATIVE",
            expect_log_modes=("NATIVE",),
            action=act_nav("news.ycombinator.com", 16.0),
            require_url_contains="ycombinator.com",
            require_no_fallback=False,
            suites=("full",),
        ),
        StepSpec(
            id="hn_story1_live",
            category="native_linkout",
            desc="Tap Story #1 on Native HN -> external article opens in Live",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS"),
            action=act_hn_story1,
            suites=("full",),
        ),
        # ---- 5: Manual pill toggle (Live -> Native -> Live -> click) ----
        StepSpec(
            id="pill_to_native",
            category="pill_toggle",
            desc="Tap • Live pill -> flips to Native",
            expect_pill="NATIVE",
            expect_log_modes=("NATIVE",),
            action=act_ensure_live_then_toggle_native,
            require_no_fallback=False,
            suites=("quick", "full"),
        ),
        StepSpec(
            id="pill_to_live",
            category="pill_toggle",
            desc="Tap Native pill -> flips back to • Live",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS"),
            action=act_toggle_pill,
            suites=("quick", "full"),
        ),
        StepSpec(
            id="pill_live_click",
            category="pill_toggle",
            desc="Click link after manual flip back to • Live -> stays Live",
            expect_pill="LIVE",
            expect_log_modes=("LIVE_TILES", "LIVE_CANVAS", "NO_LOAD"),
            action=act_post_toggle_click,
            require_visual_change_or_event=True,
            suites=("full",),
        ),
    ]


def evaluate_step(
    spec: StepSpec,
    idx: int,
    elapsed: float,
    before_metrics: Optional[ScreenMetrics],
    after_metrics: ScreenMetrics,
    log_sum: ParsedLogSummary,
    faults: dict[str, str],
    shot_path: Path,
) -> StepResult:
    reasons: list[str] = []
    vdiff = viewport_diff_pct(before_metrics, after_metrics)

    if after_metrics.pill_state != spec.expect_pill:
        reasons.append(f"pill={after_metrics.pill_state} (expected {spec.expect_pill})")

    if after_metrics.is_error_page:
        reasons.append(f"error_page_displayed (red_icon_px={after_metrics.error_icon_px})")

    if "ANY" not in spec.expect_log_modes and log_sum.last_mode != "NO_LOAD":
        # Only enforce log_mode when the drained load line actually matches this step (avoids open_log 1-step lag)
        matches_step = True
        if spec.require_url_contains and log_sum.last_url:
            matches_step = spec.require_url_contains.lower() in log_sum.last_url.lower()
        elif spec.category == "pill_toggle" and after_metrics.pill_state == spec.expect_pill:
            # On Live <-> Native toggles of the SAME URL, the previous step's `loaded` line can drain
            # into this step's window; trust the 0-lag framebuffer pill unless this step's toggle drained.
            want_toggle = "live" if spec.expect_pill == "LIVE" else "native"
            matches_step = any(t["mode"] == want_toggle for t in log_sum.toggles)
        if matches_step and log_sum.last_mode not in spec.expect_log_modes:
            reasons.append(f"log_mode={log_sum.last_mode} (expected {'|'.join(spec.expect_log_modes)})")
    elif "ANY" not in spec.expect_log_modes and "NO_LOAD" not in spec.expect_log_modes and log_sum.last_mode == "NO_LOAD":
        # Only fail NO_LOAD if pill also didn't match OR screen didn't change at all
        if after_metrics.pill_state != spec.expect_pill or (vdiff < 1.0 and after_metrics.viewport_is_blank):
            reasons.append(f"log_mode=NO_LOAD (expected {'|'.join(spec.expect_log_modes)})")

    if spec.require_non_blank and after_metrics.viewport_is_blank:
        reasons.append(
            f"viewport_blank (dom={after_metrics.viewport_dominant_ratio}, dist={after_metrics.viewport_distinct_buckets})"
        )

    if spec.require_no_504 and log_sum.http_504s:
        reasons.append(f"{len(log_sum.http_504s)}x HTTP 504 timeout")

    if spec.require_no_fallback and log_sum.fallbacks:
        reasons.append(f"{len(log_sum.fallbacks)}x Native fallback ({log_sum.fallbacks[-1]['err'][:60]})")

    if spec.require_no_tile_err and log_sum.tile_errors:
        reasons.append(f"{len(log_sum.tile_errors)}x glass tile error")

    if log_sum.failed:
        reasons.append(f"load_failed ({log_sum.failed[-1]['err'][:60]})")

    if spec.require_url_contains:
        all_urls = [ld["url"] for ld in log_sum.loads] + log_sum.navigates
        if all_urls and not any(spec.require_url_contains.lower() in u.lower() for u in all_urls):
            # Only fail if screen also failed to change or pill mismatched (open_log can lag a previous URL)
            if after_metrics.pill_state != spec.expect_pill or vdiff < 5.0:
                reasons.append(f"url={log_sum.last_url!r} missing {spec.require_url_contains!r}")

    if spec.require_url_not_contains:
        url_check = log_sum.last_url or (log_sum.navigates[-1] if log_sum.navigates else "")
        if spec.require_url_not_contains.lower() in url_check.lower():
            reasons.append(f"url={url_check!r} unexpectedly contains {spec.require_url_not_contains!r}")

    if spec.require_visual_change_or_event:
        had_event = bool(
            log_sum.navigates
            or log_sum.links
            or log_sum.loads
            or log_sum.refreshes
            or log_sum.scrolls
            or any("/v1/tap" in r["path"] or "/v1/open" in r["path"] for r in log_sum.agent_glass)
        )
        if not had_event and vdiff < 1.5:
            reasons.append(f"no_effect (no nav/tap/scroll log and visual_diff={vdiff}%)")

    if faults:
        reasons.append(f"DEVICE_FAULTS={faults}")

    return StepResult(
        index=idx,
        id=spec.id,
        category=spec.category,
        desc=spec.desc,
        passed=len(reasons) == 0,
        reasons=reasons,
        elapsed_s=elapsed,
        expect_pill=spec.expect_pill,
        actual_pill=after_metrics.pill_state,
        log_mode=log_sum.last_mode,
        last_url=log_sum.last_url,
        viewport_blank=after_metrics.viewport_is_blank,
        viewport_diff_pct=vdiff,
        http_504_count=len(log_sum.http_504s),
        tile_error_count=len(log_sum.tile_errors),
        fallback_count=len(log_sum.fallbacks),
        faults=faults,
        screenshot=str(shot_path),
        screen_metrics=after_metrics.to_dict(),
        log_summary=log_sum.to_dict(),
    )


def print_scorecard(results: list[StepResult], dev: FogonaDevice, report_path: Path) -> None:
    print("\n" + "=" * 116)
    print(
        f"{'#':>2s} {'STEP':22s} {'RES':4s} {'PILL':12s} {'LOG_MODE':11s} "
        f"{'TIME':>6s} {'504':>3s} {'TERR':>4s} {'FB':>2s} {'BLNK':>4s}  NOTES"
    )
    print("-" * 116)
    for r in results:
        res_s = "PASS" if r.passed else "FAIL"
        pill_s = f"{r.actual_pill}/{r.expect_pill}"
        blnk_s = "YES" if r.viewport_blank else "no"
        note = "; ".join(r.reasons) if r.reasons else (r.last_url[:48] if r.last_url else "ok")
        print(
            f"{r.index:02d} {r.id:22s} {res_s:4s} {pill_s:12s} {r.log_mode:11s} "
            f"{r.elapsed_s:5.1f}s {r.http_504_count:3d} {r.tile_error_count:4d} "
            f"{r.fallback_count:2d} {blnk_s:>4s}  {note}"
        )
    print("=" * 116)

    passed = sum(1 for r in results if r.passed)
    failed = len(results) - passed
    all_glass = [g for r in results for g in r.log_summary.get("agent_glass", [])]
    latencies = [g["ms"] for g in all_glass if not g.get("timeout")]
    tot_504 = sum(r.http_504_count for r in results)
    tot_terr = sum(r.tile_error_count for r in results)
    tot_fb = sum(r.fallback_count for r in results)
    tot_blank = sum(1 for r in results if r.viewport_blank)
    faults = dev.nonzero_faults()

    p50 = int(statistics.median(latencies)) if latencies else 0
    pmax = max(latencies) if latencies else 0
    print(
        f"SUMMARY: {passed}/{len(results)} PASS, {failed} FAIL | "
        f"glass_reqs={len(all_glass)} (p50={p50}ms, max={pmax}ms) | "
        f"504s={tot_504} tile_errs={tot_terr} fallbacks={tot_fb} blank={tot_blank} | "
        f"faults={len(faults)} log_dropped_bytes={dev.dropped_bytes}"
    )
    print(f"REPORT:  {report_path}")


def main(argv: Optional[list[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Reusable on-device Ladybird + VioletGlass QA evaluation suite for Moto Fogona."
    )
    ap.add_argument(
        "--location",
        help="USB locationID hex (e.g. 0x04100000). Required if >1 Fogona devices are attached.",
    )
    ap.add_argument(
        "--fogona-host",
        help="Path to fogona-host binary (auto-detected if omitted).",
    )
    ap.add_argument(
        "--suite",
        choices=("quick", "full"),
        default="full",
        help="Test suite profile (default: full).",
    )
    ap.add_argument(
        "--steps",
        help="Optional comma-separated subset of step IDs to run (overrides --suite).",
    )
    ap.add_argument(
        "--out",
        default="/tmp/ladybird-device-eval",
        help="Output directory for screenshots and report.json.",
    )
    ap.add_argument(
        "--list-devices",
        action="store_true",
        help="List attached Fogona devices and exit.",
    )
    ap.add_argument(
        "--list-steps",
        action="store_true",
        help="List all available step IDs and exit.",
    )
    args = ap.parse_args(argv)

    all_steps = build_steps()
    if args.list_steps:
        for i, st in enumerate(all_steps, 1):
            print(f"{i:02d} {st.id:22s} [{','.join(st.suites):10s}] {st.desc}")
        return 0

    try:
        fh_bin = find_fogona_host(args.fogona_host)
        if args.list_devices:
            devs = list_fogona_devices(fh_bin)
            if not devs:
                print("No VioletOS Fogona devices attached.")
                return 1
            for d in devs:
                print(d["raw"])
            return 0

        location = resolve_device_location(fh_bin, args.location)
    except (FileNotFoundError, RuntimeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    if args.steps:
        want = [s.strip() for s in args.steps.split(",") if s.strip()]
        by_id = {st.id: st for st in all_steps}
        missing = [w for w in want if w not in by_id]
        if missing:
            print(f"Unknown step IDs: {missing}", file=sys.stderr)
            return 2
        selected = [by_id[w] for w in want]
    else:
        selected = [st for st in all_steps if args.suite in st.suites]

    print(
        f"Ladybird Device Eval | device={location} | suite={args.suite} "
        f"| steps={len(selected)} | out={out_dir}",
        flush=True,
    )

    dev = FogonaDevice(fh_bin, location, out_dir)
    needed = dev.needed()
    if needed:
        print(f"ERROR: {needed}", file=sys.stderr)
        return usb_access.REFUSED
    dev.poll_logs()  # Establish initial open_log_wr anchor
    init_metrics = dev.ensure_ready()
    print(f"Initial screen state: pill={init_metrics.pill_state} blank={init_metrics.viewport_is_blank}", flush=True)

    results: list[StepResult] = []
    ctx: dict = {"last_metrics": init_metrics}
    t_suite_start = time.monotonic()

    for idx, spec in enumerate(selected, 1):
        print(f"\n[{idx:02d}/{len(selected):02d}] {spec.id}: {spec.desc}", flush=True)
        before_m: Optional[ScreenMetrics] = ctx.get("last_metrics")
        # Guard against leftover keyboard or bottom sheet overlay from a previous step
        if before_m and before_m.pill_state in ("EDITING", "SHEET_OPEN"):
            dev.dismiss_overlays()

        pos, wait_kind, timeout = spec.action(dev, ctx)
        log_sum, elapsed = dev.wait_for_settle(
            pos,
            timeout=timeout,
            kind=wait_kind,
            before_metrics=before_m,
            expect_url_substr=spec.require_url_contains,
        )
        shot_path, after_m = dev.capture_screen(f"{idx:02d}-{spec.id}")
        # One more log poll after screenshot to catch any late fault/tile log
        extra = dev.lines_since(pos)
        log_sum = parse_log_lines(extra)
        faults = dev.nonzero_faults()

        res = evaluate_step(spec, idx, elapsed, before_m, after_m, log_sum, faults, shot_path)
        results.append(res)
        ctx["last_metrics"] = after_m

        tag = "PASS" if res.passed else "FAIL"
        print(
            f"  -> {tag} | pill={res.actual_pill} (exp {res.expect_pill}) | mode={res.log_mode} "
            f"| {res.elapsed_s:.1f}s | 504={res.http_504_count} terr={res.tile_error_count} "
            f"fb={res.fallback_count} blank={res.viewport_blank} diff={res.viewport_diff_pct}%",
            flush=True,
        )
        if res.reasons:
            print(f"     REASONS: {'; '.join(res.reasons)}", flush=True)
        if res.last_url:
            print(f"     URL: {res.last_url}", flush=True)

    report = {
        "device_location": location,
        "suite": args.suite,
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "total_elapsed_s": round(time.monotonic() - t_suite_start, 2),
        "passed_count": sum(1 for r in results if r.passed),
        "failed_count": sum(1 for r in results if not r.passed),
        "total_steps": len(results),
        "device_faults": dev.nonzero_faults(),
        "log_dropped_bytes": dev.dropped_bytes,
        "steps": [dataclasses.asdict(r) for r in results],
    }
    report_path = out_dir / "report.json"
    report_path.write_text(json.dumps(report, indent=2))
    print_scorecard(results, dev, report_path)

    all_ok = (report["failed_count"] == 0) and (len(report["device_faults"]) == 0)
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
