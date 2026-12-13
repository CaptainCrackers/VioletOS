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

