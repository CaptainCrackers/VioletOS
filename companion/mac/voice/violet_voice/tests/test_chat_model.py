"""The ChatGPT model the owner picks: from the Mac's command to each turn, phone task, failure and transcript row."""
from __future__ import annotations

import functools
import json
import os
import queue
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_mac_typed_audio import _FakeBridge, _FakeSpeaker, _FakeUtterance, _wait_for

from violet_voice import frames
from violet_voice.bus import Bus
from violet_voice.codex_conductor import TURN_FAILURES
from violet_voice.conductor import VioletConductor
from violet_voice.host import VoiceServer, intake, startup_failure
from violet_voice.life_world import WorldLife, WorldStore
from violet_voice.listener import ListenEvent
from violet_voice.transcripts import Transcripts

SOL = {"model": "gpt-6.2-sol", "effort": "high"}
ASTRA = {"model": "gpt-6.2-astra", "effort": "low"}
TERRA = "gpt-6.1-terra"
A, B = (["hash-%s-%s" % (who, part) for part in ("email", "user", "workspace")] for who in "ab")


class FakeCodexClient:
    """The bridge as the conductor sees it. Turns finish at once unless ``hold`` names their session."""

    def __init__(self, on_event):
        self.emit = on_event
        self.requests = []
        self.sent = []
        self.threads, self.running = {}, {}
        self.hold = set()
        self.refuse = None  # the code every submit is refused with
        self.fail = None  # the code every turn fails with
        self.text = "Done."
        self.account = None  # the bridge's hashes of the signed-in account
        self.turns = 0

    def request(self, op, session, _timeout=100, **params):
        self.requests.append((op, session, params))
        if op == "open":
            self.threads[session] = f"thread-{len(self.requests)}"
            return {"threadId": self.threads[session], "model": params["model"], "client": "0.169.0", "account": self.account}
        if op == "submit":
            if self.refuse:
                raise RuntimeError(self.refuse)
            if session in self.running:
                return {"turnId": self.running[session]}
            self.turns += 1
            turn = self.running[session] = f"turn-{self.turns}"
            route = params.get("route") or {"model": TERRA, "effort": "medium"}
            self.event(session, "started", turnId=turn)
            self.event(session, "route", turnId=turn, tier="priority", configured=None, **route)
            if session not in self.hold:
                self.finish(session)
            return {"turn": {"id": turn}}
        if op == "interrupt":
            self.running.pop(session, None)
        return {}

    def event(self, session, kind, **data):
        self.emit({"session": session, "threadId": self.threads[session], "event": kind, **data})

    def finish(self, session):
        turn = self.running.pop(session)
        self.event(session, "delta", turnId=turn, delta=self.text)
        error = {"message": "Codex turn failed", "code": self.fail} if self.fail else None
        self.event(session, "done", turn={"id": turn, "status": "failed" if error else "completed", "error": error})

    def send(self, message):
        self.sent.append(message)

    def close(self):
        pass

    def ops(self, op, session=None):
        return [(s, p) for o, s, p in self.requests if o == op and session in (None, s)]

    def routes(self, session="conversation"):
        return [p.get("route") for _, p in self.ops("submit", session)]


class FakePhone:
    real = False
    connected = True

    def call(self, _name):
        return {"packageName": "home"}

    def session(self, _name, **_):
        return types.SimpleNamespace(background=False)

    def close_session(self, _name):
        pass


class FakeLife:
    def __init__(self):
        self.diary = Mock()
        self.replies = []

    def record_assistant(self, text, interrupted=False):
        self.replies.append((text, interrupted))

    def user_active(self):
        pass

    def tick(self, **_):
        pass

    def stop(self, *_, **__):
        pass

    def shutdown(self, **_):
        pass


class ConductorCase(unittest.TestCase):
    def conductor(self, assistant="codex", speaker=None, local=None):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        bus, self.events = Bus(), []
        bus.subscribe(self.events.append)
        self.store = Transcripts(Path(tmp.name))
        self.addCleanup(self.store.close)
        self.c = c = VioletConductor(FakePhone(), bus, speaker, self.store, client_factory=FakeCodexClient,
                                     life=FakeLife())
        c.bridge, c.assistant, c.phone_control, c.local = _FakeBridge(), assistant, True, local
        c.start()
        self.addCleanup(c.stop)
        self.codex = c.client
        return c

    def kinds(self, kind):
        return [e for e in self.events if e["kind"] == kind]

    def say(self, text, route):
        before = len(self.kinds("assistant_turn"))
        self.c.inject_text_turn(text, origin="mac_text", route=route)
        self.assertTrue(_wait_for(lambda: len(self.kinds("assistant_turn")) > before))

    def rows(self, *kinds):
        return [r for r in self.store.export(self.c.conversation) if r["kind"] in kinds]

    def call(self, name, route, **arguments):
        """A tool call from the conversation's running turn, as the bridge reports it."""
        n = len(self.codex.sent)
        self.codex.event("conversation", "tool", callId=f"c{n}", params={
            "turnId": self.codex.running["conversation"], "callId": f"c{n}", "tool": name, "arguments": arguments},
            **({"route": route} if route else {}))

    def result(self, n=1):
        self.assertTrue(_wait_for(lambda: len(self.codex.sent) >= n))
        return json.loads(self.codex.sent[n - 1]["result"]["contentItems"][0]["text"])


