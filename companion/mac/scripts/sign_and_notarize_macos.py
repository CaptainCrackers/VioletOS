#!/usr/bin/env python3
"""Repeatable Developer ID signing, notarization, DMG packaging, stapling, and verification
for Violet Agent for macOS.

Mirrors the established Immortal Company / Lastbook macOS release sequence:
  1. Copy built Release Violet Agent.app into a clean output directory (never mutate source)
  2. Strip local debug symbols (-S) from main app binary if needed so no /Users/<dev> stabs ship
  3. Clear extended attributes (xattr -cr) and pre-scan the bundle (scan_macos_bundle.py)
  4. Sign bottom-up with Developer ID Application (pinned SHA-1), --options runtime --timestamp:
     - All nested Mach-O binaries/dylibs (applying required JIT entitlements to codex* and node)
     - All nested .bundle / .framework / .app / .xpc / .appex containers
     - Top-level Violet Agent.app with clean release VioletAgent.entitlements (no get-task-allow)
  5. Verify post-signing bundle integrity & smoke-run re-signed helper binaries (--version)
  6. Zip Violet Agent.app -> xcrun notarytool submit --wait -> fetch notary log (even on success) -> staple .app
  7. Package versioned UDZO DMG (Violet-Agent-<version>-macos-<arch>.dmg) with Applications drop link
  8. Sign DMG with Developer ID + --timestamp -> submit DMG to notarytool --wait -> fetch notary log -> staple DMG
  9. Exhaustive verification:
     - Mount DMG read-only and copy inside-DMG Violet Agent.app to a clean staging dir
     - Verify codesign --verify --deep --strict --verbose=4, xcrun stapler validate, spctl -a -vvv on BOTH DMG and inside-DMG app
     - Re-run scan_macos_bundle.py --verify-signed on inside-DMG app
 10. Emit versioned .sha256 and release-metadata.json
"""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from mac_build_utils import clone_dir, inspect_macho, sha256_file
from scan_macos_bundle import (
    BUNDLE_SUFFIXES,
    scan_bundle,
)
from bundle_emulator import (
    QEMU_ENTITLEMENTS_PATH,
    refresh_manifest as refresh_emulator_manifest,
)

DEFAULT_IDENTITY = "6E1739CEBD219E54CDA4421ABE2496ADBBA3A4FF"
DEFAULT_TEAM_ID = "3UGCLFLDJ6"
DEFAULT_BUNDLE_ID = "com.immortal.violet.agent"
DEFAULT_KEY_PATH = Path.home() / ".appstoreconnect" / "private_keys" / "AuthKey_6W953KNZ4J.p8"
DEFAULT_KEY_ID = "6W953KNZ4J"
DEFAULT_ISSUER_ID = "f2a8bd72-1d69-4ac9-81ab-2b4230869627"
LASTBOOK_DMGBUILD = (
    Path.home()
    / "Documents/Codex/2026-11-12/lastbook-release-readiness/work/mac-dmg-tools/bin/dmgbuild"
)

CODEX_ENTITLEMENTS_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.cs.allow-jit</key>
	<true/>
	<key>com.apple.security.cs.allow-unsigned-executable-memory</key>
	<true/>
</dict>
</plist>
"""

RUSTC_ENTITLEMENTS_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.cs.disable-library-validation</key>
	<true/>
</dict>
</plist>
"""


class Runner:
    def __init__(self, log_dir: Path):
        self.log_dir = log_dir
        self.log_dir.mkdir(parents=True, exist_ok=True)
        self.steps: list[dict] = []
        import threading
        self._io_lock = threading.Lock()

    def run(self, name: str, cmd: list[str], *, check: bool = True, env=None, cwd: Path | None = None, retries: int = 1) -> subprocess.CompletedProcess:
        t0 = time.time()
        delay = 0.25
        r = None
        for attempt in range(retries):
            r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, env=env, cwd=str(cwd) if cwd else None)
            if r.returncode == 0 or attempt + 1 == retries:
                break
            err = ((r.stderr or "") + (r.stdout or "")).lower()
            if not any(tok in err for tok in ("timestamp", "timed out", "connection", "503", "429", "temporarily unavailable")):
                break
            time.sleep(delay)
            delay *= 2
        assert r is not None
        elapsed = round(time.time() - t0, 2)
        log_file = self.log_dir / f"{name}.log"
        with self._io_lock:
            with log_file.open("a", encoding="utf-8") as fh:
                fh.write(f"$ {' '.join(map(str, cmd))}\n")
                fh.write(f"exit={r.returncode} elapsed={elapsed}s\n")
                fh.write(f"--- stdout ---\n{r.stdout}\n--- stderr ---\n{r.stderr}\n\n")
            self.steps.append({"step": name, "returncode": r.returncode, "seconds": elapsed})
            (self.log_dir / "steps.json").write_text(json.dumps(self.steps, indent=2) + "\n", encoding="utf-8")
        if check and r.returncode != 0:
            raise SystemExit(
                f"Step '{name}' failed (exit {r.returncode}). See {log_file}\n"
                f"stdout: {r.stdout[-1200:]}\nstderr: {r.stderr[-1200:]}"
            )
        return r


