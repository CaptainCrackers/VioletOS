"""The violet Python module against its fake screen (make test-unit; no phone needed)."""
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

os.environ["VIOLET_FAKE"] = "1"
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import violet  # noqa: E402


def pixel(s, x, y):
    at = (y * violet.W + x) * 4
    b, g, r, _ = s.fb[at:at + 4]
    return (r << 16) | (g << 8) | b


class Violet(unittest.TestCase):
    def setUp(self):
        self.data = tempfile.TemporaryDirectory()
        os.environ["VIOLET_FAKE_DATA"] = self.data.name
        os.environ["VIOLET_FAKE_EVENTS"] = ""
        violet._swallow = False

    def tearDown(self):
        self.data.cleanup()

    def test_shapes(self):
        s = violet.Screen()
        s.fill(violet.BACKGROUND)
        s.rect(100, 100, 200, 100, violet.ACCENT, radius=30)
        self.assertEqual(pixel(s, 200, 150), violet.ACCENT & 0xFFFFFF)
        self.assertEqual(pixel(s, 101, 101), violet.BACKGROUND & 0xFFFFFF)  # a rounded corner
        s.circle(500, 500, 40, violet.GREEN)
        self.assertEqual(pixel(s, 500, 500), violet.GREEN & 0xFFFFFF)
        self.assertEqual(pixel(s, 545, 500), violet.BACKGROUND & 0xFFFFFF)
        s.rect(-50, 1590, 100, 50, violet.RED)  # clipped, no error
        self.assertEqual(pixel(s, 0, 1599), violet.RED & 0xFFFFFF)

    def test_text_draws_and_measures(self):
        s = violet.Screen()
        s.fill(violet.BACKGROUND)
        w = s.text(40, 300, "Hello", size=48, bold=True)
        self.assertGreater(w, 60)
        self.assertEqual(w, violet.text_width("Hello", 48, True))
        if violet._load_faces():
            inked = sum(pixel(s, x, y) != violet.BACKGROUND & 0xFFFFFF for x in range(40, 40 + w) for y in range(300, 360))
            self.assertGreater(inked, 100)

    def test_events_and_home_taps(self):
        os.environ["VIOLET_FAKE_EVENTS"] = "100,113;300,700"
        s = violet.Screen()
        s.header("Test")
        kinds = [(e.kind, e.x, e.y) for e in violet.events()]
        # The Home button's press and lift are not the app's; the other tap is.
        self.assertEqual(kinds, [("focus", 0, 0), ("down", 300, 700), ("up", 300, 700)])

    def test_lifecycle_values(self):
        # EVENT_LIFECYCLE (7): LOW_MEMORY (4) is not a focus event, nor is an unknown value.
        raw = lambda value: violet._EVENT.pack(0, 7, 0, 0, 0, value)
        kinds = [violet._decode(raw(v)).kind for v in (1, 2, 3, 4, 9)]
        self.assertEqual(kinds, ["focus", "blur", "quit", "lowmemory", "other"])
        self.assertFalse(violet._decode(raw(4)).focus)

    def test_timeout_ticks(self):
        ticks = [e for e in violet.events(timeout=0.01) if e is None]
        self.assertGreaterEqual(len(ticks), 3)

    def test_save_and_load(self):
        self.assertEqual(violet.load("score", 0), 0)
        violet.save("score", {"home": 3})
        self.assertEqual(violet.load("score"), {"home": 3})

    def test_data_names_on_the_phone(self):
        # As on the phone: /data/APP or /data/APP.KEY, never over 16 characters,
        # never a name another app owns, and two keys never share a file.
        fake, argv = violet.FAKE, sys.argv
        try:
            violet.FAKE = False
            sys.argv = ["/apps/scorekeeper"]
            self.assertEqual(violet._file("scorekeeper"), "scorekeeper")
            self.assertEqual(violet._file("best"), "scorekeeper.best")
            self.assertEqual(violet._file("scorekeeper.best"), "scorekeeper.best")
            a, b = violet._file("highscore"), violet._file("highscore2")
            self.assertNotEqual(a, b)
            for n in (a, b):
                self.assertTrue(n.startswith("scorekeeper.") and len(n) <= 16, n)
            sys.argv = ["/bin/python3", "/apps/weatherforec/main.py"][1:]
            for key in ("city", "forecast-cache", "x" * 40):
                n = violet._file(key)
                self.assertTrue(n.startswith("weatherforec.") and len(n) <= 16, n)
            sys.argv = ["/apps/neighbourhoodw"]
            with self.assertRaises(ValueError):
                violet._file("longer-key")
        finally:
            violet.FAKE, sys.argv = fake, argv


