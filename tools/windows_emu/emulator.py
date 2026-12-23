"""Native Windows QEMU guest host for the real VioletOS AArch64 image.

Windows QEMU has no file-backed RAM backend. The launcher obtains the guest
RAM mapping through QEMU's private inherited monitor pipes and accesses only its child
process, bounded to the guest's declared physical RAM. The existing Violet
network relay runs on a slice of that mapping, not a substitute network stack.
"""

from __future__ import annotations

import argparse
import binascii
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import time
import traceback

ROOT = Path(__file__).resolve().parents[2]
CACHE = Path(__file__).resolve().parent / "target/emulator-cache"
sys.path.append(str(ROOT / "tools"))
import net_relay  # noqa: E402
import root_key  # noqa: E402
import boot_manifest  # noqa: E402
from emulator_push import WINDOW, push_memory  # noqa: E402
from emulator_audio import AudioRing, HostAudio, audio_devices
from emulator_keyboard import KeyboardRing, KEYS
from emulator_trust import QEMU_SHA, SEAL, file_digest, native_environment, read_protected, tree_digest, verify_tree, write_protected
from windows_qemu import (
    RAM_BASE,
    RAM_SIZE,
    GuestRAM,
    QMP,
    MemoryWindow,
    SerialTransport,
    serial_listener,
    StateLock,
    persistent_secret,
    check_regular,
)

FRAME_ADDR = 0x79450000
WIDTH, HEIGHT = 720, 1600
FRAME_BYTES = WIDTH * HEIGHT * 4
DIRT = 0x54524944
# Mirror apps/lib/violet/src/faceplate/look.rs EMULATOR_STUDIO_BASE through the
# guest's existing preferences import. This also works with stock bundles
# built with the classic QEMU defaults for CI.
STUDIO_PREFS = b"""fp.look=Studio
fp.form=studio
fp.appearance=light
fp.theme=studio
fp.ground=theme
fp.box=theme
fp.iconTheme=scrawl
fp.icons=line
fp.switchStyle=soft
fp.missionsLook=studio
fp.typeScale=small
fp.keys=centre
fp.agentForm=edge
fp.seam=4
fp.homeGap=4
fp.homePad=12
fp.v=20
"""


def read_frame_snapshot(ram, attempts=4):
    """Copy a frame and acknowledge only an unchanged guest sequence."""
    sequence_address = FRAME_ADDR + FRAME_BYTES + 12
    for _ in range(attempts):
        sequence = ram.word(sequence_address)
        pixels = ram.read(FRAME_ADDR, FRAME_BYTES)
        if ram.word(sequence_address) == sequence:
            ram.put(sequence_address + 4, sequence)
            return sequence, pixels
    return None


def checked_path(root: Path, relative: str) -> Path:
    resolved = (root / relative).resolve()
    if not resolved.is_relative_to(root.resolve()):
        raise ValueError("Emulator manifest path escapes the image bundle")
    return resolved


def image_bundle(root: Path) -> tuple[dict, dict, Path, Path]:
    manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
    if (
        manifest.get("schemaVersion") != 1
        or manifest.get("arch") != "aarch64"
        or manifest.get("memory") != "1G"
        or manifest.get("board") != "qemu64"
        or manifest.get("machine") != "virt,gic-version=3"
        or manifest.get("cpu") != "cortex-a53"
        or manifest.get("cores") != 4
    ):
        raise ValueError(
            "Expected a Violet AArch64 emulator bundle with 1 GiB guest RAM"
        )
    plan_path = checked_path(root, manifest["imagePlan"])
    plan = json.loads(plan_path.read_text(encoding="utf-8"))
    image_dir = checked_path(root, manifest["imageDir"])
    image = checked_path(image_dir, plan["image"])
    initfs = checked_path(root, manifest["initfs"])
    image_size = image.stat().st_size
    if (
        plan.get("board") != "qemu64" or plan.get("cores") != 4
        or plan.get("load") != 0x48000000 or plan.get("entry") != plan.get("load")
        or not 0 < image_size <= 0x49000000 - 0x48000000
        or not 0 < initfs.stat().st_size <= 0x50000000 - 0x4a000000
    ):
        raise ValueError("Guest image plan lies outside the expected QEMU64 regions")
    if "verified" in plan:
        verified = plan["verified"]
        spans = []
        for field in ("kernel", "root"):
            offset, length = verified[field]
            if type(offset) is not int or type(length) is not int or not 0 <= offset < offset + length <= image_size:
                raise ValueError("Verified guest component lies outside its image")
            spans.append((offset, offset + length))
        first, second = sorted(spans)
        if first[1] > second[0]:
            raise ValueError("Verified guest components overlap")
    for field, path in (("imagePlan", plan_path), ("image", image), ("initfs", initfs)):
        with path.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        if digest != manifest["sha256"][field]:
            raise ValueError(f"Violet guest artifact failed checksum: {field}")
    return manifest, plan, image, initfs


