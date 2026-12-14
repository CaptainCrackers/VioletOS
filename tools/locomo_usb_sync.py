#!/usr/bin/env python3
"""USB Locomo Music Sync Bridge for VioletOS handsets.

Syncs Locomo Music tracks (Favorites or full library) and `/data/music/library.json`
from macOS directly onto a USB-connected VioletOS handset without Wi-Fi or Chariot Relay.

Uses the handset's existing USB `/data/<rel>` bulk file-transfer channel
(`runtime/open/mod.rs::usb_installs`, `services/usb-diagnostics/process.rs`, and
`targets/moto-g-play-2024/fogona_supervisor.h`), so it works on already-flashed
VioletOS handsets (both Moto G Pure "VioletOS Diagnostics" and Moto G Play 2024
"VioletOS Fogona"). The phone takes nothing while Settings, USB access is off.

Examples:
    tools/locomo_usb_sync.py --favorites --dry-run
    tools/locomo_usb_sync.py --favorites
    tools/locomo_usb_sync.py --all --device 3-1.2
    tools/locomo_usb_sync.py --list-devices
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import hashlib
import json
import math
import os
import plistlib
import re
import shutil
import sqlite3
import struct
import subprocess
import sys
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Protocol, Sequence, Set, Tuple

import usb_access

# Canonical 18 Locomo stations, matching apps/open/music/src/library.rs::STATIONS
# and companion/mac/VioletAgent/LocomoPlugin.swift.
STATIONS: Tuple[str, ...] = (
    "Future French House",
    "Latin House",
    "House",
    "Synth-Pop",
    "Indie Pop",
    "Classic Rock",
    "Punk Rock",
    "Boom Bap",
    "Lo-Fi Hip-Hop",
    "Country Pop",
    "Cool Jazz",
    "Jazz Fusion",
    "Techno",
    "Latin Techno",
    "Indie Folk",
    "Thrash Metal",
    "Progressive Metal",
    "Cinematic Hip-Hop",
)

STATION_BY_SLUG: Dict[str, str] = {
    s.lower().replace(" ", "-"): s for s in STATIONS
}

DEFAULT_LOCOMO_LIBRARY = (
    Path.home() / "Library" / "Application Support" / "com.locomomusic.mac" / "library"
)
DEFAULT_CACHE_DIR = Path.home() / "Library" / "Caches" / "VioletAgent-Locomo"
DEFAULT_STATE_FILENAME = "usb-sync-state.json"

ALLOWED_BITRATES = ("48k", "64k", "96k", "128k", "160k", "192k", "256k", "320k")
MIN_VALID_MP3_BYTES = 1025  # apps/open/music/src/library.rs checks m.len() > 1024
MAX_MP3_BYTES_LOW = 4 * 1024 * 1024
MAX_MP3_BYTES_HIGH = 16 * 1024 * 1024

# VioletOS USB identity & install window protocol constants
VIOLET_USB_VID = 0x1209
VIOLET_USB_PID = 0x0001
VIOLET_USB_PRODUCTS = ("VioletOS Diagnostics", "VioletOS Fogona")

LIBUSB_ERROR_PIPE = -9
USB_DIR_OUT = 0x40
USB_DIR_IN = 0xC0
USB_REQ_DISPLAY_STATUS = 0x46
USB_REQ_STATUS = 0x51
USB_REQ_INSTALL_STATE = 0x48
USB_REQ_INSTALL_COMMIT = 0x49
USB_REQ_INSTALL_DATA = 0x4A
USB_REQ_INSTALL_BULK_ARM = 0x4B
USB_EP_BULK_OUT = 0x01
USB_BLOCK_SIZE = 65536
USB_CONTROL_CHUNK = 4096
USB_MAX_COMMIT_BYTES = 200
USB_MAX_PATH_BYTES = USB_MAX_COMMIT_BYTES - 8  # 192 bytes


class UsbStall(Exception):
    """The phone refused a request; the transport finds out why (tools/usb_access.py)."""


class SyncError(RuntimeError):
    """Raised on recoverable user-facing USB sync failures."""


@dataclass(frozen=True)
class Track:
    """Matches apps/open/music/src/library.rs::Track byte-for-byte in JSON."""

    id: str
    title: str
    station: str
    duration_ms: int
    favorite: bool = False
    played: bool = False
    remake: bool = False
    created_at: int = 0

    def to_library_dict(self) -> Dict[str, Any]:
        return {
            "id": self.id,
            "title": self.title,
            "station": self.station,
            "duration_ms": self.duration_ms,
            "favorite": self.favorite,
            "played": self.played,
            "remake": self.remake,
            "created_at": self.created_at,
        }


@dataclass(frozen=True)
class UsbDeviceInfo:
    product: str
    port: str
    location_id: int
    bus: int = 0

    @property
    def location_hex(self) -> str:
        return f"0x{self.location_id:08x}"

    @property
    def state_key(self) -> str:
        return f"{self.product}:{self.port or self.location_hex}"

    def to_dict(self) -> Dict[str, Any]:
        return {
            "product": self.product,
            "port": self.port,
            "location": self.location_hex,
            "bus": self.bus,
        }


# ---------------------------------------------------------------------------
# Locomo Music macOS library reading
# ---------------------------------------------------------------------------


def station_from_category_key(category_key: Optional[str]) -> str:
    if not category_key:
        return "Locomo Music"
    slug = category_key.rsplit("/", 1)[-1].strip().lower()
    return STATION_BY_SLUG.get(slug, "Locomo Music")


def parse_track_row(row: Dict[str, Any]) -> Optional[Track]:
    raw_id = row.get("id")
    if not isinstance(raw_id, str):
        return None
    try:
        normalized_id = str(uuid.UUID(raw_id.strip())).lower()
    except (ValueError, AttributeError):
        return None

    raw_dur = row.get("duration")
    try:
        dur = float(raw_dur)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(dur) or dur <= 0.0 or dur > 600.0:
        return None

    raw_title = row.get("title")
    if isinstance(raw_title, str) and raw_title.strip():
        title = raw_title[:100]
    else:
        title = "Untitled song"

    station = station_from_category_key(row.get("category_key"))
    duration_ms = max(1, int(dur * 1000.0))
    favorite = bool(row.get("is_favorite") or 0)
    played = bool(row.get("is_played") or 0)
    remake_src = row.get("remake_source_track_id")
    remake = bool(isinstance(remake_src, str) and remake_src)
    raw_created = row.get("created_at")
    try:
        created_at = int(raw_created) if raw_created is not None else 0
    except (TypeError, ValueError):
        created_at = 0

    return Track(
        id=normalized_id,
        title=title,
        station=station,
        duration_ms=duration_ms,
        favorite=favorite,
        played=played,
        remake=remake,
        created_at=created_at,
    )


def read_locomo_library(library_dir: Path = DEFAULT_LOCOMO_LIBRARY) -> List[Track]:
    """Read all valid tracks from Locomo Music's SQLite database (read-only)."""
    db_path = library_dir / "music.sqlite"
    if not db_path.is_file():
        raise SyncError(
            f"Locomo Music library not found at {db_path}. "
            "Open Locomo Music and finish setup, or pass --library DIR."
        )

    uri = f"file:{db_path}?mode=ro"
    try:
        conn = sqlite3.connect(uri, uri=True, timeout=2.0)
    except sqlite3.Error as exc:
        raise SyncError(f"Could not open Locomo database {db_path}: {exc}") from exc

    conn.row_factory = sqlite3.Row
    try:
        cur = conn.execute(
            "SELECT id, title, category_key, duration, is_favorite, is_played, "
            "remake_source_track_id, created_at "
            "FROM generation "
            "WHERE duration > 0 AND duration <= 600 "
            "ORDER BY created_at DESC, id"
        )
        tracks: List[Track] = []
        for r in cur.fetchall():
            track = parse_track_row(dict(r))
            if track is not None:
                tracks.append(track)
        return tracks
    except sqlite3.Error as exc:
        raise SyncError(f"Failed reading Locomo database {db_path}: {exc}") from exc
    finally:
        conn.close()


def find_source_audio(library_dir: Path, track_id: str) -> Optional[Path]:
    """Locate the track's source audio file under <library>/generations/."""
    gen_dir = library_dir / "generations"
    for ext in (".m4a", ".mp3"):
        candidate = gen_dir / f"{track_id}{ext}"
        if candidate.is_file() and candidate.stat().st_size > 0:
            return candidate
    return None


def serialize_library_json(tracks: Sequence[Track]) -> bytes:
    """Serialize tracks in the exact compact JSON format library::load_index reads."""
    payload = [t.to_library_dict() for t in tracks]
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


# ---------------------------------------------------------------------------
# MP3 transcoding & shared VioletAgent-Locomo cache
# ---------------------------------------------------------------------------