def build_auth_args(args) -> list[str]:
    if args.keychain_profile:
        return ["--keychain-profile", args.keychain_profile]
    key_path = Path(args.api_key).expanduser()
    if not key_path.is_file():
        raise SystemExit(f"App Store Connect API key not found: {key_path}")
    return ["--key", str(key_path), "--key-id", args.api_key_id, "--issuer", args.api_issuer]


def notarize_and_fetch_log(runner: Runner, name: str, artifact: Path, auth_args: list[str], out_dir: Path) -> tuple[dict, dict]:
    print(f"[notarize] Submitting {artifact.name} ({artifact.stat().st_size / (1024*1024):.1f} MiB)...")
    submit = runner.run(
        f"{name}-submit",
        ["xcrun", "notarytool", "submit", str(artifact), *auth_args, "--wait", "--output-format", "json"],
    )
    submit_json = json.loads(submit.stdout)
    (out_dir / f"{name}-submit.json").write_text(json.dumps(submit_json, indent=2) + "\n", encoding="utf-8")
    sub_id = submit_json.get("id", "")
    status = submit_json.get("status", "")
    print(f"[notarize] {artifact.name}: id={sub_id} status={status}")

    # Always fetch notarization log (even on Accepted) to check for warnings/issues
    log_json = {}
    if sub_id:
        log_r = runner.run(
            f"{name}-log",
            ["xcrun", "notarytool", "log", sub_id, *auth_args],
            check=False,
        )
        if log_r.stdout.strip():
            try:
                log_json = json.loads(log_r.stdout)
                (out_dir / f"{name}-log.json").write_text(
                    json.dumps(log_json, indent=2) + "\n", encoding="utf-8"
                )
            except json.JSONDecodeError:
                (out_dir / f"{name}-log.txt").write_text(log_r.stdout, encoding="utf-8")

    issues = log_json.get("issues") or []
    if issues:
        print(f"[notarize] {name} reported {len(issues)} issue(s):")
        for issue in issues[:10]:
            print(f"  - {issue.get('severity')}: {issue.get('path')} -> {issue.get('message')}")
    else:
        print(f"[notarize] {name} log: 0 issues / 0 warnings")

    if status != "Accepted":
        raise SystemExit(f"Notarization '{name}' failed with status={status!r} (id={sub_id})")

    return submit_json, log_json


def find_dmgbuild(explicit: str | None) -> Path | None:
    if explicit:
        p = Path(explicit)
        return p if p.is_file() else None
    found = shutil.which("dmgbuild")
    if found:
        return Path(found)
    if LASTBOOK_DMGBUILD.is_file():
        return LASTBOOK_DMGBUILD
    return None


def create_dmg(
    runner: Runner,
    app: Path,
    dmg_path: Path,
    out_dir: Path,
    dmgbuild_bin: Path | None,
    dmg_format: str = "ULFO",
) -> str:
    if dmg_path.exists():
        dmg_path.unlink()

    if dmgbuild_bin:
        icon_path = app / "Contents" / "Resources" / "AppIcon.icns"
        settings_lines = [
            f"files = [{str(app)!r}]",
            "symlinks = {'Applications': '/Applications'}",
            "window_rect = ((160, 140), (660, 420))",
            "icon_locations = {'Violet Agent.app': (175, 200), 'Applications': (485, 200)}",
            "icon_size = 112",
            "text_size = 15",
            "background = '#111015'",
            "hide_extensions = []",
            "show_toolbar = False",
            "show_status_bar = False",
            "show_sidebar = False",
            "show_tab_view = False",
            "default_view = 'icon-view'",
            "include_icon_view_settings = True",
            f"format = {dmg_format!r}",
        ]
        if dmg_format == "UDZO":
            settings_lines.append("compression_level = 1")
        if icon_path.is_file():
            settings_lines.append(f"icon = {str(icon_path)!r}")
        settings_file = out_dir / "dmg-settings.py"
        settings_file.write_text("\n".join(settings_lines) + "\n", encoding="utf-8")
        runner.run(
            "create-dmg",
            [str(dmgbuild_bin), "-s", str(settings_file), "Violet Agent", str(dmg_path)],
        )
        return f"dmgbuild ({dmgbuild_bin}, {dmg_format})"

    # Clean fallback using built-in hdiutil + APFS clone staging
    with tempfile.TemporaryDirectory(prefix="violet-dmg-stage-") as stage:
        stage_dir = Path(stage)
        clone_dir(app, stage_dir / app.name)
        (stage_dir / "Applications").symlink_to("/Applications")
        extra_args = ["-imagekey", "zlib-level=1"] if dmg_format == "UDZO" else []
        runner.run(
            "create-dmg",
            [
                "hdiutil",
                "create",
                "-volname",
                "Violet Agent",
                "-srcfolder",
                str(stage_dir),
                "-ov",
                "-format",
                dmg_format,
                *extra_args,
                str(dmg_path),
            ],
        )
    return f"hdiutil ({dmg_format})"