class TextEditing(unittest.TestCase):
    box = (40, 300, 640, 160)

    def setUp(self):
        # Fake only the device boundary. A synthetic Event cannot authorize
        # the real kernel operation. No clipboard exists on a fake screen.
        self.screen = violet.Screen()
        device = mock.Mock(path=os.path, O_RDONLY=os.O_RDONLY, O_WRONLY=os.O_WRONLY)
        for name, value in (("FAKE", False), ("_HOST_SESSION", ""), ("os", device),
                            ("sys_command", mock.Mock(return_value="ok"))):
            patcher = mock.patch.object(violet, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.io = violet.os
        self.io.open.return_value = 123
        self.io.read.return_value = b""
        self.io.write.side_effect = lambda fd, data: len(data)

    def event(self, field, kind, code=0, x=0, y=0, value=0, ts=0):
        raw = violet._EVENT.pack(ts, kind, code, x, y, value)
        return field.handle(violet._decode(raw), self.box)

    def test_source_exit_exact_transfers_edit_and_undo(self):
        value = "  https://é.example/👩‍🚀?q=naïve&x=1\r\n抹茶 e\u0301\n"
        source = violet.TextEditor(value, read_only=True, focused=True)
        self.assertTrue(self.event(source, 13, violet.COPY_ALL))
        self.io.write.assert_called_once_with(123, value.encode())
        self.io.read.return_value = self.io.write.call_args.args[1]
        del source
        note = violet.TextEditor("♫old♥", focused=True)
        note.select(4, 1)
        self.assertTrue(self.event(note, 13, violet.PASTE))
        self.io.read.assert_called_once_with(123, 16384)
        self.assertEqual(note.text, "♫" + value + "♥")
        self.assertEqual(note.selection, (1 + len(value),) * 2)
        self.event(note, 13, violet.UNDO)
        self.assertEqual((note.text, note.selection, note.caret), ("♫old♥", (1, 4), 1))
        note.select(1)
        self.event(note, 13, violet.PASTE)
        self.event(note, 8, value=ord("🪻"))
        self.assertEqual(note.text, "♫" + value + "🪻old♥")
        note.select(1, note.caret)
        self.assertTrue(self.event(note, 13, violet.COPY))
        self.io.read.return_value = self.io.write.call_args.args[1]
        draft = violet.TextEditor(focused=True)
        self.event(draft, 13, violet.PASTE)
        self.assertEqual(draft.text, value + "🪻")
        self.assertEqual(draft.caret, len(value) + 1)
        self.assertTrue(draft.undo())
        self.assertEqual((draft.text, draft.caret), ("", 0))

    def test_denied_reads_and_incomplete_writes_leave_text_and_selection_unchanged(self):
        field = violet.TextEditor("this stays", focused=True)
        field.select(5, 10)
        self.io.write.side_effect = [PermissionError(), 4]
        self.io.read.side_effect = [PermissionError(), b"", b"\xff"]
        for action in (violet.CUT,) * 2 + (violet.PASTE,) * 3:
            self.assertFalse(self.event(field, 13, action))
            self.assertEqual((field.text, field.selection), ("this stays", (5, 10)))
            self.assertFalse(field.undo())
        self.assertEqual(self.io.close.call_count, 5)
        self.io.write.side_effect = [5]
        self.assertTrue(self.event(field, 13, violet.CUT))
        self.io.write.assert_called_with(123, b"stays")
        self.assertEqual((field.text, field.caret), ("this ", 5))
        self.assertTrue(field.undo())
        self.assertEqual((field.text, field.selection), ("this stays", (5, 10)))

    def test_empty_and_byte_boundaries(self):
        field = violet.TextEditor(focused=True)
        for text in ("", "😀" * 4096 + "a", "x" * 16385, "\ud800"):
            field.text = text
            field.select(0, len(text))
            for action in (violet.COPY, violet.COPY_ALL, violet.CUT):
                self.assertFalse(self.event(field, 13, action))
                self.assertEqual(field.text, text)
        self.io.open.assert_not_called()
        field.text = "😀" * 4096
        self.assertTrue(self.event(field, 13, violet.COPY_ALL))
        self.assertEqual(len(self.io.write.call_args.args[1]), 16384)

    def test_password_read_only_and_blur(self):
        field = violet.TextEditor("secret", password=True, focused=True)
        self.event(field, 13, violet.SELECT_ALL)
        self.assertEqual(violet.sys_command.call_args.args[0].split()[:2], ["edit", "32"])
        for action in (violet.COPY, violet.COPY_ALL, violet.CUT):
            self.assertFalse(self.event(field, 13, action))
        with mock.patch.object(self.screen, "text") as draw:
            field.draw(self.screen, self.box)
            self.assertTrue(all("secret" not in call.args[2] for call in draw.call_args_list))
        self.assertFalse(field.undo())
        other = violet.TextEditor("static", read_only=True, focused=True)
        other.select(0, 6)
        for action in (violet.CUT, violet.PASTE, violet.UNDO):
            self.assertFalse(self.event(other, 13, action))
        self.assertFalse(other.insert("!"))
        self.event(field, 7, value=2)  # lost focus
        self.assertFalse(self.event(field, 13, violet.PASTE))
        self.io.open.assert_not_called()
        self.event(field, 7, value=1)
        self.io.read.return_value = b"new"
        self.assertTrue(self.event(field, 13, violet.PASTE))
        self.assertEqual(field.text, "new")
        self.assertFalse(field.undo())

    def test_held_word_and_menu_have_one_geometry_and_no_preflight_read(self):
        field = violet.TextEditor("Hello café")
        self.event(field, 1, x=84, y=380, ts=1_000_000)
        with mock.patch.object(violet.time, "monotonic_ns", return_value=1_429_000_000):
            self.assertAlmostEqual(field.timeout(), 0.001)
            self.assertFalse(field.handle(None, self.box))
        with mock.patch.object(violet.time, "monotonic_ns", return_value=1_430_000_000):
            self.assertTrue(field.handle(None, self.box))
        self.assertIsNone(field.timeout())
        self.event(field, 3, x=84, y=380, ts=1_600_000)
        self.assertEqual(field.selection, (0, 5))
        end = 72 + violet.text_width("Hello", 28)
        violet.sys_command.assert_called_once_with(f"edit 62 72 360 {end} 400")
        field.draw(self.screen, self.box)
        self.assertEqual(pixel(self.screen, 78, 362), 0xC7C7C7)
        self.event(field, 13, violet.SELECT_ALL)
        self.assertEqual(field.selection, (0, len(field.text)))
        # No duplicated Copy All when the selection already covers everything.
        self.assertEqual(violet.sys_command.call_args.args[0].split()[:2], ["edit", "52"])
        self.io.open.assert_not_called()
        self.event(field, 7, value=2)
        violet.sys_command.assert_called_with("edit 0")

    def test_tap_cursor_multiline_release_and_drift(self):
        field = violet.TextEditor("café\nnext")
        self.event(field, 1, x=72, y=400, ts=10_000)
        self.event(field, 3, x=72, y=400, ts=100_000)
        self.assertEqual(field.caret, 5)
        field.draw(self.screen, self.box)
        self.assertEqual(pixel(self.screen, 72, 400), 0)
        self.event(field, 4, 0x12A)
        self.event(field, 5, 0x12A)  # key up does not repeat a delete
        self.assertEqual((field.text, field.caret), ("cafénext", 4))
        self.event(field, 4, 0x128)
        self.assertEqual(field.text, "café\nnext")
        self.event(field, 1, x=72, y=400, ts=200_000)
        self.event(field, 2, x=91, y=400, ts=220_000)
        self.event(field, 3, x=72, y=400, ts=800_000)
        violet.sys_command.assert_not_called()
        self.assertIsNone(field.timeout())

    def test_declarative_ui_dispatches_to_the_focused_field(self):
        first, second = violet.ui.TextEditor(), violet.ui.TextEditor()
        stream = [violet.Event("down", 100, 480), violet.Event("up", 100, 480),
                  violet.Event("edit", code=violet.PASTE)]
        with mock.patch.object(violet, "events", return_value=stream), mock.patch.object(violet, "FAKE", True):
            # Keep the screen fake and swap in the boundary for this widget test.
            with mock.patch.object(violet, "_clipboard", return_value="draft") as transfer:
                violet.ui.run("Text", {}, lambda data: violet.ui.Column(first, second))
        transfer.assert_called_once_with()
        self.assertEqual((first.text, second.text), ("", "draft"))


class Llm(unittest.TestCase):
    """violet.llm against a stand-in Agent on a socket pair."""

    def agent(self, replies):
        import socket
        import threading
        app, agent = socket.socketpair()
        self.seen = {}

        def serve():
            def frame():
                n = int.from_bytes(agent.recv(4, socket.MSG_WAITALL), "little")
                return agent.recv(n, socket.MSG_WAITALL)
            self.seen["header"] = json.loads(frame())
            self.seen["images"] = [frame() for _ in self.seen["header"]["images"]]
            for r in replies:
                b = json.dumps(r).encode()
                agent.sendall(len(b).to_bytes(4, "little") + b)
            agent.close()
        threading.Thread(target=serve, daemon=True).start()
        fd = os.dup(app.fileno())
        app.close()
        violet._agent_open = lambda: fd

    def tearDown(self):
        violet._agent_open = self.real

    def setUp(self):
        self.real = violet._agent_open

    def test_text_and_status(self):
        heard = []
        self.agent([{"t": "status", "message": "Asking Codex"}, {"t": "done", "text": "Hello"}])
        self.assertEqual(violet.llm("hi", system="be brief", on_status=heard.append), "Hello")
        self.assertEqual(heard, ["Asking Codex"])
        self.assertEqual(self.seen["header"], {"prompt": "hi", "system": "be brief", "images": []})

    def test_schema_answers_json_and_images_follow(self):
        schema = {"type": "object", "properties": {"kcal": {"type": "number"}}}
        self.agent([{"t": "done", "text": "{\"kcal\": 210}", "json": {"kcal": 210}}])
        jpeg = b"\xff\xd8\xff\xe0rest"
        got = violet.llm("eggs", images=[jpeg, (2, 1, bytes(6))], schema=schema)
        self.assertEqual(got, {"kcal": 210})
        self.assertEqual(self.seen["header"]["images"], [{"type": "jpeg", "width": 0, "height": 0, "bytes": 8},
                                                         {"type": "rgb", "width": 2, "height": 1, "bytes": 6}])
        self.assertEqual(self.seen["images"], [jpeg, bytes(6)])

    def test_errors(self):
        self.agent([{"t": "error", "code": "offline", "message": "not connected"}])
        with self.assertRaises(violet.AgentError) as e:
            violet.llm("hi")
        self.assertEqual(e.exception.code, "offline")
        with self.assertRaises(ValueError):
            violet.llm("hi", images=[b"GIF89a"])
        violet._agent_open = self.real
        with self.assertRaises(violet.AgentError) as e:
            violet.llm("hi")
        self.assertEqual(e.exception.code, "unavailable", "the fake screen has no Agent")


if __name__ == "__main__":
    unittest.main()