class TurnRouteTests(ConductorCase):
    def test_each_message_carries_the_choice_it_was_sent_with(self):
        self.conductor()
        self.assertIs(self.codex.ops("open")[0][1]["modelPerTurn"], True)
        self.say("one", SOL)
        self.say("two", ASTRA)
        self.assertEqual(self.codex.routes(), [SOL, ASTRA])
        shown = [{k: e[k] for k in ("id", "model", "effort", "tier", "configured", "rerouted")} for e in self.kinds("model_route")]
        self.assertEqual(shown, [
            {"id": 1, **SOL, "tier": "priority", "configured": None, "rerouted": None},
            {"id": 2, **ASTRA, "tier": "priority", "configured": None, "rerouted": None}])
        self.assertEqual(len(self.codex.ops("open")), 1, "a new model opened a new conversation")

    def test_without_a_choice_the_bridge_is_asked_for_no_model(self):
        self.conductor()
        self.codex.refuse = "model_required"
        self.say("hello", None)
        self.assertEqual(self.codex.ops("submit")[0][1], {"text": "hello"})
        self.assertEqual(self.kinds("error")[0]["code"], "model_required")
        self.assertEqual(self.rows("user_message")[0]["model"], "")

    def test_speech_uses_the_choice_it_ended_with(self):
        self.conductor(speaker=_FakeSpeaker())
        self.c.on_listen(ListenEvent("speech_start"))
        self.c.on_listen(ListenEvent("turn_end", text="what is the weather"), route=ASTRA)
        self.assertTrue(_wait_for(lambda: self.codex.routes() == [ASTRA]))

    def test_reports_from_codex_stay_apart_and_belong_to_their_turn(self):
        self.conductor()
        self.codex.hold.add("conversation")
        self.c.inject_text_turn("hello", origin="mac_text", route=SOL)
        self.assertTrue(_wait_for(lambda: self.kinds("model_route")))
        self.codex.event("conversation", "configured", turnId="turn-1", configured="gpt-6.2-sol")
        self.codex.event("conversation", "rerouted", turnId="turn-1", **{"from": "gpt-6.2-sol", "to": TERRA})
        self.assertTrue(_wait_for(lambda: len(self.kinds("model_route")) == 3))
        last = self.kinds("model_route")[-1]
        self.assertEqual((last["model"], last["configured"], last["rerouted"]), ("gpt-6.2-sol", "gpt-6.2-sol", TERRA))
        self.codex.hold.clear()
        self.codex.finish("conversation")
        self.assertTrue(_wait_for(lambda: self.kinds("assistant_turn")))
        self.say("next", SOL)
        self.assertIsNone(self.kinds("model_route")[-1]["rerouted"])
        logged = [r["data"] for r in self.rows("turn_route")]
        self.assertEqual(logged[2], {**SOL, "tier": "priority", "configured": "gpt-6.2-sol", "rerouted": TERRA})

    def test_transcript_rows_name_the_model_of_their_own_turn(self):
        self.conductor()
        self.say("one", SOL)
        self.say("two", ASTRA)
        self.assertEqual([(r["kind"], r["model"]) for r in self.rows("user_message", "turn_finished", "assistant_heard")],
                         [(k, m["model"]) for m in (SOL, ASTRA) for k in ("user_message", "turn_finished", "assistant_heard")])

    def test_violet_first_keeps_terra_and_records_local_replies_as_inkling(self):
        local = Mock()
        local.turn.side_effect = lambda text, piece, cancelled: None if "ask" in text else (piece("Hi."), "Hi.")[1]
        self.conductor("hybrid", local=local)
        self.say("hello", SOL)
        self.say("ask ChatGPT", SOL)
        (_, opened), = self.codex.ops("open")
        self.assertEqual(set(opened), {"cwd", "model", "instructions", "tools"})
        self.assertEqual(opened["model"], TERRA)
        (_, submitted), = self.codex.ops("submit")
        self.assertEqual(set(submitted), {"text"})
        self.assertEqual([r["model"] for r in self.rows("assistant_message", "assistant_heard")],
                         ["inkling-2-mini", "inkling-2-mini", TERRA])

    def test_words_of_another_account_stay_with_the_model_on_this_mac(self):
        local = Mock()
        local.turn.return_value = None
        c = self.conductor("hybrid", local=local)
        lines = [{"user": True, "text": "said as A", "private": True}, {"user": True, "text": "said as B"}]
        c.set_conversation_context(lines, reset=True)
        self.assertEqual([r["text"] for r in local.replace_history.call_args.args[0]], ["said as A", "said as B"])
        self.say("ask ChatGPT", None)
        sent = json.dumps([p for _, _, p in self.codex.requests])
        self.assertIn("said as B", sent)
        self.assertNotIn("said as A", sent)

    def test_a_spoken_local_reply_is_recorded_as_inkling(self):
        local = Mock()
        local.turn.side_effect = lambda text, piece, cancelled: (piece("Hi."), "Hi.")[1]
        self.conductor("hybrid", speaker=_FakeSpeaker(), local=local)
        self.c.inject_text_turn("hello")
        self.assertTrue(_wait_for(lambda: self.rows("assistant_heard")))
        self.assertEqual({r["model"] for r in self.rows("user_message", "assistant_message", "assistant_heard")},
                         {"inkling-2-mini"})