def find_ffmpeg(explicit: Optional[str] = None) -> Optional[str]:
    candidates: List[Optional[str]] = [
        explicit,
        os.environ.get("VIOLET_FFMPEG"),
        str(
            Path.home()
            / "Library"
            / "Application Support"
            / "Violet Agent"
            / "ffmpeg"
        ),
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        shutil.which("ffmpeg"),
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def cached_mp3_path(cache_dir: Path, track_id: str, bitrate: str) -> Path:
    return cache_dir / f"{track_id}-{bitrate}.mp3"


def is_cache_fresh(cached: Path, source: Path) -> bool:
    if not cached.is_file():
        return False
    cst = cached.stat()
    if cst.st_size < MIN_VALID_MP3_BYTES:
        return False
    sst = source.stat()
    return cst.st_mtime_ns >= sst.st_mtime_ns


def ensure_mp3(
    source: Path,
    track_id: str,
    cache_dir: Path = DEFAULT_CACHE_DIR,
    bitrate: str = "192k",
    ffmpeg_path: Optional[str] = None,
) -> Tuple[Path, bool]:
    """Return `(mp3_path, was_encoded)` using Violet Agent's shared MP3 cache."""
    if bitrate not in ALLOWED_BITRATES:
        raise SyncError(
            f"Unsupported bitrate {bitrate!r}; choose from {', '.join(ALLOWED_BITRATES)}"
        )

    # If the source is already a valid MP3, use it directly.
    if source.suffix.lower() == ".mp3":
        if source.stat().st_size < MIN_VALID_MP3_BYTES:
            raise SyncError(f"Source MP3 {source} is too small to be valid.")
        return source, False

    cached = cached_mp3_path(cache_dir, track_id, bitrate)
    if is_cache_fresh(cached, source):
        return cached, False

    ffmpeg = find_ffmpeg(ffmpeg_path)
    if not ffmpeg:
        raise SyncError(
            "ffmpeg not found. Install ffmpeg or set up Locomo in Violet Agent "
            "(~/Library/Application Support/Violet Agent/ffmpeg), or pass --ffmpeg PATH."
        )

    cache_dir.mkdir(parents=True, exist_ok=True)
    limit = MAX_MP3_BYTES_LOW if bitrate == "48k" else MAX_MP3_BYTES_HIGH
    tmp = cache_dir / f".{track_id}-{bitrate}.{os.getpid()}.tmp"
    cmd = [
        ffmpeg,
        "-v",
        "error",
        "-nostdin",
        "-y",
        "-i",
        str(source),
        "-map",
        "0:a:0",
        "-t",
        "600",
        "-ar",
        "48000",
        "-ac",
        "2",
        "-codec:a",
        "libmp3lame",
        "-b:a",
        bitrate,
        "-q:a",
        "0",
        "-f",
        "mp3",
        "-fs",
        str(limit),
        str(tmp),
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            raise SyncError(f"ffmpeg failed encoding {source.name}: {err or proc.returncode}")
        if not tmp.is_file() or tmp.stat().st_size < MIN_VALID_MP3_BYTES:
            raise SyncError(f"ffmpeg produced an empty or truncated MP3 for {source.name}")
        if tmp.stat().st_size >= limit:
            raise SyncError(f"Encoded MP3 for {source.name} hit size limit ({limit} bytes)")
        os.replace(tmp, cached)
        return cached, True
    except subprocess.TimeoutExpired as exc:
        raise SyncError(f"ffmpeg timed out encoding {source.name}") from exc
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# ---------------------------------------------------------------------------
# Per-device sync manifest (tracks already pushed over USB)
# ---------------------------------------------------------------------------


class SyncStateStore:
    """Persists per-device synced track receipts so repeat USB syncs skip existing tracks."""

    def __init__(self, path: Path):
        self.path = path
        self._data: Dict[str, Any] = {"version": 1, "devices": {}}
        self._load()

    def _load(self) -> None:
        if not self.path.is_file():
            return
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
            if isinstance(raw, dict) and isinstance(raw.get("devices"), dict):
                self._data = raw
        except (OSError, json.JSONDecodeError):
            # Corrupt state file -> treat as empty so we safely re-sync.
            self._data = {"version": 1, "devices": {}}

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_name(f".{self.path.name}.{os.getpid()}.tmp")
        tmp.write_text(json.dumps(self._data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(tmp, self.path)

    def device_tracks(self, device_key: str) -> Dict[str, Dict[str, Any]]:
        dev = self._data.setdefault("devices", {}).setdefault(device_key, {})
        tracks = dev.setdefault("tracks", {})
        if not isinstance(tracks, dict):
            tracks = {}
            dev["tracks"] = tracks
        return tracks

    def is_track_synced(
        self,
        device_key: str,
        track_id: str,
        source: Path,
        bitrate: str,
        cached_mp3: Optional[Path] = None,
    ) -> bool:
        rec = self.device_tracks(device_key).get(track_id)
        if not isinstance(rec, dict):
            return False
        if rec.get("bitrate") != bitrate:
            return False
        sst = source.stat()
        if rec.get("source_size") != sst.st_size or rec.get("source_mtime_ns") != sst.st_mtime_ns:
            return False
        if cached_mp3 is not None and cached_mp3.is_file():
            if rec.get("mp3_size") != cached_mp3.stat().st_size:
                return False
        return True

    def record_track(
        self,
        device_key: str,
        track_id: str,
        source: Path,
        bitrate: str,
        mp3_bytes: bytes,
    ) -> None:
        sst = source.stat()
        self.device_tracks(device_key)[track_id] = {
            "bitrate": bitrate,
            "mp3_size": len(mp3_bytes),
            "mp3_sha256": sha256_bytes(mp3_bytes),
            "source_size": sst.st_size,
            "source_mtime_ns": sst.st_mtime_ns,
            "synced_at": int(time.time()),
        }
        self.save()

    def resolve_dry_run_key(self, explicit: Optional[str]) -> str:
        devices = self._data.get("devices", {})
        if explicit:
            if explicit in devices:
                return explicit
            for key in devices:
                if key.endswith(f":{explicit}") or explicit.lower() in key.lower():
                    return key
            return explicit
        if len(devices) == 1:
            return next(iter(devices))
        return "dry-run"

    def record_index(self, device_key: str, index_bytes: bytes, track_count: int) -> None:
        dev = self._data.setdefault("devices", {}).setdefault(device_key, {})
        dev["library_json"] = {
            "size": len(index_bytes),
            "sha256": sha256_bytes(index_bytes),
            "track_count": track_count,
            "synced_at": int(time.time()),
        }
        self.save()


# ---------------------------------------------------------------------------
# USB /data/<rel> wire protocol (identical on G Pure and Fogona)
# ---------------------------------------------------------------------------


def validate_data_relpath(relpath: str) -> str:
    """Validate a relative `/data/` path matching runtime/open/mod.rs::usb_installs."""
    if not relpath or relpath.startswith("/") or relpath.startswith("."):
        raise ValueError(f"Invalid /data relative path: {relpath!r}")
    parts = relpath.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise ValueError(f"Invalid /data relative path segments: {relpath!r}")
    full = f"data/{relpath}"
    if len(full.encode("utf-8")) > USB_MAX_PATH_BYTES:
        raise ValueError(f"USB install path too long (> {USB_MAX_PATH_BYTES} B): {full!r}")
    return full


class RawUsbOps(Protocol):
    """Low-level USB transfer operations for the VioletOS install window."""

    use_bulk: bool
    bulk_max_packet: int

    def control_out(self, request: int, value: int, index: int, data: bytes, timeout_ms: int) -> None: ...
    def control_in(self, request: int, value: int, index: int, length: int, timeout_ms: int) -> bytes: ...
    def bulk_out(self, endpoint: int, data: bytes, timeout_ms: int) -> None: ...


def stream_data_push(
    ops: RawUsbOps,
    relpath: str,
    payload: bytes,
    *,
    block_size: int = USB_BLOCK_SIZE,
    sleep_fn: Callable[[float], None] = time.sleep,
    max_poll_tries: int = 30000,
    on_progress: Optional[Callable[[int, int], None]] = None,
) -> None:
    """Stream `payload` to `/data/<relpath>` using VioletOS's USB install protocol.

    Protocol (shared by `services/usb-diagnostics/process.rs` and
    `targets/moto-g-play-2024/fogona_supervisor.h` -> `runtime/open/mod.rs`):
      1. For each 64 KiB block:
         - Bulk path: `0x40/0x4b` (arm/reset bulk window), EP1 OUT bulk transfer,
           plus ZLP when `0 < len(block) < 65536 and len(block) % max_packet == 0`.
         - Control fallback: 4 KiB page-aligned `0x40/0x4a` writes.
         - Read commit state (`0xc0/0x48`, 12 bytes: `commit, done, result`).
         - Send commit (`0x40/0x49`): `<offset:u32le><block_len:u32le><"data/" + relpath>`.
         - Poll `0xc0/0x48` until `done == (commit + 1) & 0xffffffff` and verify `result == 0`.
      2. Final EOF commit with `offset = len(payload)`, `block_len = 0` so Open Runtime
         logs & flushes the file to persistent storage.
    """
    if not payload:
        raise ValueError("Cannot push an empty file over USB data-push")
    full_name = validate_data_relpath(relpath).encode("utf-8")
    total = len(payload)

    def commit_and_wait(offset: int, length: int) -> None:
        state = ops.control_in(USB_REQ_INSTALL_STATE, 0, 0, 12, 3000)
        if len(state) != 12:
            raise SyncError(f"Short USB install state reply ({len(state)} bytes)")
        serial, _, _ = struct.unpack("<III", state)
        want_serial = (serial + 1) & 0xFFFFFFFF
        commit_pkt = struct.pack("<II", offset, length) + full_name
        ops.control_out(USB_REQ_INSTALL_COMMIT, 0, 0, commit_pkt, 3000)
        poll_delay = 0.0003 if ops.use_bulk else 0.002
        for _ in range(max_poll_tries):
            reply = ops.control_in(USB_REQ_INSTALL_STATE, 0, 0, 12, 3000)
            if len(reply) == 12:
                _, done, result = struct.unpack("<III", reply)
                if done == want_serial:
                    if result == 2:
                        raise UsbStall("the Open Runtime does not allow it")
                    if result != 0:
                        raise SyncError(
                            f"Handset Open Runtime refused /data/{relpath} at offset {offset} (result={result})"
                        )
                    return
            sleep_fn(poll_delay)
        raise SyncError(f"Timed out waiting for handset to commit /data/{relpath} at offset {offset}")

    offset = 0
    while offset < total:
        block = payload[offset : offset + block_size]
        n = len(block)
        if ops.use_bulk:
            ops.control_out(USB_REQ_INSTALL_BULK_ARM, 0, 0, b"", 3000)
            ops.bulk_out(USB_EP_BULK_OUT, block, 5000)
            # DWC3 (Fogona) ends a short bulk transfer at a short packet; when a
            # <64 KiB block is an exact multiple of wMaxPacketSize (512 in HS, 64 in FS),
            # send a zero-length packet so both Fogona and G Pure complete cleanly.
            pkt = ops.bulk_max_packet or 512
            if n < block_size and (n % pkt) == 0:
                ops.bulk_out(USB_EP_BULK_OUT, b"", 5000)
        else:
            for at in range(0, n, USB_CONTROL_CHUNK):
                chunk = block[at : at + USB_CONTROL_CHUNK]
                ops.control_out(
                    USB_REQ_INSTALL_DATA,
                    at & 0xFFFF,
                    (at >> 16) & 0xFFFF,
                    chunk,
                    3000,
                )
        commit_and_wait(offset, n)
        offset += n
        if on_progress is not None:
            on_progress(offset, total)

    # Final empty block triggers persistence / flush on the handset.
    commit_and_wait(total, 0)


# ---------------------------------------------------------------------------
# USB Transport abstraction & concrete backends
# ---------------------------------------------------------------------------


class UsbTransport(Protocol):
    device_info: UsbDeviceInfo

    def push_data(
        self,
        relpath: str,
        payload: bytes,
        on_progress: Optional[Callable[[int, int], None]] = None,
    ) -> None: ...

    def remote_track_ids(self) -> Optional[Set[str]]: ...

    def close(self) -> None: ...


# --- Backend 1: Direct libusb-1.0 via ctypes (supports G Pure AND Fogona) ---


class _LibUsbDeviceDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("bcdUSB", ctypes.c_uint16),
        ("bDeviceClass", ctypes.c_uint8),
        ("bDeviceSubClass", ctypes.c_uint8),
        ("bDeviceProtocol", ctypes.c_uint8),
        ("bMaxPacketSize0", ctypes.c_uint8),
        ("idVendor", ctypes.c_uint16),
        ("idProduct", ctypes.c_uint16),
        ("bcdDevice", ctypes.c_uint16),
        ("iManufacturer", ctypes.c_uint8),
        ("iProduct", ctypes.c_uint8),
        ("iSerialNumber", ctypes.c_uint8),
        ("bNumConfigurations", ctypes.c_uint8),
    ]


class _LibUsbEndpointDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("bEndpointAddress", ctypes.c_uint8),
        ("bmAttributes", ctypes.c_uint8),
        ("wMaxPacketSize", ctypes.c_uint16),
        ("bInterval", ctypes.c_uint8),
        ("bRefresh", ctypes.c_uint8),
        ("bSynchAddress", ctypes.c_uint8),
        ("extra", ctypes.POINTER(ctypes.c_uint8)),
        ("extra_length", ctypes.c_int),
    ]


class _LibUsbInterfaceDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("bInterfaceNumber", ctypes.c_uint8),
        ("bAlternateSetting", ctypes.c_uint8),
        ("bNumEndpoints", ctypes.c_uint8),
        ("bInterfaceClass", ctypes.c_uint8),
        ("bInterfaceSubClass", ctypes.c_uint8),
        ("bInterfaceProtocol", ctypes.c_uint8),
        ("iInterface", ctypes.c_uint8),
        ("endpoint", ctypes.POINTER(_LibUsbEndpointDescriptor)),
        ("extra", ctypes.POINTER(ctypes.c_uint8)),
        ("extra_length", ctypes.c_int),
    ]


class _LibUsbInterface(ctypes.Structure):
    _fields_ = [
        ("altsetting", ctypes.POINTER(_LibUsbInterfaceDescriptor)),
        ("num_altsetting", ctypes.c_int),
    ]


class _LibUsbConfigDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("wTotalLength", ctypes.c_uint16),
        ("bNumInterfaces", ctypes.c_uint8),
        ("bConfigurationValue", ctypes.c_uint8),
        ("iConfiguration", ctypes.c_uint8),
        ("bmAttributes", ctypes.c_uint8),
        ("MaxPower", ctypes.c_uint8),
        ("interface", ctypes.POINTER(_LibUsbInterface)),
        ("extra", ctypes.POINTER(ctypes.c_uint8)),
        ("extra_length", ctypes.c_int),
    ]


