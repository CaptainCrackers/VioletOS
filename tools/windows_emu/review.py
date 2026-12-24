"""Exercise the Windows host and boot the official guest in a disposable profile."""
import argparse
import json
from pathlib import Path
import platform
import struct
import subprocess
import sys
import tempfile
import venv

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def run(python, *args):
    print(">", *map(str, args), flush=True)
    subprocess.run([str(python), "-B", *map(str, args)], cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host-only", action="store_true", help="Skip guest downloads and QEMU boot")
    parser.add_argument("--check-frame", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.check_frame:
        from PIL import Image
        from emulator import WIDTH, HEIGHT
        with Image.open(args.check_frame) as image:
            image.load()
            if image.size != (WIDTH, HEIGHT) or not any(a != b for a, b in image.convert("RGB").getextrema()):
                parser.error("Expected a non-uniform guest screenshot at native resolution")
        return 0
    if sys.platform != "win32" or struct.calcsize("P") != 8 or platform.machine().lower() not in ("amd64", "x86_64"):
        parser.error("Use 64-bit Python on Windows x64")
    if sys.version_info < (3, 12):
        parser.error("Use Python 3.12 or newer")
    target = HERE / "target"
    target.mkdir(exist_ok=True)
    artifacts = Path(tempfile.mkdtemp(prefix="review-", dir=target))
    print(f"Review results: {artifacts}", flush=True)
    report = {"python": platform.python_version(), "windows": platform.version(), "status": "failed"}
    report["step"] = "revision lookup"
    try:
        revision = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True, check=True)
        report["commit"] = revision.stdout.strip()
        report["dirty"] = bool(subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT).strip())
        print("Testing", report["commit"], "(modified)" if report["dirty"] else "(clean)", flush=True)
        with tempfile.TemporaryDirectory(prefix="violet-review-") as scratch:
            work = Path(scratch)
            report["step"] = "dependencies"
            venv.create(work / "venv", with_pip=True)
            python = work / "venv/Scripts/python.exe"
            run(python, "-m", "pip", "install", "--only-binary=:all:", "--disable-pip-version-check",
                "-r", HERE / "emulator-requirements.txt")
            report["step"] = "host tests"
            for script in ("tools/test_net_relay.py", "tools/test_emulator_push.py", "tools/windows_emu/test_windows_qemu.py"):
                run(python, script)
            if not args.host_only:
                report["step"] = "prepare"
                run(python, HERE / "prepare_emulator.py")
                report["step"] = "guest boot"
                screenshot = artifacts / "guest.png"
                run(python, HERE / "emulator.py", "--state", work / "state", "--screenshot", screenshot)
                run(python, __file__, "--check-frame", screenshot)
        report["status"] = "passed"
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Review failed during {report.get('step', 'revision lookup')}: {error}", file=sys.stderr)
    finally:
        (artifacts / "result.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        print(json.dumps(report), flush=True)
    return int(report["status"] != "passed")


if __name__ == "__main__":
    sys.exit(main())
