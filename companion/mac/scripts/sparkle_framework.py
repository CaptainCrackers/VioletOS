#!/usr/bin/env python3
"""Stage, embed, and validate the pinned Sparkle 2.10.1 framework for Violet Agent.

Reuses the established Lastbook Sparkle packaging invariants, adapted for Violet Agent:
  - SHA-256 verification against companion/mac/scripts/sparkle.lock.json
  - Extracts only Sparkle.framework, LICENSE, and optional CLI tools with tar filter='data'
  - Removes XPCServices (Violet Agent is not sandboxed)
  - Thins Sparkle.framework binaries to arm64
  - Copies Sparkle's MIT LICENSE to Contents/Resources/LICENSE-Sparkle.txt
  - Enforces fail-closed Info.plist settings (SURequireSignedFeed, SUVerifyUpdateBeforeExtraction,
    SUSignedFeedFailureExpirationInterval=0, no automatic silent downloads/installs/profiling)
  - Signs inside-out: Autoupdate -> Updater.app -> Sparkle.framework -> Violet Agent.app
"""
from __future__ import annotations

import argparse
import base64
import fcntl
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path
from urllib.parse import urlsplit

from mac_build_utils import (
    clear_xattrs,
    clone_dir,
    clone_file,
    inspect_macho,
    sha256_file,
)

SCRIPT_DIR = Path(__file__).resolve().parent
LOCK_PATH = SCRIPT_DIR / "sparkle.lock.json"
LICENSE_NAME = "LICENSE-Sparkle.txt"

PRODUCTION_FEED_URL = "https://downloads.tellviolet.com/mac/appcast.xml"
PRODUCTION_HOST = "downloads.tellviolet.com"
BUNDLE_ID = "com.immortal.violet.agent"
STAGING_ALLOW_KEY = "VioletAllowStagingFeed"

REQUIRED_INFO_BOOLS_AND_INTS = {
    "SUEnableAutomaticChecks": False,
    "SUAllowsAutomaticUpdates": False,
    "SUAutomaticallyUpdate": False,
    "SUEnableSystemProfiling": False,
    "SUShowReleaseNotes": False,
    "SUVerifyUpdateBeforeExtraction": True,
    "SURequireSignedFeed": True,
    "SUSignedFeedFailureExpirationInterval": 0,
}

FORBIDDEN_INFO_KEYS = (
    "SUEnableInstallerLauncherService",
    "SUEnableDownloaderService",
    "SUScheduledCheckInterval",
)


def load_lock() -> dict:
    return json.loads(LOCK_PATH.read_text(encoding="utf-8"))


def public_key_ok(value: object) -> bool:
    if not isinstance(value, str) or not value:
        return False
    try:
        return len(base64.b64decode(value, validate=True)) == 32
    except ValueError:
        return False


def feed_url_ok(url: object, allow_staging: bool = False) -> bool:
    if not isinstance(url, str) or not url:
        return False
    if not allow_staging:
        return url == PRODUCTION_FEED_URL
    if url == PRODUCTION_FEED_URL:
        return True
    try:
        parsed = urlsplit(url)
    except ValueError:
        return False
    return (
        parsed.scheme in ("http", "https")
        and parsed.hostname in ("127.0.0.1", "localhost")
        and parsed.username is None
        and parsed.password is None
        and bool(parsed.path)
    )


def verify_archive(archive: Path, lock: dict) -> None:
    version = lock.get("version", "")
    expected_sha = lock.get("sha256", "").lower()
    if not version or len(expected_sha) != 64:
        raise SystemExit("sparkle.lock.json is missing a pinned version or 64-char sha256")
    expected_name = lock["archive"].format(version=version)
    if archive.name != expected_name:
        raise SystemExit(f"{archive.name} does not match pinned archive {expected_name}")
    if not archive.is_file():
        raise SystemExit(f"Sparkle archive not found: {archive}")
    got = sha256_file(archive)
    if got != expected_sha:
        raise SystemExit(f"Sparkle archive SHA-256 {got} does not match pinned {expected_sha}")


