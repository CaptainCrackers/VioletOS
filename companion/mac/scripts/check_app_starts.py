#!/usr/bin/env python3
"""Starts a built Violet Agent once and fails if it does not start.

    check_app_starts.py "/path/to/Violet Agent.app"

Host tests, the typecheck and the Xcode build all pass on an app that ends at launch (a singleton whose start
reaches itself, a missing framework, a bad signature): only starting it shows that. The app is run with
`--app-icon DIR`, which makes the host model and the window's content as every launch does, writes the icon and
quits before anything is started (no servers, no Preview, no window). It runs as a profile of its own in a
temporary folder, so it reads and writes nothing of the owner's, and beside a copy that is already running.

Only the launch decides the result: a crash, a non-zero exit, no icon or a hang fails the build. Clearing up
afterwards never does. What the app started is waited for (it may still be copying its bundled OS workspace into
the temporary folder when it quits), anything left is ended, and the folder's removal is tried again.
"""
from __future__ import annotations

import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PROFILE = "LaunchCheck"


def _others_running(group: int) -> bool:
    """Whether anything the app started is still running (it and its children share one process group)."""
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _settle(app: subprocess.Popen, wait: float) -> None:
    """Waits for what the app started to end by itself, then ends what is left: it is ours, and only ours."""
    def running() -> bool:
        app.poll()  # an app that has ended but was not collected would still count
        return _others_running(app.pid)

    deadline = time.monotonic() + wait
    while running() and time.monotonic() < deadline:
        time.sleep(0.1)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        if not running():
            return
        try:
            os.killpg(app.pid, sig)
        except (ProcessLookupError, PermissionError):
            return
        end = time.monotonic() + 1
        while running() and time.monotonic() < end:
            time.sleep(0.05)


def _remove(folder: Path, tries: int = 20) -> bool:
    """Removes the run's folder. A file that arrives while it is being emptied only means another try."""
    for _ in range(tries):
        shutil.rmtree(folder, ignore_errors=True)
        if not folder.exists():
            return True
        time.sleep(0.25)
    return False


def check(app: Path, timeout: float = 90, settle: float = 20) -> str | None:
    """Why the app did not start, or None. Clearing up afterwards never decides the answer."""
    try:
        with open(app / "Contents/Info.plist", "rb") as fh:
            name = plistlib.load(fh)["CFBundleExecutable"]
    except (OSError, KeyError, plistlib.InvalidFileException) as err:
        return f"{app} has no readable Info.plist ({err})"
    # the app is run from the check's own folder, so a path given from where the build stands is made whole first
    binary = (app / "Contents/MacOS" / name).resolve()
    tmp = Path(tempfile.mkdtemp(prefix="violet-launch-check-"))
    try:
        return _run(binary, tmp, timeout, settle)
    finally:
        if not _remove(tmp):
            print(f"Launch check: could not remove {tmp}; it is safe to delete.", file=sys.stderr)


def _run(binary: Path, tmp: Path, timeout: float, settle: float) -> str | None:
    icons = tmp / "icon"
    env = dict(os.environ,
               VIOLET_AGENT_PROFILE=PROFILE,
               VIOLET_AGENT_SUPPORT_DIR=str(tmp / "support"),
               VIOLET_AGENT_CODEX_HOME=str(tmp / "codex"))
    # Output goes to a file, not a pipe: a child that outlives the app would hold a pipe open and the wait with it.
    with open(tmp / "output.txt", "w+", errors="replace") as output:
        try:
            # A session of its own, so everything the app starts can be waited for and, if need be, ended.
            app = subprocess.Popen([str(binary), "--app-icon", str(icons)], cwd=tmp, env=env,
                                   stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        except OSError as err:
            return f"{binary} could not be run ({err})"
        try:
            status = app.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            _settle(app, 0)
            app.wait()
            return f"{binary} was still running after {timeout:.0f} s"
        # The app may still be copying files (its bundled OS workspace) through a child when it quits.
        _settle(app, settle)
        if status != 0:
            how = f"signal {-status}" if status < 0 else f"status {status}"
            output.seek(0)
            return (f"{binary} ended at launch with {how}; the crash report is in ~/Library/Logs/DiagnosticReports\n"
                    + "\n".join(output.read().splitlines()[-15:]))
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