def find_libusb_library() -> Optional[str]:
    candidates: List[Optional[str]] = [
        os.environ.get("VIOLET_LIBUSB"),
        "/opt/homebrew/lib/libusb-1.0.dylib",
        "/usr/local/lib/libusb-1.0.dylib",
        "/opt/local/lib/libusb-1.0.dylib",
        ctypes.util.find_library("usb-1.0"),
    ]
    for cand in candidates:
        if not cand:
            continue
        if "/" in cand and not os.path.exists(cand):
            continue
        return cand
    return None


def _load_libusb() -> Optional[ctypes.CDLL]:
    path = find_libusb_library()
    if not path:
        return None
    try:
        lib = ctypes.CDLL(path)
    except OSError:
        return None

    lib.libusb_init.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
    lib.libusb_init.restype = ctypes.c_int
    lib.libusb_exit.argtypes = [ctypes.c_void_p]
    lib.libusb_exit.restype = None
    lib.libusb_get_device_list.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))]
    lib.libusb_get_device_list.restype = ctypes.c_ssize_t
    lib.libusb_free_device_list.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_int]
    lib.libusb_free_device_list.restype = None
    lib.libusb_get_device_descriptor.argtypes = [ctypes.c_void_p, ctypes.POINTER(_LibUsbDeviceDescriptor)]
    lib.libusb_get_device_descriptor.restype = ctypes.c_int
    lib.libusb_get_bus_number.argtypes = [ctypes.c_void_p]
    lib.libusb_get_bus_number.restype = ctypes.c_uint8
    lib.libusb_get_port_numbers.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint8), ctypes.c_int]
    lib.libusb_get_port_numbers.restype = ctypes.c_int
    lib.libusb_open.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    lib.libusb_open.restype = ctypes.c_int
    lib.libusb_close.argtypes = [ctypes.c_void_p]
    lib.libusb_close.restype = None
    lib.libusb_get_device.argtypes = [ctypes.c_void_p]
    lib.libusb_get_device.restype = ctypes.c_void_p
    lib.libusb_get_string_descriptor_ascii.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint8,
        ctypes.c_char_p,
        ctypes.c_int,
    ]
    lib.libusb_get_string_descriptor_ascii.restype = ctypes.c_int
    lib.libusb_get_configuration.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
    lib.libusb_get_configuration.restype = ctypes.c_int
    lib.libusb_set_configuration.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.libusb_set_configuration.restype = ctypes.c_int
    lib.libusb_get_active_config_descriptor.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.POINTER(_LibUsbConfigDescriptor)),
    ]
    lib.libusb_get_active_config_descriptor.restype = ctypes.c_int
    lib.libusb_free_config_descriptor.argtypes = [ctypes.POINTER(_LibUsbConfigDescriptor)]
    lib.libusb_free_config_descriptor.restype = None
    lib.libusb_claim_interface.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.libusb_claim_interface.restype = ctypes.c_int
    lib.libusb_release_interface.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.libusb_release_interface.restype = ctypes.c_int
    lib.libusb_control_transfer.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint8,
        ctypes.c_uint8,
        ctypes.c_uint16,
        ctypes.c_uint16,
        ctypes.c_char_p,
        ctypes.c_uint16,
        ctypes.c_uint,
    ]
    lib.libusb_control_transfer.restype = ctypes.c_int
    lib.libusb_bulk_transfer.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint8,
        ctypes.c_char_p,
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_int),
        ctypes.c_uint,
    ]
    lib.libusb_bulk_transfer.restype = ctypes.c_int
    lib.libusb_error_name.argtypes = [ctypes.c_int]
    lib.libusb_error_name.restype = ctypes.c_char_p
    return lib


