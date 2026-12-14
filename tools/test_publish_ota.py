"""Tests for tools/publish_ota.py.

    python3 tools/test_publish_ota.py

Nothing here reaches the network, the release bucket or this repository's own
git: packaging, the upload and the HTTPS check are replaced, and git is either
a fake or a temporary repository with a local bare remote.
"""
import contextlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "image/packages"))
import publish_ota  # noqa: E402
import sign  # noqa: E402

# Kept so a mock can copy its shape while Publish replaces the name in publish_ota.
REAL_GIT = publish_ota.ReleaseGit
IMAGE = "a" * 40  # the commit the test image embeds
OTHER = "b" * 40
NOT_TAGGED = "RELEASE NOT TAGGED: "
INTERRUPTED = "KeyboardInterrupt came out of main()"


def cpio_entry(name, data):
    """One newc cpio entry, laid out as tools/build_initfs.py entry() lays it out."""
    name = name.encode() + b"\0"
    fields = [0, 0o100444, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name), 0]
    blob = b"070701" + b"".join(b"%08x" % f for f in fields) + name
    blob += bytes(-len(blob) % 4) + data
    return blob + bytes(-len(blob) % 4)


def initfs(commit=None, text=None):
    """An initfs archive; with a commit, it holds etc/violet-commit as the build writes it."""
    files = [("etc/hosts", b"127.0.0.1 localhost\n")]
    if commit is not None or text is not None:
        files.append(("etc/violet-commit", text if text is not None else f"{commit}\n".encode()))
    files.append(("etc/zz", b"x" * 7))
    return b"".join(cpio_entry(n, d) for n, d in files) + cpio_entry("TRAILER!!!", b"")


def vgz1(archive):
    """The compressed form a handset boot image carries: "VGZ1", the gzip length, the gzip."""
    pack = zlib.compressobj(9, zlib.DEFLATED, 31)
    packed = pack.compress(archive) + pack.flush()
    return b"VGZ1" + struct.pack("<I", len(packed)) + packed


def boot_image(commit=None):
    return bytes(4096) + vgz1(initfs(commit))


def not_tagged_lines(stderr):
    return [line for line in stderr.splitlines() if line.startswith(NOT_TAGGED)]


def by_hand(stderr):
    """The command of the one RELEASE NOT TAGGED line."""
    (line,) = not_tagged_lines(stderr)
    return line.split("To tag it by hand: ", 1)[1]


class FakeGit:
    """Stands in for publish_ota.ReleaseGit. What it changes goes to the shared log; it refuses what git refuses."""

    remote = "origin"

    def __init__(self, log, *, commits=(IMAGE,), local=None, origin=None, pushed=True, fail=None):
        self.log = log
        self.commits = set(commits)
        self.local = dict(local or {})
        self.origin = dict(origin or {})
        self.pushed = pushed
        self.fail = dict(fail or {})
        self.messages = {}

    def _step(self, name):
        if name in self.fail:
            raise self.fail[name]

    def has_commit(self, commit):
        self._step("has-commit")
        return commit in self.commits

    def local_tag_commit(self, name):
        self._step("local-tag")
        return self.local.get(name)

    def remote_tag_commit(self, name):
        self._step("ls-remote")
        return self.origin.get(name)

    def on_remote(self, commit):
        self._step("on-remote")
        return self.pushed

    def create_tag(self, name, commit, message):
        self._step("tag")
        if name in self.local:
            raise RuntimeError(f"git tag failed: fatal: tag '{name}' already exists")
        self.local[name] = commit
        self.messages[name] = message
        self.log.append(("tag", name, commit))

    def push_tag(self, name):
        self._step("push")
        if self.origin.get(name, self.local[name]) != self.local[name]:
            raise RuntimeError("git push failed: ! [rejected] (already exists)")
        self.origin[name] = self.local[name]
        self.log.append(("push", name))


class Names(unittest.TestCase):
    def test_channel_decides_the_bucket_keys(self):
        self.assertEqual(publish_ota.r2_object_keys("fogona", "prod", 20),
                         ("os/fogona/fogona-v20.vota", "os/fogona/feed.json"))
        self.assertEqual(publish_ota.r2_object_keys("fogona", "rc", 20),
                         ("os/fogona/rc/fogona-v20.vota", "os/fogona/rc/feed.json"))
        self.assertEqual(publish_ota.r2_object_keys("moto", "test", 3),
                         ("ota-test/moto-v3.vota", "ota-test/feed.json"))
        with self.assertRaises(ValueError):
            publish_ota.channel_prefix("fogona", "beta")

    def test_tag_names(self):
        # Production fogona keeps the name of the existing os-v9..os-v17 tags.
        self.assertEqual(publish_ota.release_tag_name("fogona", "prod", 20), "os-v20")
        self.assertEqual(publish_ota.release_tag_name("fogona", "rc", 20), "os-rc-v20")
        self.assertEqual(publish_ota.release_tag_name("moto", "prod", 20), "os-moto-v20")
        self.assertEqual(publish_ota.release_tag_name("moto", "rc", 20), "os-moto-rc-v20")
        self.assertIsNone(publish_ota.release_tag_name("fogona", "test", 20))

    def test_only_fogona_production_tags_look_like_a_previous_release(self):
        # tools/whats_new.py scopes the next release's notes from the highest `os-v*` tag.
        for board in ("fogona", "moto", "qemu"):
            for channel in ("prod", "rc"):
                name = publish_ota.release_tag_name(board, channel, 20)
                self.assertEqual(name.startswith("os-v"), (board, channel) == ("fogona", "prod"), name)


