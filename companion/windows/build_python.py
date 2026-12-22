"""Build a Violet Python script or multi-file app bundle natively on Windows.

Usage: python companion/windows/build_python.py APP_DIRECTORY OUTPUT [--check] [--bundle]
APP_DIRECTORY contains main.py and optional manifest.txt. The output is the
existing VMF1 script format or the VBDL1 bundle format with --bundle.
Use --check only for source you trust: it executes the app against the SDK's
fake phone screen and touch events on this computer.
"""
from __future__ import annotations

import argparse
import ast
import os
from pathlib import Path
import subprocess
import stat
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
from violet_dev import build_vmf1_envelope, pack_vbdl1_bundle, parse_manifest_text  # noqa: E402

MAX_PACKAGE = 8 * 1024 * 1024

CHECK_TAPS = ";".join(f"{x},{y}" for y in (300, 500, 700, 900, 1100, 1300, 1500) for x in (180, 540))


def linked_path(path: Path) -> bool:
    attributes = getattr(path.lstat(), "st_file_attributes", 0)
    return path.is_symlink() or bool(attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def bundle_files(app: Path, entry: bytes, output: Path) -> dict[str, tuple[bytes, int]]:
    files = {"main.py": (entry, 0o755)}
    size = len(entry)
    for directory, dirs, filenames in os.walk(app, followlinks=False):
        parent = Path(directory)
        for name in dirs[:]:
            child = parent / name
            if linked_path(child):
                raise ValueError(f"App directory contains a linked path: {child}")
            if name in {"__pycache__", ".git", ".venv"}:
                dirs.remove(name)
        for name in filenames:
            child = parent / name
            if linked_path(child):
                raise ValueError(f"App directory contains a linked path: {child}")
            relative = child.relative_to(app).as_posix()
            if relative in {"main.py", "manifest.txt"} or child.resolve() == output.resolve() or child.suffix == ".pyc":
                continue
            if not child.is_file():
                raise ValueError(f"App directory contains a non-regular file: {child}")
            size += child.stat().st_size
            # Chunked VBDL1 aligns every nonempty file to 64 KiB. Bound input
            # size and count before allocating the deterministic bundle.
            if size > MAX_PACKAGE or len(files) >= 16_384:
                raise ValueError("Python bundle exceeds the 8 MiB transfer limit")
            content = child.read_bytes()
            if child.suffix == ".py":
                ast.parse(content.decode("utf-8-sig"), filename=relative)
            files[relative] = (content, 0o644)
    if sum((len(data) + 65535) // 65536 * 65536 for data, _ in files.values()) >= MAX_PACKAGE:
        raise ValueError("Python bundle exceeds the 8 MiB transfer limit after alignment")
    return files


def build(app: Path, output: Path, *, check: bool = False, bundle: bool = False) -> Path:
    source_path = app / "main.py"
    manifest = app / "manifest.txt"
    if bundle and (linked_path(source_path) or (manifest.exists() and linked_path(manifest))):
        raise ValueError("Bundle entrypoint and manifest must be regular files")
    source = source_path.read_text(encoding="utf-8-sig")
    if "@VIOLET_APP_BASE_URL@" in source:
        raise ValueError("Replace @VIOLET_APP_BASE_URL@ with the deployed HTTPS route before packaging.")
    ast.parse(source, filename=str(source_path))
    if source.startswith("#!"):
        if source.splitlines()[0] != "#!/bin/python3":
            raise ValueError("Violet Python apps must start with #!/bin/python3.")
    else:
        source = "#!/bin/python3\n" + source
    program = source.encode("utf-8")
    manifest_text = manifest.read_text(encoding="utf-8-sig") if manifest.is_file() else ""
    files = bundle_files(app, program, output) if bundle else {"main.py": (program, 0o755)}
    if bundle:
        canonical = parse_manifest_text(manifest_text, where="manifest.txt").normalized_text if manifest_text else ""
        program = pack_vbdl1_bundle(files, "main.py", canonical)
    elif manifest.is_file():
        program = build_vmf1_envelope(program, manifest_text)
    if len(program) > MAX_PACKAGE:
        raise ValueError("The compiled Violet app exceeds 8 MiB.")
    if check:
        with tempfile.TemporaryDirectory(prefix="violet-app-check-") as folder:
            path = Path(folder)
            for name, (contents, _) in files.items():
                child = path / name
                child.parent.mkdir(parents=True, exist_ok=True)
                child.write_bytes(contents)
            script = path / "main.py"
            env = dict(os.environ, VIOLET_FAKE="1", VIOLET_FAKE_EVENTS=CHECK_TAPS,
                       VIOLET_FAKE_DATA=str(path / "data"), VIOLET_FAKE_SCREEN=str(path / "screen.ppm"),
                       PYTHONPATH=str(ROOT / "apps/lib/python"), PYTHONDONTWRITEBYTECODE="1")
            env.pop("VIOLET_HOST_SESSION", None)
            try:
                subprocess.run([sys.executable, str(script)], cwd=path, env=env, check=True, timeout=8)
            except subprocess.TimeoutExpired as exc:
                raise RuntimeError("The app did not finish its fake-screen check in eight seconds.") from exc
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(program)
    return output


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--check", action="store_true", help="execute trusted app code against the fake Violet SDK")
    parser.add_argument("--bundle", action="store_true", help="include helper modules and assets in a VBDL1 app bundle")
    args = parser.parse_args()
    print(build(args.app, args.output, check=args.check, bundle=args.bundle))


if __name__ == "__main__":
    main()