def format_usb_location(bus: int, ports: Sequence[int]) -> Tuple[str, int]:
    """Compute both `BUS-PORT.PORT` string and macOS IOKit locationID."""
    loc = (bus & 0xFF) << 24
    parts = [str(bus)]
    for i, p in enumerate(ports[:6]):
        loc |= (p & 0x0F) << (20 - i * 4)
        parts.append(f"{'-' if i == 0 else '.'}{p}")
    return "".join(parts), loc


def decode_usb_location(loc: int) -> Tuple[int, str]:
    """Decode a macOS IOKit locationID (`bus<<24 | p0<<20 | ...`) into `(bus, port_str)`."""
    bus = (loc >> 24) & 0xFF
    ports: List[int] = []
    for shift in (20, 16, 12, 8, 4, 0):
        nib = (loc >> shift) & 0xF
        if nib == 0:
            break
        ports.append(nib)
    port_str = str(bus) if not ports else f"{bus}-{'.'.join(str(p) for p in ports)}"
    return bus, port_str


def parse_selector_to_location_hex(selector: str) -> Optional[str]:
    """Normalize a hex/int locationID or `BUS-PORT[.PORT]` selector into `0xXXXXXXXX`."""
    s = selector.strip()
    if not s:
        return None
    try:
        return f"0x{int(s, 0):08x}"
    except ValueError:
        pass
    m = re.fullmatch(r"(\d+)-(\d+(?:\.\d+)*)", s)
    if m:
        bus = int(m.group(1))
        ports = [int(p) for p in m.group(2).split(".")]
        _, loc = format_usb_location(bus, ports)
        return f"0x{loc:08x}"
    return None


def parse_ioreg_usb_plist(data: bytes) -> List[UsbDeviceInfo]:
    """Extract attached VioletOS handsets (VID 1209:0001) from `ioreg -p IOUSB -w0 -l -a`."""
    if not data:
        return []
    tree = plistlib.loads(data)
    found: List[UsbDeviceInfo] = []
    seen: Set[Tuple[str, int]] = set()

    def walk(node: Any) -> None:
        if isinstance(node, dict):
            vid = node.get("idVendor")
            pid = node.get("idProduct")
            if vid == VIOLET_USB_VID and pid == VIOLET_USB_PID:
                product = (
                    node.get("USB Product Name")
                    or node.get("kUSBProductString")
                    or ""
                )
                if not product:
                    entry_name = str(node.get("IORegistryEntryName") or "")
                    product = entry_name.split("@", 1)[0]
                if product in VIOLET_USB_PRODUCTS:
                    loc = int(node.get("locationID") or 0)
                    key = (product, loc)
                    if key not in seen:
                        seen.add(key)
                        bus, port = decode_usb_location(loc)
                        found.append(
                            UsbDeviceInfo(
                                product=product,
                                port=port,
                                location_id=loc,
                                bus=bus,
                            )
                        )
            for child in node.get("IORegistryEntryChildren", ()):
                walk(child)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(tree)
    found.sort(key=lambda d: (d.product, d.location_id, d.port))
    return found


def list_ioreg_usb_devices() -> List[UsbDeviceInfo]:
    """Native macOS USB enumeration via `ioreg -p IOUSB -w0 -l -a` (no libusb needed)."""
    if sys.platform != "darwin":
        return []
    ioreg = shutil.which("ioreg") or "/usr/sbin/ioreg"
    if not os.path.isfile(ioreg):
        return []
    try:
        proc = subprocess.run(
            [ioreg, "-p", "IOUSB", "-w0", "-l", "-a"],
            capture_output=True,
            timeout=10,
        )
        if proc.returncode != 0 or not proc.stdout:
            return []
        return parse_ioreg_usb_plist(proc.stdout)
    except (OSError, subprocess.SubprocessError, plistlib.InvalidFileException):
        return []


def matches_device_selector(dev: UsbDeviceInfo, selector: Optional[str]) -> bool:
    if not selector:
        return True
    s = selector.strip().lower()
    if not s:
        return True
    if s == dev.port.lower():
        return True
    if s == dev.location_hex.lower():
        return True
    try:
        if int(s, 0) == dev.location_id:
            return True
    except ValueError:
        pass
    if s in dev.product.lower():
        return True
    return False


class _LibUsbRawOps:
    def __init__(self, lib: ctypes.CDLL, handle: ctypes.c_void_p, use_bulk: bool, max_packet: int):
        self._lib = lib
        self._h = handle
        self.use_bulk = use_bulk
        self.bulk_max_packet = max_packet

    def _err(self, code: int) -> str:
        raw = self._lib.libusb_error_name(code)
        return raw.decode("ascii", errors="replace") if raw else str(code)

    def control_out(self, request: int, value: int, index: int, data: bytes, timeout_ms: int) -> None:
        buf = ctypes.create_string_buffer(data, len(data)) if data else None
        rc = self._lib.libusb_control_transfer(
            self._h, USB_DIR_OUT, request, value, index, buf, len(data), timeout_ms
        )
        if rc == LIBUSB_ERROR_PIPE:
            raise UsbStall(f"USB control OUT 0x{request:02x}")
        if rc != len(data):
            detail = self._err(rc) if rc < 0 else f"short write ({rc}/{len(data)})"
            raise SyncError(f"USB control OUT 0x{request:02x} failed: {detail}")

    def control_in(self, request: int, value: int, index: int, length: int, timeout_ms: int) -> bytes:
        buf = ctypes.create_string_buffer(length)
        rc = self._lib.libusb_control_transfer(
            self._h, USB_DIR_IN, request, value, index, buf, length, timeout_ms
        )
        if rc == LIBUSB_ERROR_PIPE:
            raise UsbStall(f"USB control IN 0x{request:02x}")
        if rc < 0:
            raise SyncError(f"USB control IN 0x{request:02x} failed: {self._err(rc)}")
        return buf.raw[:rc]

    def bulk_out(self, endpoint: int, data: bytes, timeout_ms: int) -> None:
        buf = ctypes.create_string_buffer(data, len(data)) if data else ctypes.create_string_buffer(1)
        transferred = ctypes.c_int(0)
        rc = self._lib.libusb_bulk_transfer(
            self._h, endpoint, buf, len(data), ctypes.byref(transferred), timeout_ms
        )
        if rc != 0 or transferred.value != len(data):
            detail = self._err(rc) if rc != 0 else f"short bulk ({transferred.value}/{len(data)})"
            raise SyncError(f"USB bulk OUT EP 0x{endpoint:02x} failed: {detail}")


