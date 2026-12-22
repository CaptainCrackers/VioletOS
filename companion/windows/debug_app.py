"""Iteratively repair an app on an isolated VioletOS guest using local inference."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import struct
import time
from types import SimpleNamespace

from generate_app import ensure_entrypoint, package_source, repair

CACHE = Path(__file__).resolve().parent / "target/emulator-cache"
LOG_ADDR = 0x49220000
LOG_SIZE = 4096


def guest_log_since(guest, cursor: int) -> tuple[int, str]:
    ring = guest.ram.read(LOG_ADDR, LOG_SIZE)
    count = struct.unpack_from("<I", ring, 4)[0]
    data = ring[8:]
    length = min((count - cursor) & 0xffffffff, len(data))
    end = count % len(data)
    start = (end - length) % len(data)
    ordered = data[start:] + data[:start]
    return count, ordered[:length].decode(errors="replace")


def screen_distance(before, after) -> float:
    from PIL import ImageChops, ImageStat
    difference = ImageChops.difference(before.resize((72, 160)), after.resize((72, 160)))
    return sum(ImageStat.Stat(difference).mean) / 3

def observe(guest, cursor: int, baseline, duration: float = 45) -> tuple[str | None, str]:
    """Exercise the launched guest and return fresh Python error text, if present."""
    deadline = time.monotonic() + duration
    observed = ""
    touched = False
    displayed = False
    while time.monotonic() < deadline:
        if guest.process.poll() is not None:
            raise RuntimeError("Guest stopped during app testing")
        cursor, fresh = guest_log_since(guest, cursor)
        observed = (observed + fresh)[-8192:]
        _, frame = guest.frame()
        displayed = screen_distance(baseline, frame) > 8
        if displayed and not touched and time.monotonic() > deadline - duration / 2:
            guest.touch(360, 800, True)
            time.sleep(0.15)
            guest.touch(0, 0, False)
            touched = True
        if diagnostic_from_log(observed) is not None:
            time.sleep(0.6)
            cursor, fresh = guest_log_since(guest, cursor)
            observed = (observed + fresh)[-8192:]
            break
        time.sleep(0.2)
    diagnostic = diagnostic_from_log(observed)
    if diagnostic is None and not displayed:
        diagnostic = "The app did not remain visibly open after launch. Ensure the entry point runs and the interactive loop stays active."
    return diagnostic, observed


def diagnostic_from_log(observed: str) -> str | None:
    # Only fresh Python tracebacks or explicit common Python error classes
    # are eligible for repair. Never forward unrelated historical guest logs.
    index = observed.rfind("Traceback (most recent call last)")
    if index >= 0:
        return observed[index:][-4096:]
    for line in observed.splitlines():
        if any(marker in line for marker in ("NameError:", "TypeError:", "AttributeError:", "ValueError:", "RuntimeError:", "SyntaxError:", "ImportError:", "ModuleNotFoundError:", "IndexError:", "ZeroDivisionError:")):
            return line[-4096:]
    pids = re.findall(r"started /bin/python3 as pid (\d+)", observed)
    for pid in pids:
        match = re.search(rf"[^\n]*\(pid {pid}\) exited with status [^\n]*", observed)
        if match:
            return "The interactive Python app exited instead of remaining open: " + match.group(0)
    return None


def debug(guest, cli: Path, state: Path, source: str, model: str, output: Path, attempts: int) -> Path:
    from emulator import companion_command

    output.mkdir(parents=True, exist_ok=False)
    for index in range(attempts + 1):
        package = output / f"attempt-{index}.vbdl"
        try:
            source = ensure_entrypoint(source)
            package_source(source, package)
        except SyntaxError as error:
            diagnostic = f"SyntaxError on line {error.lineno}: {error.msg}"
        else:
            name = f"debugapp{index}"
            print(companion_command(cli, state, "install", name, f"Debug attempt {index}", str(package), timeout=120), flush=True)
            _, baseline = guest.frame()
            cursor, _ = guest_log_since(guest, 0)
            print(companion_command(cli, state, "open", name, timeout=100), flush=True)
            diagnostic, observed = observe(guest, cursor, baseline)
            (output / f"attempt-{index}.guest.log").write_text(observed, encoding="utf-8")
            _, frame = guest.frame()
            frame.save(output / f"attempt-{index}.png")
            if diagnostic is None:
                print(f"Attempt {index}: no Python traceback observed during startup and touch.", flush=True)
                return package
        (output / f"attempt-{index}.error.txt").write_text(diagnostic, encoding="utf-8")
        print(f"Attempt {index}: {diagnostic[-600:]}", flush=True)
        if index == attempts:
            raise RuntimeError("App still failed after the configured repair attempts")
        source = repair(model, source, diagnostic)
    raise RuntimeError("App debugging did not complete")


def main():
    from emulator import LocalRelay, StateLock, companion_command, provision

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Python main.py to debug")
    parser.add_argument("output", type=Path, help="New directory for packages, frames and diagnostics")
    parser.add_argument("--model", required=True)
    parser.add_argument("--attempts", type=int, choices=range(1, 4), default=2)
    parser.add_argument("--state", type=Path, default=CACHE.parent / "agent-debug-state")
    parser.add_argument("--cli", type=Path, default=CACHE.parent / "release/violet-windows-companion.exe")
    args = parser.parse_args()
    args.state = args.state.resolve()
    args.state.mkdir(parents=True, exist_ok=True)
    if args.output.exists():
        parser.error("Choose a new output directory")
    source = args.source.read_text(encoding="utf-8-sig")
    config = SimpleNamespace(state=args.state, qemu=CACHE / "qemu/qemu-system-aarch64.exe", bundle=CACHE / "release-image/Violet Agent/Violet Agent.app/Contents/Resources/Emulator")
    with StateLock(args.state), LocalRelay(args.state) as relay:
        guest = provision(args.cli.resolve(), config, relay)
        try:
            guest.wait_frame()
            print(companion_command(args.cli.resolve(), args.state, "apps", timeout=100), flush=True)
            print(debug(guest, args.cli.resolve(), args.state, source, args.model, args.output.resolve(), args.attempts))
        finally:
            guest.close()


if __name__ == "__main__":
    main()
