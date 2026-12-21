"""Local speech engines for Violet Windows; audio stays in process memory."""

import argparse
import base64
import hashlib
import os
from pathlib import Path
import subprocess
import struct
import sys

SAMPLE_RATE = 16000
SPEECH_RATE = 24000
MAX_MIC_SAMPLES = SAMPLE_RATE * 20
ROOT = Path(__file__).resolve().parent
MODEL_DIR = ROOT / "target" / "voice-model"
MODEL_REVISION = "3d3d5dee26484f91867d81cb899cfcf72b96be6c"
MODEL_HASHES = {
    "config.json": "f3bc3821e9fc76a27bae538e11ae5b677dcdd352b4600429ce7951d398569aeb",
    "model.bin": "2a166925539a16005f14ff328359f9b9adb9dc4fb631bb3b227526862e93e2ef",
    "tokenizer.json": "929c5252409436dce1b38a75d1abbcb5e132d170d8e324e4e04ed915fa2d22df",
    "vocabulary.txt": "ff77588746d3a2595d32ab5b69ffd7b95ce2441ac57533cb66fc3eb575a115cf",
}


def verified_model(path: Path = MODEL_DIR) -> bool:
    for name, expected in MODEL_HASHES.items():
        artifact = path / name
        if not artifact.is_file():
            return False
        with artifact.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != expected:
                return False
    return True


# The input is UTF-8 on stdin; no conversational text enters a command string.
SAPI_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Speech
$reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
$text = $reader.ReadToEnd()
$synth = [System.Speech.Synthesis.SpeechSynthesizer]::new()
$stream = [IO.MemoryStream]::new()
try {
    $format = [System.Speech.AudioFormat.SpeechAudioFormatInfo]::new(24000, 'Sixteen', 'Mono')
    $synth.SetOutputToAudioStream($stream, $format)
    $synth.Speak($text)
    $synth.SetOutputToNull()
    [Console]::Write([Convert]::ToBase64String($stream.ToArray()))
} finally {
    $synth.Dispose()
    $stream.Dispose()
    $reader.Dispose()
}
"""


def synthesize(text: str) -> bytes:
    """Return mono 24 kHz PCM16 samples produced by the Windows speech engine."""
    if not text.strip() or len(text) > 4096:
        raise ValueError("Speech text must contain 1–4096 characters")
    powershell = (
        Path(os.environ["SystemRoot"])
        / "System32/WindowsPowerShell/v1.0/powershell.exe"
    )
    result = subprocess.run(
        [str(powershell), "-NoProfile", "-NonInteractive", "-Command", SAPI_SCRIPT],
        input=text.encode("utf-8"),
        capture_output=True,
        check=True,
        timeout=60,
        creationflags=subprocess.CREATE_NO_WINDOW,
    )
    pcm = base64.b64decode(result.stdout, validate=True)
    if not pcm or len(pcm) % 2:
        raise ValueError("Unexpected Windows speech audio format")
    return pcm


class Recognizer:
    """Loads a prepared local model once and keeps it available for later requests."""

    def __init__(self, model_path: Path = MODEL_DIR):
        from faster_whisper import WhisperModel

        if not verified_model(model_path):
            raise ValueError(
                "Whisper model missing or checksum mismatch; run prepare_voice.py"
            )
        self.model = WhisperModel(
            str(model_path), device="cpu", compute_type="int8", local_files_only=True
        )

    def transcribe(self, pcm: bytes) -> str:
        import numpy as np

        if not pcm or len(pcm) % 2 or len(pcm) > 2 * MAX_MIC_SAMPLES:
            raise ValueError("Invalid microphone PCM length")
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
        segments, _ = self.model.transcribe(
            samples,
            language="en",
            beam_size=3,
            vad_filter=True,
            condition_on_previous_text=False,
        )
        return " ".join(segment.text.strip() for segment in segments).strip()


MAX_FRAME = 8 * 1024 * 1024


def write_frame(stream, kind: int, body: bytes):
    if len(body) > MAX_FRAME:
        raise ValueError("Speech response exceeded the frame limit")
    stream.write(struct.pack("<BI", kind, len(body)))
    stream.write(body)
    stream.flush()


def serve():
    source = sys.stdin.buffer
    destination = sys.stdout.buffer
    recognizer = Recognizer()
    write_frame(destination, 0, b"")
    while header := source.read(5):
        if len(header) != 5:
            raise ValueError("Truncated speech frame header")
        kind, size = struct.unpack("<BI", header)
        if size > MAX_FRAME:
            raise ValueError("Speech request exceeded the frame limit")
        body = source.read(size)
        if len(body) != size:
            raise ValueError("Truncated speech frame body")
        try:
            if kind == 1:
                reply = recognizer.transcribe(body).encode("utf-8")
            elif kind == 2:
                reply = synthesize(body.decode("utf-8"))
            else:
                raise ValueError("Unknown speech request")
            if len(reply) > MAX_FRAME:
                raise ValueError("Speech response exceeded the frame limit")
        except Exception as error:
            # Report the failure class without exposing the spoken text or audio.
            write_frame(destination, 1, type(error).__name__.encode("ascii"))
        else:
            write_frame(destination, 0, reply)


def self_test():
    """Exercise both real speech engines using synthetic speech, without a microphone."""
    import numpy as np

    speech = synthesize("Hello Violet. This is a voice test.")
    samples = np.frombuffer(speech, dtype="<i2")
    duration = len(samples) / SPEECH_RATE
    if not 1 < duration < 10:
        raise AssertionError(f"Unexpected speech duration: {duration}")
    mic = np.interp(
        np.arange(0, len(samples), SPEECH_RATE / SAMPLE_RATE),
        np.arange(len(samples)),
        samples,
    ).astype("<i2")
    text = Recognizer().transcribe(mic.tobytes())
    if "voice test" not in text.lower() or "violet" not in text.lower():
        raise AssertionError(f"Unexpected transcription: {text}")
    print(f"Offline speech round trip passed ({duration:.1f}s): {text}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--self-test", action="store_true")
    mode.add_argument("--serve", action="store_true")
    arguments = parser.parse_args()
    if arguments.serve:
        serve()
    else:
        self_test()
