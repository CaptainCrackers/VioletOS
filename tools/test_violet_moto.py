"""Exercise installation ordering with the real CLI and fake device edges."""
import contextlib
import importlib.machinery
import importlib.util
import io
from pathlib import Path
from types import SimpleNamespace
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
loader = importlib.machinery.SourceFileLoader("violet_moto", str(ROOT / "violet-moto"))
spec = importlib.util.spec_from_loader(loader.name, loader)
moto = importlib.util.module_from_spec(spec)
loader.exec_module(moto)


class InstallationStorageCheck(unittest.TestCase):
    def test_volume_creation_requires_explicit_phone_and_checks_again(self):
        with patch.object(moto, "fastboot") as run:
            with self.assertRaises(moto.CliError):
                moto.storage(SimpleNamespace(serial=None, apply=True))
            with patch.object(moto, "require_device"), patch.object(moto, "expect"), patch.object(
                    moto, "getvar", side_effect=[None, "yes"]):
                with self.assertRaisesRegex(moto.CliError, "Storage changed"):
                    moto.storage_locked("fixture", True)
            run.assert_not_called()

    def test_remote_failure_with_success_exit_code(self):
        for message in ("Partition not found", "Read failed"):
            response = SimpleNamespace(returncode=0, stdout=f"getvar:is-logical:violetdata  FAILED (remote: '{message}')\n")
            with patch.object(moto, "fastboot", return_value=response):
                if message == "Partition not found":
                    self.assertIsNone(moto.getvar("test-phone", "is-logical:violetdata", allow_missing_partition=True))
                else:
                    with self.assertRaises(moto.CliError):
                        moto.getvar("test-phone", "is-logical:violetdata", allow_missing_partition=True)

    def install(self, check=None, *, apply=True, chain=None):
        args = SimpleNamespace(serial="test-phone", slot="a", command="flash", image=Path("release.img"),
                               apply=apply, sha256=None, publisher_mode="skip")
        events = []
        def preflight(*args, **kwargs):
            events.append(("preflight", kwargs))
            if check:
                raise check
        def check_chain(*args, **kwargs):
            events.append(("chain", kwargs))
            if chain or check:
                raise chain or check
        with contextlib.ExitStack() as stack:
            for name, value in {
                "installation_lock": lambda *a: contextlib.nullcontext(),
                "require_device": lambda serial: events.append(("device", serial)) or serial,
                "check_boot_slot": lambda *a: False,
                "stage_image": lambda *a: (Path("staged.img"), 100, "digest"),
                "partition_size": lambda *a: 200,
                "run_reset_image": preflight,
                "inspect_installation": check_chain,
                "flash_partition": lambda *a: events.append(("flash", a)),
                "fastboot": lambda *a: events.append(("fastboot", a)),
            }.items():
                stack.enter_context(patch.object(moto, name, value))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            try:
                moto.boot_or_flash(args)
            except (moto.CliError, OSError) as error:
                return events, error
        return events, None

    def test_fastboot_write_failure_with_success_exit_never_continues(self):
        result = SimpleNamespace(returncode=0, stdout="FAILED (remote: 'write error')")
        with patch.object(moto.subprocess, "run", return_value=result):
            with self.assertRaises(moto.CliError):
                moto.flash_partition("test-phone", "boot_a", Path("image"))

    def test_incomplete_boot_chain_blocks_boot_write(self):
        events, error = self.install(chain=moto.CliError("missing recovery_b"))
        self.assertIsInstance(error, moto.CliError)
        self.assertEqual([e[0] for e in events], ["device", "chain"])

    def test_ambiguous_temporary_diagnostic_blocks_before_log_or_reboot(self):
        with contextlib.ExitStack() as stack:
            run = stack.enter_context(patch.object(moto.subprocess, "run", side_effect=[
                SimpleNamespace(returncode=0),
                SimpleNamespace(returncode=0, stdout="VioletOS Fogona location=0x11100000 port=1\n"
                                "VioletOS Fogona location=0x22200000 port=2\n"),
            ]))
            stack.enter_context(patch.object(moto, "require_device", return_value="test-phone"))
            stack.enter_context(patch.object(moto, "fastboot"))
            reboot = stack.enter_context(patch.object(moto.subprocess, "Popen"))
            stack.enter_context(patch.dict(moto.os.environ, {"FOGONA_LOCATION": "0xdeadbeef"}))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            with self.assertRaisesRegex(moto.CliError, "exclusively identify"):
                moto.run_reset_image("test-phone", "/tmp/example", None, apply=False, check_storage=True)
            self.assertNotIn("FOGONA_LOCATION", run.call_args.kwargs["env"])
            reboot.assert_not_called()

    def test_missing_storage_blocks_installation(self):
        events, error = self.install(moto.CliError("NO VIOLETDATA"))
        self.assertIsInstance(error, moto.CliError)
        self.assertEqual([e[0] for e in events], ["device", "chain"])

    def test_unavailable_diagnostic_blocks_installation(self):
        events, error = self.install(OSError("USB disconnected"))
        self.assertIsInstance(error, OSError)
        self.assertFalse(any(e[0] == "flash" for e in events))

    def test_valid_storage_rechecks_device_then_installs(self):
        events, error = self.install()
        self.assertIsNone(error)
        self.assertEqual([e[0] for e in events], ["device", "chain", "device", "flash", "fastboot"])
        self.assertEqual(events[1][1]["slot"], "a")
        self.assertEqual(events[-1][1], ("-s", "test-phone", "reboot"))

    def test_dry_run_never_boots_or_flashes(self):
        events, error = self.install(apply=False)
        self.assertIsNone(error)
        self.assertEqual([e[0] for e in events], ["device"])

    def test_preflight_builds_read_only_mode_and_returns_failure_to_fastboot(self):
        with contextlib.ExitStack() as stack:
            run = stack.enter_context(patch.object(moto.subprocess, "run", side_effect=[
                SimpleNamespace(returncode=0),
                SimpleNamespace(returncode=0, stdout="VioletOS Fogona location=0x11100000 (286261248) port=1-1\n"),
                SimpleNamespace(returncode=0, stdout="reset failed: NO VIOLETDATA 0x0\nreset result 0x0\n"),
            ]))
            stack.enter_context(patch.object(moto, "require_device", return_value="test-phone"))
            boot = stack.enter_context(patch.object(moto, "fastboot"))
            reboot = stack.enter_context(patch.object(moto.subprocess, "Popen"))
            returned = stack.enter_context(patch.object(moto, "wait_for_bootloader"))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
            with self.assertRaisesRegex(moto.CliError, "incompletely provisioned"):
                moto.run_reset_image("test-phone", "/tmp/example", None, apply=False, check_storage=True)
            build = run.call_args_list[0].args[0]
            self.assertIn("--check-storage", build)
            self.assertNotIn("--apply", build)
            self.assertNotIn("--userdata-bytes", build)
            self.assertEqual(boot.call_args.args[:3], ("-s", "test-phone", "boot"))
            self.assertEqual(reboot.call_args.args[0][-3:], ["--location", "0x11100000", "reboot-bootloader"])
            returned.assert_called_once_with("test-phone")

    def test_storage_check_cannot_enable_formatting(self):
        with patch.object(moto.subprocess, "run") as run:
            with self.assertRaises(moto.CliError):
                moto.run_reset_image("test-phone", "/unused", None, apply=True, check_storage=True)
            run.assert_not_called()


