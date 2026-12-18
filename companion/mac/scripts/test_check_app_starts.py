#!/usr/bin/env python3
"""check_app_starts.py tells an app that starts from one that ends at launch, and keeps the run to itself."""
import os
import pathlib
import plistlib
import tempfile
import unittest

import check_app_starts


def app(folder: pathlib.Path, script: str) -> pathlib.Path:
    bundle = folder / "Violet Agent.app"
    (bundle / "Contents/MacOS").mkdir(parents=True)
    with open(bundle / "Contents/Info.plist", "wb") as fh:
        plistlib.dump({"CFBundleExecutable": "Violet Agent"}, fh)
    binary = bundle / "Contents/MacOS/Violet Agent"
    binary.write_text("#!/bin/sh\n" + script)
    binary.chmod(0o755)
    return bundle


class CheckAppStarts(unittest.TestCase):
    def run_app(self, script: str, timeout: float = 20):
        with tempfile.TemporaryDirectory() as tmp:
            return check_app_starts.check(app(pathlib.Path(tmp), script), timeout=timeout)

    def test_an_app_that_starts(self):
        self.assertIsNone(self.run_app('[ "$1" = --app-icon ] && mkdir -p "$2" && : > "$2/agent-16.png"\n'))

    def test_an_app_that_ends_at_launch(self):
        # as the launch crash did: EXC_BREAKPOINT, which a shell reports as 133 and Python as signal 5
        self.assertIn("signal 5", self.run_app("kill -TRAP $$\n"))
        self.assertIn("status 1", self.run_app("echo dyld: Library not loaded; exit 1\n"))

    def test_an_app_that_quits_early_or_never(self):
        self.assertIn("without writing its icon", self.run_app("exit 0\n"))
        self.assertIn("still running", self.run_app("exec sleep 30\n", timeout=1))

    def test_the_run_is_a_profile_of_its_own(self):
        with tempfile.TemporaryDirectory() as tmp:
            seen = pathlib.Path(tmp) / "seen"
            script = (f'echo "$VIOLET_AGENT_PROFILE|$VIOLET_AGENT_SUPPORT_DIR|$VIOLET_AGENT_CODEX_HOME" > "{seen}"\n'
                      'mkdir -p "$2" && : > "$2/agent-16.png"\n')
            self.assertIsNone(check_app_starts.check(app(pathlib.Path(tmp), script)))
            profile, support, codex = seen.read_text().strip().split("|")
        self.assertEqual(profile, check_app_starts.PROFILE)
        home = str(pathlib.Path.home() / "Library")
        for place in (support, codex):
            self.assertTrue(place and not place.startswith(home), place)

    def test_no_app(self):
        self.assertIn("Info.plist", check_app_starts.check(pathlib.Path(os.devnull) / "nothing.app"))


if __name__ == "__main__":
    unittest.main()