class FailureTests(ConductorCase):
    def test_a_failed_turn_says_why_keeps_its_words_and_frees_the_queue(self):
        self.conductor()
        self.codex.text = "Half an ans"
        for code, sentence in TURN_FAILURES.items():
            with self.subTest(code=code):
                self.events.clear()
                before = len(self.codex.routes())
                self.codex.fail = code
                self.say("question", SOL)
                error, = self.kinds("error")
                message = sentence.format(model="GPT-6.2 Sol")
                self.assertEqual((error["code"], error["model"], error["effort"], error["client"], error["message"]),
                                 (code, "gpt-6.2-sol", "high", "0.169.0", message))
                reply, = self.kinds("assistant_turn")
                self.assertEqual((reply["text"], reply["failure"], reply["interrupted"]),
                                 ("Half an ans\n\n" + message, message, True))
                self.assertEqual(self.rows("assistant_heard")[-1]["data"], {"text": "Half an ans", "interrupted": True})
                self.assertEqual(self.codex.routes()[before:], [SOL], "a failed turn was sent again")
        self.codex.fail = None
        self.say("still there?", ASTRA)
        self.assertEqual(self.kinds("assistant_turn")[-1]["text"], "Half an ans")
        self.assertFalse(self.kinds("assistant_turn")[-1]["interrupted"])

    def test_a_refused_turn_gives_its_code_and_the_next_one_runs(self):
        self.conductor()
        self.say("first", SOL)
        self.codex.refuse = "account_changed"
        self.say("second", SOL)
        self.assertEqual(self.kinds("error")[0]["code"], "account_changed")
        self.assertEqual(self.kinds("assistant_turn")[-1]["text"], TURN_FAILURES["account_changed"],
                         "an earlier reply's words were shown as this one's")
        self.codex.refuse = "codex_request_failed"
        self.say("third", SOL)
        self.assertEqual(self.kinds("error")[1]["code"], "turn_failed")
        self.codex.refuse = None
        self.say("fourth", SOL)
        self.assertFalse(self.kinds("assistant_turn")[-1]["interrupted"])

    def test_spoken_words_kept_after_a_failure_are_those_heard(self):
        speaker = _FakeSpeaker()
        self.conductor(speaker=speaker)
        self.codex.text, self.codex.fail = "Half", "overloaded"
        self.c.inject_text_turn("question", route=SOL)
        self.assertTrue(_wait_for(lambda: self.kinds("assistant_turn")))
        self.assertTrue(speaker.utterances[0].cancelled)
        self.assertEqual(self.rows("assistant_heard")[-1]["data"]["text"], "Half")

    def test_a_spoken_reply_that_failed_before_it_was_heard_is_kept_as_it_was_read(self):
        speaker, local = _FakeSpeaker(), Mock()
        local.turn.return_value = None  # Inkling asks ChatGPT
        self.conductor("hybrid", speaker=speaker, local=local).set_speak_mac_replies(True)
        self.codex.text, self.codex.fail = "Half an answer", "overloaded"
        for heard in ("", "Half"):
            with self.subTest(heard=heard), patch.object(_FakeUtterance, "heard", lambda _u, heard=heard: heard):
                self.c.life.replies.clear()
                local.record.reset_mock()
                self.say("ask", None)
                self.assertTrue(_wait_for(lambda: local.record.called and self.c.life.replies))
                self.assertTrue(self.kinds("assistant_turn")[-1]["text"].startswith("Half an answer\n\n"))
                local.record.assert_called_once_with("ask", "Half an answer")  # what the chat shows, to be asked about
                self.assertEqual(self.c.life.replies, [(heard or "Half an answer", True)])
                self.assertEqual(self.rows("assistant_heard")[-1]["data"], {"text": heard or "Half an answer", "interrupted": True})

    def test_words_shown_before_a_failure_stay_in_the_local_chat_and_the_journal(self):
        local = Mock()
        local.turn.return_value = None  # Inkling asks ChatGPT
        self.conductor("hybrid", local=local)
        self.codex.text, self.codex.fail = "Half an answer", "overloaded"
        self.say("ask", None)
        self.assertTrue(_wait_for(lambda: local.record.called and self.c.life.replies))
        local.record.assert_called_once_with("ask", "Half an answer")
        self.assertEqual(self.c.life.replies, [("Half an answer", True)])
        self.codex.refuse = "overloaded"  # nothing was shown
        self.say("ask again", None)
        self.assertTrue(_wait_for(lambda: local.record.call_count == 2))
        local.record.assert_called_with("ask again", "(ChatGPT could not finish this reply)")
        self.codex.refuse = None
        before = len(self.kinds("assistant_turn"))
        self.c.inject_text_turn("from the handset", origin="phone_text")
        self.assertTrue(_wait_for(lambda: len(self.kinds("assistant_turn")) > before and local.record.call_count == 3))
        time.sleep(0.05)
        self.assertEqual(self.c.life.replies, [("Half an answer", True)], "handset text reached the journal")


