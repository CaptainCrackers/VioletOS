"""Prepare a Violet Python runtime from the verified official AArch64 guest image.

The original CPIO records are retained; no guest binary is executed by Windows.
The resulting VGZ1 package uses the existing handset install protocol.
"""
from __future__ import annotations

import argparse
import gzip
import os
from pathlib import Path
import struct
import tempfile

ROOT = Path(__file__).resolve().parent
CACHE = ROOT / "target/emulator-cache"
FILENAME = "python-package-https-v1-aarch64.vgz"
REQUIRED = {"bin/python3", "lib/python3.12/violet-https-v1", "lib/python3.12/violet.py",
            "lib/python3.12/violet_font.bin", "lib/python3.12/os.py"}


def package_from_initfs(archive: bytes) -> bytes:
    """Copy only Python runtime records from newc CPIO and wrap them in VGZ1."""
    selected = []
    names = set()
    at = 0
    while at < len(archive):
        start = at
        header = archive[at:at + 110]
        if len(header) != 110 or header[:6] != b"070701":
            raise ValueError("Invalid guest CPIO header")
        mode = int(header[14:22], 16)
        size = int(header[54:62], 16)
        name_length = int(header[94:102], 16)
        name_end = at + 110 + name_length
        name_bytes = archive[at + 110:name_end]
        if len(name_bytes) != name_length or not name_bytes.endswith(b"\0"):
            raise ValueError("Invalid CPIO name")
        name = name_bytes[:-1].decode("utf-8")
        data_start = (name_end + 3) & ~3
        at = (data_start + size + 3) & ~3
        if at > len(archive):
            raise ValueError("Truncated guest CPIO record")
        if name == "TRAILER!!!":
            selected.append(archive[start:at])
            break
        if name not in {"bin", "lib", "bin/python3", "lib/python312.zip", "lib/python3.12"} and not name.startswith("lib/python3.12/"):
            continue
        if name in names or any(part in {"", ".", ".."} or "\\" in part or "\0" in part for part in name.split("/")):
            raise ValueError(f"Unsafe or duplicate runtime entry: {name}")
        if mode & 0o170000 not in {0o040000, 0o100000}:
            raise ValueError(f"Unexpected runtime entry type: {name}")
        names.add(name)
        if name == "bin/python3":
            data = archive[data_start:data_start + size]
            if len(data) < 20 or data[:6] != b"\x7fELF\x02\x01" or data[18:20] != b"\xb7\x00" or not mode & 0o111:
                raise ValueError("Guest Python is not an executable AArch64 ELF")
        selected.append(archive[start:at])
    else:
        raise ValueError("Guest CPIO lacks its trailer")
    if missing := REQUIRED - names:
        raise ValueError(f"Guest image lacks Python runtime files: {', '.join(sorted(missing))}")
    raw = b"".join(selected)
    if len(raw) > 64 << 20:
        raise ValueError("Unpacked Python runtime exceeds the handset limit")
    packed = gzip.compress(raw, compresslevel=9, mtime=0)
    if len(packed) + 8 > 8 << 20:
        raise ValueError("Python runtime exceeds the handset transfer limit")
    return b"VGZ1" + struct.pack("<I", len(packed)) + packed


def prepare(bundle: Path, output: Path) -> Path:
    # The existing image verifier checks the manifest and all guest artifact hashes.
    from emulator import image_bundle

    _, _, _, initfs = image_bundle(bundle)
    data = package_from_initfs(initfs.read_bytes())
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as temporary:
        staged = Path(temporary.name)
        temporary.write(data)
    try:
        os.replace(staged, output)
    finally:
        staged.unlink(missing_ok=True)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, default=CACHE / "release-image/Violet Agent/Violet Agent.app/Contents/Resources/Emulator")
    parser.add_argument("--output", type=Path, default=CACHE.parent / "python-runtime" / FILENAME)
    args = parser.parse_args()
    output = prepare(args.bundle.resolve(), args.output.resolve())
    print(f"Prepared Python runtime: {output} ({output.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