class ImageCommit(unittest.TestCase):
    def test_commit_is_read_from_the_compressed_initfs_of_a_boot_image(self):
        image = b"ANDROID!" + bytes(4088) + b"kernel" * 100 + bytes(8) + vgz1(initfs(IMAGE)) + bytes(123)
        self.assertEqual(publish_ota.image_commit(image), IMAGE)

    def test_commit_is_read_from_an_uncompressed_initfs(self):
        self.assertEqual(publish_ota.image_commit(bytes(512) + initfs(OTHER) + bytes(77)), OTHER)

    def test_other_compressed_blobs_and_stray_magic_are_passed_over(self):
        decoy = vgz1(cpio_entry("lib/python", b"VGZ1 is also how the Python package is packed"))
        image = b"VGZ1" + decoy + b"VGZ1\x10\0\0\0\x1f\x8bnot gzip at all" + vgz1(initfs(IMAGE))
        self.assertEqual(publish_ota.image_commit(image), IMAGE)

    def test_image_without_the_file_has_no_commit(self):
        for image in (b"image", bytes(4096), vgz1(initfs()), initfs(), b"etc/violet-commit\0" + IMAGE.encode()):
            self.assertIsNone(publish_ota.image_commit(image))

    def test_file_that_does_not_hold_a_commit_is_not_one(self):
        for text in (b"", b"unknown\n", IMAGE[:39].encode() + b"\n", IMAGE.upper().encode() + b"\n"):
            self.assertIsNone(publish_ota.image_commit(vgz1(initfs(text=text))), text)

    def test_entry_layout_is_the_one_the_build_writes(self):
        # Guards the copy of entry() above against tools/build_initfs.py changing its layout.
        source = (ROOT / "tools/build_initfs.py").read_text()
        self.assertIn('head = b"070701" + b"".join(b"%08x" % f for f in fields)', source)
        self.assertIn("fields = [0, mode, 0, 0, 1, mtime, len(data), 0, 0, 0, 0, len(name), 0]", source)
        self.assertIn('files["etc/violet-commit"] = (f"{base_commit}\\n".encode(), 0o100444)', source)
        self.assertIn('blob = b"VGZ1" + struct.pack("<I", len(packed)) + packed', source)

    def test_read_from_a_file_or_a_directory_of_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "a.bin").write_bytes(b"nothing here")
            (tmp / "initfs.cpio").write_bytes(initfs(IMAGE))
            self.assertEqual(publish_ota.read_image_commit(tmp / "initfs.cpio"), IMAGE)
            self.assertEqual(publish_ota.read_image_commit(tmp), IMAGE)
            self.assertIsNone(publish_ota.read_image_commit(tmp / "a.bin"))


class GitReason(unittest.TestCase):
    def test_the_cause_is_kept_not_the_last_line(self):
        stderr = (
            "fatal: '/x/missing.git' does not appear to be a git repository\n"
            "fatal: Could not read from remote repository.\n\n"
            "Please make sure you have the correct access rights\nand the repository exists.\n"
        )
        reason = publish_ota._git_reason(stderr)
        self.assertEqual(reason, "fatal: '/x/missing.git' does not appear to be a git repository; "
                                 "fatal: Could not read from remote repository.")

    def test_trimmed_to_a_few_lines_on_one_line(self):
        reason = publish_ota._git_reason("\n".join(f"error: line {n}" for n in range(9)) + "\nhint: try again\n")
        self.assertEqual(reason, "error: line 0; error: line 1; error: line 2")
        self.assertEqual(publish_ota._git_reason("something odd\nhint: a hint\n"), "something odd")
        self.assertEqual(publish_ota._git_reason(""), "")