def resolve_archive(archive_arg: Path | None, cache_dir: Path, allow_fetch: bool) -> Path:
    lock = load_lock()
    expected_name = lock["archive"].format(version=lock["version"])
    if archive_arg is not None:
        verify_archive(archive_arg, lock)
        return archive_arg

    env_archive = os.environ.get("VIOLET_SPARKLE_ARCHIVE", "").strip()
    if env_archive:
        p = Path(env_archive)
        verify_archive(p, lock)
        return p

    cached = cache_dir / expected_name
    if cached.is_file():
        verify_archive(cached, lock)
        return cached

    if not allow_fetch:
        raise SystemExit(
            f"Pinned Sparkle archive {expected_name} not found at {cached}. "
            f"Set VIOLET_SPARKLE_ARCHIVE or pass --fetch to download and verify it."
        )

    cache_dir.mkdir(parents=True, exist_ok=True)
    url = lock["url"].format(version=lock["version"])
    tmp_fd, tmp_name = tempfile.mkstemp(dir=cache_dir, prefix=".sparkle-", suffix=".tmp")
    os.close(tmp_fd)
    tmp_path = Path(tmp_name)
    try:
        with urllib.request.urlopen(url, timeout=60) as resp, tmp_path.open("wb") as out:
            shutil.copyfileobj(resp, out)
        got = sha256_file(tmp_path)
        expected_sha = lock["sha256"].lower()
        if got != expected_sha:
            raise SystemExit(f"Downloaded Sparkle archive SHA-256 {got} != pinned {expected_sha}")
        os.replace(tmp_path, cached)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise
    verify_archive(cached, lock)
    return cached


def run(*args: str) -> None:
    subprocess.run(list(args), check=True)


def _safe_members(tf: tarfile.TarFile, members: list[tarfile.TarInfo], into: Path) -> None:
    root = into.resolve()
    for m in members:
        clean = m.name.removeprefix("./")
        if not clean or clean.startswith("/") or ".." in Path(clean).parts:
            raise SystemExit(f"Unsafe tar member path: {m.name}")
        if not (m.isfile() or m.isdir() or m.issym()):
            raise SystemExit(f"Unsupported tar member type: {m.name}")
        target = (root / clean).resolve() if not m.issym() else (root / clean).parent.resolve()
        try:
            target.relative_to(root)
        except ValueError:
            raise SystemExit(f"Tar member escapes destination: {m.name}")
        if m.issym():
            if m.linkname.startswith("/"):
                raise SystemExit(f"Absolute symlink not allowed in archive: {m.name} -> {m.linkname}")
            link_target = (root / clean).parent.joinpath(m.linkname).resolve()
            try:
                link_target.relative_to(root)
            except ValueError:
                raise SystemExit(f"Symlink escapes destination: {m.name} -> {m.linkname}")


def extract_sparkle(archive: Path, into: Path, include_tools: bool = False) -> Path:
    with tarfile.open(archive, "r:xz") as tf:
        members = []
        for m in tf.getmembers():
            clean = m.name.removeprefix("./")
            if clean == "LICENSE" or clean.startswith("Sparkle.framework/"):
                members.append(m)
            elif include_tools and clean.startswith("bin/"):
                members.append(m)
        if not any(m.name.removeprefix("./") == "LICENSE" and m.isfile() for m in members):
            raise SystemExit("LICENSE missing from Sparkle archive")
        if not any(m.name.removeprefix("./").startswith("Sparkle.framework/") for m in members):
            raise SystemExit("Sparkle.framework missing from Sparkle archive")
        _safe_members(tf, members, into)
        if hasattr(tarfile, "data_filter"):
            tf.extractall(into, members=members, filter="data")
        else:
            tf.extractall(into, members=members)
    return into / "Sparkle.framework"


def prepare_framework(fw: Path, sign_identity: str | None = "-") -> None:
    version = fw / "Versions" / "Current"
    xpc = version / "XPCServices"
    if xpc.exists():
        shutil.rmtree(xpc.resolve())
    xpc_link = fw / "XPCServices"
    if xpc_link.is_symlink() or xpc_link.exists():
        if xpc_link.is_dir() and not xpc_link.is_symlink():
            shutil.rmtree(xpc_link)
        else:
            xpc_link.unlink()

    for p in sorted(fw.rglob("*")):
        if not p.is_file() or p.is_symlink():
            continue
        minfo = inspect_macho(p)
        if minfo is not None:
            archs = minfo["archs"]
            if "arm64" not in archs:
                raise SystemExit(f"arm64 slice missing in {p}")
            if len(archs) > 1:
                thin = p.with_name(p.name + ".arm64")
                run("/usr/bin/lipo", str(p), "-thin", "arm64", "-output", str(thin))
                thin.chmod(p.stat().st_mode)
                thin.replace(p)

    clear_xattrs(fw)
    if sign_identity:
        sign_sparkle_framework(fw, sign_identity)


