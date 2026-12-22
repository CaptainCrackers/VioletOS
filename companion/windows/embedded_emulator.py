"""Bridge the real guest framebuffer and input to the companion's embedded panel."""
from __future__ import annotations

import json
import mmap
import struct
import os
from pathlib import Path
import subprocess
import tempfile
import time

from emulator_audio import AudioRing, HostAudio


MAX_INPUT_LINE = 32768
FRAME_BYTES = 720 * 1600 * 3
FRAME_HEADER = 16


def read_input(input_file):
    """Read a bounded input record, discarding an overlong record without stalling."""
    offset = input_file.tell()
    line = input_file.readline(MAX_INPUT_LINE + 1)
    if not line:
        return None
    if not line.endswith(b"\n") and len(line) <= MAX_INPUT_LINE:
        input_file.seek(offset)
        return None
    if len(line) > MAX_INPUT_LINE:
        while line and not line.endswith(b"\n"):
            line = input_file.readline(MAX_INPUT_LINE + 1)
        return b""
    return line

class FrameBuffer:
    """Double-buffered RGB frames in a local shared file, with a generation header."""
    def __init__(self, path):
        self.file = path.open("w+b")
        self.file.truncate(FRAME_HEADER + 2 * FRAME_BYTES)
        self.mapping = mmap.mmap(self.file.fileno(), 0, access=mmap.ACCESS_WRITE)
        self.sequence = 0

    def publish(self, frame):
        rgb = frame.tobytes()
        if len(rgb) != FRAME_BYTES:
            raise ValueError("Unexpected Violet framebuffer dimensions")
        self.sequence += 1
        slot = self.sequence & 1
        offset = FRAME_HEADER + slot * FRAME_BYTES
        self.mapping[offset:offset + FRAME_BYTES] = rgb
        self.mapping[:FRAME_HEADER] = struct.pack("<QQ", self.sequence, slot)

    def close(self):
        self.mapping.close()
        self.file.close()

def run(guest, desktop: Path, state: Path, home_reports, live_audio: bool = False):
    # The session is private to this local emulator/desktop pair. Frame files
    # are published atomically and input is append-only JSON from the viewer.
    with tempfile.TemporaryDirectory(prefix="embedded-", dir=state) as folder:
        directory = Path(folder)
        commands = directory / "input.jsonl"
        commands.touch()
        status = directory / "audio-status.txt"
        frames = FrameBuffer(directory / "frame.raw")
        reader_marker = directory / "frame-reader-v2"
        startup = subprocess.STARTUPINFO()
        startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        startup.wShowWindow = 1  # Win32 SW_SHOWNORMAL
        try:
            process = subprocess.Popen([str(desktop), "--profile", str(state / "companion-profile"), "--emulator-session", str(directory)], startupinfo=startup)
        except BaseException:
            frames.close()
            raise
        audio = None
        last_sequence = None
        next_frame = 0.0
        next_audio = 0.0
        muted = False
        def toggle_audio(enabled):
            nonlocal audio
            if audio is not None:
                audio.close()
                audio = None
            if enabled:
                try:
                    audio = HostAudio(AudioRing(guest.ram))
                    audio.muted = muted
                    status.write_text("Audio enabled", encoding="utf-8")
                except Exception as error:
                    status.write_text(f"Audio unavailable: {error}", encoding="utf-8")
            else:
                status.write_text("Audio disabled", encoding="utf-8")
        try:
            toggle_audio(live_audio)
            with commands.open("rb") as input_file:
                while process.poll() is None and guest.process.poll() is None:
                    for _ in range(32):
                        line = read_input(input_file)
                        if line is None:
                            break
                        if not line:
                            continue
                        try:
                            event = json.loads(line)
                            kind = event.get("kind")
                            if kind == "touch" and isinstance(event.get("down"), bool):
                                guest.touch(int(event["x"]), int(event["y"]), event["down"])
                            elif kind == "text" and isinstance(event.get("text"), str):
                                guest.keyboard.text(event["text"][:4096])
                            elif kind == "key" and isinstance(event.get("key"), str):
                                guest.keyboard.key(event["key"])
                            elif kind == "home":
                                for x, y, down in home_reports():
                                    guest.touch(x, y, down)
                                    time.sleep(0.015)
                            elif kind == "audio" and isinstance(event.get("enabled"), bool):
                                toggle_audio(event["enabled"])
                            elif kind == "mute" and isinstance(event.get("enabled"), bool):
                                muted = event["enabled"]
                                if audio is not None:
                                    audio.muted = muted
                        except (ValueError, TypeError, KeyError, AttributeError):
                            continue
                    guest.keyboard.poll()
                    now = time.monotonic()
                    if audio is not None and now >= next_audio:
                        next_audio = now + 0.05
                        try:
                            audio.update()
                        except Exception as error:
                            toggle_audio(False)
                            status.write_text(f"Audio unavailable: {error}", encoding="utf-8")
                    if now >= next_frame:
                        next_frame = now + 0.03
                        try:
                            sequence, frame = guest.frame()
                        except TimeoutError:
                            sequence, frame = last_sequence, None
                        if frame is not None and sequence != last_sequence:
                            frames.publish(frame)
                            # Older desktop binaries use PNG snapshots. New
                            # readers advertise the raw shared-frame protocol.
                            if not reader_marker.exists():
                                staged = directory / "frame.tmp"
                                frame.save(staged, format="PNG", compress_level=1)
                                try:
                                    os.replace(staged, directory / "frame.png")
                                except PermissionError:
                                    pass
                            last_sequence = sequence
                    time.sleep(0.01)
        finally:
            try:
                if audio is not None:
                    audio.close()
            finally:
                try:
                    if process.poll() is None:
                        process.terminate()
                        process.wait(timeout=5)
                finally:
                    frames.close()
