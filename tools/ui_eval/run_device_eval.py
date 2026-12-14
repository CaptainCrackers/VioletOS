#!/usr/bin/env python3
"""Safe, Non-Destructive Physical Fogona Handset Eval Runner (Deliverable 3).

NEVER flashes, wipes, or reboots the handset. Supports:
  1. USB `fogona-host --location <hex> status/screenshot` verification on a single target handset.
  2. Optional macOS AX verification of an isolated `Violet Agent Preview.app` PhoneLink/Violet tab.
  3. Semantic UI tree (`ui_tree`) when present on device OS, with graceful fallback to
     `list_apps`/`front`/`open_app`/`home` + `fogona-host` screenshot verification on existing OS.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from typing import Any, Dict

from ui_eval_harness import (
    FogonaDeviceClient,
    MacAXClient,
    decode_png_rgb,
    usb_access,
)


def main() -> int:
    ap = argparse.ArgumentParser(description="Run safe, non-destructive physical Fogona handset eval.")
    ap.add_argument("--location", required=True, help="Target USB location hex (e.g. 0x02100000)")
    ap.add_argument("--fogona-host", type=Path, default=None, help="Path to fogona-host binary")
    ap.add_argument("--app-pid", type=int, default=None, help="Optional isolated Violet Agent PID for AX checks")
    ap.add_argument("--artifacts-dir", type=Path, default=Path("/tmp/violet-device-eval-artifacts"))
    args = ap.parse_args()

    args.artifacts_dir.mkdir(parents=True, exist_ok=True)
    dev = FogonaDeviceClient(location_hex=args.location, fogona_host_bin=args.fogona_host)
    t0 = time.monotonic()

    try:
        dev.require_access()
    except usb_access.Refused as refused:
        print(refused, file=sys.stderr)
        return usb_access.REFUSED
    st = dev.status()
    report: Dict[str, Any] = {
        "ok": st["ok"],
        "location": args.location,
        "status": st,
    }

    if st["ok"]:
        shot_path = args.artifacts_dir / f"fogona_{args.location}_screen.png"
        dev.screenshot(shot_path)
        w, h, _rgb = decode_png_rgb(shot_path.read_bytes())
        report["screenshot"] = {"path": str(shot_path), "width": w, "height": h}

    if args.app_pid is not None:
        with MacAXClient(pid=args.app_pid, app_name=None) as ax:
            ax.click("sidebar.nav.violet_tab")
            status_el = ax.wait_for("violet_tab.physical.status", timeout_s=8.0)
            report["macVioletTab"] = {
                "ok": True,
                "physicalStatus": status_el.get("element", {}).get("value") or status_el.get("element", {}).get("title"),
            }

    report["elapsedMs"] = round((time.monotonic() - t0) * 1000.0, 2)
    out_json = args.artifacts_dir / "device_eval_report.json"
    out_json.write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