def sign_sparkle_framework(fw: Path, sign_identity: str = "-") -> None:
    version = fw / "Versions" / "Current"
    extra = ["--timestamp"] if sign_identity != "-" else []
    for part in (version / "Autoupdate", version / "Updater.app", fw):
        run("/usr/bin/codesign", "--force", "--sign", sign_identity, "--options", "runtime", *extra, str(part))


def configure_info_plist(
    app: Path,
    public_ed_key: str,
    feed_url: str = PRODUCTION_FEED_URL,
    allow_staging: bool = False,
) -> None:
    if not public_key_ok(public_ed_key):
        raise SystemExit("SUPublicEDKey must be a valid base64-encoded 32-byte Ed25519 public key")
    if not feed_url_ok(feed_url, allow_staging=allow_staging):
        raise SystemExit(f"Disallowed SUFeedURL: {feed_url}")

    plist_path = app / "Contents" / "Info.plist"
    info = plistlib.loads(plist_path.read_bytes())
    info["SUFeedURL"] = feed_url
    info["SUPublicEDKey"] = public_ed_key
    for k, v in REQUIRED_INFO_BOOLS_AND_INTS.items():
        info[k] = v
    for k in FORBIDDEN_INFO_KEYS:
        info.pop(k, None)
    if allow_staging:
        info[STAGING_ALLOW_KEY] = True
        ats = dict(info.get("NSAppTransportSecurity") or {})
        ats["NSAllowsLocalNetworking"] = True
        info["NSAppTransportSecurity"] = ats
    else:
        info.pop(STAGING_ALLOW_KEY, None)
    plist_path.write_bytes(plistlib.dumps(info))


def validate_app_bundle(app: Path, allow_staging: bool = False, require_sparkle: bool = True) -> list[str]:
    problems: list[str] = []
    plist_path = app / "Contents" / "Info.plist"
    if not plist_path.is_file():
        return [f"Missing Info.plist at {plist_path}"]

    info = plistlib.loads(plist_path.read_bytes())
    fw = app / "Contents" / "Frameworks" / "Sparkle.framework"
    su_keys = sorted(k for k in info if k.startswith("SU"))

    if not fw.exists():
        if require_sparkle:
            problems.append("Sparkle.framework missing from Contents/Frameworks")
        elif su_keys:
            problems.append(f"Sparkle Info.plist keys present without Sparkle.framework: {su_keys}")
        return problems

    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        problems.append(f"CFBundleIdentifier must be {BUNDLE_ID!r}, got {info.get('CFBundleIdentifier')!r}")

    if not isinstance(info.get("CFBundleVersion"), str) or not info["CFBundleVersion"].strip():
        problems.append("CFBundleVersion is missing or empty")

    if not isinstance(info.get("CFBundleShortVersionString"), str) or not info["CFBundleShortVersionString"].strip():
        problems.append("CFBundleShortVersionString is missing or empty")

    staging_flag = info.get(STAGING_ALLOW_KEY) is True
    if staging_flag and not allow_staging:
        problems.append(f"{STAGING_ALLOW_KEY} must not be set in release builds")

    effective_staging = allow_staging and staging_flag
    if not feed_url_ok(info.get("SUFeedURL"), allow_staging=effective_staging):
        problems.append(f"Invalid SUFeedURL: {info.get('SUFeedURL')!r}")

    if not public_key_ok(info.get("SUPublicEDKey")):
        problems.append("SUPublicEDKey is missing or not a 32-byte base64 Ed25519 public key")

    for k, want in REQUIRED_INFO_BOOLS_AND_INTS.items():
        got = info.get(k)
        if got != want or type(got) is not type(want):
            problems.append(f"Info.plist {k} must be {want!r}, got {got!r}")

    for k in FORBIDDEN_INFO_KEYS:
        if k in info:
            problems.append(f"Info.plist {k} must not be set")

    if any(fw.rglob("*.xpc")):
        problems.append("Sparkle XPCServices must be removed (Violet Agent is not sandboxed)")

    for p in sorted(fw.rglob("*")):
        if not p.is_file() or p.is_symlink():
            continue
        minfo = inspect_macho(p)
        if minfo is not None:
            archs = minfo["archs"]
            if archs != ["arm64"]:
                problems.append(f"Sparkle binary not thinned to arm64: {p.relative_to(app)} ({archs})")

    lic = app / "Contents" / "Resources" / LICENSE_NAME
    if not lic.is_file():
        problems.append(f"Missing Sparkle license: Contents/Resources/{LICENSE_NAME}")

    return problems


