#!/usr/bin/env python3
"""Unit tests for tools/violet_dev.py (zero hardware or network required)."""

from __future__ import annotations

import io
import json
import os
import plistlib
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import build_initfs  # noqa: E402
import vbundle  # noqa: E402
import violet_dev as vd  # noqa: E402


def make_ioreg_plist(entries: list[dict]) -> bytes:
    """Wrap USB device dicts in an IOKit-shaped XML plist tree."""
    root = [
        {
            "IORegistryEntryName": "Root",
            "IORegistryEntryChildren": [
                {
                    "IORegistryEntryName": "AppleUSBHostController@04000000",
                    "IORegistryEntryChildren": entries,
                }
            ],
        }
    ]
    return plistlib.dumps(root, fmt=plistlib.FMT_XML)


class TestCliParsing(unittest.TestCase):
    def setUp(self) -> None:
        self.parser = vd.build_parser()

    def test_mac_subcommand_defaults_and_options(self) -> None:
        args = self.parser.parse_args(["mac", "missions"])
        self.assertEqual(args.command, "mac")
        self.assertEqual(args.app, "missions")
        self.assertFalse(args.release)
        self.assertFalse(args.dry_run)
        self.assertIsNone(args.scene)

        args2 = self.parser.parse_args(
            [
                "mac",
                "missions",
                "--release",
                "--scene",
                "detail",
                "--screenshot",
                "/tmp/out.ppm",
                "--dry-run",
            ]
        )
        self.assertTrue(args2.release)
        self.assertEqual(args2.scene, "detail")
        self.assertEqual(args2.screenshot, Path("/tmp/out.ppm"))
        self.assertTrue(args2.dry_run)

    def test_push_subcommand(self) -> None:
        args = self.parser.parse_args(
            ["push", "calculator", "--location", "0x04100000", "--dry-run"]
        )
        self.assertEqual(args.command, "push")
        self.assertEqual(args.app, "calculator")
        self.assertEqual(args.location, "0x04100000")
        self.assertEqual(args.mode, "bundle")
        self.assertTrue(args.dry_run)

        args_data = self.parser.parse_args(
            ["push", "calculator", "--mode", "data", "--data-path", "dev/calc"]
        )
        self.assertEqual(args_data.mode, "data")
        self.assertEqual(args_data.data_path, "dev/calc")

    def test_handset_subcommand(self) -> None:
        args = self.parser.parse_args(
            [
                "handset",
                "--branches",
                "feat-a, feat-b",
                "--serial",
                "ZL8326V44M",
                "--location",
                "0x04100000",
                "--build-only",
                "--dry-run",
            ]
        )
        self.assertEqual(args.command, "handset")
        self.assertEqual(vd.parse_branches_arg(args.branches), ["feat-a", "feat-b"])
        self.assertEqual(args.serial, "ZL8326V44M")
        self.assertEqual(args.location, "0x04100000")
        self.assertTrue(args.build_only)
        self.assertTrue(args.dry_run)

    def test_list_devices_subcommand(self) -> None:
        args = self.parser.parse_args(["list-devices", "--all", "--json"])
        self.assertEqual(args.command, "list-devices")
        self.assertTrue(args.all)
        self.assertTrue(args.json)


