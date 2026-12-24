#!/usr/bin/env python3
"""The Faceplate build on the Moto G Play (fogona), in one command each.

    tools/moto.py ship             build, try from memory, check, then install on slot A
    tools/moto.py build            the phone image (about 30 s when one application changed)
    tools/moto.py try [IMAGE]      start an image from memory (nothing written) and check it
    tools/moto.py install [IMAGE]  write the image last tried to slot A, restart, check;
                                   --seen-home when `try` could not see Home and you did
    tools/moto.py meter            how smooth the last movements were, per application
    tools/moto.py status           faults, the application in front, the last log lines
    tools/moto.py pstore [--output FILE] [--from-file DUMP] [--console]  retained crashes or current console
    tools/moto.py shot NAME        a picture of the screen: build/phone/NAME.png
    tools/moto.py tap X Y          a tap, in logical pixels (360 x 800)
    tools/moto.py swipe X0 Y0 X1 Y1 [STEPS]   a drag, in logical pixels
    tools/moto.py smooth           a measured tour: opens, closes, throws, the tremble, against 16.7 ms
    tools/moto.py closes [X Y [N]] the close N times each way (fast flick, slow drag, cancelled)
                                   from the app at X Y on Home: lands in its tile, or goes back

Rules it keeps, whatever it is asked: only slot A is ever written, never slot B; an image is
installed only after the same bytes started and showed Home from memory; nothing is written
while a finger is on the screen (someone is using the phone); the slot must read
`current-slot: a` and the product `fogona` before anything is written. Nothing is pushed.

Turn on USB access on the phone first (Settings, USB access): without it only a short health
status answers, so `shot`, `tap`, `swipe`, `meter`, `smooth` and `closes` stop and say so, and
`try` and `install` need the phone in its start-up menu. `try` then sees only that the system
is healthy, not Home: look at the phone, and say so with `install --seen-home`.

Developer builds only. For factory setup and verification use violet-moto.
For try, install or ship set MOTO_SERIAL to the exact Fastboot serial and
put that handset in bootloader Fastboot before the first trial.

Run from the VioletOS worktree with /usr/bin/python3 (it sources nothing: the build step
reads ../violet-build-env.sh itself).
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

import usb_access
import pstore_console

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT.parent
FASTBOOT = WORK / "platform-tools/fastboot"
HOST = ROOT / "build/fogona-tools/fogona-host"
HOST_SOURCE = ROOT / "targets/moto-g-play-2024/fogona_host.c"
FIRMWARE = WORK / "VioletOS/build/moto-fogona"
STATE = ROOT / "build/moto-state.json"
SERIAL = os.environ.get("MOTO_SERIAL", "").strip()
SCALE = 2


def run(cmd, timeout=60, check=False, quiet=False):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, ""
    out = (p.stdout or "") + (p.stderr or "")
    if check and p.returncode != 0:
        raise SystemExit(f"failed: {' '.join(map(str, cmd))}\n{out}")
    return p.returncode, out


def host(*args, timeout=25):
    if not HOST.exists() or HOST.stat().st_mtime < HOST_SOURCE.stat().st_mtime:
        build_host()
    code, out = run([str(HOST), *map(str, args)], timeout=timeout)
    refused = usb_access.refusal(code, out)
    if refused:
        raise SystemExit(refused)
    return out


def build_host():
    """fogona-host from this branch's own source (it has `screenshot`), linked with the
    toolchain's libusb."""
    usb = WORK / "toolchain/bottles/libusb/1.0.30"
    HOST.parent.mkdir(parents=True, exist_ok=True)
    run(["cc", "-O2", str(HOST_SOURCE), f"-I{usb}/include/libusb-1.0", f"-I{usb}/include",
         str(usb / "lib/libusb-1.0.a"), "-framework", "IOKit", "-framework", "CoreFoundation", "-framework", "Security", "-o", str(HOST)], check=True)


