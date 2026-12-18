#!/usr/bin/env python3
"""The unit-test runner's own rules for the test_*.py files it finds (tools/run_unit_tests.py):
a file that exits 0 having run no test fails, a file whose every test skipped itself is named
in the summary line, and the files that took longest last time start first."""
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_unit_tests as runner  # noqa: E402

CASE = "import unittest\nclass T(unittest.TestCase):\n    def test_one(self):\n        self.assertTrue(True)\n"
MAIN = 'if __name__ == "__main__":\n    unittest.main()\n'


class RunnerRules(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        runner.ALL_SKIPPED.clear()
        self.addCleanup(runner.ALL_SKIPPED.clear)

    def run_file(self, source):
        """Run `source` as the runner runs a discovered test file (an absolute path stands in for a repository one)."""
        path = Path(self.tmp.name) / "test_scratch.py"
        path.write_text(source)
        return runner.run_python_test(sys.executable, str(path))

    def test_a_file_that_runs_its_tests_passes(self):
        self.assertTrue(self.run_file(CASE + MAIN)[0])
        # A script that checks things itself and prints its result (tools/test_open_contain.py).
        self.assertTrue(self.run_file('assert 1 + 1 == 2\nprint("sums: ok")\n')[0])

    def test_a_file_that_exits_0_having_run_no_test_fails(self):
        escapes = {
            "tests never called": CASE,
            "a __main__ block that calls nothing": CASE + 'if __name__ == "__main__":\n    pass\n',
            "unittest.main() with no test": "import unittest\nclass T(unittest.TestCase):\n    pass\n" + MAIN,
            "an empty file": "",
            "only a docstring": '"""Tests to come."""\n',
            "test functions never called": 'def test_one():\n    assert True\nif __name__ == "__main__":\n    pass\n',
            # However the class is written, and whatever else the file prints.
            "unittest.main() with no test, TestCase under another name": "from unittest import TestCase as Base, main\nclass T(Base):\n    pass\nmain()\n",
            "unittest.main() with no test, the bases on their own lines": "import unittest\nclass T(\n    unittest.TestCase,\n):\n    pass\n" + MAIN,
            "unittest.main() with no class at all": "import unittest\n" + MAIN,
            "a class inside an `if`, never run, and a print": "import unittest\nif True:\n    class T(unittest.TestCase):\n        def test_one(self):\n            pass\nprint('loaded')\n",
            "inherited tests, the bases on their own lines, never run, and a print": "import unittest\nimport json\nif json:\n    class T(\n        dict,\n        unittest.TestCase,\n    ):\n        pass\nprint('loaded')\n",
            "a base class under another name, never run, and a print": "import unittest\nBase = unittest.TestCase\nclass T(Base):\n    def test_one(self):\n        pass\nprint('loaded')\n",
        }
        for what, source in escapes.items():
            with self.subTest(what):
                ok, out = self.run_file(source)
                self.assertFalse(ok, out)
                # Python 3.12 and later fail such a file themselves ("NO TESTS RAN", exit 5); before that the runner does, naming the file.
                self.assertTrue("test_scratch.py" in out or "NO TESTS RAN" in out, out)

    def test_a_test_defined_below_unittest_main_fails_the_file(self):
        # unittest.main() exits before the second class exists: "Ran 1 test ... OK" while two are written.
        late_class = CASE + MAIN + "\n\nclass Late(unittest.TestCase):\n    def test_two(self):\n        self.assertTrue(False)\n"
        late_method = CASE + MAIN + "\n\nclass Late(Base):\n    def test_two(self):\n        pass\n"
        for what, source in (("a class", late_class), ("a method on some base", late_method)):
            with self.subTest(what):
                ok, out = self.run_file(source)
                self.assertFalse(ok, out)
                self.assertIn("test_scratch.py defines tests after unittest.main(); they never run", out)
                self.assertIn("Ran 1 test", out)
        moved = late_class.replace(MAIN, "") + MAIN
        ok, out = self.run_file(moved)
        self.assertFalse(ok)  # now it runs, and fails as written
        self.assertIn("Ran 2 tests", out)
        self.assertIn("FAILED (failures=1)", out)
        # Not tests: helpers below the block, an indented check for __main__, and a block that is not the last.
        for source in (CASE + MAIN + "\n\ndef helper():\n    return 1\n",
                       CASE.replace("        self.assertTrue(True)\n", '        if __name__ == "__main__":\n            pass\n') + MAIN,
                       'if __name__ == "__main__":\n    import sys\n' + CASE + MAIN):
            self.assertIsNone(runner.python_test_guard(source, "Ran 1 test in 0.001s\n\nOK\n"), source)

    def test_unittest_saying_it_ran_nothing_fails(self):
        for out in ("Ran 0 tests in 0.000s\n\nOK\n", "Ran 0 tests in 0.000s\n\nNO TESTS RAN\n", ""):
            self.assertIsNotNone(runner.python_test_guard(CASE + MAIN, out), out)
        self.assertIsNone(runner.python_test_guard(CASE + MAIN, "Ran 1 test in 0.001s\n\nOK\n"))

    def test_a_failing_file_still_fails_with_its_own_output(self):
        ok, out = self.run_file(CASE.replace("assertTrue(True)", "assertTrue(False)") + MAIN)
        self.assertFalse(ok)
        self.assertIn("FAILED (failures=1)", out)

    def test_a_file_whose_every_test_skipped_passes_and_is_named_in_the_summary(self):
        skip = '    @unittest.skip("needs a package")\n    def test_two(self):\n        pass\n'
        self.assertTrue(self.run_file(CASE + skip + MAIN)[0])  # one of two skipped: an ordinary pass
        self.assertEqual(runner.ALL_SKIPPED, [])
        self.assertEqual(runner.all_skipped_clause(), "")
        ok, _ = self.run_file('import unittest\n@unittest.skip("needs a package")\n' + CASE.split("\n", 1)[1] + skip + MAIN)
        self.assertTrue(ok)
        self.assertEqual([Path(path).name for path in runner.ALL_SKIPPED], ["test_scratch.py"])
        self.assertRegex(runner.all_skipped_clause(), r"^, 1 ran no test \(all skipped: .*test_scratch\.py\)$")

    def test_a_class_or_module_that_skips_itself_passes_and_is_named_in_the_summary(self):
        # unittest then reports "Ran 0 tests" and "OK (skipped=1)": a skip, not a file with no test.
        in_class = "import unittest\nclass T(unittest.TestCase):\n    @classmethod\n    def setUpClass(cls):\n        raise unittest.SkipTest('needs macOS')\n    def test_one(self):\n        pass\n"
        in_module = "def setUpModule():\n    raise unittest.SkipTest('needs macOS')\n" + CASE
        for source in (in_class + MAIN, in_module + MAIN):
            runner.ALL_SKIPPED.clear()
            ok, out = self.run_file(source)
            self.assertTrue(ok, out)
            self.assertIn("Ran 0 tests", out)
            self.assertEqual(len(runner.ALL_SKIPPED), 1, out)

    def test_saved_run_times_survive_a_bad_file_and_are_merged(self):
        saved = Path(self.tmp.name) / "build" / "durations.json"
        was, runner.DURATIONS = runner.DURATIONS, saved
        self.addCleanup(setattr, runner, "DURATIONS", was)
        self.assertEqual(runner.last_durations(), {})  # no file yet
        runner.save_durations({"py:a": (True, 2.345, ""), "py:b": (False, 0.5, "")})
        runner.save_durations({"py:a": (True, 4.0, "")})
        self.assertEqual(runner.last_durations(), {"py:a": 4.0, "py:b": 0.5})
        self.assertEqual([path.name for path in saved.parent.iterdir()], ["durations.json"])  # no temporary file left
        mine = str(Path(__file__).resolve())
        for bad in ('{"py:a": "slow", "py:b": null, "py:c": NaN, "py:d": -3, "py:e": 2}', "[1, 2]", '"text"', "7", '{"py:a": 1'):
            saved.write_text(bad)
            took = runner.last_durations()
            self.assertEqual(took, {"py:e": 2} if bad.startswith('{"py:a": "slow"') else {}, bad)
            for name in "abcde":
                self.assertIn(runner.python_test_priority(name, mine, took), range(1, 11), bad)
        saved.unlink()
        saved.mkdir()  # cannot be written: the run goes on
        said = io.StringIO()
        with contextlib.redirect_stderr(said):
            runner.save_durations({"py:a": (True, 1.0, "")})
        self.assertIn("run times not saved", said.getvalue())
        self.assertEqual(runner.last_durations(), {})
        self.assertEqual([path.name for path in saved.parent.iterdir()], ["durations.json"])

    def test_the_tests_that_took_longest_start_first(self):
        mine = str(Path(__file__).resolve())
        took = {"py:slow": 12.4, "py:medium": 3.9, "py:quick": 0.4}
        self.assertEqual([runner.python_test_priority(name, mine, took) for name in ("slow", "medium", "quick")], [1, 7, 10])
        # Not yet timed: by size, about a second per 10 KB.
        big = Path(self.tmp.name) / "test_big.py"
        big.write_text("#" * 45_000)
        self.assertEqual(runner.python_test_priority("big", str(big), took), 6)
        self.assertEqual(runner.python_test_priority("new", mine, took), 10 - Path(mine).stat().st_size // 10_000)
        order = []
        dag = runner.DAGRunner(1)
        for name in ("quick", "slow", "medium"):
            dag.add(name, lambda name=name: order.append(name), priority=runner.python_test_priority(name, mine, took))
        dag.run()
        self.assertEqual(order, ["slow", "medium", "quick"])


if __name__ == "__main__":
    unittest.main()