class TestIoregUsbParsing(unittest.TestCase):
    def test_decode_and_format_location_roundtrip(self) -> None:
        port, loc = vd.format_usb_location(4, [1])
        self.assertEqual(port, "4-1")
        self.assertEqual(loc, 0x04100000)
        self.assertEqual(vd.decode_usb_location(loc), (4, "4-1"))

        port2, loc2 = vd.format_usb_location(20, [2, 3])
        self.assertEqual(port2, "20-2.3")
        self.assertEqual(loc2, 0x14230000)
        self.assertEqual(vd.decode_usb_location(loc2), (20, "20-2.3"))

        self.assertEqual(vd.normalize_location_selector("0x04100000"), "0x04100000")
        self.assertEqual(vd.normalize_location_selector("4-1"), "0x04100000")
        self.assertEqual(vd.normalize_location_selector("20-2.3"), "0x14230000")
        self.assertIsNone(vd.normalize_location_selector("not-a-location"))

    def test_parse_ioreg_xml_filters_and_deduplicates(self) -> None:
        xml = make_ioreg_plist(
            [
                # Non-Violet device should be ignored
                {
                    "idVendor": 0x05AC,
                    "idProduct": 0x12A8,
                    "USB Product Name": "iPhone",
                    "locationID": 0x01100000,
                },
                # Fogona #1 using USB Product Name
                {
                    "idVendor": 0x1209,
                    "idProduct": 0x0001,
                    "USB Product Name": "VioletOS Fogona",
                    "USB Serial Number": "ZL8326V44M",
                    "locationID": 0x04100000,
                },
                # Duplicate interface entry at same locationID should deduplicate
                {
                    "idVendor": 0x1209,
                    "idProduct": 0x0001,
                    "kUSBProductString": "VioletOS Fogona",
                    "locationID": 0x04100000,
                },
                # Fogona #2 falling back to IORegistryEntryName@addr
                {
                    "idVendor": 0x1209,
                    "idProduct": 0x0001,
                    "IORegistryEntryName": "VioletOS Fogona@14230000",
                    "locationID": 0x14230000,
                },
                # Moto G Pure device (excluded when fogona_only=True)
                {
                    "idVendor": 0x1209,
                    "idProduct": 0x0001,
                    "USB Product Name": "VioletOS Diagnostics",
                    "locationID": 0x02100000,
                },
            ]
        )

        fogona_only = vd.parse_ioreg_usb_plist(xml, fogona_only=True)
        self.assertEqual(len(fogona_only), 2)
        self.assertEqual(fogona_only[0].location_hex, "0x04100000")
        self.assertEqual(fogona_only[0].port, "4-1")
        self.assertEqual(fogona_only[0].serial, "ZL8326V44M")
        self.assertEqual(fogona_only[1].location_hex, "0x14230000")
        self.assertEqual(fogona_only[1].port, "20-2.3")

        all_violet = vd.parse_ioreg_usb_plist(xml, fogona_only=False)
        self.assertEqual(len(all_violet), 3)
        self.assertEqual(
            [d.product for d in all_violet],
            ["VioletOS Diagnostics", "VioletOS Fogona", "VioletOS Fogona"],
        )

    def test_select_fogona_device_single_ambiguous_and_targeted(self) -> None:
        d1 = vd.UsbDeviceInfo("VioletOS Fogona", "4-1", 0x04100000, bus=4)
        d2 = vd.UsbDeviceInfo("VioletOS Fogona", "20-2.3", 0x14230000, bus=20)

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("FOGONA_LOCATION", None)
            with self.assertRaises(vd.DeviceSelectionError):
                vd.select_fogona_device([])

            self.assertEqual(vd.select_fogona_device([d1]), d1)

            # Ambiguous with >1 device and no --location
            with self.assertRaisesRegex(vd.DeviceSelectionError, "Multiple VioletOS Fogona"):
                vd.select_fogona_device([d1, d2])

            # Targeted by hex location or BUS-PORT
            self.assertEqual(vd.select_fogona_device([d1, d2], location="0x14230000"), d2)
            self.assertEqual(vd.select_fogona_device([d1, d2], location="4-1"), d1)

            # Non-matching selector
            with self.assertRaisesRegex(vd.DeviceSelectionError, "0x09900000"):
                vd.select_fogona_device([d1], location="0x09900000")

    def test_list_devices_cli_json_and_text(self) -> None:
        d1 = vd.UsbDeviceInfo("VioletOS Fogona", "4-1", 0x04100000, bus=4, serial="ZL8326V44M")
        buf = io.StringIO()
        with mock.patch.object(vd, "list_fogona_devices", return_value=[d1]), redirect_stdout(buf):
            rc = vd.main(["list-devices", "--json"])
        self.assertEqual(rc, 0)
        parsed = json.loads(buf.getvalue())
        self.assertEqual(parsed[0]["location"], "0x04100000")
        self.assertEqual(parsed[0]["port"], "4-1")

        buf2 = io.StringIO()
        with mock.patch.object(vd, "list_fogona_devices", return_value=[]), redirect_stdout(buf2):
            rc2 = vd.main(["list-devices"])
        self.assertEqual(rc2, 1)
        self.assertIn("No VioletOS Fogona", buf2.getvalue())