def git_head_commit(repo_dir: Path) -> str:
    r = subprocess.run(["git", "-C", str(repo_dir), "rev-parse", "HEAD"], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else ""


def collect_sign_targets(
    app: Path,
    *,
    exclude_files: set[Path] | None = None,
    bundle_suffixes: tuple[str, ...] = BUNDLE_SUFFIXES,
) -> tuple[list[Path], list[Path]]:
    """Collect real Mach-O files and nested bundles deepest-first, ignoring symlinks and deduping realpaths."""
    excluded = {p.resolve() for p in (exclude_files or set())}
    machos: list[Path] = []
    bundles: list[Path] = []
    seen_real_files: set[Path] = set()
    seen_real_dirs: set[Path] = set()

    for root, dirs, files in os.walk(app, followlinks=False):
        root_p = Path(root)
        kept_dirs: list[str] = []
        for d in sorted(dirs):
            dp = root_p / d
            if dp.is_symlink():
                continue
            rd = dp.resolve()
            if rd in seen_real_dirs:
                continue
            seen_real_dirs.add(rd)
            if dp.name.endswith(bundle_suffixes):
                bundles.append(dp)
            kept_dirs.append(d)
        dirs[:] = kept_dirs

        for name in sorted(files):
            p = root_p / name
            if p.is_symlink() or not p.is_file():
                continue
            rp = p.resolve()
            if rp in excluded or rp in seen_real_files:
                continue
            if inspect_macho(p) is not None:
                seen_real_files.add(rp)
                machos.append(p)

    machos.sort(key=lambda p: (len(p.parts), str(p)), reverse=True)
    bundles.sort(key=lambda p: (len(p.parts), str(p)), reverse=True)
    return machos, bundles


def sign_bundle_inside_out(
    runner: Runner,
    app: Path,
    identity: str,
    app_entitlements: Path,
    codex_entitlements: Path,
    rustc_entitlements: Path | None = None,
) -> dict:
    # 1. Strip debug symbols (-S) from main app executable so no /Users/<dev> OSO stabs remain
    info = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    main_exec = app / "Contents" / "MacOS" / info["CFBundleExecutable"]
    runner.run("strip-main-exec", ["strip", "-S", str(main_exec)])

    # 2. Remove extended attributes, Finder info, quarantine flags, resource forks
    runner.run("xattr-clear", ["xattr", "-cr", str(app)])

    # 3. Collect all Mach-O files inside the app EXCEPT the main executable and Sparkle.framework/**
    # (Sparkle.framework has nested executables/bundles that must be signed strictly bottom-up).
    all_machos, nested_bundles = collect_sign_targets(app, exclude_files={main_exec})
    leaf_machos = [p for p in all_machos if "Contents/Frameworks/Sparkle.framework/" not in p.as_posix()]

    temp_ent_dir: tempfile.TemporaryDirectory | None = None
    active_rustc_ent = rustc_entitlements
    if active_rustc_ent is None and any(
        p.relative_to(app).as_posix() in ("Contents/Helpers/toolchain/bin/rustc", "Contents/Helpers/toolchain/bin/python-speech") for p in leaf_machos
    ):
        temp_ent_dir = tempfile.TemporaryDirectory(prefix="violet-rustc-ent-")
        active_rustc_ent = Path(temp_ent_dir.name) / "rustc-helper.entitlements"
        active_rustc_ent.write_text(RUSTC_ENTITLEMENTS_PLIST, encoding="utf-8")

    def _sign_leaf(p: Path) -> None:
        cmd = [
            "codesign",
            "--force",
            "--sign",
            identity,
            "--timestamp",
            "--options",
            "runtime",
        ]
        rel = p.relative_to(app).as_posix()
        if p.name.startswith("codex") or rel == "Contents/Helpers/node":
            cmd += ["--entitlements", str(codex_entitlements)]
        elif p.name == "qemu-system-aarch64":
            cmd += ["--entitlements", str(QEMU_ENTITLEMENTS_PATH)]
        elif rel in ("Contents/Helpers/toolchain/bin/rustc", "Contents/Helpers/toolchain/bin/python-speech"):
            assert active_rustc_ent is not None
            cmd += ["--entitlements", str(active_rustc_ent)]
        cmd.append(str(p))
        runner.run("sign-machos", cmd, retries=4)

    try:
        if leaf_machos:
            from itertools import groupby

            # Cap TSA concurrent timestamp calls at 6 workers with retry/backoff to avoid Apple TSA 429/503
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(leaf_machos))) as pool:
                for _depth, group_iter in groupby(leaf_machos, key=lambda p: len(p.parts)):
                    list(pool.map(_sign_leaf, list(group_iter)))
    finally:
        if temp_ent_dir is not None:
            temp_ent_dir.cleanup()

    # 3b. If the bundled emulator or toolchain is present, refresh manifest.json SHA-256 digests
    # now that Mach-Os have their final Developer ID signatures, BEFORE signing the top-level app bundle.
    if (app / "Contents" / "Resources" / "Emulator" / "manifest.json").is_file():
        refresh_emulator_manifest(app)
    if (app / "Contents" / "Resources" / "toolchain" / "manifest.json").is_file():
        try:
            import bundle_toolchain
            bundle_toolchain.refresh_manifest(app)
        except ImportError:
            pass

    # 4. Sign non-Sparkle nested bundles strictly deepest-depth-first (same depth runs in parallel)
    non_sparkle_bundles = [b for b in nested_bundles if "Contents/Frameworks/Sparkle.framework" not in b.as_posix()]
    if non_sparkle_bundles:
        from itertools import groupby

        for _depth, group_iter in groupby(non_sparkle_bundles, key=lambda p: len(p.parts)):
            depth_group = list(group_iter)
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(depth_group))) as pool:
                list(
                    pool.map(
                        lambda b: runner.run(
                            "sign-nested-bundles",
                            ["codesign", "--force", "--sign", identity, "--timestamp", "--options", "runtime", str(b)],
                            retries=4,
                        ),
                        depth_group,
                    )
                )

    # 4b. Explicit strict bottom-up Sparkle 2 signing (no parallel races, no duplicate signs, no --deep)
    sparkle_fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
    sparkle_signed_machos: list[Path] = []
    sparkle_signed_bundles: list[Path] = []
    if sparkle_fw.is_dir():
        sparkle_ver = sparkle_fw / "Versions" / "B"
        sparkle_targets: list[tuple[str, Path, bool]] = []
        for xpc in sorted(sparkle_ver.glob("XPCServices/*.xpc")):
            if xpc.is_dir() and not xpc.is_symlink():
                sparkle_targets.append(("sign-sparkle-xpc", xpc, True))
        autoupdate = sparkle_ver / "Autoupdate"
        if autoupdate.is_file() and not autoupdate.is_symlink():
            sparkle_targets.append(("sign-sparkle-autoupdate", autoupdate, False))
        updater_exec = sparkle_ver / "Updater.app" / "Contents" / "MacOS" / "Updater"
        if updater_exec.is_file() and not updater_exec.is_symlink():
            sparkle_targets.append(("sign-sparkle-updater-exec", updater_exec, False))
        updater_app = sparkle_ver / "Updater.app"
        if updater_app.is_dir() and not updater_app.is_symlink():
            sparkle_targets.append(("sign-sparkle-updater", updater_app, True))
        sparkle_targets.append(("sign-sparkle-framework", sparkle_fw, True))
        for step_name, target, is_bundle in sparkle_targets:
            runner.run(
                step_name,
                [
                    "codesign",
                    "--force",
                    "--sign",
                    identity,
                    "--timestamp",
                    "--options",
                    "runtime",
                    str(target),
                ],
                retries=4,
            )
            if is_bundle:
                sparkle_signed_bundles.append(target)
            else:
                sparkle_signed_machos.append(target)

    # 5. Sign top-level app bundle with clean release entitlements (NO --deep)
    runner.run(
        "sign-app",
        [
            "codesign",
            "--force",
            "--sign",
            identity,
            "--timestamp",
            "--options",
            "runtime",
            "--entitlements",
            str(app_entitlements),
            str(app),
        ],
        retries=4,
    )

    return {
        "nested_machos_signed": [p.relative_to(app).as_posix() for p in [*leaf_machos, *sparkle_signed_machos]],
        "nested_bundles_signed": [b.relative_to(app).as_posix() for b in [*non_sparkle_bundles, *sparkle_signed_bundles]],
    }


