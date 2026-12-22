"""Bridge the upstream emulated sound card's PCM rings to host audio devices."""

from __future__ import annotations

from array import array
import struct
from threading import Lock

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


def audio_devices():
    """Prefer Windows' low-latency shared WASAPI defaults and expose alternatives."""
    import sounddevice as sd

    devices = sd.query_devices()
    apis = sd.query_hostapis()
    preferred = next((api for api in apis if api["name"] == "Windows WASAPI"), None)
    defaults = list(sd.default.device)
    if preferred:
        for index, key in enumerate(("default_input_device", "default_output_device")):
            if preferred[key] >= 0:
                defaults[index] = preferred[key]
    choices = []
    for direction in ("input", "output"):
        choices.append(
            {
                index: f"{device['name']} ({apis[device['hostapi']]['name']})"
                for index, device in enumerate(devices)
                if device[f"max_{direction}_channels"] > 0
                and (
                    apis[device["hostapi"]]["name"] == "Windows WASAPI"
                    or index in defaults
                )
            }
        )
    return defaults, choices


class EchoCanceller:
    """WebRTC AEC3 with the actual speaker PCM as the far-end reference."""

    CAPTURE_BYTES = 160 * 2  # 10 ms at 16 kHz mono
    RENDER_BYTES = 480 * 4  # 10 ms at 48 kHz stereo

    def __init__(self):
        from aec_audio_processing import AudioProcessor

        self.processor = AudioProcessor(
            enable_aec=True, enable_ns=False, enable_agc=False, enable_vad=False
        )
        self.processor.set_stream_format(16000, 1)
        self.processor.set_reverse_stream_format(16000, 1)
        self.lock = Lock()
        self.render_delay = 0.0

    @staticmethod
    def render_reference(pcm):
        # The binding requires matching 16 kHz mono formats. Downmix stereo and
        # average each group of three 48 kHz samples before decimating.
        samples = array("h", pcm)
        return array(
            "h", (sum(samples[i : i + 6]) // 6 for i in range(0, len(samples), 6))
        ).tobytes()

    def render(self, pcm, delay):
        if len(pcm) % self.RENDER_BYTES:
            raise ValueError("Echo reference must contain complete 10 ms frames")
        with self.lock:
            self.render_delay = max(0.0, delay)
            for offset in range(0, len(pcm), self.RENDER_BYTES):
                reference = self.render_reference(
                    pcm[offset : offset + self.RENDER_BYTES]
                )
                self.processor.process_reverse_stream(reference)

    def capture(self, pcm, delay):
        if len(pcm) % self.CAPTURE_BYTES:
            raise ValueError("Echo input must contain complete 10 ms frames")
        with self.lock:
            # PortAudio reports DAC/ADC timestamps in each stream's clock domain.
            # Relative hardware latency is valid even with independent clocks.
            total_ms = round((self.render_delay + max(0.0, delay)) * 1000)
            self.processor.set_stream_delay(min(500, total_ms))
            return b"".join(
                self.processor.process_stream(pcm[offset : offset + self.CAPTURE_BYTES])
                for offset in range(0, len(pcm), self.CAPTURE_BYTES)
            )


class HostAudio:
    """Open the speaker on opt-in; open the microphone only on guest demand."""

    def __init__(self, ring: AudioRing, input_device=None, output_device=None):
        import sounddevice as sd

        self.sd = sd
        self.ring = ring
        self.muted = False
        self.input = None
        self.echo = None
        self.error = None
        self.input_frames = 0
        self.output_frames = 0
        self.input_peak = 0
        self.input_overflows = 0
        self.output_underflows = 0
        defaults, _ = audio_devices()
        self.input_device = defaults[0] if input_device is None else input_device
        self.output_device = defaults[1] if output_device is None else output_device
        self.output = sd.RawOutputStream(
            device=self.output_device,
            samplerate=48000,
            channels=2,
            dtype="int16",
            blocksize=960,
            latency="low",
            extra_settings=self.extra_settings(self.output_device),
            callback=self.play,
        )
        try:
            self.output.start()
        except BaseException:
            self.output.close()
            raise

    def extra_settings(self, device):
        host = self.sd.query_devices(device)["hostapi"]
        if self.sd.query_hostapis(host)["name"] == "Windows WASAPI":
            return self.sd.WasapiSettings(auto_convert=True)
        return None

    def play(self, outdata, frames, timing, status):
        try:
            pcm = self.ring.playback(frames)
            outdata[:] = pcm
            echo = self.echo
            if echo is not None:
                echo.render(pcm, timing.outputBufferDacTime - timing.currentTime)
            self.output_frames += frames
            self.output_underflows += int(status.output_underflow)
        except (OSError, RuntimeError, ValueError) as error:
            self.error = error
            outdata[:] = bytes(len(outdata))

    def capture(self, indata, frames, timing, status):
        try:
            pcm = bytes(indata)
            echo = self.echo
            if echo is not None:
                pcm = echo.capture(pcm, timing.currentTime - timing.inputBufferAdcTime)
            self.ring.capture(pcm)
            self.input_frames += frames
            self.input_overflows += int(status.input_overflow)
            # A live level indicator confirms the selected device is receiving
            # samples. Nothing from the physical microphone is saved to disk.
            peak = max((abs(sample) for sample in array("h", pcm)), default=0)
            self.input_peak = max(peak, int(self.input_peak * 0.85))
        except (OSError, RuntimeError, ValueError) as error:
            self.error = error

    def update(self):
        if self.error:
            raise self.error
        wanted = self.ring.wants_mic() and not self.muted
        if wanted and self.input is None:
            self.echo = EchoCanceller()
            self.input = self.sd.RawInputStream(
                device=self.input_device,
                samplerate=16000,
                channels=1,
                dtype="int16",
                blocksize=320,
                latency="low",
                extra_settings=self.extra_settings(self.input_device),
                callback=self.capture,
            )
            try:
                self.input.start()
            except BaseException:
                self.input.close()
                self.input = None
                self.echo = None
                raise
        elif not wanted and self.input is not None:
            self.input.close()
            self.input = None
            self.echo = None
            self.input_peak = 0

    def close(self):
        try:
            if self.input is not None:
                self.input.close()
                self.input = None
        finally:
            self.echo = None
            self.output.close()
