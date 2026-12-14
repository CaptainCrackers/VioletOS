#!/usr/bin/env python3
"""Independent Red-Team adversarial verification suite for VioletOS release & CI pipelines.

Covers four invariant classes without touching live Apple notarization or production R2:
  1. Reproducibility & leak invariants (/Users leaks, deterministic archives, Mach-O parity, guest cpio/ELF scans).
  2. Cache-key soundness & invalidation (CompileCAS C/Rust/Swift/ar/SDK/headers/link-arg, Shield lock/override, xcodegen).
  3. Signing, Sparkle fail-closed, Emulator manifest, and cryptographic SigV4 Mock-S3 atomic R2 ordering invariants.
  4. Optional live-artifact & end-to-end pipeline audit behind /tmp/violet-speed-cpu.lock (`--audit-artifacts`, `--e2e-bench`).
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import datetime
import fcntl
import hashlib
import hmac
import http.server
import importlib.util
import io
import json
import os
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import xml.etree.ElementTree as ET
from pathlib import Path
from unittest import mock

TOOLS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TOOLS_DIR.parent
MAC_SCRIPTS = REPO_ROOT / "companion" / "mac" / "scripts"
IMG_PACKAGES = REPO_ROOT / "image" / "packages"

sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(MAC_SCRIPTS))
sys.path.insert(0, str(IMG_PACKAGES))

import assemble_release_app as ara  # noqa: E402
import boot_manifest  # noqa: E402
import bundle_emulator as be  # noqa: E402
import generate_appcast  # noqa: E402
import mac_build_utils as mbu  # noqa: E402
import ota_bundle  # noqa: E402
import publish_ota  # noqa: E402
import publish_r2  # noqa: E402
import run_unit_tests as rut  # noqa: E402
import rustc_wrapper  # noqa: E402
import scan_macos_bundle as smb  # noqa: E402
import shield_models as sm  # noqa: E402
import sign as qsign  # noqa: E402
import sign_and_notarize_macos as snm  # noqa: E402
import sparkle_framework as sf  # noqa: E402
import violet_build_cas as vbc  # noqa: E402

CPU_LOCK_PATH = Path("/tmp/violet-speed-cpu.lock")
# Set by --audit-artifacts. Without it (make test-unit) nothing under build/ is
# judged: an image left by an older branch would fail a change that is sound.
AUDIT_BUILT_IMAGES = False


def _make_thin_arm64_exe(dst: Path, c_src: bytes = b"int main(void) { return 0; }\n") -> None:
    if sys.platform != "darwin":
        raise unittest.SkipTest("needs the macOS toolchain to build a Mach-O")
    dst.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["/usr/bin/cc", "-arch", "arm64", "-x", "c", "-", "-o", str(dst)],
        input=c_src,
        check=True,
        capture_output=True,
    )


def _make_minimal_app(root: Path, *, name: str = "Violet Agent.app", extra_info: dict | None = None) -> Path:
    app = root / name
    macos = app / "Contents" / "MacOS"
    res = app / "Contents" / "Resources"
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    _make_thin_arm64_exe(macos / "VioletAgent")
    helpers = app / "Contents" / "Helpers"
    helpers.mkdir(parents=True, exist_ok=True)
    _make_thin_arm64_exe(helpers / "node")  # the scan requires the bundled Node
    info = {
        "CFBundleIdentifier": "com.immortal.violet.agent",
        "CFBundleExecutable": "VioletAgent",
        "CFBundleShortVersionString": "1.3.0",
        "CFBundleVersion": "8",
        "LSMinimumSystemVersion": "15.0",
    }
    if extra_info:
        info.update(extra_info)
    (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
    return app


def _read_cpio_newc_entries(cpio_path: Path) -> list[dict]:
    """Parse ASCII newc/crc cpio headers (`070701`/`070702`) for determinism checks."""
    data = cpio_path.read_bytes()
    pos = 0
    entries: list[dict] = []
    while pos + 110 <= len(data):
        magic = data[pos : pos + 6]
        if magic not in (b"070701", b"070702"):
            raise AssertionError(f"Invalid cpio magic at {pos}: {magic!r}")
        hdr = data[pos : pos + 110].decode("ascii")
        fields = [int(hdr[6 + i * 8 : 6 + (i + 1) * 8], 16) for i in range(13)]
        uid, gid, nlink, mtime, filesize, namesize = fields[2], fields[3], fields[4], fields[5], fields[6], fields[11]
        name_start = pos + 110
        name_raw = data[name_start : name_start + namesize]
        name = name_raw.rstrip(b"\x00").decode("utf-8", "replace")
        pos = ((name_start + namesize + 3) // 4) * 4
        if name == "TRAILER!!!":
            break
        entries.append({"name": name, "uid": uid, "gid": gid, "mtime": mtime, "filesize": filesize, "nlink": nlink})
        pos = ((pos + filesize + 3) // 4) * 4
    return entries


class UsbTestImageTests(unittest.TestCase):
    """VIOLET_TEST_USB_PROMPTS lets a computer answer the phone's own questions: never by
    default and never in a release (targets/moto-g-play-2024/usb_access.h)."""

    BOARD = REPO_ROOT / "targets/moto-g-play-2024"

    def defines(self, **environ):
        spec = importlib.util.spec_from_file_location("violet_fogona_build_usb", self.BOARD / "build.py")
        build = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(build)
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            return build.usb_test_defines(environ), said.getvalue()

    def test_only_a_build_that_asks_for_it_has_it_and_a_release_cannot(self) -> None:
        for environ in ({}, {"VIOLET_TEST_USB_PROMPTS": ""}, {"VIOLET_TEST_USB_PROMPTS": "0"},
                        {"VIOLET_RELEASE": "1"}, {"VIOLET_RELEASE": "1", "VIOLET_TEST_USB_PROMPTS": "0"}):
            self.assertEqual(self.defines(**environ), ([], ""), environ)
        defines, said = self.defines(VIOLET_TEST_USB_PROMPTS="1")
        self.assertEqual(defines, ["-DFOGONA_USB_TEST_PROMPTS"])
        self.assertIn("TEST IMAGE", said)
        with self.assertRaisesRegex(SystemExit, "release"):
            self.defines(VIOLET_TEST_USB_PROMPTS="1", VIOLET_RELEASE="1")
        for other in ("yes", "true", "2", " 1"):
            with self.assertRaises(SystemExit):
                self.defines(VIOLET_TEST_USB_PROMPTS=other)

    def test_nothing_else_can_turn_it_on(self) -> None:
        tracked = subprocess.run(["git", "-C", str(REPO_ROOT), "grep", "-l", "FOGONA_USB_TEST_PROMPTS"],
                                 capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual(sorted(set(tracked) - {"tools/test_release_invariants.py"}),
                         ["targets/moto-g-play-2024/build.py", "targets/moto-g-play-2024/usb_access.h"])
        with tempfile.TemporaryDirectory() as tmp:
            for flags, want in ([], "0"), (["-DFOGONA_USB_TEST_PROMPTS"], "1"):
                source = Path(tmp) / "image.c"
                source.write_text('#include "usb_access.h"\n#include <stdio.h>\n'
                                  'int main(void) { static unsigned char text[4096]; '
                                  'fg_usb_health_text(text, sizeof text, &(struct fg_usb_health){0}); '
                                  'return printf("%d %s", FG_USB_TEST_IMAGE, text) < 0; }\n')
                subprocess.run(["cc", "-O2", *flags, "-I", str(self.BOARD), str(source), "-o", f"{tmp}/image"], check=True)
                said = subprocess.run([f"{tmp}/image"], capture_output=True).stdout
                self.assertTrue(said.startswith(want.encode()) and (ota_bundle.TEST_MARK in said) == (want == "1"))
                self.assertEqual(ota_bundle.TEST_MARK in Path(f"{tmp}/image").read_bytes(), want == "1")

    def test_the_release_key_signs_no_test_image(self) -> None:
        note = ota_bundle.VERSION_NOTE + struct.pack("<2I", 3, 3 ^ 0xFFFFFFFF)
        plain, marked = b"Z" * 64 + note, b"Z" * 64 + note + ota_bundle.TEST_MARK + b"\n"
        with tempfile.TemporaryDirectory() as tmp:
            key = ota_bundle.sign.developer_key(Path(tmp))
            point = ota_bundle.sign.public_point(key)

            def signer(key_id):
                return ota_bundle.sign.Signer("qemu", key_id, {key_id: point}, private=key)
            for key_id, image in ((1, plain), (2, plain), (2, marked)):
                data = ota_bundle.bundle(signer(key_id), 3, ota_bundle.LAYOUT_QEMU, image)
                self.assertEqual(ota_bundle.verify(data, {key_id: point}, "qemu"), 3)
            with self.assertRaisesRegex(ValueError, "test image"):
                ota_bundle.bundle(signer(1), 3, ota_bundle.LAYOUT_QEMU, marked)
            # the command a release is signed with: it says so and leaves nothing behind
            for name in ota_bundle.QEMU_FILES:
                (Path(tmp) / name).write_bytes(marked)
            out = Path(tmp) / "release.vota"
            with mock.patch.object(ota_bundle.sign, "config", return_value=signer(1)), \
                    self.assertRaisesRegex(SystemExit, "test image"):
                ota_bundle.main(["qemu", "--image", tmp, "-o", str(out)])
            self.assertFalse(out.exists())

            # and publishing looks for itself, whoever signed
            (Path(tmp) / "boot.img").write_bytes(marked)
            (Path(tmp) / "package-keys.json").write_text("{}")
            for channel in ("rc", "prod"):
                with mock.patch.object(publish_ota.subprocess, "run") as run, self.assertRaisesRegex(SystemExit, "test image"):
                    publish_ota.main(["--channel", channel, "--build", tmp, "--version", "3"])
                run.assert_not_called()


class ReproducibilityAndLeakTests(unittest.TestCase):
    def test_scan_rejects_posix_user_leaks_and_allows_windows_docstring(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = _make_minimal_app(root)
            (app / "Contents" / "Resources" / "ntpath_doc.txt").write_text("C:/Users/Barney/example\n", encoding="utf-8")
            clean = smb.scan_bundle(
                app,
                expected_bundle_id="com.immortal.violet.agent",
                expected_arch="arm64",
                team_id="3UGCLFLDJ6",
                verify_signed=False,
                allow_resource_macho=False,
                extra_forbidden_terms=[],
            )
            self.assertTrue(clean["passed"], clean["problems"])

            # Adversarial chunk-boundary /Users/ string detection
            big = app / "Contents" / "Resources" / "chunk_leak.bin"
            pad = b"\x00" * ((4 << 20) - 5)
            big.write_bytes(pad + b"/Users/developer99/secret/repo")
            rep = smb.scan_bundle(
                app,
                expected_bundle_id="com.immortal.violet.agent",
                expected_arch="arm64",
                team_id="3UGCLFLDJ6",
                verify_signed=False,
                allow_resource_macho=False,
                extra_forbidden_terms=[],
            )
            self.assertFalse(rep["passed"])
            self.assertTrue(any("/Users/developer99" in p for p in rep["problems"]), rep["problems"])

    def test_scan_enforces_only_runner_in_third_party_cli_and_nested_dev_id(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            app = _make_minimal_app(Path(td))
            helpers = app / "Contents" / "Helpers"
            helpers.mkdir(parents=True, exist_ok=True)
            _make_thin_arm64_exe(
                helpers / "codex-aarch64",
                c_src=b'const char *p = "/Users/randomdev/workspace/codex"; int main(void){return p[0]==0;}\n',
            )
            rep = smb.scan_bundle(
                app,
                expected_bundle_id="com.immortal.violet.agent",
                expected_arch="arm64",
                team_id="3UGCLFLDJ6",
                verify_signed=False,
                allow_resource_macho=False,
                extra_forbidden_terms=[],
            )
            self.assertFalse(
                rep["passed"],
                "Third-party CLI containing /Users/randomdev (non-runner) must fail scan_bundle",
            )

        with tempfile.TemporaryDirectory() as td:
            app = _make_minimal_app(Path(td))
            nested_bundle = app / "Contents" / "Resources" / "Foo.bundle"
            (nested_bundle / "Contents").mkdir(parents=True)
            (nested_bundle / "Contents" / "Info.plist").write_text("<plist><dict/></plist>", encoding="utf-8")
            fake_dev_cs = {
                "identifier": "com.immortal.violet.agent",
                "format": "bundle",
                "flags": "CodeDirectory flags=0x10000(runtime)",
                "runtime": True,
                "adhoc": False,
                "authorities": ["Apple Development: Test Dev (3UGCLFLDJ6)"],
                "team_id": "3UGCLFLDJ6",
                "timestamp": "Dec 9, 2026",
            }
            fake_app_ents = {"com.apple.security.device.audio-input": True, "com.apple.security.device.camera": True}
            ok_sub = subprocess.CompletedProcess([], 0, stdout="", stderr="")
            with mock.patch.object(smb, "inspect_codesign_and_entitlements", return_value=(True, "", fake_dev_cs, fake_app_ents)), \
                 mock.patch.object(smb, "run_cmd", return_value=ok_sub):
                rep = smb.scan_bundle(
                    app,
                    expected_bundle_id="com.immortal.violet.agent",
                    expected_arch="arm64",
                    team_id="3UGCLFLDJ6",
                    verify_signed=True,
                    allow_resource_macho=False,
                    extra_forbidden_terms=[],
                )
            self.assertFalse(rep["passed"], "Nested bundle signed with non-Developer-ID cert must fail verify_signed")

    @unittest.skipUnless(sys.platform == "darwin", "compares with lipo and otool on macOS binaries")
    def test_macho_parser_parity_and_fat64_struct(self) -> None:
        # Compare in-process Mach-O parser against lipo + otool on real system binaries
        for cand in (Path("/usr/bin/true"), Path("/usr/bin/python3"), Path("/bin/ls")):
            if not cand.is_file():
                continue
            got = mbu.inspect_macho(cand)
            self.assertIsNotNone(got, f"Failed to parse {cand}")
            archs = subprocess.check_output(["/usr/bin/lipo", "-archs", str(cand)], text=True).split()
            self.assertEqual(got["archs"], archs)
            otool_out = subprocess.check_output(["/usr/bin/otool", "-L", str(cand)], text=True).splitlines()[1:]
            libs = [line.strip().split(" (")[0] for line in otool_out if line.strip() and not line.strip().startswith("/")]
            all_libs = [line.strip().split(" (")[0] for line in otool_out if line.strip()]
            self.assertEqual(got["libs"], all_libs)
            _ = libs

        # Negative test: Java .class sharing 0xCAFEBABE magic must return None
        with tempfile.TemporaryDirectory() as td:
            cls = Path(td) / "Hello.class"
            cls.write_bytes(b"\xca\xfe\xba\xbe\x00\x00\x00\x3d" + b"\x00" * 64)
            self.assertIsNone(mbu.inspect_macho(cls))

            # Construct valid FAT64 container (0xCAFEBABF, fat_arch_64 = 32 bytes per <mach-o/fat.h>)
            thin = Path(td) / "thin"
            _make_thin_arm64_exe(thin)
            thin_bytes = thin.read_bytes()
            fat64 = Path(td) / "fat64"
            slice_off = 4096
            header = struct.pack(">4sI", b"\xca\xfe\xba\xbf", 1) + struct.pack(
                ">iiQQII", 0x0100000C, 0, slice_off, len(thin_bytes), 14, 0
            )
            payload = header.ljust(slice_off, b"\x00") + thin_bytes
            fat64.write_bytes(payload)
            got_fat64 = mbu.inspect_macho(fat64)
            self.assertIsNotNone(got_fat64, "inspect_macho failed on valid 32-byte fat_arch_64 header")
            self.assertEqual(got_fat64["archs"], ["arm64"])

    def test_archive_c_reproducibility_across_builds(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            c_src = root / "mod.c"
            c_src.write_text("int violet_add(int a, int b) { return a + b; }\n", encoding="utf-8")
            cas = rut.CompileCAS(root / "cas")
            ar1 = root / "run1" / "libm.a"
            ar2 = root / "run2" / "libm.a"
            ok1, err1, hit1 = cas.archive_c("cc", [(c_src, ["-O2"])], ar1, cwd=root)
            self.assertTrue(ok1, err1)
            self.assertFalse(hit1)
            time.sleep(1.1)
            # Clear delivered dest and rebuild via fresh CAS disable vs fresh CAS dir to prove ar determinism
            cas2 = rut.CompileCAS(root / "cas2")
            ok2, err2, hit2 = cas2.archive_c("cc", [(c_src, ["-O2"])], ar2, cwd=root)
            self.assertTrue(ok2, err2)
            self.assertFalse(hit2)
            self.assertEqual(ar1.read_bytes(), ar2.read_bytes(), "ar rcs output non-deterministic across >1s builds")

            # Cross-checkout archive_c reuse via mocked REPO root hits CAS and produces identical archive bytes
            wt_a = root / "wt_a"
            wt_b = root / "wt_b"
            for wt in (wt_a, wt_b):
                wt.mkdir()
                (wt / "mod.c").write_text("int violet_add(int a, int b) { return a + b; }\n", encoding="utf-8")
            cas_cross = rut.CompileCAS(root / "cas_cross")
            cross1 = root / "cross1.a"
            cross2 = root / "cross2.a"
            with mock.patch.object(rut, "REPO", wt_a), mock.patch.object(rut, "REPO_REAL", wt_a.resolve()):
                ok_c1, err_c1, hit_c1 = cas_cross.archive_c("cc", [(wt_a / "mod.c", ["-O2"])], cross1, cwd=wt_a)
            with mock.patch.object(rut, "REPO", wt_b), mock.patch.object(rut, "REPO_REAL", wt_b.resolve()):
                ok_c2, err_c2, hit_c2 = cas_cross.archive_c("cc", [(wt_b / "mod.c", ["-O2"])], cross2, cwd=wt_b)
            self.assertTrue(ok_c1 and ok_c2, err_c1 + err_c2)
            self.assertFalse(hit_c1)
            self.assertTrue(hit_c2, "Cross-worktree archive_c should hit CAS")
            self.assertEqual(cross1.read_bytes(), cross2.read_bytes())

    def test_built_guest_images_zero_user_leaks_and_deterministic_cpio_if_present(self) -> None:
        qemu_dir = REPO_ROOT / "build" / "sel4" / "qemu-aarch64"
        qbin = qemu_dir / "qemu64.bin"
        initfs = qemu_dir / "initfs.cpio"
        if not AUDIT_BUILT_IMAGES:
            self.skipTest("scans the built image only with --audit-artifacts")
        if not (qbin.is_file() and initfs.is_file()):
            self.skipTest("build/sel4/qemu-aarch64 not present")
        bin_leaks = mbu.scan_user_paths(qbin, smb.USER_PATH_RE)
        self.assertEqual(bin_leaks, [], f"POSIX /Users/ leaks found in qemu64.bin: {bin_leaks}")
        cpio_leaks = mbu.scan_user_paths(initfs, smb.USER_PATH_RE)
        self.assertEqual(cpio_leaks, [], f"POSIX /Users/ leaks found in initfs.cpio: {cpio_leaks}")
        entries = _read_cpio_newc_entries(initfs)
        self.assertGreater(len(entries), 10)
        non_zero = [e for e in entries if e["uid"] != 0 or e["gid"] != 0 or e["mtime"] != 0]
        self.assertEqual(non_zero, [], f"Non-deterministic uid/gid/mtime in initfs.cpio: {non_zero[:5]}")

    def test_rustc_remap_strips_user_paths(self) -> None:
        rustc_bin = rut.resolve_rustc()
        with tempfile.TemporaryDirectory() as td:
            fake_repo = Path(td) / "Users" / "fakedev" / "VioletOS"
            fake_repo.mkdir(parents=True)
            src = fake_repo / "main.rs"
            src.write_text('fn main() { if std::env::args().len() > 99 { panic!("at {}:{}", file!(), line!()); } }\n', encoding="utf-8")
            cas = rut.CompileCAS(Path(td) / "cas")
            out_bin = Path(td) / "bin" / "remapped"
            with mock.patch.object(rut, "REPO", fake_repo), mock.patch.object(rut, "REPO_REAL", fake_repo.resolve()):
                ok, err, _hit = cas.compile_rustc(rustc_bin, ["--edition=2021", "-O", str(src)], out_bin, cwd=fake_repo)
                self.assertTrue(ok, err)
                leaks = mbu.scan_user_paths(out_bin, smb.USER_PATH_RE)
                self.assertNotIn("fakedev", leaks, f"Unremapped REPO /Users/fakedev leaked into rustc binary: {leaks}")
                stripped_bin = Path(td) / "bin" / "remapped_stripped"
                ok_s, err_s, _ = cas.compile_rustc(
                    rustc_bin, ["--edition=2021", "-O", "-Cstrip=symbols", str(src)], stripped_bin, cwd=fake_repo
                )
                self.assertTrue(ok_s, err_s)
                self.assertEqual(mbu.scan_user_paths(stripped_bin, smb.USER_PATH_RE), [])


class CacheSoundnessTests(unittest.TestCase):
    def test_compile_cas_invalidation_and_cross_checkout_hits(self) -> None:
        rustc_bin = rut.resolve_rustc()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cas_dir = root / "shared-cas"
            cas = rut.CompileCAS(cas_dir)

            # Worktree A vs Worktree B with identical relative source tree under REPO_ROOT
            wt_a = root / "wt_alpha"
            wt_b = root / "wt_beta"
            for wt in (wt_a, wt_b):
                wt.mkdir()
                (wt / "hdr.h").write_text("#define VAL 11\n", encoding="utf-8")
                (wt / "prog.c").write_text('#include "hdr.h"\nint main(void){return VAL;}\n', encoding="utf-8")

            exe_a = root / "out_a" / "prog"
            with mock.patch.object(rut, "REPO", wt_a), mock.patch.object(rut, "REPO_REAL", wt_a.resolve()):
                ok, err, hit = cas.compile_cc("cc", ["-O2", "prog.c"], exe_a, cwd=wt_a)
            self.assertTrue(ok, err)
            self.assertFalse(hit)
            self.assertEqual(subprocess.run([str(exe_a)], capture_output=True).returncode, 11)

            # Different worktree path, identical relative layout & content -> CAS HIT
            exe_b = root / "out_b" / "prog"
            with mock.patch.object(rut, "REPO", wt_b), mock.patch.object(rut, "REPO_REAL", wt_b.resolve()):
                ok, err, hit = cas.compile_cc("cc", ["-O2", "prog.c"], exe_b, cwd=wt_b)
                self.assertTrue(ok, err)
                self.assertTrue(hit, "Cross-worktree identical relative C build should hit CAS")

                # Transitive header edit invalidates
                (wt_b / "hdr.h").write_text("#define VAL 22\n", encoding="utf-8")
                ok, err, hit = cas.compile_cc("cc", ["-O2", "prog.c"], exe_b, cwd=wt_b)
                self.assertTrue(ok, err)
                self.assertFalse(hit, "Transitive header edit failed to invalidate compile_cc CAS")
                self.assertEqual(subprocess.run([str(exe_b)], capture_output=True).returncode, 22)

                # Compiler flag change invalidates
                ok, err, hit = cas.compile_cc("cc", ["-O0", "prog.c"], exe_b, cwd=wt_b)
                self.assertTrue(ok, err)
                self.assertFalse(hit)

                # Env toggle (SDKROOT / CPATH) invalidates compile_cc
                saved_cpath = os.environ.get("CPATH")
                try:
                    inc_extra = root / "extra_inc"
                    inc_extra.mkdir()
                    os.environ["CPATH"] = str(inc_extra)
                    ok, err, hit = cas.compile_cc("cc", ["-O2", "prog.c"], exe_b, cwd=wt_b)
                    self.assertTrue(ok, err)
                    self.assertFalse(hit, "CPATH env change failed to invalidate compile_cc CAS")
                finally:
                    if saved_cpath is None:
                        os.environ.pop("CPATH", None)
                    else:
                        os.environ["CPATH"] = saved_cpath

            # Rustc `-C link-arg=<obj>` edit invalidates rustc CAS
            link_c = wt_a / "extra_link.c"
            link_c.write_text("int violet_extra_sym(void) { return 7; }\n", encoding="utf-8")
            link_obj = wt_a / "extra_link.o"
            subprocess.run(["/usr/bin/cc", "-c", str(link_c), "-o", str(link_obj)], check=True)
            rs_src = wt_a / "main.rs"
            rs_src.write_text(
                'extern "C" { fn violet_extra_sym() -> i32; }\n'
                'fn main() { std::process::exit(unsafe { violet_extra_sym() }); }\n',
                encoding="utf-8",
            )
            rs_out = root / "rs_out" / "bin"
            ok, err, hit = cas.compile_rustc(
                rustc_bin, ["--edition=2021", "-C", f"link-arg={link_obj}", str(rs_src)], rs_out, cwd=wt_a
            )
            self.assertTrue(ok, err)
            self.assertFalse(hit)
            self.assertEqual(subprocess.run([str(rs_out)], capture_output=True).returncode, 7)

            # Rebuild -> hit
            ok, err, hit = cas.compile_rustc(
                rustc_bin, ["--edition=2021", "-C", f"link-arg={link_obj}", str(rs_src)], rs_out, cwd=wt_a
            )
            self.assertTrue(ok, err)
            self.assertTrue(hit)

            # Mutate linked .o -> MUST invalidate!
            link_c.write_text("int violet_extra_sym(void) { return 19; }\n", encoding="utf-8")
            subprocess.run(["/usr/bin/cc", "-c", str(link_c), "-o", str(link_obj)], check=True)
            ok, err, hit = cas.compile_rustc(
                rustc_bin, ["--edition=2021", "-C", f"link-arg={link_obj}", str(rs_src)], rs_out, cwd=wt_a
            )
            self.assertTrue(ok, err)
            self.assertFalse(hit, "Editing `-C link-arg=<path>` object failed to invalidate rustc CAS")
            self.assertEqual(subprocess.run([str(rs_out)], capture_output=True).returncode, 19)

    def test_shield_stage_honors_override_and_lockfile_upgrade(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            stage = tmp / "stage"
            override1 = tmp / "override_v1"
            override2 = tmp / "override_v2"
            for odir, marker in ((override1, b"v1"), (override2, b"v2")):
                for rel in sm.REQUIRED_STAGED_FILES:
                    p = odir / rel
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(marker + b":" + rel.encode("utf-8"))

            old_env = os.environ.get("VIOLET_SHIELD_ASSETS")
            try:
                os.environ["VIOLET_SHIELD_ASSETS"] = str(override1)
                self.assertTrue(sm.stage_assets(stage))
                w_path = stage / "VioletShieldHead.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
                self.assertTrue(w_path.read_bytes().startswith(b"v1:"))

                # Switching VIOLET_SHIELD_ASSETS to override2 when stage already exists MUST update stage
                os.environ["VIOLET_SHIELD_ASSETS"] = str(override2)
                self.assertTrue(sm.stage_assets(stage))
                self.assertTrue(
                    w_path.read_bytes().startswith(b"v2:"),
                    "VIOLET_SHIELD_ASSETS override was ignored because stage_dir already existed",
                )
            finally:
                if old_env is None:
                    os.environ.pop("VIOLET_SHIELD_ASSETS", None)
                else:
                    os.environ["VIOLET_SHIELD_ASSETS"] = old_env

            # Bumping lockfile revision + SHA-256 invalidates already-stamped stage_dir
            os_env_clear = os.environ.pop("VIOLET_SHIELD_ASSETS", None)
            try:
                lock_p = tmp / "shield_models.lock.json"
                cache_root = tmp / "cache"
                stage2 = tmp / "stage_lock"

                def _write_rev(rev: str, tag: bytes) -> None:
                    entries = []
                    rev_dir = cache_root / rev
                    for rel in sm.REQUIRED_STAGED_FILES:
                        f = rev_dir / rel
                        f.parent.mkdir(parents=True, exist_ok=True)
                        raw = tag + b":" + rel.encode("utf-8")
                        f.write_bytes(raw)
                        entries.append({"local": rel, "remote": rel, "size": len(raw), "sha256": hashlib.sha256(raw).hexdigest()})
                    lock_p.write_text(json.dumps({
                        "repo": "test/shield",
                        "revision": rev,
                        "url_template": "https://invalid/{repo}/{revision}/{remote}",
                        "files": entries,
                    }), encoding="utf-8")

                _write_rev("rev1", b"R1")
                self.assertTrue(sm.stage_assets(stage2, cache_root=cache_root, lock_path=lock_p))
                w2 = stage2 / "VioletShieldHead.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
                self.assertTrue(w2.read_bytes().startswith(b"R1:"))

                _write_rev("rev2", b"R2")
                self.assertTrue(sm.stage_assets(stage2, cache_root=cache_root, lock_path=lock_p))
                self.assertTrue(w2.read_bytes().startswith(b"R2:"), "Lockfile revision upgrade served stale staged Shield assets")
            finally:
                if os_env_clear is not None:
                    os.environ["VIOLET_SHIELD_ASSETS"] = os_env_clear

    def test_violet_build_cas_prefix_remap_and_closure(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo = root / "repo"
            out = repo / "build" / "out"
            hdr = repo / "include" / "cfg.h"
            hdr.parent.mkdir(parents=True)
            out.mkdir(parents=True)
            gen = out / "gen.h"
            hdr.write_text("#define X 1\n", encoding="utf-8")
            gen.write_text("#define Y 2\n", encoding="utf-8")

            pairs = vbc.prefix_mappings(repo, out)
            aliases = [dst for _src, dst in pairs]
            self.assertEqual(aliases[0], "/violet", f"Shortest prefix (/violet) must precede /violet-out: {pairs}")
            self.assertIn("/violet-out", aliases)

            closure = vbc.encode_closure([hdr, gen], repo, out)
            self.assertIsNotNone(closure)
            self.assertTrue(vbc.verify_closure(closure, repo, out))
            # Mutate repo header -> closure must invalidate
            hdr.write_text("#define X 99\n", encoding="utf-8")
            self.assertFalse(vbc.verify_closure(closure, repo, out))

    def test_qemu_signing_and_boot_manifest_fail_closed(self) -> None:
        with self.assertRaises(SystemExit):
            qsign.config(REPO_ROOT, "qemu", environ={"VIOLET_RELEASE": "maybe"})
        with self.assertRaises(SystemExit):
            qsign.config(REPO_ROOT, "qemu", environ={"VIOLET_SIGNING_KEY": "/tmp/nonexistent.pem"})
        with self.assertRaises(SystemExit):
            qsign.config(REPO_ROOT, "qemu", environ={"VIOLET_RELEASE": "1"})

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            pem = tmp / "test.pem"
            pem.write_text(qsign._seed_sec1_pem(b"violet-red-team-seed"), encoding="utf-8")
            pub = qsign.public_point(pem)
            with mock.patch.dict(os.environ, {"VIOLET_DISABLE_SIG_CACHE": "1"}):
                signer = qsign.Signer("qemu", qsign.RELEASE_KEY_ID, {qsign.RELEASE_KEY_ID: pub}, private=pem, release=True)
                # VPK2 sign + verify + tamper fail-closed
                img = b"\x00" * 16
                hdr = struct.pack("<4s5I", b"VPK2", 0x41365609, 9, 4096, len(img), __import__("binascii").crc32(img))
                vpk = signer.sign(hdr + img, 2)
                self.assertEqual(vpk, signer.sign(hdr + img, 2), "RFC-6979 P-256 VPK2 signature must be deterministic")
                self.assertEqual(qsign.verify(vpk, signer.keys, "qemu"), 2)
                bad_vpk = bytearray(vpk)
                bad_vpk[24] ^= 0x01
                with self.assertRaises(ValueError):
                    qsign.verify(bytes(bad_vpk), signer.keys, "qemu")

                # Release boot_manifest requires /apps binding + enforces rollback floor
                kern = b"KERNEL_BYTES"
                rt = b"ROOT_BYTES"
                apps = b"APPS_CPIO"
                with self.assertRaises(ValueError):
                    boot_manifest.build(signer, 2, kern, rt, apps=None)
                bm = boot_manifest.build(signer, 2, kern, rt, apps=apps)
                self.assertEqual(boot_manifest.verify(bm, signer.keys, "qemu", kern, rt, apps=apps, floor=2, require_apps=True).version, 2)
                with self.assertRaises(ValueError):
                    boot_manifest.verify(bm, signer.keys, "qemu", kern, rt, apps=apps, floor=3, require_apps=True)
                with self.assertRaises(ValueError):
                    boot_manifest.verify(bm, signer.keys, "qemu", kern, rt, apps=b"TAMPERED", floor=2, require_apps=True)
                # check_loader rejects missing verified marks or duplicate manifest
                loader_img = b"\x00" * 64 + boot_manifest.LOADER_MARKS[0] + boot_manifest.LOADER_MARKS[1] + bm
                boot_manifest.check_loader(loader_img, bm)
                with self.assertRaises(ValueError):
                    boot_manifest.check_loader(loader_img + bm, bm)

    def test_rustc_wrapper_canonicalizes_metadata_and_remaps(self) -> None:
        self.assertTrue(os.access(TOOLS_DIR / "rustc_wrapper.py", os.X_OK))
        probe = ["rustc", "--crate-name", "___", "--print=file-names"]
        self.assertEqual(rustc_wrapper.rewrite_args(probe, remaps=["--remap-path-prefix=/a=/b"], canonical_crates={"ak"}), probe)
        raw = [
            "rustc", "--crate-name", "ak", "--crate-type", "rlib", "--target", "aarch64-unknown-linux-musl",
            "-C", "metadata=abc123", "-C", "extra-filename=-abc123",
        ]
        got = rustc_wrapper.rewrite_args(raw, remaps=["--remap-path-prefix=/x=/violet"], canonical_crates={"ak"})
        self.assertIn("metadata=violet-ak-aarch64-unknown-linux-musl-rlib", got)
        self.assertIn("extra-filename=-abc123", got)
        self.assertEqual(got[-1], "--remap-path-prefix=/x=/violet")

    def test_xcodegen_stamp_invalidates_cleanly(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            mac_dir = root / "companion" / "mac"
            src_dir = mac_dir / "VioletAgent"
            src_dir.mkdir(parents=True)
            (mac_dir / "project.yml").write_text("name: VioletAgent\n", encoding="utf-8")
            (src_dir / "App.swift").write_text("struct App {}\n", encoding="utf-8")
            calls = root / "xg.log"
            fake_xg = root / "xg"
            fake_xg.write_text(
                f"#!/usr/bin/env python3\nimport sys\nfrom pathlib import Path\n"
                f"if sys.argv[1:] == ['--version']: print('2.42.0'); raise SystemExit(0)\n"
                f"Path({str(calls)!r}).open('a').write('run\\n')\n"
                f"(Path.cwd() / 'VioletAgent.xcodeproj').mkdir(exist_ok=True)\n"
                f"(Path.cwd() / 'VioletAgent.xcodeproj' / 'project.pbxproj').write_text('ok')\n",
                encoding="utf-8",
            )
            fake_xg.chmod(0o755)
            self.assertTrue(ara.ensure_xcodeproj(mac_dir, fake_xg))
            self.assertFalse(ara.ensure_xcodeproj(mac_dir, fake_xg))
            (src_dir / "NewView.swift").write_text("struct NewView {}\n", encoding="utf-8")
            self.assertTrue(ara.ensure_xcodeproj(mac_dir, fake_xg))
            self.assertEqual(len(calls.read_text().splitlines()), 2)


class _CryptoSigV4MockR2:
    """Mock S3/R2 HTTP server that verifies real AWS SigV4 HMAC-SHA256 on every request."""

    def __init__(self, *, access_key: str, secret_key: str, abort_on_complete: bool = False) -> None:
        self.access_key = access_key
        self.secret_key = secret_key
        self.abort_on_complete = abort_on_complete
        self.objects: dict[str, bytes] = {}
        self.headers: dict[str, dict[str, str]] = {}
        self.uploads: dict[str, dict] = {}
        self.events: list[tuple[str, str]] = []
        self.sigv4_failures: list[str] = []
        self._lock = threading.Lock()
        self._next_uid = 1
        srv = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def _verify_sigv4(self, method: str, body: bytes) -> bool:
                auth = self.headers.get("Authorization", "")
                if not auth.startswith("AWS4-HMAC-SHA256 "):
                    srv.sigv4_failures.append(f"Missing SigV4 prefix: {auth!r}")
                    return False
                try:
                    kv = {}
                    for part in auth[len("AWS4-HMAC-SHA256 "):].split(","):
                        k, v = part.strip().split("=", 1)
                        kv[k] = v
                    cred_parts = kv["Credential"].split("/")
                    ak, date_stamp, region, service, req_tag = cred_parts
                    if ak != srv.access_key or req_tag != "aws4_request":
                        srv.sigv4_failures.append(f"Bad credential: {kv['Credential']}")
                        return False
                    signed_names = kv["SignedHeaders"].split(";")
                    amz_date = self.headers.get("x-amz-date", "")
                    body_sha = hashlib.sha256(body).hexdigest()
                    if self.headers.get("x-amz-content-sha256") != body_sha:
                        srv.sigv4_failures.append("x-amz-content-sha256 mismatch")
                        return False
                    parsed = urllib.parse.urlsplit(self.path)
                    canon_hdrs = "".join(f"{name}:{(self.headers.get(name) or '').strip()}\n" for name in signed_names)
                    canon_req = "\n".join([
                        method,
                        parsed.path,
                        parsed.query,
                        canon_hdrs,
                        kv["SignedHeaders"],
                        body_sha,
                    ])
                    scope = f"{date_stamp}/{region}/{service}/aws4_request"
                    sts = "\n".join([
                        "AWS4-HMAC-SHA256",
                        amz_date,
                        scope,
                        hashlib.sha256(canon_req.encode("utf-8")).hexdigest(),
                    ])
                    k_date = hmac.new(b"AWS4" + srv.secret_key.encode("utf-8"), date_stamp.encode(), hashlib.sha256).digest()
                    k_reg = hmac.new(k_date, region.encode(), hashlib.sha256).digest()
                    k_svc = hmac.new(k_reg, service.encode(), hashlib.sha256).digest()
                    k_sign = hmac.new(k_svc, b"aws4_request", hashlib.sha256).digest()
                    expected_sig = hmac.new(k_sign, sts.encode("utf-8"), hashlib.sha256).hexdigest()
                    if not hmac.compare_digest(expected_sig, kv["Signature"]):
                        srv.sigv4_failures.append(f"Signature mismatch on {method} {self.path}")
                        return False
                    return True
                except Exception as exc:
                    srv.sigv4_failures.append(f"SigV4 parse exception: {exc}")
                    return False

            def _read_body(self) -> bytes:
                n = int(self.headers.get("Content-Length", "0"))
                return self.rfile.read(n) if n else b""

            def do_POST(self):
                body = self._read_body()
                if not self._verify_sigv4("POST", body):
                    self.send_response(403)
                    self.end_headers()
                    return
                parsed = urllib.parse.urlsplit(self.path)
                qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
                key = parsed.path.lstrip("/")
                with srv._lock:
                    if "uploads" in qs:
                        uid = f"u-{srv._next_uid}"
                        srv._next_uid += 1
                        srv.uploads[uid] = {
                            "key": key,
                            "parts": {},
                            "headers": {
                                "content-type": self.headers.get("Content-Type", ""),
                                "cache-control": self.headers.get("Cache-Control", ""),
                            },
                        }
                        srv.events.append(("INIT_MPU", key))
                        xml = f"<InitiateMultipartUploadResult><UploadId>{uid}</UploadId></InitiateMultipartUploadResult>".encode()
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(xml)))
                        self.end_headers()
                        self.wfile.write(xml)
                        return
                    if "uploadId" in qs:
                        uid = qs["uploadId"][0]
                        if srv.abort_on_complete:
                            self.send_response(500)
                            self.end_headers()
                            return
                        up = srv.uploads.pop(uid)
                        root_xml = ET.fromstring(body)
                        buf = bytearray()
                        for pe in root_xml.findall("Part"):
                            buf.extend(up["parts"][int(pe.findtext("PartNumber"))])
                        srv.objects[up["key"]] = bytes(buf)
                        srv.headers[up["key"]] = up["headers"]
                        srv.events.append(("COMPLETE_MPU", up["key"]))
                        etag = hashlib.md5(buf).hexdigest()
                        xml = f'<CompleteMultipartUploadResult><ETag>"{etag}"</ETag></CompleteMultipartUploadResult>'.encode()
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(xml)))
                        self.end_headers()
                        self.wfile.write(xml)
                        return

            def do_PUT(self):
                body = self._read_body()
                if not self._verify_sigv4("PUT", body):
                    self.send_response(403)
                    self.end_headers()
                    return
                parsed = urllib.parse.urlsplit(self.path)
                qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
                key = parsed.path.lstrip("/")
                with srv._lock:
                    if "uploadId" in qs and "partNumber" in qs:
                        uid = qs["uploadId"][0]
                        pno = int(qs["partNumber"][0])
                        srv.uploads[uid]["parts"][pno] = body
                        srv.events.append((f"PART_{pno}", key))
                        etag = hashlib.md5(body).hexdigest()
                        self.send_response(200)
                        self.send_header("ETag", f'"{etag}"')
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    srv.objects[key] = body
                    srv.headers[key] = {
                        "content-type": self.headers.get("Content-Type", ""),
                        "cache-control": self.headers.get("Cache-Control", ""),
                    }
                    srv.events.append(("PUT", key))
                    etag = hashlib.md5(body).hexdigest()
                    self.send_response(200)
                    self.send_header("ETag", f'"{etag}"')
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            def do_HEAD(self):
                if not self._verify_sigv4("HEAD", b""):
                    self.send_response(403)
                    self.end_headers()
                    return
                key = urllib.parse.urlsplit(self.path).path.lstrip("/")
                with srv._lock:
                    if key not in srv.objects:
                        self.send_response(404)
                        self.end_headers()
                        return
                    srv.events.append(("HEAD", key))
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(srv.objects[key])))
                    self.end_headers()

            def do_GET(self):
                if not self._verify_sigv4("GET", b""):
                    self.send_response(403)
                    self.end_headers()
                    return
                key = urllib.parse.urlsplit(self.path).path.lstrip("/")
                with srv._lock:
                    if key not in srv.objects:
                        self.send_response(404)
                        self.end_headers()
                        return
                    srv.events.append(("GET", key))
                    data = srv.objects[key]
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)

            def do_DELETE(self):
                if not self._verify_sigv4("DELETE", b""):
                    self.send_response(403)
                    self.end_headers()
                    return
                parsed = urllib.parse.urlsplit(self.path)
                key = parsed.path.lstrip("/")
                qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
                with srv._lock:
                    srv.uploads.pop(qs.get("uploadId", [""])[0], None)
                    srv.events.append(("ABORT_MPU", key))
                self.send_response(204)
                self.end_headers()

            def log_message(self, format, *args):
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


class SigningSparkleEmulatorR2Tests(unittest.TestCase):
    def test_bottom_up_signing_order_nested_bundles_and_manifest_refresh(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = _make_minimal_app(root)
            helpers = app / "Contents" / "Helpers"
            emu = helpers / "emulator"
            fw_ver = app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B"
            updater_macos = fw_ver / "Updater.app" / "Contents" / "MacOS"
            parent_b = app / "Contents" / "PlugIns" / "Outer.app"
            child_b = parent_b / "Contents" / "XPCServices" / "Inner.xpc"
            res = app / "Contents" / "Resources"
            emu.mkdir(parents=True)
            updater_macos.mkdir(parents=True)
            child_b.mkdir(parents=True)

            _make_thin_arm64_exe(helpers / "codex-aarch64")
            _make_thin_arm64_exe(emu / "qemu-system-aarch64")
            _make_thin_arm64_exe(fw_ver / "Autoupdate")
            _make_thin_arm64_exe(fw_ver / "Sparkle")
            _make_thin_arm64_exe(updater_macos / "Updater")
            (res / "Emulator" / "image").mkdir(parents=True)
            (res / "Emulator" / "image" / "qemu64.json").write_text('{"image":"qemu64.bin"}', encoding="utf-8")
            (res / "Emulator" / "image" / "qemu64.bin").write_bytes(b"kernel")
            (res / "Emulator" / "image" / "initfs.cpio").write_bytes(b"initfs")
            (res / "Emulator" / "manifest.json").write_text(
                json.dumps(be._compute_manifest(app, qemu_version="11.1.4", image_version="1.3.0")),
                encoding="utf-8",
            )
            ent = root / "app.entitlements"
            codex_ent = root / "codex.entitlements"
            ent.write_text("<plist><dict/></plist>\n", encoding="utf-8")
            codex_ent.write_text("<plist><dict/></plist>\n", encoding="utf-8")

            recorded: list[tuple[str, list[str]]] = []
            rec_lock = threading.Lock()

            class FakeRunner:
                def run(self, name, cmd, **kwargs):
                    cmd_s = [str(c) for c in cmd]
                    with rec_lock:
                        recorded.append((name, cmd_s))
                    # Simulate qemu signing changing qemu-system-aarch64 bytes before manifest refresh
                    if name == "sign-machos" and str(emu / "qemu-system-aarch64") in cmd_s:
                        with (emu / "qemu-system-aarch64").open("ab") as fh:
                            fh.write(b"SIGNED")
                    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            snm.sign_bundle_inside_out(FakeRunner(), app, "DEVID", ent, codex_ent)
            names = [n for n, _ in recorded]
            self.assertEqual(names[0], "strip-main-exec")
            self.assertEqual(names[1], "xattr-clear")
            self.assertEqual(names[-1], "sign-app")
            for _n, cmd in recorded:
                if cmd and cmd[0] == "codesign":
                    self.assertNotIn("--deep", cmd)
            # Manifest digest must match modified qemu-system-aarch64 BEFORE top-level sign-app
            refreshed = json.loads((res / "Emulator" / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(refreshed["sha256"]["qemuBinary"], mbu.sha256_file(emu / "qemu-system-aarch64"))

            # Nested non-Sparkle Inner.xpc must finish BEFORE Outer.app starts signing
            idx_inner = next(i for i, (_n, c) in enumerate(recorded) if str(child_b) in c)
            idx_outer = next(i for i, (_n, c) in enumerate(recorded) if str(parent_b) in c)
            self.assertLess(idx_inner, idx_outer, "Parent nested bundle signed before child nested bundle!")

    def test_sparkle_fail_closed_invariants(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = _make_minimal_app(root)
            fw = app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B"
            fw.mkdir(parents=True)
            _make_thin_arm64_exe(fw / "Sparkle")
            (app / "Contents" / "Resources" / sf.LICENSE_NAME).write_text("MIT\n", encoding="utf-8")
            good_key = base64.b64encode(b"\x01" * 32).decode("ascii")
            sf.configure_info_plist(app, good_key, feed_url=sf.PRODUCTION_FEED_URL, allow_staging=False)
            self.assertEqual(sf.validate_app_bundle(app, allow_staging=False, require_sparkle=True), [])

            # Mutate SURequireSignedFeed=False -> MUST fail
            plist_p = app / "Contents" / "Info.plist"
            for bad_patch in (
                {"SURequireSignedFeed": False},
                {"SUVerifyUpdateBeforeExtraction": False},
                {"SUSignedFeedFailureExpirationInterval": 60},
                {"SUEnableAutomaticChecks": True},
                {"SUFeedURL": "http://downloads.tellviolet.com/mac/appcast.xml"},
                {"SUPublicEDKey": "not-32-bytes"},
            ):
                info = plistlib.loads(plist_p.read_bytes())
                orig = info.copy()
                info.update(bad_patch)
                plist_p.write_bytes(plistlib.dumps(info))
                probs = sf.validate_app_bundle(app, allow_staging=False, require_sparkle=True)
                self.assertTrue(probs, f"Expected fail-closed validation failure for {bad_patch}")
                plist_p.write_bytes(plistlib.dumps(orig))

            # Leftover .xpc inside Sparkle.framework -> MUST fail
            (fw / "XPCServices" / "Downloader.xpc").mkdir(parents=True)
            self.assertTrue(sf.validate_app_bundle(app, allow_staging=False, require_sparkle=True))

    def test_r2_sigv4_atomic_ordering_and_fail_closed(self) -> None:
        sign_update = REPO_ROOT / "build" / "sparkle" / "bin" / "sign_update"
        if not sign_update.is_file():
            self.skipTest("build/sparkle/bin/sign_update not staged")

        srv = _CryptoSigV4MockR2(access_key="VIOLET_AK", secret_key="VIOLET_SECRET_XYZ")
        self.addCleanup(srv.close)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            priv_key = root / "ed.key"
            priv_key.write_text(base64.b64encode(b"\x3c" * 32).decode("ascii") + "\n", encoding="utf-8")
            priv_key.chmod(0o600)
            dmg = root / "Violet-Agent-1.3.0-macos-arm64.dmg"
            dmg.write_bytes((b"SIGV4_R2_PART_" * 30_000)[:360_000])
            sha_hex = hashlib.sha256(dmg.read_bytes()).hexdigest()
            sha_p = root / f"{dmg.name}.sha256"
            sha_p.write_text(f"{sha_hex}  {dmg.name}\n", encoding="utf-8")
            meta_p = root / "release-metadata.json"
            meta = {
                "product": "Violet Agent",
                "bundle_id": "com.immortal.violet.agent",
                "version": "1.3.0",
                "build": "8",
                "platform": "macos",
                "arch": "arm64",
                "min_macos": "15.0",
                "source_commit": "abcd1234",
                "filename": dmg.name,
                "sha256": sha_hex,
                "size_bytes": dmg.stat().st_size,
                "notarization_id": "notary-dmg-1",
                "notary_dmg_id": "notary-dmg-1",
                "team_id": "3UGCLFLDJ6",
                "published_at": "2026-12-09T10:00:00Z",
            }
            meta_p.write_text(json.dumps(meta), encoding="utf-8")
            appcast = root / "appcast.xml"
            generate_appcast.main([
                "--artifact", str(dmg), "--metadata", str(meta_p), "--output", str(appcast),
                "--sign-update", str(sign_update), "--ed-key-file", str(priv_key),
            ])

            # Confirm live non-loopback endpoint guard refuses without --confirm-live-r2
            with self.assertRaises(SystemExit):
                publish_r2.main([
                    "--dmg", str(dmg), "--metadata", str(meta_p), "--appcast", str(appcast),
                    "--sign-update", str(sign_update), "--ed-key-file", str(priv_key),
                    "--endpoint-url", "https://example.r2.cloudflarestorage.com",
                    "--access-key", "AK", "--secret-key", "SK",
                ])

            client = publish_r2.S3Client(endpoint_url=srv.url, access_key="VIOLET_AK", secret_key="VIOLET_SECRET_XYZ")
            publish_r2.publish_release(
                client=client,
                bucket="violet-downloads",
                key_prefix="mac",
                public_base_url=publish_r2.DEFAULT_PUBLIC_BASE,
                dmg_path=dmg,
                sha_path=sha_p,
                meta_path=meta_p,
                appcast_path=appcast,
                sign_update=sign_update,
                ed_key_file=priv_key,
                part_size=100_000,
                max_workers=4,
            )
            self.assertEqual(srv.sigv4_failures, [], f"SigV4 HMAC failures: {srv.sigv4_failures}")
            i_comp = srv.events.index(("COMPLETE_MPU", "violet-downloads/mac/Violet-Agent-1.3.0-macos-arm64.dmg"))
            i_head = srv.events.index(("HEAD", "violet-downloads/mac/Violet-Agent-1.3.0-macos-arm64.dmg"))
            i_lat = srv.events.index(("PUT", "violet-downloads/mac/latest.json"))
            i_cast = srv.events.index(("PUT", "violet-downloads/mac/appcast.xml"))
            self.assertLess(i_comp, i_head)
            self.assertLess(i_head, i_lat)
            self.assertLess(i_lat, i_cast)
            self.assertEqual(
                srv.headers["violet-downloads/mac/Violet-Agent-1.3.0-macos-arm64.dmg"]["cache-control"],
                publish_r2.IMMUTABLE_CACHE_CONTROL,
            )
            self.assertEqual(
                srv.headers["violet-downloads/mac/appcast.xml"]["cache-control"],
                publish_r2.FEED_CACHE_CONTROL,
            )


def audit_dist_artifacts(dist_dir: Path) -> dict:
    app = dist_dir / "Violet Agent.app"
    if not app.is_dir():
        raise SystemExit(f"Missing dist app bundle: {app}")
    scan = smb.scan_bundle(
        app,
        expected_bundle_id="com.immortal.violet.agent",
        expected_arch="arm64",
        team_id="3UGCLFLDJ6",
        verify_signed=True,
        allow_resource_macho=False,
        extra_forbidden_terms=[],
        allow_guest_image_paths=False,
    )
    if not scan["passed"]:
        raise SystemExit(f"Dist bundle scan failed: {scan['problems']}")
    sp_probs = sf.validate_app_bundle(app, allow_staging=False, require_sparkle=True)
    if sp_probs:
        raise SystemExit(f"Dist Sparkle validation failed: {sp_probs}")
    emu_rep = be.verify_bundled_emulator(app, skip_codesign=False)
    if not emu_rep["passed"]:
        raise SystemExit(f"Dist emulator validation failed: {emu_rep['problems']}")

    meta_p = dist_dir / "release-metadata.json"
    meta = json.loads(meta_p.read_text(encoding="utf-8"))
    dmg_p = dist_dir / meta["filename"]
    sha_p = dist_dir / f"{dmg_p.name}.sha256"
    actual_sha = mbu.sha256_file(dmg_p)
    if actual_sha != meta["sha256"] or sha_p.read_text(encoding="utf-8").split()[0] != actual_sha:
        raise SystemExit(f"Dist DMG SHA mismatch for {dmg_p}")

    info = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    appcast_p = dist_dir / "appcast.xml"
    if not appcast_p.is_file():
        raise SystemExit(f"Missing dist appcast.xml in {dist_dir}")
    root_xml = ET.fromstring(appcast_p.read_bytes())
    item = root_xml.find("./channel/item")
    enclosure = root_xml.find(".//enclosure")
    if item is None or enclosure is None:
        raise SystemExit(f"Invalid appcast.xml in {appcast_p}")
    sp_ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    ac_ver = item.findtext(f"{sp_ns}shortVersionString")
    ac_build = item.findtext(f"{sp_ns}version")
    if ac_ver != str(info.get("CFBundleShortVersionString")) or ac_build != str(info.get("CFBundleVersion")):
        raise SystemExit(f"Appcast version mismatch: ({ac_ver}, {ac_build}) != ({info.get('CFBundleShortVersionString')}, {info.get('CFBundleVersion')})")
    if enclosure.attrib.get("length") != str(dmg_p.stat().st_size):
        raise SystemExit(f"Appcast enclosure length mismatch: {enclosure.attrib.get('length')} != {dmg_p.stat().st_size}")
    ed_sig = enclosure.attrib.get("sparkle:edSignature") or enclosure.attrib.get(f"{sp_ns}edSignature")
    if not ed_sig:
        raise SystemExit("Appcast enclosure missing sparkle:edSignature")

    return {
        "bundle_scan_files": scan["file_count"],
        "bundle_machos": scan["macho_count"],
        "emulator_machos": emu_rep["macho_count"],
        "dmg_name": dmg_p.name,
        "dmg_size_bytes": dmg_p.stat().st_size,
        "dmg_sha256": actual_sha,
        "appcast_verified": True,
    }


def run_e2e_audit(dist_dir: Path, *, cold: bool) -> dict:
    cmd = [
        sys.executable,
        str(TOOLS_DIR / "release_pipeline.py"),
        "--no-cpu-lock",
        "--dist-dir",
        str(dist_dir),
    ]
    if cold:
        cmd.append("--cold")
    load_before = os.getloadavg()
    t0 = time.monotonic()
    r = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True)
    wall = round(time.monotonic() - t0, 3)
    if r.returncode != 0:
        raise SystemExit(f"release_pipeline.py ({'cold' if cold else 'warm'}) failed (rc={r.returncode}):\n{r.stdout[-1500:]}\n{r.stderr[-1500:]}")
    summary = json.loads((dist_dir / "logs" / "pipeline-summary.json").read_text(encoding="utf-8"))
    load_after = os.getloadavg()
    return {
        "mode": "cold_dd" if cold else "warm",
        "wrapper_wall_seconds": wall,
        "loadavg_before": [round(x, 2) for x in load_before],
        "loadavg_after": [round(x, 2) for x in load_after],
        "pipeline_summary": summary,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--audit-artifacts", action="store_true", help="Also verify built artifacts under build/release-mac/dist")
    ap.add_argument("--e2e-audit", action="store_true", help="Run warm release_pipeline.py audit under CPU lock")
    ap.add_argument("--cold-audit", action="store_true", help="Also run clean-DerivedData --cold release_pipeline.py audit")
    ap.add_argument("--dist-dir", type=Path, default=REPO_ROOT / "build" / "release-mac" / "dist")
    ap.add_argument("-v", "--verbose", action="store_true")
    args, remaining = ap.parse_known_args(argv)
    global AUDIT_BUILT_IMAGES
    AUDIT_BUILT_IMAGES = args.audit_artifacts

    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    runner = unittest.TextTestRunner(verbosity=2 if args.verbose else 1)
    e2e_reports: list[dict] = []
    with open(CPU_LOCK_PATH, "w", encoding="utf-8") as lk:
        # Only the timed audits wait for the lock: make test-unit runs the unit
        # tests, and must not stall behind a release build elsewhere on this Mac.
        if args.cold_audit or args.e2e_audit:
            fcntl.flock(lk, fcntl.LOCK_EX)
        t0 = time.monotonic()
        res = runner.run(suite)
        unit_sec = round(time.monotonic() - t0, 3)
        if res.wasSuccessful() and args.cold_audit:
            e2e_reports.append(run_e2e_audit(args.dist_dir, cold=True))
        if res.wasSuccessful() and args.e2e_audit:
            e2e_reports.append(run_e2e_audit(args.dist_dir, cold=False))
        dist_summary = audit_dist_artifacts(args.dist_dir) if ((args.audit_artifacts or e2e_reports) and res.wasSuccessful()) else None

    if dist_summary is not None or e2e_reports:
        print(json.dumps({"unit_seconds": unit_sec, "e2e_audits": e2e_reports, "dist_audit": dist_summary}, indent=2))
    return 0 if res.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