class TestManifestWarningsAndPackaging(unittest.TestCase):
    def test_tmp_dotfile_warning_detected_for_missions(self) -> None:
        app = vd.discover_app(ROOT, "missions")
        self.assertEqual(app.name, "missions")
        self.assertEqual(app.package, "missions")
        self.assertIsNotNone(app.manifest)
        assert app.manifest is not None
        self.assertTrue(app.manifest.has_tmp_dotfiles)
        self.assertIn(".faceplate-ask", app.manifest.tmp)

        warnings = vd.manifest_image_only_warnings(app.name, app.manifest)
        self.assertTrue(any("tmp:" in w and "Origin::Image" in w and "boot.img" in w for w in warnings))

    def test_notes_package_name_discovery(self) -> None:
        app = vd.discover_app(ROOT, "notes")
        self.assertEqual(app.name, "notes")
        self.assertEqual(app.package, "faceplate-notes")
        self.assertIsNotNone(app.manifest)
        assert app.manifest is not None
        self.assertEqual(app.manifest.why, "It asks the agent on your Mac to write with you.")

    def test_clean_manifest_has_no_image_only_warnings(self) -> None:
        info = vd.parse_manifest_text("caps: net audio-out\n")
        self.assertFalse(info.has_tmp_dotfiles)
        self.assertEqual(vd.manifest_image_only_warnings("demo", info), [])

    def test_image_only_data_and_privileged_caps_warn(self) -> None:
        info = vd.parse_manifest_text(
            "caps: net system wifi-admin\n"
            "data: networks relay\n"
            "tmp: .ota-chunk .faceplate-open\n"
        )
        warnings = vd.manifest_image_only_warnings("settings", info)
        self.assertEqual(len(warnings), 3)
        self.assertIn(".ota-chunk", warnings[0])
        self.assertIn("Origin::Image", warnings[0])
        self.assertIn("networks, relay", warnings[1])
        self.assertIn("system, wifi-admin", warnings[2])

    def test_vmf1_envelope_matches_build_initfs(self) -> None:
        prog = b"\x7fELFdummy-aarch64-binary"
        manifest = "# comment\ncaps: net audio-out\ntmp: .faceplate-ask\n"
        got = vd.build_vmf1_envelope(prog, manifest)
        expected = build_initfs.envelope(manifest, prog)
        self.assertEqual(got, expected)
        self.assertTrue(got.endswith(b"VMF1"))
        mlen = struct.unpack("<H", got[-6:-4])[0]
        self.assertEqual(got[-6 - mlen : -6], b"caps: net audio-out\ntmp: .faceplate-ask\n")

    def test_why_line_validation_matches_build_initfs(self) -> None:
        prog = b"\x7fELFdummy-aarch64-binary"
        manifest = "caps: location\nwhy: Shows places, friends\u2019 picks \u00b7 near you.\n"
        info = vd.parse_manifest_text(manifest)
        self.assertEqual(info.why, "Shows places, friends\u2019 picks \u00b7 near you.")
        self.assertEqual(vd.build_vmf1_envelope(prog, manifest), build_initfs.envelope(manifest, prog))
        for bad in ("why:\n", f"why: {'a' * 97}\n", "why: emoji \U0001f680\n"):
            with self.assertRaises(vd.DevToolError):
                vd.parse_manifest_text(bad)

    def test_vbdl1_bundle_matches_vbundle_tool(self) -> None:
        elf = b"\x7fELF" + b"\xAB" * 1024
        manifest = "caps: net\n"
        got = vd.pack_vbdl1_bundle({"bin/demo": (elf, 0o755)}, entry="bin/demo", manifest_text=manifest)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "bin").mkdir()
            p = root / "bin" / "demo"
            p.write_bytes(elf)
            p.chmod(0o755)
            expected = vbundle.pack_bundle(root, "bin/demo", manifest, chunked=True)
        self.assertEqual(got, expected)
        self.assertTrue(got.startswith(b"VBDL1\0\0\0"))


