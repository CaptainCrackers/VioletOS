"""Local PC audio transport for the companion; no handset or relay is involved."""
from array import array
import json
import queue
import struct
import sys
import threading
import time

from emulator_audio import HostAudio


class LocalAudioRing:
    def __init__(self):
        self.lock = threading.Lock()
        self.mic = queue.Queue(maxsize=32)
        self.segment = None
        self.pcm = b""
        self.paused = False
        self.completed_at = None

    def wants_mic(self):
        return True

    def capture(self, pcm):
        try:
            self.mic.put_nowait(pcm)
        except queue.Full:
            pass

    def play(self, segment, pcm):
        # The speech engine produces 24 kHz mono. HostAudio renders 48 kHz stereo.
        stereo = array("h")
        for sample in array("h", pcm):
            stereo.extend((sample, sample, sample, sample))
        with self.lock:
            self.segment = segment
            self.pcm = stereo.tobytes()
            self.completed_at = None

    def playback(self, frames):
        with self.lock:
            if self.paused:
                return bytes(frames * 4)
            count = frames * 4
            pcm, self.pcm = self.pcm[:count], self.pcm[count:]
            if pcm and not self.pcm:
                self.completed_at = time.monotonic() + 0.08
            return pcm + bytes(count - len(pcm))

    def control(self, command):
        with self.lock:
            if command == "stop":
                self.segment = None
                self.pcm = b""
                self.completed_at = None
                self.paused = False
            elif command == "pause":
                self.paused = True
            elif command == "resume":
                self.paused = False

    def receipt(self):
        with self.lock:
            if not self.paused and self.completed_at is not None and time.monotonic() >= self.completed_at:
                segment = self.segment
                self.segment = None
                self.completed_at = None
                return segment
        return None


def write_frame(output, kind, body=b""):
    output.write(struct.pack("<BI", kind, len(body)))
    output.write(body)
    output.flush()


def serve():
    commands = queue.Queue(maxsize=16)
    stopped = threading.Event()

    def read_commands():
        source = sys.stdin.buffer
        try:
            while header := source.read(5):
                if len(header) != 5:
                    break
                kind, length = struct.unpack("<BI", header)
                if length > 96000:
                    break
                body = source.read(length)
                if len(body) != length:
                    break
                commands.put((kind, body))
        finally:
            stopped.set()

    threading.Thread(target=read_commands, daemon=True).start()
    ring = LocalAudioRing()
    audio = None
    output = sys.stdout.buffer
    try:
        audio = HostAudio(ring)
        audio.update()
        write_frame(output, 0)
        while not stopped.is_set():
            try:
                kind, body = commands.get(timeout=0.01)
                if kind == 1 and len(body) >= 5 and body[0] == 0x21:
                    ring.play(struct.unpack_from("<I", body, 1)[0], body[5:])
                elif kind == 2:
                    ring.control(body.decode("ascii"))
            except queue.Empty:
                pass
            audio.update()
            for _ in range(8):
                try:
                    pcm = ring.mic.get_nowait()
                except queue.Empty:
                    break
                write_frame(output, 1, bytes([0x20]) + pcm)
            segment = ring.receipt()
            if segment is not None:
                write_frame(output, 2, json.dumps({"msg": {"type": "played", "seg": segment, "done": True}}).encode())
    except Exception as error:
        write_frame(output, 3, str(error).encode())
    finally:
        if audio is not None:
            audio.close()


if __name__ == "__main__":
    serve()
