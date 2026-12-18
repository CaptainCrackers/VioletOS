"""The speech model repositories Violet Agent downloads, read from speech_models.json.

One list for both sides: download_models.py downloads these, and the Mac app's Remove Speech deletes
exactly these from the Hugging Face cache (SpeechModelDownloads in ModelInstaller.swift), so what is
removed and what the Disk figure counts is what was downloaded. No Hugging Face import here: the host
tests read the list without the voice environment.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

if __package__:
    from .voice_catalog import VOICES, VOICE_REPO
else:
    from voice_catalog import VOICES, VOICE_REPO

MANIFEST = Path(__file__).with_name("speech_models.json")
# owner/name, as it becomes one folder name in the cache: no path separators beyond the one slash, no "..".
REPO_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*")


def load_models(path: Path = MANIFEST) -> tuple[tuple[str, str, str, int, list[str] | None], ...]:
    """(model id, repository, title, step, file patterns) per download, in download order."""
    entries = json.loads(Path(path).read_text(encoding="utf-8"))["models"]
    if not isinstance(entries, list) or not entries:
        raise ValueError("empty speech model list")
    models, repos = [], set()
    for entry in entries:
        model_id, repo, title, step = entry["id"], entry["repo"], entry["title"], entry["step"]
        if not (isinstance(model_id, str) and model_id and isinstance(title, str) and title and type(step) is int):
            raise ValueError("invalid speech model entry")
        if not isinstance(repo, str) or not REPO_ID.fullmatch(repo) or ".." in repo:
            raise ValueError("invalid speech model repository")
        if repo in repos:
            raise ValueError("a speech model repository is listed twice")
        repos.add(repo)
        patterns = entry.get("patterns")
        if entry.get("voices") is True:
            # The voice files and their pinned revision come from the voice catalog, never from this list.
            if patterns is not None or repo != VOICE_REPO:
                raise ValueError("the voices entry must name the voice catalog's repository and carry no patterns")
            patterns = [f"voices/{voice}.safetensors" for voice in VOICES.values()]
        elif repo == VOICE_REPO:
            raise ValueError("the voice catalog's repository must be the voices entry")
        elif patterns is not None and not (isinstance(patterns, list) and patterns
                                           and all(isinstance(p, str) and p for p in patterns)):
            raise ValueError("invalid speech model file patterns")
        models.append((model_id, repo, title, step, patterns))
    if VOICE_REPO not in repos:
        raise ValueError("the voice catalog's repository is missing from the speech model list")
    return tuple(models)


MODELS = load_models()