class TestDryRunPlans(unittest.TestCase):
    def test_mac_dry_run_outputs_expected_cargo_command(self) -> None:
        out = io.StringIO()
        with redirect_stdout(out):
            rc = vd.main(["mac", "missions", "--scene", "detail", "--dry-run"])
        self.assertEqual(rc, 0)
        text = out.getvalue()
        self.assertIn("VIOLET_MAC_HOST=1", text)
        self.assertIn("MISSIONS_SCENE=detail", text)
        self.assertIn("cargo run --manifest-path", text)
        self.assertIn("-p missions", text)

    def test_push_dry_run_warns_on_tmp_and_shows_zero_reboot_plan(self) -> None:
        dev = vd.UsbDeviceInfo("VioletOS Fogona", "4-1", 0x04100000, bus=4)
        out = io.StringIO()
        err = io.StringIO()
        with (
            mock.patch.object(vd, "list_fogona_devices", return_value=[dev]),
            redirect_stdout(out),
            redirect_stderr(err),
        ):
            rc = vd.main(["push", "missions", "--dry-run"])
        self.assertEqual(rc, 0)
        self.assertIn("WARNING: 'missions' declares tmp: dot-files", err.getvalue())
        self.assertIn("Origin::Image", err.getvalue())
        stdout_text = out.getvalue()
        self.assertIn("aarch64-unknown-linux-musl", stdout_text)
        self.assertIn("--features violet/image-fonts", stdout_text)
        self.assertIn("vmf1 envelope:", stdout_text)
        self.assertIn("--location 0x04100000", stdout_text)
        self.assertIn("bundle-push=missions:", stdout_text)

    def test_push_data_mode_dry_run(self) -> None:
        out = io.StringIO()
        err = io.StringIO()
        with (
            mock.patch.object(vd, "list_fogona_devices", return_value=[]),
            redirect_stdout(out),
            redirect_stderr(err),
        ):
            rc = vd.main(
                ["push", "calculator", "--mode", "data", "--location", "0x04100000", "--dry-run"]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(err.getvalue(), "")
        stdout_text = out.getvalue()
        self.assertIn("data-push=dev/calculator", stdout_text)
        self.assertIn("--location 0x04100000", stdout_text)

    def test_handset_dry_run_build_only_and_flash_plan(self) -> None:
        out_bo = io.StringIO()
        with redirect_stdout(out_bo):
            rc = vd.main(["handset", "--branches", "feat-a,feat-b", "--build-only", "--dry-run"])
        self.assertEqual(rc, 0)
        text_bo = out_bo.getvalue()
        self.assertIn("merge branches: feat-a, feat-b", text_bo)
        self.assertIn("targets/moto-g-play-2024/build.py", text_bo)
        self.assertIn("flash: skipped (--build-only)", text_bo)

        out_fl = io.StringIO()
        with redirect_stdout(out_fl):
            rc2 = vd.main(
                [
                    "handset",
                    "--branches",
                    "feat-a",
                    "--serial",
                    "ZL8326V44M",
                    "--location",
                    "0x04100000",
                    "--dry-run",
                ]
            )
        self.assertEqual(rc2, 0)
        text_fl = out_fl.getvalue()
        self.assertIn("flash boot_a", text_fl)
        self.assertIn("-s ZL8326V44M", text_fl)
        self.assertIn("--location 0x04100000 status", text_fl)
        cmd_lines = [line.strip() for line in text_fl.splitlines() if line.startswith("  ")]
        self.assertTrue(cmd_lines)
        for line in cmd_lines:
            self.assertNotIn("set_active", line)
            self.assertNotIn("boot_b", line)
            self.assertNotIn("userdata", line)
            self.assertNotIn("misc", line)

    def test_handset_mocked_flash_refuses_wrong_serial_before_flashing(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            wt = Path(td) / "wt"
            out_dir = wt / "build" / "sel4" / "fogona"
            out_dir.mkdir(parents=True)
            (out_dir / "boot.img").write_bytes(b"ANDROID!" + b"\x00" * 4096)

            seen_fb: list[list[str]] = []

            def fake_fb(argv: list[str], *, timeout: int = 180) -> subprocess.CompletedProcess[str]:
                vd.validate_fastboot_command(argv)
                seen_fb.append(list(argv))
                if argv[1:] == ["devices"]:
                    return subprocess.CompletedProcess(argv, 0, "WRONG_SERIAL\tfastboot\n", "")
                return subprocess.CompletedProcess(argv, 0, "", "")

            out = io.StringIO()
            err = io.StringIO()
            with (
                mock.patch.object(vd, "prepare_integration_worktree", return_value="abc1234"),
                mock.patch.object(vd.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)),
                mock.patch.object(vd, "find_fastboot", return_value=Path("/usr/bin/fastboot")),
                mock.patch.object(vd, "_run_safe_fastboot", side_effect=fake_fb),
                redirect_stdout(out),
                redirect_stderr(err),
            ):
                rc = vd.main(
                    [
                        "handset",
                        "--worktree",
                        str(wt),
                        "--out",
                        str(out_dir),
                        "--serial",
                        "ZL8326V44M",
                    ]
                )
            self.assertEqual(rc, 2)
            self.assertIn("ZL8326V44M", err.getvalue())
            # Must have stopped after `fastboot devices` without ever flashing
            self.assertEqual(seen_fb, [["/usr/bin/fastboot", "devices"]])

    def test_push_mocked_end_to_end_bundle_and_vmf1(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            app_dir = repo / "apps" / "open" / "demo"
            app_dir.mkdir(parents=True)
            (repo / "apps" / "Cargo.toml").write_text('[workspace]\nmembers = ["open/demo"]\n')
            (app_dir / "Cargo.toml").write_text('[package]\nname = "demo"\nversion = "0.1.0"\n')
            (app_dir / "app.txt").write_text("Demo App\n")
            (app_dir / "manifest.txt").write_text("caps: net\ntmp: .faceplate-ask\n")

            cargo_target = repo / "build" / "open-cargo"
            elf_path = cargo_target / vd.AARCH64_MUSL_TARGET / "release" / "demo"
            elf_path.parent.mkdir(parents=True)
            fake_elf = b"\x7fELF" + b"\x11" * 256
            elf_path.write_bytes(fake_elf)

            dev = vd.UsbDeviceInfo("VioletOS Fogona", "4-1", 0x04100000, bus=4)
            pushed: list[tuple[list[str], bytes]] = []

            def fake_run(cmd, **kwargs):
                if "bundle-push=" in cmd[-1]:
                    pushed.append((list(cmd), kwargs["input"]))
                    return subprocess.CompletedProcess(cmd, 0, b"Installed bundle /apps/demo\n", b"")
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            out = io.StringIO()
            err = io.StringIO()
            with (
                mock.patch.object(vd, "list_fogona_devices", return_value=[dev]),
                mock.patch.object(vd, "ensure_fogona_host", return_value=Path("/tmp/fogona-host")),
                mock.patch.object(
                    vd,
                    "_load_aarch64_cargo_env",
                    return_value=(Path("/usr/bin/cargo"), {"CARGO_TARGET_DIR": str(cargo_target)}),
                ),
                mock.patch.object(vd.subprocess, "run", side_effect=fake_run),
                redirect_stdout(out),
                redirect_stderr(err),
            ):
                rc = vd.main(["--repo", str(repo), "push", "demo"])

            self.assertEqual(rc, 0)
            self.assertIn("WARNING: 'demo' declares tmp: dot-files (.faceplate-ask)", err.getvalue())
            self.assertEqual(len(pushed), 1)
            cmd, payload = pushed[0]
            self.assertEqual(
                cmd,
                ["/tmp/fogona-host", "--location", "0x04100000", "bundle-push=demo:Demo App"],
            )
            self.assertTrue(payload.startswith(b"VBDL1\0\0\0"))
            vmf1_file = repo / "build" / "violet-dev" / "demo.vmf1"
            self.assertTrue(vmf1_file.is_file())
            self.assertTrue(vmf1_file.read_bytes().endswith(b"VMF1"))


class TestBootASafetyInvariants(unittest.TestCase):
    def test_allowed_fastboot_commands_pass(self) -> None:
        for cmd in (
            ["fastboot", "devices"],
            ["fastboot", "-s", "ZL8326V44M", "getvar", "product"],
            ["fastboot", "-s", "ZL8326V44M", "getvar", "current-slot"],
            ["fastboot", "-s", "ZL8326V44M", "flash", "boot_a", "/tmp/boot.img"],
            ["fastboot", "-s", "ZL8326V44M", "reboot"],
        ):
            vd.validate_fastboot_command(cmd)

    def test_forbidden_partitions_always_raise_safety_error(self) -> None:
        forbidden = [
            "misc",
            "xbl",
            "xbl_a",
            "xbl_b",
            "abl",
            "abl_a",
            "abl_b",
            "tz",
            "tz_a",
            "tz_b",
            "userdata",
            "boot_b",
            "boot",
            "vbmeta",
            "vbmeta_a",
            "super",
            "metadata",
            "persist",
            "modem_a",
        ]
        for part in [*forbidden, "init_boot", "init_boot_b", "init_boot_a"]:
            with self.subTest(partition=part):
                with self.assertRaises(vd.SafetyError):
                    vd.validate_fastboot_command(
                        ["fastboot", "-s", "ZL8326V44M", "flash", part, "/tmp/boot.img"]
                    )

    def test_init_boot_partitions_always_refused_over_fastboot(self) -> None:
        for cmd in (
            ["fastboot", "-s", "ZL8326V44M", "flash", "init_boot_a", "/tmp/empty_init_boot.img"],
            ["fastboot", "-s", "ZL8326V44M", "flash", "init_boot_b", "/tmp/empty_init_boot.img"],
            ["fastboot", "-s", "ZL8326V44M", "erase", "init_boot_a"],
            ["fastboot", "-s", "ZL8326V44M", "erase", "init_boot_b"],
        ):
            with self.subTest(cmd=cmd):
                with self.assertRaises(vd.SafetyError):
                    vd.validate_fastboot_command(cmd)
        with tempfile.TemporaryDirectory() as td:
            plan = vd.build_handset_plan(ROOT, serial="ZL8326V44M", out_dir=Path(td))
            self.assertEqual(
                plan["flash_steps"],
                [
                    ["fastboot", "devices"],
                    ["fastboot", "-s", "ZL8326V44M", "getvar", "product"],
                    ["fastboot", "-s", "ZL8326V44M", "getvar", "current-slot"],
                    ["fastboot", "-s", "ZL8326V44M", "flash", "boot_a", str(Path(td).resolve() / "boot.img")],
                    ["fastboot", "-s", "ZL8326V44M", "reboot"],
                ],
            )
            with self.assertRaises(SystemExit):
                vd.build_parser().parse_args(["handset", "--stub-init-boot-a"])

    def test_forbidden_verbs_and_missing_serial_raise_safety_error(self) -> None:
        bad_cmds = [
            ["fastboot", "-s", "ZL8326V44M", "set_active", "b"],
            ["fastboot", "-s", "ZL8326V44M", "set_active", "a"],
            ["fastboot", "-s", "ZL8326V44M", "erase", "userdata"],
            ["fastboot", "-s", "ZL8326V44M", "erase", "boot_a"],
            ["fastboot", "-s", "ZL8326V44M", "format", "userdata"],
            ["fastboot", "-s", "ZL8326V44M", "flashall"],
            ["fastboot", "-s", "ZL8326V44M", "oem", "unlock"],
            ["fastboot", "-s", "ZL8326V44M", "flashing", "unlock"],
            ["fastboot", "flash", "boot_a", "/tmp/boot.img"],  # missing -s SERIAL
            ["fastboot", "reboot"],  # missing -s SERIAL
            ["fastboot", "-s", "ZL8326V44M", "reboot", "bootloader"],
            ["fastboot", "-s", "ZL8326V44M", "getvar", "all"],
        ]
        for cmd in bad_cmds:
            with self.subTest(cmd=cmd):
                with self.assertRaises(vd.SafetyError):
                    vd.validate_fastboot_command(cmd)

    def test_verify_fastboot_serial_requires_exact_match(self) -> None:
        devs = vd.parse_fastboot_devices("ZL8326V44M\tfastboot\nOTHER999\tfastboot\n")
        self.assertEqual(vd.verify_fastboot_serial(devs, expected_serial="ZL8326V44M"), "ZL8326V44M")

        # Ambiguous without --serial
        with self.assertRaises(vd.DeviceSelectionError):
            vd.verify_fastboot_serial(devs, expected_serial=None)

        # Partial prefix must NOT match
        with self.assertRaises(vd.DeviceSelectionError):
            vd.verify_fastboot_serial(devs, expected_serial="ZL8326")

        # Wrong state must NOT match
        unauth = vd.parse_fastboot_devices("ZL8326V44M\toffline\n")
        with self.assertRaises(vd.DeviceSelectionError):
            vd.verify_fastboot_serial(unauth, expected_serial="ZL8326V44M")

        # Single fastboot device auto-selected when expected_serial is None
        single = vd.parse_fastboot_devices("ZL8326V44M\tfastboot\n")
        self.assertEqual(vd.verify_fastboot_serial(single, expected_serial=None), "ZL8326V44M")

    def test_verify_fogona_slot_a(self) -> None:
        vd.verify_fogona_slot_a("product: fogona\nFinished.\n", "current-slot: a\nFinished.\n")
        with self.assertRaises(vd.SafetyError):
            vd.verify_fogona_slot_a("product: ellis\n", "current-slot: a\n")
        with self.assertRaises(vd.SafetyError):
            vd.verify_fogona_slot_a("product: fogona\n", "current-slot: b\n")

    def test_parse_fogona_status(self) -> None:
        healthy = (
            "VioletOS Fogona status\n"
            "open_fault0 0x0\n"
            "last_fault0 0x0\n"
            "reboot_error 0\n"
            "--- open log ---\n"
            "home: shown\n"
        )
        res = vd.parse_fogona_status(healthy)
        self.assertTrue(res.ok)
        self.assertTrue(res.home_seen)
        self.assertEqual(res.faults, {})

        faulted = (
            "open_fault0 0x1\n"
            "last_fault0 0x0\n"
            "--- open log ---\n"
            "home: shown\n"
        )
        res_bad = vd.parse_fogona_status(faulted)
        self.assertFalse(res_bad.ok)
        self.assertEqual(res_bad.faults, {"open_fault0": "0x1"})


class TestIntegrationWorktree(unittest.TestCase):
    def _git(self, cwd: Path, *args: str) -> str:
        env = dict(
            os.environ,
            GIT_AUTHOR_NAME="Test",
            GIT_AUTHOR_EMAIL="test@example.com",
            GIT_COMMITTER_NAME="Test",
            GIT_COMMITTER_EMAIL="test@example.com",
        )
        proc = subprocess.run(
            ["git", *args],
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        return proc.stdout.strip()

    def test_detached_worktree_merges_branches_cleanly_and_aborts_on_conflict(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base_dir = Path(td)
            repo = base_dir / "repo"
            repo.mkdir()
            self._git(repo, "init", "-b", "main")
            # violet_dev's own merge commits need an identity; a CI runner has none.
            self._git(repo, "config", "user.name", "Test")
            self._git(repo, "config", "user.email", "test@example.com")
            (repo / "base.txt").write_text("base\n", encoding="utf-8")
            self._git(repo, "add", "base.txt")
            self._git(repo, "commit", "-m", "init")

            # Branch 1
            self._git(repo, "checkout", "-b", "feat-a")
            (repo / "a.txt").write_text("from a\n", encoding="utf-8")
            self._git(repo, "add", "a.txt")
            self._git(repo, "commit", "-m", "add a")

            # Branch 2
            self._git(repo, "checkout", "main")
            self._git(repo, "checkout", "-b", "feat-b")
            (repo / "b.txt").write_text("from b\n", encoding="utf-8")
            self._git(repo, "add", "b.txt")
            self._git(repo, "commit", "-m", "add b")

            # Conflicting branch
            self._git(repo, "checkout", "main")
            self._git(repo, "checkout", "-b", "feat-conflict")
            (repo / "a.txt").write_text("conflicting a\n", encoding="utf-8")
            self._git(repo, "add", "a.txt")
            self._git(repo, "commit", "-m", "conflict a")
            self._git(repo, "checkout", "main")

            wt = base_dir / "wt-handset"
            head = vd.prepare_integration_worktree(repo, wt, "main", ["feat-a", "feat-b"])
            self.assertTrue(len(head) >= 7)
            self.assertEqual((wt / "a.txt").read_text(encoding="utf-8"), "from a\n")
            self.assertEqual((wt / "b.txt").read_text(encoding="utf-8"), "from b\n")
            # Main repo remained completely untouched on main
            self.assertFalse((repo / "a.txt").exists())
            self.assertFalse((repo / "b.txt").exists())

            # Updating existing worktree with conflict raises cleanly and aborts merge
            with self.assertRaisesRegex(vd.DevToolError, "Merge conflict"):
                vd.prepare_integration_worktree(repo, wt, "main", ["feat-a", "feat-conflict"])
            # Worktree should not be left mid-merge
            status = self._git(wt, "status", "--porcelain")
            self.assertEqual(status, "")


if __name__ == "__main__":
    unittest.main()
