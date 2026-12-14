#!/usr/bin/env python3
"""End-to-end staging verification for Violet Agent's Sparkle 2 in-app updater.

Tests a real Developer-ID-signed older Violet Agent.app (1.1 build 2) against a local
staging feed serving a signed UDZO DMG (1.2 build 3) across all required scenarios:
  1. up-to-date (+ launch check and periodic check while open, no startup pop-up)
  2. checks disabled (persistent toggle off -> zero network requests)
  3. bad signature:
     3a. tampered/mismatched appcast signature rejected (SURequireSignedFeed=YES)
     3b. tampered DMG archive rejected before extraction (SUVerifyUpdateBeforeExtraction=YES)
  4. failed download (HTTP 404 -> retryable error state, installed app untouched)
  5. successful restart (older signed 1.1/2 downloads signed 1.2/3 DMG, verifies EdDSA
     + Developer ID code signing, replaces bundle, relaunches as new PID 1.2/3)
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import http.server
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parents[2]
DEFAULT_APP = REPO_ROOT / "build" / "mac-agent" / "Build" / "Products" / "Release" / "Violet Agent.app"
DEFAULT_SPARKLE_BIN = REPO_ROOT / "build" / "sparkle" / "bin"
DEFAULT_ENTITLEMENTS = REPO_ROOT / "companion" / "mac" / "VioletAgent" / "VioletAgent.entitlements"
DEFAULT_DEV_ID = "6E1739CEBD219E54CDA4421ABE2496ADBBA3A4FF"
BUNDLE_ID = "com.immortal.violet.agent"

sys.path.insert(0, str(SCRIPTS_DIR))
import bundle_emulator  # noqa: E402
import generate_appcast  # noqa: E402
import sign_and_notarize_macos as snm  # noqa: E402
import sparkle_framework  # noqa: E402
from mac_build_utils import clear_xattrs, clone_dir  # noqa: E402


def generate_ephemeral_ed25519_pair(out_dir: Path, count: int = 2) -> list[tuple[Path, str]]:
    """Generate throwaway Ed25519 keypairs in one Swift invocation without touching Keychain."""
    swift_code = (
        "import CryptoKit\n"
        "import Foundation\n"
        f"for _ in 0..<{count} {{\n"
        "  let k = Curve25519.Signing.PrivateKey()\n"
        "  print(k.rawRepresentation.base64EncodedString())\n"
        "  print(k.publicKey.rawRepresentation.base64EncodedString())\n"
        "}\n"
    )
    out = subprocess.check_output(["/usr/bin/swift", "-e", swift_code], text=True).strip().splitlines()
    if len(out) != 2 * count:
        raise RuntimeError(f"Unexpected keygen output: {out!r}")
    out_dir.mkdir(parents=True, exist_ok=True)
    pairs: list[tuple[Path, str]] = []
    for idx in range(count):
        seed_b64 = out[2 * idx].strip()
        pub_b64 = out[2 * idx + 1].strip()
        priv_path = out_dir / f"staging-ed25519-{idx}.key"
        priv_path.write_text(seed_b64 + "\n", encoding="utf-8")
        priv_path.chmod(0o600)
        pairs.append((priv_path, pub_b64))
    return pairs


def _can_outer_resign_only(app: Path, identity: str) -> bool:
    """Return True if nested code inside app already carries valid signatures matching identity."""
    if identity == "-":
        return False
    req_team = None
    id_out = subprocess.run(["/usr/bin/codesign", "-dvv", str(app)], capture_output=True, text=True)
    for line in id_out.stderr.splitlines():
        if line.startswith("TeamIdentifier="):
            req_team = line.split("=", 1)[1].strip()
            break
    if not req_team or req_team == "not set":
        return False
    sample_targets = [
        app / "Contents" / "Frameworks" / "Sparkle.framework",
        app / "Contents" / "Helpers" / "codex-aarch64",
        app / "Contents" / "Helpers" / "node",
        app / "Contents" / "Helpers" / "emulator" / "qemu-system-aarch64",
    ]
    for target in sample_targets:
        if not target.exists():
            continue
        v = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(target)], capture_output=True)
        d = subprocess.run(["/usr/bin/codesign", "-dvv", str(target)], capture_output=True, text=True)
        if v.returncode != 0 or f"TeamIdentifier={req_team}" not in d.stderr:
            return False
    return True


def sign_app_inside_out(app: Path, identity: str, entitlements: Path, *, outer_only_if_signed: bool = False) -> None:
    """Developer-ID or ad-hoc sign nested binaries (incl. Helpers/emulator), frameworks, Sparkle inside-out, and app last."""
    if identity != "-":
        if outer_only_if_signed and _can_outer_resign_only(app, identity):
            subprocess.run(
                [
                    "/usr/bin/codesign",
                    "--force",
                    "--sign",
                    identity,
                    "--timestamp",
                    "--options",
                    "runtime",
                    "--entitlements",
                    str(entitlements),
                    str(app),
                ],
                check=True,
                capture_output=True,
            )
            subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)
            return
        with tempfile.TemporaryDirectory(prefix="violet-staging-sign-") as log_tmp:
            runner = snm.Runner(Path(log_tmp))
            codex_ent = Path(log_tmp) / "codex.entitlements"
            codex_ent.write_text(snm.CODEX_ENTITLEMENTS_PLIST, encoding="utf-8")
            snm.sign_bundle_inside_out(runner, app, identity, entitlements, codex_ent)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)
        return

    # Ad-hoc inside-out signing fallback
    if (app / "Contents" / "Helpers" / "emulator" / "qemu-system-aarch64").is_file():
        bundle_emulator.sign_emulator_binaries(app, identity="-", hardened_runtime=False, timestamp=False)
        bundle_emulator.refresh_manifest(app)

    for folder in (app / "Contents" / "Helpers", app / "Contents" / "Resources"):
        if not folder.is_dir():
            continue
        for p in sorted(folder.iterdir()):
            if p.is_file() and not p.is_symlink():
                magic = p.read_bytes()[:4]
                if magic in (b"\xca\xfe\xba\xbe", b"\xcf\xfa\xed\xfe"):
                    if p.name.startswith("codex") or p.name == "node":
                        codex_ent = app.parent / ".codex-entitlements.plist"
                        codex_ent.write_text(snm.CODEX_ENTITLEMENTS_PLIST, encoding="utf-8")
                        try:
                            subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--entitlements", str(codex_ent), str(p)], check=True, capture_output=True)
                        finally:
                            codex_ent.unlink(missing_ok=True)
                    else:
                        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(p)], check=True, capture_output=True)
            elif p.is_dir() and p.suffix == ".bundle":
                subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(p)], check=True, capture_output=True)

    fw_dir = app / "Contents" / "Frameworks"
    if fw_dir.is_dir():
        for p in sorted(fw_dir.iterdir()):
            if p.name == "Sparkle.framework":
                continue
            if p.is_file() and not p.is_symlink() and p.suffix == ".dylib":
                subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(p)], check=True, capture_output=True)

    sparkle_fw = fw_dir / "Sparkle.framework"
    if sparkle_fw.is_dir():
        sparkle_framework.sign_sparkle_framework(sparkle_fw, sign_identity="-")

    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", "--entitlements", str(entitlements), str(app)], check=True, capture_output=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)


def prepare_staging_app(
    base_app: Path,
    dest_app: Path,
    *,
    version: str,
    build: str,
    feed_url: str,
    pub_key: str,
    identity: str,
    entitlements: Path,
) -> Path:
    outer_only = _can_outer_resign_only(base_app, identity)
    if dest_app.exists():
        shutil.rmtree(dest_app)
    dest_app.parent.mkdir(parents=True, exist_ok=True)
    clone_dir(base_app, dest_app)
    if not outer_only:
        clear_xattrs(dest_app)

    # Remove stray gh_*.zip if present in base build (clean bundle)
    for z in (dest_app / "Contents" / "Resources").glob("gh_*.zip"):
        z.unlink()
        outer_only = False

    plist_path = dest_app / "Contents" / "Info.plist"
    info = plistlib.loads(plist_path.read_bytes())
    info["CFBundleShortVersionString"] = version
    info["CFBundleVersion"] = build
    info.pop("VioletRepoPath", None)
    plist_path.write_bytes(plistlib.dumps(info))

    sparkle_framework.configure_info_plist(
        dest_app,
        public_ed_key=pub_key,
        feed_url=feed_url,
        allow_staging=True,
    )
    sign_app_inside_out(dest_app, identity=identity, entitlements=entitlements, outer_only_if_signed=outer_only)

    problems = sparkle_framework.validate_app_bundle(dest_app, allow_staging=True, require_sparkle=True)
    if problems:
        raise RuntimeError(f"Staging app validation failed: {problems}")
    return dest_app


def build_signed_dmg(app: Path, dmg_path: Path, identity: str, *, dmg_format: str = "ULFO") -> Path:
    """Create a compressed DMG containing Violet Agent.app + Applications symlink (no SLA)."""
    with tempfile.TemporaryDirectory() as stage_tmp:
        stage = Path(stage_tmp) / "dmg-root"
        stage.mkdir()
        clone_dir(app, stage / "Violet Agent.app")
        (stage / "Applications").symlink_to("/Applications")
        if dmg_path.exists():
            dmg_path.unlink()
        extra_fmt = ["-imagekey", "zlib-level=1"] if dmg_format == "UDZO" else []
        subprocess.run(
            [
                "/usr/bin/hdiutil",
                "create",
                "-volname",
                "Violet Agent",
                "-srcfolder",
                str(stage),
                "-ov",
                "-format",
                dmg_format,
                *extra_fmt,
                str(dmg_path),
            ],
            check=True,
            capture_output=True,
        )
    extra = ["--timestamp"] if identity != "-" else []
    subprocess.run(
        ["/usr/bin/codesign", "--force", "--sign", identity, *extra, str(dmg_path)],
        check=True,
        capture_output=True,
    )
    return dmg_path


class StagingServer:
    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.requests: list[tuple[str, int, str]] = []
        self.fail_dmg_status: int | None = None
        self.tamper_dmg_byte: bool = False
        self._lock = threading.Lock()
        server_ref = self

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, directory=str(server_ref.directory), **kwargs)

            def do_GET(self):
                if server_ref.fail_dmg_status is not None and self.path.endswith(".dmg"):
                    status = server_ref.fail_dmg_status
                    ua = self.headers.get("User-Agent", "")
                    self.send_response(status)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    with server_ref._lock:
                        server_ref.requests.append((self.path, status, ua))
                    return
                if server_ref.tamper_dmg_byte and self.path.endswith(".dmg"):
                    rel = self.path.lstrip("/").split("?", 1)[0]
                    target = server_ref.directory / rel
                    if target.is_file():
                        data = bytearray(target.read_bytes())
                        data[-1024] ^= 0xFF
                        ua = self.headers.get("User-Agent", "")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Length", str(len(data)))
                        self.end_headers()
                        self.wfile.write(data)
                        with server_ref._lock:
                            server_ref.requests.append((self.path, 200, ua))
                        return
                super().do_GET()

            def log_request(self, code="-", size="-"):
                with server_ref._lock:
                    try:
                        code_int = int(code)
                    except Exception:
                        code_int = 0
                    ua = self.headers.get("User-Agent", "") if self.headers else ""
                    server_ref.requests.append((self.path, code_int, ua))

            def log_message(self, format, *args):
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_port
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.feed_url = f"{self.base_url}/appcast.xml"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def clear_requests(self) -> None:
        with self._lock:
            self.requests.clear()

    def snapshot_requests(self) -> list[tuple[str, int, str]]:
        with self._lock:
            return list(self.requests)

    def shutdown(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


def read_events(path: Path) -> list[dict]:
    if not path.is_file():
        return []
    out = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line:
            try:
                out.append(json.loads(line))
            except ValueError:
                pass
    return out


def wait_for_event(path: Path, predicate, timeout: float = 20.0) -> list[dict]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        events = read_events(path)
        if predicate(events):
            return events
        time.sleep(0.05)
    return read_events(path)


def read_default_auto_checks() -> tuple[bool, str | None]:
    p = subprocess.run(
        ["/usr/bin/defaults", "read", BUNDLE_ID, "automaticUpdateChecks"],
        capture_output=True,
        text=True,
    )
    if p.returncode != 0:
        return False, None
    return True, p.stdout.strip()


def write_default_auto_checks(enabled: bool | None) -> None:
    if enabled is None:
        subprocess.run(
            ["/usr/bin/defaults", "delete", BUNDLE_ID, "automaticUpdateChecks"],
            capture_output=True,
        )
    else:
        subprocess.run(
            ["/usr/bin/defaults", "write", BUNDLE_ID, "automaticUpdateChecks", "-bool", "true" if enabled else "false"],
            check=True,
            capture_output=True,
        )


def clear_sparkle_defaults() -> None:
    keys = (
        "SUFeedURL",
        "SUHasLaunchedBefore",
        "SULastCheckTime",
        "SUSkippedVersion",
        "SUEnableAutomaticChecks",
        "SUAutomaticallyUpdate",
        "SUSendProfileInfo",
        "SUUpdateGroupIdentifier",
    )
    cur = subprocess.run(["/usr/bin/defaults", "export", BUNDLE_ID, "-"], capture_output=True)
    if cur.returncode == 0 and cur.stdout:
        try:
            present = set(plistlib.loads(cur.stdout).keys())
        except Exception:
            present = set(keys)
    else:
        present = set(keys)
    to_del = [k for k in keys if k in present]
    if to_del:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(to_del)) as pool:
            list(pool.map(lambda k: subprocess.run(["/usr/bin/defaults", "delete", BUNDLE_ID, k], capture_output=True), to_del))


def kill_matching_processes(path_prefix: str) -> None:
    pids = find_running_pids(path_prefix)
    if not pids:
        return
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except Exception:
            pass
    deadline = time.monotonic() + 0.5
    while time.monotonic() < deadline:
        if not find_running_pids(path_prefix):
            return
        time.sleep(0.05)
    for pid in find_running_pids(path_prefix):
        try:
            os.kill(pid, signal.SIGKILL)
        except Exception:
            pass


def find_running_pids(path_prefix: str) -> list[int]:
    p = subprocess.run(["/usr/bin/pgrep", "-f", path_prefix], capture_output=True, text=True)
    pids = []
    for line in p.stdout.splitlines():
        try:
            pid = int(line.strip())
            if pid != os.getpid():
                pids.append(pid)
        except Exception:
            pass
    return pids


def launch_app(app: Path, *, event_log: Path, extra_env: dict[str, str] | None = None) -> subprocess.Popen:
    env = os.environ.copy()
    env["VIOLET_UPDATER_EVENT_LOG"] = str(event_log)
    if extra_env:
        env.update(extra_env)
    exe = app / "Contents" / "MacOS" / "Violet Agent"
    return subprocess.Popen([str(exe)], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def terminate_proc(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def main() -> int:
    ap = argparse.ArgumentParser(description="Run end-to-end signed staging updater tests for Violet Agent.")
    ap.add_argument("--app", type=Path, default=DEFAULT_APP)
    ap.add_argument("--sparkle-bin", type=Path, default=DEFAULT_SPARKLE_BIN)
    ap.add_argument("--entitlements", type=Path, default=DEFAULT_ENTITLEMENTS)
    ap.add_argument("--identity", default=DEFAULT_DEV_ID, help="Developer ID SHA-1 (or '-' for ad-hoc)")
    ap.add_argument("--dmg-format", choices=("ULFO", "UDZO"), default="ULFO")
    args = ap.parse_args()

    sign_update = args.sparkle_bin / "sign_update"
    if not args.app.is_dir():
        raise SystemExit(f"Base Violet Agent.app not found: {args.app}")
    if not sign_update.is_file():
        raise SystemExit(f"sign_update not found: {sign_update}")

    # Preserve caller's UserDefaults state
    had_default, orig_default = read_default_auto_checks()

    work_dir = Path(tempfile.mkdtemp(prefix="violet-updater-staging-")).resolve()
    feed_dir = work_dir / "feed"
    feed_dir.mkdir()
    server = StagingServer(feed_dir)
    results: dict[str, str] = {}

    try:
        print(f"Staging workdir: {work_dir}")
        print(f"Staging feed:    {server.feed_url}")

        (priv_key, pub_key), (wrong_priv_key, _) = generate_ephemeral_ed25519_pair(work_dir, count=2)

        # Build signed older (1.1 / build 2) and newer (1.2 / build 3) + DMG concurrently
        print("Signing older 1.1 (build 2) and newer 1.2 (build 3) Violet Agent.app with Developer ID...")
        def _prep_old() -> Path:
            return prepare_staging_app(
                args.app,
                work_dir / "template-1.1" / "Violet Agent.app",
                version="1.1",
                build="2",
                feed_url=server.feed_url,
                pub_key=pub_key,
                identity=args.identity,
                entitlements=args.entitlements,
            )

        def _prep_new_and_dmg() -> tuple[Path, Path]:
            app_12 = prepare_staging_app(
                args.app,
                work_dir / "build-1.2" / "Violet Agent.app",
                version="1.2",
                build="3",
                feed_url=server.feed_url,
                pub_key=pub_key,
                identity=args.identity,
                entitlements=args.entitlements,
            )
            dmg = build_signed_dmg(app_12, feed_dir / "Violet-Agent-1.2-macos-arm64.dmg", args.identity, dmg_format=args.dmg_format)
            return app_12, dmg

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as prep_pool:
            f_old = prep_pool.submit(_prep_old)
            f_new_dmg = prep_pool.submit(_prep_new_and_dmg)
            app_old_template = f_old.result()
            app_new, dmg_12 = f_new_dmg.result()

        dmg_11 = feed_dir / "Violet-Agent-1.1-macos-arm64.dmg"
        dmg_11.write_bytes(b"placeholder-1.1-never-downloaded\n")
        print(f"Built signed {args.dmg_format} DMG: {dmg_12.name} ({dmg_12.stat().st_size:,} bytes)")

        sparkle_cache_dir = Path.home() / "Library" / "Caches" / BUNDLE_ID / "Sparkle"
        trash_root = work_dir / ".trash"
        trash_root.mkdir(exist_ok=True)
        trash_pool = concurrent.futures.ThreadPoolExecutor(max_workers=2)
        reset_counter = 0

        def reset_installed_app(*, reclone: bool = True) -> Path:
            nonlocal reset_counter
            inst = work_dir / "installed" / "Violet Agent.app"
            kill_matching_processes(str(work_dir / "installed"))
            shutil.rmtree(sparkle_cache_dir, ignore_errors=True)
            if reclone or not inst.is_dir():
                if inst.exists():
                    reset_counter += 1
                    stale = trash_root / f"old-{reset_counter}"
                    os.replace(inst, stale)
                    trash_pool.submit(shutil.rmtree, stale, True)
                inst.parent.mkdir(parents=True, exist_ok=True)
                clone_dir(app_old_template, inst)
            clear_sparkle_defaults()
            return inst

        appcast_cache: dict[tuple[str, str, str, str], bytes] = {}

        def publish_appcast(*, artifact: Path, version: str, build: str, key_file: Path) -> Path:
            out_xml = feed_dir / "appcast.xml"
            cache_k = (str(artifact), str(version), str(build), str(key_file))
            cached = appcast_cache.get(cache_k)
            if cached is not None:
                out_xml.write_bytes(cached)
                return out_xml
            generate_appcast.main(
                [
                    "--artifact",
                    str(artifact),
                    "--output",
                    str(out_xml),
                    "--version",
                    version,
                    "--build",
                    build,
                    "--min-macos",
                    "15.0",
                    "--enclosure-url",
                    f"{server.base_url}/{artifact.name}",
                    "--sign-update",
                    str(sign_update),
                    "--ed-key-file",
                    str(key_file),
                    "--allow-staging",
                ]
            )
            appcast_cache[cache_k] = out_xml.read_bytes()
            return out_xml

        # ------------------------------------------------------------------
        # Scenario 1: Up-to-date (default ON, launch check + periodic check, no popup)
        # ------------------------------------------------------------------
        print("\n=== Scenario 1: Up-to-date (launch + periodic check, no startup pop-up) ===")
        write_default_auto_checks(None)  # Test default-ON behavior when key is unset!
        installed = reset_installed_app()
        publish_appcast(artifact=dmg_11, version="1.1", build="2", key_file=priv_key)
        server.clear_requests()
        ev1 = work_dir / "events-1-uptodate.jsonl"
        proc = launch_app(installed, event_log=ev1, extra_env={"VIOLET_UPDATE_CHECK_INTERVAL_SECONDS": "0.8"})
        try:
            events = wait_for_event(ev1, lambda es: sum(1 for e in es if e.get("event") == "up_to_date") >= 2, timeout=15)
        finally:
            terminate_proc(proc)
        ev_names = [e.get("event") for e in events]
        reqs = server.snapshot_requests()
        appcast_hits = [r for r in reqs if r[0] == "/appcast.xml" and r[1] == 200]
        assert "launched" in ev_names, f"Missing launched event: {events}"
        assert any(e.get("event") == "launched" and e.get("automaticChecksEnabled") is True for e in events), events
        assert ev_names.count("up_to_date") >= 2, f"Expected launch + periodic check up_to_date: {events}"
        assert "update_found" not in ev_names and "ready_to_install" not in ev_names, f"Unexpected update/popup: {events}"
        assert len(appcast_hits) >= 2, f"Expected >=2 appcast fetches (launch + periodic), got {reqs}"
        assert not any(r[0].endswith(".dmg") for r in reqs), f"Up-to-date scenario must never fetch DMG: {reqs}"
        results["up_to_date"] = f"PASS (default ON; {len(appcast_hits)} appcast checks at launch + periodic; zero pop-up)"
        print(" ", results["up_to_date"])

        # ------------------------------------------------------------------
        # Scenario 2: Checks disabled (persistent toggle OFF -> zero network requests)
        # ------------------------------------------------------------------
        print("\n=== Scenario 2: Checks disabled (persistent toggle OFF) ===")
        write_default_auto_checks(False)
        installed = reset_installed_app(reclone=False)
        publish_appcast(artifact=dmg_12, version="1.2", build="3", key_file=priv_key)
        server.clear_requests()
        ev2 = work_dir / "events-2-disabled.jsonl"
        proc = launch_app(installed, event_log=ev2, extra_env={"VIOLET_UPDATE_CHECK_INTERVAL_SECONDS": "0.5"})
        try:
            events = wait_for_event(ev2, lambda es: any(e.get("event") == "automatic_checks_disabled" for e in es), timeout=10)
            time.sleep(1.5)  # Ensure neither launch nor 3x periodic intervals send any request
            events = read_events(ev2)
        finally:
            terminate_proc(proc)
        reqs = server.snapshot_requests()
        assert any(e.get("event") == "automatic_checks_disabled" for e in events), f"Expected disabled event: {events}"
        assert len(reqs) == 0, f"Expected ZERO network requests when checks disabled, got: {reqs}"
        results["checks_disabled"] = "PASS (0 network requests at launch or over 1.5s periodic window)"
        print(" ", results["checks_disabled"])

        # ------------------------------------------------------------------
        # Scenario 3a: Bad feed signature (wrong EdDSA key -> feed rejected)
        # ------------------------------------------------------------------
        print("\n=== Scenario 3a: Bad appcast signature (mismatched EdDSA key) ===")
        write_default_auto_checks(True)
        installed = reset_installed_app(reclone=False)
        publish_appcast(artifact=dmg_12, version="1.2", build="3", key_file=wrong_priv_key)
        server.clear_requests()
        ev3a = work_dir / "events-3a-bad-feed-sig.jsonl"
        proc = launch_app(installed, event_log=ev3a)
        try:
            events = wait_for_event(ev3a, lambda es: any(e.get("event") == "cycle_error" for e in es), timeout=15)
        finally:
            terminate_proc(proc)
        ev_names = [e.get("event") for e in events]
        assert "cycle_error" in ev_names, f"Expected feed signature error: {events}"
        assert "update_found" not in ev_names, f"Badly signed feed must never report update_found: {events}"
        results["bad_feed_signature"] = "PASS (mismatched EdDSA feed rejected; update_found never fired)"
        print(" ", results["bad_feed_signature"])

        # ------------------------------------------------------------------
        # Scenario 3b: Bad archive signature (tampered DMG bytes -> rejected before extraction)
        # ------------------------------------------------------------------
        print("\n=== Scenario 3b: Tampered DMG archive signature (rejected before extraction) ===")
        write_default_auto_checks(True)
        installed = reset_installed_app(reclone=False)
        publish_appcast(artifact=dmg_12, version="1.2", build="3", key_file=priv_key)
        # Flip one byte in the served DMG stream AFTER signing appcast.xml!
        server.tamper_dmg_byte = True
        try:
            server.clear_requests()
            ev3b = work_dir / "events-3b-bad-dmg-sig.jsonl"
            proc = launch_app(
                installed,
                event_log=ev3b,
                extra_env={"VIOLET_UPDATER_AUTO_DRIVER": "click-sidebar-expect-error"},
            )
            try:
                events = wait_for_event(ev3b, lambda es: any(e.get("event") == "updater_error" for e in es), timeout=30)
            finally:
                terminate_proc(proc)
        finally:
            server.tamper_dmg_byte = False

        ev_names = [e.get("event") for e in events]
        err_ev = next((e for e in events if e.get("event") == "updater_error"), None)
        assert err_ev is not None, f"Expected updater_error for tampered DMG: {events}"
        assert "extraction_started" not in ev_names and "ready_to_install" not in ev_names, (
            f"Tampered DMG must be rejected BEFORE extraction/install: {events}"
        )
        assert "signature" in str(err_ev.get("message", "")).lower(), f"Expected signature message: {err_ev}"
        assert "before unarchiving failed" in str(err_ev.get("debug", "")).lower() or "eddsa signature does not match" in str(err_ev.get("debug", "")).lower(), (
            f"Expected Sparkle pre-unarchiving EdDSA rejection in debug details: {err_ev}"
        )
        still_info = plistlib.loads((installed / "Contents" / "Info.plist").read_bytes())
        assert still_info["CFBundleVersion"] == "2", f"Old version must remain intact: {still_info['CFBundleVersion']}"
        results["bad_archive_signature"] = f"PASS (tampered DMG rejected pre-unarchiving; retryable error: {err_ev['message']!r}; 1.1/2 intact)"
        print(" ", results["bad_archive_signature"])

        # ------------------------------------------------------------------
        # Scenario 4: Failed download (HTTP 404 -> retryable error state)
        # ------------------------------------------------------------------
        print("\n=== Scenario 4: Failed download (HTTP 404 -> retryable error state) ===")
        write_default_auto_checks(True)
        installed = reset_installed_app(reclone=False)
        publish_appcast(artifact=dmg_12, version="1.2", build="3", key_file=priv_key)
        server.clear_requests()
        server.fail_dmg_status = 404
        try:
            ev4 = work_dir / "events-4-failed-download.jsonl"
            proc = launch_app(
                installed,
                event_log=ev4,
                extra_env={"VIOLET_UPDATER_AUTO_DRIVER": "click-sidebar-expect-error"},
            )
            try:
                events = wait_for_event(ev4, lambda es: any(e.get("event") == "updater_error" for e in es), timeout=20)
            finally:
                terminate_proc(proc)
        finally:
            server.fail_dmg_status = None

        err_ev = next((e for e in events if e.get("event") == "updater_error"), None)
        assert err_ev is not None, f"Expected updater_error on HTTP 404 download: {events}"
        still_info = plistlib.loads((installed / "Contents" / "Info.plist").read_bytes())
        assert still_info["CFBundleVersion"] == "2", f"Old version must remain intact: {still_info['CFBundleVersion']}"
        results["failed_download"] = f"PASS (HTTP 404 surfaced retryable error: {err_ev['message']!r}; 1.1/2 intact)"
        print(" ", results["failed_download"])

        # ------------------------------------------------------------------
        # Scenario 5: Successful install & restart (1.1 build 2 -> signed 1.2 build 3 DMG)
        # ------------------------------------------------------------------
        print("\n=== Scenario 5: Successful signed DMG install & relaunch (1.1/2 -> 1.2/3) ===")
        write_default_auto_checks(True)
        installed = reset_installed_app()
        publish_appcast(artifact=dmg_12, version="1.2", build="3", key_file=priv_key)
        server.clear_requests()
        ev5 = work_dir / "events-5-success.jsonl"
        proc = launch_app(
            installed,
            event_log=ev5,
            extra_env={"VIOLET_UPDATER_AUTO_DRIVER": "click-sidebar-and-install"},
        )
        old_pid = proc.pid
        relaunched_pid: int | None = None
        relaunched_ua_seen = False
        try:
            deadline = time.monotonic() + 60.0
            while time.monotonic() < deadline:
                plist_path = installed / "Contents" / "Info.plist"
                if plist_path.is_file():
                    try:
                        cur = plistlib.loads(plist_path.read_bytes())
                    except Exception:
                        cur = {}
                    if cur.get("CFBundleVersion") == "3" and cur.get("CFBundleShortVersionString") == "1.2":
                        pids = [p for p in find_running_pids(str(installed)) if p != old_pid]
                        if pids:
                            relaunched_pid = pids[0]
                        reqs_now = server.snapshot_requests()
                        if any(r[0] == "/appcast.xml" and r[1] == 200 and ("Violet Agent/1.2" in r[2] or "Violet Agent/3" in r[2]) for r in reqs_now):
                            relaunched_ua_seen = True
                        if relaunched_pid is not None and relaunched_ua_seen:
                            break
                time.sleep(0.3)
            events = read_events(ev5)
        finally:
            terminate_proc(proc)
            kill_matching_processes(str(work_dir / "installed"))

        ev_names = [e.get("event") for e in events]
        final_info = plistlib.loads((installed / "Contents" / "Info.plist").read_bytes())
        assert "update_found" in ev_names, f"Missing update_found: {events}"
        assert "download_started" in ev_names, f"Missing download_started: {events}"
        assert "verifying_and_extracting" in ev_names, f"Missing verifying_and_extracting: {events}"
        assert "ready_to_install" in ev_names, f"Missing ready_to_install: {events}"
        assert "user_confirmed_install_and_relaunch" in ev_names, f"Missing user confirm: {events}"
        assert final_info.get("CFBundleShortVersionString") == "1.2", f"Expected 1.2, got {final_info.get('CFBundleShortVersionString')}"
        assert final_info.get("CFBundleVersion") == "3", f"Expected build 3, got {final_info.get('CFBundleVersion')}"
        assert relaunched_pid is not None, f"Expected relaunched new PID for updated app (old PID={old_pid}); events={events}; reqs={server.snapshot_requests()}"
        assert relaunched_ua_seen, f"Expected relaunched 1.2/3 app to probe feed with User-Agent Violet Agent/1.2; reqs={server.snapshot_requests()}"

        # Verify code signature and bundled emulator digests of replaced app are intact after Sparkle DMG upgrade
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(installed)], check=True, capture_output=True)
        if (installed / "Contents" / "Resources" / "Emulator" / "manifest.json").is_file():
            emu_report = bundle_emulator.verify_bundled_emulator(installed)
            assert emu_report["passed"], f"Post-update emulator verification failed: {emu_report['problems']}"
        has_pref, pref_val = read_default_auto_checks()
        assert has_pref and pref_val == "1", f"Expected automaticUpdateChecks preserved as 1, got {pref_val!r}"
        results["successful_restart"] = (
            f"PASS (1.1/2 PID {old_pid} -> signed {args.dmg_format} DMG 1.2/3 verified, installed & relaunched as PID {relaunched_pid} "
            "with User-Agent Violet Agent/1.2; codesign --verify --deep --strict PASS; settings preserved)"
        )
        print(" ", results["successful_restart"])

        print("\n=== ALL STAGING SCENARIOS PASSED ===")
        print(json.dumps(results, indent=2))
        return 0
    finally:
        server.shutdown()
        kill_matching_processes(str(work_dir / "installed"))
        # Restore original automaticUpdateChecks default
        if had_default and orig_default is not None:
            write_default_auto_checks(orig_default in ("1", "true", "YES"))
        else:
            write_default_auto_checks(None)
        if "trash_pool" in locals():
            trash_pool.shutdown(wait=True)
        shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