def rollback_floor(root: Path, manifest: dict):
    path = checked_path(root, manifest["imageDir"]) / "rollback-floor"
    check_regular(path)
    if not path.exists():
        return None
    if path.stat().st_size > 32:
        raise ValueError("Invalid verified-boot rollback floor")
    text = path.read_text(encoding="ascii").strip()
    if not text.isdecimal() or int(text) > 0xFFFFFFFF:
        raise ValueError("Invalid verified-boot rollback floor")
    return int(text)


def ensure_disk(path: Path, size: int):
    check_regular(path)
    try:
        with path.open("xb") as stream:
            stream.truncate(size)
    except FileExistsError:
        if path.stat().st_size != size:
            raise ValueError(f"Existing emulator disk has unexpected size: {path.name}")


def escape(path: Path) -> str:
    return str(path.resolve()).replace(",", ",,")


def machine_args(bundle: Path, work: Path, serial_port: int) -> list[str]:
    manifest, plan, image, initfs = image_bundle(bundle)
    floor = rollback_floor(bundle, manifest)
    disk, packages = work / "emulator.disk", work / "emulator.packages"
    ensure_disk(disk, RAM_SIZE)
    ensure_disk(packages, 4 * 1024**2)
    args = [
        "-machine",
        manifest["machine"],
        "-cpu",
        manifest["cpu"],
        "-accel",
        "tcg",
        "-m",
        "1G",
        "-smp",
        str(plan.get("cores", manifest["cores"])),
        "-S",
        "-display",
        "none",
        "-monitor",
        "none",
        "-global",
        "virtio-mmio.force-legacy=false",
        "-no-reboot",
        "-netdev",
        "user,id=wifi,restrict=on",
        "-device",
        "virtio-net-device,netdev=wifi,bus=virtio-mmio-bus.8,mac=52:54:00:56:00:01",
        "-object",
        "rng-builtin,id=entropy",
        "-device",
        "virtio-rng-device,rng=entropy,bus=virtio-mmio-bus.16",
        "-drive",
        f"if=none,id=violetdisk,format=raw,file={escape(disk)}",
        "-device",
        "virtio-blk-device,drive=violetdisk,bus=virtio-mmio-bus.0",
        "-drive",
        f"if=none,id=packages,format=raw,file={escape(packages)}",
        "-device",
        "virtio-blk-device,drive=packages,bus=virtio-mmio-bus.24",
        "-device",
        f"loader,file={escape(image)},addr={plan['load']:#x},force-raw=on",
        "-device",
        f"loader,addr={plan['entry']:#x},cpu-num=0",
        "-device",
        f"loader,file={escape(initfs)},addr=0x4a000000,force-raw=on",
        "-chardev",
        f"socket,id=serial,host=127.0.0.1,port={serial_port},server=off",
        "-serial",
        "chardev:serial",
        "-qmp",
        "stdio",
    ]
    # The upstream emulator fixtures: a virtual Wi-Fi AP, battery, watchdog,
    # touch scenario and no UART frame doorbell (the viewer polls the dirty tail).
    name = b"VIOLET LAB"
    network = struct.pack("<I", binascii.crc32(name) or 2) + name.ljust(16, b"\0")
    for offset in range(0, len(network), 4):
        args += [
            "-device",
            f"loader,addr={0x49001100 + offset:#x},data={int.from_bytes(network[offset : offset + 4], 'little')},data-len=4",
        ]
    for address, value in (
        (0x49001000, 1),
        (0x49002000, 85),
        (0x49000000, 0),
        (0x49000010, 0),
        (0x49005000, 0),
    ):
        args += ["-device", f"loader,addr={address:#x},data={value},data-len=4"]
    if floor is not None:
        args += boot_manifest.floor_devices(floor)
    return args


