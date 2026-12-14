#!/usr/bin/env python3
"""Package, verify, and publish signed VioletOS OTA bundles to RC or Production.

Packages a built Fogona (or Moto/QEMU) boot image into a signed VOT1 `.vota`
bundle and schema-1 `feed.json`, verifies both against the image's pinned
`package-keys.json`, and optionally uploads them atomically to Cloudflare R2
(`violet-downloads`, served at https://downloads.tellviolet.com).

Defaults to dry-run (no upload). Publishing requires `--publish`, and
publishing to production (`--channel prod`) additionally requires
`--confirm-prod` so an accidental push cannot ping every handset.

After a publish has succeeded, the commit the image was built from (the image
embeds it, `/etc/violet-commit`, since v17) is tagged and the tag is pushed to
origin: `os-v<version>` for production, `os-rc-v<version>` for RC; boards other
than fogona put the board first (`os-moto-v<version>`, `os-moto-rc-v<version>`).
The `test` channel and dry-runs are never tagged. Tagging cannot fail a publish:
if it cannot be done, the script prints one `RELEASE NOT TAGGED` line with the
reason and the command that tags the release by hand, and still exits 0.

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
import re
import shlex
import shutil
import subprocess
import sys
import urllib.request
import zlib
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


class ReleaseGit:
    """The only git access the publisher has, so tests can fake it. A git command that fails raises RuntimeError."""

    def __init__(self, repo: Path = ROOT, remote: str = "origin"):
        self.repo, self.remote = repo, remote

    def _git(self, *args: str, absent_ok: bool = False) -> str:
        # The release is already out: git must not wait for a password to be typed, or for a host for ever.
        try:
            proc = subprocess.run(["git", *args], cwd=str(self.repo), capture_output=True, text=True, timeout=120,
                                  stdin=subprocess.DEVNULL, env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
        except subprocess.TimeoutExpired as err:
            raise RuntimeError(f"git {args[0]} gave no answer in {err.timeout:g} s") from None
        if proc.returncode != 0 and not (absent_ok and proc.returncode == 1):
            raise RuntimeError(f"git {args[0]} failed: {_git_reason(proc.stderr) or f'exit {proc.returncode}'}")
        return proc.stdout.strip()

    def has_commit(self, commit: str) -> bool:
        # The same name back: a commit itself, not a tag object or anything else that only leads to one.
        return self._git("rev-parse", "--quiet", "--verify", f"{commit}^{{commit}}", absent_ok=True) == commit

    def local_tag_commit(self, name: str) -> str | None:
        return self._git("rev-parse", "--quiet", "--verify", f"refs/tags/{name}^{{commit}}", absent_ok=True) or None

    def remote_tag_commit(self, name: str) -> str | None:
        ref = f"refs/tags/{name}"
        found = dict(reversed(line.split("\t")) for line in self._git("ls-remote", self.remote, ref, ref + "^{}").splitlines())
        # An annotated tag lists its own object and, as `^{}`, the commit it names.
        return found.get(ref + "^{}") or found.get(ref)

    def on_remote(self, commit: str) -> bool:
        """Reachable from a ref of the remote as this checkout last saw it; the remote is not asked."""
        return not self._git("rev-list", "--max-count=1", commit, "--not", f"--remotes={self.remote}")

    def create_tag(self, name: str, commit: str, message: str) -> None:
        self._git("tag", "--annotate", "--message", message, name, commit)

    def push_tag(self, name: str) -> None:
        # This one ref only, whatever push.followTags says about other tags on the way to it.
        self._git("push", "--no-follow-tags", self.remote, f"refs/tags/{name}")


def _git_reason(stderr: str, keep: int = 3) -> str:
    """What git said went wrong, on one line: its `fatal:`/`error:` lines, or else its first lines."""
    lines = [line.strip() for line in stderr.splitlines() if line.strip() and not line.startswith("hint:")]
    said = [line for line in lines if line.startswith(("fatal:", "error:", "remote:", "!"))] or lines
    return "; ".join(line[:300] for line in said[:keep])


_COMMIT_FILE = b"etc/violet-commit\0"


def _cpio_commit(archive: bytes) -> str | None:
    """The contents of etc/violet-commit in a newc cpio archive (the initfs), if it is a commit."""
    at = archive.find(_COMMIT_FILE)
    while at >= 0:
        head = at - 110
        if head >= 0 and archive[head:head + 6] == b"070701":
            try:
                size = int(archive[head + 54:head + 62], 16)
            except ValueError:
                size = 0
            start = at + len(_COMMIT_FILE)
            start += -(start - head) % 4
            text = archive[start:start + size].strip()
            if re.fullmatch(rb"[0-9a-f]{40}", text):
                return text.decode()
        at = archive.find(_COMMIT_FILE, at + 1)
    return None


def image_commit(image: bytes) -> str | None:
    """The source commit a built image embeds, or None.

    tools/build_initfs.py writes it to etc/violet-commit in the initfs (system
    v17 and later). A handset image carries the initfs as "VGZ1", the gzip
    length, then the gzip of the cpio archive; other images carry the archive
    as it is.
    """
    found = _cpio_commit(image)
    at = image.find(b"VGZ1")
    while found is None and at >= 0:
        if image[at + 8:at + 10] == b"\x1f\x8b" and len(image) >= at + 8:
            length = int.from_bytes(image[at + 4:at + 8], "little")
            if at + 8 + length <= len(image):
                try:
                    found = _cpio_commit(zlib.decompress(image[at + 8:at + 8 + length], 31))
                except zlib.error:
                    pass
        at = image.find(b"VGZ1", at + 1)
    return found


def read_image_commit(path: Path) -> str | None:
    """image_commit() of a boot image file, or of the files of a QEMU image directory."""
    files = sorted(f for f in path.iterdir() if f.is_file()) if path.is_dir() else [path]
    for file in files:
        found = image_commit(file.read_bytes())
        if found:
            return found
    return None


def release_tag_name(board: str, channel: str, version: int) -> str | None:
    """The tag of a release on this channel, or None for the `test` channel, which is not tagged.

    Only a fogona production tag may match `os-v*` (as os-v9..os-v17 do): tools/whats_new.py
    takes the highest `os-v*` tag as the previous release, so an RC must not look like one.
    """
    if channel == "test":
        return None
    return "os" + (f"-{board}" if board != "fogona" else "") + ("-rc" if channel == "rc" else "") + f"-v{version}"


def _say(line: str) -> None:
    """One line on stderr. A stderr that has gone away must not turn a finished publish into a failure."""
    try:
        print(line, file=sys.stderr, flush=True)
    except (OSError, ValueError):
        pass


def tag_release(git, board: str, channel: str, version: int, image_path: Path) -> dict:
    """Tag the commit the published image was built from and push the tag. Never raises.

    Returns the summary's `image_commit`, `tag` and `tagged` (True, False, or "already").
    Without `git` (a dry run) nothing is asked of git. A tag that exists is never moved or
    deleted, and nothing is fetched. What cannot be done is said on one RELEASE NOT TAGGED line.
    """
    name = release_tag_name(board, channel, version)
    done = {"image_commit": None, "tag": name, "tagged": False}
    by_hand = ""
    try:
        commit = done["image_commit"] = read_image_commit(image_path)
        if git is None or name is None:
            return done
        built = commit or "COMMIT"
        message = f"VioletOS {board} {channel} v{version}: board {board}, channel {channel}, version {version}, image commit {built}"
        push = f"git push {git.remote} refs/tags/{name}"
        by_hand = f"git tag --annotate --message {shlex.quote(message)} {name} {built} && {push}"
        if commit is None:
            by_hand += " (with COMMIT, twice, replaced by the commit the image was built from)"
            raise RuntimeError("the image embeds no commit (no /etc/violet-commit; images before v17 have none)")
        if not git.has_commit(commit):
            by_hand = f"git fetch {git.remote} && {by_hand}"
            raise RuntimeError(f"commit {commit}, which the image was built from, is not in this checkout")
        local = git.local_tag_commit(name)
        if local == commit:
            by_hand = push
        remote = git.remote_tag_commit(name) if local in (None, commit) else None
        for where, other in (("in this checkout", local), (f"on {git.remote}", remote)):
            if other not in (None, commit):
                by_hand = ""
                raise RuntimeError(
                    f"TAG {name} ALREADY NAMES ANOTHER COMMIT {where}: {other}, but this image was built from {commit}. "
                    "The tag was left as it is. A release from another commit needs a new version number"
                )
        if remote is None:
            if not git.on_remote(commit):
                _say(f"Note: commit {commit[:12]} is on no {git.remote} branch this checkout knows of; "
                     f"pushing tag {name} publishes it and its history.")
            if local is None:
                git.create_tag(name, commit, message)
                by_hand = push
            git.push_tag(name)
        done["tagged"] = "already" if commit in (local, remote) else True
        _say(f"Release {'already tagged' if done['tagged'] == 'already' else 'tagged'}: "
             f"{name} names commit {commit} on {git.remote}.")
    except (Exception, KeyboardInterrupt) as err:
        why = "interrupted" if isinstance(err, KeyboardInterrupt) else " ".join(str(err).split()) or type(err).__name__
        _say(f"RELEASE NOT TAGGED: {why.rstrip('.')}." + (f" To tag it by hand: {by_hand}" if by_hand else ""))
    return done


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


def main(argv: list[str] | None = None, git=None) -> int:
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
        summary.update(tag_release(None, args.board, args.channel, version, image_path))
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
    # 6. Only now, with the release public and checked, tag the commit it was built from. Best effort.
    summary.update(tag_release(git or ReleaseGit(), args.board, args.channel, version, image_path))
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
