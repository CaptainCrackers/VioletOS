"""The studio module, the way ./build ships it, and the Inkling linter that moves apps onto it (make test-unit).

Apps run against violet's fake screen in a child Python; the tests read what they drew and what they kept."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
W = 720


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


COUNTER = textwrap.dedent('''\
    import violet
    from studio import ui, Journal

    store = Journal("counter", {"n": 0})

    def add():
        store.data["n"] += 1
        store.save()

    def reset():
        store.data["n"] = 0
        store.save()

    def view(s):
        return ui.Column(
            ui.Card(ui.Label("Count", muted=True), ui.BigNumber(f"Count {s['n']}")),
            ui.Button("+1", on_tap=add, primary=True),
            ui.Button("Reset", on_tap=reset),
        )

    ui.run("Counter", store, view)
''')

TASKS = textwrap.dedent('''\
    import violet
    from studio import ui, Journal

    store = Journal("tasks", {"items": []})

    def add(text):
        store.data["items"].append(text)
        store.save()

    def view(s):
        return ui.Column(ui.TextField("New task", on_submit=add), [ui.Item(t) for t in s["items"]])

    ui.run("Tasks", store, view)
''')

TICKS = textwrap.dedent('''\
    import violet
    from studio import ui, Journal

    store = Journal("ticks", {"n": 0})

    def step():
        store.data["n"] += 1
        store.save()

    ui.run("Ticks", store, lambda s: ui.BigNumber(s["n"]), tick=step)
''')

# Taps: the round key sits at (360, 1080) when tiles share the foot with it; one tile spans the width at y 1260.
KEY, RESET = "360,1080", "360,1320"


class Studio(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def run_app(self, source, taps="", pylib=HERE):
        """Run source with taps; returns (pixel(x, y) -> 0xRRGGBB, the fake data folder)."""
        app = self.dir / "main.py"
        app.write_text(source)
        data = self.dir / "data"
        data.mkdir(exist_ok=True)
        screen = self.dir / "screen.ppm"
        screen.unlink(missing_ok=True)
        env = dict(os.environ, VIOLET_FAKE="1", VIOLET_FAKE_EVENTS=taps, VIOLET_FAKE_DATA=str(data),
                   VIOLET_FAKE_SCREEN=str(screen), PYTHONPATH=str(pylib), PYTHONDONTWRITEBYTECODE="1")
        r = subprocess.run([sys.executable, str(app)], cwd=self.dir, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        raw = screen.read_bytes().split(b"\n", 3)[3]

        def pixel(x, y):
            at = (y * W + x) * 3
            return int.from_bytes(raw[at:at + 3], "big")
        return pixel, data

    def kept(self, data, key):
        """What a Journal(key) holds, read the way it reads itself: the record with the higher seq."""
        records = [json.loads((data / f"{key[:10]}_{slot}").read_text()) for slot in "ab" if (data / f"{key[:10]}_{slot}").exists()]
        return max(records, key=lambda r: r["seq"])["data"]

    def test_the_house_look(self):
        pixel, _ = self.run_app(COUNTER)
        self.assertEqual(pixel(5, 5), 0xFFFFFF)            # a white page
        self.assertEqual(pixel(360, 1080), 0x000000)       # the round black key
        self.assertEqual(pixel(240, 1080), 0xFFFFFF)       # ...round, not a bar
        self.assertEqual(pixel(60, 1320), 0xF0F0F0)        # Reset: a grey tile under it
        self.assertEqual(pixel(360, 1589), 0xB3B3B3)       # the home bar
        self.assertEqual(pixel(60, 110), 0xFFFFFF)         # no "< Home" button on a phone with swipe home

    def test_acts_on_lift_and_keeps_data(self):
        _, data = self.run_app(COUNTER, ";".join([KEY] * 3))
        self.assertEqual(self.kept(data, "counter"), {"n": 3})

    def test_reset_asks_once(self):
        _, data = self.run_app(COUNTER, ";".join([KEY, KEY, RESET]))
        self.assertEqual(self.kept(data, "counter"), {"n": 2})
        _, data = self.run_app(COUNTER, ";".join([RESET, RESET]))   # kept from the run before: 2, then cleared
        self.assertEqual(self.kept(data, "counter"), {"n": 0})

    def test_review_cases(self):
        """Each Delete asks for itself; widgets built once survive; any callable works as on_submit; arrows."""
        probe = textwrap.dedent('''\
            import violet, studio
            from studio import ui, Journal
            items, n, got = ["a", "b", "c"], [0], []
            CONTROLS = ui.Row(ui.Button("Add", on_tap=lambda: n.__setitem__(0, n[0] + 1), primary=True),
                              ui.Button("Undo", on_tap=lambda: None))
            def view(s):
                return ui.Column([ui.Row(ui.Item(t), ui.Button("Delete", on_tap=lambda i=i: items.pop(i)))
                                  for i, t in enumerate(items)], ui.TextField("Add", on_submit=got.append), CONTROLS)
            run = studio._Runner("Rows", {}, view, None)
            def hits(label):
                run.draw()
                return [h for h in run.hits if h.label == label]
            dels = hits("Delete")
            run.fire(dels[0], None)                  # arms row a only
            run.fire(hits("Delete")[1], None)        # row b asks for itself: nothing deleted yet
            assert items == ["a", "b", "c"], items
            run.fire(hits("Delete")[1], None)
            assert items == ["a", "c"], items
            for _ in range(2):                       # module-level widgets: the key is there every draw
                assert hits("Add") and hits("Undo"), [h.label for h in run.hits]
                run.fire([h for h in run.hits if h.round][0], None)
            assert n[0] == 2, n
            studio._call(got.append, "x")            # a builtin as on_submit
            assert got == ["x"], got
            assert studio.plain("Next \u2192") == "Next \u203a"
        ''')
        app = self.dir / "probe.py"
        app.write_text(probe)
        env = dict(os.environ, VIOLET_FAKE="1", VIOLET_FAKE_EVENTS="", VIOLET_FAKE_DATA=str(self.dir),
                   PYTHONPATH=str(HERE), PYTHONDONTWRITEBYTECODE="1")
        r = subprocess.run([sys.executable, str(app)], cwd=self.dir, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_typing(self):
        # the field, then H (shifted), i, and Done on the keyboard
        _, data = self.run_app(TASKS, "360,246;424,636;520,500;590,911")
        self.assertEqual(self.kept(data, "tasks"), {"items": ["Hi"]})

    def test_tick_may_be_a_function(self):
        _, data = self.run_app(TICKS)
        self.assertGreaterEqual(self.kept(data, "ticks")["n"], 1)

    def test_built_app_carries_studio_for_old_phones(self):
        build = load("agent_build", ROOT / "tools/agent_build.py")
        built = build.with_studio("#!/bin/python3\n" + COUNTER)
        self.assertEqual(len(built.splitlines()), len(COUNTER.splitlines()) + 2)  # one loader line
        self.assertEqual(build.with_studio("import violet\n"), "import violet\n")
        # however the app imports studio, the loader runs first (a docstring or future import keeps its place)
        for src in ("def main():\n    from studio import ui\n    return ui\nmain()\n",
                    "import violet, studio\nstudio.ui\n",
                    "try:\n    from studio import ui\nexcept ImportError:\n    ui = None\nassert ui\n",
                    '"""Doc # not a comment."""\nfrom __future__ import annotations  # c\nfrom studio import ui\nassert ui\n',
                    "@staticmethod\ndef f(): pass\nfrom studio import ui\n"):
            out = build.with_studio(src)
            self.assertIn("_vs.modules['studio']", out)
            compile(out, "main.py", "exec")
            if "__future__" in src:
                self.assertEqual(len(out.splitlines()), len(src.splitlines()))
        # A phone imaged before 2 December: violet without ui or Journal, and no studio beside it.
        old = self.dir / "oldlib"
        old.mkdir()
        (old / "violet.py").write_text(
            f"exec(compile(open({str(HERE / 'violet.py')!r}).read(), 'violet.py', 'exec'))\n"
            "del ui, Journal, _UI\n")
        pixel, data = self.run_app(built, ";".join([KEY] * 2), pylib=old)
        self.assertEqual(self.kept(data, "counter"), {"n": 2})
        self.assertEqual(pixel(30, 120), 0xF0F0F0)        # no swipe home there: a way out at the top left

    def test_first_screen_png(self):
        build = load("agent_build", ROOT / "tools/agent_build.py")
        app = self.dir / "main.py"
        app.write_text(COUNTER)
        env = dict(os.environ, VIOLET_FAKE="1", PYTHONPATH=str(HERE), PYTHONDONTWRITEBYTECODE="1")
        build.HOST_PYTHON = sys.executable
        png = build.first_screen(app, self.dir / "first", env, self.dir / "counter.png")
        self.assertIsNotNone(png)
        self.assertTrue(png.read_bytes().startswith(b"\x89PNG"))


class Linter(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(ROOT / "companion/mac"))
        from violet_builder.linter import lint_and_fix_python
        self.lint = lint_and_fix_python

    def test_old_ui_moves_to_studio(self):
        code, _, err = self.lint("import violet\nfrom violet import ui, Journal, ACCENT, Screen\nui.run('A', {}, None)\n", [])
        self.assertIsNone(err)
        self.assertIn("from violet import Screen\n", code)
        self.assertIn("from studio import ui, Journal, ACCENT\n", code)

    def test_missing_imports_never_need_violet_ui(self):
        code, _, err = self.lint("store = Journal('x', {})\nui.run('T', store, lambda s: None)\n", [])
        self.assertIsNone(err)
        self.assertIn("from studio import ui, Journal", code)
        self.assertNotIn("from violet import ui", code)

    def test_direct_drawing_is_left_alone(self):
        code, _, _ = self.lint("import violet\ns = violet.Screen()\ns.show()\n", [])
        self.assertNotIn("studio", code)


if __name__ == "__main__":
    unittest.main()