def _staged_framework_valid(dest: Path, lock: dict) -> bool:
    stamp = dest / ".sparkle-staged.json"
    fw_dest = dest / "Sparkle.framework"
    lic_dest = dest / LICENSE_NAME
    if not (stamp.is_file() and (fw_dest / "Sparkle").is_file() and lic_dest.is_file() and lic_dest.stat().st_size):
        return False
    try:
        meta = json.loads(stamp.read_text(encoding="utf-8"))
        if meta.get("sha256") != lock["sha256"].lower() or meta.get("version") != lock["version"]:
            return False
    except ValueError:
        return False
    if any(fw_dest.rglob("*.xpc")):
        return False
    for p in fw_dest.rglob("*"):
        if p.is_file() and not p.is_symlink():
            minfo = inspect_macho(p)
            if minfo is not None and minfo["archs"] != ["arm64"]:
                return False
    return True


def cmd_stage(args: argparse.Namespace) -> int:
    dest: Path = args.dest.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    lock = load_lock()
    stamp = dest / ".sparkle-staged.json"
    fw_dest = dest / "Sparkle.framework"
    lic_dest = dest / LICENSE_NAME
    bin_dest = dest / "bin"

    with (dest / ".stage.lock").open("a+") as lock_fh:
        fcntl.flock(lock_fh, fcntl.LOCK_EX)
        if (
            not args.force
            and _staged_framework_valid(dest, lock)
            and (not args.tools or (bin_dest / "sign_update").is_file())
        ):
            print(f"Sparkle {lock['version']} already staged at {dest}")
            return 0

        archive = resolve_archive(args.archive, args.cache_dir or dest, allow_fetch=args.fetch)
        with tempfile.TemporaryDirectory(dir=dest) as tmp:
            tmp_path = Path(tmp)
            fw = extract_sparkle(archive, tmp_path, include_tools=args.tools)
            prepare_framework(fw, sign_identity="-")
            clone_dir(fw, fw_dest)
            lic_dest.write_bytes((tmp_path / "LICENSE").read_bytes())
            lic_dest.chmod(0o644)
            clear_xattrs(fw_dest)
            clear_xattrs(lic_dest)
            if args.tools and (tmp_path / "bin").is_dir():
                clone_dir(tmp_path / "bin", bin_dest)
                clear_xattrs(bin_dest)

        stamp.write_text(
            json.dumps({"version": lock["version"], "sha256": lock["sha256"].lower()}, indent=2) + "\n",
            encoding="utf-8",
        )
        print(f"Staged Sparkle {lock['version']} at {dest}")
        return 0