NODE_SMOKE_SCRIPT = (
    "let s = 0; const f = (i) => i * 2 + 1; "
    "for (let i = 0; i < 2e6; i++) s += f(i); "
    "if (s !== 4000000000000) process.exit(1); "
    "console.log(process.version)"
)


def smoke_test_helpers(runner: Runner, app: Path) -> list[dict]:
    targets: list[Path] = []
    seen_targets: set[Path] = set()
    for root, dirs, files in os.walk(app, followlinks=False):
        root_p = Path(root)
        dirs[:] = sorted(d for d in dirs if not (root_p / d).is_symlink())
        for name in sorted(files):
            p = root_p / name
            if p.is_symlink() or not p.is_file():
                continue
            if (
                name.startswith("codex")
                or name == "node"
                or name.startswith("gh-")
                or name == "gh"
                or name == "qemu-system-aarch64"
                or name == "violet-glass"
                or name == "emulator-supervisor"
            ) and inspect_macho(p) is not None:
                rp = p.resolve()
                if rp not in seen_targets:
                    seen_targets.add(rp)
                    targets.append(p)

    tc_bin = app / "Contents" / "Helpers" / "toolchain" / "bin"
    for tool_name in ("rustc", "cargo", "clang"):
        cand = tc_bin / tool_name
        if cand.exists():
            resolved = cand.resolve()
            if resolved.is_file() and inspect_macho(resolved) is not None:
                # Invoke via cand path so symlinked wrappers like clang -> clang-19 preserve argv[0].
                if cand not in targets and resolved not in seen_targets:
                    seen_targets.add(resolved)
                    targets.append(cand)
                elif resolved in seen_targets and cand not in targets:
                    targets.append(cand)
    if not targets:
        return []

    def _run_smoke(p: Path) -> dict:
        args = ["--version"]
        if p.name == "node":  # run a hot loop too: --version alone never reaches the JIT
            args = ["-e", NODE_SMOKE_SCRIPT]
        r = runner.run(f"smoke-{p.name}", [str(p), *args])
        return {
            "binary": p.relative_to(app).as_posix(),
            "version_output": (r.stdout or r.stderr).strip().splitlines()[0]
            if (r.stdout or r.stderr).strip()
            else "",
        }

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(targets))) as pool:
        return list(pool.map(_run_smoke, targets))


