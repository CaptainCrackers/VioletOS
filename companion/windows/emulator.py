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
import re
import socket
import struct
import subprocess
import sys
import time
import traceback
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
CACHE = Path(__file__).resolve().parent / "target/emulator-cache"
sys.path.append(str(ROOT / "tools"))
import net_relay  # noqa: E402
import root_key  # noqa: E402
from emulator_push import push_memory  # noqa: E402
from emulator_audio import AudioRing, HostAudio, audio_devices
from emulator_keyboard import KeyboardRing, KEYS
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
    dpapi,
)

FRAME_ADDR = 0x79450000
WIDTH, HEIGHT = 720, 1600
FRAME_BYTES = WIDTH * HEIGHT * 4
DIRT = 0x54524944
UPLOAD = 0x49100000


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
    ):
        raise ValueError(
            "Expected a Violet AArch64 emulator bundle with 1 GiB guest RAM"
        )
    plan_path = checked_path(root, manifest["imagePlan"])
    plan = json.loads(plan_path.read_text(encoding="utf-8"))
    image = checked_path(checked_path(root, manifest["imageDir"]), plan["image"])
    initfs = checked_path(root, manifest["initfs"])
    for field, path in (("imagePlan", plan_path), ("image", image), ("initfs", initfs)):
        with path.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        if digest != manifest["sha256"][field]:
            raise ValueError(f"Violet guest artifact failed checksum: {field}")
    if (
        not RAM_BASE <= plan["load"] < RAM_BASE + RAM_SIZE
        or not RAM_BASE <= plan["entry"] < RAM_BASE + RAM_SIZE
    ):
        raise ValueError("Guest image plan lies outside the declared RAM")
    return manifest, plan, image, initfs


def free_port() -> int:
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def ensure_disk(path: Path, size: int):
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
    return args


