"""The voice server as Violet Agent starts it, for Tests/VoiceModelContractHost.swift: the real host.py main, frames,
conductor and Codex bridge. Only the edges are stood in for: no speech models, no phone, no local model, and Codex is
fake_codex_voice.py. Any microphone frame is heard as one finished spoken turn."""
from __future__ import annotations

import sys
import types
from pathlib import Path
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_chat_model import FakeLife, FakePhone  # also stands in for numpy

from violet_voice import host, transport
from violet_voice.conductor import VioletConductor
from violet_voice.listener import ListenEvent


class Transport:
    online = False

    def set_online(self, online):
        self.online = online

    def mic(self, _pcm):
        self.on_mic()

    def stop(self):
        pass


class Server(host.VoiceServer):
    def _load(self):
        self.listener = Mock()
        self.transport.on_mic = lambda: self._on_listen(ListenEvent("turn_end", text="spoken words"))
        self.conductor = c = VioletConductor(FakePhone(), self.bus, None, self.transcripts, life=FakeLife())
        c.bridge, c.assistant, c.phone_control = self.bridge, self.assistant, True
        if self.assistant != "codex":  # Violet hands every question over
            c.local = types.SimpleNamespace(turn=lambda *_: None, record=lambda *_: None, start=lambda: None,
                                            reset=lambda: None, replace_history=lambda *_: None, stop=lambda: None)
        if not self._conversation_ready.wait(15):
            raise RuntimeError("Active conversation context was not supplied")
        self._start_conductor()
        self.ready = True
        self.bus.emit("ready", seconds=0, load_s={})


transport.PhoneTransport = Transport
host.VoiceServer = Server
sys.exit(host.main())