def verify_dmg_and_inside_app(
    runner: Runner,
    dmg_path: Path,
    expected_bundle_id: str,
    expected_arch: str,
    team_id: str,
    allow_resource_macho: bool,
    out_dir: Path,
    *,
    single_notarize: bool = False,
) -> dict:
    # Verify DMG itself concurrently with mounting
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        f_cs = pool.submit(runner.run, "verify-codesign-dmg", ["codesign", "--verify", "--strict", "--verbose=4", str(dmg_path)])
        f_st = pool.submit(runner.run, "verify-stapler-dmg", ["xcrun", "stapler", "validate", str(dmg_path)])
        f_sp = pool.submit(
            runner.run,
            "verify-spctl-dmg",
            ["spctl", "-a", "-vvv", "-t", "open", "--context", "context:primary-signature", str(dmg_path)],
        )
        f_cs.result()
        stapler_dmg = f_st.result()
        spctl_dmg = f_sp.result()
    dmg_spctl_out = spctl_dmg.stdout + spctl_dmg.stderr
    if "source=Notarized Developer ID" not in dmg_spctl_out:
        raise SystemExit(f"spctl on DMG did not report Notarized Developer ID:\n{dmg_spctl_out}")

    # Mount DMG read-only and verify the app inside it
    with tempfile.TemporaryDirectory(prefix="violet-dmg-verify-") as tmp:
        tmp_path = Path(tmp)
        mount_point = tmp_path / "mount"
        mount_point.mkdir()
        staged_app = tmp_path / "Violet Agent.app"
        runner.run(
            "verify-dmg-attach",
            ["hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", str(mount_point), str(dmg_path)],
        )
        try:
            mounted_app = mount_point / "Violet Agent.app"
            if not mounted_app.is_dir():
                raise SystemExit(f"Mounted DMG missing Violet Agent.app at {mount_point}")
            apps_link = mount_point / "Applications"
            if not apps_link.is_symlink() or os.readlink(apps_link) != "/Applications":
                raise SystemExit("Mounted DMG missing Applications -> /Applications symlink")
            runner.run("verify-dmg-ditto", ["ditto", str(mounted_app), str(staged_app)])
        finally:
            runner.run("verify-dmg-detach", ["hdiutil", "detach", str(mount_point), "-force"], check=False)

        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            f_cs_in = pool.submit(
                runner.run,
                "verify-codesign-inside-app",
                ["codesign", "--verify", "--deep", "--strict", "--verbose=4", str(staged_app)],
            )
            f_sp_in = pool.submit(
                runner.run,
                "verify-spctl-inside-app",
                ["spctl", "-a", "-vvv", "-t", "execute", str(staged_app)],
            )
            f_st_in = None if single_notarize else pool.submit(
                runner.run, "verify-stapler-inside-app", ["xcrun", "stapler", "validate", str(staged_app)]
            )
            f_scan = pool.submit(
                scan_bundle,
                staged_app,
                expected_bundle_id=expected_bundle_id,
                expected_arch=expected_arch,
                team_id=team_id,
                verify_signed=True,
                allow_guest_image_paths=True,
                allow_resource_macho=allow_resource_macho,
                extra_forbidden_terms=[],
            )
            f_smoke = pool.submit(smoke_test_helpers, runner, staged_app)

            f_cs_in.result()
            spctl_app = f_sp_in.result()
            stapler_app = f_st_in.result() if f_st_in is not None else None
            scan = f_scan.result()
            helper_smoke = f_smoke.result()

        app_spctl_out = spctl_app.stdout + spctl_app.stderr
        if "source=Notarized Developer ID" not in app_spctl_out:
            raise SystemExit(f"spctl on inside-DMG app did not report Notarized Developer ID:\n{app_spctl_out}")

        (out_dir / "post-dmg-scan.json").write_text(json.dumps(scan, indent=2) + "\n", encoding="utf-8")
        if not scan["passed"]:
            raise SystemExit(f"Post-DMG bundle scan failed: {scan['problems']}")

    return {
        "dmg_stapler": (stapler_dmg.stdout + stapler_dmg.stderr).strip(),
        "dmg_spctl": dmg_spctl_out.strip(),
        "inside_app_stapler": (
            "skipped (--single-notarize; notarized via DMG container)"
            if stapler_app is None
            else (stapler_app.stdout + stapler_app.stderr).strip()
        ),
        "inside_app_spctl": app_spctl_out.strip(),
        "post_dmg_scan_passed": scan["passed"],
        "machos_verified": scan["macho_count"],
        "helper_smoke": helper_smoke,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Sign, notarize, package, staple, and verify Violet Agent for macOS.")
    ap.add_argument("--app", type=Path, required=True, help="Input built Release Violet Agent.app")
    ap.add_argument("--out-dir", type=Path, required=True, help="Clean output directory for release artifacts")
    ap.add_argument("--entitlements", type=Path, help="Path to VioletAgent.entitlements")
    ap.add_argument("--identity", default=DEFAULT_IDENTITY, help="Developer ID SHA-1 or identity name")
    ap.add_argument("--team-id", default=DEFAULT_TEAM_ID)
    ap.add_argument("--bundle-id", default=DEFAULT_BUNDLE_ID)
    ap.add_argument("--arch", default="arm64")
    ap.add_argument("--version", help="Override version (default: CFBundleShortVersionString)")
    ap.add_argument("--source-commit", help="Git commit SHA (default: git rev-parse HEAD)")
    ap.add_argument("--keychain-profile", help="Optional xcrun notarytool keychain profile name")
    ap.add_argument("--api-key", default=str(DEFAULT_KEY_PATH), help="App Store Connect .p8 key path")
    ap.add_argument("--api-key-id", default=DEFAULT_KEY_ID)
    ap.add_argument("--api-issuer", default=DEFAULT_ISSUER_ID)
    ap.add_argument("--dmgbuild", help="Optional path to dmgbuild binary")
    ap.add_argument("--dmg-format", choices=("ULFO", "UDZO"), default="ULFO", help="DMG compression format (default ULFO)")
    ap.add_argument("--notary-zip", choices=("zip1", "ditto"), default="zip1", help="Archiver for notary-app zip")
    ap.add_argument("--single-notarize", action="store_true", help="Notarize DMG container only (skips notary-app + inside-app staple)")
    ap.add_argument("--allow-resource-macho", action="store_true")
    ap.add_argument("--allow-guest-image-paths", action="store_true", help="Allow build-machine paths in Emulator/image (local dry-run only)")
    ap.add_argument("--skip-notarize", action="store_true", help="Sign and package only (local dry-run)")
    ap.add_argument("--clean-out", action="store_true", help="Remove existing --out-dir before running")
    args = ap.parse_args()

    src_app = args.app.resolve()
    if not src_app.is_dir() or not (src_app / "Contents" / "Info.plist").is_file():
        raise SystemExit(f"Invalid --app bundle: {src_app}")

    script_dir = Path(__file__).resolve().parent
    mac_dir = script_dir.parent
    repo_dir = mac_dir.parent.parent
    entitlements = (args.entitlements or (mac_dir / "VioletAgent" / "VioletAgent.entitlements")).resolve()
    if not entitlements.is_file():
        raise SystemExit(f"Entitlements file not found: {entitlements}")

    # Confirm entitlements file itself does not contain get-task-allow
    ent_dict = plistlib.loads(entitlements.read_bytes())
    if ent_dict.get("com.apple.security.get-task-allow"):
        raise SystemExit(f"Release entitlements file must NOT contain get-task-allow: {entitlements}")

    out_dir = args.out_dir.resolve()
    if out_dir.exists():
        if args.clean_out:
            shutil.rmtree(out_dir)
        else:
            raise SystemExit(f"Output directory already exists (pass --clean-out to replace): {out_dir}")
    out_dir.mkdir(parents=True)

    logs_dir = out_dir / "logs"
    runner = Runner(logs_dir)

    info = plistlib.loads((src_app / "Contents" / "Info.plist").read_bytes())
    version = args.version or str(info["CFBundleShortVersionString"])
    build = str(info["CFBundleVersion"])
    min_macos = str(info.get("LSMinimumSystemVersion", "15.0"))
    source_commit = args.source_commit or git_head_commit(repo_dir)
    # Refuse stale/absent notes before copying, signing or contacting notarization.
    import mac_whats_new
    if source_commit != mac_whats_new.source_identity(repo_dir):
        raise SystemExit("--source-commit must identify the clean current release source")
    if version != str(info["CFBundleShortVersionString"]):
        raise SystemExit("--version must match the compiled app version")
    notes = mac_whats_new.verify_for_signing(src_app, source_commit, repo=repo_dir)

    work_app = out_dir / "Violet Agent.app"
    dmg_name = f"Violet-Agent-{version}-macos-{args.arch}.dmg"
    dmg_path = out_dir / dmg_name
    sha_path = out_dir / f"{dmg_name}.sha256"
    meta_path = out_dir / "release-metadata.json"

    print(f"[release] Cloning {src_app} -> {work_app}")
    t_cp = time.time()
    clone_dir(src_app, work_app)
    runner.steps.append({"step": "copy-app", "returncode": 0, "seconds": round(time.time() - t_cp, 2)})
    (logs_dir / "steps.json").write_text(json.dumps(runner.steps, indent=2) + "\n", encoding="utf-8")

    # Write deterministic helper entitlements to logs_dir for full auditability
    codex_ent_path = logs_dir / "codex-helper.entitlements"
    codex_ent_path.write_text(CODEX_ENTITLEMENTS_PLIST, encoding="utf-8")
    rustc_ent_path = logs_dir / "rustc-helper.entitlements"
    rustc_ent_path.write_text(RUSTC_ENTITLEMENTS_PLIST, encoding="utf-8")

    # Sign inside-out (strips main binary debug symbols, clears xattrs, signs Mach-Os -> bundles -> app)
    print("[release] Stripping debug symbols, clearing xattrs, and signing inside-out...")
    sign_info = sign_bundle_inside_out(
        runner,
        work_app,
        args.identity,
        entitlements,
        codex_ent_path,
        rustc_entitlements=rustc_ent_path,
    )

    # Scan signed bundle (checks Info.plist, no dev paths, dylibs, signatures, entitlements, xattrs)
    print("[release] Scanning signed bundle...")
    signed_scan = scan_bundle(
        work_app,
        expected_bundle_id=args.bundle_id,
        expected_arch=args.arch,
        team_id=args.team_id,
        verify_signed=True,
        allow_resource_macho=args.allow_resource_macho,
        extra_forbidden_terms=[],
        allow_guest_image_paths=args.allow_guest_image_paths,
    )
    (logs_dir / "signed-scan.json").write_text(json.dumps(signed_scan, indent=2) + "\n", encoding="utf-8")
    if not signed_scan["passed"]:
        raise SystemExit("Signed bundle scan FAILED:\n  " + "\n  ".join(signed_scan["problems"]))
    print(
        f"[release] Signed bundle scan PASSED: {signed_scan['file_count']} files, "
        f"{signed_scan['macho_count']} Mach-Os verified"
    )

    # Smoke-test re-signed bundled CLI helpers right away
    smoke = smoke_test_helpers(runner, work_app)
    for item in smoke:
        print(f"[release] Helper smoke OK: {item['binary']} -> {item['version_output']}")

    notary_app_id = None
    notary_dmg_id = None
    notary_app_issues = []
    notary_dmg_issues = []

    if not args.skip_notarize and not args.single_notarize:
        auth_args = build_auth_args(args)
        app_zip = out_dir / f"Violet-Agent-{version}-notary-upload.zip"
        print(f"[release] Archiving app for notarization: {app_zip.name}")
        if args.notary_zip == "zip1":
            runner.run("zip-app", ["zip", "-1", "-r", "-q", "-y", str(app_zip), work_app.name], cwd=work_app.parent)
        else:
            runner.run("zip-app", ["ditto", "-c", "-k", "--keepParent", str(work_app), str(app_zip)])
        app_sub, app_log = notarize_and_fetch_log(runner, "notary-app", app_zip, auth_args, logs_dir)
        notary_app_id = app_sub.get("id")
        notary_app_issues = app_log.get("issues") or []
        app_zip.unlink()

        print("[release] Stapling notarization ticket to Violet Agent.app...")
        runner.run("staple-app", ["xcrun", "stapler", "staple", str(work_app)])
        runner.run("validate-staple-app", ["xcrun", "stapler", "validate", str(work_app)])
    elif not args.skip_notarize:
        auth_args = build_auth_args(args)

    # Package DMG containing the Violet Agent.app + Applications drop link
    dmgbuild_bin = find_dmgbuild(args.dmgbuild)
    print(f"[release] Building DMG {dmg_name} ({args.dmg_format})...")
    dmg_tool_used = create_dmg(runner, work_app, dmg_path, out_dir, dmgbuild_bin, dmg_format=args.dmg_format)
    print(f"[release] DMG built via {dmg_tool_used}: {dmg_path.stat().st_size / (1024*1024):.2f} MiB")

    # Sign DMG
    print("[release] Signing DMG with Developer ID...")
    runner.run("sign-dmg", ["codesign", "--force", "--sign", args.identity, "--timestamp", str(dmg_path)], retries=4)

    verify_summary = {}
    if not args.skip_notarize:
        dmg_sub, dmg_log = notarize_and_fetch_log(runner, "notary-dmg", dmg_path, auth_args, logs_dir)
        notary_dmg_id = dmg_sub.get("id")
        notary_dmg_issues = dmg_log.get("issues") or []

        print("[release] Stapling notarization ticket to DMG...")
        runner.run("staple-dmg", ["xcrun", "stapler", "staple", str(dmg_path)])

        print("[release] Running exhaustive post-staple verification (DMG + mounted inside-DMG app)...")
        verify_summary = verify_dmg_and_inside_app(
            runner,
            dmg_path,
            args.bundle_id,
            args.arch,
            args.team_id,
            args.allow_resource_macho,
            logs_dir,
            single_notarize=args.single_notarize,
        )

    dmg_sha = sha256_file(dmg_path)
    dmg_size = dmg_path.stat().st_size
    sha_path.write_text(f"{dmg_sha}  {dmg_name}\n", encoding="utf-8")

    metadata = {
        "product": "Violet Agent",
        "bundle_id": args.bundle_id,
        "version": version,
        "build": build,
        "platform": "macos",
        "arch": args.arch,
        "min_macos": min_macos,
        "source_commit": source_commit,
        "whats_new": {"baseline": notes["baseline"], "features": len(notes["features"])},
        "filename": dmg_name,
        "sha256": dmg_sha,
        "size_bytes": dmg_size,
        "notarization_mode": "skipped" if args.skip_notarize else ("single-dmg" if args.single_notarize else "dual-app-and-dmg"),
        "notarization_id": notary_dmg_id,
        "notary_app_id": notary_app_id,
        "notary_dmg_id": notary_dmg_id,
        "notary_app_issues": notary_app_issues,
        "notary_dmg_issues": notary_dmg_issues,
        "team_id": args.team_id,
        "signing_identity_sha1": args.identity,
        "dmg_format": args.dmg_format,
        "dmg_tool": dmg_tool_used,
        "signed_nested_machos": sign_info["nested_machos_signed"],
        "signed_nested_bundles": sign_info["nested_bundles_signed"],
        "verification": verify_summary,
        "published_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    meta_path.write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")

    print("\n=== RELEASE ARTIFACTS READY ===")
    print(f"DMG:      {dmg_path} ({dmg_size} bytes)")
    print(f"SHA-256:  {dmg_sha}")
    print(f"Checksum: {sha_path}")
    print(f"Metadata: {meta_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
