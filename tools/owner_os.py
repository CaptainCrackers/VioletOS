#!/usr/bin/env python3
"""Build your own VioletOS for your Moto G Play 2024, to install from your paired Mac.

    python3 tools/owner_os.py source                                    # what would be built, as one ID, and
                                                                        # whether it can be tried first
    python3 tools/owner_os.py build --version N --out DIR [--args-file F] [--source ID]
    python3 tools/owner_os.py sign --key PEM --name NAME IMAGE -o X.vota

`build` runs targets/moto-g-play-2024/build.py and checks what it made as
tools/ota_bundle.py does for a release. N is the version of the system the phone
runs now: a higher one would lock out official updates until they pass it. The
image is a developer image (never VIOLET_RELEASE) and must still trust the release
root, or the phone could not go back to official updates.

The arguments for build.py come from build/moto-fogona/owner-build.json in the
primary checkout (or --args-file): {"args": ["--fp-service", ...], "env": {"VIOLET_OPEN_SKIP": ...}}.
Without it, none: the daily image.

Violet Agent on the Mac runs this and reads its output, one JSON object a line:
{"pct": P, "message": M} as it goes, then {"image", "size", "sha256", "version",
"warnings"}, or {"error": why} and exit status 1. `image` is the slot image padded
to whole sectors, and `sha256` is of those bytes. build.py's own output goes to
DIR/build.log.

`sign` makes the bundle a phone would accept once its owner allows it there
(system/package-manager/ota.rs, key ID 3).
"""
import argparse
import fcntl
import gzip
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "image/packages"))
import ota_bundle  # noqa: E402
import sign  # noqa: E402

BOARD = "targets/moto-g-play-2024"
# A recorded build may not choose these: they decide who can sign for the phone and what it calls itself.
FIXED = ("VIOLET_RELEASE", "VIOLET_SIGNING_KEY", "VIOLET_SIGN_COMMAND", "VIOLET_RELEASE_PUBLIC_KEY",
         "VIOLET_DEV_KEY_SEED", "VIOLET_SYSTEM_VERSION", "VIOLET_TEST_USB_PROMPTS")
# Without these the phone starts and its owner cannot use it, or cannot go back.
NEEDED_APPS = ("home", "agent", "settings")


class Failed(Exception):
    pass


def say(**fields):
    print(json.dumps(fields), flush=True)


def git(*args):
    r = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True)
    if r.returncode:
        raise Failed(f"{ROOT} is not a VioletOS checkout git can read: {r.stderr.decode(errors='replace').strip()}")
    return r.stdout


def can_be_tried():
    """Whether a system built here goes back at the next restart when the phone's owner only tries it
    (an older one would keep itself), and has the same USB access switch as the one it goes back to."""
    try:
        return "TRY_ATTR" in (ROOT / BOARD / "slot_health.rs").read_text() and (ROOT / BOARD / "usb_access.h").is_file()
    except FileNotFoundError:
        return False


def source_id():
    """The commit, and with uncommitted work "+" and a hash of it (tracked changes and new files)."""
    commit = git("rev-parse", "HEAD").decode().strip()
    changes = git("diff", "--binary", "--no-ext-diff", "--no-textconv", "HEAD")
    new = [n for n in git("ls-files", "--others", "--exclude-standard", "-z").split(b"\0") if n]
    if not changes and not new:
        return commit
    h = hashlib.sha256(changes)
    for name in sorted(new):
        path = ROOT / os.fsdecode(name)
        data = os.fsencode(os.readlink(path)) if path.is_symlink() else path.read_bytes() if path.is_file() else b""
        h.update(hashlib.sha256(name).digest() + hashlib.sha256(data).digest())
    return f"{commit}+{h.hexdigest()[:16]}"


