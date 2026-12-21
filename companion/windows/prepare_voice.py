"""Prepare the isolated CPU speech runtime and English Whisper model."""

from pathlib import Path
import subprocess
import os
import shutil
import urllib.request
import venv

from voice_worker import (
    MODEL_DIR,
    MODEL_HASHES,
    MODEL_REVISION,
    verified_model,
    KOKORO_DIR,
    KOKORO_HASHES,
    KOKORO_RELEASE,
    verified_files,
)

ROOT = Path(__file__).resolve().parent
RUNTIME = ROOT / "target" / "voice-runtime"


def prepare_neural_voice():
    KOKORO_DIR.mkdir(parents=True, exist_ok=True)
    for name, digest in KOKORO_HASHES.items():
        if verified_files(KOKORO_DIR, {name: digest}):
            continue
        temporary = KOKORO_DIR / (name + ".partial")
        print(f"Downloading neural voice artifact {name}", flush=True)
        with (
            urllib.request.urlopen(KOKORO_RELEASE + name, timeout=90) as source,
            temporary.open("wb") as output,
        ):
            shutil.copyfileobj(source, output)
        if not verified_files(KOKORO_DIR, {temporary.name: digest}):
            raise ValueError(
                f"Neural voice artifact failed checksum verification: {name}"
            )
        os.replace(temporary, KOKORO_DIR / name)


def main():
    python = RUNTIME / "Scripts" / "python.exe"
    if not python.is_file():
        venv.EnvBuilder(with_pip=True).create(RUNTIME)
    subprocess.run(
        [
            str(python),
            "-m",
            "pip",
            "install",
            "-r",
            str(ROOT / "voice-requirements.txt"),
        ],
        check=True,
    )
    if not verified_model():
        subprocess.run(
            [
                str(python),
                "-c",
                "from huggingface_hub import snapshot_download; import sys; snapshot_download('Systran/faster-whisper-base.en', local_dir=sys.argv[1], revision=sys.argv[2], allow_patterns=sys.argv[3:], force_download=True)",
                str(MODEL_DIR),
                MODEL_REVISION,
                *MODEL_HASHES,
            ],
            check=True,
        )
    if not verified_model():
        raise ValueError("Downloaded Whisper artifacts failed checksum verification")
    prepare_neural_voice()
    subprocess.run(
        [str(python), "-B", str(ROOT / "voice_worker.py"), "--self-test"], check=True
    )


if __name__ == "__main__":
    main()
