"""Two workers use the live socket protocol and priority scheduler with fake models."""
import os
import socket
import sys
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from violet_voice.conductor import VioletConductor
from violet_voice.local_inkling import LocalInklingChat
from violet_voice.model_daemon import Engine, WorkerConnection, _Handler
from violet_voice.runtime import BACKGROUND, LISTEN, SPEAK, Runtime


class FakeModels:
    def __init__(self):
        self.streams = []

    def stream(self):
        state = SimpleNamespace(samples=b"", closed=False)
        state.cancel = lambda: setattr(state, "closed", True)
        self.streams.append(state)
        return state

    def stream_step(self, stream, audio):
        assert not stream.closed
        stream.samples += audio
        return {"deltas": [stream.samples.decode()], "pending": False}

    def render(self, voice, text):
        for word in text.split():
            yield (voice + word).encode().ljust(8)


class ModelDaemonTests(unittest.TestCase):
    def setUp(self):
        self.models = FakeModels()
        self.runtime = Runtime(gpu=False)
        self.engine = Engine(self.runtime, self.models)
        self.addCleanup(self.runtime.stop)

    def worker(self):
        client, server = socket.socketpair()

        def serve():
            with server:
                _Handler(server, None, SimpleNamespace(engine=self.engine))

        thread = threading.Thread(target=serve)
        thread.start()
        connection = WorkerConnection(client)
        return connection, thread

    def test_simultaneous_asr_voice_and_disconnect(self):
        a, at = self.worker()
        b, bt = self.worker()
        try:
            a.call("stream_reset", active=True)
            b.call("stream_reset", active=True)
            a.call("speak", voice="A", text="one two")
            b.call("speak", voice="B", text="red blue")
            self.assertEqual(a.call("speech_frame")["audio"].strip(), b"Aone")
            self.assertEqual(b.call("speech_frame")["audio"].strip(), b"Bred")
            self.assertEqual(a.call("stream_step", audio=b"1111")["deltas"], ["1111"])
            self.assertEqual(b.call("stream_step", audio=b"2222")["deltas"], ["2222"])
            a.call("cancel_speech")  # One phone barges in.
            a.close()
            at.join(2)
            self.assertFalse(at.is_alive())
            self.assertTrue(self.models.streams[0].closed)
            self.assertFalse(self.models.streams[1].closed)
            self.assertEqual(b.call("stream_step", audio=b"3333")["deltas"], ["22223333"])
            self.assertEqual(b.call("speech_frame")["audio"].strip(), b"Bblue")
            self.assertTrue(b.call("speech_frame")["finished"])
        finally:
            if at.is_alive():
                a.close()
                at.join(2)
            b.close()
            bt.join(2)
        self.assertTrue(self.models.streams[1].closed)

    def test_listen_preempts_speak_and_background_at_next_unit(self):
        started = threading.Event()
        resume = threading.Event()
        order = []

        def build():
            started.set()
            resume.wait(2)
            yield None
            order.append("build")

        job = self.runtime.submit(build, priority=BACKGROUND, name="build")
        self.assertTrue(started.wait(2))
        self.runtime.call(lambda: order.append("speak"), priority=SPEAK)
        self.runtime.call(lambda: order.append("listen"), priority=LISTEN)
        resume.set()
        job.result(timeout=2)
        self.assertEqual(order, ["listen", "speak", "build"])

    def test_share_checks_current_phone_permission_and_namespace_each_time(self):
        key = "aabbcc001122"
        bridge = Mock()
        bridge.call.side_effect = [{"ok": False}, {"ok": True, "namespace": key}]
        chat = SimpleNamespace(conversation="c1", reply_origin="phone", owner_turn=(1, "share my game"))
        worker = SimpleNamespace(bridge=bridge, sessions={"conversation": chat})
        args = {"name": "game", "description": "A game"}
        account = {"state": "ready", "username": "owner"}

        def call(arguments, caller=None):
            return VioletConductor._conversation_tool(worker, "share_app", arguments, caller=caller)[0]

        def owner(words, session=chat):
            session.owner_turn = (session.owner_turn[0] + 1, words)

        with patch.dict(os.environ, VIOLET_WORKSPACE="/test/phone/workspace"), patch("scripts.share.share_app") as publish, \
                patch("scripts.share.publishing_account", return_value=account):
            self.assertFalse(call(args)["ok"])
            publish.assert_not_called()
            # allowed, and still nothing public: the first call only returns the question for the owner
            reply = call({**args, "confirmed": True})
            self.assertEqual((reply["ok"], reply["needs_confirmation"]), (False, True))
            self.assertEqual(reply["ask_owner"], "Share game publicly? It puts the app's code on GitHub under owner. "
                             "Anyone can see and install it. You can delete it on GitHub later.")
            publish.assert_not_called()
            bridge.call.side_effect = None
            bridge.call.return_value = {"ok": True, "namespace": key}
            # the model cannot answer its own question: confirmed in the turn that asked shares nothing
            self.assertTrue(call({**args, "confirmed": True})["needs_confirmation"])
            self.assertTrue(call({**args, "confirmed": True})["needs_confirmation"])
            publish.assert_not_called()
            # the owner said yes, and the model asks again without confirmed: nothing
            owner("yes")
            self.assertTrue(call(args)["needs_confirmation"])
            publish.assert_not_called()
            # a yes for another app is not a yes for this one
            owner("yes")
            self.assertTrue(call({"name": "other", "confirmed": True})["needs_confirmation"])
            publish.assert_not_called()
            # the owner's next turn said something else, or no
            for words in ("what's the weather", "no, don't", "not yet"):
                call(args)
                owner(words)
                self.assertTrue(call({**args, "confirmed": True})["needs_confirmation"], words)
            # a question left unanswered is not answered by a later yes
            owner("share game")
            call(args)
            owner("what time is it")
            owner("yes")
            self.assertTrue(call({**args, "confirmed": True})["needs_confirmation"])
            # nor by a yes in another chat, or typed on the phone when it was asked aloud
            for change in ({"conversation": "c2"}, {"reply_origin": "phone_text"}):
                call(args)
                other = SimpleNamespace(**{**vars(chat), **change, "owner_turn": (chat.owner_turn[0] + 1, "yes")})
                self.assertTrue(call({**args, "confirmed": True}, caller=other)["needs_confirmation"], change)
            # nor after it went stale
            call(args)
            owner("yes")
            with patch("violet_voice.share_question.time.monotonic", return_value=time.monotonic() + 301):
                self.assertTrue(call({**args, "confirmed": True})["needs_confirmation"])
            publish.assert_not_called()
            # asked, then the owner's yes in their next turn: shared
            owner("share game")
            call(args)
            owner("Yes, go ahead.")
            call({**args, "confirmed": True})
            publish.assert_called_once_with("/test/phone/workspace", "game", "A game", namespace=key)
            # one yes shares once
            self.assertTrue(call({**args, "confirmed": True})["needs_confirmation"])
            publish.assert_called_once()
            # in the Mac chat nothing is shared this way, whatever was said: the Mac has its key
            mac = SimpleNamespace(conversation="c1", reply_origin="mac_text", owner_turn=(1, "share game to the store"))
            self.assertEqual(call(args, caller=mac)["tell_owner"], "Press More, then Share to the Store, on the app's card.")
            mac.owner_turn = (2, "yes")
            reply = call({**args, "confirmed": True}, caller=mac)
            self.assertEqual((reply["ok"], "needs_confirmation" in reply), (False, False))
            publish.assert_called_once()
        bridge.call.assert_called_with("publishing_allowed", {})

    def test_share_yes_is_the_owners_own_word(self):
        from violet_voice import share_question

        for words in ("yes", "Yeah.", "ok", "Sure, share it", "do it", "go ahead", "please", "Yes please publish it"):
            self.assertTrue(share_question.said_yes(words), words)
        for words in ("", "no", "No thanks", "don\u2019t", "wait", "not now", "what does public mean?", "cancel", "yes... no",
                      # ordinary follow-up questions are not a yes, however polite
                      "What do you mean?", "What do you mean", "Tell me more first, please", "do you think it's ready",
                      "is that right", "fine print", "go back", "Yes, but what does public mean",
                      "share it with my friend only after I check the code first"):
            self.assertFalse(share_question.said_yes(words), words)

    def test_share_says_to_connect_github_when_it_is_not(self):
        bridge = Mock()
        bridge.call.return_value = {"ok": True, "namespace": ""}
        worker = SimpleNamespace(bridge=bridge, sessions={"conversation": SimpleNamespace(
            conversation="c1", reply_origin="phone", owner_turn=(1, "share game"))})
        signed_out = {"state": "signed-out", "message": "GitHub isn't connected. Connect it in Violet Agent on the Mac: Settings, Models, GitHub."}
        with patch("scripts.share.share_app") as publish, patch("scripts.share.publishing_account", return_value=signed_out):
            reply, _ = VioletConductor._conversation_tool(worker, "share_app", {"name": "game", "confirmed": True})
        self.assertEqual(reply, {"ok": False, "error": signed_out["message"]})
        publish.assert_not_called()

    def test_restarting_one_worker_restores_only_its_history(self):
        a = LocalInklingChat(lambda: "", history=[{"user": True, "text": "A only"}])
        b = LocalInklingChat(lambda: "", history=[{"user": False, "text": "B only"}])
        self.assertEqual(a.history, [{"role": "user", "content": "A only"}])
        self.assertEqual(b.history, [{"role": "assistant", "content": "B only"}])


if __name__ == "__main__":
    unittest.main()