def firmware_cache():
    spec = importlib.util.spec_from_file_location("fogona_build", ROOT / BOARD / "build.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.firmware_cache()


def recorded(path, required):
    """(args, env) for build.py from a recorded build; nothing from a file that need not exist."""
    if not path.is_file():
        if required:
            raise Failed(f"{path} is missing.")
        return [], {}
    try:
        data = json.loads(path.read_text())
        args, env = data.get("args", []), data.get("env", {})
        ok = isinstance(args, list) and all(isinstance(a, str) for a in args) and \
            isinstance(env, dict) and all(isinstance(v, str) for v in env.values())
    except (ValueError, AttributeError):
        ok = False
    if not ok:
        raise Failed(f'{path} must hold {{"args": [text, ...], "env": {{name: text}}}}.')
    for name in FIXED:
        if name in env:
            raise Failed(f"{path} sets {name}, which an owner build does not take.")
    return args, env


def left_out(args, cache):
    """What the phone will lack because its firmware is not on this Mac."""
    has = lambda flag: any(a == flag or a.startswith(flag + "=") for a in args)
    out = []
    if not has("--ipa-firmware") and not (cache / "ipa-firmware.tar").is_file():
        out.append(f"No cellular data: {cache / 'ipa-firmware.tar'} is missing.")
    if not any(map(has, ("--no-gpu", "--no-radio", "--gpu-firmware"))):
        # As build.py chooses: without all three files it leaves the graphics chip out.
        options = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
        options.add_argument("--gpu-zap-dir")
        given = options.parse_known_args(args)[0].gpu_zap_dir
        lacks = lambda d: [n for n in ("a610_zap.mdt", "a610_zap.b02") if not (d / n).is_file()]
        sqe = [d for d in (cache / "gpu-firmware", cache / "service-ref/vendor-files/firmware") if (d / "a630_sqe.fw").is_file()]
        zap = [*([ROOT / given] if given else []), cache / "gpu-zap"]
        if not sqe:
            out.append(f"No graphics chip: a630_sqe.fw is missing from {cache / 'gpu-firmware'}.")
        elif all(map(lacks, [*zap, *sqe])):
            out.append(f"No graphics chip: {zap[0]} has no {' and no '.join(lacks(zap[0]))}.")
    if not has("--fp-service"):
        out.append("No fingerprint unlock: the build has no --fp-service.")
    return out


def progress(line):
    """(percent, message) when a line of build.py's output starts a new part of the build."""
    ninja = re.match(r"\[(\d+)/(\d+)\]", line)
    if ninja and int(ninja[2]):
        return 2 + 13 * min(int(ninja[1]), int(ninja[2])) // int(ninja[2]), "Building the kernel"
    for start, pct, message in (("ninja: no work to do", 15, "Building the kernel"),
                                ("fogona root.bin:", 40, "Building the apps"),
                                ("open apps image:", 88, "Putting the system together"),
                                ("fogona: built", 94, "Checking the system")):
        if line.startswith(start):
            return pct, message
    return None


def run_build(command, env, log_path):
    """Run build.py, reporting its parts; its last words if it fails. Stopping this stops it."""
    last, tail = 2, []
    say(pct=last, message="Building the kernel")
    child = subprocess.Popen(command, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, start_new_session=True)

    def stop(number, _frame):
        raise SystemExit(128 + number)

    before = [(n, signal.signal(n, stop)) for n in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)]
    try:
        with log_path.open("wb") as log, child.stdout:
            for raw in child.stdout:
                log.write(raw)
                line = raw.decode(errors="replace").strip()
                if not line:
                    continue
                tail = [*tail[-7:], line]
                step = progress(line)
                if step is None and last == 15:  # the kernel is done, and what follows it has begun
                    step = 18, "Building the system"
                if step and step[0] > last:
                    last = step[0]
                    say(pct=last, message=step[1])
            status = child.wait()
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()
        for number, handler in before:
            signal.signal(number, handler)
    if status:
        raise Failed(f"The build failed. {' '.join(tail)[-900:]} (All of it: {log_path})")


def check_keys(directory):
    """The image must trust the release root, or the phone could never take an official update again."""
    target, keys = sign.load_keys(directory / "package-keys.json")
    root = sign.public_point(ROOT / "image/keys/release-root.pub.pem")
    if target != "fogona" or keys.get(sign.RELEASE_KEY_ID) != root:
        raise Failed("The image does not trust VioletOS's release key: the phone could not go back to official updates.")
    if 3 in keys:
        raise Failed("The image trusts a fixed key as the owner's (ID 3).")