def why_refused(ops: RawUsbOps, product: str) -> Optional[str]:
    """What to do on the phone after it refused, or None when it is not USB access."""
    try:
        if product == "VioletOS Fogona":
            return usb_access.needed(ops.control_in(USB_REQ_STATUS, 0, 0, 3584, 1000))
        # Moto G Pure: Display's status page, 16 words for each index; its word is number 451.
        page = ops.control_in(USB_REQ_DISPLAY_STATUS, 0, 451 // 16, 64, 1000)
        return usb_access.needed_by_word(struct.unpack_from("<I", page, 451 % 16 * 4)[0]) if len(page) == 64 else None
    except (UsbStall, SyncError):
        return None


class LibUsbTransport:
    """Direct persistent libusb-1.0 transport supporting both G Pure and Fogona."""

    def __init__(self, device_selector: Optional[str] = None):
        lib = _load_libusb()
        if lib is None:
            raise SyncError("libusb-1.0 shared library not found")
        self._lib = lib
        self._ctx = ctypes.c_void_p()
        rc = lib.libusb_init(ctypes.byref(self._ctx))
        if rc < 0:
            raise SyncError(f"libusb_init failed: {rc}")
        self._handle: Optional[ctypes.c_void_p] = None
        self._claimed = False
        try:
            self.device_info, self._handle = self._open_device(device_selector)
            self._ops = self._configure_endpoint(self._handle)
        except Exception:
            self.close()
            raise

    @classmethod
    def list_devices(cls) -> List[UsbDeviceInfo]:
        lib = _load_libusb()
        if lib is None:
            return []
        ctx = ctypes.c_void_p()
        if lib.libusb_init(ctypes.byref(ctx)) < 0:
            return []
        found: List[UsbDeviceInfo] = []
        try:
            devs = ctypes.POINTER(ctypes.c_void_p)()
            count = lib.libusb_get_device_list(ctx, ctypes.byref(devs))
            if count < 0:
                return []
            try:
                for i in range(count):
                    dev = devs[i]
                    info = cls._probe_device(lib, dev, keep_open=False)[0]
                    if info is not None:
                        found.append(info)
            finally:
                lib.libusb_free_device_list(devs, 1)
        finally:
            lib.libusb_exit(ctx)
        return found

    @staticmethod
    def _probe_device(
        lib: ctypes.CDLL, dev: ctypes.c_void_p, *, keep_open: bool
    ) -> Tuple[Optional[UsbDeviceInfo], Optional[ctypes.c_void_p]]:
        desc = _LibUsbDeviceDescriptor()
        if lib.libusb_get_device_descriptor(dev, ctypes.byref(desc)) != 0:
            return None, None
        if desc.idVendor != VIOLET_USB_VID or desc.idProduct != VIOLET_USB_PID:
            return None, None
        h = ctypes.c_void_p()
        if lib.libusb_open(dev, ctypes.byref(h)) != 0:
            return None, None
        prod_buf = ctypes.create_string_buffer(128)
        n = lib.libusb_get_string_descriptor_ascii(h, desc.iProduct, prod_buf, len(prod_buf))
        if n <= 0:
            lib.libusb_close(h)
            return None, None
        product = prod_buf.raw[:n].decode("ascii", errors="replace")
        if product not in VIOLET_USB_PRODUCTS:
            lib.libusb_close(h)
            return None, None
        bus = int(lib.libusb_get_bus_number(dev))
        ports_arr = (ctypes.c_uint8 * 7)()
        nports = lib.libusb_get_port_numbers(dev, ports_arr, 7)
        ports = [int(ports_arr[j]) for j in range(max(0, nports))]
        port_str, loc = format_usb_location(bus, ports)
        info = UsbDeviceInfo(product=product, port=port_str, location_id=loc, bus=bus)
        if not keep_open:
            lib.libusb_close(h)
            return info, None
        return info, h

    def _open_device(
        self, selector: Optional[str]
    ) -> Tuple[UsbDeviceInfo, ctypes.c_void_p]:
        devs = ctypes.POINTER(ctypes.c_void_p)()
        count = self._lib.libusb_get_device_list(self._ctx, ctypes.byref(devs))
        if count < 0:
            raise SyncError("Could not enumerate USB devices")
        matches: List[Tuple[UsbDeviceInfo, ctypes.c_void_p]] = []
        try:
            for i in range(count):
                info, handle = self._probe_device(self._lib, devs[i], keep_open=True)
                if info is None or handle is None:
                    continue
                if matches_device_selector(info, selector):
                    matches.append((info, handle))
                else:
                    self._lib.libusb_close(handle)
        finally:
            self._lib.libusb_free_device_list(devs, 1)

        if not matches:
            hint = f" matching {selector!r}" if selector else ""
            raise SyncError(
                f"No VioletOS phone found over USB{hint}. Connect a Violet phone "
                "(VID 1209:0001) and make sure VioletOS is booted."
            )
        if len(matches) > 1:
            lines = [
                f"  {info.product} port={info.port} location={info.location_hex}"
                for info, _ in matches
            ]
            for _, h in matches:
                self._lib.libusb_close(h)
            raise SyncError(
                "Multiple VioletOS phones connected; pass --device <port|location>:\n"
                + "\n".join(lines)
            )
        return matches[0]

    def _configure_endpoint(self, handle: ctypes.c_void_p) -> _LibUsbRawOps:
        active = ctypes.c_int(0)
        if self._lib.libusb_get_configuration(handle, ctypes.byref(active)) == 0 and active.value != 1:
            self._lib.libusb_set_configuration(handle, 1)

        use_bulk = False
        max_packet = 512
        cfg = ctypes.POINTER(_LibUsbConfigDescriptor)()
        dev = self._lib.libusb_get_device(handle)
        if self._lib.libusb_get_active_config_descriptor(dev, ctypes.byref(cfg)) == 0 and cfg:
            try:
                if cfg.contents.bNumInterfaces > 0 and cfg.contents.interface[0].num_altsetting > 0:
                    alt = cfg.contents.interface[0].altsetting[0]
                    for e in range(alt.bNumEndpoints):
                        ep = alt.endpoint[e]
                        if ep.bEndpointAddress == USB_EP_BULK_OUT and (ep.bmAttributes & 3) == 2:
                            if self._lib.libusb_claim_interface(handle, 0) == 0:
                                use_bulk = True
                                self._claimed = True
                                max_packet = int(ep.wMaxPacketSize) & 0x07FF or 512
                            break
            finally:
                self._lib.libusb_free_config_descriptor(cfg)
        return _LibUsbRawOps(self._lib, handle, use_bulk, max_packet)

    def push_data(
        self,
        relpath: str,
        payload: bytes,
        on_progress: Optional[Callable[[int, int], None]] = None,
    ) -> None:
        try:
            stream_data_push(self._ops, relpath, payload, on_progress=on_progress)
        except UsbStall as stall:
            raise SyncError(why_refused(self._ops, self.device_info.product)
                            or f"The phone refused /data/{relpath} ({stall}).") from None

    def remote_track_ids(self) -> Optional[Set[str]]:
        return None

    def close(self) -> None:
        if self._handle is not None:
            if self._claimed:
                self._lib.libusb_release_interface(self._handle, 0)
                self._claimed = False
            self._lib.libusb_close(self._handle)
            self._handle = None
        if self._ctx:
            self._lib.libusb_exit(self._ctx)
            self._ctx = ctypes.c_void_p()


# --- Backend 2 & 3: Existing repo USB binaries (moto-package / fogona-host) ---


def _repo_root() -> Path:
    return Path(__file__).resolve().parents[1]


def find_moto_package(explicit: Optional[str] = None) -> Optional[Path]:
    root = _repo_root()
    candidates: List[Optional[str]] = [
        explicit,
        os.environ.get("VIOLET_MOTO_PACKAGE"),
        str(root / "build" / "moto-package"),
        str(root.parent / "VioletOS" / "build" / "moto-package"),
        shutil.which("moto-package"),
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return Path(cand)
    return None


def _fogona_host_supports_generic_data_push(binary: Path) -> bool:
    try:
        return b"data-push=RELPATH" in binary.read_bytes()
    except OSError:
        return False


def _find_static_libusb_paths() -> Optional[Tuple[Path, Path]]:
    """Locate `(include_dir, libusb_a)` for compiling `fogona_host.c` locally on macOS."""
    root = _repo_root()
    candidates: List[Path] = []
    env_dir = os.environ.get("VIOLET_LIBUSB_DIR")
    if env_dir:
        candidates.append(Path(env_dir))
    candidates.append(root.parent / "toolchain" / "bottles" / "libusb" / "1.0.30")
    for ht_root in (root / "build" / "host-tools", root.parent / "VioletOS" / "build" / "host-tools"):
        rustup_link = ht_root / "rustup"
        resolved_ht = rustup_link.resolve().parent if rustup_link.exists() else ht_root
        if resolved_ht.is_dir():
            for child in sorted(resolved_ht.glob("libusb-1.0*"), reverse=True):
                candidates.append(child)

    for base in candidates:
        for inc, archive in (
            (base / "include" / "libusb-1.0", base / "lib" / "libusb-1.0.a"),
            (base / "libusb", base / "libusb" / ".libs" / "libusb-1.0.a"),
        ):
            if (inc / "libusb.h").is_file() and archive.is_file():
                return inc, archive
    return None


def find_fogona_host(
    explicit: Optional[str] = None,
    *,
    require_generic_data_push: bool = False,
) -> Optional[Path]:
    root = _repo_root()
    candidates: List[Optional[str]] = [
        explicit,
        os.environ.get("VIOLET_FOGONA_HOST"),
        str(root / "build" / "sel4" / "fogona" / "fogona-host"),
        str(root / "build" / "fogona-tools" / "fogona-host"),
        str(root.parent / "VioletOS" / "build" / "sel4" / "fogona" / "fogona-host"),
        str(root.parent / "VioletOS" / "build" / "fogona-tools" / "fogona-host"),
        shutil.which("fogona-host"),
    ]
    fallback: Optional[Path] = None
    for cand in candidates:
        if not cand or not os.path.isfile(cand) or not os.access(cand, os.X_OK):
            continue
        p = Path(cand)
        if not require_generic_data_push or _fogona_host_supports_generic_data_push(p):
            return p
        if fallback is None:
            fallback = p
    return None if require_generic_data_push else fallback


def ensure_fogona_host(explicit: Optional[str] = None) -> Optional[Path]:
    """Return a `fogona-host` binary with generic `data-push=` support, building it if needed."""
    existing = find_fogona_host(explicit, require_generic_data_push=True)
    if existing is not None:
        return existing
    if explicit:
        return find_fogona_host(explicit, require_generic_data_push=False)

    root = _repo_root()
    src = root / "targets" / "moto-g-play-2024" / "fogona_host.c"
    libusb_paths = _find_static_libusb_paths()
    cc = shutil.which("cc")
    if not src.is_file() or libusb_paths is None or not cc:
        return find_fogona_host(None, require_generic_data_push=False)

    inc_dir, archive = libusb_paths
    out = root / "build" / "sel4" / "fogona" / "fogona-host"
    out.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        cc,
        "-O2",
        str(src),
        f"-I{inc_dir}",
        str(archive),
        "-framework",
        "IOKit",
        "-framework",
        "CoreFoundation",
        "-framework",
        "Security",
        "-o",
        str(out),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    if proc.returncode == 0 and out.is_file():
        return out
    return find_fogona_host(None, require_generic_data_push=False)


class MotoPackageTransport:
    """Uses the existing statically linked `moto-package data-push=RELPATH` binary (Moto G Pure)."""

    def __init__(
        self,
        binary: Path,
        device_selector: Optional[str] = None,
        device_info: Optional[UsbDeviceInfo] = None,
    ):
        self.binary = binary
        self.port = (
            (device_info.port if device_info is not None else "")
            or device_selector
            or os.environ.get("VIOLET_USB_PORT")
            or ""
        )
        self.device_info = device_info or UsbDeviceInfo(
            product="VioletOS Diagnostics",
            port=self.port or "default",
            location_id=0,
        )

    def push_data(
        self,
        relpath: str,
        payload: bytes,
        on_progress: Optional[Callable[[int, int], None]] = None,
    ) -> None:
        if not payload:
            raise ValueError("Cannot push an empty file over USB data-push")
        validate_data_relpath(relpath)
        env = os.environ.copy()
        if self.port and self.port != "default":
            env["VIOLET_USB_PORT"] = self.port
        proc = subprocess.run(
            [str(self.binary), f"data-push={relpath}"],
            input=payload,
            capture_output=True,
            env=env,
            timeout=180,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or b"").decode("utf-8", errors="replace").strip()
            refused = usb_access.refusal(proc.returncode, proc.stderr)
            if refused:
                raise SyncError(refused)
            raise SyncError(
                f"moto-package data-push={relpath} failed (exit {proc.returncode}): {err}"
            )
        if on_progress is not None:
            on_progress(len(payload), len(payload))

    def remote_track_ids(self) -> Optional[Set[str]]:
        return None

    def close(self) -> None:
        pass


class FogonaHostTransport:
    """Uses `fogona-host [--location HEX] data-push=RELPATH` (Moto G Play 2024)."""

    def __init__(
        self,
        binary: Path,
        device_selector: Optional[str] = None,
        device_info: Optional[UsbDeviceInfo] = None,
    ):
        self.binary = binary
        raw_loc = (
            (device_info.location_hex if device_info is not None and device_info.location_id else "")
            or device_selector
            or os.environ.get("FOGONA_LOCATION")
            or ""
        )
        normalized = parse_selector_to_location_hex(raw_loc) if raw_loc else None
        self.location = normalized or raw_loc
        loc_int = 0
        if self.location:
            try:
                loc_int = int(self.location, 0)
            except ValueError:
                loc_int = 0
        if device_info is not None:
            self.device_info = device_info
        else:
            bus, port = decode_usb_location(loc_int) if loc_int else (0, self.location or "default")
            self.device_info = UsbDeviceInfo(
                product="VioletOS Fogona",
                port=port,
                location_id=loc_int,
                bus=bus,
            )

    def push_data(
        self,
        relpath: str,
        payload: bytes,
        on_progress: Optional[Callable[[int, int], None]] = None,
    ) -> None:
        if not payload:
            raise ValueError("Cannot push an empty file over USB data-push")
        validate_data_relpath(relpath)
        cmd = [str(self.binary)]
        if self.location:
            cmd.extend(["--location", self.location])
        cmd.append(f"data-push={relpath}")
        proc = subprocess.run(cmd, input=payload, capture_output=True, timeout=180)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or b"").decode("utf-8", errors="replace").strip()
            refused = usb_access.refusal(proc.returncode, proc.stderr)
            if refused:
                raise SyncError(refused)
            raise SyncError(
                f"fogona-host data-push={relpath} failed (exit {proc.returncode}): {err}"
            )
        if on_progress is not None:
            on_progress(len(payload), len(payload))

    def remote_track_ids(self) -> Optional[Set[str]]:
        return None

    def close(self) -> None:
        pass


def open_transport(
    transport_kind: str = "auto",
    device_selector: Optional[str] = None,
    moto_package_path: Optional[str] = None,
    fogona_host_path: Optional[str] = None,
) -> UsbTransport:
    """Open the best available USB transport for the requested device."""
    selector = (
        device_selector
        or os.environ.get("VIOLET_USB_PORT")
        or os.environ.get("FOGONA_LOCATION")
        or None
    )

    if transport_kind == "libusb":
        return LibUsbTransport(selector)

    if transport_kind == "moto-package":
        mp = find_moto_package(moto_package_path)
        if not mp:
            raise SyncError("moto-package binary not found; build with `make build/moto-package` or pass --moto-package PATH.")
        return MotoPackageTransport(mp, selector)

    if transport_kind == "fogona-host":
        fh = ensure_fogona_host(fogona_host_path)
        if not fh:
            raise SyncError("fogona-host binary not found; pass --fogona-host PATH.")
        return FogonaHostTransport(fh, selector)

    # Auto mode: prefer direct libusb-1.0 (works for both Moto G Pure and Fogona
    # in one persistent session). Otherwise inspect attached devices (native macOS
    # ioreg or CLI fallback) and pick the matching Fogona / G Pure host binary.
    if find_libusb_library() is not None:
        return LibUsbTransport(selector)

    attached = list_usb_devices(
        moto_package_path=moto_package_path,
        fogona_host_path=fogona_host_path,
    )
    if attached:
        matched = [d for d in attached if matches_device_selector(d, selector)]
        if not matched:
            lines = [
                f"  {d.product} port={d.port} location={d.location_hex}"
                for d in attached
            ]
            raise SyncError(
                f"No connected VioletOS phone matched --device {selector!r}. Attached:\n"
                + "\n".join(lines)
            )
        if len(matched) > 1:
            lines = [
                f"  {d.product} port={d.port} location={d.location_hex}"
                for d in matched
            ]
            raise SyncError(
                "Multiple VioletOS phones connected; pass --device <location|port>:\n"
                + "\n".join(lines)
            )
        target = matched[0]
        if target.product == "VioletOS Fogona":
            fh = ensure_fogona_host(fogona_host_path)
            if not fh:
                raise SyncError(
                    "Detected VioletOS Fogona over USB, but no fogona-host binary or libusb-1.0 was found."
                )
            return FogonaHostTransport(fh, target.location_hex, device_info=target)
        mp = find_moto_package(moto_package_path)
        if not mp:
            raise SyncError(
                "Detected VioletOS Diagnostics over USB, but no moto-package binary or libusb-1.0 was found."
            )
        return MotoPackageTransport(mp, target.port, device_info=target)

    wants_fogona = bool(selector and (selector.lower().startswith("0x") or "fogona" in selector.lower()))
    fh = ensure_fogona_host(fogona_host_path)
    mp = find_moto_package(moto_package_path)

    if wants_fogona and fh is not None:
        return FogonaHostTransport(fh, selector)
    if mp is not None:
        return MotoPackageTransport(mp, selector)
    if fh is not None:
        return FogonaHostTransport(fh, selector)

    raise SyncError(
        "No USB backend available (neither libusb-1.0.dylib nor moto-package/fogona-host found). "
        "Install libusb (`brew install libusb`), build `make build/moto-package`, or pass --moto-package PATH."
    )


def list_usb_devices(
    moto_package_path: Optional[str] = None,
    fogona_host_path: Optional[str] = None,
) -> List[UsbDeviceInfo]:
    """Enumerate connected VioletOS handsets via libusb, macOS ioreg, or CLI helpers."""
    if find_libusb_library() is not None:
        return LibUsbTransport.list_devices()

    ioreg_found = list_ioreg_usb_devices()
    if ioreg_found:
        return ioreg_found

    found: List[UsbDeviceInfo] = []
    fh = find_fogona_host(fogona_host_path)
    if fh is not None:
        try:
            proc = subprocess.run([str(fh), "list"], capture_output=True, text=True, timeout=10)
            for line in proc.stdout.splitlines():
                if "VioletOS Fogona" in line:
                    loc = 0
                    port = ""
                    for tok in line.split():
                        if tok.startswith("location="):
                            try:
                                loc = int(tok.split("=", 1)[1], 0)
                            except ValueError:
                                pass
                        elif tok.startswith("port="):
                            port = tok.split("=", 1)[1]
                    bus = (loc >> 24) & 0xFF if loc else 0
                    found.append(UsbDeviceInfo(product="VioletOS Fogona", port=port, location_id=loc, bus=bus))
        except (OSError, subprocess.SubprocessError):
            pass

    # Check moto-debug if sibling of moto-package
    mp = find_moto_package(moto_package_path)
    if mp is not None:
        md = mp.with_name("moto-debug")
        if md.is_file() and os.access(md, os.X_OK):
            try:
                env = {**os.environ, "VIOLET_USB_PORT": "list"}
                proc = subprocess.run([str(md)], capture_output=True, text=True, env=env, timeout=10)
                for line in proc.stdout.splitlines():
                    port = line.strip()
                    if port and not port.startswith("{"):
                        found.append(UsbDeviceInfo(product="VioletOS Diagnostics", port=port, location_id=0))
            except (OSError, subprocess.SubprocessError):
                pass
    return found


# ---------------------------------------------------------------------------
# Sync planning & execution
# ---------------------------------------------------------------------------


@dataclass
class SyncSummary:
    mode: str
    device: str
    dry_run: bool
    library_total: int
    selected_total: int
    pushed_tracks: int
    skipped_tracks: int
    encoded_tracks: int
    missing_audio: int
    bytes_pushed: int
    index_tracks: int
    index_bytes: int
    pushed_ids: List[str]
    skipped_ids: List[str]
    missing_ids: List[str]

    def to_dict(self) -> Dict[str, Any]:
        return {
            "mode": self.mode,
            "device": self.device,
            "dry_run": self.dry_run,
            "library_total": self.library_total,
            "selected_total": self.selected_total,
            "pushed_tracks": self.pushed_tracks,
            "skipped_tracks": self.skipped_tracks,
            "encoded_tracks": self.encoded_tracks,
            "missing_audio": self.missing_audio,
            "bytes_pushed": self.bytes_pushed,
            "index_tracks": self.index_tracks,
            "index_bytes": self.index_bytes,
            "pushed_ids": self.pushed_ids,
            "skipped_ids": self.skipped_ids,
            "missing_ids": self.missing_ids,
        }


def _is_writeback_full_error(exc: BaseException) -> bool:
    msg = str(exc).lower()
    return "refused the block" in msg or "libusb_error_io" in msg


def _push_with_writeback_retry(
    transport: UsbTransport,
    relpath: str,
    payload: bytes,
    *,
    retry_delays: Sequence[float] = (5.0, 10.0, 15.0, 20.0),
    notify: Optional[Callable[[Dict[str, Any]], None]] = None,
) -> None:
    attempt = 0
    while True:
        try:
            transport.push_data(relpath, payload)
            return
        except SyncError as exc:
            if attempt >= len(retry_delays) or not _is_writeback_full_error(exc):
                raise
            wait_s = retry_delays[attempt]
            attempt += 1
            if notify is not None:
                notify(
                    {
                        "event": "flush_wait",
                        "relpath": relpath,
                        "attempt": attempt,
                        "wait_s": wait_s,
                    }
                )
            if wait_s > 0:
                time.sleep(wait_s)


def sync_library(
    *,
    library_dir: Path = DEFAULT_LOCOMO_LIBRARY,
    cache_dir: Path = DEFAULT_CACHE_DIR,
    state_file: Optional[Path] = None,
    favorites_only: bool = True,
    dry_run: bool = False,
    force: bool = False,
    only_synced_index: bool = False,
    bitrate: str = "192k",
    ffmpeg_path: Optional[str] = None,
    transport: Optional[UsbTransport] = None,
    device_key_override: Optional[str] = None,
    emit: Optional[Callable[[Dict[str, Any]], None]] = None,
) -> SyncSummary:
    """Core sync engine (fully testable with injected UsbTransport)."""
    if bitrate not in ALLOWED_BITRATES:
        raise SyncError(
            f"Unsupported bitrate {bitrate!r}; choose from {', '.join(ALLOWED_BITRATES)}"
        )

    def notify(event: Dict[str, Any]) -> None:
        if emit is not None:
            emit(event)

    all_tracks = read_locomo_library(library_dir)
    selected = [t for t in all_tracks if t.favorite] if favorites_only else list(all_tracks)
    mode = "favorites" if favorites_only else "all"

    state_path = state_file or (cache_dir / DEFAULT_STATE_FILENAME)
    state = SyncStateStore(state_path)
    if device_key_override is not None:
        device_key = device_key_override
    elif transport is not None:
        device_key = transport.device_info.state_key
    else:
        device_key = state.resolve_dry_run_key(None)
    remote_ids = transport.remote_track_ids() if (transport is not None and not dry_run) else None

    notify(
        {
            "event": "start",
            "mode": mode,
            "device": device_key,
            "dry_run": dry_run,
            "library_total": len(all_tracks),
            "selected_total": len(selected),
        }
    )

    pushed_ids: List[str] = []
    skipped_ids: List[str] = []
    missing_ids: List[str] = []
    encoded_tracks = 0
    bytes_pushed = 0
    bytes_since_flush = 0
    real_usb_transport = isinstance(
        transport, (LibUsbTransport, MotoPackageTransport, FogonaHostTransport)
    )
    retry_delays: Sequence[float] = (5.0, 10.0, 15.0, 20.0) if real_usb_transport else ()

    for idx, track in enumerate(selected, start=1):
        source = find_source_audio(library_dir, track.id)
        if source is None:
            missing_ids.append(track.id)
            notify(
                {
                    "event": "missing",
                    "index": idx,
                    "total": len(selected),
                    "id": track.id,
                    "title": track.title,
                }
            )
            continue

        cached = None if source.suffix.lower() == ".mp3" else cached_mp3_path(cache_dir, track.id, bitrate)
        already_on_phone = False
        if not force:
            if remote_ids is not None:
                already_on_phone = track.id in remote_ids
            else:
                already_on_phone = state.is_track_synced(
                    device_key, track.id, source, bitrate, cached_mp3=cached
                )

        if already_on_phone:
            skipped_ids.append(track.id)
            notify(
                {
                    "event": "skip",
                    "index": idx,
                    "total": len(selected),
                    "id": track.id,
                    "title": track.title,
                    "station": track.station,
                }
            )
            continue

        if dry_run:
            needs_encode = source.suffix.lower() != ".mp3" and (
                cached is None or not is_cache_fresh(cached, source)
            )
            if needs_encode:
                encoded_tracks += 1
                est_bytes = int((track.duration_ms / 1000.0) * (int(bitrate[:-1]) * 1000 / 8))
            else:
                est_bytes = (source if source.suffix.lower() == ".mp3" else cached).stat().st_size  # type: ignore[union-attr]
            bytes_pushed += est_bytes
            pushed_ids.append(track.id)
            notify(
                {
                    "event": "plan_push",
                    "index": idx,
                    "total": len(selected),
                    "id": track.id,
                    "title": track.title,
                    "station": track.station,
                    "needs_encode": needs_encode,
                    "bytes": est_bytes,
                }
            )
            continue

        if transport is None:
            raise SyncError("No USB transport connected for non-dry-run sync")

        mp3_path, was_encoded = ensure_mp3(
            source,
            track.id,
            cache_dir=cache_dir,
            bitrate=bitrate,
            ffmpeg_path=ffmpeg_path,
        )
        if was_encoded:
            encoded_tracks += 1
            notify(
                {
                    "event": "encode",
                    "index": idx,
                    "total": len(selected),
                    "id": track.id,
                    "title": track.title,
                    "bytes": mp3_path.stat().st_size,
                }
            )

        mp3_bytes = mp3_path.read_bytes()
        relpath = f"music/tracks/{track.id}.mp3"
        notify(
            {
                "event": "push",
                "index": idx,
                "total": len(selected),
                "id": track.id,
                "title": track.title,
                "station": track.station,
                "bytes": len(mp3_bytes),
            }
        )
        _push_with_writeback_retry(
            transport,
            relpath,
            mp3_bytes,
            retry_delays=retry_delays,
            notify=notify,
        )
        state.record_track(device_key, track.id, source, bitrate, mp3_bytes)
        pushed_ids.append(track.id)
        bytes_pushed += len(mp3_bytes)
        bytes_since_flush += len(mp3_bytes)
        # Phone Open Runtime caches dirty /data writes in ~45 MiB RAM while
        # background eMMC writeback drains; pause briefly every ~24 MiB so
        # multi-track USB syncs never outrun flash write speed.
        if real_usb_transport and bytes_since_flush >= 24 * 1024 * 1024:
            bytes_since_flush = 0
            time.sleep(3.5)

    if only_synced_index:
        synced_set = set(pushed_ids) | set(skipped_ids) | set(state.device_tracks(device_key).keys())
        index_list = [t for t in all_tracks if t.id in synced_set]
    else:
        index_list = all_tracks

    index_bytes = serialize_library_json(index_list)
    notify(
        {
            "event": "index",
            "tracks": len(index_list),
            "bytes": len(index_bytes),
            "dry_run": dry_run,
        }
    )

    if not dry_run:
        if transport is None:
            raise SyncError("No USB transport connected")
        _push_with_writeback_retry(
            transport,
            "music/library.json",
            index_bytes,
            retry_delays=retry_delays,
            notify=notify,
        )
        state.record_index(device_key, index_bytes, len(index_list))

    bytes_pushed += len(index_bytes)
    summary = SyncSummary(
        mode=mode,
        device=device_key,
        dry_run=dry_run,
        library_total=len(all_tracks),
        selected_total=len(selected),
        pushed_tracks=len(pushed_ids),
        skipped_tracks=len(skipped_ids),
        encoded_tracks=encoded_tracks,
        missing_audio=len(missing_ids),
        bytes_pushed=bytes_pushed,
        index_tracks=len(index_list),
        index_bytes=len(index_bytes),
        pushed_ids=pushed_ids,
        skipped_ids=skipped_ids,
        missing_ids=missing_ids,
    )
    notify({"event": "done", **summary.to_dict()})
    return summary


# ---------------------------------------------------------------------------
# CLI entrypoint
# ---------------------------------------------------------------------------


def _fmt_bytes(n: int) -> str:
    if n >= 1024 * 1024:
        return f"{n / (1024 * 1024):.1f} MiB"
    if n >= 1024:
        return f"{n / 1024:.1f} KiB"
    return f"{n} B"


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        description="Sync Mac Locomo Music tracks and library.json onto a USB-connected VioletOS phone."
    )
    scope = ap.add_mutually_exclusive_group()
    scope.add_argument(
        "--favorites",
        action="store_true",
        help="Sync favorite tracks + library.json (default).",
    )
    scope.add_argument(
        "--all",
        action="store_true",
        help="Sync the entire Locomo Music library + library.json.",
    )
    ap.add_argument(
        "--dry-run",
        action="store_true",
        help="Show what would be encoded and pushed without modifying cache, state, or phone.",
    )
    ap.add_argument(
        "--device",
        default=None,
        help="Target USB handset port (e.g. 3-1.2), hex locationID (e.g. 0x04100000), or product name.",
    )
    ap.add_argument(
        "--list-devices",
        action="store_true",
        help="List connected VioletOS USB handsets and exit.",
    )
    ap.add_argument(
        "--bitrate",
        default="192k",
        choices=ALLOWED_BITRATES,
        help="MP3 transcode bitrate (default: 192k, shared with Violet Agent cache).",
    )
    ap.add_argument(
        "--force",
        action="store_true",
        help="Re-push selected tracks even if already recorded as synced on this handset.",
    )
    ap.add_argument(
        "--only-synced-index",
        action="store_true",
        help="Write only synced tracks into /data/music/library.json instead of the full catalog.",
    )
    ap.add_argument(
        "--library",
        type=Path,
        default=Path(os.environ.get("VIOLET_LOCOMO_LIBRARY", str(DEFAULT_LOCOMO_LIBRARY))),
        help="Path to Locomo Music library directory containing music.sqlite and generations/.",
    )
    ap.add_argument(
        "--cache-dir",
        type=Path,
        default=DEFAULT_CACHE_DIR,
        help="MP3 cache and sync manifest directory.",
    )
    ap.add_argument(
        "--state-file",
        type=Path,
        default=None,
        help="Explicit path for per-device USB sync state JSON.",
    )
    ap.add_argument("--ffmpeg", default=None, help="Path to ffmpeg binary.")
    ap.add_argument(
        "--transport",
        default="auto",
        choices=("auto", "libusb", "moto-package", "fogona-host"),
        help="USB transport backend (default: auto).",
    )
    ap.add_argument("--moto-package", default=None, help="Path to moto-package binary.")
    ap.add_argument("--fogona-host", default=None, help="Path to fogona-host binary.")
    ap.add_argument("--json", action="store_true", help="Print final summary as JSON.")
    ap.add_argument(
        "--progress-json",
        action="store_true",
        help="Emit newline-delimited JSON progress events (for Violet Agent UI integration).",
    )
    ap.add_argument("--verbose", action="store_true", help="Print skipped tracks too.")
    return ap


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = build_parser().parse_args(argv)

    if args.list_devices:
        devices = list_usb_devices(
            moto_package_path=args.moto_package,
            fogona_host_path=args.fogona_host,
        )
        if args.json or args.progress_json:
            print(json.dumps([d.to_dict() for d in devices]))
        elif not devices:
            print("No VioletOS USB handsets detected.")
        else:
            for d in devices:
                print(f"{d.product}\tport={d.port}\tlocation={d.location_hex}")
        return 0 if devices else 2

    favorites_only = not args.all

    def emit(ev: Dict[str, Any]) -> None:
        if args.progress_json:
            print(json.dumps(ev, ensure_ascii=False), flush=True)
            return
        if args.json:
            return
        kind = ev.get("event")
        if kind == "start":
            prefix = "[dry-run] " if ev["dry_run"] else ""
            print(
                f"{prefix}Locomo USB sync ({ev['mode']}): "
                f"{ev['selected_total']} of {ev['library_total']} tracks selected -> {ev['device']}",
                flush=True,
            )
        elif kind == "plan_push":
            tag = "encode+push" if ev["needs_encode"] else "push (cached)"
            print(
                f"  [{ev['index']}/{ev['total']}] {tag}: {ev['title']} "
                f"({ev['station']}, ~{_fmt_bytes(ev['bytes'])})",
                flush=True,
            )
        elif kind == "encode":
            print(
                f"  [{ev['index']}/{ev['total']}] encoded MP3: {ev['title']} ({_fmt_bytes(ev['bytes'])})",
                flush=True,
            )
        elif kind == "push":
            print(
                f"  [{ev['index']}/{ev['total']}] pushing: {ev['title']} "
                f"({ev['station']}, {_fmt_bytes(ev['bytes'])})",
                flush=True,
            )
        elif kind == "skip" and args.verbose:
            print(
                f"  [{ev['index']}/{ev['total']}] skip (already synced): {ev['title']}",
                flush=True,
            )
        elif kind == "missing":
            print(
                f"  [{ev['index']}/{ev['total']}] warn (audio file missing): {ev['title']} ({ev['id']})",
                file=sys.stderr,
                flush=True,
            )
        elif kind == "index":
            verb = "would push" if ev["dry_run"] else "pushing"
            print(
                f"  {verb} /data/music/library.json ({ev['tracks']} tracks, {_fmt_bytes(ev['bytes'])})",
                flush=True,
            )

    transport: Optional[UsbTransport] = None
    try:
        if not args.dry_run:
            transport = open_transport(
                transport_kind=args.transport,
                device_selector=args.device,
                moto_package_path=args.moto_package,
                fogona_host_path=args.fogona_host,
            )
        summary = sync_library(
            library_dir=args.library,
            cache_dir=args.cache_dir,
            state_file=args.state_file,
            favorites_only=favorites_only,
            dry_run=args.dry_run,
            force=args.force,
            only_synced_index=args.only_synced_index,
            bitrate=args.bitrate,
            ffmpeg_path=args.ffmpeg,
            transport=transport,
            device_key_override=(
                SyncStateStore(args.state_file or (args.cache_dir / DEFAULT_STATE_FILENAME)).resolve_dry_run_key(args.device)
                if args.dry_run
                else None
            ),
            emit=emit,
        )
    except BrokenPipeError:
        return 0
    except SyncError as exc:
        if args.progress_json:
            print(json.dumps({"event": "error", "error": str(exc)}), flush=True)
        else:
            print(f"error: {exc}", file=sys.stderr)
        return 1
    finally:
        if transport is not None:
            transport.close()

    if args.json and not args.progress_json:
        print(json.dumps(summary.to_dict(), indent=2))
    elif not args.progress_json:
        prefix = "[dry-run] " if summary.dry_run else ""
        verb = "would push" if summary.dry_run else "pushed"
        print(
            f"{prefix}Done: {verb} {summary.pushed_tracks} tracks "
            f"(skipped {summary.skipped_tracks}, encoded {summary.encoded_tracks}, "
            f"missing {summary.missing_audio}), "
            f"library.json={summary.index_tracks} tracks, "
            f"total {_fmt_bytes(summary.bytes_pushed)}.",
            flush=True,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