class AccountJournalTests(ConductorCase):
    """One phone's journal across two ChatGPT accounts, told apart by the bridge's hash."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        machine = patch.object(WorldStore, "machine_id", staticmethod(lambda: "test"))
        machine.start()
        self.addCleanup(machine.stop)

    def worker(self, account, assistant="codex", local=None, since=None):
        """A fresh voice worker on the same profile, as after a new chat or a relaunch."""
        if getattr(self, "c", None):
            self.c.stop()
        life = WorldLife(WorldStore(self.dir, account_since=since))
        self.addCleanup(life.diary.release)
        client = type("Client", (FakeCodexClient,), {"account": property(lambda _: account, lambda *_: None)})
        with patch(f"{__name__}.FakeLife", lambda: life), patch(f"{__name__}.FakeCodexClient", client):
            self.conductor(assistant, local=local)
        return life

    def prompt(self, n=-1):
        return json.loads(self.codex.ops("submit", "conversation")[n][1]["text"])["committed_character_context"]

    def said(self, context):
        return [r["text"] for r in context["world"]["directions"] + context["world"]["continuity"]]

    def talk(self, text, reply):
        self.codex.text = reply
        self.say(text, SOL)
        self.assertTrue(_wait_for(lambda: reply in self.said(self.c.life.context())))

    def account_a(self):
        life = self.worker(A)
        self.talk("A asks", "A is told")
        c = life.context()
        life.diary.remember({"changes": {"directions": ["A undated"], "continuity": [{"text": "A future", "at": time.time() + 3600}],
                                         "persona": {"likes": "tea"}},
                             "events": [{"kind": k, "occurred_at": 1, "body": f"A {k}", "observations": []}
                                        for k in ("conversation", "fictional")]}, c["meta"]["revision"])
        self.say("A again", SOL)
        self.assertEqual(self.said(self.prompt())[:2], ["A asks", "A undated"], "one account lost its own memory")
        self.assertTrue(_wait_for(lambda: len(life.context()["world"]["continuity"]) == 3))

    def test_another_account_gets_the_character_but_not_the_old_ones_words(self):
        self.account_a()
        self.worker(B)
        self.talk("B asks", "B is told")
        context = self.prompt()
        self.assertEqual(self.said(context), ["B asks"])
        self.assertEqual([e["body"] for e in context["events"]], ["A fictional"])
        self.assertEqual(context["world"]["persona"]["likes"], "tea")
        self.worker(B)  # a later worker on the same account keeps what was said since
        self.say("B again", SOL)
        self.assertEqual(self.said(self.prompt()), ["B asks", "B again", "B is told"])

    def test_the_journal_tool_withholds_them_from_chatgpt_and_not_from_the_local_model(self):
        self.account_a()
        self.worker(B)
        self.codex.hold.add("conversation")
        self.c.inject_text_turn("B asks", origin="mac_text", route=SOL)
        self.assertTrue(_wait_for(lambda: self.c.sessions["conversation"].turn == "turn-1"))
        self.call("journal", SOL, action="memory", query="A ")
        told = self.result()
        self.assertEqual(self.said(told["world_context"]), ["B asks"])
        self.assertEqual([e["body"] for e in told["retrieved"]["events"]], ["A fictional"])
        here, _ = self.c._conversation_tool("journal", {"action": "memory", "query": "A "})  # as Inkling calls it
        self.assertLessEqual({"A asks", "A is told", "A undated", "A future", "B asks"}, set(self.said(here["world_context"])))
        self.assertEqual(len(here["retrieved"]["events"]), 2)

    def test_a_delegated_turn_withholds_them_too(self):
        self.account_a()
        local = Mock()
        local.turn.return_value = None
        self.worker(B, "hybrid", local=local)
        self.say("B asks", None)
        self.assertEqual(self.said(self.prompt()), ["B asks"])

    def test_a_wake_withholds_them(self):
        self.account_a()
        life = self.worker(B)
        life.diary.settings(enabled=True)
        real = self.codex.request

        def request(op, session, _timeout=100, **params):
            if session.startswith("wake-"):
                self.codex.hold.add(session)
            result = real(op, session, _timeout, **params)
            return {"stopped": True} if op == "close" else result
        self.codex.request = request
        self.assertTrue(life.tick(manual="test"))
        wake = lambda op: [(s, p) for s, p in self.codex.ops(op) if s.startswith("wake-")]
        self.assertTrue(_wait_for(lambda: wake("submit")))
        name, sent = wake("submit")[0]
        self.assertEqual(self.said(json.loads(sent["text"])["context"]), [])
        for n, (tool, arguments) in enumerate((("memory", {}), ("retrieve", {"query": "A "})), 1):
            self.codex.event(name, "tool", callId=str(n), params={"tool": tool, "arguments": arguments})
            told = self.result(n)
            self.assertEqual([e["body"] for e in (told.get("context") or told)["events"]], ["A fictional"])
            if tool == "memory":
                self.assertEqual(self.said(told["context"]), [])
        self.c.phone.resolve_app = lambda _app: ("maps", "Maps")
        self.c.phone.apps = lambda: [{"packageName": "maps"}]
        self.codex.hold.add("app-1")
        for n, (tool, arguments) in enumerate((("intention", {"text": "look"}), ("app_work", {"app": "Maps", "goal": "look"})), 3):
            self.codex.event(name, "tool", callId=str(n), params={"tool": tool, "arguments": arguments})
            self.assertTrue(self.result(n)["ok"])
        self.assertTrue(_wait_for(lambda: self.c.sessions["app-1"].turn))
        self.assertEqual(self.codex.ops("open", "app-1")[0][1]["sameAccountAs"], self.codex.threads[name])
        self.codex.event("app-1", "tool", callId="5", params={"turnId": self.codex.running["app-1"], "callId": "5",
                                                              "tool": "life_memory", "arguments": {"query": "A "}})
        told = self.result(5)
        self.assertEqual((self.said(told), [e["body"] for e in told["retrieved"]["events"]]), ([], ["A fictional"]))

    def test_only_the_hash_and_the_date_are_kept_and_neither_is_reported(self):
        self.account_a()
        record = self.dir / "account.json"
        self.assertEqual(json.loads(record.read_text()), {"account": A, "since": 0})
        before = time.time()
        self.worker(B)
        self.talk("B asks", "B is told")
        saved = json.loads(record.read_text())
        self.assertEqual((set(saved), saved["account"]), ({"account", "since"}, B))
        self.assertTrue(before <= saved["since"] <= time.time())
        self.assertEqual(os.stat(record).st_mode & 0o777, 0o600)
        told = json.dumps([self.events, self.store.export(self.c.conversation), [p for _, _, p in self.codex.requests]], default=str)
        self.assertNotIn("hash-", told)
        record.write_text("{")  # it could have been anyone's
        self.assertGreater(self.c.life.diary.account_since(B), saved["since"])

    def test_one_account_keeps_its_words_when_codex_names_its_workspace_only_at_times(self):
        unnamed = A[:2] + [None]
        for n, account in enumerate((unnamed, A, unnamed, A)):
            self.worker(account)
            self.talk(f"words {n}", f"reply {n}")
        self.assertEqual(self.said(self.prompt())[:4], [f"words {n}" for n in range(4)])
        self.worker(A[:2] + ["hash-other-workspace"])  # once a workspace was named, another one is another account
        self.talk("from another workspace", "noted")
        self.assertEqual(self.said(self.prompt()), ["from another workspace"])
        self.worker([None, None, None])  # and one Codex names in no way may be anyone's
        self.talk("from someone", "heard")
        self.assertEqual(self.said(self.prompt()), ["from someone"])

    def test_a_journal_from_before_accounts_were_recorded_goes_by_what_the_mac_saw(self):
        for seen, told in ((False, ["A, before the update", "B asks"]), (True, ["B asks"])):
            with self.subTest(seen=seen), tempfile.TemporaryDirectory() as directory:
                self.dir = Path(directory)
                old = WorldLife(WorldStore(self.dir))
                old.record_user("A, before the update")
                old.diary.release()
                self.worker(B, since=time.time() if seen else None)
                self.talk("B asks", "B is told")
                self.assertEqual(self.said(self.prompt()), told)
                self.c.stop()
                self.c.life.diary.release()


class PhoneTaskRouteTests(ConductorCase):
    def asking(self, assistant="codex", **kw):
        """A conversation turn that is still running, so it can call tools."""
        self.conductor(assistant, **kw)
        self.codex.hold.add("conversation")
        self.c.inject_text_turn("do it", origin="mac_text", route=SOL)
        self.assertTrue(_wait_for(lambda: self.c.sessions["conversation"].turn == "turn-1"))

    def finished(self, session):
        s = self.c.sessions[session]
        self.assertTrue(_wait_for(lambda: s.task.status != "running" and not s.busy))
        return s

    def autonomous(self, running):
        if running:
            self.codex.hold.add("app-1")
        task = self.c.start_phone("Maps", "look around", origin="autonomous", wake_id="w", action_id="a")
        s = self.c.sessions[f"app-{task.id}"]
        self.assertTrue(_wait_for(lambda: s.turn))
        return s if running else self.finished(s.name)

    def test_a_task_runs_on_the_turn_that_asked_even_if_the_chat_moved_on(self):
        self.asking()
        with self.c._session_lock:  # the task waits for another to close; meanwhile the owner picks Astra and asks again
            self.call("phone_task", SOL, app="Maps", goal="find lunch")
            self.assertTrue(_wait_for(lambda: self.rows("tool_call")))
            self.c.inject_text_turn("never mind", origin="mac_text", route=ASTRA)
            self.assertTrue(_wait_for(lambda: self.codex.routes() == [SOL, ASTRA]))
        self.assertTrue(_wait_for(lambda: self.codex.routes("app-1")))
        self.assertEqual(self.codex.routes("app-1"), [SOL])
        self.assertIs(self.codex.ops("open", "app-1")[0][1]["modelPerTurn"], True)
        self.assertEqual({r["model"] for r in self.rows("tool_call", "tool_result")}, {"gpt-6.2-sol"})
        self.assertEqual({r["model"] for r in self.store.export(self.c.conversation)
                          if r["session_id"] == "app-1" and r["kind"] == "user_message"}, {"gpt-6.2-sol"})

    def test_follow_ups_keep_a_running_task_and_move_a_finished_one(self):
        self.asking()
        self.codex.hold.add("app-1")
        self.call("phone_task", SOL, app="Maps", goal="find lunch")
        self.result(1)
        self.assertTrue(_wait_for(lambda: self.c.sessions["app-1"].turn))
        self.call("update_task", ASTRA, task_id=1, instruction="cheaper")
        self.result(2)
        self.assertTrue(_wait_for(lambda: self.codex.routes("app-1") == [SOL, SOL]))
        self.codex.hold.discard("app-1")
        self.codex.finish("app-1")
        self.finished("app-1")
        self.call("update_task", ASTRA, task_id=1, instruction="now book")
        self.result(3)
        self.assertTrue(_wait_for(lambda: self.codex.routes("app-1") == [SOL, SOL, ASTRA]))
        self.assertEqual(len(self.codex.ops("open", "app-1")), 1)

    def test_background_work_is_held_to_terra_in_a_chatgpt_chat(self):
        self.conductor()
        self.autonomous(running=False)
        (_, opened), = self.codex.ops("open", "app-1")
        self.assertEqual((opened["model"], opened["purpose"]), (TERRA, "character_life"))
        self.assertNotIn("modelPerTurn", opened)
        self.assertEqual(self.codex.routes("app-1"), [None])
        self.assertEqual({r["model"] for r in self.store.export(self.c.conversation) if r["session_id"] == "app-1"}, {TERRA})

    def test_finished_background_work_handed_to_the_owner_gets_a_new_session_on_their_model(self):
        for tool in ("phone_task", "update_task"):
            with self.subTest(tool=tool):
                self.asking()
                old = self.autonomous(running=False)
                request = {"app": "Maps", "goal": "x"} if tool == "phone_task" else {"task_id": 1, "instruction": "x"}
                self.call(tool, SOL, **request)
                self.assertTrue(self.result()["ok"])
                self.assertTrue(_wait_for(lambda: self.codex.routes("app-2") == [SOL]))
                self.assertTrue(old.closed)
                self.assertEqual(len(self.codex.ops("close", "app-1")), 1)
                self.assertEqual(old.task.status, "failed", "closing the old session rewrote its result")
                self.assertIs(self.codex.ops("open", "app-2")[0][1]["modelPerTurn"], True)
                self.assertNotIn("purpose", self.codex.ops("open", "app-2")[0][1])
                self.c.life.diary.action_state.assert_any_call("a", "handed_off")

    def test_running_background_work_handed_to_the_owner_stays_on_terra_until_it_ends(self):
        self.asking()
        old = self.autonomous(running=True)
        self.call("phone_task", SOL, app="Maps", goal="also this")
        self.assertEqual(self.result()["task_id"], 1)
        self.assertTrue(_wait_for(lambda: self.codex.routes("app-1") == [None, None]))
        self.assertFalse(old.closed)
        self.codex.hold.discard("app-1")
        self.codex.finish("app-1")
        self.finished("app-1")
        self.call("update_task", SOL, task_id=1, instruction="and this")
        self.result(2)
        self.assertTrue(_wait_for(lambda: self.codex.routes("app-2") == [SOL]))

    def test_violet_first_tasks_and_handoffs_are_unchanged(self):
        local = Mock()
        local.turn.return_value = None
        self.asking("hybrid", local=local)
        self.autonomous(running=False)
        self.call("phone_task", None, app="Maps", goal="x")
        self.result()
        self.assertTrue(_wait_for(lambda: len(self.codex.ops("submit", "app-1")) == 2))
        self.assertEqual(len(self.codex.ops("open", "app-1")), 1)
        self.assertTrue(all(set(p) == {"text"} for _, p in self.codex.ops("submit")))


class HostCommandTests(unittest.TestCase):
    def setUp(self):
        transport = patch("violet_voice.transport.PhoneTransport", autospec=True)
        transport.start()
        self.addCleanup(transport.stop)

    def server(self, assistant="codex"):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        server = VoiceServer(Path(tmp.name), voice=None, local_only=False, nano_port=1234, phone_control=False,
                             bridge=_FakeBridge(), assistant=assistant)
        self.addCleanup(server.transcripts.close)
        self.acks = []
        server.bus.subscribe(lambda m: m["kind"] == "chat_model" and self.acks.append(
            {k: m[k] for k in ("seq", "model", "effort")}))
        return server

    @staticmethod
    def frame(**command):
        return frames.JSON, json.dumps(command).encode()

    def test_typed_turns_are_stamped_as_they_arrive_not_when_a_chat_switch_lets_them_run(self):
        server, pending = self.server(), queue.Queue()
        with server._conversation_lock:  # a chat switch is under way
            source = [self.frame(cmd="chat_model", seq=1, **SOL), self.frame(cmd="text", text="one"), (frames.JSON, b"{"),
                      self.frame(cmd="chat_model", seq=2, model="gpt-bare", effort=None), self.frame(cmd="text", text="two")]
            reader = threading.Thread(target=intake, args=(server, source, pending), daemon=True)
            reader.start()
            reader.join(3)
            self.assertFalse(reader.is_alive(), "the model choice waited for the chat switch")
        self.assertEqual([(c["text"], c["route"]) for _, _, c in iter(pending.get, None)],
                         [("one", SOL), ("two", {"model": "gpt-bare", "effort": None})])
        self.assertEqual(self.acks, [{"seq": 1, **SOL}, {"seq": 2, "model": "gpt-bare", "effort": None}])

    def test_speech_takes_the_choice_in_force_when_it_ended(self):
        server = self.server()
        server.conductor, server.ready = Mock(), True
        server.set_chat_model(**SOL)
        asked, real = threading.Event(), server.chat_route
        server.chat_route = lambda: (real(), asked.set())[0]
        with server._conversation_lock:
            t = threading.Thread(target=server._on_listen, args=(ListenEvent("turn_end", text="hi"),), daemon=True)
            t.start()
            self.assertTrue(asked.wait(3), "speech read the choice only after the chat switch")
            server.set_chat_model(**ASTRA)
        t.join(3)
        self.assertEqual(server.conductor.on_listen.call_args.kwargs, {"route": SOL})

    def test_the_mark_of_a_private_line_reaches_the_conductor(self):
        server = self.server("hybrid")
        server.conductor, server._conductor_started = Mock(), True
        server.set_conversation([{"user": True, "text": "a", "private": True}, {"user": False, "text": "b"}])
        server.conductor.set_conversation_context.assert_called_once_with(
            [{"user": True, "text": "a", "private": True}, {"user": False, "text": "b"}], reset=True)

    def test_the_route_reaches_the_conductor_with_its_text(self):
        server = self.server()
        server.conductor, server.ready = Mock(), True
        server.submit_text("hi", origin="mac_text", route=SOL)
        server.conductor.inject_text_turn.assert_called_once_with("hi", origin="mac_text", route=SOL)

    def test_a_named_startup_failure_is_not_hidden_by_a_general_one(self):
        class Refusing(FakeCodexClient):
            def request(self, op, session, _timeout=100, **params):
                raise RuntimeError(self.code)

        def edges(*names):
            for name in names:
                p = patch("violet_voice." + name)
                p.start()
                self.addCleanup(p.stop)
        edges("listener.Listener", "runtime.Runtime", "speaker.Speaker", "model_daemon.Engine", "model_daemon.Session",
              "model_daemon.SpeechModels", "life_world.WorldLife", "life_world.WorldStore", "host.traceback")
        for code, said in (("chatgpt_login_required", ["chatgpt_login_required"]), ("model_unavailable", ["model_unavailable"]),
                           ("voice_isolation_unavailable", ["turn_failed", "startup_failed"])):
            with self.subTest(code=code):
                server, errors = self.server(), []
                server.bus.subscribe(lambda m: m["kind"] == "error" and errors.append(m.get("code")))
                Refusing.code = code
                factory = functools.partial(VioletConductor, client_factory=Refusing)
                with patch("violet_voice.conductor.VioletConductor", factory), patch("builtins.print"):
                    server._load()
                self.assertEqual(errors, said)

    def test_only_chatgpt_mode_takes_a_choice_and_an_unusable_one_clears_it(self):
        for assistant in ("local", "hybrid"):
            server = self.server(assistant)
            server.set_chat_model(**SOL, seq=1)
            self.assertEqual((server.chat_route(), self.acks), (None, []))
        server = self.server()
        for bad in ({"model": None}, {"model": ""}, {"model": 3}, {"model": "gpt", "effort": 4}):
            server.set_chat_model(**SOL, seq=1)
            server.set_chat_model(**bad, seq=2)
            self.assertIsNone(server.chat_route())
            self.assertEqual(self.acks[-1], {"seq": 2, "model": None, "effort": None})



class StartupFailureTests(unittest.TestCase):
    """A Mac with no Node: the owner reads which program is missing, and the ChatGPT login is not blamed."""

    def missing_node(self, environment):
        from violet_voice.codex_client import CodexClient, NodeMissing

        with patch.dict(os.environ, environment), self.assertRaises(NodeMissing) as raised:
            os.environ.pop("ROSE_NODE_BIN", None)
            if "VIOLET_NODE_BIN" not in environment:
                os.environ.pop("VIOLET_NODE_BIN", None)
            CodexClient(lambda event: None)
        return startup_failure(raised.exception, local_only=False, assistant="codex")

    def test_a_missing_node_is_named_and_the_login_is_not_blamed(self):
        with tempfile.TemporaryDirectory() as empty:
            for environment in ({"VIOLET_NODE_BIN": "/nonexistent/violet/node"}, {"PATH": empty}):
                message = self.missing_node(environment)
                self.assertEqual(message, "Violet Agent could not find Node.js on this Mac. "
                                          "Install the latest Violet Agent, then try again.")
                for blame in ("login", "ChatGPT", "Codex", "FileNotFoundError"):
                    self.assertNotIn(blame, message)

    COULD_NOT_START = "The voice models could not start. Try again."
    OUT_OF_MEMORY = "The voice models ran out of memory."
    SIGN_IN = "Sign in to ChatGPT again on your Mac."

    def test_every_other_failure_is_one_plain_sentence_and_only_a_sign_in_failure_names_chatgpt(self):
        # A missing model or config file, even one named node, is not the bundled Node: no advice to reinstall.
        cases = [
            (FileNotFoundError(2, "No such file", "/models/inkling/config.json"), self.COULD_NOT_START),
            (FileNotFoundError(2, "No such file", "/models/node"), self.COULD_NOT_START),
            (RuntimeError("x"), self.COULD_NOT_START),
            (RuntimeError("Active conversation context was not supplied"), self.COULD_NOT_START),
            (TimeoutError("timed out"), self.COULD_NOT_START),
            (ConnectionResetError(54, "Connection reset by peer"), self.COULD_NOT_START),
            (MemoryError(), self.OUT_OF_MEMORY),
            (RuntimeError("[METAL] Command buffer execution failed: Insufficient Memory "
                          "(00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)"), self.OUT_OF_MEMORY),
            (RuntimeError("std::bad_alloc: out of memory"), self.OUT_OF_MEMORY),
            (RuntimeError("chatgpt_login_required"), self.SIGN_IN),
        ]
        for exc, expected in cases:
            for local_only, assistant in ((True, "local"), (False, "codex"), (False, "hybrid")):
                message = startup_failure(exc, local_only=local_only, assistant=assistant)
                self.assertEqual(message, expected, (exc, assistant))
                for jargon in (type(exc).__name__, "log", "Codex", "Terra", "Errno", "/models", "startup failed"):
                    self.assertNotIn(jargon, message, (exc, assistant))
                self.assertEqual("ChatGPT" in message, expected == self.SIGN_IN, (exc, assistant))

    def setUp(self):
        transport = patch("violet_voice.transport.PhoneTransport", autospec=True)
        transport.start()
        self.addCleanup(transport.stop)

    def load_failure(self, exc):
        """What _load puts on the bus when the speech models fail to load with ``exc``."""
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        server = VoiceServer(Path(tmp.name), voice=None, local_only=False, nano_port=1234, phone_control=False,
                             bridge=_FakeBridge(), model_socket="/nonexistent/violet.sock", assistant="codex")
        self.addCleanup(server.transcripts.close)
        events = []
        server.bus.subscribe(events.append)
        with patch("violet_voice.model_daemon.WorkerConnection.connect", side_effect=exc), \
                patch("violet_voice.host.traceback") as logged:
            server._load()
        logged.print_exc.assert_called_once()  # the class and the text are in voice.log
        return [{k: v for k, v in e.items() if k in ("kind", "message", "code", "state", "detail")}
                for e in events if e["kind"] in ("error", "status", "inkling_unavailable")]

    def test_a_failed_load_reports_the_plain_sentence_with_its_code(self):
        self.assertEqual(self.load_failure(RuntimeError("boom")), [
            {"kind": "error", "message": self.COULD_NOT_START, "code": "startup_failed"},
            {"kind": "status", "state": "loading", "detail": self.COULD_NOT_START},
        ])
        self.assertEqual(self.load_failure(MemoryError()), [
            {"kind": "error", "message": self.OUT_OF_MEMORY, "code": "startup_failed"},
            {"kind": "status", "state": "loading", "detail": self.OUT_OF_MEMORY},
        ])

    def test_a_failure_the_conductor_already_named_is_not_reported_twice(self):
        self.assertEqual(self.load_failure(RuntimeError("chatgpt_login_required")),
                         [{"kind": "status", "state": "loading", "detail": self.SIGN_IN}])

    def test_an_unavailable_inkling_reports_its_code_and_no_text(self):
        from violet_voice.local_inkling import InklingUnavailable

        self.assertEqual(self.load_failure(InklingUnavailable("Metal: Insufficient Memory")),
                         [{"kind": "inkling_unavailable", "code": "out_of_memory"}])
        self.assertEqual(self.load_failure(InklingUnavailable("[Errno 61] Connection refused")),
                         [{"kind": "inkling_unavailable", "code": "unavailable"}])


if __name__ == "__main__":
    unittest.main()