def fastboot(*args, timeout=60):
    if not SERIAL:
        raise SystemExit("set MOTO_SERIAL to the handset's Fastboot serial")
    rc, output = run([str(FASTBOOT), "-s", SERIAL, *map(str, args)], timeout=timeout)
    if rc or "FAILED" in output:
        raise SystemExit(f"fastboot {args[0]} failed: {output}")
    return output


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def state():
    return json.loads(STATE.read_text()) if STATE.exists() else {}


def remember(**kv):
    s = state()
    s.update(kv)
    STATE.write_text(json.dumps(s, indent=1))


def say(line):
    print(line, flush=True)


# ---------------------------------------------------------------- the phone

def status():
    return host("status")


def field(text, name):
    for line in text.splitlines():
        if line.startswith(name):
            return line.split()[-1]
    return None


def log_lines(text):
    return text.split("--- open log ---", 1)[1].splitlines() if "--- open log ---" in text else []


def running():
    return "VioletOS Fogona" in status()


def in_use():
    """A finger is on the screen, or moved in the last few seconds: someone is using it.
    Without USB access the phone does not say, and then nobody may guess."""
    a = field(status(), "touch_xy")
    if a is not None:
        time.sleep(3)
    s = status()
    if a is None or field(s, "touch_xy") is None:
        raise SystemExit("cannot tell whether someone is using the phone. "
                         + (usb_access.needed(s, glass=True) or "Its status has no touches."))
    return a != field(s, "touch_xy") or field(s, "touch_down") not in (None, "0x0")


def in_fastboot():
    if not SERIAL:
        raise SystemExit("set MOTO_SERIAL to the handset's Fastboot serial")
    rc, listing = run([str(FASTBOOT), "devices"], timeout=10)
    devices = [line.split()[0] for line in listing.splitlines() if line.split()[1:2] == ["fastboot"]]
    if rc or (devices and devices != [SERIAL]):
        raise SystemExit("expected only the selected Fastboot handset")
    return devices == [SERIAL]


def to_bootloader():
    if in_fastboot():
        return True
    # An installed Violet normally has a generic USB serial. Only return
    # from a trial we started on this device, with a matching boot log.
    try:
        log = host("log")
    except SystemExit as refused:
        raise SystemExit(f"{refused} Only its log tells which phone this is. "
                         "Or start the phone's start-up menu by its keys.") from None
    if f"androidboot.serialno={SERIAL} " not in log:
        raise SystemExit("cannot verify USB serial, put the selected handset in Fastboot manually")
    host("reboot-bootloader", timeout=15)
    for _ in range(30):
        time.sleep(2)
        if in_fastboot():
            return True
    return False


def wait_home(limit=120):
    # the status page carries only the last ~500 bytes of the open log, and the display's
    # stats line (every 30 s) is ~450 of them: Home's "shown" is there for a moment only, so
    # look often and take any line of Home's as its sign of life
    end = time.time() + limit
    while time.time() < end:
        time.sleep(0.5)
        try:
            s = status()
        except Exception:
            continue
        if any(l.startswith("home: ") for l in log_lines(s)):
            return s
        # the log is kept back: the supervisor's own health check has to do
        if usb_access.needed(s) and field(s, "healthy") == "0x1":
            return s
    return None


def up(s):
    """What `wait_home` saw, in words."""
    if usb_access.needed(s):
        return "the system is healthy; Home not checked, USB access is off or the phone is locked"
    return "Home is up"


def checked(s):
    """Faults recorded since the start: none is the only good answer."""
    faults = {k: field(s, k) for k in ("open_fault0", "last_fault0")}
    bad = {k: v for k, v in faults.items() if v not in (None, "0x0")}
    return bad


# ---------------------------------------------------------------- commands

GPU_FIRMWARE = FIRMWARE / "service-ref/vendor-files/firmware"
RADIO_RAW = ROOT / "build/moto-fogona/radio-assets/radio.raw"
GPU_ZAP = ROOT / "build/moto-fogona/gpu-zap"