class GitCalls(unittest.TestCase):
    """How ReleaseGit runs git: the release is already out, so git may neither wait for typing nor for ever."""

    def test_git_is_run_without_a_prompt_or_stdin_and_with_a_time_limit(self):
        answer = subprocess.CompletedProcess([], 0, "", "")
        with mock.patch("publish_ota.subprocess.run", return_value=answer) as run:
            publish_ota.ReleaseGit(Path("/somewhere")).push_tag("os-v20")
        (command,), how = run.call_args
        # Exactly the one tag ref: no force, no branch, and no other tag that push.followTags would add.
        self.assertEqual(command, ["git", "push", "--no-follow-tags", "origin", "refs/tags/os-v20"])
        self.assertEqual(how["env"]["GIT_TERMINAL_PROMPT"], "0")
        self.assertEqual(how["env"]["PATH"], os.environ["PATH"])
        self.assertEqual(how["stdin"], subprocess.DEVNULL)
        self.assertTrue(0 < how["timeout"] <= 120)

    def test_git_that_gives_no_answer_is_a_failure_that_says_so(self):
        late = subprocess.TimeoutExpired(["git", "ls-remote"], 120)
        with mock.patch("publish_ota.subprocess.run", side_effect=late):
            with self.assertRaisesRegex(RuntimeError, r"^git ls-remote gave no answer in 120 s$"):
                publish_ota.ReleaseGit(Path("/somewhere")).remote_tag_commit("os-v20")


