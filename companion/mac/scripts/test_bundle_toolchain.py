#!/usr/bin/env python3
"""Unit tests for companion/mac/scripts/bundle_toolchain.py and toolchain.lock.json."""
from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))

import bundle_toolchain as bt  # noqa: E402
import mac_build_utils as mbu  # noqa: E402
import scan_macos_bundle as smb  # noqa: E402
import sign_and_notarize_macos as snm  # noqa: E402

REPO_ROOT = SCRIPTS_DIR.parents[2]


def _compile_macho(dst: Path, *, archs: tuple[str, ...] = ("arm64",), dylib: bool = False, extra_flags: list[str] | None = None) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    src_file = dst.with_suffix(".c")
    cmd = ["/usr/bin/cc"]
    for a in archs:
        cmd.extend(["-arch", a])
    if dylib:
        cmd.append("-shared")
        src_file.write_text("int violet_sym(void) { return 7; }\n", encoding="utf-8")
    else:
        src_file.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    cmd.append(str(src_file))
    if extra_flags:
        cmd.extend(extra_flags)
    cmd.extend(["-o", str(dst)])
    try:
        subprocess.run(cmd, check=True, capture_output=True)
    finally:
        src_file.unlink(missing_ok=True)


def _make_minimal_app(root: Path) -> Path:
    app = root / "Violet Agent.app"
    macos = app / "Contents" / "MacOS"
    res = app / "Contents" / "Resources"
    macos.mkdir(parents=True)
    res.mkdir(parents=True)
    _compile_macho(macos / "VioletAgent")
    info = {
        "CFBundleIdentifier": "com.immortal.violet.agent",
        "CFBundleExecutable": "VioletAgent",
        "CFBundleShortVersionString": "1.3.0",
        "CFBundleVersion": "8",
        "LSMinimumSystemVersion": "15.0",
    }
    (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
    (app / "Contents" / "Helpers").mkdir()
    _compile_macho(app / "Contents" / "Helpers" / "node")  # the scan requires the bundled Node
    return app


def _make_python_bootstrap(stdlib: Path) -> None:
    for rel in ("venv/__init__.py", "venv/__main__.py", "venv/scripts/common/activate", "ensurepip/__init__.py", "ensurepip/__main__.py"):
        target = stdlib / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("# bootstrap\n")
    wheel = stdlib / "ensurepip/_bundled/pip-test-py3-none-any.whl"
    wheel.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(wheel, "w") as archive:
        archive.writestr("pip/__main__.py", "# pip\n")
        archive.writestr("pip/_internal/__init__.py", "# pip\n")


def _make_synthetic_staged_toolchain(tc: Path, lock: dict) -> Path:
    """Create a fast synthetic staged toolchain tree with real arm64 Mach-Os."""
    (tc / "bin").mkdir(parents=True)
    (tc / "lib" / "clang" / "19" / "include").mkdir(parents=True)
    (tc / "lib" / "clang" / "19" / "lib" / "linux").mkdir(parents=True)
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "lib").mkdir(parents=True)
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "bin" / "gcc-ld").mkdir(parents=True)
    (tc / "lib" / "rustlib" / "aarch64-unknown-linux-musl" / "lib" / "self-contained").mkdir(parents=True)
    (tc / "lib" / "rustlib" / "aarch64-unknown-none" / "lib").mkdir(parents=True)
    (tc / "lib" / "python3.12" / "site-packages" / "lxml").mkdir(parents=True)
    (tc / "share" / "cmake-3.22" / "Modules").mkdir(parents=True)
    (tc / "sysroot" / "aarch64-unknown-linux-musl" / "include").mkdir(parents=True)
    (tc / "sysroot" / "aarch64-unknown-linux-musl" / "lib").mkdir(parents=True)
    (tc / "sdk" / "macosx-tbd" / "usr" / "lib" / "system").mkdir(parents=True)
    (tc / "cargo-home" / "registry" / "cache" / "index.crates.io-1").mkdir(parents=True)
    (tc / "cargo-home" / "registry" / "index" / "index.crates.io-1" / ".cache").mkdir(parents=True)

    # Real thin arm64 Mach-Os
    _compile_macho(tc / "bin" / "clang-19")
    for primary in ("lld", "llvm-ar", "llvm-objcopy", "llvm-nm", "llvm-objdump", "llvm-readobj", "rustc", "cargo", "python3.12", "cmake", "ninja", "dtc"):
        shutil.copyfile(tc / "bin" / "clang-19", tc / "bin" / primary)
        (tc / "bin" / primary).chmod(0o755)
    for link_name, target in (
        ("clang", "clang-19"),
        ("clang++", "clang"),
        ("ld.lld", "lld"),
        ("ld64.lld", "lld"),
        ("rust-lld", "lld"),
        ("llvm-ranlib", "llvm-ar"),
        ("ar", "llvm-ar"),
        ("ranlib", "llvm-ar"),
        ("llvm-strip", "llvm-objcopy"),
        ("strip", "llvm-objcopy"),
        ("llvm-readelf", "llvm-readobj"),
        ("python3", "python3.12"),
    ):
        (tc / "bin" / link_name).symlink_to(target)

    (tc / "bin" / "host-cc").write_text(bt.HOST_CC_SCRIPT, encoding="utf-8")
    (tc / "bin" / "host-cc").chmod(0o755)

    _compile_macho(tc / "lib" / "libc++.dylib", dylib=True, extra_flags=["-Wl,-install_name,@rpath/libc++.dylib"])
    _compile_macho(tc / "lib" / "libxml2.2.dylib", dylib=True, extra_flags=["-Wl,-install_name,@rpath/libxml2.2.dylib"])
    _compile_macho(tc / "lib" / "librustc_driver-test.dylib", dylib=True, extra_flags=["-Wl,-install_name,@rpath/librustc_driver-test.dylib"])
    _compile_macho(tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "lib" / "libstd-test.dylib", dylib=True, extra_flags=["-Wl,-install_name,@rpath/libstd-test.dylib"])
    _compile_macho(tc / "lib" / "python3.12" / "site-packages" / "lxml" / "etree.cpython-312-darwin.so", dylib=True, extra_flags=["-Wl,-install_name,@loader_path/etree.cpython-312-darwin.so"])

    # Rustlib symlinks & rlibs
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "bin" / "rust-objcopy").symlink_to("../../../../bin/llvm-objcopy")
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "bin" / "rust-lld").symlink_to("../../../../bin/lld")
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "bin" / "gcc-ld" / "ld.lld").symlink_to("../../../../../bin/lld")
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "bin" / "gcc-ld" / "ld64.lld").symlink_to("../../../../../bin/lld")
    (tc / "lib" / "rustlib" / "aarch64-apple-darwin" / "lib" / "libcore-test.rlib").write_bytes(b"!<arch>\n/Users/runner/src/core.rs\n")
    (tc / "lib" / "rustlib" / "aarch64-unknown-linux-musl" / "lib" / "libstd-test.rlib").write_bytes(b"!<arch>\n/Users/runner/src/std.rs\n")
    (tc / "lib" / "rustlib" / "aarch64-unknown-none" / "lib" / "libcore-test.rlib").write_bytes(b"!<arch>\n")

    # Python non-Mach-O files (including ntpath.py Barney docstring exemption)
    (tc / "lib" / "python3.12" / "os.py").write_text("# stdlib\n", encoding="utf-8")
    (tc / "lib" / "python3.12" / "ntpath.py").write_text("# C:/Users/Barney\n", encoding="utf-8")
    (tc / "lib" / "python3.12" / "site-packages" / "sitecustomize.py").write_text(bt.SITECUSTOMIZE_PY, encoding="utf-8")

    _make_python_bootstrap(tc / "lib/python3.12")

    # Clang headers, builtins, cmake, musl sysroot, sdk, cargo-home, notices
    (tc / "lib" / "clang" / "19" / "include" / "stddef.h").write_text("#pragma once\n", encoding="utf-8")
    builtins = tc / "lib" / "clang" / "19" / "lib" / "linux" / "libclang_rt.builtins-aarch64-android.a"
    builtins.write_bytes(b"!<arch>\n")
    (builtins.parent / "libclang_rt.builtins-aarch64.a").symlink_to("libclang_rt.builtins-aarch64-android.a")

    (tc / "share" / "cmake-3.22" / "Modules" / "CMake.cmake").write_text("# cmake\n", encoding="utf-8")
    (tc / "sysroot" / "aarch64-unknown-linux-musl" / "include" / "stdio.h").write_text("int puts(const char*);\n", encoding="utf-8")
    for obj in ("libc.a", "crt1.o", "rcrt1.o", "Scrt1.o", "crti.o", "crtn.o"):
        (tc / "sysroot" / "aarch64-unknown-linux-musl" / "lib" / obj).write_bytes(b"\x7fELFobj")
    (tc / "sysroot" / "aarch64-unknown-linux-musl" / "relro-seal.o").write_bytes(b"\x7fELFseal")
    (tc / "sysroot" / "aarch64-unknown-linux-musl" / ".violet-musl-manifest.json").write_text(
        json.dumps({"musl_version": "1.2.5", "libc_sha256": mbu.sha256_file(tc / "sysroot/aarch64-unknown-linux-musl/lib/libc.a")}),
        encoding="utf-8",
    )

    sdk_lib = tc / "sdk" / "macosx-tbd" / "usr" / "lib"
    (sdk_lib / "libSystem.B.tbd").write_text("--- !tapi-tbd\n", encoding="utf-8")
    (sdk_lib / "libiconv.2.tbd").write_text("--- !tapi-tbd\n", encoding="utf-8")
    (sdk_lib / "libSystem.tbd").symlink_to("libSystem.B.tbd")
    (sdk_lib / "libc.tbd").symlink_to("libSystem.tbd")
    (sdk_lib / "libm.tbd").symlink_to("libSystem.tbd")
    (sdk_lib / "libiconv.tbd").symlink_to("libiconv.2.tbd")
    (sdk_lib / "system" / "libsystem_c.tbd").write_text("--- !tapi-tbd\n", encoding="utf-8")

    (tc / "cargo-home" / "registry" / "config.json").write_text('{"dl":"https://static.crates.io/crates"}\n', encoding="utf-8")
    (tc / "cargo-home" / "registry" / "cache" / "index.crates.io-1" / "cc-1.11.3.crate").write_bytes(b"crate")
    (tc / "THIRD_PARTY_TOOLCHAIN_NOTICES.txt").write_text("MIT / Apache-2.0 / GPL-2.0\n", encoding="utf-8")

    bt._write_manifest(tc, lock)
    return tc


