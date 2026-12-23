"""Headless, isolated smoke testing of the published VioletOS guest on Windows."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import uuid

from emulator import Emulator, StudioPreferencesRefused, apply_studio_preferences, bind_profile, resolve_launch
from emulator_smoke import run_apps
from windows_qemu import StateLock


@contextmanager
def fresh_guest(qemu, bundle, state, identity):
    with StateLock(state):
        bind_profile(state, identity)
        for attempt in range(2):
            guest = Emulator(qemu, bundle, state)
            try:
                guest.wait_frame()
                try:
                    apply_studio_preferences(guest, timeout=10 if attempt == 0 else 120)
                except (StudioPreferencesRefused, TimeoutError):
                    if attempt == 0:
                        continue
                    raise
                yield guest
                return
            finally:
                guest.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", type=Path)
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--apps", nargs="*", help="Select installed app identifiers; default tests all except Home")
    parser.add_argument("--dwell", type=float, default=2)
    args = parser.parse_args()
    if not .5 <= args.dwell <= 30:
        parser.error("--dwell must be between 0.5 and 30 seconds")
    output = args.output.absolute() / ("smoke-" + uuid.uuid4().hex[:12])
    output.mkdir(parents=True)
    args.state = output / "profile"
    qemu, bundle, state, identity = resolve_launch(args)
    print(f"Smoke artifacts: {output}", flush=True)
    try:
        with fresh_guest(qemu, bundle, state, identity) as guest:
            results = run_apps(guest, output, args.apps, args.dwell)
        failed = sum(result["status"] != "passed" for result in results)
        summary = {"tested": len(results), "failed": failed, "status": "failed" if failed else "passed"}
    except (OSError, RuntimeError, ValueError, TimeoutError) as error:
        summary = {"status": "failed", "error_type": type(error).__name__, "error": str(error)[:256]}
        failed = 1
    (output / "summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(json.dumps(summary), flush=True)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
