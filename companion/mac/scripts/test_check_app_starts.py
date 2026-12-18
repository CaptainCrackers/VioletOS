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
    def setUp(self):
        # the folder each run makes, so a test can see that it went (other checks may run beside this one)
        self.made = []
        real = tempfile.mkdtemp

        def mkdtemp(*args, **kwargs):
            self.made.append(pathlib.Path(real(*args, **kwargs)))
            return str(self.made[-1])

        check_app_starts.tempfile = type("T", (), {"mkdtemp": staticmethod(mkdtemp)})
        self.addCleanup(setattr, check_app_starts, "tempfile", tempfile)

    def run_app(self, script: str, timeout: float = 20):
        with tempfile.TemporaryDirectory() as tmp:
            return check_app_starts.check(app(pathlib.Path(tmp), script), timeout=timeout)

    def test_an_app_that_starts(self):
        self.assertIsNone(self.run_app('[ "$1" = --app-icon ] && mkdir -p "$2" && : > "$2/agent-16.png"\n'))

    def test_an_app_named_from_where_the_build_stands(self):
        # build_dev_preview_app.sh --out-dir build/preview: the app's path is relative, and the check runs it elsewhere
        with tempfile.TemporaryDirectory() as tmp:
            bundle = app(pathlib.Path(tmp), 'mkdir -p "$2" && : > "$2/agent-16.png"\n')
            here = os.getcwd()
            os.chdir(tmp)
            try:
                self.assertIsNone(check_app_starts.check(pathlib.Path(bundle.name), timeout=20))
            finally:
                os.chdir(here)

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

    def test_files_still_arriving_when_the_app_quits(self):
        # as the assembled app did: something it started is still copying into the support folder when it
        # quits, so emptying that folder met "Directory not empty". The launch passed, and so does the check.
        script = ('mkdir -p "$2" "$VIOLET_AGENT_SUPPORT_DIR/.os-workspace-staging-1" && : > "$2/agent-16.png"\n'
                  '( i=0; while [ $i -lt 150 ]; do : > "$VIOLET_AGENT_SUPPORT_DIR/.os-workspace-staging-1/$i"; '
                  'i=$((i+1)); sleep 0.005; done ) &\n')
        self.assertIsNone(self.run_app(script))
        self.assertTrue(self.made and not any(folder.exists() for folder in self.made))

    def test_a_copy_that_never_ends_is_ended(self):
        # what the app left running is ended after a wait, and the folder still goes
        script = ('mkdir -p "$2" "$VIOLET_AGENT_SUPPORT_DIR" && : > "$2/agent-16.png"\n'
                  '( trap "" TERM; while :; do : > "$VIOLET_AGENT_SUPPORT_DIR/$RANDOM"; done ) &\n')
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(check_app_starts.check(app(pathlib.Path(tmp), script), timeout=20, settle=0.5))
        self.assertTrue(self.made and not any(folder.exists() for folder in self.made))

    def test_a_crash_still_fails_when_files_are_arriving(self):
        script = ('mkdir -p "$VIOLET_AGENT_SUPPORT_DIR"\n'
                  '( i=0; while [ $i -lt 100 ]; do : > "$VIOLET_AGENT_SUPPORT_DIR/$i"; i=$((i+1)); done ) &\n'
                  'echo boom; exit 3\n')
        self.assertIn("status 3", self.run_app(script))
        self.assertIn("boom", self.run_app(script))

    def test_cleanup_alone_never_fails_the_check(self):
        real = check_app_starts._remove
        check_app_starts._remove = lambda folder, tries=20: False
        try:
            self.assertIsNone(self.run_app('mkdir -p "$2" && : > "$2/agent-16.png"\n'))
        finally:
            check_app_starts._remove = real
            for left in self.made:
                real(left)

    def test_no_app(self):
        self.assertIn("Info.plist", check_app_starts.check(pathlib.Path(os.devnull) / "nothing.app"))


if __name__ == "__main__":
    unittest.main()
