"""The computer's side of USB access (targets/moto-g-play-2024/README.md): what every tool says
when the phone keeps it out, and that a phone nobody has set up still takes its key.

fogona-host and moto-package are built from their own sources against a pretend phone
(fake_usb/fake_phone.c), which refuses by the USB worker's own check. No USB, no libusb.
"""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import locomo_usb_sync as locomo  # noqa: E402
import moto  # noqa: E402
import usb_access as say  # noqa: E402
import violet_dev  # noqa: E402

loader = importlib.machinery.SourceFileLoader("violet_moto", str(ROOT / "violet-moto"))
violet_moto = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(violet_moto)

ADAPTER = ROOT / "services/usb-diagnostics/host/provision-publisher"
KEY = "0123456789abcdef" * 2 + "." + "fedcba9876543210" * 2

# Display's word: on 1, unlocked 2, nothing private on the glass 4, not set up 8.
OFF, ON, LOCKED, PAD, NEW = "55534206", "55534207", "55534205", "55534203", "5553420e"
STARTING = "0"


def setUpModule():
    global BUILD, FOGONA, PACKAGE
    BUILD = tempfile.TemporaryDirectory()
    out = Path(BUILD.name)
    FOGONA, PACKAGE = out / "fogona-host", out / "moto-package"
    for source, binary in ((ROOT / "targets/moto-g-play-2024/fogona_host.c", FOGONA),
                           (ROOT / "services/usb-diagnostics/host/moto_package.c", PACKAGE)):
        subprocess.run([os.environ.get("CC") or "cc", "-std=gnu11", "-O1", "-Wall", "-Wextra",
                        "-Dusleep=fake_usleep", "-I", ROOT / "tools/fake_usb", "-I", ROOT / "targets/moto-g-play-2024",
                        source, ROOT / "tools/fake_usb/fake_phone.c", "-o", binary], check=True)


def tearDownModule():
    BUILD.cleanup()


class Phone:
    """A pretend phone; `run` is one command against it."""

    def __init__(self, word=OFF, healthy=1, states=None, **env):
        self.log = Path(BUILD.name) / "requests"
        self.env = {"FAKE_STATES": states or f"0:{word}:{healthy}", "FAKE_LOG": str(self.log),
                    **{f"FAKE_{k.upper()}": v for k, v in env.items()}}

    def environ(self):
        self.log.write_bytes(b"")
        return {**{k: v for k, v in os.environ.items() if not k.startswith(("FAKE_", "FOGONA_", "VIOLET_"))}, **self.env}

    def run(self, binary, *args, data=b""):
        done = subprocess.run([binary, *args], input=data, capture_output=True, env=self.environ(), timeout=60)
        done.said = [l for l in done.stderr.decode().replace("\r", "\n").splitlines()
                     if l and not l.startswith(("Connected", "Sending over"))]
        done.requests = self.log.read_text().splitlines()
        return done


