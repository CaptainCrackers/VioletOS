#!/usr/bin/env python3
"""Starts a built Violet Agent once and fails if it does not start.

    check_app_starts.py "/path/to/Violet Agent.app"

Host tests, the typecheck and the Xcode build all pass on an app that ends at launch (a singleton whose start
reaches itself, a missing framework, a bad signature): only starting it shows that. The app is run with
`--app-icon DIR`, which makes the host model and the window's content as every launch does, writes the icon and
quits before anything is started (no servers, no Preview, no window). It runs as a profile of its own in a
temporary folder, so it reads and writes nothing of the owner's, and beside a copy that is already running.
"""
from __future__ import annotations

import os
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path

PROFILE = "LaunchCheck"


def check(app: Path, timeout: float = 90) -> str | None:
    """Why the app did not start, or None."""
    try:
        with open(app / "Contents/Info.plist", "rb") as fh:
            name = plistlib.load(fh)["CFBundleExecutable"]
    except (OSError, KeyError, plistlib.InvalidFileException) as err:
        return f"{app} has no readable Info.plist ({err})"
    binary = app / "Contents/MacOS" / name
    with tempfile.TemporaryDirectory(prefix="violet-launch-check-") as tmp:
        icons = Path(tmp) / "icon"
        env = dict(os.environ,
                   VIOLET_AGENT_PROFILE=PROFILE,
                   VIOLET_AGENT_SUPPORT_DIR=str(Path(tmp) / "support"),
                   VIOLET_AGENT_CODEX_HOME=str(Path(tmp) / "codex"))
        try:
            ran = subprocess.run([str(binary), "--app-icon", str(icons)], cwd=tmp, env=env, timeout=timeout,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
        except subprocess.TimeoutExpired:
            return f"{binary} was still running after {timeout:.0f} s"
        except OSError as err:
            return f"{binary} could not be run ({err})"
        if ran.returncode != 0:
            how = f"signal {-ran.returncode}" if ran.returncode < 0 else f"status {ran.returncode}"
            return (f"{binary} ended at launch with {how}; the crash report is in ~/Library/Logs/DiagnosticReports\n"
                    + "\n".join(ran.stdout.splitlines()[-15:]))
        if not icons.is_dir() or not any(icons.iterdir()):
            return f"{binary} quit without writing its icon, so it did not reach the end of its launch"
    return None


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    if os.environ.get("VIOLET_SKIP_LAUNCH_CHECK") == "1":
        print("Launch check skipped (VIOLET_SKIP_LAUNCH_CHECK=1): nothing shows that this app starts.")
        return 0
    problem = check(Path(argv[1]))
    if problem:
        print(f"ERROR: the built app does not start: {problem}", file=sys.stderr)
        return 1
    print(f"Launch check: {argv[1]} starts.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