def hardware():
    """The Adreno 610 GPU (and Display's copy to the screen on it, #128) and the fingerprint
    service (#127), when this Mac has the phone's own firmware for them. Without the files the
    image is built as before, and the build says so."""
    extra = ""
    if (GPU_FIRMWARE / "a630_sqe.fw").is_file() and (GPU_ZAP / "a610_zap.mdt").is_file():
        # the zap image TrustZone accepts is the radio partition's /image copy: the vendor
        # partition's a610_zap.mdt differs and is refused at PAS init (gpu_err 0x302)
        extra += f" --gpu-firmware '{GPU_FIRMWARE}' --gpu-zap-dir '{GPU_ZAP}'"
    else:
        say("no Adreno firmware on this Mac: the image has no GPU")
    if RADIO_RAW.is_file():
        extra += f" --fp-service --fp-radio-raw '{RADIO_RAW}'"
    else:
        say(f"no {RADIO_RAW.relative_to(ROOT)}: the image has no fingerprint service")
    return extra


def cmd_build(name=None):
    name = name or "fogona-faceplate-" + time.strftime("%m%d-%H%M")
    out = ROOT / "build/sel4" / name
    env = (f"cd '{ROOT}' && source ../violet-build-env.sh && VIOLET_OPEN_SKIP=ladybird,gputest,community VIOLET_OPEN_NO_PYTHON=1 python3 targets/moto-g-play-2024/build.py "
           f"--out '{out}' --wlan-firmware '{FIRMWARE}/wlan-firmware-efs.tar' --audio-firmware '{FIRMWARE}/audio-dsp.tar' "
           f"--speaker-acdb '{FIRMWARE}/service-ref/vendor-files/etc/acdbdata/bengal_idp/IDP_acdb_cal.acdb' "
           f"--speaker-profile '{FIRMWARE}/service-ref/vendor-files/firmware/aw882xx_acf.bin'"
           + hardware())
    t = time.time()
    code, text = run(["/bin/zsh", "-c", env], timeout=1800)
    image = out / "boot.img"
    if code != 0 or not image.exists():
        tail = "\n".join(text.splitlines()[-30:])
        raise SystemExit(f"build failed:\n{tail}")
    # (9 Dec) a build once came out with the applications missing (initfs 1.4 MB of 13.4): it
    # started, and Home never came. An image whose applications shrank by more than a third
    # against the last good build is refused here, before it reaches the phone
    initfs = out / "initfs.cpio"
    last = state().get("built", {}).get("initfs", 0)
    size = initfs.stat().st_size if initfs.exists() else 0
    if last and size < last * 2 // 3:
        raise SystemExit(f"build incomplete: its applications are {size:,} bytes, the last good build's {last:,}; build again")
    commit = run(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"])[1].strip()
    dirty = bool(run(["git", "-C", str(ROOT), "status", "--porcelain", "--untracked-files=no"])[1].strip())
    digest = sha256(image)
    remember(built={"image": str(image), "sha256": digest, "commit": commit + ("+changes" if dirty else ""), "seconds": round(time.time() - t), "initfs": size})
    say(f"built {image.relative_to(ROOT)}: {image.stat().st_size:,} bytes, sha256 {digest}, from {commit}{' with uncommitted changes' if dirty else ''}, {round(time.time() - t)} s")
    return image


def image_arg(arg, key):
    if arg:
        return Path(arg).resolve()
    s = state().get(key)
    if not s:
        raise SystemExit(f"no image: build one first (tools/moto.py build) or name it")
    return Path(s["image"])


def cmd_try(arg=None):
    image = image_arg(arg, "built")
    digest = sha256(image)
    if not in_fastboot() and running() and in_use():
        raise SystemExit("someone is using the phone (a finger moved in the last seconds): not restarting it")
    say(f"starting {image.name} from memory (nothing is written)")
    if not to_bootloader():
        raise SystemExit("the phone did not come to its start-up menu")
    out = fastboot("boot", image, timeout=180)
    if "Finished" not in out:
        raise SystemExit(f"fastboot boot failed:\n{out}")
    s = wait_home()
    if not s:
        raise SystemExit("Home did not come up within two minutes (see tools/moto.py status)")
    bad = checked(s)
    if bad:
        raise SystemExit(f"faults recorded: {bad}")
    home = not usb_access.needed(s)
    remember(tried={"serial": SERIAL, "image": str(image), "sha256": digest, "home": home, "at": time.strftime("%Y-%m-%d %H:%M")})
    say(f"{up(s)}, no faults. Try it on the phone; `tools/moto.py install{'' if home else ' --seen-home'}` writes these same bytes to slot A.")


def cmd_install(*args):
    seen = "--seen-home" in args
    arg = next((a for a in args if a != "--seen-home"), None)
    tried = state().get("tried")
    image = image_arg(arg, "tried")
    digest = sha256(image)
    if not tried or tried.get("serial") != SERIAL or tried["sha256"] != digest:
        raise SystemExit("this image has not been tried from memory: `tools/moto.py try` it first")
    if not tried.get("home") and not seen:
        raise SystemExit("not installed: this image started, but nothing has seen its Home. If it is on the phone's screen, "
                         f"`tools/moto.py install '{image}' --seen-home`; or `try` it again with USB access on and the phone unlocked")
    if not in_fastboot() and running() and in_use():
        raise SystemExit("someone is using the phone (a finger moved in the last seconds): not restarting it")
    if not to_bootloader():
        raise SystemExit("the phone did not come to its start-up menu")
    product = fastboot("getvar", "product", timeout=10)
    slot = fastboot("getvar", "current-slot", timeout=10)
    if "product: fogona" not in product or "current-slot: a" not in slot:
        raise SystemExit(f"refusing to write: {product.strip()} / {slot.strip()} (only fogona, only slot A)")
    say(f"writing {image.name} (sha256 {digest}) to boot_a; slot B is not touched")
    out = fastboot("flash", "boot_a", image, timeout=240)
    if "Writing 'boot_a'" not in out or "OKAY" not in out:
        raise SystemExit(f"flash failed:\n{out}")
    fastboot("set_active", "a", timeout=30)
    retries = fastboot("getvar", "slot-retry-count:a", timeout=10).splitlines()[0]
    fastboot("reboot", timeout=30)
    s = wait_home()
    if not s:
        raise SystemExit("installed, but Home did not come up within two minutes: `tools/moto.py try` an earlier image")
    bad = checked(s)
    remember(installed={"image": str(image), "sha256": digest, "at": time.strftime("%Y-%m-%d %H:%M")})
    say(f"installed on slot A and running ({retries}); {up(s)}{'; FAULTS: ' + str(bad) if bad else ', no faults'}")


# Motorola SM6225 ABL fastboot rejects both `flash init_boot_a` (ramdisk_size=0) and
# `erase init_boot_a`; default builds embed initfs.cpio in boot_a's Image when below
# 0x44bdf000, while A/B OTA updates init_boot_<target> directly over UFS in slot_health.rs.


def cmd_ship():
    image = cmd_build()
    cmd_try(str(image))
    cmd_install(str(image))
    built = state()["built"]
    say(f"shipped {built['commit']}: {image.relative_to(ROOT)}, sha256 {built['sha256']}")


def cmd_meter():
    s = status()
    if usb_access.needed(s):
        raise SystemExit(usb_access.needed(s))
    lines = [l for l in log_lines(s) if " movement " in l or "frames: window" in l]
    print("\n".join(lines[-20:]) or "no movement measured since the last read (the log keeps the last few)")


def cmd_status():
    s = status()
    bad = checked(s)
    print("faults:", bad or "none")
    if usb_access.needed(s):
        print(usb_access.needed(s))
    keep = [l for l in log_lines(s) if "relay:" not in l and "microphone" not in l]
    print("\n".join(keep[-15:]))


def cmd_shot(name):
    out = ROOT / "build/phone" / f"{name}.png"
    out.parent.mkdir(parents=True, exist_ok=True)
    ppm = out.with_suffix(".ppm")
    host("screenshot", ppm, timeout=120)
    try:
        from PIL import Image
        Image.open(ppm).save(out)
        ppm.unlink()
        print(out)
    except ImportError:
        print(ppm)


def touch(x, y, down):
    host("touch", round(float(x) * SCALE), round(float(y) * SCALE), 1 if down else 0, timeout=10)


def hands_off():
    """Never touch the phone for a test while someone is using it."""
    if os.environ.get("MOTO_FORCE") != "1" and running() and in_use():
        raise SystemExit("someone is using the phone (a finger moved in the last seconds): not touching it")


def cmd_tap(x, y):
    hands_off()
    touch(x, y, True)
    time.sleep(0.1)
    touch(x, y, False)


def cmd_swipe(x0, y0, x1, y1, steps=10):
    hands_off()
    x0, y0, x1, y1, steps = float(x0), float(y0), float(x1), float(y1), int(steps)
    for i in range(steps + 1):
        touch(x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps, True)
    touch(x1, y1, False)


# ---------------------------------------------------------------- how smooth it is

# what a frame may take: the panel's 60 a second, with a little room
BUDGET = {"gap avg": 17.5, "over 20 ms": 1, "waited": 0}


def _new_lines(before):
    """The log lines that came after `before` (the log keeps only the last few)."""
    now = log_lines(status())
    for k in range(min(len(before), len(now)), 0, -1):
        if before[-k:] == now[:k]:
            return now[k:]
    return now


def _measure(name, act, settle=2.5, kinds=(" movement ", "tremble ")):
    before = log_lines(status())
    act()
    time.sleep(settle)
    lines = [l for l in _new_lines(before) if any(k in l for k in kinds)]
    return [(name, l) for l in lines[-1:]]


def _number(line, key):
    import re
    m = re.search(re.escape(key) + r" ([0-9.]+)", line)
    return float(m.group(1)) if m else None


def _home_at_top():
    """Home in front, its tiles at the top, search closed: only from a Home just started
    (`try`), never one in edit mode or in someone's use, whose tiles a tour would move."""
    out = ROOT / "build/phone/smooth-check.png"
    cmd_shot("smooth-check")
    try:
        from PIL import Image
        im = Image.open(out).convert("RGB")
        # edit mode's "Done" key, black at the foot's middle
        W, H = im.size
        if sum(im.getpixel((W // 2, int(H * 0.945)))) < 200:
            raise SystemExit("Home is in edit mode (someone left it so): not touching it; `tools/moto.py try` first")
        if "home: shown" not in "\n".join(log_lines(status())[-40:]) and state().get("tried", {}).get("at", "") < time.strftime("%Y-%m-%d"):
            raise SystemExit("run the tour on a Home just started: `tools/moto.py try` first")
    except ImportError:
        pass
    cmd_swipe(180, 250, 180, 750, 12)          # the tiles to the top (or search comes down)
    time.sleep(2)
    cmd_shot("smooth-check")
    try:
        from PIL import Image
        im = Image.open(out).convert("RGB")
        # the keyboard's tray at the foot: search is open; the edge closes it
        W, H = im.size
        if sum(im.getpixel((W // 2, int(H * 0.975)))) < sum(im.getpixel((W // 2, int(H * 0.56)))) - 20:
            cmd_swipe(180, 796, 180, 400, 30)
            time.sleep(2)
    except Exception:
        pass


def _watch(seconds, kinds, before=None):
    """The log lines of `kinds` that come in the next `seconds`, read often: the status page
    keeps only the last ~500 bytes of the log, and a closing's two meter lines and Home's
    landing line come within a few hundred ms of each other, with Home's own lines after."""
    seen = before if before is not None else log_lines(status())
    found = []
    end = time.time() + seconds
    while time.time() < end:
        now = log_lines(status())
        for line in _new_lines_since(seen, now):
            if any(k in line for k in kinds):
                found.append(line)
        seen = now
        time.sleep(0.05)
    return found


def _new_lines_since(before, now):
    for k in range(min(len(before), len(now)), 0, -1):
        if before[-k:] == now[:k]:
            return now[k:]
    return now


def _gesture(points, pause=0.0, hold_end=0.0):
    """One finger along `points` (logical), as fast as the cable sends (50 to 85 ms a move),
    `pause` s between moves, held `hold_end` s at the last before it lifts."""
    for i, (x, y) in enumerate(points):
        touch(x, y, True)
        if pause and i < len(points) - 1:
            time.sleep(pause)
    if hold_end:
        time.sleep(hold_end)
    touch(points[-1][0], points[-1][1], False)


# The lead's checks of the close (round 30): each from an application opened from its tile.
#   fast flick   a short, fast swipe up from the foot: closes, lands in the tile
#   slow drag    a long slow drag up, held still, then let go: closes, lands in the tile
#   cancelled    up, then back down to the foot before lifting: the app glides back ("back:")
CLOSES = {
    "fast flick": dict(points=[(180, 796), (180, 760), (180, 690), (180, 600)], want="close"),
    "slow drag": dict(points=[(180, 796 - 16 * i) for i in range(31)], pause=0.04, hold_end=0.35, want="close"),
    "cancelled": dict(points=[(180, 796 - 25 * i) for i in range(9)] + [(180, 600 + 25 * i) for i in range(1, 8)], want="back"),
}


def _close_check(label, open_at, points, want, pause=0.0, hold_end=0.0):
    """Open the application at `open_at` from its tile, then close it with the gesture; the
    runtime's meter lines (`close: movement ...`, its second line `close: longest gap ...
    landed in its tile, which gave N %`, or `back: movement ...`) and Home's `home: landing`."""
    before = log_lines(status())
    cmd_tap(*open_at)
    opened = _watch(1.5, ("open: movement",), before)
    if not opened:
        return [(label, "no open measured: was the tile there?", False)]
    time.sleep(0.6)
    before = log_lines(status())
    _gesture(points, pause, hold_end)
    lines = _watch(2.0, (f"{want}: ", "home: landing", "close: ", "back: "), before)
    if want == "back":
        # the app is in front again: home for the next check, by a plain swipe
        time.sleep(0.5)
        cmd_swipe(180, 796, 180, 300, 30)
        _watch(1.5, ("close: movement",))
    movement = next((l for l in lines if f"{want}: movement" in l), None)
    second = next((l for l in lines if f"{want}: longest gap" in l), None)
    wrong = next((l for l in lines if ("close: movement" in l) != (want == "close") and " movement " in l), None)
    ok = movement is not None and wrong is None
    if movement and second:
        # while the cable's finger is down its moves come 50 to 85 ms apart (no finger does
        # that): a gap before the release is the cable's. After it every frame is the phone's,
        # and the longest gap there must be within a frame.
        gap_at = _number(second, "longest gap at frame")
        let_go = _number(second, "let go at")
        longest = _number(movement, "max")
        if gap_at is not None and let_go is not None and let_go > 0 and gap_at > let_go:
            ok = ok and longest is not None and longest <= 20.0
    if want == "close":
        ok = ok and second is not None and "landed in its tile" in second
    out = [(label, movement or f"no {want} measured ({'; '.join(lines[-3:]) or 'nothing'})", ok)]
    out += [(label, l, None) for l in lines if l is not movement and (l is second or "home: landing" in l or l is wrong)]
    return out


def cmd_closes(app_x=265, app_y=420, rounds=3):
    """The close, again and again: a fast flick, a slow drag and a cancelled drag, `rounds`
    times each, from the application at (app_x, app_y) on Home (Notes on a Home at the top).
    Every close must land in its tile within the frame budget; a cancelled one must go back."""
    hands_off()
    os.environ["MOTO_FORCE"] = "1"
    _home_at_top()
    rows = []
    for r in range(int(rounds)):
        for label, g in CLOSES.items():
            rows += _close_check(f"{label} {r + 1}", (float(app_x), float(app_y)), g["points"], g["want"], g.get("pause", 0.0), g.get("hold_end", 0.0))
    failed = 0
    for label, line, ok in rows:
        mark = "" if ok is None else "ok   " if ok else "BAD  "
        failed += ok is False
        print(f"{mark}{label:14} {line}")
    checks = sum(ok is not None for _, _, ok in rows)
    print(f"\n{checks - failed} of {checks} closes as they should be (landed in the tile, or back; after the release no gap over 20 ms)")
    return failed


def cmd_smooth():
    """A tour of the interactions on the phone through the cable, each measured by the
    phone's own meters: opening and closing applications (the runtime's), throws (each
    application's), Home's tremble. Every line against the budget: a frame every 16.7 ms,
    none over 20, no wait for an application's first frame. Nothing is installed or written.
    The phone must be idle (no finger in the last seconds)."""
    hands_off()
    # from here the touches are the tour's own: it does not stop for its own finger
    os.environ["MOTO_FORCE"] = "1"
    _home_at_top()
    results = []
    for name, x, y in (("Notes", 265, 420), ("Compass", 60, 420), ("Settings", 265, 676)):
        results += _measure(f"open {name}", lambda: cmd_tap(x, y), settle=1.5, kinds=("open: movement",))
        if name == "Settings":
            results += _measure("throw Settings", lambda: cmd_swipe(180, 650, 180, 250, 6))
        results += _measure(f"close {name}", lambda: cmd_swipe(180, 796, 180, 300, 30), kinds=("close: movement",))
    # the close as the owner asked for it (round 30): a fast flick, a slow drag, a cancelled one
    closes = []
    for label, g in CLOSES.items():
        closes += _close_check(label, (265, 420), g["points"], g["want"], g.get("pause", 0.0), g.get("hold_end", 0.0))
    # a throw: the coast after the finger has gone (while the cable's finger is down, its moves
    # come as the cable sends them, 50 to 85 ms apart, which no finger does)
    results += _measure("coast of Home", lambda: cmd_swipe(180, 650, 180, 350, 5), settle=2.5, kinds=("home: coast",))
    def tremble():
        host("touch", 530, 840, 1, timeout=10)
        time.sleep(1.2)
        host("touch", 530, 840, 0, timeout=10)
        time.sleep(3)
        cmd_tap(180, 756)
    results += _measure("tremble", tremble, settle=1.5, kinds=("tremble ",))
    # Done (round 24's key at the foot's middle): a tap while the lifted tile still settles can
    # be lost, and the tour must never leave Home in edit mode, so look and tap again
    for _ in range(3):
        cmd_shot("smooth-check")
        try:
            from PIL import Image
            im = Image.open(ROOT / "build/phone/smooth-check.png").convert("RGB")
            W, H = im.size
            if sum(im.getpixel((W // 2, int(H * 0.945)))) >= 200:
                break
        except ImportError:
            break
        cmd_tap(180, 756)
        time.sleep(1.5)
    else:
        print("Home is still in edit mode after the tour: tap Done")
    failed = 0
    print(f"{'':16} {'frames':>6} {'gap avg':>8} {'max':>6} {'over 20':>8} {'waited':>7}  verdict")
    for name, line in results:
        frames = _number(line, "movement") or _number(line, "tremble") or _number(line, "coast")
        avg = _number(line, "gap avg") or _number(line, "every")
        mx = _number(line, "max")
        over = _number(line, "over 20 ms") or 0
        waited = _number(line, "waited for the app") or 0
        ok = avg is not None and avg <= BUDGET["gap avg"] and over <= BUDGET["over 20 ms"] and waited <= BUDGET["waited"]
        # a throw's own frames while the cable's finger is down come as the cable sends them
        # (30 to 80 ms apart): only its average is held to the budget, loosely
        cable = name.startswith("throw") and not ok and avg is not None and avg <= 19.0 and waited == 0
        failed += not (ok or cable)
        verdict = "ok" if ok else "ok (cable)" if cable else "SLOW"
        print(f"{name:16} {frames or 0:6.0f} {avg or 0:8.1f} {mx or 0:6.1f} {over:8.0f} {waited:7.0f}  {verdict}")
    for label, line, ok in closes:
        mark = "" if ok is None else "ok   " if ok else "BAD  "
        failed += ok is False
        print(f"{mark}{label:14} {line}")
    if not results:
        print("nothing measured: was the phone on Home?")
    # (the close checks count with the rows: a BAD one is a failure like a SLOW row)
    checks = len(results) + sum(ok is not None for _, _, ok in closes)
    print(f"\n{checks - failed} of {checks} within the budget (a frame every 16.7 ms, none over 20 ms, no waiting; every close in its tile, every cancel back)")
    if failed:
        raise SystemExit(1)


def cmd_pstore(*args):
    """Read retained Fogona crash history. Use --console for the current boot log."""
    parser = argparse.ArgumentParser(prog="moto.py pstore", description=cmd_pstore.__doc__)
    parser.add_argument("--from-file", type=Path, help="64 KiB reserved region or exported VCH1 snapshot")
    parser.add_argument("--output", type=Path, help="Create a new private text archive")
    parser.add_argument("--console", action="store_true", help="Read current console instead of retained records")
    options = parser.parse_args(args)
    try:
        if options.from_file:
            with options.from_file.open("rb") as source:
                raw = source.read(pstore_console.REGION_SIZE + 1)
            if options.console:
                text = pstore_console.parse_console(raw)
            else:
                if len(raw) == pstore_console.REGION_SIZE:
                    start = pstore_console.HISTORY_OFFSET
                    raw = raw[start:start + pstore_console.HISTORY_SIZE]
                text = pstore_console.parse_history(raw)
        else:
            if not HOST.exists() or HOST.stat().st_mtime < HOST_SOURCE.stat().st_mtime:
                build_host()
            result = subprocess.run([str(HOST), "log" if options.console else "pstore"], capture_output=True, timeout=30)
            refused = usb_access.refusal(result.returncode, result.stderr)
            if refused:
                raise SystemExit(refused)
            if result.returncode:
                raise SystemExit("Failed to read handset diagnostics")
            if options.console:
                if len(result.stdout) > pstore_console.CAPACITY:
                    raise ValueError("console exceeds its reserved capacity")
                text = pstore_console.sanitize(result.stdout)
            else:
                text = pstore_console.parse_history(result.stdout)
        if options.output:
            fd = os.open(options.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as archive:
                archive.write(text)
            print(f"Wrote diagnostic archive to {options.output}")
        else:
            print(text, end="\n" if text and not text.endswith("\n") else "")
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error)) from error


COMMANDS = {"ship": cmd_ship, "build": cmd_build, "try": cmd_try, "install": cmd_install,
            "meter": cmd_meter,
            "status": cmd_status, "pstore": cmd_pstore, "shot": cmd_shot, "tap": cmd_tap, "swipe": cmd_swipe, "smooth": cmd_smooth,
            "closes": lambda *a: sys.exit(1 if cmd_closes(*a) else 0)}

if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        print(__doc__)
        sys.exit(1)
    COMMANDS[sys.argv[1]](*sys.argv[2:])
