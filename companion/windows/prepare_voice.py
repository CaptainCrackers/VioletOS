"""Prepare the isolated CPU speech runtime and English Whisper model."""

from pathlib import Path
import subprocess
import venv

ROOT = Path(__file__).resolve().parent
RUNTIME = ROOT / "target" / "voice-runtime"
MODEL = ROOT / "target" / "voice-model"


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
    if not (MODEL / "model.bin").is_file():
        subprocess.run(
            [
                str(python),
                "-c",
                "from faster_whisper.utils import download_model; import sys; download_model('base.en', output_dir=sys.argv[1])",
                str(MODEL),
            ],
            check=True,
        )
    subprocess.run(
        [str(python), str(ROOT / "voice_worker.py"), "--self-test"], check=True
    )


if __name__ == "__main__":
    main()