class Publish(unittest.TestCase):
    """main() with packaging, the upload and the HTTPS check replaced, and a fake git."""

    BUNDLE, FEED = "os/fogona/fogona-v20.vota", "os/fogona/feed.json"
    URL = "https://downloads.tellviolet.com/"
    SHIPPED = [("put", BUNDLE), ("put", FEED), ("verify", URL + BUNDLE), ("verify", URL + FEED)]

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.build = Path(tmp.name)
        (self.build / "boot.img").write_bytes(boot_image(IMAGE))
        (self.build / "package-keys.json").write_text("{}")
        self.broken = {}  # (kind, key or URL) -> what that upload or check raises
        self.log = []
        self.key_id = sign.RELEASE_KEY_ID
        real_git_calls = []

        def run(cmd, **_):
            # ota_bundle.py writes the bundle; ota_feed.py verify only has to succeed.
            if "-o" in cmd:
                Path(cmd[cmd.index("-o") + 1]).write_bytes(b"\0" * 1024)
            return subprocess.CompletedProcess(cmd, 0)

        def step(kind, what):
            if (kind, what) in self.broken:
                raise self.broken[kind, what]
            self.log.append((kind, what))

        def no_real_git(*args, **_kwargs):
            # A test that forgets to pass a fake must not tag this repository and push to its origin.
            real_git_calls.append(args)
            raise AssertionError("main() reached the real ReleaseGit")

        for target, fake in (
            ("ReleaseGit", no_real_git),
            ("subprocess.run", run),
            ("ota_bundle.fields", lambda _sector: (self.key_id, 20, b"", 0, 512, b"")),
            ("ota_feed.build_feed", lambda data, url, board=None: {"url": url}),
            ("_find_cf_cmd", lambda _cwd: (["cf"], None)),
            ("_r2_put", lambda _cmd, _cwd, _bucket, key, _path, _type: step("put", key)),
            ("_verify_http", lambda url, expected_size=None: step("verify", url)),
        ):
            patch = mock.patch(f"publish_ota.{target}", fake)
            patch.start()
            self.addCleanup(patch.stop)
        self.addCleanup(lambda: self.assertEqual(real_git_calls, [], "main() reached the real ReleaseGit"))

    def run_main(self, *extra, git=None, channel="prod"):
        """Returns (exit status or SystemExit message, parsed summary or None, stderr)."""
        self.git = git if git is not None else FakeGit(self.log)
        out, err = io.StringIO(), io.StringIO()
        argv = ["--channel", channel, "--build", str(self.build), "--version", "20", *extra]
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                code = publish_ota.main(argv, git=self.git)
            except SystemExit as stop:
                code = stop.code
            except KeyboardInterrupt:
                # unittest would take this for Ctrl-C and abandon the run without naming the test.
                code = INTERRUPTED
        summary = json.loads(out.getvalue()) if out.getvalue() else None
        return code, summary, err.getvalue()

    def publish(self, **git):
        return self.run_main("--publish", "--confirm-prod", git=FakeGit(self.log, **git))

    def assert_published_untagged(self, code, summary, err, *, wrote=()):
        """The publish went through and says so; the tag did not, and exactly one line says that."""
        self.assertEqual(code, 0)
        self.assertTrue(summary["published"])
        self.assertIs(summary["tagged"], False)
        self.assertEqual(self.log, self.SHIPPED + list(wrote))
        self.assertEqual(len(not_tagged_lines(err)), 1, err)

    # What a publish tags, and when.

    def test_publish_tags_the_image_commit_after_the_last_check(self):
        code, summary, err = self.publish()
        self.assertEqual(code, 0)
        self.assertEqual(self.log, self.SHIPPED + [("tag", "os-v20", IMAGE), ("push", "os-v20")])
        self.assertEqual((summary["published"], summary["image_commit"], summary["tag"], summary["tagged"]),
                         (True, IMAGE, "os-v20", True))
        self.assertEqual(self.git.messages["os-v20"],
                         f"VioletOS fogona prod v20: board fogona, channel prod, version 20, image commit {IMAGE}")
        self.assertIn(f"Release tagged: os-v20 names commit {IMAGE} on origin.", err)
        self.assertEqual(not_tagged_lines(err), [])

    def test_rc_publish_uses_the_rc_tag_and_prefix(self):
        code, summary, _ = self.run_main("--publish", channel="rc")
        self.assertEqual(code, 0)
        self.assertEqual(self.log[0], ("put", "os/fogona/rc/fogona-v20.vota"))
        self.assertEqual(self.log[4:], [("tag", "os-rc-v20", IMAGE), ("push", "os-rc-v20")])
        self.assertEqual((summary["tag"], summary["tagged"]), ("os-rc-v20", True))

    def test_test_channel_publish_is_not_tagged_and_does_not_say_so(self):
        git = mock.Mock(spec=REAL_GIT)
        code, summary, err = self.run_main("--publish", git=git, channel="test")
        self.assertEqual(code, 0)
        self.assertEqual(git.mock_calls, [])
        self.assertEqual(len(self.log), 4)
        self.assertEqual((summary["published"], summary["image_commit"], summary["tag"], summary["tagged"]),
                         (True, IMAGE, None, False))
        self.assertEqual(err, "")

    def test_dry_run_touches_neither_git_nor_the_bucket_and_names_the_tag(self):
        # Without a git of its own (None), main() must not make the real one either: setUp checks.
        for git in (mock.Mock(spec=REAL_GIT), None):
            with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
                code = publish_ota.main(["--channel", "rc", "--build", str(self.build), "--version", "20"], git=git)
            summary = json.loads(out.getvalue())
            self.assertEqual(code, 0)
            self.assertEqual(self.log, [])
            if git is not None:
                self.assertEqual(git.mock_calls, [])
            self.assertEqual((summary["published"], summary["image_commit"], summary["tag"], summary["tagged"]),
                             (False, IMAGE, "os-rc-v20", False))
            self.assertIn("Dry-run", err.getvalue())
            self.assertEqual(not_tagged_lines(err.getvalue()), [])

    def test_failed_upload_or_check_fails_as_before_and_never_asks_git(self):
        for failing in self.SHIPPED:
            with self.subTest(failing=failing):
                self.log.clear()
                error = (subprocess.CalledProcessError(1, ["cf"]) if failing[0] == "put"
                         else RuntimeError(f"GET/HEAD {failing[1]} returned HTTP 404"))
                self.broken = {failing: error}
                git = mock.Mock(spec=REAL_GIT)
                with self.assertRaises(type(error)) as raised:
                    self.run_main("--publish", "--confirm-prod", git=git)
                self.assertIs(raised.exception, error)
                self.assertEqual(git.mock_calls, [])
                self.assertEqual(self.log, self.SHIPPED[:self.SHIPPED.index(failing)])

    def test_interrupted_upload_is_an_ordinary_interrupt_with_no_tag(self):
        self.broken = {self.SHIPPED[1]: KeyboardInterrupt()}
        git = mock.Mock(spec=REAL_GIT)
        code, summary, err = self.run_main("--publish", "--confirm-prod", git=git)
        self.assertEqual((code, summary, err), (INTERRUPTED, None, ""))
        self.assertEqual(git.mock_calls, [])
        self.assertEqual(self.log, self.SHIPPED[:1])

    # A tag that is already there.

    def test_tag_already_on_origin_at_the_image_commit_needs_nothing(self):
        for local in ({}, {"os-v20": IMAGE}):
            self.log.clear()
            code, summary, err = self.publish(local=local, origin={"os-v20": IMAGE})
            self.assertEqual((code, summary["tagged"]), (0, "already"))
            self.assertEqual(self.log, self.SHIPPED)
            self.assertIn(f"Release already tagged: os-v20 names commit {IMAGE} on origin.", err)
            self.assertEqual(not_tagged_lines(err), [])

    def test_tag_only_in_this_checkout_at_the_image_commit_is_pushed_not_remade(self):
        code, summary, err = self.publish(local={"os-v20": IMAGE})
        self.assertEqual((code, summary["tagged"]), (0, "already"))
        self.assertEqual(self.log, self.SHIPPED + [("push", "os-v20")])
        self.assertIn("Release already tagged: os-v20", err)

    def test_tag_at_another_commit_is_left_alone_and_both_commits_are_named(self):
        for where, state in (("in this checkout", {"local": {"os-v20": OTHER}}),
                             ("on origin", {"origin": {"os-v20": OTHER}}),
                             ("on origin", {"local": {"os-v20": IMAGE}, "origin": {"os-v20": OTHER}})):
            with self.subTest(state=state):
                self.log.clear()
                code, summary, err = self.publish(**state)
                self.assert_published_untagged(code, summary, err)
                self.assertEqual((self.git.local, self.git.origin),
                                 (state.get("local", {}), state.get("origin", {})))
                (line,) = not_tagged_lines(err)
                self.assertIn(f"TAG os-v20 ALREADY NAMES ANOTHER COMMIT {where}: {OTHER}, "
                              f"but this image was built from {IMAGE}.", line)
                self.assertNotIn("To tag it by hand", line)  # there is no command that is right to run blind

    # Tagging that cannot be done: the publish stands, and one line says what to run.

    def test_image_without_a_commit_is_published_and_not_tagged(self):
        (self.build / "boot.img").write_bytes(boot_image())
        git = mock.Mock(spec=REAL_GIT, remote="origin")
        code, summary, err = self.run_main("--publish", "--confirm-prod", git=git)
        self.assert_published_untagged(code, summary, err)
        self.assertEqual(git.mock_calls, [])
        self.assertIsNone(summary["image_commit"])
        self.assertIn("the image embeds no commit", err)
        self.assertRegex(by_hand(err), r"^git tag --annotate --message '.* image commit COMMIT' os-v20 COMMIT && "
                                       r"git push origin refs/tags/os-v20 \(with COMMIT, twice, replaced by .*\)$")

    def test_image_commit_missing_from_the_checkout_is_not_fetched(self):
        code, summary, err = self.publish(commits=())
        self.assert_published_untagged(code, summary, err)
        self.assertIn(f"commit {IMAGE}, which the image was built from, is not in this checkout", err)
        self.assertRegex(by_hand(err), rf"^git fetch origin && git tag --annotate --message '.*' os-v20 {IMAGE} && "
                                       r"git push origin refs/tags/os-v20$")

    def test_failed_git_step_leaves_the_publish_standing_and_gives_the_command(self):
        tag_and_push = rf"^git tag --annotate --message '.*' os-v20 {IMAGE} && git push origin refs/tags/os-v20$"
        push = r"^git push origin refs/tags/os-v20$"
        made = [("tag", "os-v20", IMAGE)]
        for step, error, wrote, command in (
            ("has-commit", OSError("no git"), [], tag_and_push),
            ("local-tag", RuntimeError("git rev-parse failed: fatal: not a git repository"), [], tag_and_push),
            ("ls-remote", RuntimeError("git ls-remote failed: fatal: unable to access origin"), [], tag_and_push),
            ("on-remote", RuntimeError("git rev-list failed: fatal: bad object"), [], tag_and_push),
            ("tag", RuntimeError("git tag failed: fatal: cannot lock ref"), [], tag_and_push),
            ("push", RuntimeError("git push failed: remote: no; ! [remote rejected]"), made, push),
            ("push", subprocess.TimeoutExpired(["git", "push"], 120), made, push),
            ("push", KeyboardInterrupt(), made, push),
        ):
            with self.subTest(step=step, error=error):
                self.log.clear()
                code, summary, err = self.publish(fail={step: error})
                self.assert_published_untagged(code, summary, err, wrote=wrote)
                self.assertIn(NOT_TAGGED + (str(error) or "interrupted"), err)
                self.assertRegex(by_hand(err), command)
                self.assertNotIn("Traceback", err)

    def test_stderr_that_has_gone_away_does_not_fail_a_finished_publish(self):
        class Gone(io.StringIO):
            def write(self, _text):
                raise BrokenPipeError(32, "Broken pipe")

        for state in ({}, {"pushed": False}, {"fail": {"push": RuntimeError("git push failed: offline")}}):
            with self.subTest(state=state):
                self.log.clear()
                git = FakeGit(self.log, **state)
                with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(Gone()):
                    code = publish_ota.main(["--channel", "prod", "--build", str(self.build), "--version", "20",
                                             "--publish", "--confirm-prod"], git=git)
                self.assertEqual(code, 0)
                self.assertTrue(json.loads(out.getvalue())["published"])
                self.assertEqual(self.log[:4], self.SHIPPED)

    def test_failed_push_of_a_tag_that_was_already_here_gives_the_push_command(self):
        code, summary, err = self.publish(local={"os-v20": IMAGE}, fail={"ls-remote": RuntimeError("offline")})
        self.assert_published_untagged(code, summary, err)
        self.assertEqual(by_hand(err), "git push origin refs/tags/os-v20")

    def test_commit_that_origin_does_not_have_is_tagged_and_said_to_be_published(self):
        code, summary, err = self.publish(pushed=False)
        self.assertEqual((code, summary["tagged"]), (0, True))
        self.assertEqual(self.log[4:], [("tag", "os-v20", IMAGE), ("push", "os-v20")])
        notes = [line for line in err.splitlines() if line.startswith("Note: ")]
        self.assertEqual(notes, [f"Note: commit {IMAGE[:12]} is on no origin branch this checkout knows of; "
                                 "pushing tag os-v20 publishes it and its history."])
        self.assertNotIn("Note: ", self.publish()[2])

    # What publish_ota.py did before it tagged anything.

    def test_prod_needs_confirm_prod(self):
        code, _, _ = self.run_main("--publish")
        self.assertIn("--confirm-prod", code)
        self.assertEqual(self.log, [])

    def test_prod_refuses_the_developer_key(self):
        code, _, _ = self.run_main("--publish", "--confirm-prod", "--allow-dev-key")
        self.assertIn("Refusing --allow-dev-key", code)
        self.key_id = sign.RELEASE_KEY_ID + 1
        code, _, _ = self.run_main("--publish", "--confirm-prod")
        self.assertIn("expected Release Root key ID", code)
        self.assertEqual(self.log, [])

    def test_developer_key_is_allowed_on_rc_only_when_asked(self):
        self.key_id = sign.RELEASE_KEY_ID + 1
        code, _, _ = self.run_main(channel="rc")
        self.assertIn("expected Release Root key ID", code)
        code, summary, _ = self.run_main("--allow-dev-key", channel="rc")
        self.assertEqual(code, 0)
        self.assertEqual(summary["key_id"], self.key_id)

    def test_version_must_match_the_bundle(self):
        code, _, _ = self.run_main("--publish", "--version", "21", channel="rc")
        self.assertIn("bundle version 20 != requested 21", code)
        self.assertEqual(self.log, [])

    def test_missing_image_stops_early(self):
        (self.build / "boot.img").unlink()
        code, _, _ = self.run_main("--publish", "--confirm-prod")
        self.assertIn("missing image", code)
        self.assertEqual(self.log, [])


