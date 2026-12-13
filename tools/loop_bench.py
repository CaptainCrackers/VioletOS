#!/usr/bin/env python3
"""The Open Runtime's serve loop under a browser-shaped load, in QEMU.

Boots the AArch64 image with targets/qemu/bench-apps (VIOLET_OPEN_EXTRA_APPS),
opens "Loop Load" (loadgen: 8 processes, about 90 threads chattering over
socket pairs) from Home, and collects what it prints: round trips between
its processes, the latency of one cheap call from a probe thread, and the
loop's own account of each 10 s window (the `loop` command, meter.rs).

    python3 tools/loop_bench.py [--build] [--label NAME] [--runs N]
    python3 tools/loop_bench.py --moto PORT [--label NAME]

--moto runs the same load on a handset over USB Diagnostics (the phone at
USB port PORT, as `VIOLET_USB_PORT=list build/moto-debug` names it): it
builds loadgen, pushes it into /apps (`moto-package open-push`, until the
next restart), starts it (`open-run`) and reads its lines from the Open
Runtime's log. The loop's own account is there only when the phone's image
was built with VIOLET_LOOP_METER=1.

--build makes the image with the bench app and the loop meter
(VIOLET_LOOP_METER=1) first; to make room for the meter in QEMU's 1 MiB
catalog that image leaves out Camera (VIOLET_CATALOG_SKIP), which QEMU has
no camera for. The result goes to
build/bench/loop-NAME.json, and a summary to standard output. This is a
measurement, not a test: QEMU's timings are the Mac's, not the phone's, so
compare runs with each other, never with the handset.
"""

from pathlib import Path
from tempfile import TemporaryDirectory
import argparse
import json
import os
import re
import statistics
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "targets/qemu"))
import home_grid
import run
import usb_access

APPS = ROOT / "targets/qemu/bench-apps"

SCRIPT = r'''#!/usr/bin/env python3
import mmap, os, re, struct, sys, time
ram = open(sys.argv[1], "r+b")
log = mmap.mmap(ram.fileno(), 0x10000, offset=0x49220000 - 0x40000000)

def text():
    n = struct.unpack_from("<I", log, 4)[0]
    data = bytes(log[8:4096])
    if n <= len(data):
        return data[:n].decode(errors="replace")
    s = n % len(data)
    return (data[s:] + data[:s]).decode(errors="replace")
seen = ""
def everything():
    global seen
    t = text()
    for k in range(min(len(seen), len(t)), 0, -1):
        if seen.endswith(t[:k]):
            seen += t[k:]
            return seen
    seen += t
    return seen
def fail(why):
    print("loop bench failed:", why, "\n--- log ---\n" + everything()[-3000:], file=sys.stderr)
    sys.exit(1)
def until(what, check, timeout=10.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(0.05)
    fail(what)
def touch(x, y):
    os.write(1, bytes([9, x >> 4, y >> 4, ((x & 15) << 4) | (y & 15), 1, 1]))
def release():
    os.write(1, bytes(6))
def tap(x, y, pause=.35):
    touch(x, y); time.sleep(.15); release(); time.sleep(pause)

until("Home", lambda: home_shown() > 0, 120)
time.sleep(3)
open_icon("loadgen")
until("the load started", lambda: "load: start" in everything(), 60)
until("the load finished", lambda: "load: done" in everything(), 240)
lines = [l for l in everything().splitlines() if "load: " in l]
open(os.environ["BENCH_OUT"], "w").write("\n".join(lines) + "\n")
'''


def words(line):
    w = {k: int(v) for k, v in re.findall(r"([a-z_/0-9]+)=(-?\d+)(?:\s|$)", line)}
    top = re.search(r"top=(\S+)", line)
    if top:
        w["top"] = top.group(1)
    return w


def parse(lines):
    """The windows under load (probe, round trips and the loop's account) and the idle reference."""
    out = {"idle": None, "windows": []}
    pending = None
    for line in lines:
        line = line[line.index("load: "):]
        if line.startswith("load: idle loop"):
            out["idle"] = words(line)
        elif line.startswith("load: window t="):
            # The loop's account follows it, on images that keep the meter.
            pending = words(line)
            out["windows"].append(pending)
        elif line.startswith("load: window loop") and pending is not None:
            pending.update({"loop_" + k: v for k, v in words(line).items()})
            pending = None
        elif line.startswith("load: done"):
            out["done"] = words(line)
        elif line.startswith("load: stall"):
            out["stall"] = words(line)
    return out


