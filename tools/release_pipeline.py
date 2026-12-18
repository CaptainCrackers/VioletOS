#!/usr/bin/env python3
"""Unified parallel release and verification orchestrator for VioletOS + Violet Agent (macOS).

Runs independent stages in parallel cleanly:
  - Stage 1 (parallel fan-out):
      * Mac Release build (`xcodegen` stamp + `xcodebuild` w/ VIOLET_SKIP_XCODE_BUNDLE_SCRIPTS=1)
      * Parallel staging of Sparkle, CLIs, Shield (.mlmodelc), and QEMU emulator
      * Optional host unit tests (`make test-unit`) and AArch64 QEMU guest image (`make qemu-image`)
  - Stage 2:
      * Single-pass APFS assembly (`assemble_release_app.py assemble`)
      * Inside-out signing, bundle scan, DMG packaging, and notarization (`sign_and_notarize_macos.py`)
      * Signed Sparkle appcast generation (`generate_appcast.py`)
      * Safe R2 dry-run / mock or confirmed atomic multipart upload (`publish_r2.py`)
  - Stage 3 (parallel verification):
      * Mac release script unit tests (`companion/mac/scripts`)
      * Optional live Sparkle updater staging scenarios 1-5 (`test_staging_update.py`)

Separates controllable local execution time from uncontrollable external waits (Apple notarization
queues, WAN R2 uploads) in a JSON summary report. Never submits to Apple notarization or touches
production R2 unless explicit live flags and confirmation guards are passed.
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import fcntl
import glob
import json
import os
import plistlib
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

TOOLS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TOOLS_DIR.parent
MAC_DIR = REPO_ROOT / "companion" / "mac"
MAC_SCRIPTS = MAC_DIR / "scripts"

DEFAULT_SPARKLE_PUBLIC_KEY = "V7WLxh8CtcT3P/8WCpCcBxxtrWmK/6rLcwagxslgPcg="
DEFAULT_IDENTITY = "6E1739CEBD219E54CDA4421ABE2496ADBBA3A4FF"
DEFAULT_CPU_LOCK = "/tmp/violet-speed-cpu.lock"
NOTARY_EXTERNAL_STEPS = frozenset({"notary-app", "notary-dmg", "notary-app-log", "notary-dmg-log"})


def _toolchain_env() -> dict[str, str]:
    """Augment PATH with local pinned Rust/CMake/Ninja toolchains when non-login shells omit them."""
    env = os.environ.copy()
    extras: list[str] = []
    if not shutil.which("ninja"):
        sdk_cmakes = sorted(glob.glob(str(Path.home() / "Library" / "Android" / "sdk" / "cmake" / "*" / "bin")))
        if sdk_cmakes:
            extras.append(sdk_cmakes[-1])
    if not shutil.which("rustc"):
        for pat in (
            str(REPO_ROOT / "build" / "*" / "rustup" / "toolchains" / "1.91.1-*" / "bin"),
            str(REPO_ROOT.parent / "VioletOS" / "build" / "host-tools" / "rustup" / "toolchains" / "1.91.1-*" / "bin"),
            str(REPO_ROOT / "build" / "*" / "rustup" / "toolchains" / "*" / "bin"),
            str(REPO_ROOT.parent / "VioletOS" / "build" / "host-tools" / "rustup" / "toolchains" / "*" / "bin"),
        ):
            hits = sorted(glob.glob(pat))
            if hits:
                extras.append(hits[0])
                break
    for std_dir in ("/opt/homebrew/bin", "/usr/local/bin"):
        if os.path.isdir(std_dir):
            extras.append(std_dir)
    if extras:
        cur = env.get("PATH", "").split(os.pathsep) if env.get("PATH") else []
        merged = [p for p in extras if p not in cur] + cur
        env["PATH"] = os.pathsep.join(merged)
    return env


def _find_xcodegen(explicit: Path | None) -> Path | None:
    if explicit and explicit.is_file():
        return explicit
    which = shutil.which("xcodegen")
    if which:
        return Path(which)
    for cand in (
        REPO_ROOT / "build" / "xcodegen" / "xcodegen" / "bin" / "xcodegen",
        REPO_ROOT.parent / "VioletOS" / "build" / "xcodegen" / "xcodegen" / "bin" / "xcodegen",
    ):
        if cand.is_file():
            return cand
    return None


def _run_step(
    name: str,
    cmd: list[str],
    *,
    env: dict[str, str] | None = None,
    cwd: Path | None = None,
) -> dict[str, Any]:
    t0 = time.monotonic()
    r = subprocess.run(
        [str(c) for c in cmd],
        cwd=str(cwd or REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
    )
    elapsed = round(time.monotonic() - t0, 3)
    return {
        "step": name,
        "cmd": [str(c) for c in cmd],
        "returncode": r.returncode,
        "seconds": elapsed,
        "stdout_tail": "\n".join(r.stdout.splitlines()[-25:]) if r.returncode != 0 else "",
        "stderr_tail": "\n".join(r.stderr.splitlines()[-25:]) if r.returncode != 0 else "",
    }


def _make_ephemeral_ed_key(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    seed_b64 = base64.b64encode(os.urandom(32)).decode("ascii")
    path.write_text(seed_b64 + "\n", encoding="utf-8")
    path.chmod(0o600)
    return path


def _read_external_notary_seconds(steps_path: Path) -> tuple[list[dict[str, Any]], float]:
    if not steps_path.is_file():
        return [], 0.0
    steps = json.loads(steps_path.read_text(encoding="utf-8"))
    external_sec = sum(float(item.get("seconds", 0.0)) for item in steps if item.get("step") in NOTARY_EXTERNAL_STEPS)
    return steps, round(external_sec, 3)


def run_pipeline(args: argparse.Namespace) -> dict[str, Any]:
    sys.path.insert(0, str(MAC_SCRIPTS))
    import mac_whats_new
    release_source = mac_whats_new.source_identity(REPO_ROOT)
    t_pipeline_start = time.monotonic()
    build_dir = REPO_ROOT / "build"
    derived_data = Path(args.derived_data).resolve()
    spm_packages = Path(args.spm_packages).resolve()
    xcode_cas = Path(args.xcode_cas).resolve()
    out_dir = Path(args.dist_dir).resolve()
    assembled_app = build_dir / "release-mac" / "Violet Agent.app"
    sparkle_stage = build_dir / "sparkle"
    cli_archives = build_dir / "cli-archives"
    shield_stage = build_dir / "shield"
    emulator_cache = build_dir / "emulator-cache"
    emulator_image_dir = build_dir / "sel4" / "mac-emulator"

    if args.cold:
        shutil.rmtree(derived_data, ignore_errors=True)
        shutil.rmtree(out_dir, ignore_errors=True)
        shutil.rmtree(assembled_app, ignore_errors=True)
        if args.cold_cas:
            shutil.rmtree(xcode_cas, ignore_errors=True)

    fetch_args = ["--fetch"] if args.fetch else []
    xcodegen_bin = _find_xcodegen(args.xcodegen)
    if xcodegen_bin is None and not (MAC_DIR / "VioletAgent.xcodeproj" / "project.pbxproj").is_file():
        raise SystemExit("xcodegen not found and VioletAgent.xcodeproj missing")

    stage1_results: dict[str, dict[str, Any]] = {}

    def _job_mac_compile(sparkle_fut: concurrent.futures.Future) -> dict[str, Any]:
        # Sparkle.framework + LICENSE-Sparkle.txt must be staged before xcodegen/xcodebuild link/embed them.
        sp_res = sparkle_fut.result()
        if sp_res.get("returncode", 0) != 0:
            return {"step": "xcodebuild", "returncode": sp_res["returncode"], "seconds": 0.0, "stderr_tail": "Aborted: stage-sparkle failed"}
        # 1a. Run xcodegen stamp first (sequentially before xcodebuild)
        xg_cmd = [sys.executable, str(MAC_SCRIPTS / "assemble_release_app.py"), "xcodegen", "--mac-dir", str(MAC_DIR)]
        if xcodegen_bin:
            xg_cmd += ["--xcodegen", str(xcodegen_bin)]
        xg_res = _run_step("xcodegen", xg_cmd)
        if xg_res["returncode"] != 0:
            return xg_res

        env = _toolchain_env()
        env["VIOLET_SKIP_XCODE_BUNDLE_SCRIPTS"] = "1"
        env["VIOLET_AGENT_ENTITLEMENTS_FILE"] = "VioletAgent/VioletAgent.entitlements"
        xb_cmd = [
            "xcodebuild",
            "-project", str(MAC_DIR / "VioletAgent.xcodeproj"),
            "-scheme", "VioletAgent",
            "-configuration", "Release",
            "-destination", "platform=macOS,arch=arm64",
            "-derivedDataPath", str(derived_data),
            "-clonedSourcePackagesDirPath", str(spm_packages),
            "ARCHS=arm64",
            "ONLY_ACTIVE_ARCH=NO",
            f"SWIFT_COMPILATION_MODE={args.swift_mode}",
            "CODE_SIGNING_ALLOWED=NO",
        ]
        if (MAC_DIR / "Package.resolved").is_file():
            xb_cmd.append("-onlyUsePackageVersionsFromResolvedFile")
        if args.enable_xcode_cas:
            xcode_cas.mkdir(parents=True, exist_ok=True)
            xb_cmd += [
                f"COMPILATION_CACHE_CAS_PATH={xcode_cas}",
                "COMPILATION_CACHE_ENABLE_CACHING=YES",
            ]
        if args.swift_num_threads > 0 and args.swift_mode == "wholemodule":
            xb_cmd.append(f"OTHER_SWIFT_FLAGS=$(inherited) -num-threads {args.swift_num_threads}")
        xb_cmd.append("build")
        xb_res = _run_step("xcodebuild", xb_cmd, env=env)
        xb_res["substeps"] = [xg_res]
        return xb_res

    def _job_stage_sparkle() -> dict[str, Any]:
        return _run_step(
            "stage-sparkle",
            [sys.executable, str(MAC_SCRIPTS / "sparkle_framework.py"), "stage", str(sparkle_stage), *fetch_args, "--tools"],
        )

    def _job_stage_shield() -> dict[str, Any]:
        env = os.environ.copy()
        if args.shield_skip:
            env["VIOLET_SHIELD_SKIP"] = "1"
        return _run_step(
            "stage-shield",
            [sys.executable, str(MAC_SCRIPTS / "shield_models.py"), "stage", str(shield_stage), *fetch_args],
            env=env,
        )

    def _job_stage_emulator() -> dict[str, Any]:
        if args.no_emulator:
            return {"step": "stage-emulator", "returncode": 0, "seconds": 0.0, "skipped": True}
        return _run_step(
            "stage-emulator",
            [sys.executable, str(MAC_SCRIPTS / "bundle_emulator.py"), "stage", str(emulator_cache)],
        )

    def _job_unit_tests() -> dict[str, Any]:
        return _run_step("unit-tests", ["make", "test-unit"], env=_toolchain_env())

    def _job_qemu_image() -> dict[str, Any]:
        return _run_step("qemu-image", ["make", "mac-emulator-image"], env=_toolchain_env())

    # Stage 1: Execute independent preparation & build jobs concurrently
    stage1_t0 = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        sparkle_fut = pool.submit(_job_stage_sparkle)
        futs: dict[str, concurrent.futures.Future] = {
            "stage_sparkle": sparkle_fut,
            "mac_compile": pool.submit(_job_mac_compile, sparkle_fut),
            "stage_shield": pool.submit(_job_stage_shield),
            "stage_emulator": pool.submit(_job_stage_emulator),
        }
        if not args.mac_only:
            if not args.skip_unit:
                futs["unit_tests"] = pool.submit(_job_unit_tests)
            if not args.skip_qemu_build:
                futs["qemu_image"] = pool.submit(_job_qemu_image)
        for key, fut in futs.items():
            stage1_results[key] = fut.result()

    stage1_wall = round(time.monotonic() - stage1_t0, 3)
    failed_s1 = [k for k, v in stage1_results.items() if v.get("returncode", 0) != 0]
    if failed_s1:
        for k in failed_s1:
            print(f"[pipeline] Stage 1 FAILED ({k}):\n{stage1_results[k].get('stdout_tail')}\n{stage1_results[k].get('stderr_tail')}", file=sys.stderr)
        return {
            "passed": False,
            "failed_stage": "stage1",
            "failed_jobs": failed_s1,
            "stage1": stage1_results,
            "stage1_wall_seconds": stage1_wall,
        }

    built_app = derived_data / "Build" / "Products" / "Release" / "Violet Agent.app"
    if not built_app.is_dir():
        raise SystemExit(f"Built Release app not found at {built_app}")

    mac_whats_new.stamp_build(built_app, release_source, repo=REPO_ROOT)

    # Stage 2a: Single-pass APFS assembly (skipping intermediate ad-hoc sign when sign_and_notarize_macos signs inside-out!)
    asm_cmd = [
        sys.executable,
        str(MAC_SCRIPTS / "assemble_release_app.py"),
        "assemble",
        "--built-app", str(built_app),
        "--out-app", str(assembled_app),
        "--repo-root", str(REPO_ROOT),
        "--sparkle-stage", str(sparkle_stage),
        "--public-ed-key", args.public_ed_key,
        "--cli-archives", str(cli_archives),
        "--shield-stage", str(shield_stage),
        "--skip-codesign",
    ]
    if args.fetch:
        asm_cmd.append("--fetch")
    if args.no_emulator:
        asm_cmd.append("--no-emulator")
    else:
        asm_cmd += ["--emulator-cache", str(emulator_cache), "--emulator-image-dir", str(emulator_image_dir)]
    asm_res = _run_step("assemble-app", asm_cmd)
    if asm_res["returncode"] != 0:
        print(asm_res["stdout_tail"], asm_res["stderr_tail"], file=sys.stderr)
        return {"passed": False, "failed_stage": "assemble", "stage1": stage1_results, "assemble": asm_res}

    # Stage 2b: Sign inside-out, scan bundle, DMG package, (optional) notarization
    if args.notarize and not args.confirm_notarize:
        raise SystemExit("Refusing to submit to Apple notarization without --confirm-notarize")
    sign_cmd = [
        sys.executable,
        str(MAC_SCRIPTS / "sign_and_notarize_macos.py"),
        "--app", str(assembled_app),
        "--out-dir", str(out_dir),
        "--identity", args.identity,
        "--dmg-format", args.dmg_format,
        "--notary-zip", args.notary_zip,
        "--clean-out",
    ]
    if args.single_notarize:
        sign_cmd.append("--single-notarize")
    if args.allow_guest_image_paths:
        sign_cmd.append("--allow-guest-image-paths")
    if not args.notarize:
        sign_cmd.append("--skip-notarize")

    sign_res = _run_step("sign-and-package", sign_cmd)
    if sign_res["returncode"] != 0:
        print(sign_res["stdout_tail"], sign_res["stderr_tail"], file=sys.stderr)
        return {"passed": False, "failed_stage": "sign-and-package", "stage1": stage1_results, "assemble": asm_res, "sign": sign_res}

    substeps, external_notary_sec = _read_external_notary_seconds(out_dir / "logs" / "steps.json")
    sign_local_sec = round(max(0.0, sign_res["seconds"] - external_notary_sec), 3)

    info = plistlib.loads((out_dir / "Violet Agent.app" / "Contents" / "Info.plist").read_bytes())
    version = str(info["CFBundleShortVersionString"])
    dmg_path = out_dir / f"Violet-Agent-{version}-macos-arm64.dmg"
    sha_path = out_dir / f"{dmg_path.name}.sha256"
    meta_path = out_dir / "release-metadata.json"
    appcast_path = out_dir / "appcast.xml"

    # Stage 2c: Generate signed appcast
    ed_key_file = args.ed_key_file
    tmp_ed_key: Path | None = None
    if ed_key_file is None and not args.notarize:
        tmp_ed_key = _make_ephemeral_ed_key(out_dir / "logs" / "ephemeral-sparkle-ed25519.key")
        ed_key_file = tmp_ed_key
    appcast_cmd = [
        sys.executable,
        str(MAC_SCRIPTS / "generate_appcast.py"),
        "--artifact", str(dmg_path),
        "--metadata", str(meta_path),
        "--output", str(appcast_path),
        "--sign-update", str(sparkle_stage / "bin" / "sign_update"),
    ]
    if ed_key_file is not None:
        appcast_cmd += ["--ed-key-file", str(ed_key_file)]
    appcast_res = _run_step("generate-appcast", appcast_cmd)
    if appcast_res["returncode"] != 0:
        print(appcast_res["stdout_tail"], appcast_res["stderr_tail"], file=sys.stderr)
        return {"passed": False, "failed_stage": "generate-appcast", "appcast": appcast_res}

    # Stage 2d: Safe R2 dry-run (never touches live R2 unless explicitly enabled)
    r2_cmd = [
        sys.executable,
        str(MAC_SCRIPTS / "publish_r2.py"),
        "--dmg", str(dmg_path),
        "--sha256", str(sha_path),
        "--metadata", str(meta_path),
        "--appcast", str(appcast_path),
        "--sign-update", str(sparkle_stage / "bin" / "sign_update"),
    ]
    if ed_key_file is not None:
        r2_cmd += ["--ed-key-file", str(ed_key_file)]
    if not args.notarize:
        r2_cmd.append("--allow-unnotarized")
    if args.publish_live:
        if not args.confirm_live_r2:
            raise SystemExit("Refusing live R2 upload without --confirm-live-r2")
        r2_cmd.append("--confirm-live-r2")
    else:
        r2_cmd.append("--dry-run")
    r2_res = _run_step("publish-r2", r2_cmd)
    if r2_res["returncode"] != 0:
        print(r2_res["stdout_tail"], r2_res["stderr_tail"], file=sys.stderr)
        return {"passed": False, "failed_stage": "publish-r2", "publish_r2": r2_res}

    # Stage 3: Verification (runs concurrently)
    verify_results: dict[str, dict[str, Any]] = {}
    stage3_t0 = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        vfuts: dict[str, concurrent.futures.Future] = {
            "mac_script_tests": pool.submit(
                _run_step,
                "mac-script-tests",
                [sys.executable, "-m", "unittest", "discover", "-s", str(MAC_SCRIPTS), "-p", "test_*.py"],
            )
        }
        if args.verify_updater:
            upd_cmd = [
                sys.executable,
                str(MAC_SCRIPTS / "test_staging_update.py"),
                "--app", str(out_dir / "Violet Agent.app"),
                "--identity", args.identity,
                "--dmg-format", args.dmg_format,
            ]
            vfuts["updater_e2e"] = pool.submit(_run_step, "updater-e2e", upd_cmd)
        for k, fut in vfuts.items():
            verify_results[k] = fut.result()
    stage3_wall = round(time.monotonic() - stage3_t0, 3)

    if tmp_ed_key is not None:
        tmp_ed_key.unlink(missing_ok=True)

    failed_s3 = [k for k, v in verify_results.items() if v.get("returncode", 0) != 0]
    total_wall = round(time.monotonic() - t_pipeline_start, 3)
    controllable_wall = round(total_wall - external_notary_sec, 3)

    report = {
        "passed": len(failed_s3) == 0,
        "mode": "cold" if args.cold else "warm",
        "mac_only": args.mac_only,
        "swift_mode": args.swift_mode,
        "enable_xcode_cas": args.enable_xcode_cas,
        "dmg_format": args.dmg_format,
        "notarize": args.notarize,
        "single_notarize": args.single_notarize,
        "total_wall_seconds": total_wall,
        "controllable_local_seconds": controllable_wall,
        "uncontrollable_external_notary_seconds": external_notary_sec,
        "stage1_wall_seconds": stage1_wall,
        "stage1": {k: {"seconds": v.get("seconds"), "returncode": v.get("returncode")} for k, v in stage1_results.items()},
        "assemble_seconds": asm_res["seconds"],
        "sign_and_package_seconds": sign_res["seconds"],
        "sign_local_steps_seconds": sign_local_sec,
        "sign_substeps": substeps,
        "appcast_seconds": appcast_res["seconds"],
        "publish_r2_seconds": r2_res["seconds"],
        "stage3_wall_seconds": stage3_wall,
        "verification": {k: {"seconds": v.get("seconds"), "returncode": v.get("returncode")} for k, v in verify_results.items()},
        "failed_verification": failed_s3,
        "dmg_path": str(dmg_path),
        "dmg_size_bytes": dmg_path.stat().st_size,
    }
    (out_dir / "logs" / "pipeline-summary.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--mac-only", action="store_true", help="Skip make test-unit and make qemu-image (Mac pipeline only)")
    ap.add_argument("--skip-unit", action="store_true", help="Skip make test-unit")
    ap.add_argument("--skip-qemu-build", action="store_true", help="Skip make qemu-image (reuse staged build/sel4/qemu-aarch64)")
    ap.add_argument("--no-emulator", action="store_true", help="Do not bundle QEMU emulator into Violet Agent.app")
    ap.add_argument("--cold", action="store_true", help="Clean DerivedData and dist output before running")
    ap.add_argument("--cold-cas", action="store_true", help="Also clear Xcode CompilationCache CAS when --cold is set")
    ap.add_argument("--fetch", action="store_true", help="Allow fetching Sparkle/CLIs/Shield assets if not staged")
    ap.add_argument("--shield-skip", action="store_true", help="Set VIOLET_SHIELD_SKIP=1")
    ap.add_argument("--derived-data", type=Path, default=REPO_ROOT / "build" / "release-mac-derived")
    ap.add_argument("--spm-packages", type=Path, default=REPO_ROOT / "build" / "spm-packages")
    ap.add_argument("--xcode-cas", type=Path, default=REPO_ROOT / "build" / "xcode-cas")
    ap.add_argument("--dist-dir", type=Path, default=REPO_ROOT / "build" / "release-mac" / "dist")
    ap.add_argument("--xcodegen", type=Path, default=None)
    ap.add_argument("--swift-mode", choices=("wholemodule", "incremental"), default="wholemodule")
    ap.add_argument("--swift-num-threads", type=int, default=8)
    ap.add_argument("--disable-xcode-cas", dest="enable_xcode_cas", action="store_false", default=True)
    ap.add_argument("--identity", default=DEFAULT_IDENTITY)
    ap.add_argument("--public-ed-key", default=DEFAULT_SPARKLE_PUBLIC_KEY)
    ap.add_argument("--ed-key-file", type=Path, default=None)
    ap.add_argument("--dmg-format", choices=("ULFO", "UDZO"), default="ULFO")
    ap.add_argument("--notary-zip", choices=("zip1", "ditto"), default="zip1")
    ap.add_argument("--single-notarize", action="store_true")
    ap.add_argument("--allow-guest-image-paths", action="store_true")
    ap.add_argument("--notarize", action="store_true", help="Submit to Apple notarization (requires --confirm-notarize)")
    ap.add_argument("--confirm-notarize", action="store_true")
    ap.add_argument("--publish-live", action="store_true", help="Upload to live R2 (requires --confirm-live-r2)")
    ap.add_argument("--confirm-live-r2", action="store_true")
    ap.add_argument("--verify-updater", action="store_true", help="Run live Sparkle test_staging_update.py Scenarios 1-5")
    ap.add_argument("--cpu-lock", default=DEFAULT_CPU_LOCK, help="flock path to serialize CPU benchmarks")
    ap.add_argument("--no-cpu-lock", action="store_true")
    args = ap.parse_args(argv)
    if args.notarize and not args.confirm_notarize:
        raise SystemExit("Refusing to submit to Apple notarization without --confirm-notarize")
    if args.publish_live and not args.confirm_live_r2:
        raise SystemExit("Refusing live R2 upload without --confirm-live-r2")

    if args.no_cpu_lock:
        report = run_pipeline(args)
    else:
        with open(args.cpu_lock, "w", encoding="utf-8") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            report = run_pipeline(args)

    print(json.dumps(report, indent=2))
    return 0 if report.get("passed") else 1


if __name__ == "__main__":
    raise SystemExit(main())
