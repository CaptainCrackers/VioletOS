#!/usr/bin/env python3
"""Fast local developer iteration tool for VioletOS (zero external dependencies).

Provides two tight iteration loops plus USB device discovery:
  1. ~2 s native Mac app preview (`VIOLET_MAC_HOST=1`):
       tools/violet_dev.py mac missions
       tools/violet_dev.py mac missions --scene detail --screenshot /tmp/detail.ppm
  2. ~3 s AArch64 app cross-compile + zero-reboot USB hot-push to Fogona:
       tools/violet_dev.py push calculator
       tools/violet_dev.py push missions --location 0x04100000 --dry-run
  3. ~35 s combined handset branch integration, warm incremental build, and
     safe `boot_a`-only fastboot flash + `fogona-host status` health check:
       tools/violet_dev.py handset --branches feat-a,feat-b --build-only
       tools/violet_dev.py handset --serial SERIAL --location LOCATION
  4. Connected Fogona USB enumeration via macOS `ioreg`:
       tools/violet_dev.py list-devices
"""

from __future__ import annotations

import argparse
import hashlib
import json
import mmap
import os
import plistlib
import re
import shlex
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Set, Tuple

import usb_access

# ---------------------------------------------------------------------------
# Constants (matching VioletOS USB, manifest, VBDL1, and Fogona invariants)
# ---------------------------------------------------------------------------

VIOLET_USB_VID = 0x1209
VIOLET_USB_PID = 0x0001
FOGONA_PRODUCT = "VioletOS Fogona"
VIOLET_USB_PRODUCTS = (FOGONA_PRODUCT, "VioletOS Diagnostics")

AARCH64_MUSL_TARGET = "aarch64-unknown-linux-musl"

MANIFEST_FILENAME = "manifest.txt"
KNOWN_CAPS = (
    "net",
    "audio-out",
    "mic",
    "bluetooth",
    "camera",
    "hci",
    "wifi-admin",
    "system",
    "install-apps",
    "biometrics",
    "location",
    "llm",
)
IMAGE_ONLY_CAPS = frozenset({"hci", "wifi-admin", "system", "install-apps"})
KNOWN_SERVE = ("apps", "lan")
SHARE_NAME_RE = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,22}")
WHY_MAX = 96

# VBDL1 bundle constants (matching tools/vbundle.py)
VBDL_MAGIC = b"VBDL1\0\0\0"
VBDL_VERSION = 1
VBDL_HEADER_SIZE = 64
VBDL_PAGE_ALIGN = 4096
VBDL_FLAG_REG = 0
VBDL_FLAG_EXEC = 1
VBDL_HDR_CHUNKED = 1
VBDL_CHUNK_SHIFT = 16
VBDL_CHUNK = 1 << VBDL_CHUNK_SHIFT

# Native Mac host screen geometry (apps/lib/violet/src/mac_host.rs)
SCREEN_W = 720
SCREEN_H = 1600
EVT_LIFECYCLE = 7
FOCUS_GAINED = 1

# Fastboot safety policy: ONLY `boot_a` may ever be flashed.
ALLOWED_FASTBOOT_FLASH_PARTITIONS = frozenset({"boot_a"})
ALLOWED_FASTBOOT_GETVARS = frozenset({"product", "current-slot", "slot-retry-count:a"})
FORBIDDEN_FASTBOOT_PARTITIONS = frozenset(
    {
        "misc",
        "xbl",
        "xbl_a",
        "xbl_b",
        "xbl_config",
        "xbl_config_a",
        "xbl_config_b",
        "abl",
        "abl_a",
        "abl_b",
        "tz",
        "tz_a",
        "tz_b",
        "userdata",
        "boot_b",
        "boot",
        "init_boot",
        "init_boot_a",
        "init_boot_b",
        "vbmeta",
        "vbmeta_a",
        "vbmeta_b",
        "vbmeta_system",
        "vbmeta_system_a",
        "vbmeta_system_b",
        "super",
        "metadata",
        "persist",
        "frp",
        "modem",
        "modem_a",
        "modem_b",
        "fsg",
        "fsc",
        "dtbo",
        "dtbo_a",
        "dtbo_b",
        "recovery",
        "recovery_a",
        "recovery_b",
    }
)
FORBIDDEN_FASTBOOT_VERBS = frozenset(
    {
        "erase",
        "format",
        "flashall",
        "update",
        "oem",
        "flashing",
        "set_active",
        "continue",
        "boot",
    }
)


class DevToolError(RuntimeError):
    """Recoverable user-facing error from violet_dev."""


class SafetyError(DevToolError):
    """Raised whenever a hardware safety invariant would be violated."""


class DeviceSelectionError(DevToolError):
    """Raised when USB/fastboot device selection is missing or ambiguous."""


# ---------------------------------------------------------------------------
# Data models
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class UsbDeviceInfo:
    product: str
    port: str
    location_id: int
    bus: int = 0
    serial: str = ""

    @property
    def location_hex(self) -> str:
        return f"0x{self.location_id:08x}"

    def to_dict(self) -> Dict[str, Any]:
        return {
            "product": self.product,
            "port": self.port,
            "location": self.location_hex,
            "location_id": self.location_id,
            "bus": self.bus,
            "serial": self.serial,
        }


@dataclass(frozen=True)
class ManifestInfo:
    caps: Tuple[str, ...] = ()
    data: Tuple[str, ...] = ()
    tmp: Tuple[str, ...] = ()
    serve: Tuple[str, ...] = ()
    why: str = ""
    normalized_lines: Tuple[str, ...] = ()

    @property
    def normalized_text(self) -> str:
        return "".join(f"{line}\n" for line in self.normalized_lines)

    @property
    def has_tmp_dotfiles(self) -> bool:
        return bool(self.tmp)

    @property
    def privileged_caps(self) -> Tuple[str, ...]:
        return tuple(c for c in self.caps if c in IMAGE_ONLY_CAPS)


@dataclass(frozen=True)
class AppSpec:
    name: str
    package: str
    title: str
    app_dir: Path
    manifest_path: Optional[Path]
    manifest: Optional[ManifestInfo]


@dataclass(frozen=True)
class FastbootDevice:
    serial: str
    state: str


@dataclass(frozen=True)
class StatusCheckResult:
    ok: bool
    faults: Dict[str, str]
    home_seen: bool
    summary_lines: Tuple[str, ...] = ()
    # The supervisor's own health check passed, and the phone keeps its log back: USB access
    # is off, so Home's lines never come.
    healthy_unseen: bool = False


# ---------------------------------------------------------------------------
# Repo, app, manifest, and envelope helpers
# ---------------------------------------------------------------------------


def find_repo_root(explicit: Optional[Path] = None) -> Path:
    if explicit is not None:
        return explicit.resolve()
    return Path(__file__).resolve().parents[1]


def parse_cargo_package_name(cargo_toml: Path) -> str:
    text = cargo_toml.read_text(encoding="utf-8")
    if "[package]" not in text:
        raise DevToolError(f"{cargo_toml} has no [package] section")
    section = text.split("[package]", 1)[1].split("\n[", 1)[0]
    m = re.search(r'^\s*name\s*=\s*"([^"]+)"', section, re.M)
    if not m:
        raise DevToolError(f"Could not find package name in {cargo_toml}")
    return m.group(1)


def parse_manifest_text(text: str, where: str = "manifest.txt") -> ManifestInfo:
    """Parse and validate a VioletOS manifest.txt (matching tools/build_initfs.py)."""
    caps: List[str] = []
    data: List[str] = []
    tmp: List[str] = []
    serve: List[str] = []
    why = ""
    normalized: List[str] = []

    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        key, sep, rest = line.partition(":")
        k = key.strip()
        if not sep or k not in ("caps", "data", "tmp", "serve", "why"):
            raise DevToolError(
                f"{where}:{lineno}: expected 'caps:', 'data:', 'tmp:', 'serve:' or 'why:'"
            )
        if k == "why":
            why_line = " ".join(rest.split())
            bad_chars = sorted(
                {c for c in why_line if not (" " <= c <= "~" or c in "\u2019\u00b7")}
            )
            if not why_line or bad_chars or len(why_line) > WHY_MAX:
                raise DevToolError(
                    f"{where}:{lineno}: why: is one sentence of at most {WHY_MAX} characters "
                    f"in ASCII, ’ and · (got {bad_chars or len(why_line)})"
                )
            why = why_line
            normalized.append(f"why: {why_line}")
            continue
        words = rest.replace(",", " ").split()
        if k == "caps":
            bad = [w for w in words if w not in KNOWN_CAPS]
            if bad:
                raise DevToolError(
                    f"{where}:{lineno}: unknown capabilities {bad} "
                    f"(known: {' '.join(KNOWN_CAPS)})"
                )
            caps.extend(words)
        elif k == "serve":
            bad = [w for w in words if w not in KNOWN_SERVE]
            if bad:
                raise DevToolError(
                    f"{where}:{lineno}: unknown serve: words {bad} "
                    f"(known: {' '.join(KNOWN_SERVE)})"
                )
            serve.extend(words)
        elif k == "tmp":
            bad = [w for w in words if not (w.startswith(".") and SHARE_NAME_RE.fullmatch(w[1:]))]
            if bad:
                raise DevToolError(
                    f"{where}:{lineno}: tmp: entries must be dot-files (got {bad})"
                )
            tmp.extend(words)
        elif k == "data":
            bad = [w for w in words if not SHARE_NAME_RE.fullmatch(w)]
            if bad:
                raise DevToolError(
                    f"{where}:{lineno}: invalid shared /data name(s) {bad}"
                )
            data.extend(words)
        normalized.append(f"{k}: {' '.join(words)}")

    return ManifestInfo(
        caps=tuple(caps),
        data=tuple(data),
        tmp=tuple(tmp),
        serve=tuple(serve),
        why=why,
        normalized_lines=tuple(normalized),
    )


