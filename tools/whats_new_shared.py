"""Shared editorial vocabulary and release-machine CLI access. No runtime dependency."""
from __future__ import annotations
import json
import pathlib
import re
import shutil
import subprocess

REPO = pathlib.Path(__file__).resolve().parent.parent

VALID_MARKS = {
    "tree", "music", "recorder", "calculator", "compass", "notes", "maps",
    "arcade", "health", "pixels", "store", "settings", "community", "browser",
    "weather", "messages", "camera", "clock", "calendar", "chess", "dice",
    "meld", "missions", "moonlander", "hypernova", "orbit", "stack", "bastion",
    "skybreak", "violetcity", "scorekeeper", "myviolet", "build", "plant",
    "bluetooth",
}
MAX_LINE_CHARS = 75
# Which `phones` values each board shows (`ReleaseNotes::for_board` in apps/open/home/src/whats_new.rs).
BOARDS = {"play": {"both", "all", "", "play", "fogona"}, "pure": {"both", "all", "", "pure", "moto"}}


def for_board(features: list, board: str) -> list[dict]:
    """The features one phone shows, as `ReleaseNotes::for_board` filters them (uncapped)."""
    return [f for f in features if isinstance(f, dict) and str(f.get("phones") or "both").strip() in BOARDS[board]]


def pack_for_board(raw: bytes, board: str | None) -> bytes:
    """The notes as one board's image carries them: its own features only, without `phones`.

    The phone cannot tell which handset it is (the runtime answers "Violet phone" on both), so
    the board's build filters: tools/build_initfs.py calls this with the board its caller names
    ("play" from targets/moto-g-play-2024/build.py, "pure" from targets/moto-g-pure/build64.py).
    Without a board (QEMU) the file is packed whole and Home filters it as a Moto G Play 2024.
    Notes that do not parse are packed as they are (Home then shows nothing), and a board with
    no feature of its own gets an empty list, which Home also takes as no notes."""
    if not board:
        return raw
    if board not in BOARDS:
        raise ValueError(f"unknown board for What's new: {board!r} (one of {sorted(BOARDS)})")
    try:
        data = json.loads(raw)
        features = data["features"]
        if not isinstance(features, list):
            return raw
    except (ValueError, KeyError, TypeError):
        return raw
    data["features"] = [{k: v for k, v in f.items() if k != "phones"} for f in for_board(features, board)]
    return (json.dumps(data, indent=2, ensure_ascii=False) + "\n").encode()


def extract_json(text: str) -> dict:
    m = re.search(r"\{.*\}", text, re.DOTALL)
    if not m:
        raise ValueError("LLM output did not contain a JSON object")
    return json.loads(m.group(0))


def run_llm_cli(provider: str, prompt: str, *, timeout: float | None = None, repo: pathlib.Path = REPO,
                codex_model: str | None = None) -> str:
    if provider == "codex":
        exe = shutil.which("codex")
        if not exe:
            raise RuntimeError("`codex` CLI not found on PATH")
        res = subprocess.run(
            [exe, "exec", "--sandbox", "read-only", *(["--model", codex_model] if codex_model else []), prompt],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
            timeout=timeout,
        )
        return res.stdout.strip()
    if provider == "claude":
        exe = shutil.which("claude")
        if not exe:
            raise RuntimeError("`claude` CLI not found on PATH")
        res = subprocess.run(
            [exe, "-p", prompt],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
            timeout=timeout,
        )
        return res.stdout.strip()
    raise ValueError(f"Unsupported provider: {provider}")