def check_apps(initfs):
    data = initfs.read_bytes()
    if data[:4] == b"VGZ1":
        data = gzip.decompress(data[8:])
    missing = [a for a in NEEDED_APPS if f"apps/{a}\0".encode() not in data]
    if missing:
        raise Failed(f"The image has no {', '.join(missing)} app: the phone would start without it.")


def build(version, out, args_file=None, source=None):
    if not 0 < version <= 999999999:
        raise Failed("The version must be 1 to 999999999.")
    if os.environ.get("VIOLET_DEV_KEY_SEED"):
        raise Failed("VIOLET_DEV_KEY_SEED is set: anyone who knows it could sign for this phone. Unset it first.")
    moved = "The source changed after you tried it in Preview. Apply it in Preview again, then send it."
    if source and source_id() != source:
        raise Failed(moved)
    cache = firmware_cache()
    touch = cache / "touch-ref/fw/chipone_firmware.bin"
    if not touch.is_file():
        raise Failed(f"{touch} is missing: the phone would not feel touches. See {BOARD}/README.md.")
    args, extra = recorded(Path(args_file) if args_file else cache / "owner-build.json", bool(args_file))
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    with (out / "owner-build.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise Failed(f"Another build is using {out}.") from None
        boot, image = out / "boot.img", out / "owner-os.img"
        for old in (boot, image):
            old.unlink(missing_ok=True)
        env = {k: v for k, v in os.environ.items() if k not in FIXED}
        env.update(extra, VIOLET_SYSTEM_VERSION=str(version), PYTHONUNBUFFERED="1")
        # Ours last: the recorded arguments cannot move the output.
        run_build([sys.executable, str(ROOT / BOARD / "build.py"), *args, "--out", str(out)], env, out / "build.log")
        check_keys(out)
        check_apps(out / "initfs.cpio")
        try:
            data = ota_bundle.pad(ota_bundle.fogona_image(boot))
            built = ota_bundle.image_version(data)
        except (OSError, ValueError) as e:
            raise Failed(f"The build made no usable image: {e}") from None
        if built != version:
            raise Failed(f"The build made version {built}, not {version}.")
        if source and source_id() != source:
            raise Failed(moved.replace("after you tried it in Preview", "while it was being built"))
        part = image.with_suffix(".part")
        part.write_bytes(data)
        part.replace(image)
    say(image=str(image), size=len(data), sha256=hashlib.sha256(data).hexdigest(), version=version,
        warnings=left_out(args, cache))


def sign_image(key, name, image, output):
    if not hasattr(ota_bundle, "owner_manifest"):
        raise Failed("tools/ota_bundle.py in this checkout cannot sign an owner build.")
    data = ota_bundle.pad(ota_bundle.fogona_image(image))
    sector = ota_bundle.owner_manifest(Path(key), ota_bundle.image_version(data), ota_bundle.LAYOUT_ANDROID_V4, data, name)
    Path(output).write_bytes(sector + data)
    say(bundle=str(output), size=len(sector) + len(data))


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("source", help="print the ID of what a build would use")
    b = sub.add_parser("build", help="build and check an image for the phone")
    b.add_argument("--version", type=int, required=True, help="the version of the system the phone runs now")
    b.add_argument("--out", required=True, help="a directory of its own, kept between builds")
    b.add_argument("--args-file", help="a recorded build (default: build/moto-fogona/owner-build.json, if there is one)")
    b.add_argument("--source", help="refuse unless the checkout still has this ID (owner_os.py source)")
    s = sub.add_parser("sign", help="sign an image as its owner")
    s.add_argument("--key", required=True, help="the owner's P-256 private key (PEM)")
    s.add_argument("--name", required=True, help="the name the phone shows")
    s.add_argument("image")
    s.add_argument("-o", "--output", required=True)
    a = p.parse_args(argv)
    try:
        if a.command == "source":
            say(source=source_id(), tries=can_be_tried())
        elif a.command == "build":
            build(a.version, a.out, a.args_file, a.source)
        else:
            sign_image(a.key, a.name, a.image, a.output)
    except (Failed, OSError, ValueError) as e:
        say(error=str(e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
