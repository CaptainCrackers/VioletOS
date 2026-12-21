"""Bridge the upstream emulated sound card's PCM rings to host audio devices."""

from __future__ import annotations

import struct

SOUND_PAGE = 0x49204000
SOUND_MAGIC = 0x31445541
MIC_OFFSET = 9 * 4096
MIC_SAMPLES = 4096
SPEAKER_OFFSET = 4096
MAX_SPEAKER_FRAMES = 8192
MASK = 0xFFFFFFFF


class AudioRing:
    def __init__(self, ram):
        self.ram = ram
        self.heard = None

    def controls(self):
        return struct.unpack("<17I", self.ram.read(SOUND_PAGE, 68))

    def wants_mic(self):
        words = self.controls()
        return words[2] == SOUND_MAGIC and bool(words[12] & 1)

    def capture(self, pcm: bytes):
        if len(pcm) % 2 or len(pcm) > MIC_SAMPLES * 2:
            raise ValueError("Invalid microphone frame")
        words = self.controls()
        if words[2] != SOUND_MAGIC or not words[12] & 1:
            return
        written = words[13]
        index = written % MIC_SAMPLES
        first = min(len(pcm), (MIC_SAMPLES - index) * 2)
        self.ram.write(SOUND_PAGE + MIC_OFFSET + index * 2, pcm[:first])
        if first < len(pcm):
            self.ram.write(SOUND_PAGE + MIC_OFFSET, pcm[first:])
        self.ram.put(SOUND_PAGE + 13 * 4, (written + len(pcm) // 2) & MASK)

    def playback(self, frames: int) -> bytes:
        if not 0 <= frames <= MAX_SPEAKER_FRAMES:
            raise ValueError("Invalid speaker frame count")
        words = self.controls()
        written, size = words[5], words[7]
        if (
            words[2] != SOUND_MAGIC
            or words[6] != 48000
            or not 0 < size <= MAX_SPEAKER_FRAMES
        ):
            self.heard = None
            return bytes(frames * 4)
        if self.heard is None:
            self.heard = written
        available = (written - self.heard) & MASK
        if available > size:
            self.heard = (written - size // 4) & MASK
            available = size // 4
        count = min(frames, available)
        index = self.heard % size
        first = min(count, size - index)
        data = self.ram.read(SOUND_PAGE + SPEAKER_OFFSET + index * 4, first * 4)
        if first < count:
            data += self.ram.read(SOUND_PAGE + SPEAKER_OFFSET, (count - first) * 4)
        self.heard = (self.heard + count) & MASK
        return data + bytes((frames - count) * 4)


class HostAudio:
    """Open the speaker on explicit opt-in; open the microphone on guest demand."""

    def __init__(self, ring: AudioRing):
        import sounddevice as sd

        self.sd = sd
        self.ring = ring
        self.input = None
        self.error = None
        self.output = sd.RawOutputStream(
            samplerate=48000,
            channels=2,
            dtype="int16",
            blocksize=960,
            callback=self.play,
        )
        try:
            self.output.start()
        except BaseException:
            self.output.close()
            raise

    def play(self, outdata, frames, _timing, _status):
        try:
            outdata[:] = self.ring.playback(frames)
        except (OSError, RuntimeError, ValueError) as error:
            self.error = error
            outdata[:] = bytes(len(outdata))

    def capture(self, indata, _frames, _timing, _status):
        try:
            self.ring.capture(bytes(indata))
        except (OSError, RuntimeError, ValueError) as error:
            self.error = error

    def update(self):
        if self.error:
            raise self.error
        wanted = self.ring.wants_mic()
        if wanted and self.input is None:
            self.input = self.sd.RawInputStream(
                samplerate=16000,
                channels=1,
                dtype="int16",
                blocksize=320,
                callback=self.capture,
            )
            try:
                self.input.start()
            except BaseException:
                self.input.close()
                self.input = None
                raise
        elif not wanted and self.input is not None:
            self.input.close()
            self.input = None

    def close(self):
        try:
            if self.input is not None:
                self.input.close()
                self.input = None
        finally:
            self.output.close()
