"""Shared Fogona hardware inputs for extraction, image assembly and OTA signing."""
import hashlib
from pathlib import Path
import subprocess

REPO = Path(__file__).resolve().parents[1]
SHA256 = "ef7e85b58e73bad39121bb346ea268274a4ebbe9550d30c2cb8fe7dc802e8c2f"


def firmware_cache():
    """build/moto-fogona in the primary checkout, shared by every worktree."""
    try:
        common = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                cwd=REPO, capture_output=True, text=True, check=True).stdout.strip()
        return Path(common).parent / "build/moto-fogona"
    except (OSError, subprocess.CalledProcessError):
        return REPO / "build/moto-fogona"


def touch_path():
    return firmware_cache() / "touch-ref/fw/chipone_firmware.bin"


def validate_touch(data):
    if len(data) != 81076 or hashlib.sha256(data).hexdigest() != SHA256:
        raise ValueError("Chipone touchscreen firmware does not match the tested RETUS image")


def require_touch(path):
    if not path.is_file():
        raise FileNotFoundError(
            f"Missing physical touchscreen firmware at {path}. "
            "Run targets/moto-g-play-2024/extract_touch.py with the RETUS factory ZIP."
        )
    data = path.read_bytes()
    validate_touch(data)
    return data


def verify_touch(kernel, firmware):
    if firmware not in kernel:
        raise ValueError("Fogona kernel is missing the verified physical touchscreen firmware")
