"""The speech models the app downloads are one list (speech_models.json), read by the downloader and by
the Mac app's Remove Speech. A change to it that would point removal at another folder must not load."""
from __future__ import annotations

import json
import sys
import tempfile
import types
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
try:
    import numpy  # noqa: F401
except ModuleNotFoundError:  # listener only needs the type's name here
    sys.modules["numpy"] = types.SimpleNamespace(ndarray=object)

from violet_voice import speech_models
from violet_voice.voice_catalog import CATALOG, VOICES

EXPECTED = (
    ("voice-vad", "mlx-community/silero-vad", "Downloading Silero VAD", 2, None),
    ("voice-turn", "mlx-community/smart-turn-v3", "Downloading Smart-Turn v3", 2, None),
    ("voice-asr-stream", "mlx-community/nemotron-3.5-asr-streaming-0.6b", "Downloading Nemotron Streaming ASR", 2, None),
    ("voice-asr-final", "mlx-community/parakeet-tdt-0.6b-v3", "Downloading Parakeet TDT 0.6B v3", 2, None),
    ("voice-tts", "gradium/phonon-31m-en", "Downloading Phonon 31M TTS", 3,
     ["*.json", "*.safetensors", "*.jinja", "tokenizer.model"]),
    ("voice-tts", "gradium/phonon-voices", "Downloading Phonon voices", 3,
     [f"voices/{voice}.safetensors" for voice in VOICES.values()]),
)


class SpeechModelListTests(unittest.TestCase):
    def entries(self):
        return json.loads(speech_models.MANIFEST.read_text())["models"]

    def load(self, entries):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "speech_models.json"
            path.write_text(json.dumps({"models": entries}))
            return speech_models.load_models(path)

    def test_the_downloads_are_the_list(self):
        self.assertEqual(speech_models.MODELS, EXPECTED)
        self.assertEqual(self.load(self.entries()), EXPECTED)

    def test_the_voices_entry_is_the_voice_catalogs_repository(self):
        voices = [entry for entry in self.entries() if entry.get("voices")]
        self.assertEqual([entry["repo"] for entry in voices], [CATALOG["source"]["repo"]])
        self.assertNotIn("patterns", voices[0])
        # The speech model itself is the one the catalog was made for.
        self.assertIn(CATALOG["source"]["model"], [entry["repo"] for entry in self.entries()])

    def test_the_downloader_uses_this_list(self):
        source = speech_models.MANIFEST.with_name("download_models.py").read_text()
        self.assertIn("from speech_models import MODELS", source)
        self.assertIn("from .speech_models import MODELS", source)
        self.assertNotIn("MODELS = (", source)

    def test_the_listener_loads_repositories_from_the_list(self):
        from violet_voice import listener

        listed = {repo for _, repo, *_ in speech_models.MODELS}
        for repo in (listener.VAD_REPO, listener.TURN_REPO, listener.FINAL_ASR_REPO, listener.STREAM_ASR_REPO):
            self.assertIn(repo, listed)

    def test_a_tampered_list_does_not_load(self):
        def changed(index, **fields):
            entries = self.entries()
            entries[index] = {k: v for k, v in {**entries[index], **fields}.items() if v is not None}
            return entries

        tampered = {
            "a path out of the cache": changed(0, repo="../x"),
            "a parent folder": changed(0, repo="mlx-community/.."),
            "dots in the owner": changed(0, repo="a..b/model"),
            "three parts": changed(0, repo="a/b/c"),
            "no owner": changed(0, repo="silero-vad"),
            "an absolute path": changed(0, repo="/etc/passwd"),
            "a leading dot": changed(0, repo=".locks/model"),
            "a space": changed(0, repo="mlx-community/silero vad"),
            "not text": changed(0, repo=7),
            "a repository twice": changed(1, repo="mlx-community/silero-vad"),
            "voices from another repository": changed(5, repo="someone/phonon-voices"),
            "voices with its own patterns": changed(5, patterns=["*"]),
            "the voice repository as a plain entry": changed(5, voices=None),
            "empty patterns": changed(4, patterns=[]),
            "no title": changed(0, title=""),
            "a step that is not a number": changed(0, step="2"),
            "no voices entry": self.entries()[:5],
            "nothing": [],
        }
        for what, entries in tampered.items():
            with self.subTest(what), self.assertRaises((ValueError, KeyError, TypeError)):
                self.load(entries)


if __name__ == "__main__":
    unittest.main()