class Emulator:
    def __init__(
        self, qemu: Path, bundle: Path, work: Path, relay_port: int | None = None
    ):
        self.work = work
        work.mkdir(parents=True, exist_ok=True)
        self.resources = ExitStack()
        self.log = self.resources.enter_context((work / "guest.log").open("wb"))
        try:
            listener = self.resources.enter_context(serial_listener())
            args = machine_args(bundle, work, listener.getsockname()[1])
            self.process = subprocess.Popen(
                [str(qemu.resolve()), *args],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=self.log,
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
            self.resources.callback(self.stop_process, self.process)
            self.qmp = QMP(self.process)
            self.resources.callback(self.stop_monitor, self.qmp)
            self.serial = SerialTransport(listener, self.process, work / "guest-serial.log")
            listener.close()
            self.resources.callback(self.serial.close)
            self.ram = GuestRAM(self.process, self.qmp)
            self.resources.callback(self.ram.close)
            self.keyboard = KeyboardRing(self.ram)
            self.last_frame = None
            key = persistent_secret(work / "root-key.dpapi", 32)
            self.ram.write(root_key.ADDRESS, root_key.blob(key))
            self.network = net_relay.Relay(
                memory=MemoryWindow(self.ram, RAM_BASE + net_relay.PAGE, net_relay.SIZE)
            )
            if relay_port is not None:
                self.network.hosts["agent-relay.violet"] = f"127.0.0.1:{relay_port}"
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
                raise RuntimeError("QEMU exited during guest boot; check guest.log")
            if self.ram.word(FRAME_ADDR + FRAME_BYTES) == DIRT:
                return
            time.sleep(0.1)
        raise TimeoutError("VioletOS framebuffer did not become ready; check guest.log")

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


class LocalRelay:
    def __init__(self, state: Path):
        self.port = free_port()
        self.log = (state / "relay.log").open("wb")
        self.process = subprocess.Popen(
            [
                sys.executable,
                "-B",
                str(ROOT / "tools/chariot-relay/relay.py"),
                "--host",
                "127.0.0.1",
                "--port",
                str(self.port),
            ],
            stdout=self.log,
            stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if self.process.poll() is not None:
                    raise RuntimeError("Local agent relay exited during startup")
                try:
                    with urllib.request.urlopen(
                        f"http://127.0.0.1:{self.port}/health", timeout=1
                    ) as response:
                        if response.status == 200:
                            return
                except OSError:
                    time.sleep(0.1)
            raise TimeoutError("Local agent relay did not start")
        except BaseException:
            self.close()
            raise

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(timeout=5)
        self.log.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def companion_command(cli: Path, state: Path, *args: str, timeout=60):
    result = subprocess.run(
        [str(cli), "--profile", str(state / "companion-profile"), *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
        creationflags=subprocess.CREATE_NO_WINDOW,
    )
    if result.returncode:
        raise RuntimeError(
            f"Windows companion {args[0]} failed: {result.stderr.strip()}"
        )
    return result.stdout.strip()


def provision(cli: Path, args, relay: LocalRelay) -> Emulator:
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

    state = args.state
    (state / ".violet-emulator").touch(exist_ok=True)
    identity = persistent_secret(state / "guest-identity.dpapi", 48)
    seed, pairing_id = identity[:32], identity[32:]
    public = (
        Ed25519PrivateKey.from_private_bytes(seed).public_key().public_bytes_raw().hex()
    )
    desktop_key = companion_command(
        cli, state, "emulator-profile", public, f"http://127.0.0.1:{relay.port}"
    )
    if not re.fullmatch(r"[0-9a-f]{64}", desktop_key):
        raise RuntimeError("Companion did not provide a valid emulator public key")
    marker = state / "provisioned.json"
    desired = {
        "schema": 1,
        "guest": public,
        "desktop": desktop_key,
        "image": image_bundle(args.bundle)[0]["imageVersion"],
    }
    existing = (
        json.loads(marker.read_text(encoding="utf-8")) if marker.exists() else None
    )
    if existing is not None and (
        not (state / "emulator.disk").is_file()
        or not (state / "root-key.dpapi").is_file()
    ):
        raise RuntimeError(
            "Provisioned emulator disk or key is missing; use a new isolated emulator state."
        )
    if (
        existing is not None
        and existing.get("guest") == public
        and existing.get("desktop") == desktop_key
    ):
        return Emulator(args.qemu, args.bundle, state, relay.port)

    networks = b"VIOLET LAB".hex().encode() + b" open\n"
    agent = f"seed {seed.hex()}\nname Violet\npeer {desktop_key}\npeer_name Violet for Windows\npairing {pairing_id.hex()}\nrelay http://agent-relay.violet\n".encode()
    # A successful RAM mailbox transfer is not proof that the asynchronous
    # guest filesystem writeback survived shutdown. Validate the persisted
    # network and pairing by authenticating after each provisioning reboot.
    for attempt in range(2):
        guest = Emulator(args.qemu, args.bundle, state, relay.port)
        try:
            guest.wait_frame()
            window = MemoryWindow(guest.ram, UPLOAD, 0x11000)
            if not push_memory(window, "data/networks", networks, first_timeout=120):
                raise RuntimeError("Guest refused virtual Wi-Fi provisioning")
            if not push_memory(window, "data/agent", agent, first_timeout=120):
                raise RuntimeError("Guest refused emulator pairing provisioning")
            time.sleep(8)
        finally:
            guest.close()
        guest = Emulator(args.qemu, args.bundle, state, relay.port)
        try:
            guest.wait_frame()
            companion_command(cli, state, "apps", timeout=100)
            temporary = marker.with_suffix(".next")
            temporary.write_text(json.dumps(desired), encoding="utf-8")
            os.replace(temporary, marker)
            return guest
        except (RuntimeError, TimeoutError, subprocess.TimeoutExpired):
            guest.close()
            if attempt == 1:
                raise
            print(
                "Guest provisioning verification failed; retrying the isolated emulator identity.",
                flush=True,
            )
        except BaseException:
            guest.close()
            raise
    raise AssertionError("Unreachable provisioning state")


def home_indicator(x: int, y: int) -> bool:
    """The small bottom-centre gesture handle, in guest coordinates."""
    return HEIGHT - 36 <= y < HEIGHT and abs(x - WIDTH // 2) <= WIDTH // 6


def home_swipe_reports():
    """A brisk, continuous upward touch from the guest's bottom edge."""
    return [(WIDTH // 2, HEIGHT - 10 - 55 * step, True) for step in range(11)] + [(0, 0, False)]


def view(emulator: Emulator, live_audio: bool = False, service=None):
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
        if service is not None and service.poll() is not None:
            audio_on.set(False)
            toggle_audio()
            audio_status.set(
                "Local companion stopped. See conversation.log in the emulator state."
            )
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
        except (OSError, RuntimeError):
            # Preserve the cause across restarts (guest.log is replaced at boot).
            with (emulator.work / "viewer-crash.log").open("a", encoding="utf-8") as log:
                log.write(f"\n{time.strftime('%Y-%m-%d %H:%M:%S')} QEMU exit={emulator.process.poll()}\n")
                traceback.print_exc(file=log)
            traceback.print_exc()
            root.destroy()

    def home_action(_event=None):
        nonlocal held, pending_home, swiping
        if swiping:
            return "break"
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


def wait_color(guest: Emulator, color: tuple[int, int, int], timeout: float = 60):
    """The deterministic fixture fills the app surface with a known RGB value."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if guest.process.poll() is not None:
            raise RuntimeError("Guest stopped while rendering the acceptance app")
        _, frame = guest.frame()
        if frame.getpixel((350, 600)) == color:
            return frame
        time.sleep(0.3)
    raise TimeoutError(f"Guest acceptance app did not render RGB {color}")


def exercise_app(guest: Emulator, state: Path):
    try:
        before = wait_color(guest, (12, 60, 90))
        before.save(state / "app-open.png")
        guest.touch(360, 1080, True)
        time.sleep(0.2)
        guest.touch(0, 0, False)
        after = wait_color(guest, (15, 128, 80), timeout=20)
        after.save(state / "app-touch.png")
        assert guest.keyboard.text("VioletX")
        assert guest.keyboard.key("BackSpace")
        assert guest.keyboard.text("!")
        assert guest.keyboard.key("Return")
        deadline = time.monotonic() + 15
        while not guest.keyboard.idle and time.monotonic() < deadline:
            guest.keyboard.poll()
            time.sleep(0.02)
        if not guest.keyboard.idle or guest.keyboard.error:
            raise RuntimeError("Keyboard transport failed: " + guest.keyboard.error)
        wait_color(guest, (110, 75, 150), timeout=12).save(state / "app-keyboard.png")
        print("Real guest keyboard text, correction and Return passed.", flush=True)
    except BaseException:
        _, frame = guest.frame()
        frame.save(state / "app-failure.png")
        relevant = [
            line
            for line in guest.guest_log().splitlines()
            if any(
                word in line.lower()
                for word in ("python", "traceback", "exception", "win-check", "error")
            )
            and "violet-agent:" not in line
        ]
        print("Guest diagnostics: " + "\n".join(relevant[-15:]), flush=True)
        raise


def exercise_bundle(guest: Emulator, cli: Path, state: Path):
    """Install a real multi-file bundle and check its helper, asset and touch."""
    from build_python import build

    package = build(Path(__file__).resolve().parent / "tests/guest_bundle", state / "bundle-check.vbdl", check=True, bundle=True)
    print(companion_command(cli, state, "install", "bundlecheck", "Bundle Check", str(package), timeout=120), flush=True)
    print(companion_command(cli, state, "open", "bundlecheck", timeout=100), flush=True)
    wait_color(guest, (31, 75, 109)).save(state / "bundle-initial.png")
    guest.touch(360, 800, True)
    time.sleep(0.2)
    guest.touch(0, 0, False)
    wait_color(guest, (15, 128, 80), timeout=15).save(state / "bundle-touched.png")
    print("Real guest mounted VBDL1, imported its helper, read its asset and received touch.", flush=True)


def stop_companion(service: subprocess.Popen):
    if service.stdin is not None:
        service.stdin.close()
    try:
        service.wait(timeout=10)
    except subprocess.TimeoutExpired:
        service.terminate()
        service.wait(timeout=10)


def converse(
    guest: Emulator,
    cli: Path,
    state: Path,
    model: str,
    live_audio: bool,
    app_model: bool,
):
    companion_command(cli, state, "open", "agent", timeout=100)
    with (state / "conversation.log").open("wb") as log:
        service = subprocess.Popen(
            [
                str(cli),
                "--profile",
                str(state / "companion-profile"),
                "serve",
                "--ollama",
                model,
                "--voice",
                "--stop-on-eof",
                *(["--app-model"] if app_model else []),
            ],
            stdin=subprocess.PIPE,
            stdout=log,
            stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        try:
            view(guest, live_audio, service)
        finally:
            stop_companion(service)


def synthetic_voice_turn(
    guest: Emulator,
    cli: Path,
    state: Path,
    model: str | None = None,
    barge: bool = False,
    dictation: bool = False,
):
    """Inject a known waveform in the real guest mic and verify its reply."""
    voice_python = CACHE.parent / "voice-runtime/Scripts/python.exe"
    if not voice_python.is_file():
        raise RuntimeError("Run prepare_voice.py before voice acceptance")

    # Use the same real local speech synthesizer, then resample to the phone's
    # microphone rate. The fixture never accesses physical audio devices.
    def waveform(phrase):
        return subprocess.check_output(
            [
                str(voice_python),
                "-B",
                "-c",
                "import sys; from voice_worker import sapi_synthesize as synthesize; import numpy as np; "
                "x=np.frombuffer(synthesize(sys.argv[1]),dtype='<i2'); "
                "sys.stdout.buffer.write(np.interp(np.arange(0,len(x),1.5),np.arange(len(x)),x).astype('<i2').tobytes())",
                phrase,
            ],
            cwd=Path(__file__).resolve().parent,
            timeout=60,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )

    first = waveform(
        "Dictation testing on Windows"
        if dictation
        else "Violet voice test please keep talking while I listen"
        if barge
        else "Violet voice test"
    )
    second = waveform("Wait a moment I have a different question") if barge else None
    profile_file = state / "companion-profile/profile.dpapi"

    def turns():
        return json.loads(dpapi(profile_file.read_bytes(), False))["chat"]["turns"]

    existing = {turn["id"] for turn in turns()}
    companion_command(cli, state, "open", "agent", timeout=100)
    ring = AudioRing(guest.ram)
    provider = ["--ollama", model] if model else ["--echo-test"]
    with (state / "voice-service.log").open("wb") as log:
        service = subprocess.Popen(
            [
                str(cli),
                "--profile",
                str(state / "companion-profile"),
                "serve",
                *provider,
                "--voice",
                "--stop-on-eof",
            ],
            stdin=subprocess.PIPE,
            stdout=log,
            stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        try:
            time.sleep(7)
            if dictation or not ring.wants_mic():
                guest.touch(576 if dictation else 650, 1520, True)
                time.sleep(0.2)
                guest.touch(0, 0, False)
            deadline = time.monotonic() + 30
            while not ring.wants_mic():
                if service.poll() is not None or time.monotonic() > deadline:
                    raise TimeoutError("The guest did not activate its microphone")
                time.sleep(0.2)

            def feed(speech, tail=1.5, lead=0.6):
                samples = (
                    bytes(round(lead * 32000)) + speech + bytes(round(tail * 32000))
                )
                next_tick = time.monotonic()
                for offset in range(0, len(samples), 640):
                    ring.capture(samples[offset : offset + 640])
                    next_tick = max(next_tick + 0.02, time.monotonic())
                    time.sleep(max(0, next_tick - time.monotonic()))

            def wait_for(predicate, timeout=90):
                deadline = time.monotonic() + timeout
                while time.monotonic() < deadline:
                    if service.poll() is not None:
                        raise RuntimeError(
                            "Voice companion stopped; check voice-service.log"
                        )
                    status = (state / "voice-service.log").read_text(encoding="utf-8")
                    if predicate(status, ring.controls()):
                        return
                    ring.capture(bytes(640))
                    time.sleep(0.02)
                raise TimeoutError(
                    "Voice acceptance timed out; check voice-service.log"
                )

            def completed_turn(current, phrase):
                return any(
                    phrase in turn["text"].lower()
                    and isinstance(turn["outcome"], dict)
                    and "Done" in turn["outcome"]
                    for turn in current
                )

            feed(first)
            if dictation:
                guest.touch(576, 1520, True)
                time.sleep(0.2)
                guest.touch(0, 0, False)
                wait_for(lambda status, words: "Dictation transcribed." in status)
                _, frame = guest.frame()
                frame.save(state / "dictation-draft.png")
                assert guest.keyboard.key("Return")
                deadline = time.monotonic() + 10
                while not guest.keyboard.idle and time.monotonic() < deadline:
                    guest.keyboard.poll()
                    time.sleep(0.03)
                if guest.keyboard.error or not guest.keyboard.idle:
                    raise RuntimeError("Dictation draft submission failed")
                time.sleep(3)
            elif barge:
                wait_for(
                    lambda status, words: (
                        "Voice reply started." in status and words[3] & 1
                    )
                )
                # Interrupt before the previous reply reports completion. The
                # second phrase is acoustically and semantically independent.
                assert (
                    "Voice reply played."
                    not in (state / "voice-service.log").read_text()
                )
                feed(second, tail=1.5, lead=0.1)
                wait_for(
                    lambda status, words: (
                        "Voice reply paused for speech." in status
                        and "Voice reply interrupted." in status
                        and status.count("Voice reply started.") >= 2
                        and "Voice reply played." in status
                    )
                )

            else:
                heard = False

                def played(status, words):
                    nonlocal heard
                    if (
                        "Voice reply started." in status
                        and words[10] > 200
                        and words[11] > 24000
                        and words[3] & 1
                    ):
                        heard = True
                    return heard and "Voice reply played." in status

                wait_for(played)

            _, frame = guest.frame()
            frame.save(state / "agent-voice.png")
        except Exception:
            _, failed_frame = guest.frame()
            failed_frame.save(state / "voice-failure.png")
            raise
        finally:
            stop_companion(service)
    # Inspect the journal after the companion releases its profile. Opening
    # the DPAPI file while Windows replaces it would interfere with the save.
    current = [turn for turn in turns() if turn["id"] not in existing]
    # ASR need not reproduce every word verbatim. Distinctive content from
    # both independent utterances must be present in their completed turns.
    first_intent = (
        "testing on windows" if dictation else "keep talking" if barge else "voice test"
    )
    if not completed_turn(current, first_intent):
        raise AssertionError("Missing completed voice test turn")
    if dictation:
        print(
            "Real guest dictation passed: microphone transcribed into the editable draft and Return submitted the completed text turn.",
            flush=True,
        )
    elif barge:
        if not completed_turn(current, "different question"):
            raise AssertionError("Missing completed interruption turn")
        print(
            "Real guest interruption passed: paused playback, accepted new speech, stopped previous reply, and played the follow-up.",
            flush=True,
        )
    else:
        print(
            "Real guest voice acceptance passed: recognized speech, completed AI turn, and acknowledged guest speaker PCM.",
            flush=True,
        )


def exercise_app_model(guest: Emulator, cli: Path, state: Path, model: str | None):
    """Test the real SDK, guest permission UI, encrypted request, and terminal result."""
    from build_python import build

    program = build(
        Path(__file__).resolve().parent / "tests/app_model_guest",
        state / "app-model-test.pkg",
    )
    companion_command(
        cli, state, "install", "app-model", "App Model Test", str(program), timeout=120
    )
    companion_command(cli, state, "open", "app-model", timeout=100)
    provider = ["--ollama", model] if model else ["--echo-test"]
    with (state / "app-model-service.log").open("wb") as log:
        service = subprocess.Popen(
            [
                str(cli),
                "--profile",
                str(state / "companion-profile"),
                "serve",
                *provider,
                "--app-model",
                "--stop-on-eof",
            ],
            stdin=subprocess.PIPE,
            stdout=log,
            stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
        try:
            # Wait for the trusted permission dialog of this deterministic test
            # app. The classic dialog's Allow rectangle lies at (380,900)-(640,1030).
            # Check its accent pixels and the app's own distinctive background.
            deadline = time.monotonic() + 100
            while time.monotonic() < deadline:
                if service.poll() is not None:
                    raise RuntimeError("App-model companion stopped during acceptance")
                _, frame = guest.frame()
                if frame.getpixel((350, 600)) == (15, 128, 80):
                    break  # Permission was already granted in this isolated test profile.
                if (
                    frame.getpixel((5, 5)) == (209, 176, 254)
                    and frame.getpixel((410, 925)) == (209, 176, 254)
                    and frame.getpixel((350, 400)) == (12, 60, 90)
                ):
                    frame.save(state / "app-model-permission.png")
                    time.sleep(1)
                    guest.touch(510, 965, True)
                    time.sleep(0.2)
                    guest.touch(0, 0, False)
                    break
                if frame.getpixel((350, 600)) == (150, 45, 35):
                    raise RuntimeError("Real guest app-model fixture reported an error")
                time.sleep(0.3)
            else:
                raise TimeoutError("Guest app-model permission dialog did not appear")
            frame = wait_color(guest, (15, 128, 80), timeout=180 if model else 40)
            frame.save(state / "app-model-success.png")
            print(
                "Real guest app-model acceptance passed: permission, structured result, and image upload.",
                flush=True,
            )
        except BaseException:
            guest.frame()[1].save(state / "app-model-failure.png")
            raise
        finally:
            stop_companion(service)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--qemu", type=Path, default=CACHE / "qemu/qemu-system-aarch64.exe"
    )
    parser.add_argument(
        "--bundle",
        type=Path,
        default=CACHE
        / "release-image/Violet Agent/Violet Agent.app/Contents/Resources/Emulator",
    )
    parser.add_argument(
        "--state",
        type=Path,
        default=Path(os.environ["LOCALAPPDATA"]) / "Violet Agent Windows Emulator",
    )
    parser.add_argument(
        "--cli",
        type=Path,
        default=CACHE.parent / "release/violet-windows-companion.exe",
    )
    parser.add_argument(
        "--screenshot",
        type=Path,
        help="Boot, capture the guest's actual framebuffer, then stop",
    )
    parser.add_argument(
        "--live-audio",
        action="store_true",
        help="Enable host audio when the interactive viewer opens",
    )
    parser.add_argument(
        "--standalone",
        action="store_true",
        help="Boot without local companion provisioning",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Verify the real guest responds to the Windows companion app inventory request",
    )
    parser.add_argument(
        "--conversation",
        metavar="MODEL",
        help="Open the virtual handset with an installed local Ollama voice provider",
    )
    parser.add_argument(
        "--app-model",
        action="store_true",
        help="Allow phone apps to use the local model during --conversation",
    )
    parser.add_argument(
        "--launch-companion",
        action="store_true",
        help="Open a separate desktop companion using this emulator profile",
    )
    parser.add_argument(
        "--acceptance",
        action="store_true",
        help="Install and exercise an actual guest display/touch app and chat session",
    )
    parser.add_argument(
        "--barge-acceptance",
        action="store_true",
        help="Interrupt a real spoken reply with a second synthetic utterance",
    )
    parser.add_argument(
        "--dictation-acceptance",
        action="store_true",
        help="Exercise the real phone's spoken text composer",
    )
    parser.add_argument(
        "--voice-acceptance",
        action="store_true",
        help="Exercise speech in the actual guest using synthetic microphone audio",
    )
    parser.add_argument(
        "--app-model-acceptance",
        action="store_true",
        help="Exercise app model requests through the real guest SDK",
    )
    parser.add_argument(
        "--local-model",
        help="Also exercise a real Ollama reply with this already-installed model",
    )
    parser.add_argument("--separate-viewer", action="store_true", help="Use the legacy separate phone window with --launch-companion")
    args = parser.parse_args()
    if args.app_model and not args.conversation:
        parser.error("--app-model requires --conversation")
    if args.conversation and (
        args.standalone
        or args.screenshot
        or args.launch_companion
        or args.acceptance
        or args.verify
        or args.local_model
        or args.voice_acceptance
        or args.barge_acceptance
        or args.dictation_acceptance
        or args.app_model_acceptance
    ):
        parser.error(
            "--conversation is an interactive mode; use --live-audio to opt into host audio"
        )
    args.state = args.state.resolve()
    with StateLock(args.state):
        if args.standalone:
            guest = Emulator(args.qemu, args.bundle, args.state)
            try:
                guest.wait_frame()
                time.sleep(8)
                if args.screenshot:
                    _, frame = guest.frame()
                    args.screenshot.parent.mkdir(parents=True, exist_ok=True)
                    frame.save(args.screenshot)
                else:
                    view(guest, args.live_audio)
            finally:
                guest.close()
            return
        with LocalRelay(args.state) as relay:
            guest = provision(args.cli, args, relay)
            try:
                guest.wait_frame()
                if args.verify or args.acceptance:
                    inventory = companion_command(
                        args.cli, args.state, "apps", timeout=100
                    )
                    data = json.loads(inventory[inventory.index("{") :])
                    print(
                        f"Real Violet guest authenticated. App inventory: {len(data.get('apps', []))} entries; Python available: {data.get('python')}",
                        flush=True,
                    )
                    (args.state / "inventory.json").write_text(
                        json.dumps(data, indent=2), encoding="utf-8"
                    )
                if args.acceptance:
                    from build_python import build

                    package = build(
                        Path(__file__).resolve().parent / "tests/guest_app",
                        args.state / "guest-check.pkg",
                        check=True,
                    )
                    print(
                        companion_command(
                            args.cli,
                            args.state,
                            "install",
                            "win-check",
                            "Windows Test",
                            str(package),
                            timeout=120,
                        ),
                        flush=True,
                    )
                    inventory = companion_command(
                        args.cli, args.state, "apps", timeout=100
                    )
                    data = json.loads(inventory[inventory.index("{") :])
                    if not any(
                        app.get("name") == "win-check" for app in data.get("apps", [])
                    ):
                        raise RuntimeError(
                            "The real guest did not report the installed test app"
                        )
                    print(
                        companion_command(args.cli, args.state, "open", "win-check"),
                        flush=True,
                    )
                    exercise_app(guest, args.state)
                    exercise_bundle(guest, args.cli, args.state)
                    print(
                        companion_command(args.cli, args.state, "open", "agent"),
                        flush=True,
                    )
                    reply = companion_command(
                        args.cli,
                        args.state,
                        "chat-once",
                        "--echo-test",
                        "Real Windows emulator acceptance",
                        timeout=250,
                    )
                    if "Real Windows emulator acceptance" not in reply:
                        raise RuntimeError("Unexpected emulator chat reply")
                    time.sleep(2)
                    _, frame = guest.frame()
                    frame.save(args.state / "agent-chat.png")
                    print(
                        "Real guest install, open, and desktop chat acceptance passed.",
                        flush=True,
                    )
                if args.app_model_acceptance:
                    exercise_app_model(guest, args.cli, args.state, args.local_model)
                if (
                    args.local_model
                    and not args.barge_acceptance
                    and not args.app_model_acceptance
                ):
                    print(
                        companion_command(args.cli, args.state, "open", "agent"),
                        flush=True,
                    )
                    response = companion_command(
                        args.cli,
                        args.state,
                        "chat-once",
                        "--ollama",
                        args.local_model,
                        "Please reply with only VIOLET_LOCAL_OK.",
                        timeout=250,
                    )
                    if "VIOLET_LOCAL_OK" not in response:
                        raise RuntimeError(
                            "Local model returned an unexpected acceptance answer"
                        )
                    time.sleep(2)
                    _, frame = guest.frame()
                    frame.save(args.state / "agent-local.png")
                    print("Real guest local Ollama chat passed.", flush=True)
                if (
                    args.voice_acceptance
                    or args.barge_acceptance
                    or args.dictation_acceptance
                ):
                    synthetic_voice_turn(
                        guest,
                        args.cli,
                        args.state,
                        args.local_model,
                        args.barge_acceptance,
                        args.dictation_acceptance,
                    )
                if args.conversation:
                    converse(
                        guest,
                        args.cli,
                        args.state,
                        args.conversation,
                        args.live_audio,
                        args.app_model,
                    )
                    return
                if args.launch_companion:
                    desktop = args.cli.with_name("violet-desktop.exe")
                    if not args.separate_viewer:
                        from embedded_emulator import run
                        run(guest, desktop, args.state, home_swipe_reports, args.live_audio)
                        return
                    subprocess.Popen([str(desktop), "--profile", str(args.state / "companion-profile")])
                if args.screenshot:
                    time.sleep(3)
                    _, frame = guest.frame()
                    args.screenshot.parent.mkdir(parents=True, exist_ok=True)
                    frame.save(args.screenshot)
                elif not args.launch_companion and (
                    args.acceptance or args.verify or args.voice_acceptance
                    or args.barge_acceptance or args.dictation_acceptance
                    or args.app_model_acceptance or args.local_model
                ):
                    return
                else:
                    view(guest, args.live_audio)
            finally:
                guest.close()


if __name__ == "__main__":
    main()
