#!/usr/bin/env python3
"""Self-check & perturbation proof for the Non-Fragile Human-UI Eval Harness.

Safe & read-only with respect to all running apps and devices:
1. With `--live-ax` only: compiles `violet_ax_driver.swift` with `swiftc -O` and verifies AX trust + daemon latency.
2. Tests pure-Python PNG decode + HSV tile color classification under tile reordering,
   scroll offset, rounded corners, dark label text, icon artwork, and 2x PhoneLink downsampling.
3. Tests state-driven `wait_until` (zero `sleep(N)`) and timeout diagnostics.
4. Tests `EmulatorControlClient` bearer auth + `/v1/ui/tree` + `/v1/ui/tap` + `/v1/ui/region-color`
   against a local mock Unix domain socket server.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import socket
import sys
import tempfile
import threading
import time
from pathlib import Path

from ui_eval_harness import (
    EmulatorControlClient,
    MacAXClient,
    WaitTimeoutError,
    assert_tile_color,
    encode_png_rgb,
    wait_until,
    press_confirmation,
    press_phone_panel_menu_item,
)


def make_synthetic_home_png(
    tiles: list[tuple[str, tuple[int, int, int, int], tuple[int, int, int]]],
    width: int = 720,
    height: int = 1600,
) -> bytes:
    buf = bytearray([24, 24, 28] * (width * height))
    for _pkg, (rx, ry, rw, rh), (cr, cg, cb) in tiles:
        for y in range(max(0, ry), min(height, ry + rh)):
            row_off = y * width * 3
            for x in range(max(0, rx), min(width, rx + rw)):
                dx = min(x - rx, (rx + rw - 1) - x)
                dy = min(y - ry, (ry + rh - 1) - y)
                if dx < 14 and dy < 14 and (14 - dx) ** 2 + (14 - dy) ** 2 > 14 ** 2:
                    continue
                in_label = (rx + 24 <= x <= rx + min(rw - 24, 150)) and (ry + 22 <= y <= ry + 48)
                in_icon = (rx + 24 <= x <= rx + 72) and (ry + rh - 72 <= y <= ry + rh - 24)
                off = row_off + x * 3
                if in_label or in_icon:
                    buf[off], buf[off + 1], buf[off + 2] = 20, 40, 75
                else:
                    buf[off], buf[off + 1], buf[off + 2] = cr, cg, cb
    return encode_png_rgb(width, height, bytes(buf))


def test_color_and_layout_perturbation() -> None:
    tiles_a = [
        ("music", (24, 140, 328, 328), (247, 217, 76)),
        ("settings", (368, 140, 328, 328), (110, 165, 245)),
    ]
    png_a = make_synthetic_home_png(tiles_a)
    res_a = assert_tile_color(png_a, tiles_a[0][1], target_hue="yellow")
    assert res_a.dominant_bucket == "yellow" and res_a.dominant_fraction >= 0.75

    # Perturbation: extra installed apps + reordered + scrolled; music moved to bottom-right
    tiles_b = [
        ("custom1", (24, 100, 672, 320), (120, 210, 140)),
        ("settings", (24, 436, 328, 328), (110, 165, 245)),
        ("music", (368, 920, 328, 328), (247, 217, 76)),
    ]
    png_b = make_synthetic_home_png(tiles_b)
    assert_tile_color(png_b, tiles_b[2][1], target_hue="yellow")
    assert_tile_color(png_b, tiles_b[0][1], target_hue="green")
    assert_tile_color(png_b, tiles_b[1][1], target_hue="blue")

    # Perturbation: 2x downsampled PhoneLink PNG (360x800) with 720x1600 semantic rects
    png_half = make_synthetic_home_png(
        [("music", (184, 460, 164, 164), (247, 217, 76))],
        width=360,
        height=800,
    )
    res_half = assert_tile_color(png_half, (368, 920, 328, 328), target_hue="yellow", display_size=(720, 1600))
    assert res_half.dominant_bucket == "yellow"

    try:
        assert_tile_color(png_a, tiles_a[0][1], target_hue="blue")
        raise RuntimeError("Expected AssertionError for wrong hue")
    except AssertionError:
        pass
    print(f"[PASS] Color & layout perturbation checks (full={res_a.dominant_fraction:.1%}, 2x={res_half.dominant_fraction:.1%})")


def test_wait_until() -> None:
    calls = 0

    def flip() -> bool:
        nonlocal calls
        calls += 1
        return calls >= 3

    assert wait_until(flip, timeout_s=2.0, poll_interval_s=0.01, description="counter>=3") is True
    try:
        wait_until(lambda: False, timeout_s=0.06, poll_interval_s=0.02, description="impossible", diagnostics=lambda: {"state": "idle"})
        raise RuntimeError("Expected WaitTimeoutError")
    except WaitTimeoutError as err:
        assert "diagnostics=" in str(err)
    print("[PASS] State-driven wait_until & diagnostics")


def test_mock_uds_control_client() -> None:
    token = "test-secret-token-123"
    with tempfile.TemporaryDirectory(prefix="violet-ui-eval-") as tmp:
        sock_path = os.path.join(tmp, "ctl.sock")
        ctl_json = Path(tmp) / "control.json"
        ctl_json.write_text(json.dumps({"socketPath": sock_path, "authToken": token}), encoding="utf-8")

        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(sock_path)
        srv.listen(4)
        stop_evt = threading.Event()
        seen_auth: list[str] = []

        def serve() -> None:
            srv.settimeout(0.2)
            while not stop_evt.is_set():
                try:
                    conn, _ = srv.accept()
                except socket.timeout:
                    continue
                with conn:
                    raw = conn.recv(65536).decode("utf-8", errors="replace")
                    head, _, body = raw.partition("\r\n\r\n")
                    lines = head.split("\r\n")
                    req_line = lines[0].split(" ")
                    method, path = req_line[0], req_line[1]
                    auth = ""
                    for ln in lines[1:]:
                        if ln.lower().startswith("authorization:"):
                            auth = ln.split(":", 1)[1].strip()
                    seen_auth.append(auth)
                    if auth != f"Bearer {token}":
                        resp_obj = {"ok": False, "error": "unauthorized"}
                        code = "401 Unauthorized"
                    elif method == "GET" and path == "/v1/ui/tree":
                        resp_obj = {
                            "ok": True,
                            "schema": "violet.ui_tree.v1",
                            "active_app": "home",
                            "locked": False,
                            "tree": {
                                "elements": [
                                    {"id": "tile.music", "package": "music", "label": "Music", "rect": [24, 140, 328, 328], "visible": True}
                                ]
                            },
                        }
                        code = "200 OK"
                    elif method == "POST" and path == "/v1/ui/tap":
                        req_obj = json.loads(body)
                        resp_obj = {"ok": True, "x": 188, "y": 304, "package": req_obj.get("package")}
                        code = "200 OK"
                    elif method == "POST" and path == "/v1/ui/region-color":
                        resp_obj = {"ok": True, "dominantHue": "yellow", "dominantFraction": 0.96, "medianHex": "#F7D94C"}
                        code = "200 OK"
                    else:
                        resp_obj = {"ok": False, "error": "not_found"}
                        code = "404 Not Found"
                    enc = json.dumps(resp_obj).encode("utf-8")
                    conn.sendall(
                        f"HTTP/1.1 {code}\r\nContent-Type: application/json\r\nContent-Length: {len(enc)}\r\nConnection: close\r\n\r\n".encode("utf-8")
                        + enc
                    )

        t = threading.Thread(target=serve, daemon=True)
        t.start()
        try:
            client = EmulatorControlClient.from_control_json(ctl_json)
            tree = client.ui_tree()
            assert tree["active_app"] == "home"
            tap = client.tap_element(package="music")
            assert tap["ok"] is True and tap["x"] == 188
            col = client.region_color(package="music")
            assert col["dominantHue"] == "yellow"
            assert all(a == f"Bearer {token}" for a in seen_auth)
        finally:
            stop_evt.set()
            t.join(timeout=2.0)
            srv.close()
    print("[PASS] Mock UDS EmulatorControlClient auth + /v1/ui/{tree,tap,region-color}")


def test_panel_actions_without_live_ui() -> None:
    """Exercise menu/confirmation and individual review routing with an in-memory AX fake."""
    from types import SimpleNamespace
    from run_overnight_soak import _wait_promotion_send_ready, _send_reviewed_promotion, _remove_active_promotions

    class FakeAX:
        def __init__(self, store=None):
            self.calls = []
            self.review_open = False
            self.store = store
            self.removing = None

        def find(self, *, ax_id=None, role=None, title=None):
            self.calls.append(("find", ax_id, role, title))
            if ax_id == "promotion.review_panel" and not self.review_open:
                return []
            return [{"identifier": ax_id or "", "title": title or ""}]

        def wait_for(self, ax_id, **kwargs):
            self.calls.append(("wait", ax_id))
            return {"identifier": ax_id}

        def click(self, ax_id=None, *, role=None, title=None):
            self.calls.append(("click", ax_id, role, title))
            if ax_id == "promotion.review":
                self.review_open = True
            if ax_id and ax_id.startswith("promotion.remove."):
                self.removing = ax_id[len("promotion.remove."): ]
            if title in ("Remove from List", "Restore Preview") and self.store:
                data = json.loads(self.store.read_text())
                for item in data["items"]:
                    if item["id"] == self.removing:
                        item["state"] = "dismissed"
                self.store.write_text(json.dumps(data))
            return {"ok": True}

    ax = FakeAX()
    press_phone_panel_menu_item(ax, "phone_twin.reset_stock", confirmation="Reset Preview")
    clicks = [call for call in ax.calls if call[0] == "click"]
    assert clicks == [
        ("click", "phone_panel.more", None, None),
        ("click", "phone_twin.reset_stock", None, None),
        ("click", None, "AXButton", "Reset Preview"),
    ]
    ax.calls.clear()
    press_phone_panel_menu_item(ax, "phone_twin.sync_now")
    assert [call[1] for call in ax.calls if call[0] == "click"] == ["phone_panel.more", "phone_twin.sync_now"]
    press_confirmation(ax, "Replace in Preview")
    assert ax.calls[-1] == ("click", None, "AXButton", "Replace in Preview")

    with tempfile.TemporaryDirectory(prefix="violet-panel-fixture-") as tmp:
        support = Path(tmp)
        store = support / "staged-promotions.json"
        store.write_text(json.dumps({"version": 1, "nextLocalSeq": 4, "items": [
            {"id": "old", "kind": "os_overlay", "state": "staged", "localSeq": 1},
            {"id": "app", "kind": "app", "state": "staged", "localSeq": 2},
            {"id": "home", "kind": "os_overlay", "state": "staged", "localSeq": 3},
        ]}))
        ax = FakeAX(store)
        ctx = SimpleNamespace(ax=ax, cfg=SimpleNamespace(support_dir=support), ensure_phone_panel_open=lambda: None)
        ctx.test_promotions = {"app"}
        reviewed = _wait_promotion_send_ready(ctx, {"old", "app"}, "os_overlay", timeout_s=.1)
        assert reviewed["id"] == "home"
        _send_reviewed_promotion(ctx, reviewed)
        assert ("click", "promotion.send.home", None, None) in ax.calls
        assert _remove_active_promotions(ctx) == ["app", "home"]
        assert ("click", None, "AXButton", "Remove from List") in ax.calls
        assert ("click", None, "AXButton", "Restore Preview") in ax.calls
        assert not any(call[1] == "promotion.send" for call in ax.calls)
        assert not any(call[1] == "promotion.remove.old" for call in ax.calls)
        try:
            _send_reviewed_promotion(ctx, reviewed)
        except AssertionError as exc:
            assert "Reviewed build changed" in str(exc)
        else:
            raise AssertionError("A stale build could be sent")
    print("[PASS] Preview menus, replacement confirmation and individual promotion review (isolated AX fake)")


def test_ax_driver_compile_and_daemon() -> None:
    if sys.platform != "darwin" or not shutil.which("swiftc"):
        print("[SKIP] Swift AX driver: needs macOS and swiftc")
        return
    with MacAXClient(app_name="Finder") as ax:
        t0 = time.monotonic()
        trust = ax.check_trust()
        t1 = time.monotonic()
        trust2 = ax.check_trust()
        t2 = time.monotonic()
        if trust.get("ok") is True and trust.get("trusted") is False:
            print("[SKIP] Swift AX driver: this process has no Accessibility access")
            return
        assert trust.get("ok") is True and trust.get("trusted") is True, f"AX not trusted: {trust}"
        wins = ax.windows()
        assert isinstance(wins, list)
        print(
            f"[PASS] Compiled Swift AX driver daemon: trusted={trust['trusted']}, "
            f"backingScale={trust['backingScaleFactor']}x, "
            f"query1={(t1 - t0) * 1000:.1f}ms, query2={(t2 - t1) * 1000:.1f}ms, "
            f"finder_windows={len(wins)}"
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    # make test-unit runs this file with no arguments: the default must not compile and run
    # a driver from /tmp or query the applications on the developer's screen.
    parser.add_argument("--live-ax", action="store_true", help="Also compile the Swift AX driver and query Finder through Accessibility")
    parser.add_argument("--no-live-ax", action="store_true", help="The default; kept for old command lines")
    args = parser.parse_args()
    test_color_and_layout_perturbation()
    test_wait_until()
    test_mock_uds_control_client()
    test_panel_actions_without_live_ui()
    if args.live_ax and not args.no_live_ax:
        test_ax_driver_compile_and_daemon()
    else:
        print("[SKIP] Swift AX driver: live step, run with --live-ax")
    print("ALL UI EVAL HARNESS TESTS PASSED")