@unittest.skipUnless(shutil.which("git"), "git is not installed")
class RealGit(unittest.TestCase):
    """tag_release() with the real ReleaseGit, in a temporary repository whose origin is a local bare repository.

    The checkout is at its third commit. `first` and `second` are on origin; `third` is not pushed;
    `elsewhere` is on origin and not in the checkout.
    """

    # The developer's own git settings (signing, hooks, templates) must not reach these repositories.
    ENV = {
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
        "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
    }
    INHERITED = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")

    @classmethod
    def setUpClass(cls):
        # Built once and copied for each test, which would otherwise wait for some twenty git commands.
        template = tempfile.TemporaryDirectory()
        cls.addClassCleanup(template.cleanup)
        cls.template = Path(template.name)
        patch = mock.patch.dict(os.environ, cls.ENV)
        patch.start()
        cls.addClassCleanup(patch.stop)
        for name in cls.INHERITED:
            os.environ.pop(name, None)
        origin, repo = cls.template / "origin.git", cls.template / "work"

        def git(*args, cwd=repo):
            return subprocess.run(["git", *args], cwd=str(cwd), check=True, capture_output=True, text=True).stdout.strip()

        git("init", "--quiet", "--bare", str(origin), cwd=cls.template)
        git("init", "--quiet", "--initial-branch=main", str(repo), cwd=cls.template)
        git("remote", "add", "origin", "ORIGIN-OF-THIS-TEST")
        commits = []
        for text in ("first", "second", "third"):
            (repo / "file").write_text(text)
            git("add", "file")
            git("commit", "--quiet", "-m", text)
            commits.append(git("rev-parse", "HEAD"))
            if text == "second":
                git("push", "--quiet", str(origin), "main")
                git("update-ref", "refs/remotes/origin/main", "HEAD")
        cls.first, cls.second, cls.third = commits
        tree = git("rev-parse", f"{cls.first}^{{tree}}", cwd=origin)
        cls.elsewhere = git("commit-tree", "-m", "elsewhere", tree, cwd=origin)
        git("update-ref", "refs/heads/elsewhere", cls.elsewhere, cwd=origin)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.origin, self.repo = self.tmp / "origin.git", self.tmp / "work"
        shutil.copytree(self.template / "origin.git", self.origin)
        shutil.copytree(self.template / "work", self.repo)
        self.config = self.repo / ".git" / "config"
        self.config.write_text(self.config.read_text().replace("ORIGIN-OF-THIS-TEST", str(self.origin)))
        self.git = publish_ota.ReleaseGit(self.repo)
        self.image = self.tmp / "boot.img"
        self.before = self.refs()

    def sh(self, *args, at=None):
        return subprocess.run(["git", *args], cwd=str(at or self.repo), check=True,
                              capture_output=True, text=True).stdout.strip()

    def refs(self):
        """Everything but tags, here and on origin: no test may leave any of it changed."""
        show = ("for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/remotes")
        return self.sh(*show), self.sh(*show, at=self.origin), (self.repo / ".git" / "HEAD").read_text()

    def tags(self, at=None):
        """{tag: the commit it names}"""
        out = self.sh("for-each-ref", "--format=%(refname:short) %(objectname) %(*objectname)", "refs/tags", at=at)
        return {name: (peeled[0] if peeled else sha) for name, sha, *peeled in map(str.split, out.splitlines())}

    def tag(self, commit, channel="prod"):
        """Returns (summary fields, stderr). Whatever happens, only tags may have changed, and nothing was fetched."""
        self.image.write_bytes(boot_image(commit))
        with contextlib.redirect_stderr(io.StringIO()) as err:
            done = publish_ota.tag_release(self.git, "fogona", channel, 20, self.image)
        self.assertEqual(self.refs(), self.before)
        self.assertFalse((self.repo / ".git" / "FETCH_HEAD").exists())
        return done, err.getvalue()

    def run_by_hand(self, stderr):
        """Run the command a RELEASE NOT TAGGED line gives, as its reader would."""
        subprocess.run(by_hand(stderr), shell=True, cwd=str(self.repo), check=True, capture_output=True)

    def test_annotated_tag_at_the_image_commit_not_head_reaches_origin(self):
        done, err = self.tag(self.first)
        self.assertEqual(done, {"image_commit": self.first, "tag": "os-v20", "tagged": True})
        self.assertNotEqual(self.sh("rev-parse", "HEAD"), self.first)
        self.assertEqual(self.tags(), {"os-v20": self.first})
        self.assertEqual(self.tags(self.origin), {"os-v20": self.first})
        self.assertEqual(self.sh("cat-file", "-t", "os-v20", at=self.origin), "tag")
        self.assertEqual(self.sh("tag", "--list", "--format=%(contents)", "os-v20"),
                         f"VioletOS fogona prod v20: board fogona, channel prod, version 20, image commit {self.first}")
        self.assertEqual(err, f"Release tagged: os-v20 names commit {self.first} on origin.\n")

    def test_second_publish_of_the_same_commit_is_already_tagged(self):
        self.tag(self.first, "rc")
        tag_object = self.sh("rev-parse", "os-rc-v20", at=self.origin)
        done, err = self.tag(self.first, "rc")
        self.assertEqual(done["tagged"], "already")
        self.assertEqual(err, f"Release already tagged: os-rc-v20 names commit {self.first} on origin.\n")
        self.assertEqual(self.sh("rev-parse", "os-rc-v20", at=self.origin), tag_object)
        self.assertEqual(self.tags(), {"os-rc-v20": self.first})

    def test_tag_made_elsewhere_at_the_same_commit_is_already_tagged_and_not_fetched(self):
        self.sh("tag", "--annotate", "--message", "someone else's", "os-v20", self.first, at=self.origin)
        done, _ = self.tag(self.first)
        self.assertEqual(done["tagged"], "already")
        self.assertEqual(self.tags(), {})

    def test_existing_lightweight_tag_at_the_image_commit_is_pushed_as_it_is(self):
        self.sh("tag", "os-v20", self.first)
        done, _ = self.tag(self.first)
        self.assertEqual(done["tagged"], "already")
        self.assertEqual(self.sh("cat-file", "-t", "os-v20", at=self.origin), "commit")
        self.assertEqual(self.tags(self.origin), {"os-v20": self.first})

    def test_push_sends_the_release_tag_alone_whatever_follow_tags_says(self):
        self.sh("config", "push.followTags", "true")
        self.sh("tag", "--annotate", "--message", "not for origin", "a-private-note", self.first)
        done, _ = self.tag(self.second)
        self.assertIs(done["tagged"], True)
        self.assertEqual(self.tags(self.origin), {"os-v20": self.second})

    def test_embedded_name_of_a_tag_object_is_not_taken_for_a_commit(self):
        # The build writes whatever VIOLET_BASE_COMMIT holds; forty hex digits can name a tag object.
        self.sh("tag", "--annotate", "--message", "a tag", "some-tag", self.first)
        tag_object = self.sh("rev-parse", "some-tag")
        self.assertNotEqual(tag_object, self.first)
        self.assertFalse(self.git.has_commit(tag_object))
        self.assertFalse(self.git.has_commit(self.sh("rev-parse", f"{self.first}^{{tree}}")))
        done, err = self.tag(tag_object)
        self.assertIs(done["tagged"], False)
        self.assertEqual((self.tags(), self.tags(self.origin)), ({"some-tag": self.first}, {}))
        self.assertEqual(len(not_tagged_lines(err)), 1)

    def test_tag_at_another_commit_is_not_moved_here_or_on_origin(self):
        for at in (self.repo, self.origin):
            with self.subTest(at=at.name):
                self.sh("tag", "--annotate", "--message", "earlier", "os-v20", self.first, at=at)
                before = self.tags(), self.tags(self.origin)
                done, err = self.tag(self.second)
                self.assertIs(done["tagged"], False)
                self.assertEqual((self.tags(), self.tags(self.origin)), before)
                (line,) = not_tagged_lines(err)
                self.assertIn(f"ALREADY NAMES ANOTHER COMMIT {'in this checkout' if at == self.repo else 'on origin'}: "
                              f"{self.first}, but this image was built from {self.second}", line)
                self.sh("tag", "--delete", "os-v20", at=at)

    def test_image_without_a_commit_tags_nothing(self):
        done, err = self.tag(None)
        self.assertEqual(done, {"image_commit": None, "tag": "os-v20", "tagged": False})
        self.assertEqual((self.tags(), self.tags(self.origin)), ({}, {}))
        self.assertEqual(len(not_tagged_lines(err)), 1)

    def test_commit_missing_from_the_checkout_is_not_fetched_and_the_command_given_tags_it(self):
        done, err = self.tag(self.elsewhere)
        self.assertIs(done["tagged"], False)
        self.assertEqual((self.tags(), self.tags(self.origin)), ({}, {}))
        self.assertFalse(self.git.has_commit(self.elsewhere))
        self.assertTrue(by_hand(err).startswith("git fetch origin && git tag "), err)
        self.run_by_hand(err)
        self.assertEqual(self.tags(self.origin), {"os-v20": self.elsewhere})

    def test_unreachable_origin_leaves_no_tag_and_the_command_given_tags_it_later(self):
        self.config.write_text(self.config.read_text().replace(str(self.origin), str(self.tmp / "gone.git")))
        done, err = self.tag(self.first)
        self.assertIs(done["tagged"], False)
        self.assertEqual((self.tags(), self.tags(self.origin)), ({}, {}))
        self.assertIn("does not appear to be a git repository", not_tagged_lines(err)[0])
        self.config.write_text(self.config.read_text().replace(str(self.tmp / "gone.git"), str(self.origin)))
        self.run_by_hand(err)
        self.assertEqual(self.tags(self.origin), {"os-v20": self.first})
        self.assertEqual(self.sh("cat-file", "-t", "os-v20", at=self.origin), "tag")
        self.assertEqual(self.tag(self.first)[0]["tagged"], "already")

    def test_rejected_push_keeps_gits_reason_and_the_command_given_pushes_it_later(self):
        hook = self.origin / "hooks" / "pre-receive"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text("#!/bin/sh\necho 'no tags from you' >&2\nexit 1\n")
        hook.chmod(0o755)
        done, err = self.tag(self.first)
        self.assertIs(done["tagged"], False)
        self.assertEqual((self.tags(), self.tags(self.origin)), ({"os-v20": self.first}, {}))
        (line,) = not_tagged_lines(err)
        self.assertIn("git push failed: remote: no tags from you", line)
        self.assertIn("pre-receive hook declined", line)
        self.assertEqual(by_hand(err), "git push origin refs/tags/os-v20")
        hook.unlink()
        self.run_by_hand(err)
        self.assertEqual(self.tags(self.origin), {"os-v20": self.first})

    def test_unpushed_image_commit_is_tagged_and_said_to_be_published(self):
        done, err = self.tag(self.third)
        self.assertIs(done["tagged"], True)
        self.assertEqual(self.tags(self.origin), {"os-v20": self.third})
        self.assertIn(f"Note: commit {self.third[:12]} is on no origin branch this checkout knows of; "
                      "pushing tag os-v20 publishes it and its history.\n", err)

    def test_whether_origin_has_a_commit_is_answered_without_asking_origin(self):
        shutil.rmtree(self.origin)
        self.assertTrue(self.git.on_remote(self.first))
        self.assertTrue(self.git.on_remote(self.second))
        self.assertFalse(self.git.on_remote(self.third))
        self.assertTrue(self.git.has_commit(self.third))
        self.assertFalse(self.git.has_commit(OTHER))
        with self.assertRaises(RuntimeError):
            self.git.remote_tag_commit("os-v20")

    def test_outside_a_repository_every_question_fails_instead_of_answering_no(self):
        git = publish_ota.ReleaseGit(self.tmp)
        with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": str(self.tmp)}):
            for ask in (lambda: git.has_commit(self.first), lambda: git.local_tag_commit("os-v20"),
                        lambda: git.on_remote(self.first)):
                with self.assertRaises(RuntimeError):
                    ask()


if __name__ == "__main__":
    unittest.main()
