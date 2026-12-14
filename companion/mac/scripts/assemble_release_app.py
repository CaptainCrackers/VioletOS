#!/usr/bin/env python3
"""Single-pass APFS copy-on-write assembler for Violet Agent.app (and XcodeGen stamp helper).

Eliminates redundant Xcode PhaseScriptExecution copies, DerivedData resource signing,
double Sparkle extractions, and intermediate ad-hoc signing passes when packaging releases.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))

import bundle_emulator  # noqa: E402
import bundle_runtime  # noqa: E402
import companion_accounts  # noqa: E402
import shield_models  # noqa: E402
import sign_and_notarize_macos as snm  # noqa: E402
import sparkle_framework  # noqa: E402
import mac_whats_new  # noqa: E402
from mac_build_utils import clear_xattrs, clone_dir, sha256_file  # noqa: E402

try:
    import bundle_toolchain  # type: ignore[import-not-found]  # noqa: E402
except ImportError:
    bundle_toolchain = None  # type: ignore[assignment]


def ensure_xcodeproj(mac_dir: Path, xcodegen_bin: Path | None) -> bool:
    """Run xcodegen only when project.yml, source file list, or xcodegen binary changed."""
    mac_dir = mac_dir.resolve()
    xcodeproj = mac_dir / "VioletAgent.xcodeproj"
    pbxproj = xcodeproj / "project.pbxproj"
    stamp_path = xcodeproj / ".xcodegen-stamp.json"
    pkg_resolved_src = mac_dir / "Package.resolved"
    pkg_resolved_dst = xcodeproj / "project.xcworkspace" / "xcshareddata" / "swiftpm" / "Package.resolved"

    h = hashlib.sha256()
    h.update(sha256_file(mac_dir / "project.yml").encode("utf-8"))
    sources_root = mac_dir / "VioletAgent"
    rel_files = sorted(
        p.relative_to(mac_dir).as_posix()
        for p in sources_root.rglob("*")
        if p.is_file() and not p.name.startswith(".")
    )
    for extra in (
        mac_dir.parent / "ios" / "App" / "Socks5Server.swift",
        mac_dir / "scripts" / "publishing_account.py",
    ):
        if extra.is_file():
            rel_files.append(str(extra.relative_to(mac_dir.parent)))
    h.update("\n".join(rel_files).encode("utf-8"))
    sparkle_lic = mac_dir.parents[1] / "build" / "sparkle" / "LICENSE-Sparkle.txt"
    h.update(f"\nsparkle_lic:{sparkle_lic.is_file()}".encode("utf-8"))
    xg_ver = ""
    if xcodegen_bin and xcodegen_bin.is_file():
        r = subprocess.run([str(xcodegen_bin), "--version"], capture_output=True, text=True)
        xg_ver = r.stdout.strip()
    h.update(f"\nxcodegen:{xg_ver}".encode("utf-8"))
    key = h.hexdigest()

    regenerated = False
    if (
        pbxproj.is_file()
        and stamp_path.is_file()
        and _read_stamp_key(stamp_path) == key
    ):
        pass
    elif xcodegen_bin and xcodegen_bin.is_file():
        subprocess.run([str(xcodegen_bin), "generate"], cwd=str(mac_dir), check=True)
        stamp_path.write_text(json.dumps({"stamp": key, "xcodegen": xg_ver}, indent=2) + "\n", encoding="utf-8")
        regenerated = True
    elif not pbxproj.is_file():
        raise SystemExit(f"Missing {pbxproj} and xcodegen binary not found")

    if pkg_resolved_src.is_file():
        if not pkg_resolved_dst.is_file() or pkg_resolved_dst.read_bytes() != pkg_resolved_src.read_bytes():
            pkg_resolved_dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(pkg_resolved_src, pkg_resolved_dst)
    return regenerated


def _read_stamp_key(path: Path) -> str:
    try:
        return str(json.loads(path.read_text(encoding="utf-8")).get("stamp", ""))
    except Exception:
        return ""


def assemble_app(
    *,
    built_app: Path,
    out_app: Path,
    repo_root: Path,
    sparkle_stage: Path,
    public_ed_key: str,
    cli_archives: Path,
    shield_stage: Path,
    emulator_cache: Path | None,
    emulator_image_dir: Path | None,
    bundle_emulator_flag: bool = True,
    toolchain_cache: Path | None = None,
    bundle_toolchain_flag: bool = True,
    fetch: bool = False,
    sign_identity: str = "-",
    skip_codesign: bool = False,
    entitlements: Path | None = None,
    preview_bundle_id: str | None = None,
    preview_display_name: str | None = None,
    preview_profile: str | None = None,
) -> None:
    built_app = built_app.resolve()
    out_app = out_app.resolve()
    repo_root = repo_root.resolve()
    out_app.parent.mkdir(parents=True, exist_ok=True)

    # 1. APFS clone compiled app skeleton (strips any stale bundled payload before clean single-pass assembly)
    clone_dir(built_app, out_app)
    clear_xattrs(out_app)

    res_dir = out_app / "Contents" / "Resources"
    helpers_dir = out_app / "Contents" / "Helpers"
    res_dir.mkdir(parents=True, exist_ok=True)
    helpers_dir.mkdir(parents=True, exist_ok=True)

    # Clean stale CLI archives/binaries from Resources/Helpers before fresh clone
    for pattern in ("codex-*", "gh-*", "gh_*.zip"):
        for stale in res_dir.glob(pattern):
            stale.unlink(missing_ok=True)

    # Update Info.plist cleanly (strip VioletRepoPath first; apply preview overrides right before codesign)
    plist_path = out_app / "Contents" / "Info.plist"
    info = plistlib.loads(plist_path.read_bytes())
    info.pop("VioletRepoPath", None)
    plist_path.write_bytes(plistlib.dumps(info))

    # 2. Pre-stage Shield & Emulator caches before parallel assembly if requested
    def _stage_and_bundle_clis() -> None:
        companion_accounts.bundle(res_dir, ["arm64"], helpers=helpers_dir, cache_dir=cli_archives)

    def _stage_and_bundle_shield() -> None:
        rc = shield_models.bundle_assets(
            stage_dir=shield_stage,
            resources_dir=res_dir,
            allow_fetch=fetch,
        )
        if rc != 0:
            raise SystemExit(f"shield_models.bundle_assets failed with rc={rc}")

    def _bundle_rt() -> None:
        bundle_runtime.bundle_runtime(repo_root, res_dir)

    def _embed_sparkle() -> None:
        ns = argparse.Namespace(
            app=out_app,
            archive=None,
            cache_dir=sparkle_stage,
            fetch=fetch,
            public_ed_key=public_ed_key,
            feed_url=sparkle_framework.PRODUCTION_FEED_URL,
            allow_staging=False,
            sign_identity="-",
            entitlements=None,
            skip_codesign=True,
        )
        rc = sparkle_framework.cmd_embed(ns)
        if rc != 0:
            raise SystemExit(f"sparkle_framework.cmd_embed failed with rc={rc}")

    def _bundle_emu() -> None:
        if not bundle_emulator_flag:
            return
        if emulator_cache is None or emulator_image_dir is None or not (emulator_image_dir / "qemu64.json").is_file():
            raise SystemExit(
                f"ERROR: Missing bundled emulator image ({emulator_image_dir}/qemu64.json). "
                "Run 'make qemu-image' or set VIOLET_EMULATOR_IMAGE_DIR (or pass VIOLET_BUNDLE_EMULATOR=0 to opt out)."
            )
        bundle_emulator.bundle_emulator(
            out_app,
            cache_dir=emulator_cache,
            image_dir=emulator_image_dir,
            fetch=fetch,
            sign_identity=None,
            hardened_runtime=False,
            timestamp=False,
        )

    def _bundle_violet_glass() -> None:
        glass_build = repo_root / "companion" / "mac" / "VioletGlass" / "build.sh"
        if not glass_build.is_file():
            return
        glass_out = helpers_dir / "violet-glass"
        subprocess.run(["bash", str(glass_build), str(glass_out)], check=True)

    def _bundle_emulator_supervisor() -> None:
        sup_build = repo_root / "companion" / "mac" / "EmulatorSupervisor" / "build.sh"
        if not sup_build.is_file():
            return
        sup_out = helpers_dir / "emulator-supervisor"
        subprocess.run(["bash", str(sup_build), str(sup_out)], check=True)

    def _bundle_toolchain() -> None:
        if not bundle_toolchain_flag:
            return
        if bundle_toolchain is None:
            raise SystemExit(
                "ERROR: companion/mac/scripts/bundle_toolchain.py is not available yet "
                "(pass --no-toolchain or VIOLET_BUNDLE_TOOLCHAIN=0 to opt out)."
            )
        if (
            toolchain_cache is None
            or not toolchain_cache.exists()
            or (toolchain_cache.is_dir() and not (toolchain_cache / "manifest.json").is_file())
        ):
            raise SystemExit(
                f"ERROR: Missing bundled hermetic toolchain ({toolchain_cache}). "
                "Run '/usr/bin/python3 companion/mac/scripts/bundle_toolchain.py stage' "
                "or set VIOLET_TOOLCHAIN_CACHE (or pass VIOLET_BUNDLE_TOOLCHAIN=0 / --no-toolchain to opt out)."
            )
        bundle_toolchain.bundle_into_app(out_app, toolchain_cache)

    # Run independent bundle population steps concurrently using APFS clones
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        futs = [
            pool.submit(_stage_and_bundle_clis),
            pool.submit(_stage_and_bundle_shield),
            pool.submit(_bundle_rt),
            pool.submit(_embed_sparkle),
            pool.submit(_bundle_emu),
            pool.submit(_bundle_violet_glass),
            pool.submit(_bundle_emulator_supervisor),
            pool.submit(_bundle_toolchain),
        ]
        for fut in futs:
            fut.result()

    # Ensure Info.plist still has no VioletRepoPath after Sparkle configure_info_plist
    info_after = plistlib.loads(plist_path.read_bytes())
    info_after.pop("VioletRepoPath", None)
    plist_path.write_bytes(plistlib.dumps(info_after))

    # Verify Sparkle config before applying DevPreview bundle ID override
    sp_problems = sparkle_framework.validate_app_bundle(out_app, allow_staging=False, require_sparkle=True)
    if sp_problems:
        raise SystemExit("Sparkle verification failed:\n  - " + "\n  - ".join(sp_problems))

    if preview_bundle_id or preview_display_name or preview_profile:
        if preview_bundle_id:
            info_after["CFBundleIdentifier"] = preview_bundle_id
        if preview_display_name:
            info_after["CFBundleDisplayName"] = preview_display_name
        if preview_profile:
            info_after["VioletAgentProfile"] = preview_profile
        plist_path.write_bytes(plistlib.dumps(info_after))

    # Public release notes are generated and checked before either ad-hoc or Developer ID signing.
    # Preview builds stay repeatable and offline. They may supply a local fixture explicitly.
    if not (preview_bundle_id or preview_profile or preview_display_name):
        baseline_override = os.environ.get("VIOLET_MAC_WHATS_NEW_BASELINE")
        notes_override = os.environ.get("VIOLET_MAC_WHATS_NEW_NOTES")
        mac_whats_new.prepare(
            out_app,
            baseline_path=Path(baseline_override) if baseline_override else None,
            override=Path(notes_override) if notes_override else None,
            verify_live=not bool(baseline_override),
            repo=repo_root,
        )
    clear_xattrs(out_app)

    if not skip_codesign:
        if sign_identity == "-":
            # Staged Sparkle and Emulator binaries are already ad-hoc signed; sign remaining non-signed binaries + app.
            from itertools import groupby

            main_exec = out_app / "Contents" / "MacOS" / info_after["CFBundleExecutable"]
            all_machos, all_bundles = snm.collect_sign_targets(out_app, exclude_files={main_exec})
            adhoc_machos = [
                p
                for p in all_machos
                if "Contents/Frameworks/Sparkle.framework/" not in p.as_posix()
                and "Contents/Helpers/emulator/" not in p.as_posix()
            ]
            adhoc_bundles = [
                b
                for b in all_bundles
                if "Contents/Frameworks/Sparkle.framework" not in b.as_posix()
            ]
            with tempfile.TemporaryDirectory(prefix="violet-adhoc-ent-") as ent_tmp:
                ent_dir = Path(ent_tmp)
                codex_ent = ent_dir / "codex-helper.entitlements"
                codex_ent.write_text(snm.CODEX_ENTITLEMENTS_PLIST, encoding="utf-8")
                rustc_ent = ent_dir / "rustc-helper.entitlements"
                rustc_ent.write_text(snm.RUSTC_ENTITLEMENTS_PLIST, encoding="utf-8")

                def _sign_adhoc_macho(p: Path) -> None:
                    cmd = ["codesign", "--force", "--sign", "-"]
                    rel = p.relative_to(out_app).as_posix()
                    if p.name.startswith("codex") or rel == "Contents/Helpers/node":
                        cmd += ["--entitlements", str(codex_ent)]
                    elif rel in ("Contents/Helpers/toolchain/bin/rustc", "Contents/Helpers/toolchain/bin/python-speech"):
                        cmd += ["--entitlements", str(rustc_ent)]
                    subprocess.run([*cmd, str(p)], check=True, capture_output=True)

                if adhoc_machos:
                    with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(adhoc_machos))) as pool:
                        for _depth, group_iter in groupby(adhoc_machos, key=lambda p: len(p.parts)):
                            list(pool.map(_sign_adhoc_macho, list(group_iter)))

            for _depth, group_iter in groupby(adhoc_bundles, key=lambda p: len(p.parts)):
                for b in group_iter:
                    subprocess.run(["codesign", "--force", "--sign", "-", str(b)], check=True, capture_output=True)

            if (
                bundle_toolchain_flag
                and bundle_toolchain is not None
                and hasattr(bundle_toolchain, "refresh_manifest")
                and (out_app / "Contents" / "Resources" / "toolchain" / "manifest.json").is_file()
            ):
                bundle_toolchain.refresh_manifest(out_app)

            app_cmd = ["codesign", "--force", "--sign", "-"]
            if entitlements:
                app_cmd += ["--entitlements", str(entitlements)]
            subprocess.run([*app_cmd, str(out_app)], check=True, capture_output=True)
        else:
            log_dir = out_app.parent / "sign-logs"
            runner = snm.Runner(log_dir)
            with tempfile.TemporaryDirectory(prefix="violet-devid-ent-") as ent_tmp:
                ent_dir = Path(ent_tmp)
                ce = ent_dir / "codex-helper.entitlements"
                ce.write_text(snm.CODEX_ENTITLEMENTS_PLIST, encoding="utf-8")
                re_path = ent_dir / "rustc-helper.entitlements"
                re_path.write_text(snm.RUSTC_ENTITLEMENTS_PLIST, encoding="utf-8")
                ent = entitlements or (repo_root / "companion" / "mac" / "VioletAgent" / "VioletAgent.entitlements")
                snm.sign_bundle_inside_out(runner, out_app, sign_identity, ent, ce, rustc_entitlements=re_path)

    if not skip_codesign:
        cs_v = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(out_app)], capture_output=True, text=True)
        if cs_v.returncode != 0:
            raise SystemExit(f"codesign --verify failed: {cs_v.stderr.strip()}")
    if bundle_emulator_flag:
        rep = bundle_emulator.verify_bundled_emulator(out_app, skip_codesign=skip_codesign)
        if not rep["passed"]:
            raise SystemExit(f"Emulator verification failed: {rep['problems']}")
    if bundle_toolchain_flag:
        if bundle_toolchain is None:
            raise SystemExit("bundle_toolchain module unavailable")
        tc_rel = getattr(bundle_toolchain, "APP_TOOLCHAIN_REL", "Contents/Helpers/toolchain")
        tc_rep = bundle_toolchain.verify_toolchain(out_app / tc_rel)
        if not tc_rep.get("passed"):
            raise SystemExit(f"Toolchain verification failed: {tc_rep.get('problems')}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Assemble Violet Agent.app or check XcodeGen stamp.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_xg = sub.add_parser("xcodegen", help="Run xcodegen only when project.yml or sources changed")
    p_xg.add_argument("--mac-dir", type=Path, required=True)
    p_xg.add_argument("--xcodegen", type=Path, default=None)

    p_asm = sub.add_parser("assemble", help="Single-pass APFS clone assembly of Release Violet Agent.app")
    p_asm.add_argument("--built-app", type=Path, required=True)
    p_asm.add_argument("--out-app", type=Path, required=True)
    p_asm.add_argument("--repo-root", type=Path, required=True)
    p_asm.add_argument("--sparkle-stage", type=Path, required=True)
    p_asm.add_argument("--public-ed-key", required=True)
    p_asm.add_argument("--cli-archives", type=Path, required=True)
    p_asm.add_argument("--shield-stage", type=Path, required=True)
    p_asm.add_argument("--emulator-cache", type=Path, default=None)
    p_asm.add_argument("--emulator-image-dir", type=Path, default=None)
    p_asm.add_argument("--no-emulator", action="store_true")
    p_asm.add_argument("--toolchain-cache", type=Path, default=None)
    p_asm.add_argument("--no-toolchain", action="store_true")
    p_asm.add_argument("--fetch", action="store_true")
    p_asm.add_argument("--sign-identity", default="-")
    p_asm.add_argument("--skip-codesign", action="store_true")
    p_asm.add_argument("--entitlements", type=Path, default=None)
    p_asm.add_argument("--preview-bundle-id", default=None)
    p_asm.add_argument("--preview-display-name", default=None)
    p_asm.add_argument("--preview-profile", default=None)

    args = ap.parse_args(argv)
    if args.cmd == "xcodegen":
        changed = ensure_xcodeproj(args.mac_dir, args.xcodegen)
        print("xcodegen: regenerated" if changed else "xcodegen: up to date (skipped)")
        return 0
    if args.cmd == "assemble":
        assemble_app(
            built_app=args.built_app,
            out_app=args.out_app,
            repo_root=args.repo_root,
            sparkle_stage=args.sparkle_stage,
            public_ed_key=args.public_ed_key,
            cli_archives=args.cli_archives,
            shield_stage=args.shield_stage,
            emulator_cache=args.emulator_cache,
            emulator_image_dir=args.emulator_image_dir,
            bundle_emulator_flag=not args.no_emulator,
            toolchain_cache=args.toolchain_cache,
            bundle_toolchain_flag=not args.no_toolchain,
            fetch=args.fetch,
            sign_identity=args.sign_identity,
            skip_codesign=args.skip_codesign,
            entitlements=args.entitlements,
            preview_bundle_id=args.preview_bundle_id,
            preview_display_name=args.preview_display_name,
            preview_profile=args.preview_profile,
        )
        print(f"Assembled release app at: {args.out_app}")
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