def moto_once(port):
    """The load on the handset at USB port `port`: its lines from the Open Runtime's log."""
    import time
    env = dict(os.environ, VIOLET_USB_PORT=port)
    tool = str(ROOT / "build/moto-package")
    with TemporaryDirectory() as tmp:
        binary = Path(tmp) / "loadgen"
        import build_initfs
        build_initfs.build_c(APPS / "loadgen", binary, "aarch64")
        # Right after a boot the Open Runtime may not take a push yet: try for a while.
        for attempt in range(10):
            with binary.open("rb") as f:
                pushed = subprocess.run([tool, "open-push=loadgen"], stdin=f, env=env, capture_output=True)
            if pushed.returncode == 0:
                break
            refused = usb_access.refusal(pushed.returncode, pushed.stderr)
            if refused:
                raise SystemExit(refused)
            time.sleep(3)
        else:
            raise SystemExit("the phone did not take the load program (open-push)")
    # A run before this one left its lines in the log: only new ones count.
    old = set(subprocess.run([tool, "open-log"], env=env, capture_output=True, text=True).stdout.splitlines())
    subprocess.run([tool, "open-run=/apps/loadgen"], env=env, check=True, capture_output=True)
    lines, deadline = [], time.monotonic() + 240
    while time.monotonic() < deadline:
        log = subprocess.run([tool, "open-log"], env=env, capture_output=True, text=True).stdout
        for line in log.splitlines():
            if "load: " in line and line not in lines and line not in old:
                lines.append(line)
        if any("load: done" in l for l in lines):
            return parse(lines)
        time.sleep(2)
    raise SystemExit("the load did not finish on the phone: " + "\n".join(lines[-5:]))


def boot_once():
    with TemporaryDirectory() as tmp:
        viewer = Path(tmp) / "input.py"
        result = Path(tmp) / "out.txt"
        original = run.IMAGES["aarch64"]
        viewer.write_text(home_grid.viewer(SCRIPT, (original / "initfs.cpio").read_bytes()))
        viewer.chmod(0o755)
        if "loadgen" not in json.loads(os.environ["HOME_ICONS"]):
            raise SystemExit("the image has no loadgen: run with --build")
        os.environ["BENCH_OUT"] = str(result)
        os.environ["VIOLET_ARCH"] = "aarch64"
        status = run.main(str(viewer))
        if status != 0 or not result.exists():
            raise SystemExit(f"the bench boot failed (viewer status {status})")
        return parse(result.read_text().splitlines())


def summary(runs):
    """Medians over the steady windows of every run: the first warms up and
    is left out, and the last holds the fork (reported apart, `stall`)."""
    ws = [w for r in runs for w in r["windows"][1:-1]] or [w for r in runs for w in r["windows"]]
    keys = ["rtt/s", "rtt_p50_us", "rtt_p99_us", "probe_p50_us", "probe_p99_us", "probe_max_us",
            "loop_events/s", "loop_busy_pct", "loop_serve_us_per_event", "loop_other_us_per_event",
            "loop_wait_us_per_pass", "loop_rechecks_per_pass", "loop_rechecks_per_event", "loop_slowest_pass_us",
            "loop_slowest_event_us", "loop_slowest_poll_us", "loop_reliefs/s", "loop_relief_us_each", "loop_rest_us_per_pass", "loop_pm_per_event_x10", "loop_pm_us_each"]
    return {k: int(statistics.median(w.get(k, 0) for w in ws)) for k in keys}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build", action="store_true", help="build the image with the bench app first")
    ap.add_argument("--label", default="latest")
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--moto", metavar="PORT", help="run on the handset at this USB port instead of QEMU")
    a = ap.parse_args()
    if a.build:
        env = dict(os.environ, VIOLET_OPEN_EXTRA_APPS=str(APPS), VIOLET_LOOP_METER="1",
                   # Room in QEMU's 1 MiB catalog for the meter: QEMU has no camera.
                   VIOLET_CATALOG_SKIP="camera")
        subprocess.run(["make", "qemu-image"], cwd=ROOT, env=env, check=True)
    runs = [moto_once(a.moto) if a.moto else boot_once() for _ in range(a.runs)]
    result = {"label": a.label, "summary": summary(runs), "idle": runs[0]["idle"], "runs": runs}
    # The fork window: the fork itself, the child's end, and the worst the probe and a pass saw.
    stalls = [dict(r.get("stall", {}), probe_max_us=r["windows"][-1]["probe_max_us"], slowest_pass_us=r["windows"][-1].get("loop_slowest_pass_us"),
                   slowest_event_us=r["windows"][-1].get("loop_slowest_event_us"), slowest_event_nr=r["windows"][-1].get("loop_slowest_event_nr"),
                   slowest_poll_us=r["windows"][-1].get("loop_slowest_poll_us"))
              for r in runs if r["windows"]]
    result["stall"] = stalls
    out = ROOT / "build/bench" / f"loop-{a.label}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result, indent=1))
    print(f"loop bench ({a.label}, {a.runs} run(s)): " + " ".join(f"{k}={v}" for k, v in result["summary"].items()))
    for st in result["stall"]:
        print("fork window: " + " ".join(f"{k}={v}" for k, v in st.items()))
    if result["idle"]:
        print("idle: " + " ".join(f"{k}={v}" for k, v in result["idle"].items()))
    for w in runs[-1]["windows"][-1:]:
        print("costliest calls (number:per second:us each): " + str(w.get("loop_top")))
    print(f"written to {out.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