class BundleToolchainTests(unittest.TestCase):
    def test_lockfile_and_cargo_lock_parser(self) -> None:
        lock = bt.load_lockfile()
        self.assertEqual(lock["schema_version"], 1)
        self.assertEqual(lock["arch"], "arm64")
        self.assertEqual(lock["versions"]["rust"]["version"], "1.91.1")
        self.assertEqual(lock["versions"]["llvm"]["version"], "19.0.1")
        self.assertEqual(lock["versions"]["musl"]["version"], "1.2.5")

        # Ensure lockfile itself has no hardcoded developer /Users/<name> paths
        self.assertEqual(mbu.scan_user_paths(bt.LOCKFILE_PATH, bt.USER_PATH_RE), [])

        pkgs = bt._parse_cargo_lock_packages(REPO_ROOT / "apps" / "Cargo.lock")
        names = {p["name"] for p in pkgs if p.get("source", "").startswith("registry+")}
        self.assertIn("ring", names)
        self.assertIn("cc", names)
        self.assertIn("serde", names)
        self.assertGreater(len(names), 50)
        self.assertEqual(bt._crate_cache_relpath("a").as_posix(), "1/a")
        self.assertEqual(bt._crate_cache_relpath("cc").as_posix(), "2/cc")
        self.assertEqual(bt._crate_cache_relpath("pin").as_posix(), "3/p/pin")
        self.assertEqual(bt._crate_cache_relpath("ring").as_posix(), "ri/ng/ring")

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS toolchain and binaries")
    def test_macho_thinning_and_relocation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib_dir = root / "lib"
            bin_dir = root / "bin"
            lib_dir.mkdir(parents=True)
            bin_dir.mkdir(parents=True)

            dylib = lib_dir / "libfoo.dylib"
            _compile_macho(dylib, archs=("arm64", "x86_64"), dylib=True, extra_flags=["-Wl,-install_name,/tmp/bad/libfoo.dylib"])
            tool = bin_dir / "tool"
            _compile_macho(
                tool,
                archs=("arm64", "x86_64"),
                extra_flags=[str(dylib), "-Wl,-rpath,/Users/alice/bad/lib"],
            )
            # Replace /tmp/bad/libfoo.dylib dep with an explicit absolute dep if linker encoded install_name
            info_before = mbu.inspect_macho(tool)
            self.assertEqual(sorted(info_before["archs"]), ["arm64", "x86_64"])

            bt._relocate_all_machos(root)

            d_after = mbu.inspect_macho(dylib)
            t_after = mbu.inspect_macho(tool)
            self.assertEqual(d_after["archs"], ["arm64"])
            self.assertEqual(t_after["archs"], ["arm64"])
            self.assertEqual(d_after["libs"][0], "@loader_path/libfoo.dylib")
            self.assertNotIn("/Users/alice/bad/lib", t_after["rpaths"])
            self.assertIn("@loader_path/../lib", t_after["rpaths"])
            for dep in t_after["all_libs"]:
                self.assertTrue(dep.startswith(bt.ALLOWED_DYLIB_PREFIXES), f"Bad dep {dep}")

    def test_scrub_python_tree_removes_forbidden_and_scrubs_sysconfigdata(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            py_lib = Path(td) / "python3.12"
            (py_lib / "test").mkdir(parents=True)
            (py_lib / "tests").mkdir(parents=True)
            (py_lib / "idlelib").mkdir(parents=True)
            (py_lib / "tkinter").mkdir(parents=True)
            (py_lib / "ensurepip").mkdir(parents=True)
            (py_lib / "__pycache__").mkdir(parents=True)
            (py_lib / "tcl9.0").mkdir(parents=True)
            (py_lib / "tk9.0").mkdir(parents=True)
            (py_lib / "lib-dynload").mkdir(parents=True)
            (py_lib / "site-packages" / "pkg-1.0.dist-info").mkdir(parents=True)

            (py_lib / "test" / "t.py").write_text("pass\n")
            (py_lib / "tests" / "t.py").write_text("pass\n")
            (py_lib / "idlelib" / "idle.py").write_text("pass\n")
            (py_lib / "tkinter" / "__init__.py").write_text("pass\n")
            (py_lib / "ensurepip" / "__init__.py").write_text("pass\n")
            (py_lib / "__pycache__" / "os.cpython-312.pyc").write_bytes(b"pyc")
            (py_lib / "lib-dynload" / "_tkinter.cpython-312-darwin.so").write_bytes(b"so")
            (py_lib / "lib-dynload" / "libfoo.a").write_bytes(b"ar")
            (py_lib / "site-packages" / "test_foo.py").write_text("pass\n")
            (py_lib / "site-packages" / "foo_test.py").write_text("pass\n")
            (py_lib / "site-packages" / "cacert.pem").write_text("pem\n")
            (py_lib / "site-packages" / "priv.key").write_text("key\n")
            (py_lib / "site-packages" / "pkg-1.0.dist-info" / "METADATA").write_text("Author: /Users/trentm/dev\n")
            (py_lib / "_sysconfigdata__darwin_darwin.py").write_text(
                "build_time_vars = {'LIBDIR': '/Users/alice/uv/python/lib'}\n"
            )
            (py_lib / "ntpath.py").write_text("# C:/Users/Barney\n")

            bt._scrub_python_tree(py_lib)

            for gone in (
                py_lib / "test",
                py_lib / "tests",
                py_lib / "idlelib",
                py_lib / "tkinter",
                py_lib / "__pycache__",
                py_lib / "tcl9.0",
                py_lib / "tk9.0",
                py_lib / "lib-dynload" / "_tkinter.cpython-312-darwin.so",
                py_lib / "lib-dynload" / "libfoo.a",
                py_lib / "site-packages" / "test_foo.py",
                py_lib / "site-packages" / "foo_test.py",
                py_lib / "site-packages" / "cacert.pem",
                py_lib / "site-packages" / "priv.key",
            ):
                self.assertFalse(gone.exists(), f"Should have removed {gone}")

            self.assertTrue((py_lib / "ensurepip/__init__.py").is_file())
            sysconf = (py_lib / "_sysconfigdata__darwin_darwin.py").read_text()
            self.assertNotIn("/Users/alice", sysconf)
            meta = (py_lib / "site-packages" / "pkg-1.0.dist-info" / "METADATA").read_text()
            self.assertNotIn("/Users/trentm", meta)
            self.assertIn("/Users/Barney", (py_lib / "ntpath.py").read_text())

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS toolchain and binaries")
    def test_staged_python_creates_offline_venv_with_pip(self) -> None:
        lock = bt.load_lockfile()
        source = bt._resolve_hint(lock["source_hints"]["python"], repo_root=REPO_ROOT, is_dir=True)
        if source is None:
            self.skipTest("standalone Python 3.12 staging input unavailable")
        with tempfile.TemporaryDirectory(prefix="violet-offline-venv-") as td:
            root = Path(td)
            stage = root / "toolchain"
            (stage / "bin").mkdir(parents=True)
            bt._stage_python(source, stage, REPO_ROOT, lock, skip_pip=True)
            env = {"PATH": "/usr/bin:/bin", "HOME": str(root), "PYTHONDONTWRITEBYTECODE": "1",
                   "PYTHONNOUSERSITE": "1", "PIP_NO_INDEX": "1", "PIP_CONFIG_FILE": "/dev/null"}
            venv = root / "venv"
            subprocess.run([str(stage / "bin/python3.12"), "-m", "venv", str(venv)],
                           env=env, check=True, capture_output=True, text=True, timeout=45)
            result = subprocess.run([str(venv / "bin/python"), "-m", "pip", "--version"],
                                    env=env, check=True, capture_output=True, text=True, timeout=20)
            self.assertIn(str(venv), result.stdout)
            self.assertIn("python 3.12", result.stdout)

    def test_offline_bootstrap_validation_rejects_missing_or_corrupt_wheel(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            stdlib = Path(td) / "lib/python3.12"
            _make_python_bootstrap(stdlib)
            wheels = list((stdlib / "ensurepip/_bundled").glob("*.whl"))
            self.assertTrue(bt.python_bootstrap_artifacts(stdlib))
            wheels[0].write_bytes(b"invalid wheel")
            with self.assertRaises(zipfile.BadZipFile):
                bt.python_bootstrap_artifacts(stdlib)
            wheels[0].unlink()
            with self.assertRaises(ValueError):
                bt.python_bootstrap_artifacts(stdlib)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS toolchain and binaries")
    def test_pack_extract_roundtrip_and_safety(self) -> None:
        lock = bt.load_lockfile()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            staged = _make_synthetic_staged_toolchain(root / "staged", lock)
            arc = root / "toolchain-arm64.tar.xz"
            bt.pack_toolchain(staged, arc)
            self.assertTrue(arc.is_file())
            sha_file = root / "toolchain-arm64.tar.xz.sha256"
            self.assertTrue(sha_file.is_file())
            expected_sha = sha_file.read_text().split()[0]

            with self.assertRaises(SystemExit):
                bt.extract_toolchain(arc, root / "bad", expected_sha256="0" * 64)

            extracted = bt.extract_toolchain(arc, root / "extracted", expected_sha256=expected_sha)
            rep = bt.verify_toolchain(extracted)
            self.assertTrue(rep["passed"], rep["problems"])
            self.assertTrue((extracted / "bin" / "clang").is_symlink())
            self.assertEqual(os.readlink(extracted / "bin" / "clang"), "clang-19")

    def test_extract_rejects_path_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            bad_arc = root / "traversal.tar.xz"
            with tarfile.open(bad_arc, "w:xz") as tf:
                ti = tarfile.TarInfo("../escape.txt")
                ti.size = 2
                tf.addfile(ti, fileobj=__import__("io").BytesIO(b"hi"))
            with self.assertRaises(SystemExit):
                bt.extract_toolchain(bad_arc, root / "escaped")

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS toolchain and binaries")
    def test_split_bundle_codesign_verify_and_scan_bundle(self) -> None:
        lock = bt.load_lockfile()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            staged = _make_synthetic_staged_toolchain(root / "staged", lock)
            app = _make_minimal_app(root)

            info = bt.bundle_into_app(app, staged)
            self.assertGreater(info["machos"], 0)
            self.assertGreater(info["data_files"], 0)

            helpers_tc = app / bt.APP_TOOLCHAIN_REL
            res_tc = app / bt.APP_TOOLCHAIN_DATA_REL
            self.assertTrue((helpers_tc / "bin/python-speech").is_file())
            self.assertFalse((helpers_tc / "bin/python-speech").samefile(helpers_tc / "bin/python3.12"))
            # Dotted python3.12 dir must be symlink in Helpers, real in Resources, Mach-O under python3_12 in Helpers
            self.assertTrue((helpers_tc / "lib" / "python3.12").is_symlink())
            self.assertTrue((helpers_tc / "lib" / "python3_12" / "site-packages" / "lxml" / "etree.cpython-312-darwin.so").is_file())
            self.assertTrue((res_tc / "lib" / "python3.12" / "site-packages" / "lxml" / "etree.cpython-312-darwin.so").is_symlink())
            self.assertTrue((helpers_tc / "bin" / "host-cc").is_symlink())
            self.assertTrue((res_tc / "bin" / "host-cc").is_file())

            # Sign all real Mach-Os inside Helpers/toolchain deepest-first (rustc with entitlements) + main .app
            rustc_ent = root / "rustc.entitlements"
            rustc_ent.write_text(snm.RUSTC_ENTITLEMENTS_PLIST, encoding="utf-8")
            machos, _ = snm.collect_sign_targets(app, exclude_files={app / "Contents" / "MacOS" / "VioletAgent"})
            for p in machos:
                cmd = ["codesign", "--force", "--sign", "-"]
                if p.relative_to(app).as_posix() in ("Contents/Helpers/toolchain/bin/rustc", "Contents/Helpers/toolchain/bin/python-speech"):
                    cmd += ["--entitlements", str(rustc_ent)]
                subprocess.run([*cmd, str(p)], check=True, capture_output=True)
            bt.refresh_manifest(app)
            subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)

            cs_v = subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=4", str(app)], capture_output=True, text=True)
            self.assertEqual(cs_v.returncode, 0, f"codesign --verify failed:\n{cs_v.stderr}")

            # Verify both app root and Helpers/toolchain path forms
            rep_app = bt.verify_toolchain(app, check_codesign=True)
            self.assertTrue(rep_app["passed"], rep_app["problems"])
            rep_tc = bt.verify_toolchain(helpers_tc, check_codesign=True)
            self.assertTrue(rep_tc["passed"], rep_tc["problems"])

            # Verify scan_macos_bundle accepts the split-bundled app cleanly
            scan_rep = smb.scan_bundle(
                app,
                expected_bundle_id="com.immortal.violet.agent",
                expected_arch="arm64",
                team_id="3UGCLFLDJ6",
                verify_signed=False,
                allow_resource_macho=False,
                extra_forbidden_terms=[],
            )
            self.assertTrue(scan_rep["passed"], scan_rep["problems"])

            # Mutating a manifest-tracked file breaks verify_toolchain
            (res_tc / "THIRD_PARTY_TOOLCHAIN_NOTICES.txt").write_text("tampered\n", encoding="utf-8")
            rep_bad = bt.verify_toolchain(app)
            self.assertFalse(rep_bad["passed"])
            self.assertTrue(any("SHA-256 mismatch" in p for p in rep_bad["problems"]))


if __name__ == "__main__":
    unittest.main()