def manifest_image_only_warnings(app_name: str, manifest: Optional[ManifestInfo]) -> List[str]:
    """Return human-readable warnings for manifest rules that require `Origin::Image`.

    Sentinel (`system/sentinel/decide.rs`) strips `tmp:` dot-files, `data:` shared
    files, and privileged capabilities (`system`, `wifi-admin`, `install-apps`, `hci`)
    whenever an app runs with `Origin::Installed` (USB hot-push).
    """
    if manifest is None:
        return []
    warnings: List[str] = []
    if manifest.tmp:
        dots = ", ".join(manifest.tmp)
        warnings.append(
            f"WARNING: '{app_name}' declares tmp: dot-files ({dots}) in manifest.txt. "
            "Sentinel only grants tmp: dot-files to Origin::Image apps built into boot.img; "
            "USB hot-pushed apps run as Origin::Installed and will have /tmp dot-file access denied. "
            "Use `tools/violet_dev.py handset` to flash boot_a when testing tmp: IPC."
        )
    if manifest.data:
        shared = ", ".join(manifest.data)
        warnings.append(
            f"WARNING: '{app_name}' declares shared data: entries ({shared}) in manifest.txt, "
            "which require Origin::Image (boot.img flash) under Sentinel."
        )
    if manifest.privileged_caps:
        priv = ", ".join(manifest.privileged_caps)
        warnings.append(
            f"WARNING: '{app_name}' declares image-only capabilities ({priv}) in manifest.txt, "
            "which Sentinel strips for USB-pushed Origin::Installed apps."
        )
    return warnings


def build_vmf1_envelope(program: bytes, manifest_text: str) -> bytes:
    """Append a validated VMF1 manifest trailer (matching tools/build_initfs.py::envelope)."""
    info = parse_manifest_text(manifest_text, where="manifest.txt")
    body = info.normalized_text.encode("utf-8")
    if len(body) > 0xFFFF:
        raise DevToolError(f"Manifest too large for VMF1 u16 length ({len(body)} bytes)")
    return program + body + struct.pack("<H", len(body)) + b"VMF1"


def _align(n: int, boundary: int) -> int:
    return (n + boundary - 1) & ~(boundary - 1)


