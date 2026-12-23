"""Build a clean, portable Windows companion ZIP from the tested source tree."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tomllib
from zipfile import ZIP_DEFLATED, ZipFile

ROOT = Path(__file__).resolve().parents[2]
WINDOWS = ROOT / "companion/windows"
FILES = (
    "LICENSE",
    "companion/windows/README.md",
    "companion/windows/docs/emulator-chat.png",
    "companion/windows/Cargo.lock",
    "companion/windows/build_python.py",
    "companion/windows/build_native.py",
    "companion/windows/generate_app.py",
    "companion/windows/debug_app.py",
    "companion/windows/update_windows.py",
    "companion/windows/prepare_native.py",
    "tools/elf_check.py",
    "tools/relro_seal.rs",
    "companion/windows/emulator.py",
    "companion/windows/embedded_emulator.py",
    "companion/windows/emulator_audio.py",
    "companion/windows/emulator_keyboard.py",
    "companion/windows/emulator-requirements.txt",
    "companion/windows/prepare_emulator.py",
    "companion/windows/prepare_python_runtime.py",
    "companion/windows/prepare_voice.py",
    "companion/windows/setup_portable.py",
    "companion/windows/tests/guest_app/main.py",
    "companion/windows/tests/guest_bundle/main.py",
    "companion/windows/tests/guest_bundle/palette.py",
    "companion/windows/tests/guest_bundle/color.txt",
    "companion/windows/tests/app_model_guest/main.py",
    "companion/windows/tests/app_model_guest/manifest.txt",
    "companion/windows/voice_worker.py",
    "companion/windows/pc_audio.py",
    "companion/windows/voice-requirements.txt",
    "companion/windows/windows_qemu.py",
    "companion/windows/target/release/violet-desktop.exe",
    "companion/windows/target/release/violet-windows-companion.exe",
    "tools/chariot-relay/relay.py",
    "tools/emulator_push.py",
    "tools/net_relay.py",
    "tools/root_key.py",
    "tools/violet_dev.py",
    "tools/usb_access.py",
    "apps/lib/python/violet.py",
)

LAUNCHERS = {
    "Violet Agent.cmd": '@echo off\r\nwhere py >nul 2>nul\r\nif errorlevel 1 goto fallback\r\npy -3.12 -B "%~dp0companion\\windows\\update_windows.py"\r\nif not errorlevel 1 exit /b 0\r\n:fallback\r\nstart "" "%~dp0companion\\windows\\target\\release\\violet-desktop.exe"\r\n',
    "Setup Emulator.cmd": '@echo off\r\npy -3.12 "%~dp0companion\\windows\\update_windows.py" --setup emulator\r\nif errorlevel 1 pause\r\n',
    "Setup Native Builds.cmd": '@echo off\r\npy -3.12 "%~dp0companion\\windows\\update_windows.py" --setup native\r\nif errorlevel 1 pause\r\n',
    "Setup Local Voice.cmd": '@echo off\r\npy -3.12 "%~dp0companion\\windows\\update_windows.py" --setup voice\r\nif errorlevel 1 pause\r\n',
}

QUICKSTART = """# Violet Agent for Windows — community alpha

Extract this entire ZIP to a folder you own, then double-click **Violet Agent.cmd**.
No Rust compiler is required. This is an unsigned development build. The physical
handset workflow is awaiting wider acceptance testing.

For the optional emulator and local voice, install 64-bit Python 3.12 with the
Python Launcher for Windows (`py`). Run **Setup Emulator.cmd** to prepare a
private Python environment and download the verified official guest and QEMU.
Run **Setup Local Voice.cmd** to prepare the offline speech models. Setup may
be repeated to repair missing dependencies. The desktop app can then launch the
emulator. The AI provider still needs to be configured (for example, Ollama).

The ZIP contains no personal profile, credentials, guest disk, model or cached
third-party binaries. Your paired phone and conversation history live in the
current Windows user's LocalAppData. See companion/windows/README.md for details.
"""


def run_cargo(*args):
    return subprocess.run(
        ["cargo", *args, "--manifest-path", str(WINDOWS / "Cargo.toml")],
        cwd=ROOT,
        check=True,
        capture_output=args[0] == "metadata",
        text=True,
    )


def dependency_notices(archive):
    # Include the license and notice files of resolved crates. No dependency
    # source files or build caches are copied to the package.
    metadata = json.loads(
        run_cargo(
            "metadata",
            "--locked",
            "--format-version",
            "1",
            "--features",
            "desktop",
            "--filter-platform",
            "x86_64-pc-windows-msvc",
        ).stdout
    )
    lines = []
    for package in sorted(
        metadata["packages"], key=lambda item: (item["name"], item["version"])
    ):
        label = f"{package['name']}-{package['version']}"
        lines.append(
            f"{label}: {package.get('license') or 'See included license files'}"
        )
        directory = Path(package["manifest_path"]).parent
        licenses = {
            p
            for p in directory.iterdir()
            if p.is_file()
            and p.name.upper().startswith(("LICENSE", "COPYING", "NOTICE"))
        }
        if package.get("license_file"):
            licenses.add(directory / package["license_file"])
        for path in sorted(licenses):
            if path.is_file():
                archive.writestr(f"third-party-licenses/{label}/{path.name}", path.read_bytes())
    archive.writestr("third-party-licenses/INDEX.txt", "\n".join(lines) + "\n")


def package(destination):
    destination = destination.resolve()
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_suffix(".partial")
    try:
        with ZipFile(
            temporary, "w", compression=ZIP_DEFLATED, compresslevel=6
        ) as archive:
            for name in FILES:
                archive.write(ROOT / name, name)
            for name, contents in LAUNCHERS.items():
                archive.writestr(name, contents)
            archive.writestr("START HERE.md", QUICKSTART)
            version = tomllib.loads((WINDOWS / "Cargo.toml").read_text(encoding="utf-8"))["package"]["version"]
            archive.writestr("windows-release.json", json.dumps({"schema": 1, "repository": "CaptainCrackers/VioletOS", "version": version}))
            dependency_notices(archive)
        with ZipFile(temporary) as archive:
            invalid = archive.testzip()
            if invalid:
                raise ValueError(f"Packaged file failed integrity check: {invalid}")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)
    with destination.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    destination.with_suffix(".zip.sha256").write_text(
        f"{digest}  {destination.name}\n", encoding="ascii"
    )
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output",
        type=Path,
        default=WINDOWS / "target/distributions/violet-agent-windows-x64.zip",
    )
    args = parser.parse_args()
    if args.output.suffix.lower() != ".zip":
        parser.error("Output must be a ZIP file")
    run_cargo(
        "build",
        "--release",
        "--locked",
        "--features",
        "desktop",
        "--bins",
        "--target-dir",
        str(WINDOWS / "target"),
    )
    for name in FILES:
        if name.endswith(".exe"):
            with (ROOT / name).open("rb") as binary:
                if binary.read(2) != b"MZ":
                    raise ValueError(f"Not a Windows executable: {name}")
                binary.seek(60)
                binary.seek(struct.unpack("<I", binary.read(4))[0])
                if binary.read(6) != b"PE\x00\x00\x64\x86":
                    raise ValueError(f"Expected an x64 Windows executable: {name}")
    print(package(args.output))


if __name__ == "__main__":
    main()