def cmd_embed(args: argparse.Namespace) -> int:
    app: Path = args.app.resolve()
    if not (app / "Contents" / "Info.plist").is_file():
        raise SystemExit(f"Not an app bundle: {app}")

    cache_dir = args.cache_dir.resolve()
    lock = load_lock()
    fw_dest = app / "Contents" / "Frameworks" / "Sparkle.framework"
    res_dir = app / "Contents" / "Resources"
    fw_dest.parent.mkdir(parents=True, exist_ok=True)
    res_dir.mkdir(parents=True, exist_ok=True)

    # Fast path: reuse verified staged Sparkle.framework via instant APFS clone when no custom archive passed
    if args.archive is None and _staged_framework_valid(cache_dir, lock):
        clone_dir(cache_dir / "Sparkle.framework", fw_dest)
        clone_file(cache_dir / LICENSE_NAME, res_dir / LICENSE_NAME, mode=0o644)
        clear_xattrs(fw_dest)
        clear_xattrs(res_dir / LICENSE_NAME)
        if not args.skip_codesign and args.sign_identity != "-":
            sign_sparkle_framework(fw_dest, sign_identity=args.sign_identity)
    else:
        archive = resolve_archive(args.archive, cache_dir, allow_fetch=args.fetch)
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fw = extract_sparkle(archive, tmp_path, include_tools=False)
            prepare_framework(fw, sign_identity=None if args.skip_codesign else args.sign_identity)
            clone_dir(fw, fw_dest)
            lic = res_dir / LICENSE_NAME
            lic.write_bytes((tmp_path / "LICENSE").read_bytes())
            lic.chmod(0o644)
            clear_xattrs(fw_dest)
            clear_xattrs(lic)

    if args.public_ed_key:
        configure_info_plist(
            app,
            public_ed_key=args.public_ed_key,
            feed_url=args.feed_url,
            allow_staging=args.allow_staging,
        )

    if not args.skip_codesign:
        extra = ["--timestamp"] if args.sign_identity != "-" else []
        entitlements = args.entitlements
        ent_args = ["--entitlements", str(entitlements)] if entitlements else []
        run(
            "/usr/bin/codesign",
            "--force",
            "--sign",
            args.sign_identity,
            "--options",
            "runtime",
            *extra,
            *ent_args,
            str(app),
        )

    if args.public_ed_key:
        problems = validate_app_bundle(app, allow_staging=args.allow_staging, require_sparkle=True)
        if problems:
            raise SystemExit("Validation failed after embed:\n  - " + "\n  - ".join(problems))
    print(f"Embedded Sparkle {lock['version']} into {app}")
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    app: Path = args.app.resolve()
    problems = validate_app_bundle(
        app,
        allow_staging=args.allow_staging,
        require_sparkle=not args.optional,
    )
    if not args.skip_codesign:
        proc = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)],
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            problems.append(f"codesign --verify failed: {proc.stderr.strip() or proc.stdout.strip()}")
    if problems:
        for p in problems:
            print(f"FAIL: {p}", file=sys.stderr)
        return 1
    print(f"PASS: Sparkle configuration verified for {app}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Stage, embed, and verify Sparkle 2 for Violet Agent.")
    sub = p.add_subparsers(dest="command", required=True)

    s = sub.add_parser("stage", help="Extract and prepare Sparkle.framework into a local build directory")
    s.add_argument("dest", type=Path, help="Output directory (e.g. build/sparkle)")
    s.add_argument("--cache-dir", type=Path, help="Shared archive cache, separate from the Xcode staging directory")
    s.add_argument("--archive", type=Path, default=None, help="Path to pinned Sparkle-<version>.tar.xz")
    s.add_argument("--fetch", action="store_true", help="Download official archive if absent (SHA-256 verified)")
    s.add_argument("--tools", action="store_true", help="Also extract Sparkle CLI tools (sign_update, generate_keys, generate_appcast)")
    s.add_argument("--force", action="store_true", help="Re-extract even if already staged")
    s.set_defaults(func=cmd_stage)

    e = sub.add_parser("embed", help="Embed prepared Sparkle.framework + license + plist config into an .app")
    e.add_argument("app", type=Path, help="Path to Violet Agent.app")
    e.add_argument("--archive", type=Path, default=None, help="Path to pinned Sparkle-<version>.tar.xz")
    e.add_argument("--cache-dir", type=Path, default=SCRIPT_DIR.parents[2] / "build" / "sparkle")
    e.add_argument("--fetch", action="store_true")
    e.add_argument("--public-ed-key", default="", help="Base64 32-byte Ed25519 SUPublicEDKey to write into Info.plist")
    e.add_argument("--feed-url", default=PRODUCTION_FEED_URL)
    e.add_argument("--allow-staging", action="store_true", help="Allow localhost/127.0.0.1 staging feed URL (never for release)")
    e.add_argument("--sign-identity", default="-", help="codesign identity (SHA-1 for Developer ID, or '-' for ad-hoc)")
    e.add_argument("--entitlements", type=Path, default=None, help="Entitlements plist for signing Violet Agent.app")
    e.add_argument("--skip-codesign", action="store_true", help="Skip codesign during embed (when a later release signing pass runs)")
    e.set_defaults(func=cmd_embed)

    v = sub.add_parser("verify", help="Verify Sparkle.framework, license, Info.plist security keys, and code signature")
    v.add_argument("app", type=Path)
    v.add_argument("--allow-staging", action="store_true")
    v.add_argument("--optional", action="store_true", help="Pass if Sparkle.framework is absent (provided no SU* keys exist)")
    v.add_argument("--skip-codesign", action="store_true")
    v.set_defaults(func=cmd_verify)

    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