class FogonaHost(unittest.TestCase):
    def refused(self, sentence, phone, *args, data=b""):
        done = phone.run(FOGONA, *args, data=data)
        self.assertEqual((done.returncode, done.said), (say.REFUSED, [sentence]), args)
        return done

    def test_finding_and_restarting_the_phone_never_need_it(self):
        for phone in (Phone(OFF), Phone(STARTING, 0), Phone(LOCKED)):
            for command in ("list", "reboot", "reboot-bootloader"):
                self.assertEqual(phone.run(FOGONA, command).returncode, 0, command)

    def test_status_is_the_health_text_and_what_to_turn_on(self):
        done = Phone(OFF).run(FOGONA, "status")
        self.assertEqual((done.returncode, done.said), (0, [say.OFF]))
        self.assertIn(b"healthy      0x1\n", done.stdout)
        self.assertNotIn(b"touch", done.stdout)
        self.assertEqual(Phone(LOCKED).run(FOGONA, "status").said, [say.LOCKED])
        done = Phone(ON).run(FOGONA, "status")
        self.assertEqual((done.returncode, done.said), (0, []))
        self.assertIn(b"home: shown", done.stdout)
        # (a test image does not wait for the passcode)
        self.assertEqual(Phone(LOCKED, test="1").run(FOGONA, "status").said, [])

    def test_everything_else_says_what_to_turn_on_and_ends_with_4(self):
        for args in (["log"], ["wifi-health"], ["touch", "1", "2", "1"], ["fp", "ids"], ["fp", "enrol"],
                     ["route-speaker"], ["mic-record"], ["bundle-push=notes"], ["data-push=music/a.mp3"]):
            for word, sentence in ((OFF, say.OFF), (NEW, say.OFF), (LOCKED, say.LOCKED)):
                with self.subTest(args=args, word=word):
                    self.refused(sentence, Phone(word), *args, data=b"x" * 100)
        done = self.refused(say.OFF, Phone(OFF), "all")
        self.assertIn(b"healthy", done.stdout)
        self.assertNotIn(b"Kernel", done.stdout)

    def test_retained_snapshot_needs_a_clear_unlocked_screen(self):
        import pstore_console
        for state in (OFF, LOCKED, PAD):
            with self.subTest(state=state):
                result = Phone(state).run(FOGONA, "pstore")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, b"")
        result = Phone(ON).run(FOGONA, "pstore")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = pstore_console.parse_history(result.stdout)
        self.assertIn("Boot 9:", report)
        self.assertIn("0x0000000100000004", report)
        self.assertIn("0x0000000200000008", report)
        old = Phone(ON, old="1").run(FOGONA, "pstore")
        self.assertNotEqual(old.returncode, 0)
        self.assertEqual(old.stdout, b"")

    def test_nothing_is_refused_with_it_on(self):
        for args in (["log"], ["all"], ["wifi-health"], ["touch", "1", "2", "1"], ["fp", "ids"],
                     ["bundle-push=notes:Notes"], ["data-push=music/a.mp3"]):
            done = Phone(ON).run(FOGONA, *args, data=b"x" * 70000)
            self.assertEqual(done.returncode, 0, (args, done.said))

    def test_a_screenshot_is_whole_or_not_there(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "shot.ppm"
            for word, sentence in ((OFF, say.OFF), (LOCKED, say.LOCKED), (PAD, say.PRIVATE)):
                self.refused(sentence, Phone(word), "screenshot", out)
                self.assertFalse(out.exists())
            # the pad came up half way: what was there before stays
            out.write_bytes(b"an earlier one")
            self.refused(say.OFF, Phone(ON, off_at="55"), "screenshot", out)
            self.assertEqual(out.read_bytes(), b"an earlier one")
            self.assertEqual(Phone(ON).run(FOGONA, "screenshot", out).returncode, 0)
            self.assertEqual(out.stat().st_size, 360 * 800 * 3 + len("P6\n360 800\n255\n"))

    def test_the_pad_and_questions_are_answered_by_hand(self):
        self.refused(say.PRIVATE, Phone(PAD), "touch", "1", "2", "1")
        self.assertEqual(Phone(PAD).run(FOGONA, "log").returncode, 0)

    def test_fingerprints_are_added_and_removed_on_the_phone(self):
        for args in (["enrol"], ["delete", "1"], ["clear"]):
            self.refused(say.FINGERS, Phone(ON), "fp", *args)

    def test_access_that_goes_during_an_install_ends_it_at_once(self):
        done = self.refused(say.OFF, Phone(ON, off_at="49"), "data-push=music/a.mp3", data=b"x" * 100)
        self.assertFalse([r for r in done.requests if r.startswith("taken")])
        # and half way: the words get a line of their own
        done = Phone(ON, off_at="49:2").run(FOGONA, "data-push=music/a.mp3", data=b"x" * 100000)
        self.assertEqual((done.returncode, done.stderr.decode().split("\n")[-2]), (say.REFUSED, say.OFF))
        self.assertEqual(len([r for r in done.requests if r.startswith("taken")]), 1)

    def test_an_image_from_before_it_keeps_todays_errors(self):
        done = Phone(old="1").run(FOGONA, "mic-record")
        self.assertEqual((done.returncode, done.said), (1, ["mic-record: LIBUSB_ERROR_PIPE"]))
        # and so does a request this image does not have at all
        self.assertEqual(Phone(ON).run(FOGONA, "mic-record").returncode, 1)
        # what an app writes into its log is not the phone's word
        self.assertEqual(Phone(old="1").run(FOGONA, "status").said, [])


class Provisioning(unittest.TestCase):
    """The .publish-key and .publish-code writes, over both ways to send them."""

    def push(self, phone, name=".publish-key"):
        done = phone.run(FOGONA, "data-push=" + name, data=KEY.encode())
        self.assertNotIn(KEY.encode(), done.stdout + done.stderr)
        done.taken = [r for r in done.requests if r.startswith("taken")]
        return done

    def test_a_new_phone_takes_its_key_without_any_switch(self):
        for name in (".publish-key", ".publish-code"):
            for more in ({}, {"no_bulk": "1"}):
                done = self.push(Phone(NEW, **more), name)
                self.assertEqual((done.returncode, done.stdout), (0, b"Phone publishing code committed.\n"), done.said)
                self.assertEqual(done.taken, [f"taken data/{name} 0+65 of 65", f"taken data/{name} 65+0 of 0"])

    def test_right_after_a_flash_it_waits_for_the_phone_to_start(self):
        for states in (f"0:0:0,9000:{NEW}:0", f"0:0:0,20000:{OFF}:1,24000:{NEW}:1"):
            done = self.push(Phone(states=states))
            self.assertEqual(done.returncode, 0, done.said)
            self.assertEqual(len(done.taken), 2)

    def test_a_phone_that_never_finishes_starting_is_not_called_set_up(self):
        done = self.push(Phone(STARTING, 0))
        self.assertEqual((done.returncode, done.said[-1]), (say.REFUSED, say.STARTING))

    def test_a_phone_already_set_up_says_what_to_turn_on(self):
        for phone in (Phone(OFF), Phone(NEW, key="1")):
            done = self.push(phone)
            self.assertEqual((done.returncode, done.said, done.taken), (say.REFUSED, [say.SET_UP], []))
        self.assertEqual(self.push(Phone(LOCKED)).said, [say.LOCKED])
        # (the same key as the one there: the cable went before the phone's answer)
        self.assertEqual(self.push(Phone(NEW, key="1", same_key="1")).returncode, 0)
        self.assertEqual(len(self.push(Phone(ON, key="1")).taken), 2)

    def test_a_new_phone_takes_nothing_else(self):
        for name in ("agent.paired", "music/a.mp3"):
            done = Phone(NEW).run(FOGONA, "data-push=" + name, data=b"x" * 65)
            self.assertEqual((done.returncode, done.said), (say.REFUSED, [say.OFF]))

    def station(self, phone, binary=None):
        request = json.dumps({"kind": "phone_key", "code": KEY}).encode()
        phone.env.update(VIOLET_PUBLISHER_BOARD="fogona", VIOLET_MOTO_PACKAGE=str(binary or FOGONA))
        return phone.run(sys.executable, ADAPTER, data=request)

    def test_the_station_adapter_passes_the_refusal_on(self):
        done = self.station(Phone(NEW))
        self.assertEqual(done.returncode, 0, done.said)
        done = self.station(Phone(OFF))
        self.assertEqual((done.returncode, done.said), (say.REFUSED, [say.SET_UP]))
        done = self.station(Phone(OFF, product="VioletOS Diagnostics"), PACKAGE)
        self.assertEqual((done.returncode, done.said), (say.REFUSED, [say.SET_UP]))
        self.assertEqual(self.station(Phone(NEW), Path("/nonexistent")).returncode, 1)

    def test_violet_moto_provision(self):
        def provision(phone):
            args = SimpleNamespace(repo=ROOT, location=None, publisher_mode="phone")
            out = io.StringIO()
            with mock.patch.dict(os.environ, phone.environ(), clear=True), \
                    mock.patch.object(violet_moto, "publisher_tools", return_value=(ADAPTER, FOGONA)), \
                    mock.patch.object(violet_moto, "read_key", return_value=KEY), contextlib.redirect_stdout(out):
                violet_moto.provision(args)
            return out.getvalue()
        self.assertIn("acknowledged", provision(Phone(NEW)))
        self.assertIn("acknowledged", provision(Phone(ON, key="1")))
        for phone, sentence in ((Phone(OFF), say.SET_UP), (Phone(NEW, key="1"), say.SET_UP), (Phone(LOCKED), say.LOCKED)):
            with self.assertRaises(violet_moto.CliError) as refused:
                provision(phone)
            self.assertEqual(str(refused.exception), sentence)

    def test_violet_moto_sends_the_same_key_again_after_a_fault_but_not_a_refusal(self):
        def write(*answers):
            answers = [subprocess.CompletedProcess([], code, None, said) for code, said in answers]
            with mock.patch.object(violet_moto.subprocess, "run", side_effect=answers) as run, \
                    mock.patch.object(violet_moto.time, "sleep"), contextlib.redirect_stdout(io.StringIO()):
                try:
                    violet_moto.write_key(ADAPTER, FOGONA, "0x04100000", KEY)
                except violet_moto.CliError as stopped:
                    return run, str(stopped)
                return run, None
        lost = (1, "data-push=.publish-key: LIBUSB_ERROR_TIMEOUT\n")
        run, stopped = write(lost, lost, (0, ""))
        self.assertIsNone(stopped)
        self.assertEqual([json.loads(call.kwargs["input"])["code"] for call in run.call_args_list], [KEY] * 3)
        self.assertIn("could not confirm", write(lost, lost, lost)[1])
        run, stopped = write((4, say.SET_UP))
        self.assertEqual((run.call_count, stopped), (1, say.SET_UP))
        # a fogona-host from before USB access: a new phone has no switch to turn on
        run, stopped = write((1, "data-push=.publish-key: LIBUSB_ERROR_PIPE\n"))
        self.assertEqual(run.call_count, 1)
        self.assertIn("too old", stopped)
        self.assertNotIn("Settings", stopped)

    def test_violet_moto_wants_the_fogona_host_of_this_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            for name in (violet_moto.ADAPTER, violet_moto.HOST, violet_moto.HOST_SOURCE):
                (repo / name).parent.mkdir(parents=True, exist_ok=True)
                (repo / name).write_text("")
                (repo / name).chmod(0o755)
            os.utime(repo / violet_moto.HOST_SOURCE, (1000, 1000))
            os.utime(repo / violet_moto.HOST, (2000, 2000))
            self.assertEqual(violet_moto.publisher_tools(repo)[1], repo.resolve() / violet_moto.HOST)
            os.utime(repo / violet_moto.HOST_SOURCE, (3000, 3000))
            with self.assertRaisesRegex(violet_moto.CliError, "older than its source"):
                violet_moto.publisher_tools(repo)

    def test_violet_moto_never_repeats_what_else_the_adapter_wrote(self):
        for code in (1, 4):
            answer = subprocess.CompletedProcess([], code, None, f"odd {KEY}\n")
            with mock.patch.object(violet_moto.subprocess, "run", return_value=answer), \
                    mock.patch.object(violet_moto.time, "sleep"), \
                    self.assertRaises(violet_moto.CliError) as refused:
                violet_moto.write_key(ADAPTER, FOGONA, "0x04100000", KEY)
            self.assertNotIn(KEY, str(refused.exception))

    def test_a_flash_says_first_that_the_system_is_on_the_phone(self):
        args = SimpleNamespace(serial="test-phone", slot="a", command="flash", image=Path("release.img"),
                               apply=True, sha256=None, publisher_mode="phone")
        quiet = {name: mock.DEFAULT for name in ("inspect_installation", "flash_partition", "fastboot")}
        with mock.patch.dict(os.environ, Phone(OFF).environ(), clear=True), \
                mock.patch.multiple(violet_moto, **quiet), \
                mock.patch.multiple(
                    violet_moto, require_device=lambda s: s, select_device=lambda s: "test-phone",
                    check_boot_slot=lambda *a: False, stage_image=lambda *a: (Path("staged.img"), 1, "digest"),
                    partition_size=lambda *a: 2, read_key=lambda *a, **k: KEY, publisher_locations=lambda h: [],
                    publisher_tools=lambda r: (ADAPTER, FOGONA), wait_for_publisher=lambda h: "0x04100000"), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(violet_moto.CliError) as refused:
            violet_moto.boot_or_flash_locked(args)
        self.assertTrue(str(refused.exception).startswith("VioletOS was flashed. " + say.SET_UP))


class MotoPackage(unittest.TestCase):
    def test_moto_g_pure(self):
        def phone(word, **env):
            return Phone(word, product="VioletOS Diagnostics", **env)
        for args in (["open-log"], ["open-run=/apps/notes"], ["screenshot"], ["bt-state"], ["audio-status"],
                     ["scan-wifi"], ["camera-status"], ["open-push=notes"], ["bundle-push=notes"]):
            for word, sentence in ((OFF, say.OFF), (NEW, say.OFF), (LOCKED, say.LOCKED)):
                with self.subTest(args=args, word=word):
                    done = phone(word).run(PACKAGE, *args, data=b"x" * 100)
                    self.assertEqual((done.returncode, done.said), (say.REFUSED, [sentence]))
        for args in (["open-run=/apps/notes"], ["scan-wifi"], ["open-push=notes"], ["bundle-push=notes"],
                     ["data-push=music/a.mp3"]):
            done = phone(ON).run(PACKAGE, *args, data=b"x" * 100)
            self.assertEqual(done.returncode, 0, (args, done.said))
        self.assertEqual(phone(OFF).run(PACKAGE, "reboot").returncode, 0)
        self.assertEqual(phone(PAD).run(PACKAGE, "screenshot").said, [say.PRIVATE])
        # Display's frame counters are zeros, and not from an old image
        for word, sentence in ((OFF, say.OFF), (LOCKED, say.LOCKED), (PAD, say.PRIVATE)):
            done = phone(word).run(PACKAGE, "display-status")
            self.assertEqual((done.returncode, done.said), (say.REFUSED, [sentence]))
        self.assertEqual(phone(ON).run(PACKAGE, "display-status").returncode, 0)
        done = phone(ON, old="1").run(PACKAGE, "display-status")
        self.assertEqual((done.returncode, "older image" in done.said[0]), (1, True))
        self.assertEqual(phone(OFF).run(PACKAGE, "data-push=.publish-key", data=KEY.encode()).said, [say.SET_UP])
        self.assertEqual(phone(NEW).run(PACKAGE, "data-push=.publish-key", data=KEY.encode()).returncode, 0)
        done = phone(ON, off_at="49").run(PACKAGE, "data-push=music/a.mp3", data=b"x" * 100)
        self.assertEqual((done.returncode, done.said), (say.REFUSED, [say.OFF]))
        for push in ("data-push=music/a.mp3", "bundle-push=notes"):
            done = phone(ON, off_at="49:2").run(PACKAGE, push, data=b"x" * 100000)
            self.assertEqual((done.returncode, done.stderr.decode().split("\n")[-2]), (say.REFUSED, say.OFF))


class DeveloperTools(unittest.TestCase):
    def status(self, phone):
        return phone.run(FOGONA, "status").stdout.decode()

    def moto(self, phone, call, *args):
        """Run one of tools/moto.py's functions on `phone`; what it printed, or stopped with."""
        out = io.StringIO()
        with mock.patch.dict(os.environ, phone.environ(), clear=True), contextlib.redirect_stdout(out), \
                mock.patch.object(moto, "HOST", FOGONA), \
                mock.patch.object(moto, "SERIAL", "TEST"), mock.patch.object(moto.time, "sleep"), \
                mock.patch.object(moto, "in_fastboot", return_value=False):
            try:
                call(*args)
            except SystemExit as stopped:
                return str(stopped)
        return out.getvalue()

    def test_moto_py_stops_with_the_words_and_never_guesses(self):
        for call in (moto.cmd_tap, moto.cmd_swipe):
            args = (1, 2) if call is moto.cmd_tap else (1, 2, 3, 4)
            self.assertEqual(self.moto(Phone(OFF), call, *args), "cannot tell whether someone is using the phone. " + say.OFF)
            self.assertIn(say.PRIVATE, self.moto(Phone(PAD), call, *args))
        self.assertEqual(self.moto(Phone(OFF), moto.touch, 1, 2, True), say.OFF)
        self.assertEqual(self.moto(Phone(OFF), moto.cmd_meter), say.OFF)
        self.assertIn(say.OFF, self.moto(Phone(OFF), moto.cmd_status))
        self.assertTrue(self.moto(Phone(OFF), moto.to_bootloader).startswith(say.OFF + " Only its log tells which phone"))
        for command in (moto.cmd_try, moto.cmd_install):
            with mock.patch.object(moto, "sha256", return_value="digest"), mock.patch.object(moto, "fastboot") as fastboot, \
                    mock.patch.object(moto, "state", return_value={"tried": {"serial": "TEST", "sha256": "digest", "home": True}}):
                self.assertIn("cannot tell whether someone", self.moto(Phone(OFF), command, "boot.img"))
                fastboot.assert_not_called()
        self.assertEqual(self.moto(Phone(ON), moto.cmd_tap, 1, 2), "")

    def test_moto_py_after_a_start(self):
        with mock.patch.dict(os.environ, Phone(OFF).environ(), clear=True), mock.patch.object(moto, "HOST", FOGONA), \
                mock.patch.object(moto.time, "sleep"):
            seen = moto.wait_home()
            self.assertEqual(moto.checked(seen), {})
            self.assertIn("Home not checked", moto.up(seen))
            os.environ["FAKE_STATES"] = f"0:{ON}:1"
            self.assertEqual(moto.up(moto.wait_home()), "Home is up")
            os.environ["FAKE_STATES"] = f"0:{OFF}:0"
            self.assertIsNone(moto.wait_home(limit=0.2))

    def test_a_status_that_fails_once_does_not_end_the_wait(self):
        done = Phone(ON, stall="1").run(FOGONA, "status")
        self.assertEqual((done.returncode, done.said), (1, ["status: LIBUSB_ERROR_PIPE"]))
        self.assertIsNone(say.refusal(1, "status: LIBUSB_ERROR_PIPE\n"))
        answers = [(1, "status: LIBUSB_ERROR_PIPE\n"), (0, self.status(Phone(ON)))]
        with mock.patch.object(moto, "HOST", FOGONA), mock.patch.object(moto.time, "sleep"), \
                mock.patch.object(moto, "run", side_effect=answers):
            self.assertEqual(moto.up(moto.wait_home()), "Home is up")

    def test_moto_py_installs_only_what_showed_home(self):
        kept = {}
        with tempfile.NamedTemporaryFile() as image, mock.patch.object(moto, "SERIAL", "TEST"), \
                mock.patch.object(moto, "in_fastboot", return_value=True), mock.patch.object(moto, "state", lambda: kept), \
                mock.patch.object(moto, "remember", kept.update), mock.patch.object(moto, "say"), \
                mock.patch.object(moto, "fastboot", return_value="Finished product: fogona current-slot: a Writing 'boot_a' OKAY") as fastboot:
            def flashed(word, *args):
                fastboot.reset_mock()
                with mock.patch.object(moto, "wait_home", return_value=self.status(Phone(word))):
                    moto.cmd_try(image.name)
                    try:
                        moto.cmd_install(image.name, *args)
                    except SystemExit as stopped:
                        self.assertIn("--seen-home", str(stopped))
                return "flash" in [call.args[0] for call in fastboot.call_args_list]
            self.assertTrue(flashed(ON))
            self.assertFalse(flashed(OFF) or flashed(LOCKED))
            self.assertTrue(flashed(OFF, "--seen-home"))

    def test_violet_dev_counts_the_health_check_when_the_log_is_kept_back(self):
        res = violet_dev.parse_fogona_status(self.status(Phone(OFF)))
        self.assertEqual((res.ok, res.home_seen, res.healthy_unseen), (True, False, True))
        self.assertFalse(violet_dev.parse_fogona_status(self.status(Phone(OFF, 0))).healthy_unseen)
        res = violet_dev.parse_fogona_status(self.status(Phone(ON)))
        self.assertEqual((res.home_seen, res.healthy_unseen), (True, False))

    def test_violet_dev_push_stops_before_it_builds(self):
        device = violet_dev.UsbDeviceInfo(product="VioletOS Fogona", port="4-1", location_id=0x04100000, bus=4)
        for phone, sentence in ((Phone(OFF), say.OFF), (Phone(LOCKED), say.LOCKED)):
            said = io.StringIO()
            with mock.patch.dict(os.environ, phone.environ(), clear=True), \
                    mock.patch.object(violet_dev, "list_fogona_devices", return_value=[device]), \
                    mock.patch.object(violet_dev, "_load_aarch64_cargo_env") as build, \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(said):
                self.assertEqual(violet_dev.main(["--repo", str(ROOT), "push", "notes", "--fogona-host", str(FOGONA)]), 2)
            build.assert_not_called()
            self.assertTrue(said.getvalue().strip().endswith("error: " + sentence), said.getvalue())

    def test_locomo_over_the_host_tools(self):
        for transport, phone in ((locomo.FogonaHostTransport(FOGONA), Phone(OFF)),
                                 (locomo.MotoPackageTransport(PACKAGE), Phone(OFF, product="VioletOS Diagnostics"))):
            with mock.patch.dict(os.environ, phone.environ(), clear=True), self.assertRaises(locomo.SyncError) as refused:
                transport.push_data("music/library.json", b"{}")
            self.assertEqual(str(refused.exception), say.OFF)
            self.assertFalse(locomo._is_writeback_full_error(refused.exception))

    def test_locomo_over_libusb(self):
        class Ops:
            use_bulk, bulk_max_packet = True, 512
            answers = {0x51: self.status(Phone(OFF)).encode(), 0x46: bytes(12) + bytes.fromhex(LOCKED)[::-1] + bytes(48)}
            result = None

            def control_out(self, request, *args):
                if self.result is None:
                    raise locomo.UsbStall("a stall")

            def bulk_out(self, *args):
                pass

            def control_in(self, request, value, index, length, timeout):
                if request == 0x48:
                    return locomo.struct.pack("<III", 0, 1, self.result)
                return self.answers[request]

        transport = locomo.LibUsbTransport.__new__(locomo.LibUsbTransport)
        for product, result, sentence in (("VioletOS Fogona", None, say.OFF), ("VioletOS Fogona", 2, say.OFF),
                                          ("VioletOS Diagnostics", None, say.LOCKED)):
            transport._ops, transport.device_info = Ops(), SimpleNamespace(product=product)
            transport._ops.result = result
            with self.assertRaises(locomo.SyncError) as refused:
                transport.push_data("music/library.json", b"{}")
            self.assertEqual(str(refused.exception), sentence)
        transport._ops.result, transport._ops.answers = None, {0x46: bytes(64)}
        with self.assertRaisesRegex(locomo.SyncError, "refused /data/music/library.json"):
            transport.push_data("music/library.json", b"{}")

    def test_the_mac_app_carries_what_its_usb_sync_needs(self):
        """LocomoPlugin.swift runs the script from the app's own copy and shows the words it ends with."""
        sys.path.insert(0, str(ROOT / "companion/mac/scripts"))
        import bundle_runtime
        with tempfile.TemporaryDirectory() as directory:
            for name in bundle_runtime.REQUIRED_FILES:
                if Path(name).parent == Path("tools") and name.endswith(".py"):
                    shutil.copy(ROOT / name, directory)
            script = ["-I", "-c", f"import sys; sys.path.insert(0, {directory!r}); import locomo_usb_sync as l; l.build_parser()"]
            done = subprocess.run([sys.executable, *script], capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
        said = io.StringIO()
        with mock.patch.object(locomo, "open_transport"), contextlib.redirect_stdout(said), \
                mock.patch.object(locomo, "sync_library", side_effect=locomo.SyncError(say.OFF)):
            self.assertEqual(locomo.main(["--favorites", "--progress-json"]), 1)
        self.assertEqual(json.loads(said.getvalue()), {"event": "error", "error": say.OFF})

    def test_a_tool_built_before_this_still_gets_words(self):
        self.assertEqual(say.refusal(1, b"log: LIBUSB_ERROR_PIPE\n"), say.OLD_HOST)
        self.assertIsNone(say.refusal(1, "log: LIBUSB_ERROR_NO_DEVICE"))
        self.assertIsNone(say.refusal(0, "LIBUSB_ERROR_PIPE"))
        self.assertIsNone(say.needed("touch_xy 0x1\n--- open log ---\nusb_access 0x0\n"))

    def test_the_screen_tools_stop_at_the_start(self):
        for script, args in (("tools/ladybird_device_eval.py", ["--location", "0x04100000", "--out", BUILD.name]),
                             ("tools/ui_eval/run_device_eval.py", ["--location", "0x04100000", "--artifacts-dir", BUILD.name])):
            for word, sentence in ((OFF, say.OFF), (PAD, say.PRIVATE)):
                done = Phone(word).run(sys.executable, ROOT / script, *args, "--fogona-host", FOGONA)
                self.assertEqual(done.returncode, say.REFUSED, done.stderr)
                self.assertIn(sentence, done.said[-1])
                self.assertFalse([r for r in done.requests if r.startswith("40 54")], "it touched the phone")


if __name__ == "__main__":
    unittest.main()
