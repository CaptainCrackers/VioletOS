#!/usr/bin/env python3
"""Package, verify, and publish signed VioletOS OTA bundles to RC or Production.

Packages a built Fogona (or Moto/QEMU) boot image into a signed VOT1 `.vota`
bundle and schema-1 `feed.json`, verifies both against the image's pinned
`package-keys.json`, and optionally uploads them atomically to Cloudflare R2
(`violet-downloads`, served at https://downloads.tellviolet.com).

Defaults to dry-run (no upload). Publishing requires `--publish`, and
publishing to production (`--channel prod`) additionally requires
`--confirm-prod` so an accidental push cannot ping every handset.

Examples:
    # Dry-run RC packaging + verification (checks Key ID 1 release signature)
    VIOLET_RELEASE=1 VIOLET_SIGNING_KEY=~/.config/violet/release-root.pem \\
      python3 tools/publish_ota.py --channel rc --build build/sel4/fogona-ipa --version 2

    # Publish verified Release Root bundle to RC (os/fogona/rc/feed.json)
    VIOLET_RELEASE=1 VIOLET_SIGNING_KEY=~/.config/violet/release-root.pem \\
      python3 tools/publish_ota.py --channel rc --build build/sel4/fogona-ipa --version 2 --publish

    # Promote / publish to Production (os/fogona/feed.json)
    VIOLET_RELEASE=1 VIOLET_SIGNING_KEY=~/.config/violet/release-root.pem \\
      python3 tools/publish_ota.py --channel prod --build build/sel4/fogona-ipa --version 2 \\
      --publish --confirm-prod
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "image/packages"))
sys.path.insert(0, str(ROOT / "tools"))

import ota_bundle  # noqa: E402
import ota_feed  # noqa: E402
import sign  # noqa: E402

DEFAULT_BUCKET = "violet-downloads"
DEFAULT_BASE_URL = "https://downloads.tellviolet.com"

CHANNEL_PREFIXES = {
    "rc": "os/{board}/rc",
    "prod": "os/{board}",
    "test": "ota-test",
}


def channel_prefix(board: str, channel: str) -> str:
    if channel not in CHANNEL_PREFIXES:
        raise ValueError(f"unsupported channel {channel!r}; choose from {sorted(CHANNEL_PREFIXES)}")
    return CHANNEL_PREFIXES[channel].format(board=board)


def r2_object_keys(board: str, channel: str, version: int) -> tuple[str, str]:
    prefix = channel_prefix(board, channel)
    return f"{prefix}/{board}-v{version}.vota", f"{prefix}/feed.json"


def _find_cf_cmd(cf_cwd: Path | None) -> tuple[list[str], Path | None]:
    cf_bin = shutil.which("cf")
    if cf_bin:
        return [cf_bin], None
    if cf_cwd and (cf_cwd / "node_modules/.bin/cf").exists():
        return [str(cf_cwd / "node_modules/.bin/cf")], cf_cwd
    npx_bin = shutil.which("npx")
    if npx_bin and cf_cwd and cf_cwd.exists():
        return [npx_bin, "cf"], cf_cwd
    raise RuntimeError("Cloudflare `cf` CLI not found on PATH (or pass --cf-cwd pointing to a directory with cf installed)")


def _r2_put(cf_cmd: list[str], cwd: Path | None, bucket: str, key: str, file_path: Path, content_type: str) -> None:
    cmd = [
        *cf_cmd,
        "r2", "objects", "put", key,
        "--bucket-name", bucket,
        "--file", str(file_path),
        "--content-type", content_type,
    ]
    subprocess.run(cmd, cwd=str(cwd) if cwd else None, check=True)


def _verify_http(url: str, expected_size: int | None = None) -> None:
    req = urllib.request.Request(
        url,
        method="HEAD" if expected_size is not None else "GET",
        headers={"User-Agent": "VioletOS-OTA-Publisher/1.0"},
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        if resp.status != 200:
            raise RuntimeError(f"GET/HEAD {url} returned HTTP {resp.status}")
        if expected_size is not None:
            length = resp.headers.get("Content-Length")
            if length is None or int(length) != expected_size:
                raise RuntimeError(f"{url}: Content-Length {length!r} != expected {expected_size}")


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Package, verify, and publish signed VioletOS OTA updates.")
    p.add_argument("--board", default="fogona", choices=("fogona", "moto", "qemu"))
    p.add_argument("--channel", required=True, choices=("rc", "prod", "test"))
    p.add_argument("--build", type=Path, required=True, help="Build directory containing boot.img and package-keys.json")
    p.add_argument("--image", type=Path, help="Override boot.img path (default: <build>/boot.img)")
    p.add_argument("--version", type=int, required=True, help="VIOLET_SYSTEM_VERSION built into the image")
    p.add_argument("--out-dir", type=Path, help="Output directory for .vota and feed.json (default: <build>/ota-<channel>)")
    p.add_argument("--bucket", default=DEFAULT_BUCKET)
    p.add_argument("--base-url", default=DEFAULT_BASE_URL)
    p.add_argument("--cf-cwd", type=Path, default=Path.home() / ".gemini/antigravity/scratch/violet-web",
                   help="Fallback directory containing node_modules/.bin/cf when cf is not globally on PATH")
    p.add_argument("--allow-dev-key", action="store_true",
                   help="Allow developer key (ID 2) on test/rc channels (never allowed on prod)")
    p.add_argument("--publish", action="store_true", help="Upload verified bundle and feed.json to R2")
    p.add_argument("--confirm-prod", action="store_true", help="Required guard alongside --publish for --channel prod")
    args = p.parse_args(argv)

    if args.channel == "prod" and args.allow_dev_key:
        raise SystemExit("Refusing --allow-dev-key on --channel prod: production OTAs must use Release Root (Key ID 1)")
    if args.channel == "prod" and args.publish and not args.confirm_prod:
        raise SystemExit("Refusing to publish to prod without --confirm-prod")

    build_dir = args.build.resolve()
    image_path = (args.image or (build_dir / "boot.img")).resolve()
    keys_path = build_dir / "package-keys.json"
    if not image_path.exists():
        raise SystemExit(f"missing image: {image_path}")
    if not keys_path.exists():
        raise SystemExit(f"missing {keys_path}")
    # Whoever signs it: a computer can answer the questions of a phone that runs one.
    if args.channel != "test" and ota_bundle.TEST_MARK in image_path.read_bytes():
        raise SystemExit(f"Refusing a test image (VIOLET_TEST_USB_PROMPTS) on --channel {args.channel}: {image_path}")

    out_dir = (args.out_dir or (build_dir / f"ota-{args.channel}")).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    bundle_key, feed_key = r2_object_keys(args.board, args.channel, args.version)
    base_url = args.base_url.rstrip("/")
    bundle_url = f"{base_url}/{bundle_key}"
    feed_url = f"{base_url}/{feed_key}"

    bundle_path = out_dir / f"{args.board}-v{args.version}.vota"
    feed_path = out_dir / "feed.json"

    # 1. Package signed VOT1 bundle via tools/ota_bundle.py
    subprocess.run(
        [
            sys.executable,
            str(ROOT / "tools/ota_bundle.py"),
            args.board,
            "--image", str(image_path),
            "--version", str(args.version),
            "-o", str(bundle_path),
        ],
        check=True,
    )

    # 2. Enforce Release Root key (ID 1) unless explicitly allowed for dev/test
    bundle_bytes = bundle_path.read_bytes()
    key_id, version, _tag, _layout, image_len, _digest = ota_bundle.fields(bundle_bytes[: ota_bundle.SECTOR])
    if version != args.version:
        raise SystemExit(f"bundle version {version} != requested {args.version}")
    if key_id != sign.RELEASE_KEY_ID and not args.allow_dev_key:
        raise SystemExit(
            f"bundle was signed with key ID {key_id}, expected Release Root key ID {sign.RELEASE_KEY_ID}. "
            "Build and run with VIOLET_RELEASE=1 VIOLET_SIGNING_KEY=... (or pass --allow-dev-key for test/rc)."
        )

    # 3. Build and cryptographically verify feed.json
    feed = ota_feed.build_feed(bundle_bytes, bundle_url, board=args.board)
    feed_path.write_text(json.dumps(feed, indent=2) + "\n")
    subprocess.run(
        [
            sys.executable,
            str(ROOT / "tools/ota_feed.py"),
            "verify",
            str(feed_path),
            "--keys", str(keys_path),
            "--bundle", str(bundle_path),
        ],
        check=True,
    )

    summary = {
        "board": args.board,
        "channel": args.channel,
        "version": version,
        "key_id": key_id,
        "image_bytes": image_len,
        "bundle_bytes": len(bundle_bytes),
        "bundle_path": str(bundle_path),
        "feed_path": str(feed_path),
        "bundle_url": bundle_url,
        "feed_url": feed_url,
        "published": False,
    }

    if not args.publish:
        print(json.dumps(summary, indent=2))
        print("Dry-run verified locally. Pass --publish to upload to R2.", file=sys.stderr)
        return 0

    # 4. Atomic publish: upload .vota bundle first, then feed.json last
    cf_cmd, cf_cwd = _find_cf_cmd(args.cf_cwd)
    _r2_put(cf_cmd, cf_cwd, args.bucket, bundle_key, bundle_path, "application/octet-stream")
    _r2_put(cf_cmd, cf_cwd, args.bucket, feed_key, feed_path, "application/json")

    # 5. Verify both public HTTPS endpoints respond HTTP 200 with exact size
    _verify_http(bundle_url, expected_size=len(bundle_bytes))
    _verify_http(feed_url)

    summary["published"] = True
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
