"""Tests for Mac-origin typed message audio suppression, opt-in speech, text sync, and mixed turns."""
from __future__ import annotations

import subprocess
import sys
import threading
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
try:
    import numpy  # noqa: F401
except ModuleNotFoundError:
    sys.modules["numpy"] = types.SimpleNamespace(ndarray=object)

from violet_voice.bus import Bus
from violet_voice.conductor import LocalInklingConductor, VioletConductor
from violet_voice.listener import ListenEvent
from violet_voice.transcripts import Transcripts


class VoiceShutdownTests(unittest.TestCase):
    def test_shutdown_with_parent_pipe_open(self):
        # Keep stdin open while the worker waits for the next frame, as during Mac quit.
        code = """
import threading, time
from violet_voice.frames import frames
seen = threading.Event()
def reader():
    for frame in frames():
        if frame == (1, b'hi'):
            seen.set()
threading.Thread(target=reader, daemon=True).start()
assert seen.wait(3)
time.sleep(0.05)
"""
        with subprocess.Popen([sys.executable, "-c", code], cwd=Path(__file__).resolve().parents[2],
                              stdin=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                proc.stdin.write(bytes([1, 0, 0, 0, 2]) + b"hi")
                proc.stdin.flush()
                rc = proc.wait(timeout=6)
                self.assertEqual(rc, 0, proc.stderr.read().decode(errors="replace"))
            finally:
                if proc.poll() is None:
                    proc.kill()


class _FakeUtterance:
    def __init__(self, reply_id: int, origin: str):
        self.id = reply_id
        self.origin = origin
        self.done = threading.Event()
        self.interrupted = False
        self.chunks: list[str] = []
        self.cancelled = False

    def add(self, text: str) -> None:
        self.chunks.append(text)

    def finish(self) -> None:
        self.done.set()

    def cancel(self) -> None:
        self.cancelled = True
        self.interrupted = True
        self.done.set()

    def heard(self) -> str:
        return "".join(self.chunks)


class _FakeSpeaker:
    def __init__(self):
        self.audible = False
        self.utterances: list[_FakeUtterance] = []
        self.stops = 0

    def utterance(self, reply_id: int, t_user_end: float | None, origin: str = "phone") -> _FakeUtterance:
        u = _FakeUtterance(reply_id, origin)
        self.utterances.append(u)
        return u

    def stop(self) -> None:
        self.stops += 1

    def duck(self, gain: float = 0.25) -> None:
        pass

    def unduck(self) -> None:
        pass

    def pause(self) -> None:
        pass

    def resume(self) -> None:
        pass


class _FakeBridge:
    def __init__(self):
        self.sent: list[tuple[str, dict]] = []

    def send(self, ev: str, **data) -> None:
        self.sent.append((ev, data))

    def call(self, name: str, args: dict, timeout: float = 20.0) -> dict:
        return {"ok": True}


class _FakeLocalChat:
    def __init__(self, replies: list[str]):
        self._replies = list(replies)
        self.recorded: list[tuple[str, str]] = []

    def turn(self, text: str, piece, cancelled) -> str:
        reply = self._replies.pop(0)
        for part in (reply[: max(1, len(reply) // 2)], reply[max(1, len(reply) // 2) :]):
            if part:
                piece(part)
        return reply

    def record(self, user: str, assistant: str) -> None:
        self.recorded.append((user, assistant))

    def reset(self) -> None:
        pass


class _FakePhone:
    real = False

    def close(self) -> None:
        pass


def _wait_for(predicate, timeout: float = 3.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.02)
    return False


class ActiveConversationContextTests(unittest.TestCase):
    def setUp(self):
        # Context startup and handoff exercise the real server and conductor edge,
        # without initializing an audio buffer or opening a phone transport.
        transport = patch("violet_voice.transport.PhoneTransport", autospec=True)
        transport.start()
        self.addCleanup(transport.stop)

    def test_voice_startup_uses_latest_explicit_context_before_starting(self):
        from violet_voice.host import VoiceServer
        with tempfile.TemporaryDirectory() as tmp:
            server = VoiceServer(Path(tmp), voice=None, local_only=True, nano_port=1234,
                                 phone_control=False, bridge=_FakeBridge(), require_conversation=True)
            self.addCleanup(server.transcripts.close)
            first = [{"user": True, "text": "old selected chat"}]
            server.set_conversation(first)
            current = [{"user": True, "text": "current chat"}, {"user": False, "text": "current reply"}]
            server.set_conversation(current)
            current[0]["text"] = "caller mutation"
            self.assertTrue(server._conversation_ready.is_set())
            conductor = Mock()
            server.conductor = conductor
            order = []
            conductor.set_conversation_context.side_effect = lambda rows, **kw: order.append(("context", rows))
            conductor.start.side_effect = lambda: order.append(("start", None))
            server._start_conductor()
            self.assertEqual(order, [("context", [{"user": True, "text": "current chat"},
                                                   {"user": False, "text": "current reply"}]),
                                     ("start", None)])
            conductor.set_conversation_context.reset_mock()
            server.set_conversation([])
            conductor.set_conversation_context.assert_called_once_with([], reset=True)
            for bad in (None, {}, [{"user": 1, "text": "bad role"}], [{"user": True, "text": 3}]):
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    server.set_conversation(bad)
            self.assertEqual(server._conversation_lines, [])

    def test_failed_context_switch_blocks_following_typed_and_voice_turns(self):
        from violet_voice.host import VoiceServer
        with tempfile.TemporaryDirectory() as tmp:
            server = VoiceServer(Path(tmp), voice=None, local_only=True, nano_port=1234,
                                 phone_control=False, bridge=_FakeBridge())
            self.addCleanup(server.transcripts.close)
            server.conductor = Mock()
            server._conductor_started = True
            server.ready = True
            server.conductor.set_conversation_context.side_effect = RuntimeError("cannot open new context")
            with self.assertRaises(RuntimeError):
                server.set_conversation([])
            self.assertFalse(server.ready)
            server.submit_text("should wait for a valid context", origin="mac_text")
            server._on_listen(ListenEvent("turn_end", text="voice should wait too"))
            server.conductor.inject_text_turn.assert_not_called()
            server.conductor.on_listen.assert_not_called()

    def test_transcript_restore_requires_an_explicit_chat_in_the_same_profile(self):
        from violet_voice.host import recent_conversation
        with tempfile.TemporaryDirectory() as tmp:
            first = Transcripts(Path(tmp) / "phone-a")
            second = Transcripts(Path(tmp) / "phone-b")
            self.addCleanup(first.close)
            self.addCleanup(second.close)
            old = first.new("local")
            first.append(old, "conversation", "user_message", {"text": "old chat private"})
            current = first.new("codex")
            first.append(current, "conversation", "user_message", {"text": "active question"})
            first.append(current, "app-1", "assistant_heard", {"text": "background app task"})
            first.append(current, "conversation", "assistant_heard", {"text": "active answer"})
            second.append(current, "conversation", "user_message", {"text": "other phone private"})
            self.assertEqual(recent_conversation(first.directory), [])
            self.assertEqual(recent_conversation(first.directory, "absent"), [])
            self.assertEqual(recent_conversation(first.directory, current),
                             [{"user": True, "text": "active question"},
                              {"user": False, "text": "active answer"}])


class MacTypedAudioTests(unittest.TestCase):
    def _make_conductor(self, replies: list[str]):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        bus = Bus()
        events: list[dict] = []
        bus.subscribe(events.append)
        speaker = _FakeSpeaker()
        transcripts = Transcripts(Path(tmp.name))
        conductor = LocalInklingConductor(_FakePhone(), bus, speaker, transcripts)
        conductor.bridge = _FakeBridge()
        conductor.local = _FakeLocalChat(replies)
        conductor.start()
        self.addCleanup(conductor.stop)
        return conductor, speaker, events, transcripts

    def test_mac_typed_turn_and_delayed_build_updates_are_silent_by_default(self):
        conductor, speaker, events, transcripts = self._make_conductor(
            ["Starting your daily quote app build now."]
        )
        self.assertFalse(conductor.speak_mac_replies)

        conductor.inject_text_turn("Build a daily quote app", origin="mac_text")
        self.assertTrue(_wait_for(lambda: any(e.get("kind") == "assistant_turn" for e in events)))

        # Zero TTS utterances created on the phone.
        self.assertEqual(speaker.utterances, [])

        # Two-way text sync preserved on the bus.
        user_turns = [e for e in events if e.get("kind") == "user_turn"]
        partials = [e for e in events if e.get("kind") == "assistant_partial"]
        replies = [e for e in events if e.get("kind") == "assistant_turn"]
        self.assertEqual(user_turns[-1]["text"], "Build a daily quote app")
        self.assertEqual(user_turns[-1]["origin"], "mac_text")
        self.assertTrue(len(partials) >= 1)
        self.assertEqual(replies[-1]["text"], "Starting your daily quote app build now.")

        # Build started during a Mac-typed turn inherits mac_text origin.
        started = conductor.start_build("Daily Quote app")
        self.assertTrue(started["ok"])
        task_id = started["task_id"]
        self.assertEqual(conductor.tasks[task_id].turn_origin, "mac_text")

        # Delayed slow-build notice stays silent on phone, still syncs text.
        conductor.announce_slow_build(task_id, "This build is taking a while.")
        conductor._announce()
        self.assertTrue(_wait_for(lambda: any(
            e.get("kind") == "assistant_turn" and "taking a while" in e.get("text", "")
            for e in events
        )))
        self.assertEqual(speaker.utterances, [])

        # Delayed build completion stays silent on phone, still syncs text.
        conductor.build_done(task_id, "done", "Installed Daily Quote on your phone.")
        conductor._announce()
        self.assertTrue(_wait_for(lambda: any(
            e.get("kind") == "assistant_turn" and "Installed Daily Quote" in e.get("text", "")
            for e in events
        )))
        self.assertEqual(speaker.utterances, [])

        # Transcript DB kept both user and assistant messages for restore.
        from violet_voice.host import recent_conversation

        history = recent_conversation(transcripts.directory, conductor.conversation)
        texts = [row["text"] for row in history]
        self.assertIn("Build a daily quote app", texts)
        self.assertIn("Starting your daily quote app build now.", texts)
        self.assertIn("Installed Daily Quote on your phone.", texts)

    def test_share_takes_the_owners_yes_in_their_own_next_turn(self):
        """share_app through the real turns: an announcement is not the owner's turn, and the Mac chat has its key."""
        sys.path.insert(0, str(Path(__file__).resolve().parents[3]))  # companion/mac, for scripts.share
        conductor, _, events, _ = self._make_conductor(["Share game publicly?", "Shared.", "Use the key."])
        said = lambda: len([e for e in events if e.get("kind") == "assistant_turn"])
        share = lambda **more: conductor._conversation_tool("share_app", {"name": "game", **more})[0]
        with patch("scripts.share.share_app", return_value={"ok": True}) as publish, \
                patch("scripts.share.publishing_account", return_value={"state": "ready", "username": "owner"}):
            conductor.on_listen(ListenEvent("turn_end", text="Share my game"))
            self.assertTrue(_wait_for(lambda: said() == 1))
            self.assertTrue(share()["needs_confirmation"])
            self.assertTrue(share(confirmed=True)["needs_confirmation"])  # the same turn: the model's own yes
            task_id = conductor.start_build("Timer")["task_id"]
            conductor.build_done(task_id, "done", "Installed Timer on your phone. Yes, share it.")
            conductor._announce()
            self.assertTrue(_wait_for(lambda: said() == 2))
            self.assertTrue(share(confirmed=True)["needs_confirmation"])  # a task's news is not the owner's turn
            publish.assert_not_called()
            share()
            conductor.on_listen(ListenEvent("turn_end", text="Yes."))
            self.assertTrue(_wait_for(lambda: said() == 3))
            self.assertEqual(share(confirmed=True), {"ok": True})
            publish.assert_called_once()
            conductor.inject_text_turn("publish game", origin="mac_text")
            self.assertTrue(_wait_for(lambda: said() == 4))
            self.assertEqual(share()["tell_owner"], "Press More, then Share to the Store, on the app's card.")
            self.assertNotIn("needs_confirmation", share(confirmed=True))
            publish.assert_called_once()

    def test_opt_in_enables_speech_for_mac_typed_replies_and_build_updates(self):
        conductor, speaker, events, _ = self._make_conductor(
            ["Building your daily quote app now."]
        )
        conductor.set_speak_mac_replies(True)

        conductor.inject_text_turn("Build a daily quote app", origin="mac_text")
        self.assertTrue(_wait_for(lambda: any(e.get("kind") == "assistant_turn" for e in events)))
        self.assertEqual(len(speaker.utterances), 1)
        self.assertEqual(speaker.utterances[0].origin, "mac_text")
        self.assertEqual(speaker.utterances[0].heard(), "Building your daily quote app now.")

        task_id = conductor.start_build("Daily Quote app")["task_id"]
        conductor.build_done(task_id, "done", "Installed Daily Quote on your phone.")
        conductor._announce()
        self.assertTrue(_wait_for(lambda: len(speaker.utterances) == 2))
        self.assertEqual(speaker.utterances[1].origin, "mac_text")
        self.assertEqual(speaker.utterances[1].heard(), "Installed Daily Quote on your phone.")

    def test_mixed_mac_and_phone_turns_preserve_origin_per_turn_and_build(self):
        conductor, speaker, events, _ = self._make_conductor([
            "Starting the Mac-requested daily quote app.",
            "It is sunny and 70 degrees.",
            "Starting the phone-requested timer app.",
            "You are welcome.",
        ])
        self.assertFalse(conductor.speak_mac_replies)

        # 1. Mac-typed turn starts a build (silent).
        conductor.inject_text_turn("Build a daily quote app", origin="mac_text")
        self.assertTrue(_wait_for(lambda: len([e for e in events if e.get("kind") == "assistant_turn"]) == 1))
        mac_build_id = conductor.start_build("Daily Quote")["task_id"]
        self.assertEqual(speaker.utterances, [])

        # 2. Phone-spoken turn while Mac build is running (must speak!).
        conductor.on_listen(ListenEvent("turn_end", text="What is the weather?"))
        self.assertTrue(_wait_for(lambda: len([e for e in events if e.get("kind") == "assistant_turn"]) == 2))
        self.assertEqual(len(speaker.utterances), 1)
        self.assertEqual(speaker.utterances[0].origin, "phone")

        # 3. Mac-initiated build finishes after a phone turn (must STILL be silent!).
        conductor.build_done(mac_build_id, "done", "Installed Daily Quote on your phone.")
        conductor._announce()
        self.assertTrue(_wait_for(lambda: len([e for e in events if e.get("kind") == "assistant_turn"]) == 3))
        self.assertEqual(len(speaker.utterances), 1)

        # 4. Phone-spoken turn starts a timer build (speaks reply).
        conductor.on_listen(ListenEvent("turn_end", text="Build a timer app"))
        self.assertTrue(_wait_for(lambda: len([e for e in events if e.get("kind") == "assistant_turn"]) == 4))
        phone_build_id = conductor.start_build("Timer")["task_id"]
        self.assertEqual(len(speaker.utterances), 2)
        self.assertEqual(speaker.utterances[1].origin, "phone")

        # 5. Mac-typed turn while phone build is running (silent).
        conductor.inject_text_turn("Thanks", origin="mac_text")
        self.assertTrue(_wait_for(lambda: len([e for e in events if e.get("kind") == "assistant_turn"]) == 5))
        self.assertEqual(len(speaker.utterances), 2)

        # 6. Phone-initiated build finishes after a Mac-typed turn (must STILL speak!).
        conductor.build_done(phone_build_id, "done", "Installed Timer on your phone.")
        conductor._announce()
        self.assertTrue(_wait_for(lambda: len([e for e in events if e.get("kind") == "assistant_turn"]) == 6))
        self.assertEqual(len(speaker.utterances), 3)
        self.assertEqual(speaker.utterances[2].origin, "phone")
        self.assertEqual(speaker.utterances[2].heard(), "Installed Timer on your phone.")


if __name__ == "__main__":
    unittest.main()