class Emulator:
    def __init__(self, qemu: Path, bundle: Path, work: Path, diagnostics=False):
        self.work = work
        work.mkdir(parents=True, exist_ok=True)
        self.resources = ExitStack()
        self.log = (
            self.resources.enter_context((work / "guest.log").open("wb"))
            if diagnostics else subprocess.DEVNULL
        )
        try:
            existing = any((work / name).exists() for name in ("emulator.disk", "emulator.packages"))
            key = persistent_secret(work / "root-key.dpapi", 32, existing=existing)
            listener = self.resources.enter_context(serial_listener())
            args = machine_args(bundle, work, listener.getsockname()[1])
            self.process = subprocess.Popen(
                [str(qemu.resolve()), *args],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=self.log,
                cwd=qemu.parent,
                env=native_environment(),
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
            self.resources.callback(self.stop_process, self.process)
            self.qmp = QMP(self.process)
            self.resources.callback(self.stop_monitor, self.qmp)
            self.serial = SerialTransport(listener, self.process, work / "guest-serial.log" if diagnostics else None)
            listener.close()
            self.resources.callback(self.serial.close)
            self.ram = GuestRAM(self.process, self.qmp)
            self.resources.callback(self.ram.close)
            self.keyboard = KeyboardRing(self.ram)
            self.last_frame = None
            self.ram.write(root_key.ADDRESS, root_key.blob(key))
            self.network = net_relay.Relay(
                memory=MemoryWindow(self.ram, RAM_BASE + net_relay.PAGE, net_relay.SIZE)
            )
            self.resources.callback(self.network.stop)
            self.network.start()
            self.qmp.command("cont")
        except BaseException:
            self.close()
            raise

    def wait_frame(self, timeout: float = 120):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise RuntimeError("QEMU exited during guest boot; use --diagnostics to capture guest.log")
            if self.ram.word(FRAME_ADDR + FRAME_BYTES) == DIRT:
                return
            time.sleep(0.1)
        raise TimeoutError("VioletOS framebuffer did not become ready; use --diagnostics to capture guest.log")

    def frame(self):
        from PIL import Image

        snapshot = read_frame_snapshot(self.ram)
        if snapshot is not None:
            sequence, data = snapshot
            image = Image.frombytes("RGB", (WIDTH, HEIGHT), data, "raw", "BGRX")
            self.last_frame = sequence, image
        if self.last_frame is None:
            raise TimeoutError("Guest framebuffer is still updating")
        return self.last_frame

    def guest_log(self) -> str:
        ring = self.ram.read(0x49220000, 4096)
        count = struct.unpack_from("<I", ring, 4)[0]
        data = ring[8:]
        if count <= len(data):
            return data[:count].decode(errors="replace")
        cursor = count % len(data)
        return (data[cursor:] + data[:cursor]).decode(errors="replace")

    def touch(self, x: int, y: int, down: bool):
        if down:
            x, y = max(0, min(x, WIDTH - 1)), max(0, min(y, HEIGHT - 1))
            report = bytes((9, x >> 4, y >> 4, ((x & 15) << 4) | (y & 15), 1, 1))
        else:
            report = bytes(6)
        self.serial.send(report)

    @staticmethod
    def stop_monitor(monitor: QMP):
        try:
            monitor.command("quit")
        except (OSError, RuntimeError, ConnectionError):
            pass
        finally:
            monitor.close()

    @staticmethod
    def stop_process(process: subprocess.Popen):
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)

    def close(self):
        # Each cleanup runs even if another cleanup fails. The order stops
        # networking, releases the RAM handle and UART, then quits QEMU.
        self.resources.close()


