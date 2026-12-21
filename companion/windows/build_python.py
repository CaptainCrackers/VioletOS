"""Build a single-file Violet Python app natively on Windows.

Usage: python companion/windows/build_python.py APP_DIRECTORY OUTPUT [--check]
APP_DIRECTORY contains main.py and optional manifest.txt. The output is the
same installable VMF1 format used by the existing Violet app developer tools.
Use --check only for source you trust: it executes the app against the SDK's
fake phone screen and touch events on this computer.
"""
from __future__ import annotations

import argparse
import ast
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools"))
from violet_dev import build_vmf1_envelope  # noqa: E402

CHECK_TAPS = ";".join(f"{x},{y}" for y in (300, 500, 700, 900, 1100, 1300, 1500) for x in (180, 540))


def build(app: Path, output: Path, *, check: bool = False) -> Path:
    source_path = app / "main.py"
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
    manifest = app / "manifest.txt"
    if manifest.is_file():
        program = build_vmf1_envelope(program, manifest.read_text(encoding="utf-8-sig"))
    if len(program) > 8 * 1024 * 1024:
        raise ValueError("The compiled Violet app exceeds 8 MiB.")
    if check:
        with tempfile.TemporaryDirectory(prefix="violet-app-check-") as folder:
            path = Path(folder)
            script = path / "main.py"
            script.write_text(source, encoding="utf-8")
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
    args = parser.parse_args()
    print(build(args.app, args.output, check=args.check))


if __name__ == "__main__":
    main()
