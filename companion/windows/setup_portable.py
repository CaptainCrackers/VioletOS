"""Prepare optional emulator and voice dependencies in private environments."""

from __future__ import annotations

import argparse
from pathlib import Path
import subprocess
import sys
import venv

ROOT = Path(__file__).resolve().parent
HOST = ROOT / "target/host-runtime"


def prepare_emulator():
    python = HOST / "Scripts/python.exe"
    if not python.is_file():
        venv.EnvBuilder(with_pip=True).create(HOST)
    subprocess.run(
        [
            str(python),
            "-m",
            "pip",
            "install",
            "-r",
            str(ROOT / "emulator-requirements.txt"),
        ],
        check=True,
    )
    subprocess.run([str(python), "-B", str(ROOT / "prepare_emulator.py")], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emulator", action="store_true")
    parser.add_argument("--voice", action="store_true")
    args = parser.parse_args()
    if sys.version_info[:2] != (3, 12):
        parser.error("Install 64-bit Python 3.12 before preparing the portable package")
    if not (args.emulator or args.voice):
        parser.error("Choose --emulator, --voice, or both")
    if args.emulator:
        prepare_emulator()
    if args.voice:
        subprocess.run(
            [sys.executable, "-B", str(ROOT / "prepare_voice.py")], check=True
        )


if __name__ == "__main__":
    main()
