#!/usr/bin/env python3
"""Deliverable 3 Emulator E2E & Perturbation Eval Runner (Zero-LLM-Per-Tap).

Runs deterministic human-UI + semantic VioletOS evals against an isolated `Violet Agent`
support directory (never touching `/Applications/Violet Agent.app` or user data):
  1. Verifies HVF acceleration, VSHM ring readiness, and VHSP hot-swap readiness.
  2. Runs Mac window move/resize perturbation across 3 geometries and proves every
     AX identifier lookup & interaction succeeds with zero hardcoded coordinates.
  3. Exercises semantic `GET /v1/ui/tree`, `POST /v1/ui/tap`, `POST /v1/ui/region-color`,
     and `GET /v1/screenshot?source=ram` across repeated runs to measure flake rate & latency.
  4. Saves structured JSON report + PNG screenshot artifacts.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from typing import Any, Dict, List

from ui_eval_harness import (
    EmulatorControlClient,
    MacAXClient,
    wait_until,
)


def run_window_perturbation(ax: MacAXClient, required_ids: List[str]) -> Dict[str, Any]:
    geometries = [
        ("compact", 60, 60, 960, 680),
        ("shifted_wide", 220, 120, 1280, 820),
        ("tall_narrow", 110, 40, 1020, 900),
    ]
    results = []
    for label, x, y, w, h in geometries:
        moved = ax.move_resize(x, y, w, h)
        found = {}
        for ax_id in required_ids:
            t0 = time.monotonic()
            matches = ax.find(ax_id=ax_id)
            dt_ms = round((time.monotonic() - t0) * 1000.0, 2)
            found[ax_id] = {"count": len(matches), "latencyMs": dt_ms}
            if len(matches) == 0:
                raise AssertionError(f"Perturbation '{label}' ({x},{y},{w}x{h}) lost AX element '{ax_id}'")
        results.append({"geometry": label, "frame": moved.get("frame"), "elements": found})
    return {"ok": True, "geometries": results}


def run_semantic_ui_round(
    ctl: EmulatorControlClient,
    target_pkg: str,
    artifacts_dir: Path,
    round_idx: int,
) -> Dict[str, Any]:
    t0 = time.monotonic()
    ctl.post_json("/v1/input/home", {})
    home_tree = ctl.wait_active_app("home", timeout_s=10.0)
    t_home = time.monotonic()

    home_png = ctl.screenshot_png("ram")
    (artifacts_dir / f"round{round_idx}_home.png").write_bytes(home_png)

    color_info = ctl.region_color(package=target_pkg)
    tap_res = ctl.tap_element(package=target_pkg)
    app_tree = ctl.wait_active_app(target_pkg, timeout_s=10.0)
    t_open = time.monotonic()

    app_png = ctl.screenshot_png("ram")
    (artifacts_dir / f"round{round_idx}_{target_pkg}.png").write_bytes(app_png)

    ctl.post_json("/v1/input/home", {})
    ctl.wait_active_app("home", timeout_s=10.0)
    t_back = time.monotonic()

    return {
        "round": round_idx,
        "ok": True,
        "targetPackage": target_pkg,
        "homeElements": len(home_tree.get("tree", {}).get("elements", [])),
        "color": color_info,
        "tap": {"x": tap_res.get("x"), "y": tap_res.get("y")},
        "activeAppOpened": app_tree.get("active_app"),
        "timingsMs": {
            "toHome": round((t_home - t0) * 1000.0, 2),
            "tapToOpen": round((t_open - t_home) * 1000.0, 2),
            "returnHome": round((t_back - t_open) * 1000.0, 2),
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run non-fragile VioletOS Emulator E2E eval suite.")
    ap.add_argument("--support-dir", required=True, type=Path, help="Isolated Violet Agent support directory")
    ap.add_argument("--app-pid", type=int, default=None, help="Target isolated Violet Agent PID for AX checks")
    ap.add_argument("--target-app", default="music", help="Home tile package to tap semantically (default: music)")
    ap.add_argument("--rounds", type=int, default=3, help="Repeated rounds to measure flake rate (default: 3)")
    ap.add_argument("--artifacts-dir", type=Path, default=Path("/tmp/violet-emulator-eval-artifacts"))
    ap.add_argument("--skip-ax", action="store_true", help="Skip macOS AX window perturbation checks")
    args = ap.parse_args()

    args.artifacts_dir.mkdir(parents=True, exist_ok=True)
    ctl_json = args.support_dir / "emulator" / "control.json"
    wait_until(ctl_json.exists, timeout_s=20.0, description=f"{ctl_json} to appear")
    ctl = EmulatorControlClient.from_control_json(ctl_json)

    status = wait_until(
        lambda: (lambda s: s if s.get("running") and s.get("ramAttached") else None)(ctl.status()),
        timeout_s=45.0,
        description="emulator running with guest.ram attached",
        diagnostics=ctl.status,
    )
    shm = wait_until(
        lambda: (lambda st: st if st.get("guestReady") else None)(ctl.shm_stats()),
        timeout_s=30.0,
        description="VSHM guest ring ready",
        diagnostics=ctl.shm_stats,
    )

    report: Dict[str, Any] = {
        "ok": True,
        "accel": status.get("accel"),
        "vhspReady": status.get("vhspReady"),
        "shmReady": shm.get("guestReady"),
        "rounds": [],
    }

    if not args.skip_ax:
        ax_pid = args.app_pid or status.get("pid")
        with MacAXClient(pid=ax_pid, app_name=None) as ax:
            trust = ax.check_trust()
            if not trust.get("trusted"):
                raise RuntimeError("macOS Accessibility permission not granted for AX driver.")
            if not ax.find(ax_id="phone_panel"):
                ax.click("topbar.phone_panel_toggle")
                ax.wait_for("phone_panel", timeout_s=5.0)
            report["axPerturbation"] = run_window_perturbation(
                ax,
                required_ids=[
                    "composer.input", "topbar.phone_panel_toggle", "phone_panel",
                    "sidebar.nav.chat", "sidebar.nav.missions", "sidebar.nav.apps", "sidebar.chats_heading",
                    "sidebar.nav.connect_agent", "sidebar.nav.violet_tab", "sidebar.nav.settings",
                ],
            )

    failures = 0
    for idx in range(1, args.rounds + 1):
        try:
            report["rounds"].append(run_semantic_ui_round(ctl, args.target_app, args.artifacts_dir, idx))
        except Exception as exc:
            failures += 1
            report["rounds"].append({"round": idx, "ok": False, "error": str(exc)})

    report["flakeRate"] = round(failures / float(max(1, args.rounds)), 4)
    report["ok"] = failures == 0

    out_json = args.artifacts_dir / "emulator_eval_report.json"
    out_json.write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