class FactoryPreflight(unittest.TestCase):
    def report(self):
        names = [f"{name}_{side}" for side in ("a", "b") for name in
                 ("xbl", "xbl_config", "tz", "rpm", "hyp", "keymaster", "prov",
                  "abl", "uefisecapp", "devcfg", "qupfw", "storsec")]
        image = bytearray(4096)
        image[56:60] = b"ARM\x64"
        image[64:72] = b"FGIMAGE1"
        image[72:104] = bytes([1]) * 32
        return {"storage": "dedicated", "fastboot": {
            "slot-successful:a": "yes", "slot-successful:b": "yes",
            "slot-unbootable:a": "no", "slot-unbootable:b": "no"},
            "firmware_verified": ["a", "b"],
            "parts": [{"name": name, "status": "factory-prefix-match"} for name in names] +
                     [{"name": f"boot_{side}", "image_head": image.hex()} for side in ("a", "b")]}

    def check(self, report, *, initialize=False, slot=None, firmware=Path("factory.zip")):
        class RepairError(Exception):
            pass
        calls = []
        def inspect(value, **kwargs):
            calls.append(kwargs)
            if value["storage"] != "dedicated":
                raise RepairError("dedicated storage required")
        if not initialize:
            sys.path.insert(0, str(ROOT / "tools"))
            import fogona_factory
            with patch.object(fogona_factory.repair, "inspect_report", side_effect=inspect):
                try:
                    fogona_factory.require_handoff_state(report)
                except (RepairError, fogona_factory.repair.RepairError) as exc:
                    raise moto.CliError(str(exc)) from exc
            return calls
        module = SimpleNamespace(probe=lambda *a, **k: report, installer=lambda: None,
                                 factory_images=lambda f: {"fixture": True},
                                 inspect_report=inspect, RepairError=RepairError, valid_header=lambda *args: True)
        with patch.dict(sys.modules, {"fogona_repair": module}):
            moto.inspect_installation("test-phone", "/tmp/report", slot=slot, firmware=firmware,
                                     initialize=initialize)
        return calls

    def test_factory_install_requires_serial_and_release_before_usb(self):
        for serial, release in [(None, Path("official.vota")), ("fixture", None)]:
            with patch.object(moto, "require_device") as device, self.assertRaises(moto.CliError):
                moto.boot_or_flash(SimpleNamespace(factory_initialize=True, serial=serial, release_bundle=release))
            device.assert_not_called()

    def test_first_install_accepts_only_active_a_with_pinned_source(self):
        report = self.report()
        report["fastboot"]["current-slot"] = "a"
        with self.assertRaisesRegex(moto.CliError, "blank boot_b"):
            self.check(report, initialize=True, slot="a")
        report["fastboot"]["slot-successful:b"] = "no"
        report["verified_ranges"] = ["boot_b"]
        self.assertEqual(self.check(report, initialize=True, slot="a"),
                         [{"require_dedicated": True, "install_slot": "a", "factory_initialize": True}])
        report["fastboot"]["current-slot"] = "b"
        with self.assertRaisesRegex(moto.CliError, "slot A active"):
            self.check(report, initialize=True, slot="a")
        report["fastboot"]["current-slot"] = "a"
        with self.assertRaisesRegex(moto.CliError, "verified factory ZIP"):
            self.check(report, initialize=True, slot="a", firmware=None)

    def test_factory_requires_dedicated_storage(self):
        report = self.report()
        report["storage"] = "legacy"
        with self.assertRaisesRegex(moto.CliError, "dedicated"):
            self.check(report)

    def test_factory_requires_successful_both_slots(self):
        for slot in ("a", "b"):
            report = self.report()
            report["fastboot"][f"slot-successful:{slot}"] = "no"
            with self.assertRaisesRegex(moto.CliError, "successful boot"):
                self.check(report)

    def test_factory_requires_full_bootloader_comparison(self):
        report = self.report()
        report["firmware_verified"].pop()
        with self.assertRaisesRegex(moto.CliError, "Quarantine"):
            self.check(report)

    def test_factory_rejects_android_or_missing_violet_build_stamp(self):
        report = self.report()
        report["parts"][-1]["image_head"] = bytes(4096).hex()
        with self.assertRaisesRegex(moto.CliError, "VioletOS Image build stamp"):
            self.check(report)

    def test_factory_passes_complete_report_to_strict_storage_inspector(self):
        self.assertEqual(self.check(self.report()), [{"require_dedicated": True}])


if __name__ == "__main__":
    unittest.main()