def home_indicator(x: int, y: int) -> bool:
    """The small bottom-centre gesture handle, in guest coordinates."""
    return HEIGHT - 36 <= y < HEIGHT and abs(x - WIDTH // 2) <= WIDTH // 6


def home_swipe_reports():
    """A brisk, continuous upward touch from the guest's bottom edge."""
    return [(WIDTH // 2, HEIGHT - 10 - 55 * step, True) for step in range(11)] + [(0, 0, False)]


def view(emulator: Emulator, live_audio: bool = False):
    import tkinter as tk
    from tkinter import ttk
    from PIL import ImageTk, Image

    root = tk.Tk()
    root.title("VioletOS Phone · Windows emulator")
    height = min(800, max(320, root.winfo_screenheight() - 300))
    width = round(height * WIDTH / HEIGHT)
    canvas = tk.Canvas(
        root, width=width, height=height, background="#130f1e", highlightthickness=0
    )
    canvas.pack(fill="both", expand=True)
    audio = None
    audio_on = tk.BooleanVar(value=False)
    audio_status = tk.StringVar(value="")
    input_choice = tk.StringVar()
    output_choice = tk.StringVar()
    device_ids = []
    selectors = []
    try:
        defaults, choices = audio_devices()
        for default, devices, variable, label in zip(
            defaults, choices, (input_choice, output_choice), ("Microphone", "Speaker")
        ):
            entries = {f"{index}: {name}": index for index, name in devices.items()}
            device_ids.append(entries)
            variable.set(
                next((name for name, index in entries.items() if index == default), "")
            )
            tk.Label(root, text=label).pack(anchor="w")
            selector = ttk.Combobox(
                root,
                textvariable=variable,
                values=list(entries),
                state="readonly",
                width=1,
            )
            selector.pack(fill="x")
            selectors.append(selector)
    except Exception as error:
        audio_status.set(f"Audio unavailable: {error}")
    mic_level = tk.IntVar(value=0)

    def toggle_audio():
        nonlocal audio
        if audio_on.get():
            try:
                audio = HostAudio(
                    AudioRing(emulator.ram),
                    device_ids[0][input_choice.get()],
                    device_ids[1][output_choice.get()],
                )
                for selector in selectors:
                    selector.configure(state="disabled")
                audio_status.set("Audio enabled; microphone follows phone")
            except Exception as error:
                audio_on.set(False)
                audio_status.set(f"Audio unavailable: {error}")
        elif audio is not None:
            audio.close()
            audio = None
            audio_status.set("")
            mic_level.set(0)
            for selector in selectors:
                selector.configure(state="readonly")

    tk.Checkbutton(
        root,
        text="Enable host microphone and speaker",
        variable=audio_on,
        command=toggle_audio,
    ).pack()
    tk.Label(root, textvariable=audio_status, wraplength=width).pack()
    ttk.Progressbar(root, variable=mic_level, maximum=100).pack(fill="x")
    if live_audio:
        audio_on.set(True)
        toggle_audio()
    previous = None
    last_refresh = 0.0
    photo = None
    held = False
    pending_home = None
    swiping = False
    item = canvas.create_image(0, 0, anchor="nw")
    keyboard_status = tk.StringVar(
        value="Click the phone screen to type · Ctrl+V pastes"
    )
    tk.Label(root, textvariable=keyboard_status, wraplength=width).pack()

    def keypress(event):
        if event.state & 0x4:  # Control shortcuts stay local except Paste.
            if event.keysym.lower() == "v":
                try:
                    emulator.keyboard.text(root.clipboard_get())
                except tk.TclError:
                    pass
                return "break"
            return None
        if event.keysym in KEYS:
            emulator.keyboard.key(event.keysym)
            return "break"
        if event.char and event.char.isprintable():
            emulator.keyboard.text(event.char)
            return "break"
        return None

    canvas.bind("<KeyPress>", keypress)

    def update():
        nonlocal previous, last_refresh, photo
        if audio is not None:
            try:
                audio.update()
                mic_level.set(min(100, audio.input_peak * 100 // 10000))
                audio_status.set(
                    "Microphone live · echo cancellation"
                    if audio.input is not None
                    else "Microphone idle · waiting for phone"
                )
            except Exception as error:
                audio_on.set(False)
                toggle_audio()
                audio_status.set(f"Audio unavailable: {error}")
        try:
            emulator.keyboard.poll()
            if emulator.keyboard.error:
                keyboard_status.set(emulator.keyboard.error)
                emulator.keyboard.error = ""
            seq = emulator.ram.word(FRAME_ADDR + FRAME_BYTES + 12)
            now = time.monotonic()
            # Some guest writers update pixels without advancing DIRT.seq.
            if seq != previous or photo is None or now - last_refresh >= 0.25:
                try:
                    previous, frame = emulator.frame()
                except TimeoutError:
                    root.after(33, update)
                    return
                frame = frame.resize((width, height), Image.Resampling.BILINEAR)
                photo = ImageTk.PhotoImage(frame)
                canvas.itemconfigure(item, image=photo)
                last_refresh = now
            root.after(33, update)
        except (OSError, RuntimeError) as error:
            # Preserve the cause across restarts (guest.log is replaced at boot).
            with (emulator.work / "viewer-crash.log").open("w", encoding="utf-8") as log:
                log.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} QEMU exit={emulator.process.poll()} error={type(error).__name__}\n")
            traceback.print_exc()
            root.destroy()

    def home_action(_event=None):
        nonlocal held, pending_home, swiping
        if swiping:
            return "break"
        emulator.keyboard.cancel()
        pending_home = None
        if held:
            emulator.touch(0, 0, False)
            held = False
        swiping = True
        reports = iter(home_swipe_reports())

        def next_report():
            nonlocal swiping
            report = next(reports, None)
            if report is None:
                swiping = False
                return
            emulator.touch(*report)
            root.after(22, next_report)

        next_report()
        return "break"

    def coordinates(event):
        return event.x * WIDTH // width, event.y * HEIGHT // height

    def press(event):
        nonlocal held, pending_home
        if swiping:
            return
        emulator.keyboard.cancel()
        canvas.focus_set()
        x, y = coordinates(event)
        if home_indicator(x, y):
            # A click on the indicator generates a complete swipe. A real drag
            # starts at the original touch position and follows the mouse.
            pending_home = (x, y)
            return
        held = True
        emulator.touch(x, y, True)

    def drag(event):
        nonlocal held, pending_home
        if swiping:
            return
        x, y = coordinates(event)
        if pending_home is not None:
            start_x, start_y = pending_home
            if abs(x - start_x) + abs(y - start_y) < 12:
                return
            emulator.touch(start_x, start_y, True)
            held = True
            pending_home = None
        if held:
            emulator.touch(x, y, True)

    def release(event):
        nonlocal held, pending_home
        if event.type == tk.EventType.FocusOut:
            emulator.keyboard.cancel()
        if pending_home is not None:
            pending_home = None
            if event.type == tk.EventType.ButtonRelease:
                home_action()
        if held:
            emulator.touch(0, 0, False)
            held = False

    ttk.Button(root, text="Home (Ctrl+H)", command=home_action).pack(fill="x")
    root.bind("<Control-h>", home_action)
    canvas.bind("<ButtonPress-1>", press)
    canvas.bind("<B1-Motion>", drag)
    canvas.bind("<ButtonRelease-1>", release)
    root.bind("<FocusOut>", release)
    # The controls can contain much longer device names than the phone is wide.
    # Keep the client width equal to the rendered guest and its input coordinates.
    root.update_idletasks()
    root.geometry(f"{width}x{root.winfo_reqheight()}")
    root.resizable(False, False)
    root.after(0, update)
    try:
        root.mainloop()
    finally:
        if audio is not None:
            audio.close()


class StudioPreferencesRefused(RuntimeError):
    pass


def apply_studio_preferences(guest, timeout=120):
    """A first framebuffer may appear before the new guest disk is writable."""
    window = MemoryWindow(guest.ram, RAM_BASE + WINDOW, 0x11000)
    deadline = time.monotonic() + timeout
    while (remaining := deadline - time.monotonic()) > 0:
        if guest.process.poll() is not None:
            raise RuntimeError("QEMU exited while applying Studio preferences")
        if push_memory(window, "data/twin_prefs.blob", STUDIO_PREFS, first_timeout=remaining):
            return
        time.sleep(min(0.5, max(0, deadline - time.monotonic())))
    raise StudioPreferencesRefused("Guest refused the initial Studio preferences")


def resolve_launch(args):
    qemu_default = args.qemu is None
    bundle_default = args.bundle is None
    qemu = (args.qemu or CACHE / "qemu/qemu-system-aarch64.exe").absolute()
    bundle = (args.bundle or CACHE / "release-image/Violet Agent/Violet Agent.app/Contents/Resources/Emulator").absolute()
    check_regular(qemu)
    qemu_trusted = False
    if qemu_default or (qemu.parent / SEAL).exists():
        if qemu.name != "qemu-system-aarch64.exe":
            raise ValueError("Expected the prepared QEMU executable")
        verify_tree(qemu.parent, "qemu", QEMU_SHA)
        qemu_trusted = True
    guest_trusted = False
    image_bundle(bundle)
    if bundle_default or (bundle / SEAL).exists():
        verify_tree(bundle, "guest")
        guest_trusted = True
    if qemu_trusted and guest_trusted:
        identity = "official"
    else:
        identity = hashlib.sha256((file_digest(qemu) + tree_digest(bundle)).encode()).hexdigest()
    default = Path(os.environ["LOCALAPPDATA"]) / "VioletOS Windows Emulator"
    state = (args.state or (default if identity == "official" else default.with_name("VioletOS Custom Emulator " + identity[:20]))).absolute()
    return qemu, bundle, state, identity


def bind_profile(state, identity):
    if any((state / name).exists() for name in ("emulator.disk", "emulator.packages")) and not (state / "root-key.dpapi").is_file():
        raise ValueError("Existing emulator profile is missing its protected root key")
    path = state / "profile-binding.dpapi"
    if path.exists():
        if read_protected(path) != {"identity": identity}:
            raise ValueError("This emulator profile belongs to a different trust identity")
    else:
        if identity != "official" and any((state / name).exists() for name in ("root-key.dpapi", "emulator.disk", "emulator.packages")):
            raise ValueError("Custom emulator images require a new or previously bound custom profile")
        write_protected(path, {"identity": identity})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", type=Path, help="Explicit offline QEMU executable (user-trusted if unprepared)")
    parser.add_argument("--bundle", type=Path, help="Explicit offline guest bundle (isolated if unprepared)")
    parser.add_argument("--state", type=Path, help="Emulator profile directory")
    parser.add_argument("--screenshot", type=Path, help="Capture a guest frame and stop")
    parser.add_argument("--live-audio", action="store_true", help="Enable microphone and speaker")
    parser.add_argument("--diagnostics", action="store_true", help="Opt in to persistent raw QEMU and guest UART logs")
    args = parser.parse_args()
    qemu, bundle, state, identity = resolve_launch(args)
    with StateLock(state):
        bind_profile(state, identity)
        # A pending marker survives interrupted first boot without changing
        # preferences on an already established emulator profile.
        pending = state / "studio-pending"
        if not (state / "emulator.disk").exists():
            pending.touch()
        for attempt in range(2):
            guest = Emulator(qemu, bundle, state, diagnostics=args.diagnostics)
            try:
                guest.wait_frame()
                if pending.exists():
                    try:
                        apply_studio_preferences(guest, timeout=10 if attempt == 0 else 120)
                    except (StudioPreferencesRefused, TimeoutError):
                        if attempt == 0:
                            # A new encrypted disk may need a reboot before its
                            # settings mailbox accepts files. Keep the marker.
                            continue
                        raise
                    pending.unlink()
                if args.screenshot:
                    time.sleep(15)
                    _, frame = guest.frame()
                    args.screenshot.parent.mkdir(parents=True, exist_ok=True)
                    frame.save(args.screenshot)
                else:
                    view(guest, args.live_audio)
                return
            finally:
                guest.close()


if __name__ == "__main__":
    main()