def pack_vbdl1_bundle(
    files: Dict[str, Tuple[bytes, int]],
    entry: str,
    manifest_text: str = "",
    *,
    chunked: bool = True,
) -> bytes:
    """Pack `{relpath: (bytes, mode)}` into a deterministic VBDL1 RO bundle.

    Byte-compatible with `tools/vbundle.py::pack_bundle`.
    """
    if not files:
        raise DevToolError("Cannot pack an empty VBDL1 bundle")
    if entry not in files:
        raise DevToolError(f"VBDL1 entrypoint {entry!r} not found in bundle files")
    sorted_files = sorted(files.items(), key=lambda kv: kv[0])
    for rel, _ in sorted_files:
        if (
            not rel
            or len(rel) > 512
            or rel.startswith("/")
            or rel.endswith("/")
            or "\0" in rel
            or any(seg in ("", ".", "..") for seg in rel.split("/"))
        ):
            raise DevToolError(f"Invalid VBDL1 relative path: {rel!r}")

    ep_bytes = entry.encode("utf-8")
    manifest_bytes = manifest_text.encode("utf-8")

    entry_path_offset = VBDL_HEADER_SIZE
    entry_path_len = len(ep_bytes)
    manifest_offset = _align(entry_path_offset + entry_path_len, 4)
    manifest_len = len(manifest_bytes)
    index_offset = _align(manifest_offset + manifest_len, 4)
    index_len = sum(16 + _align(len(rel.encode("utf-8")), 4) for rel, _ in sorted_files)
    file_align = VBDL_CHUNK if chunked else VBDL_PAGE_ALIGN

    def layout(table_len: int) -> Tuple[int, int, List[int], int]:
        meta_end = index_offset + index_len + table_len
        start = _align(meta_end, file_align)
        cursor = start
        offsets: List[int] = []
        for _, (data, _) in sorted_files:
            if not data:
                offsets.append(0)
            else:
                offsets.append(cursor)
                cursor = _align(cursor + len(data), file_align)
        return meta_end, start, offsets, cursor

    table_len = 0
    if chunked:
        while True:
            _, start, _, total = layout(table_len)
            need = 32 * ((total - start) // VBDL_CHUNK)
            if need == table_len:
                break
            table_len = need

    meta_end, payload_start, offsets, total_size = layout(table_len)
    table_offset = index_offset + index_len

    out = bytearray(total_size)
    struct.pack_into(
        "<8s10I4I",
        out,
        0,
        VBDL_MAGIC,
        VBDL_VERSION,
        VBDL_HDR_CHUNKED if chunked else 0,
        len(sorted_files),
        index_offset,
        index_len,
        manifest_offset,
        manifest_len,
        entry_path_offset,
        entry_path_len,
        total_size,
        table_offset if chunked else 0,
        table_len,
        VBDL_CHUNK_SHIFT if chunked else 0,
        0,
    )
    out[entry_path_offset : entry_path_offset + entry_path_len] = ep_bytes
    if manifest_bytes:
        out[manifest_offset : manifest_offset + manifest_len] = manifest_bytes

    pos = index_offset
    for (rel, (data, mode)), off in zip(sorted_files, offsets):
        rel_b = rel.encode("utf-8")
        full_mode = 0o100000 | (mode & 0o777)
        flags = VBDL_FLAG_EXEC if (full_mode & 0o111) else VBDL_FLAG_REG
        struct.pack_into("<HHIII", out, pos, len(rel_b), flags, full_mode, off, len(data))
        pos += 16
        out[pos : pos + len(rel_b)] = rel_b
        pos += _align(len(rel_b), 4)
        if data:
            out[off : off + len(data)] = data

    if chunked:
        for k in range((total_size - payload_start) // VBDL_CHUNK):
            at = payload_start + k * VBDL_CHUNK
            digest = hashlib.sha256(out[at : at + VBDL_CHUNK]).digest()
            out[table_offset + 32 * k : table_offset + 32 * (k + 1)] = digest

    return bytes(out)


def discover_app(repo_root: Path, app_arg: str) -> AppSpec:
    """Auto-discover `apps/open/<app>` (or an explicit app directory path)."""
    candidate = Path(app_arg)
    if candidate.is_dir() and (candidate / "Cargo.toml").is_file():
        app_dir = candidate.resolve()
        app_name = app_dir.name
    else:
        app_dir = (repo_root / "apps" / "open" / app_arg).resolve()
        app_name = app_arg
        if not app_dir.is_dir():
            open_dir = repo_root / "apps" / "open"
            available = sorted(
                d.name
                for d in open_dir.iterdir()
                if d.is_dir() and (d / "Cargo.toml").is_file()
            ) if open_dir.is_dir() else []
            hint = f" Available Rust apps: {', '.join(available)}" if available else ""
            raise DevToolError(
                f"App '{app_arg}' not found at {repo_root / 'apps' / 'open' / app_arg}.{hint}"
            )

    cargo_toml = app_dir / "Cargo.toml"
    if not cargo_toml.is_file():
        raise DevToolError(f"{app_dir} does not contain a Cargo.toml")

    package = parse_cargo_package_name(cargo_toml)
    app_txt = app_dir / "app.txt"
    title = app_txt.read_text(encoding="utf-8").strip() if app_txt.is_file() else app_name.capitalize()
    manifest_path = app_dir / MANIFEST_FILENAME
    manifest: Optional[ManifestInfo] = None
    if manifest_path.is_file():
        manifest = parse_manifest_text(
            manifest_path.read_text(encoding="utf-8"),
            where=str(manifest_path),
        )
    else:
        manifest_path = None

    return AppSpec(
        name=app_name,
        package=package,
        title=title or app_name,
        app_dir=app_dir,
        manifest_path=manifest_path,
        manifest=manifest,
    )


def validate_data_relpath(relpath: str) -> str:
    """Validate `/data/<relpath>` matching `fogona_host.c::valid_data_relpath`."""
    if not relpath or relpath.startswith("/") or relpath.startswith("."):
        raise DevToolError(f"Invalid /data relative path: {relpath!r}")
    parts = relpath.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise DevToolError(f"Invalid /data relative path segments: {relpath!r}")
    if len(f"data/{relpath}".encode("utf-8")) > 191:
        raise DevToolError(f"USB /data path too long (>191 bytes): {relpath!r}")
    return relpath


# ---------------------------------------------------------------------------
# macOS `ioreg` USB device discovery (matching tools/locomo_usb_sync.py)
# ---------------------------------------------------------------------------


def format_usb_location(bus: int, ports: Sequence[int]) -> Tuple[str, int]:
    """Compute `(BUS-PORT[.PORT], locationID)` matching IOKit & `fogona_host.c`."""
    loc = (bus & 0xFF) << 24
    parts = [str(bus)]
    for i, p in enumerate(ports[:6]):
        loc |= (p & 0x0F) << (20 - i * 4)
        parts.append(f"{'-' if i == 0 else '.'}{p}")
    return "".join(parts), loc


def decode_usb_location(loc: int) -> Tuple[int, str]:
    """Decode macOS IOKit locationID (`bus<<24 | p0<<20 | ...`) into `(bus, port)`."""
    bus = (loc >> 24) & 0xFF
    ports: List[int] = []
    for shift in (20, 16, 12, 8, 4, 0):
        nib = (loc >> shift) & 0xF
        if nib == 0:
            break
        ports.append(nib)
    port = str(bus) if not ports else f"{bus}-{'.'.join(str(p) for p in ports)}"
    return bus, port


def normalize_location_selector(selector: str) -> Optional[str]:
    """Normalize a hex/int locationID or `BUS-PORT[.PORT]` selector into `0xXXXXXXXX`."""
    s = selector.strip()
    if not s:
        return None
    try:
        return f"0x{int(s, 0) & 0xFFFFFFFF:08x}"
    except ValueError:
        pass
    m = re.fullmatch(r"(\d+)-(\d+(?:\.\d+)*)", s)
    if m:
        bus = int(m.group(1))
        ports = [int(p) for p in m.group(2).split(".")]
        _, loc = format_usb_location(bus, ports)
        return f"0x{loc:08x}"
    return None


def parse_ioreg_usb_plist(
    data: bytes,
    *,
    fogona_only: bool = True,
) -> List[UsbDeviceInfo]:
    """Extract attached VioletOS USB devices from `ioreg -p IOUSB -w0 -l -a` XML plist."""
    if not data:
        return []
    tree = plistlib.loads(data)
    allowed_products = (FOGONA_PRODUCT,) if fogona_only else VIOLET_USB_PRODUCTS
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
                if product in allowed_products:
                    loc = int(node.get("locationID") or 0)
                    serial = str(
                        node.get("USB Serial Number")
                        or node.get("kUSBSerialNumberString")
                        or ""
                    )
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
                                serial=serial,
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


def parse_fogona_host_list(stdout: str) -> List[UsbDeviceInfo]:
    """Parse `fogona-host list` lines into UsbDeviceInfo entries."""
    found: List[UsbDeviceInfo] = []
    for line in stdout.splitlines():
        if FOGONA_PRODUCT not in line:
            continue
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
        bus, decoded_port = decode_usb_location(loc) if loc else (0, port)
        found.append(
            UsbDeviceInfo(
                product=FOGONA_PRODUCT,
                port=port or decoded_port,
                location_id=loc,
                bus=bus,
            )
        )
    found.sort(key=lambda d: (d.product, d.location_id, d.port))
    return found


def list_ioreg_usb_devices(*, fogona_only: bool = True) -> List[UsbDeviceInfo]:
    """Enumerate connected VioletOS handsets via macOS `ioreg -p IOUSB -w0 -l -a`."""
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
        return parse_ioreg_usb_plist(proc.stdout, fogona_only=fogona_only)
    except (OSError, subprocess.SubprocessError, plistlib.InvalidFileException):
        return []


def list_fogona_devices(
    *,
    repo_root: Optional[Path] = None,
    fogona_host_path: Optional[str] = None,
    all_violet: bool = False,
) -> List[UsbDeviceInfo]:
    """Discover connected Fogona USB devices via macOS `ioreg`, with `fogona-host list` fallback."""
    devices = list_ioreg_usb_devices(fogona_only=not all_violet)
    if devices:
        return devices
    fh = find_fogona_host(repo_root=repo_root, explicit=fogona_host_path)
    if fh is not None:
        try:
            proc = subprocess.run(
                [str(fh), "list"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            return parse_fogona_host_list(proc.stdout)
        except (OSError, subprocess.SubprocessError):
            pass
    return []


def matches_location(dev: UsbDeviceInfo, selector: str) -> bool:
    s = selector.strip().lower()
    if not s:
        return True
    if s == dev.port.lower() or s == dev.location_hex.lower():
        return True
    norm = normalize_location_selector(selector)
    if norm and norm.lower() == dev.location_hex.lower():
        return True
    if dev.serial and s == dev.serial.lower():
        return True
    return False


def select_fogona_device(
    devices: Sequence[UsbDeviceInfo],
    location: Optional[str] = None,
) -> UsbDeviceInfo:
    """Resolve a single target Fogona device or raise DeviceSelectionError."""
    fogonas = [d for d in devices if d.product == FOGONA_PRODUCT]
    sel = (location or os.environ.get("FOGONA_LOCATION") or "").strip() or None

    if sel:
        matched = [d for d in fogonas if matches_location(d, sel)]
        if len(matched) == 1:
            return matched[0]
        if len(matched) > 1:
            lines = "\n".join(
                f"  {d.product} location={d.location_hex} port={d.port}" for d in matched
            )
            raise DeviceSelectionError(
                f"Multiple VioletOS Fogona devices matched {sel!r}:\n{lines}"
            )
        norm = normalize_location_selector(sel)
        if not fogonas:
            raise DeviceSelectionError(
                f"No VioletOS Fogona device found matching --location {sel!r} "
                f"(normalized={norm or sel}). Run `tools/violet_dev.py list-devices`."
            )
        attached = "\n".join(
            f"  {d.product} location={d.location_hex} port={d.port}" for d in fogonas
        )
        raise DeviceSelectionError(
            f"No VioletOS Fogona device matched --location {sel!r}. Attached:\n{attached}"
        )

    if not fogonas:
        raise DeviceSelectionError(
            "No VioletOS Fogona USB device found (VID 1209:0001). "
            "Connect a booted Fogona handset or run `tools/violet_dev.py list-devices`."
        )
    if len(fogonas) > 1:
        attached = "\n".join(
            f"  {d.product} location={d.location_hex} port={d.port}" for d in fogonas
        )
        raise DeviceSelectionError(
            "Multiple VioletOS Fogona devices connected; pass --location <0xHEX>:\n"
            + attached
        )
    return fogonas[0]


# ---------------------------------------------------------------------------
# Tool binary discovery (`fogona-host`, `fastboot`)
# ---------------------------------------------------------------------------


def _find_static_libusb(repo_root: Path) -> Optional[Tuple[Path, Path]]:
    candidates: List[Path] = []
    env_dir = os.environ.get("VIOLET_LIBUSB_DIR")
    if env_dir:
        candidates.append(Path(env_dir))
    candidates.append(repo_root.parent / "toolchain" / "bottles" / "libusb" / "1.0.30")
    for ht in (
        repo_root / "build" / "host-tools",
        repo_root.parent / "VioletOS" / "build" / "host-tools",
    ):
        if ht.is_dir():
            for child in sorted(ht.glob("libusb-1.0*"), reverse=True):
                candidates.append(child)
    for base in candidates:
        for inc, arc in (
            (base / "include" / "libusb-1.0", base / "lib" / "libusb-1.0.a"),
            (base / "libusb", base / "libusb" / ".libs" / "libusb-1.0.a"),
        ):
            if (inc / "libusb.h").is_file() and arc.is_file():
                return inc, arc
    return None


def find_fogona_host(
    *,
    repo_root: Optional[Path] = None,
    explicit: Optional[str] = None,
) -> Optional[Path]:
    root = repo_root or find_repo_root()
    candidates: List[Optional[str]] = [
        explicit,
        os.environ.get("VIOLET_FOGONA_HOST"),
        str(root / "build" / "sel4" / "fogona" / "fogona-host"),
        str(root / "build" / "fogona-tools" / "fogona-host"),
        str(root.parent / "VioletOS" / "build" / "sel4" / "fogona" / "fogona-host"),
        str(root.parent / "VioletOS" / "build" / "fogona-tools" / "fogona-host"),
        shutil.which("fogona-host"),
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return Path(cand)
    return None


def ensure_fogona_host(
    *,
    repo_root: Optional[Path] = None,
    explicit: Optional[str] = None,
) -> Path:
    """Locate `fogona-host`, compiling `targets/moto-g-play-2024/fogona_host.c` if needed."""
    existing = find_fogona_host(repo_root=repo_root, explicit=explicit)
    if existing is not None:
        return existing
    if explicit:
        raise DevToolError(f"fogona-host not found or not executable: {explicit}")

    root = repo_root or find_repo_root()
    src = root / "targets" / "moto-g-play-2024" / "fogona_host.c"
    cc = shutil.which("cc")
    if not src.is_file() or not cc:
        raise DevToolError(
            "fogona-host not found and cannot be compiled (missing fogona_host.c or cc)."
        )

    out = root / "build" / "fogona-tools" / "fogona-host"
    out.parent.mkdir(parents=True, exist_ok=True)

    static_libusb = _find_static_libusb(root)
    if static_libusb is not None:
        inc_dir, archive = static_libusb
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
    else:
        pkg = shutil.which("pkg-config")
        if not pkg:
            raise DevToolError(
                "fogona-host not found and neither static libusb nor pkg-config is available."
            )
        flags = subprocess.run(
            [pkg, "--cflags", "--libs", "libusb-1.0"],
            capture_output=True,
            text=True,
        )
        if flags.returncode != 0:
            raise DevToolError(
                "fogona-host not found and `pkg-config libusb-1.0` failed. "
                "Install libusb (`brew install libusb`) or pass --fogona-host PATH."
            )
        cmd = [cc, "-O2", str(src), *shlex.split(flags.stdout), "-o", str(out)]

    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    if proc.returncode != 0 or not out.is_file():
        err = (proc.stderr or proc.stdout or "").strip()
        raise DevToolError(f"Failed compiling fogona-host: {err}")
    return out


def find_fastboot(
    *,
    repo_root: Optional[Path] = None,
    explicit: Optional[str] = None,
) -> Path:
    root = repo_root or find_repo_root()
    candidates: List[Optional[str]] = [
        explicit,
        os.environ.get("VIOLET_FASTBOOT"),
        str(root.parent / "platform-tools" / "fastboot"),
        str(Path.home() / "Library" / "Android" / "sdk" / "platform-tools" / "fastboot"),
        shutil.which("fastboot"),
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return Path(cand)
    raise DevToolError(
        "fastboot binary not found. Install Android platform-tools or pass --fastboot PATH."
    )


# ---------------------------------------------------------------------------
# Subcommand 1: `mac <app>` (native Mac preview via VIOLET_MAC_HOST=1)
# ---------------------------------------------------------------------------


def build_mac_preview_plan(
    repo_root: Path,
    app_arg: str,
    *,
    release: bool = False,
    target_dir: Optional[Path] = None,
    scene: Optional[str] = None,
    screenshot: Optional[Path] = None,
    no_session: bool = False,
    extra_args: Sequence[str] = (),
) -> Dict[str, Any]:
    app = discover_app(repo_root, app_arg)
    manifest_path = repo_root / "apps" / "Cargo.toml"
    tdir = target_dir.resolve() if target_dir else (repo_root / "build" / "open-cargo-host")

    cmd = [
        "cargo",
        "run",
        "--manifest-path",
        str(manifest_path),
        "-p",
        app.package,
        "--target-dir",
        str(tdir),
    ]
    if release:
        cmd.append("--release")
    if extra_args:
        cmd.append("--")
        cmd.extend(extra_args)

    env_overrides: Dict[str, str] = {
        "VIOLET_MAC_HOST": "1",
        "VIOLET_HOST_APP": app.name,
    }
    if scene:
        env_key = f"{re.sub(r'[^A-Za-z0-9]+', '_', app.name).upper()}_SCENE"
        env_overrides[env_key] = scene

    use_managed_session = not no_session and not os.environ.get("VIOLET_HOST_SESSION")
    return {
        "app": app,
        "cmd": cmd,
        "env_overrides": env_overrides,
        "target_dir": tdir,
        "managed_session": use_managed_session,
        "screenshot": screenshot.resolve() if screenshot else None,
    }


class MacHostSession:
    """Minimal stdlib-only VIOLET_HOST_SESSION host for native macOS app previews.

    Implements the same 720x1600 BGRA mmap + Unix socket protocol as
    `apps/lib/violet/src/mac_host.rs` and `tools/faceplate_host.py`.
    """

    def __init__(self, app_name: str, *, verbose: bool = True):
        self.app_name = app_name
        self.verbose = verbose
        self.dir = Path(tempfile.mkdtemp(prefix=f"vdev-{app_name}-", dir="/tmp"))
        self.data = self.dir / "store"
        (self.data / "data").mkdir(parents=True, exist_ok=True)
        (self.dir / "apps").mkdir()
        (self.dir / "tmp").mkdir()
        self.settings: Dict[str, str] = {}
        self.presents = 0
        self.alive = True
        self._events_conn: Optional[socket.socket] = None
        self._events_ready = threading.Event()
        self._listeners: Dict[str, socket.socket] = {}

        fb_path = self.dir / "screen.bgra"
        with open(fb_path, "wb") as f:
            f.truncate(SCREEN_W * SCREEN_H * 4)
        self._fb_file = open(fb_path, "r+b")
        self._fb = mmap.mmap(self._fb_file.fileno(), SCREEN_W * SCREEN_H * 4)

        for name, handler in (
            ("present", self._serve_present),
            ("events", self._serve_events),
            ("sys", self._serve_sys),
        ):
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(str(self.dir / f"{name}.sock"))
            srv.listen(4)
            self._listeners[name] = srv
            threading.Thread(
                target=self._accept_loop,
                args=(srv, handler),
                daemon=True,
            ).start()

    def env(self) -> Dict[str, str]:
        return {
            "VIOLET_HOST_SESSION": str(self.dir),
            "VIOLET_HOST_DATA": str(self.data),
            "VIOLET_HOST_APP": self.app_name,
        }

    def _accept_loop(self, srv: socket.socket, handler: Callable[[socket.socket], None]) -> None:
        while self.alive:
            try:
                conn, _ = srv.accept()
            except OSError:
                return
            threading.Thread(target=handler, args=(conn,), daemon=True).start()

    def _serve_present(self, conn: socket.socket) -> None:
        try:
            while self.alive:
                data = conn.recv(16, socket.MSG_WAITALL)
                if len(data) < 16:
                    return
                self.presents += 1
        except OSError:
            return
        finally:
            conn.close()

    def _serve_events(self, conn: socket.socket) -> None:
        self._events_conn = conn
        self._events_ready.set()
        try:
            # Send initial FOCUS_GAINED lifecycle event so the app renders immediately.
            conn.sendall(struct.pack("<QHHiii", 0, EVT_LIFECYCLE, 0, 0, 0, FOCUS_GAINED))
            while self.alive and conn.recv(64):
                pass
        except OSError:
            return
        finally:
            conn.close()

    def _answer_sys(self, line: str) -> str:
        words = line.split()
        if not words:
            return "error\n"
        if words[0] == "get" and len(words) == 2:
            return self.settings.get(words[1], "") + "\n"
        if words[0] == "set" and len(words) == 3:
            if len(words[1]) > 24 or len(words[2]) > 64:
                return "error\n"
            self.settings[words[1]] = words[2]
            return "ok\n"
        if words[0] in ("open", "log"):
            return "ok\n"
        fixed = {
            "time": "synced=1 age=0",
            "status": "listening=0 battery=95 wifi=up volume=12 headphones=0",
            "power": "battery=95 charge=discharging",
            "brightness": "66",
            "wifi": "state=idle connected=1 ssid=53747564696f hosting=0 last=- keys=8 td=0",
            "passcode": "set=0",
            "power accel": "x=0 y=0 z=980",
        }
        return fixed.get(line, "ok") + "\n"

    def _serve_sys(self, conn: socket.socket) -> None:
        def exact(n: int) -> bytes:
            buf = bytearray()
            while len(buf) < n:
                chunk = conn.recv(n - len(buf))
                if not chunk:
                    raise EOFError
                buf.extend(chunk)
            return bytes(buf)

        try:
            while self.alive:
                size = struct.unpack("<I", exact(4))[0]
                if size > 1024 * 1024:
                    return
                line = exact(size).decode("utf-8", errors="replace").strip()
                ans = self._answer_sys(line).encode("utf-8")
                conn.sendall(struct.pack("<I", len(ans)) + ans)
        except (EOFError, OSError):
            return
        finally:
            conn.close()

    def wait_settle(self, quiet: float = 0.4, timeout: float = 10.0) -> bool:
        deadline = time.time() + timeout
        while self.presents == 0 and time.time() < deadline:
            time.sleep(0.02)
        if self.presents == 0:
            return False
        seen = self.presents
        since = time.time()
        while time.time() < deadline:
            time.sleep(0.02)
            if self.presents != seen:
                seen = self.presents
                since = time.time()
            elif time.time() - since >= quiet:
                return True
        return True

    def save_screenshot(self, out_path: Path) -> Path:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        raw = self._fb[:]
        rgb = bytearray(SCREEN_W * SCREEN_H * 3)
        # BGRA8888 -> RGB888
        rgb[0::3] = raw[2::4]
        rgb[1::3] = raw[1::4]
        rgb[2::3] = raw[0::4]
        header = f"P6\n{SCREEN_W} {SCREEN_H}\n255\n".encode("ascii")
        if out_path.suffix.lower() == ".png" and shutil.which("sips"):
            ppm = out_path.with_suffix(".ppm")
            ppm.write_bytes(header + bytes(rgb))
            try:
                subprocess.run(
                    ["sips", "-s", "format", "png", str(ppm), "--out", str(out_path)],
                    capture_output=True,
                    check=True,
                )
            finally:
                ppm.unlink(missing_ok=True)
            return out_path
        out_path.write_bytes(header + bytes(rgb))
        return out_path

    def close(self) -> None:
        self.alive = False
        for srv in self._listeners.values():
            try:
                srv.close()
            except OSError:
                pass
        try:
            self._fb.close()
        except Exception:
            pass
        try:
            self._fb_file.close()
        except Exception:
            pass
        shutil.rmtree(self.dir, ignore_errors=True)


def run_mac_preview(args: argparse.Namespace) -> int:
    repo_root = find_repo_root(args.repo)
    plan = build_mac_preview_plan(
        repo_root,
        args.app,
        release=args.release,
        target_dir=args.target_dir,
        scene=args.scene,
        screenshot=args.screenshot,
        no_session=args.no_session,
        extra_args=args.extra_args,
    )
    app: AppSpec = plan["app"]
    cmd: List[str] = plan["cmd"]
    env_overrides: Dict[str, str] = plan["env_overrides"]

    if args.dry_run:
        env_prefix = " ".join(f"{k}={shlex.quote(v)}" for k, v in env_overrides.items())
        print(f"[dry-run] app: {app.name} (package={app.package}, dir={app.app_dir})")
        print(f"[dry-run] managed_session: {plan['managed_session']}")
        if plan["screenshot"]:
            print(f"[dry-run] screenshot: {plan['screenshot']}")
        print(f"[dry-run] command: {env_prefix} {' '.join(shlex.quote(c) for c in cmd)}")
        return 0

    env = dict(os.environ, **env_overrides)
    session: Optional[MacHostSession] = None
    t0 = time.monotonic()
    try:
        if plan["managed_session"]:
            session = MacHostSession(app.name)
            env.update(session.env())
            print(
                f"violet-dev mac: launching '{app.name}' (package={app.package}) "
                f"in managed session {session.dir}",
                flush=True,
            )
        else:
            print(
                f"violet-dev mac: launching '{app.name}' (package={app.package})",
                flush=True,
            )

        if plan["screenshot"] is not None:
            if session is None:
                raise DevToolError("--screenshot requires the managed Mac host session (remove --no-session / unset VIOLET_HOST_SESSION)")
            proc = subprocess.Popen(cmd, cwd=repo_root, env=env)
            try:
                settled = session.wait_settle(quiet=0.4, timeout=30.0)
                if not settled:
                    raise DevToolError(f"'{app.name}' did not present a frame within 30 s")
                saved = session.save_screenshot(plan["screenshot"])
                elapsed = time.monotonic() - t0
                print(
                    f"violet-dev mac: captured {saved} ({session.presents} presents in {elapsed:.1f} s)",
                    flush=True,
                )
                return 0
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
        else:
            proc = subprocess.run(cmd, cwd=repo_root, env=env)
            return proc.returncode
    except KeyboardInterrupt:
        return 130
    finally:
        if session is not None:
            session.close()


# ---------------------------------------------------------------------------
# Subcommand 2: `push <app>` (AArch64 cross-compile + zero-reboot USB push)
# ---------------------------------------------------------------------------


def build_push_plan(
    repo_root: Path,
    app_arg: str,
    *,
    location: Optional[str] = None,
    mode: str = "bundle",
    data_path: Optional[str] = None,
    title: Optional[str] = None,
    fogona_host_path: Optional[str] = None,
    devices: Optional[Sequence[UsbDeviceInfo]] = None,
) -> Dict[str, Any]:
    app = discover_app(repo_root, app_arg)
    if mode not in ("bundle", "data"):
        raise DevToolError(f"Unsupported push mode {mode!r}; use 'bundle' or 'data'")
    effective_title = (title or app.title or app.name).strip()
    rel_data_path = validate_data_relpath(data_path or f"dev/{app.name}") if mode == "data" else None
    warnings = manifest_image_only_warnings(app.name, app.manifest)

    cargo_manifest = repo_root / "apps" / "Cargo.toml"
    cargo_target_dir = repo_root / "build" / "open-cargo"
    binary_path = cargo_target_dir / AARCH64_MUSL_TARGET / "release" / app.package
    out_dir = repo_root / "build" / "violet-dev"
    vmf1_path = out_dir / f"{app.name}.vmf1" if app.manifest is not None else None
    vbdl_path = out_dir / f"{app.name}.vbdl" if mode == "bundle" else None

    cargo_cmd = [
        "cargo",
        "build",
        "--release",
        "--manifest-path",
        str(cargo_manifest),
        "--target",
        AARCH64_MUSL_TARGET,
        "--features",
        "violet/image-fonts",
        "-p",
        app.package,
    ]

    # Resolve target location (best-effort in dry-run if no phone is plugged in).
    resolved_device: Optional[UsbDeviceInfo] = None
    location_hex: Optional[str] = None
    if location:
        location_hex = normalize_location_selector(location) or location
    elif os.environ.get("FOGONA_LOCATION"):
        raw = os.environ["FOGONA_LOCATION"]
        location_hex = normalize_location_selector(raw) or raw

    if devices is not None:
        try:
            resolved_device = select_fogona_device(devices, location=location)
            location_hex = resolved_device.location_hex
        except DeviceSelectionError:
            resolved_device = None

    fh_bin = find_fogona_host(repo_root=repo_root, explicit=fogona_host_path)
    fh_cmd = [str(fh_bin or (repo_root / "build" / "fogona-tools" / "fogona-host"))]
    if location_hex:
        fh_cmd.extend(["--location", location_hex])
    if mode == "bundle":
        fh_cmd.append(f"bundle-push={app.name}:{effective_title}")
    else:
        fh_cmd.append(f"data-push={rel_data_path}")

    return {
        "app": app,
        "mode": mode,
        "title": effective_title,
        "data_path": rel_data_path,
        "warnings": warnings,
        "cargo_cmd": cargo_cmd,
        "binary_path": binary_path,
        "vmf1_path": vmf1_path,
        "vbdl_path": vbdl_path,
        "resolved_device": resolved_device,
        "location_hex": location_hex,
        "fogona_host_cmd": fh_cmd,
    }


def _load_aarch64_cargo_env(repo_root: Path) -> Tuple[Path, Dict[str, str]]:
    """Reuse `tools/build_initfs.py::cargo_build_env('aarch64')` for static-PIE musl builds."""
    tools_dir = str(repo_root / "tools")
    if tools_dir not in sys.path:
        sys.path.insert(0, tools_dir)
    import build_initfs  # type: ignore[import-not-found]

    cargo, env = build_initfs.cargo_build_env("aarch64")
    return Path(cargo), env


def run_push(args: argparse.Namespace) -> int:
    repo_root = find_repo_root(args.repo)
    discovered = list_fogona_devices(
        repo_root=repo_root,
        fogona_host_path=args.fogona_host,
    )
    plan = build_push_plan(
        repo_root,
        args.app,
        location=args.location,
        mode=args.mode,
        data_path=args.data_path,
        title=args.title,
        fogona_host_path=args.fogona_host,
        devices=discovered,
    )
    app: AppSpec = plan["app"]

    for w in plan["warnings"]:
        print(w, file=sys.stderr, flush=True)

    if args.dry_run:
        print(f"[dry-run] app: {app.name} (package={app.package}, title={plan['title']!r})")
        print(f"[dry-run] target: {AARCH64_MUSL_TARGET}")
        print(f"[dry-run] build: {' '.join(shlex.quote(c) for c in plan['cargo_cmd'])}")
        if plan["vmf1_path"] is not None:
            print(f"[dry-run] vmf1 envelope: {plan['vmf1_path']} (from {app.manifest_path})")
        else:
            print("[dry-run] vmf1 envelope: skipped (no manifest.txt)")
        if plan["mode"] == "bundle":
            print(f"[dry-run] vbdl1 bundle: {plan['vbdl_path']} (entry=bin/{app.name})")
        if plan["resolved_device"] is not None:
            dev: UsbDeviceInfo = plan["resolved_device"]
            print(f"[dry-run] usb target: {dev.product} location={dev.location_hex} port={dev.port}")
        elif plan["location_hex"]:
            print(f"[dry-run] usb target: location={plan['location_hex']}")
        else:
            print("[dry-run] usb target: auto-discover via macOS ioreg (none currently attached)")
        print(f"[dry-run] push (zero reboot): {' '.join(shlex.quote(c) for c in plan['fogona_host_cmd'])}")
        return 0

    # Strict USB device resolution before compiling/pushing (fails fast if ambiguous or missing).
    target_dev = select_fogona_device(discovered, location=args.location)
    fh_bin = ensure_fogona_host(repo_root=repo_root, explicit=args.fogona_host)

    # Before the build: a phone that will refuse the push says so now.
    status = subprocess.run(
        [str(fh_bin), "--location", target_dev.location_hex, "status"], capture_output=True, timeout=40
    )
    needed = usb_access.needed(status.stdout)
    if needed:
        raise DevToolError(needed)

    t0 = time.monotonic()
    cargo, cargo_env = _load_aarch64_cargo_env(repo_root)
    cargo_cmd = [str(cargo), *plan["cargo_cmd"][1:]]
    print(
        f"violet-dev push: building '{app.name}' ({app.package}) for {AARCH64_MUSL_TARGET}...",
        flush=True,
    )
    subprocess.run(cargo_cmd, cwd=repo_root, env=cargo_env, check=True)
    t_build = time.monotonic() - t0

    binary_path = Path(cargo_env["CARGO_TARGET_DIR"]) / AARCH64_MUSL_TARGET / "release" / app.package
    if not binary_path.is_file():
        raise DevToolError(f"Expected compiled binary missing: {binary_path}")
    raw_elf = binary_path.read_bytes()

    out_dir = repo_root / "build" / "violet-dev"
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest_text = app.manifest.normalized_text if app.manifest is not None else ""

    if app.manifest is not None:
        enveloped = build_vmf1_envelope(raw_elf, manifest_text)
        vmf1_path = out_dir / f"{app.name}.vmf1"
        vmf1_path.write_bytes(enveloped)
    else:
        enveloped = raw_elf

    if args.mode == "bundle":
        bundle_bytes = pack_vbdl1_bundle(
            {f"bin/{app.name}": (raw_elf, 0o755)},
            entry=f"bin/{app.name}",
            manifest_text=manifest_text,
        )
        vbdl_path = out_dir / f"{app.name}.vbdl"
        vbdl_path.write_bytes(bundle_bytes)
        payload = bundle_bytes
        push_arg = f"bundle-push={app.name}:{plan['title']}"
    else:
        payload = enveloped
        push_arg = f"data-push={plan['data_path']}"

    t_push0 = time.monotonic()
    cmd = [str(fh_bin), "--location", target_dev.location_hex, push_arg]
    print(
        f"violet-dev push: streaming {len(payload):,} bytes to {target_dev.product} "
        f"(location={target_dev.location_hex}, port={target_dev.port}, zero reboot)...",
        flush=True,
    )
    proc = subprocess.run(cmd, input=payload, capture_output=True, timeout=180)
    if proc.returncode != 0:
        refused = usb_access.refusal(proc.returncode, proc.stderr)
        if refused:
            raise DevToolError(refused)
        err = (proc.stderr or proc.stdout or b"").decode("utf-8", errors="replace").strip()
        raise DevToolError(f"fogona-host {push_arg} failed (exit {proc.returncode}): {err}")
    t_push = time.monotonic() - t_push0
    out_text = (proc.stdout or b"").decode("utf-8", errors="replace").strip()
    if out_text:
        print(out_text, flush=True)
    print(
        f"violet-dev push: done in {t_build + t_push:.1f} s "
        f"(build {t_build:.1f} s + USB push {t_push:.1f} s, zero reboot).",
        flush=True,
    )
    return 0


# ---------------------------------------------------------------------------
# Subcommand 3: `handset` (integration worktree, warm build, safe boot_a flash)
# ---------------------------------------------------------------------------


def validate_fastboot_command(argv: Sequence[str]) -> None:
    """Enforce hard safety invariants on every fastboot invocation.

    Invariants:
      - NEVER flash any partition other than `boot_a` (forbids `misc`, `xbl`,
        `abl`, `tz`, `userdata`, `boot_b`, `init_boot_a`, `init_boot_b`,
        `vbmeta`, `super`, etc.). Motorola ABL fastboot also rejects both
        `flash init_boot_a` with `ramdisk_size=0` and `erase init_boot_a`;
        `slot_health.rs` manages `init_boot_<target>` over UFS during A/B OTA.
      - NEVER call `set_active` (especially `set_active b`), `erase`, `format`,
        `flashall`, `update`, `oem`, `flashing`, or `boot`.
      - Every device-mutating command (`flash`, `reboot`, `getvar`) MUST pass
        an explicit `-s <SERIAL>`.
    """
    if not argv:
        raise SafetyError("Empty fastboot command refused")
    tokens = list(argv[1:])  # strip binary path
    serial: Optional[str] = None
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if tok == "-s":
            if i + 1 >= len(tokens) or not tokens[i + 1].strip():
                raise SafetyError("fastboot -s requires a non-empty serial")
            serial = tokens[i + 1].strip()
            i += 2
            continue
        if tok.startswith("-s") and len(tok) > 2:
            serial = tok[2:].strip()
            i += 1
            continue
        break

    rest = tokens[i:]
    if not rest:
        raise SafetyError(f"fastboot invocation missing subcommand: {argv!r}")
    verb = rest[0].lower()

    if verb in FORBIDDEN_FASTBOOT_VERBS:
        raise SafetyError(
            f"Refusing forbidden fastboot verb {verb!r} in {argv!r} "
            "(only `devices`, read-only `getvar`, `flash boot_a`, and `reboot` are permitted)"
        )

    if verb == "devices":
        if len(rest) != 1:
            raise SafetyError(f"Unexpected arguments to `fastboot devices`: {argv!r}")
        return

    if not serial:
        raise SafetyError(f"fastboot `{verb}` requires explicit `-s <SERIAL>`: {argv!r}")

    if verb == "getvar":
        if len(rest) != 2 or rest[1].lower() not in ALLOWED_FASTBOOT_GETVARS:
            raise SafetyError(f"Unsupported or disallowed fastboot getvar: {argv!r}")
        return

    if verb == "reboot":
        if len(rest) != 1:
            raise SafetyError(f"Only plain `fastboot -s SERIAL reboot` is permitted: {argv!r}")
        return

    if verb == "flash":
        if len(rest) != 3:
            raise SafetyError(f"Invalid `fastboot flash` arguments: {argv!r}")
        partition = rest[1].lower()
        if partition in FORBIDDEN_FASTBOOT_PARTITIONS or partition not in ALLOWED_FASTBOOT_FLASH_PARTITIONS:
            raise SafetyError(
                f"Refusing to flash partition {rest[1]!r}: ONLY `boot_a` may be flashed "
                "(never misc/xbl/abl/tz/userdata/boot_b/init_boot_a/init_boot_b)."
            )
        return

    raise SafetyError(f"Refusing unrecognized fastboot command {verb!r}: {argv!r}")


def parse_fastboot_devices(stdout: str) -> List[FastbootDevice]:
    """Parse `fastboot devices` output into `FastbootDevice(serial, state)` entries."""
    out: List[FastbootDevice] = []
    for raw in stdout.splitlines():
        line = raw.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) >= 2:
            out.append(FastbootDevice(serial=parts[0], state=parts[1]))
    return out


def verify_fastboot_serial(
    devices: Sequence[FastbootDevice],
    expected_serial: Optional[str] = None,
) -> str:
    """Require an exact `fastboot devices` serial match before touching hardware."""
    fastboot_ready = [d for d in devices if d.state.lower() == "fastboot"]
    if expected_serial:
        want = expected_serial.strip()
        exact = [d for d in fastboot_ready if d.serial == want]
        if len(exact) == 1:
            return exact[0].serial
        found_str = ", ".join(f"{d.serial}({d.state})" for d in devices) or "none"
        raise DeviceSelectionError(
            f"Expected fastboot serial {want!r} not found in `fastboot devices` (found: {found_str}). "
            "Refusing to flash."
        )
    if not fastboot_ready:
        raise DeviceSelectionError(
            "No device found in `fastboot devices`. Put the handset in bootloader fastboot "
            "or pass --serial <SERIAL>."
        )
    if len(fastboot_ready) > 1:
        serials = ", ".join(d.serial for d in fastboot_ready)
        raise DeviceSelectionError(
            f"Multiple fastboot devices connected ({serials}); pass --serial <SERIAL> to select one."
        )
    return fastboot_ready[0].serial


def parse_getvar_value(output: str, var_name: str) -> Optional[str]:
    """Extract value from `fastboot getvar <name>` output (`<name>: <value>`)."""
    prefix = f"{var_name.lower()}:"
    for line in output.splitlines():
        stripped = line.strip()
        if stripped.lower().startswith(prefix):
            return stripped.split(":", 1)[1].strip()
    return None


def verify_fogona_slot_a(product_out: str, slot_out: str) -> None:
    """Confirm the fastboot target is `fogona` on active slot `a`."""
    product = parse_getvar_value(product_out, "product")
    slot = parse_getvar_value(slot_out, "current-slot")
    if product != "fogona":
        raise SafetyError(
            f"Refusing to flash: expected fastboot product 'fogona', got {product!r}"
        )
    if slot != "a":
        raise SafetyError(
            f"Refusing to flash: expected active slot 'a', got {slot!r} "
            "(slot B is never touched)"
        )


def parse_fogona_status(status_text: str) -> StatusCheckResult:
    """Evaluate `fogona-host status` output for zero faults and Home sign-of-life."""
    faults: Dict[str, str] = {}
    for line in status_text.splitlines():
        stripped = line.strip()
        for key in ("open_fault0", "last_fault0", "reboot_error"):
            if stripped.startswith(key):
                parts = stripped.split()
                if len(parts) >= 2:
                    val = parts[-1]
                    if val not in ("0", "0x0", "0x00000000"):
                        faults[key] = val

    open_log = (
        status_text.split("--- open log ---", 1)[1].splitlines()
        if "--- open log ---" in status_text
        else []
    )
    home_seen = any(
        l.strip().startswith("home:") or "home: shown" in l
        for l in open_log
    )
    summary = tuple(l for l in open_log[-8:] if l.strip())
    return StatusCheckResult(
        ok=(not faults and bool(status_text.strip())),
        faults=faults,
        home_seen=home_seen,
        summary_lines=summary,
        healthy_unseen=bool(usb_access.needed(status_text)) and usb_access.value(status_text, "healthy") == 1,
    )


def parse_branches_arg(branches_arg: Optional[str]) -> List[str]:
    if not branches_arg:
        return []
    return [b.strip() for b in branches_arg.split(",") if b.strip()]


def build_handset_plan(
    repo_root: Path,
    *,
    branches: Sequence[str] = (),
    base_ref: Optional[str] = None,
    worktree: Optional[Path] = None,
    out_dir: Optional[Path] = None,
    serial: Optional[str] = None,
    location: Optional[str] = None,
    build_only: bool = False,
    no_radio: bool = False,
    skip_initfs: bool = False,
    fogona_host_path: Optional[str] = None,
    fastboot_path: Optional[str] = None,
) -> Dict[str, Any]:
    wt = (worktree.resolve() if worktree else (repo_root.parent / "VioletOS-handset-dev").resolve())
    effective_base = base_ref or ("origin/main" if branches else "HEAD")
    effective_out = (out_dir.resolve() if out_dir else (wt / "build" / "sel4" / "fogona"))
    boot_img = effective_out / "boot.img"

    build_cmd = [
        sys.executable,
        str(wt / "targets" / "moto-g-play-2024" / "build.py"),
        "--out",
        str(effective_out),
    ]
    if no_radio:
        build_cmd.append("--no-radio")
    if skip_initfs:
        build_cmd.append("--skip-initfs")

    fb_bin = fastboot_path or "fastboot"
    fh_bin = fogona_host_path or str(
        find_fogona_host(repo_root=repo_root) or (repo_root / "build" / "fogona-tools" / "fogona-host")
    )
    loc_hex = normalize_location_selector(location) if location else None

    flash_steps: List[List[str]] = []
    if not build_only:
        s_tok = serial or "<VERIFIED_SERIAL>"
        flash_steps = [
            [fb_bin, "devices"],
            [fb_bin, "-s", s_tok, "getvar", "product"],
            [fb_bin, "-s", s_tok, "getvar", "current-slot"],
            [fb_bin, "-s", s_tok, "flash", "boot_a", str(boot_img)],
            [fb_bin, "-s", s_tok, "reboot"],
        ]
        # Validate every planned fastboot command through the safety gate!
        for step in flash_steps:
            validate_fastboot_command(step)

    status_cmd = [fh_bin]
    if loc_hex:
        status_cmd.extend(["--location", loc_hex])
    status_cmd.append("status")

    return {
        "repo_root": repo_root,
        "worktree": wt,
        "base_ref": effective_base,
        "branches": list(branches),
        "out_dir": effective_out,
        "boot_img": boot_img,
        "build_cmd": build_cmd,
        "build_only": build_only,
        "serial": serial,
        "location_hex": loc_hex,
        "flash_steps": flash_steps,
        "status_cmd": status_cmd,
    }


def _git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["git", *args],
        cwd=cwd,
        capture_output=True,
        text=True,
    )
    if check and proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise DevToolError(f"git {' '.join(args)} failed in {cwd}: {err}")
    return proc


def _resolve_git_ref(repo_root: Path, ref: str) -> str:
    """Resolve `ref` (preferring exact ref, then `origin/<ref>`)."""
    for candidate in (ref, f"origin/{ref}"):
        p = _git(repo_root, "rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}", check=False)
        if p.returncode == 0 and p.stdout.strip():
            return candidate
    raise DevToolError(f"Git ref not found: {ref!r} (also checked origin/{ref})")


def prepare_integration_worktree(
    repo_root: Path,
    worktree: Path,
    base_ref: str,
    branches: Sequence[str],
) -> str:
    """Create or update a detached integration worktree and cleanly merge `branches`."""
    resolved_base = _resolve_git_ref(repo_root, base_ref)

    if worktree.exists():
        # Verify it is a valid git worktree and clean before detaching/resetting.
        dirty = _git(worktree, "status", "--porcelain", "--untracked-files=no").stdout.strip()
        if dirty:
            raise DevToolError(
                f"Integration worktree {worktree} has uncommitted tracked changes:\n{dirty}\n"
                "Commit, stash, or pass a different --worktree DIR."
            )
        _git(worktree, "checkout", "--detach", resolved_base)
    else:
        worktree.parent.mkdir(parents=True, exist_ok=True)
        _git(repo_root, "worktree", "add", "--detach", str(worktree), resolved_base)

    for br in branches:
        resolved = _resolve_git_ref(worktree, br)
        proc = _git(
            worktree,
            "merge",
            "--no-edit",
            "--no-ff",
            "-m",
            f"violet-dev: integrate {resolved}",
            resolved,
            check=False,
        )
        if proc.returncode != 0:
            _git(worktree, "merge", "--abort", check=False)
            detail = (proc.stderr or proc.stdout or "").strip()
            raise DevToolError(
                f"Merge conflict while integrating branch {br!r} ({resolved}) into {worktree}:\n{detail}"
            )

    head = _git(worktree, "rev-parse", "--short", "HEAD").stdout.strip()
    return head


def _run_safe_fastboot(
    argv: Sequence[str],
    *,
    timeout: int = 180,
) -> subprocess.CompletedProcess[str]:
    """Single choke point for every fastboot subprocess call."""
    validate_fastboot_command(argv)
    result = subprocess.run(
        list(argv),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    output = (result.stdout or "") + (result.stderr or "")
    if result.returncode or re.search(r"\bFAILED\b", output):
        raise DevToolError(f"Fastboot rejected the command: {output.strip()}")
    return result


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_handset(args: argparse.Namespace) -> int:
    repo_root = find_repo_root(args.repo)
    branches = parse_branches_arg(args.branches)
    plan = build_handset_plan(
        repo_root,
        branches=branches,
        base_ref=args.base,
        worktree=args.worktree,
        out_dir=args.out,
        serial=args.serial,
        location=args.location,
        build_only=args.build_only,
        no_radio=args.no_radio,
        skip_initfs=args.skip_initfs,
        fogona_host_path=args.fogona_host,
        fastboot_path=args.fastboot,
    )

    if args.dry_run:
        print(f"[dry-run] worktree (detached): {plan['worktree']} (base={plan['base_ref']})")
        if plan["branches"]:
            print(f"[dry-run] merge branches: {', '.join(plan['branches'])}")
        else:
            print("[dry-run] merge branches: none (building base ref as-is)")
        print(f"[dry-run] incremental build: {' '.join(shlex.quote(c) for c in plan['build_cmd'])}")
        print(f"[dry-run] boot.img output: {plan['boot_img']}")
        if plan["build_only"]:
            print("[dry-run] flash: skipped (--build-only)")
        else:
            print("[dry-run] flash plan (boot_a ONLY — misc/xbl/abl/tz/userdata/boot_b untouched):")
            for step in plan["flash_steps"]:
                print(f"  {' '.join(shlex.quote(c) for c in step)}")
            print(f"[dry-run] post-flash health check: {' '.join(shlex.quote(c) for c in plan['status_cmd'])}")
        return 0

    t0 = time.monotonic()
    head = prepare_integration_worktree(
        repo_root,
        plan["worktree"],
        plan["base_ref"],
        plan["branches"],
    )
    merged_desc = f" + merged [{', '.join(plan['branches'])}]" if plan["branches"] else ""
    print(
        f"violet-dev handset: worktree {plan['worktree']} ready at {head}{merged_desc}",
        flush=True,
    )

    t_build0 = time.monotonic()
    subprocess.run(plan["build_cmd"], cwd=plan["worktree"], check=True)
    t_build = time.monotonic() - t_build0

    boot_img: Path = plan["boot_img"]
    if not boot_img.is_file():
        raise DevToolError(f"Expected boot.img not produced: {boot_img}")
    digest = _sha256_file(boot_img)
    print(
        f"violet-dev handset: built {boot_img} ({boot_img.stat().st_size:,} bytes, "
        f"sha256={digest[:16]}..., {t_build:.1f} s)",
        flush=True,
    )

    if plan["build_only"]:
        print("violet-dev handset: --build-only set; skipping fastboot flash.", flush=True)
        return 0

    fb = find_fastboot(repo_root=repo_root, explicit=args.fastboot)
    fb_dev_proc = _run_safe_fastboot([str(fb), "devices"], timeout=15)
    fb_devices = parse_fastboot_devices(fb_dev_proc.stdout)
    serial = verify_fastboot_serial(fb_devices, expected_serial=args.serial)

    prod_proc = _run_safe_fastboot([str(fb), "-s", serial, "getvar", "product"], timeout=15)
    slot_proc = _run_safe_fastboot([str(fb), "-s", serial, "getvar", "current-slot"], timeout=15)
    verify_fogona_slot_a(
        (prod_proc.stdout or "") + "\n" + (prod_proc.stderr or ""),
        (slot_proc.stdout or "") + "\n" + (slot_proc.stderr or ""),
    )

    print(
        f"violet-dev handset: verified fogona serial={serial} current-slot=a; "
        f"flashing ONLY boot_a ({boot_img.name})...",
        flush=True,
    )
    flash_proc = _run_safe_fastboot(
        [str(fb), "-s", serial, "flash", "boot_a", str(boot_img)],
        timeout=240,
    )
    flash_out = (flash_proc.stdout or "") + (flash_proc.stderr or "")
    if flash_proc.returncode != 0 or "OKAY" not in flash_out:
        raise DevToolError(f"fastboot flash boot_a failed:\n{flash_out}")

    reboot_proc = _run_safe_fastboot([str(fb), "-s", serial, "reboot"], timeout=30)
    if reboot_proc.returncode != 0:
        raise DevToolError(
            f"fastboot reboot failed:\n{(reboot_proc.stdout or '') + (reboot_proc.stderr or '')}"
        )

    fh_bin = ensure_fogona_host(repo_root=repo_root, explicit=args.fogona_host)
    status_cmd = [str(fh_bin)]
    if plan["location_hex"]:
        status_cmd.extend(["--location", plan["location_hex"]])
    status_cmd.append("status")

    print("violet-dev handset: waiting for VioletOS Fogona USB health check...", flush=True)
    deadline = time.monotonic() + args.health_timeout
    last_result: Optional[StatusCheckResult] = None
    while time.monotonic() < deadline:
        proc = subprocess.run(status_cmd, capture_output=True, text=True, timeout=20)
        if proc.returncode == 0 and proc.stdout.strip():
            res = parse_fogona_status(proc.stdout)
            last_result = res
            if res.faults:
                raise DevToolError(
                    f"Handset booted with faults after flashing boot_a: {res.faults}"
                )
            if res.home_seen:
                total = time.monotonic() - t0
                print(
                    f"violet-dev handset: HEALTHY (serial={serial}, Home up, 0 faults, "
                    f"total {total:.1f} s).",
                    flush=True,
                )
                return 0
            if res.healthy_unseen:
                print(
                    f"violet-dev handset: HEALTHY (serial={serial}, 0 faults, total {time.monotonic() - t0:.1f} s). "
                    f"Home not checked. {usb_access.needed(proc.stdout)}",
                    flush=True,
                )
                return 0
        time.sleep(1.0)

    if last_result is not None and last_result.ok:
        total = time.monotonic() - t0
        print(
            f"violet-dev handset: Fogona USB answered with 0 faults (total {total:.1f} s; "
            "Home log line may have scrolled out).",
            flush=True,
        )
        return 0
    raise DevToolError(
        f"Timed out after {args.health_timeout} s waiting for `fogona-host status` health check."
    )


# ---------------------------------------------------------------------------
# Subcommand 4: `list-devices`
# ---------------------------------------------------------------------------


def run_list_devices(args: argparse.Namespace) -> int:
    repo_root = find_repo_root(args.repo)
    devices = list_fogona_devices(
        repo_root=repo_root,
        fogona_host_path=args.fogona_host,
        all_violet=args.all,
    )
    if args.json:
        print(json.dumps([d.to_dict() for d in devices], indent=2))
        return 0 if devices else 1

    if not devices:
        print("No VioletOS Fogona USB devices connected (VID 1209:0001).")
        return 1

    for d in devices:
        extra = f" serial={d.serial}" if d.serial else ""
        print(f"{d.product}  location={d.location_hex}  port={d.port}{extra}")
    return 0


# ---------------------------------------------------------------------------
# CLI Argument Parser
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="violet_dev.py",
        description="Fast local iteration tool for VioletOS (Mac preview, zero-reboot USB push, safe Fogona handset loop).",
    )
    p.add_argument(
        "--repo",
        type=Path,
        default=None,
        help="Override VioletOS repository root (default: auto-detected from script location)",
    )
    sub = p.add_subparsers(dest="command", required=True)

    # mac
    p_mac = sub.add_parser(
        "mac",
        help="Fast ~2s native Mac preview (`VIOLET_MAC_HOST=1 cargo run ...`)",
    )
    p_mac.add_argument("app", help="App name under apps/open/<app> (or path to app dir)")
    p_mac.add_argument("--release", action="store_true", help="Build and run with --release")
    p_mac.add_argument("--target-dir", type=Path, default=None, help="Cargo target dir (default: build/open-cargo-host)")
    p_mac.add_argument("--scene", default=None, help="Optional host scene env (e.g. MISSIONS_SCENE=detail)")
    p_mac.add_argument("--screenshot", type=Path, default=None, help="Capture a settled 720x1600 PPM/PNG frame and exit")
    p_mac.add_argument("--no-session", action="store_true", help="Do not create a managed VIOLET_HOST_SESSION")
    p_mac.add_argument("--dry-run", action="store_true", help="Print preview plan without running Cargo")
    p_mac.add_argument("extra_args", nargs="*", help="Extra arguments forwarded to the app binary")

    # push
    p_push = sub.add_parser(
        "push",
        help="Cross-compile for aarch64-unknown-linux-musl and hot-push via fogona-host (zero reboot)",
    )
    p_push.add_argument("app", help="App name under apps/open/<app> (or path to app dir)")
    p_push.add_argument(
        "--location",
        default=None,
        help="Target Fogona USB locationID (e.g. 0x04100000 or BUS-PORT) when multiple phones are attached",
    )
    p_push.add_argument(
        "--mode",
        choices=("bundle", "data"),
        default="bundle",
        help="USB install mode: 'bundle' (default, live /apps/<app> via bundle-push) or 'data' (VMF1 via data-push)",
    )
    p_push.add_argument(
        "--data-path",
        default=None,
        help="Relative /data/ path when using --mode data (default: dev/<app>)",
    )
    p_push.add_argument("--title", default=None, help="Override Home title for bundle-push (default: app.txt)")
    p_push.add_argument("--fogona-host", default=None, help="Explicit path to fogona-host binary")
    p_push.add_argument("--dry-run", action="store_true", help="Print build & USB push plan without compiling or pushing")

    # handset
    p_hs = sub.add_parser(
        "handset",
        help="Detached branch integration + warm Fogona build + safe boot_a-only flash & health check",
    )
    p_hs.add_argument(
        "--branches",
        default=None,
        help="Comma-separated git branches to merge cleanly into the detached integration worktree",
    )
    p_hs.add_argument(
        "--base",
        default=None,
        help="Base git ref for the detached worktree (default: origin/main when --branches is set, else HEAD)",
    )
    p_hs.add_argument(
        "--worktree",
        type=Path,
        default=None,
        help="Path for the detached integration worktree (default: ../VioletOS-handset-dev)",
    )
    p_hs.add_argument(
        "--out",
        type=Path,
        default=None,
        help="Output dir for warm incremental build.py artifacts (default: <worktree>/build/sel4/fogona)",
    )
    p_hs.add_argument("--serial", default=None, help="Exact fastboot device serial required before flashing boot_a")
    p_hs.add_argument("--location", default=None, help="Fogona USB locationID (0x...) for post-flash health check")
    p_hs.add_argument("--build-only", action="store_true", help="Stop after building boot.img (skip fastboot flash)")
    p_hs.add_argument("--no-radio", action="store_true", help="Pass --no-radio to targets/moto-g-play-2024/build.py")
    p_hs.add_argument("--skip-initfs", action="store_true", help="Pass --skip-initfs to targets/moto-g-play-2024/build.py")
    p_hs.add_argument("--fogona-host", default=None, help="Explicit path to fogona-host binary")
    p_hs.add_argument("--fastboot", default=None, help="Explicit path to fastboot binary")
    p_hs.add_argument(
        "--health-timeout",
        type=int,
        default=90,
        help="Seconds to wait for `fogona-host status` after reboot (default: 90)",
    )
    p_hs.add_argument("--dry-run", action="store_true", help="Print integration, build, and flash plan without executing")

    # list-devices
    p_ls = sub.add_parser(
        "list-devices",
        help="List connected VioletOS Fogona USB devices",
    )
    p_ls.add_argument("--all", action="store_true", help="Include Moto G Pure ('VioletOS Diagnostics') devices too")
    p_ls.add_argument("--json", action="store_true", help="Emit JSON output")
    p_ls.add_argument("--fogona-host", default=None, help="Explicit path to fogona-host binary for fallback")

    return p


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "mac":
            return run_mac_preview(args)
        if args.command == "push":
            return run_push(args)
        if args.command == "handset":
            return run_handset(args)
        if args.command == "list-devices":
            return run_list_devices(args)
        parser.error(f"Unknown command: {args.command}")
    except DevToolError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except subprocess.CalledProcessError as exc:
        print(f"error: command failed with exit code {exc.returncode}: {exc.cmd}", file=sys.stderr)
        return exc.returncode or 1


if __name__ == "__main__":
    raise SystemExit(main())
