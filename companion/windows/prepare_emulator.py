"""Prepare a portable, checksum-verified VioletOS Windows emulator cache.

The guest comes from Violet's official macOS release bundle (data artifacts
only). Native QEMU and the archive reader come from their published Windows
packages; the installers are extracted without installing system software.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import ctypes
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import urllib.parse
import urllib.request

from emulator import CACHE, image_bundle

RELEASE = "https://tellviolet.com/download/mac/latest.json"
QEMU_URL = "https://qemu.weilnetz.de/w64/2026/qemu-w64-setup-20261218.exe"
QEMU_SHA = "43314f79211c787b33cbee2647fd7dadeb95d805643c34613279663177a1e64a"
QEMU_BYTES = 199224856
ZIP_URL = "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-x64.msi"
ZIP_SHA = "6dc822569e777d9a3ecd5ffcbc22b55600af87e6c5d9810a64e8566cf5a4af9f"
BUNDLE_PATH = "Violet Agent/Violet Agent.app/Contents/Resources/Emulator"


def verified(path: Path, digest: str, size: int | None = None) -> bool:
    if not path.is_file() or (size is not None and path.stat().st_size != size):
        return False
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest() == digest


def fetch(
    url: str, destination: Path, digest: str, size: int | None = None, parallel: int = 1
):
    if verified(destination, digest, size):
        return
    partial = destination.with_suffix(destination.suffix + ".partial")
    print(f"Downloading {destination.name}", flush=True)
    if parallel > 1 and size is not None:

        def fetch_segment(index: int) -> Path:
            first = index * size // parallel
            last = (index + 1) * size // parallel - 1
            segment = destination.with_suffix(destination.suffix + f".segment-{index}")
            request = urllib.request.Request(
                url, headers={"Range": f"bytes={first}-{last}"}
            )
            with (
                urllib.request.urlopen(request, timeout=120) as response,
                segment.open("wb") as output,
            ):
                if (
                    response.status != 206
                    or response.headers.get("Content-Range")
                    != f"bytes {first}-{last}/{size}"
                ):
                    raise ValueError(
                        "Download server did not honor the requested byte range"
                    )
                shutil.copyfileobj(response, output, 1024 * 1024)
            if segment.stat().st_size != last - first + 1:
                raise ValueError("Downloaded segment is incomplete")
            return segment

        with ThreadPoolExecutor(max_workers=parallel) as executor:
            segments = list(executor.map(fetch_segment, range(parallel)))
        with partial.open("wb") as output:
            for segment in segments:
                with segment.open("rb") as source:
                    shutil.copyfileobj(source, output, 1024 * 1024)
        if not verified(partial, digest, size):
            raise ValueError(f"Checksum mismatch: {destination.name}")
        partial.replace(destination)
        for segment in segments:
            segment.unlink()
    else:
        with (
            urllib.request.urlopen(url, timeout=120) as response,
            partial.open("wb") as output,
        ):
            shutil.copyfileobj(response, output, 1024 * 1024)
        if not verified(partial, digest, size):
            raise ValueError(f"Checksum mismatch: {destination.name}")
        partial.replace(destination)


def extract_msi_cabinet(msi_path: Path, cabinet_path: Path):
    """Read the embedded cabinet through the Windows Installer read-only API."""
    msi = ctypes.WinDLL("msi")
    uint = ctypes.c_uint
    msi.MsiOpenDatabaseW.argtypes = [
        ctypes.c_wchar_p,
        ctypes.c_wchar_p,
        ctypes.POINTER(uint),
    ]
    msi.MsiDatabaseOpenViewW.argtypes = [uint, ctypes.c_wchar_p, ctypes.POINTER(uint)]
    msi.MsiViewExecute.argtypes = [uint, uint]
    msi.MsiViewFetch.argtypes = [uint, ctypes.POINTER(uint)]
    msi.MsiRecordReadStream.argtypes = [
        uint,
        uint,
        ctypes.c_void_p,
        ctypes.POINTER(uint),
    ]
    msi.MsiCloseHandle.argtypes = [uint]

    def check(status: int):
        if status:
            raise OSError(f"MSI archive read failed: {status}")

    database, view, record = uint(), uint(), uint()
    try:
        check(msi.MsiOpenDatabaseW(str(msi_path), None, ctypes.byref(database)))
        check(
            msi.MsiDatabaseOpenViewW(
                database,
                "SELECT `Data` FROM `_Streams` WHERE `Name`='product.cab'",
                ctypes.byref(view),
            )
        )
        check(msi.MsiViewExecute(view, 0))
        check(msi.MsiViewFetch(view, ctypes.byref(record)))
        with cabinet_path.open("wb") as output:
            buffer = ctypes.create_string_buffer(65536)
            while True:
                count = uint(len(buffer))
                check(msi.MsiRecordReadStream(record, 1, buffer, ctypes.byref(count)))
                if not count.value:
                    break
                output.write(buffer.raw[: count.value])
    finally:
        for handle in (record, view, database):
            if handle.value:
                msi.MsiCloseHandle(handle)


def archive_reader(cache: Path) -> Path:
    directory = cache / "7zip"
    executable = directory / "7z.exe"
    msi = cache / "7z2606-x64.msi"
    fetch(ZIP_URL, msi, ZIP_SHA)
    if executable.is_file() and (directory / "7z.dll").is_file():
        return executable
    directory.mkdir(exist_ok=True)
    cabinet = cache / "7zip.cab"
    extract_msi_cabinet(msi, cabinet)
    for name in ("7z.exe", "7z.dll"):
        subprocess.run(
            ["expand.exe", str(cabinet), f"-F:_{name}", str(directory)],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        (directory / f"_{name}").replace(directory / name)
    return executable


def qemu_runtime(cache: Path, archive: Path) -> Path:
    installer = cache / Path(urllib.parse.urlparse(QEMU_URL).path).name
    # Adopt an already hash-verified segmented download, if present.
    previous = cache / "qemu-parallel.exe"
    if verified(previous, QEMU_SHA, QEMU_BYTES) and not verified(
        installer, QEMU_SHA, QEMU_BYTES
    ):
        previous.replace(installer)
    fetch(QEMU_URL, installer, QEMU_SHA, QEMU_BYTES, parallel=12)
    directory = cache / "qemu"
    executable = directory / "qemu-system-aarch64.exe"
    if not executable.is_file():
        directory.mkdir(exist_ok=True)
        subprocess.run(
            [
                str(archive),
                "x",
                "-y",
                f"-o{directory}",
                str(installer),
                "-bso0",
                "-bsp0",
            ],
            check=True,
        )
    result = subprocess.run(
        [str(executable), "--version"], check=True, text=True, capture_output=True
    )
    if "version 11.2.0" not in result.stdout:
        raise ValueError("Unexpected QEMU runtime version")
    return executable


def release_bundle(cache: Path, archive: Path, refresh: bool) -> Path:
    manifest_path = cache / "release.json"
    if manifest_path.is_file() and not refresh:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    else:
        with urllib.request.urlopen(RELEASE, timeout=30) as response:
            manifest = json.load(response)
    version = manifest["version"]
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("Invalid Violet release version")
    filename = f"Violet-Agent-{version}-macos-arm64.dmg"
    url = manifest["download_url"]
    expected = f"https://downloads.tellviolet.com/mac/{filename}"
    digest = manifest["sha256"]
    size = manifest["size_bytes"]
    if (
        filename != manifest["filename"]
        or url != expected
        or not re.fullmatch(r"[a-f0-9]{64}", digest)
        or not isinstance(size, int)
        or size <= 0
    ):
        raise ValueError("Violet download manifest is invalid")
    disk_image = cache / filename
    fetch(url, disk_image, digest, size)
    if refresh and manifest_path.exists():
        prior = json.loads(manifest_path.read_text(encoding="utf-8"))
        if prior["sha256"] != digest:
            # Keep older images intact and stage the new image separately.
            output = cache / f"release-image-{version}"
        else:
            output = cache / "release-image"
    else:
        output = cache / "release-image"
    bundle = output / BUNDLE_PATH
    try:
        image_bundle(bundle)
    except (OSError, ValueError, KeyError):
        output.mkdir(exist_ok=True)
        prefix = BUNDLE_PATH.replace("/", "\\")
        subprocess.run(
            [
                str(archive),
                "x",
                "-y",
                f"-o{output}",
                str(disk_image),
                prefix + "\\manifest.json",
                prefix + "\\image\\*",
                "-bso0",
                "-bsp0",
            ],
            check=True,
        )
        image_bundle(bundle)
    if output.name == "release-image":
        manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    print(f"Verified Violet {version} guest bundle", flush=True)
    return bundle


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=CACHE)
    parser.add_argument(
        "--refresh",
        action="store_true",
        help="Prepare the latest official release in a separate versioned folder",
    )
    args = parser.parse_args()
    cache = args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    archive = archive_reader(cache)
    qemu = qemu_runtime(cache, archive)
    bundle = release_bundle(cache, archive, args.refresh)
    from prepare_python_runtime import FILENAME, prepare

    runtime = prepare(bundle, cache.parent / "python-runtime" / FILENAME)
    print(f"QEMU: {qemu}\nGuest: {bundle}\nPython runtime: {runtime}\nAll are ready.")


if __name__ == "__main__":
    main()
