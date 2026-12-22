"""Bridge the real guest framebuffer and input to the companion's embedded panel."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

from emulator_audio import AudioRing, HostAudio


def run(guest, desktop: Path, state: Path, home_reports, live_audio: bool = False):
    # The session is private to this local emulator/desktop pair. Frame files
    # are published atomically and input is append-only JSON from the viewer.
    with tempfile.TemporaryDirectory(prefix="embedded-", dir=state) as folder:
        directory = Path(folder)
        commands = directory / "input.jsonl"
        commands.touch()
        status = directory / "audio-status.txt"
        startup = subprocess.STARTUPINFO()
        startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        startup.wShowWindow = subprocess.SW_SHOWNORMAL
        process = subprocess.Popen([str(desktop), "--profile", str(state / "companion-profile"), "--emulator-session", str(directory)], startupinfo=startup)
        audio = None
        last_sequence = None
        def toggle_audio(enabled):
            nonlocal audio
            if audio is not None:
                audio.close()
                audio = None
            if enabled:
                try:
                    audio = HostAudio(AudioRing(guest.ram))
                    status.write_text("Audio enabled", encoding="utf-8")
                except Exception as error:
                    status.write_text(f"Audio unavailable: {error}", encoding="utf-8")
            else:
                status.write_text("Audio disabled", encoding="utf-8")
        try:
            toggle_audio(live_audio)
            with commands.open("rb") as input_file:
                while process.poll() is None and guest.process.poll() is None:
                    try:
                        sequence, frame = guest.frame()
                    except TimeoutError:
                        sequence, frame = last_sequence, None
                    if frame is not None and sequence != last_sequence:
                        staged = directory / "frame.tmp"
                        frame.save(staged, format="PNG", compress_level=1)
                        try:
                            os.replace(staged, directory / "frame.png")
                        except PermissionError:
                            pass  # The desktop is reading the previous frame; retry.
                        else:
                            last_sequence = sequence
                    for _ in range(32):
                        offset = input_file.tell()
                        line = input_file.readline(16384)
                        if not line or not line.endswith(b"\n"):
                            input_file.seek(offset)
                            break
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
                        except (ValueError, TypeError, KeyError, AttributeError):
                            continue
                    guest.keyboard.poll()
                    time.sleep(0.05)
        finally:
            if audio is not None:
                audio.close()
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
