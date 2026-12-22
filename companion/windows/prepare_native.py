"""Prepare the Windows cross-compilation tools for VioletOS ARM apps."""
from __future__ import annotations

import argparse
import os
from pathlib import Path, PurePosixPath
import shutil
import stat
import subprocess
import tempfile
from zipfile import ZipFile

from build_native import ARCHES, TOOLCHAIN, ZIG_VERSION

ZIG_FOLDER = f"zig-x86_64-windows-{ZIG_VERSION}"
ZIG_ARCHIVE = f"{ZIG_FOLDER}.zip"
ZIG_URL = f"https://ziglang.org/download/{ZIG_VERSION}/{ZIG_ARCHIVE}"
ZIG_SHA256 = "b03f477a1943673e02aca0f570e8030dffd536ce1f45cbc4d3326ec31159562e"
ZIG_BYTES = 100343666


def prepare_zig(cache: Path = TOOLCHAIN) -> Path:
    target = cache / ZIG_FOLDER
    executable = target / "zig.exe"
    if executable.is_file():
        if subprocess.check_output([executable, "version"], text=True).strip() != ZIG_VERSION:
            raise RuntimeError("Cached Zig version does not match the pinned toolchain")
        return executable
    from prepare_emulator import fetch

    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / ZIG_ARCHIVE
    fetch(ZIG_URL, archive, ZIG_SHA256, ZIG_BYTES)
    with tempfile.TemporaryDirectory(prefix="zig-stage-", dir=cache) as staging:
        stage = Path(staging)
        with ZipFile(archive) as package:
            for item in package.infolist():
                relative = PurePosixPath(item.filename)
                if (not relative.parts or relative.parts[0] != ZIG_FOLDER or relative.is_absolute()
                        or any(part in {".", ".."} or ":" in part or "\\" in part for part in relative.parts)
                        or stat.S_ISLNK(item.external_attr >> 16)):
                    raise ValueError(f"Unexpected Zig archive entry: {item.filename}")
            package.extractall(stage)
        found = stage / ZIG_FOLDER / "zig.exe"
        if subprocess.check_output([found, "version"], text=True).strip() != ZIG_VERSION:
            raise RuntimeError("Extracted Zig version does not match the pinned toolchain")
        if target.exists():
            # Only replace the exact incomplete, private versioned tool cache.
            if target.resolve().parent != cache.resolve() or target.name != ZIG_FOLDER:
                raise ValueError("Unexpected Zig toolchain extraction directory")
            shutil.rmtree(target)
        os.replace(stage / ZIG_FOLDER, target)
    return executable


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", choices=["both", *ARCHES], default="both")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("The native companion toolchain preparation is for Windows")
    if shutil.which("rustup") is None:
        raise SystemExit("Install Rust with rustup (https://rustup.rs/) before preparing native builds")
    arches = ARCHES.values() if args.arch == "both" else [ARCHES[args.arch]]
    subprocess.run(["rustup", "target", "add", *(arch.rust_target for arch in arches)], check=True)
    print(f"Zig: {prepare_zig()}")
    print(f"Native ARM targets ready: {', '.join(arch.rust_target for arch in arches)}")


if __name__ == "__main__":
    main()
