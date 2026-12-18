#!/usr/bin/env python3
"""Unit tests for tools/violet_toolchain.py and hermetic build pipeline integration."""
from __future__ import annotations

import ast
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "tools"
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

import agent_build  # noqa: E402
import build_initfs  # noqa: E402
import build_python  # noqa: E402
import violet_build_cas as cas  # noqa: E402
import violet_emu  # noqa: E402
import violet_toolchain as tc  # noqa: E402


def _make_exe(path: Path, body: str = "#!/bin/sh\nexit 0\n") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body)
    path.chmod(0o755)
    return path


def _make_fake_toolchain(
    root: Path,
    *,
    split_resources: Path | None = None,
    with_rustc_target: str = "aarch64-unknown-linux-musl",
    musl_libc_bytes: bytes = b"fake-libc-archive",
) -> Path:
    """Create a realistic hermetic toolchain tree (optionally split into Helpers/Resources symlinks)."""
    data_base = split_resources if split_resources is not None else root
    root.mkdir(parents=True, exist_ok=True)
    data_base.mkdir(parents=True, exist_ok=True)

    # Non-Mach-O data files live in data_base.
    (data_base / "manifest.json").write_text(json.dumps({
        "schema_version": 1,
        "arch": "arm64",
        "rust_version": "1.91.1",
        "llvm_version": "19.0.1",
        "python_version": "3.12",
        "musl_version": "1.2.5",
        "tools": {name: f"bin/{name}" for name in (
            "clang", "clang-19", "lld", "ld.lld", "llvm-ar", "llvm-ranlib",
            "llvm-objcopy", "llvm-strip", "llvm-nm", "llvm-objdump", "llvm-readelf",
            "rustc", "cargo", "host-cc", "python3", "python3.12", "cmake", "ninja", "dtc",
        )},
        "paths": {
            "musl_sysroot_aarch64": "sysroot/aarch64-unknown-linux-musl",
            "sdk": "sdk/macosx-tbd",
            "cargo_home": "cargo-home",
        },
    }))
    _make_exe(data_base / "bin/host-cc", '#!/bin/sh\nexec "${0%/*}/clang" "$@"\n')
    (data_base / "lib/clang/19/lib/linux").mkdir(parents=True, exist_ok=True)
    (data_base / "lib/clang/19/lib/linux/libclang_rt.builtins-aarch64-android.a").write_bytes(b"builtins")
    (data_base / f"lib/rustlib/{with_rustc_target}/lib/self-contained").mkdir(parents=True, exist_ok=True)
    for crt in ("rcrt1.o", "crti.o", "crtbeginS.o", "crtendS.o", "crtn.o"):
        (data_base / f"lib/rustlib/{with_rustc_target}/lib/self-contained/{crt}").write_bytes(b"crt")
    sysroot = data_base / "sysroot/aarch64-unknown-linux-musl"
    (sysroot / "include").mkdir(parents=True, exist_ok=True)
    (sysroot / "include/stdio.h").write_text("/* fake stdio */\n")
    (sysroot / "lib").mkdir(parents=True, exist_ok=True)
    (sysroot / "lib/libc.a").write_bytes(musl_libc_bytes)
    for obj in ("crt1.o", "rcrt1.o", "Scrt1.o", "crti.o", "crtn.o"):
        (sysroot / "lib" / obj).write_bytes(b"obj")
    (sysroot / ".violet-musl-manifest.json").write_text(json.dumps({
        "musl_version": "1.2.5",
        "source_sha256": build_python.MUSL[2],
        "cflags": build_python.TARGETS["aarch64"].flags,
        "libc_sha256": hashlib.sha256(musl_libc_bytes).hexdigest(),
    }))
    (data_base / "sdk/macosx-tbd/usr/lib").mkdir(parents=True, exist_ok=True)
    (data_base / "sdk/macosx-tbd/usr/lib/libSystem.B.tbd").write_text("--- !tapi-tbd\n")
    (data_base / "cargo-home/registry/cache").mkdir(parents=True, exist_ok=True)
    (data_base / "cargo-home/registry/cache/fake.crate").write_bytes(b"crate")

    # Executables live in root/bin.
    rustc_body = (
        f'#!/bin/sh\n'
        f'root=$(cd "$(dirname "$0")/.." && pwd)\n'
        f'if [ "$1" = "--print" ] && [ "$2" = "sysroot" ]; then echo "$root"; exit 0; fi\n'
        f'if [ "$1" = "-vV" ]; then echo "rustc 1.91.1"; echo "host: aarch64-apple-darwin"; exit 0; fi\n'
        f'exit 0\n'
    )
    py_body = (
        '#!/bin/sh\n'
        'if [ "$1" = "-c" ]; then echo "3.12"; exit 0; fi\n'
        'exit 0\n'
    )
    for exe in ("clang", "clang-19", "lld", "ld.lld", "llvm-ar", "llvm-ranlib",
                "llvm-objcopy", "llvm-strip", "llvm-nm", "llvm-objdump", "llvm-readelf",
                "cargo", "cmake", "ninja", "dtc"):
        _make_exe(root / "bin" / exe, f'#!/bin/sh\necho "{exe} 19.0.1"\n')
    _make_exe(root / "bin/rustc", rustc_body)
    _make_exe(root / "bin/python3.12", py_body)
    (root / "bin/python3").symlink_to("python3.12")

    if split_resources is not None:
        # Mirror app-bundle split: Helpers/toolchain symlinks data & scripts into Resources/toolchain.
        rel_res = os.path.relpath(data_base, root)
        (root / "manifest.json").symlink_to(f"{rel_res}/manifest.json")
        (root / "bin/host-cc").symlink_to(f"../{rel_res}/bin/host-cc")
        for sub in ("lib", "sysroot", "sdk", "cargo-home"):
            (root / sub).symlink_to(f"{rel_res}/{sub}")
    return root


class ToolchainDiscoveryTests(unittest.TestCase):
    def setUp(self) -> None:
        tc._rustc_info.cache_clear()
        tc._python_version.cache_clear()

    def test_discovery_priority_order(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            env_tc = _make_fake_toolchain(base / "env-tc")
            app_root = base / "Violet Agent Preview.app/Contents"
            bundle_runtime = app_root / "Resources/violet-runtime"
            bundle_runtime.mkdir(parents=True)
            bundle_tc = _make_fake_toolchain(
                app_root / "Helpers/toolchain",
                split_resources=app_root / "Resources/toolchain",
            )
            support = base / "Support"
            support_tc = _make_fake_toolchain(support / "toolchain/active")
            staged_tc = _make_fake_toolchain(base / "repo/build/toolchain/staged")

            # 1. VIOLET_TOOLCHAIN_DIR wins over bundle, support, staged.
            env = {
                "VIOLET_TOOLCHAIN_DIR": str(env_tc),
                "VIOLET_AGENT_SUPPORT_DIR": str(support),
                "PATH": "/usr/bin:/bin",
            }
            self.assertEqual(tc.find_toolchain_root(repo=bundle_runtime, env=env), env_tc)

            # 2. Bundle ../../Helpers/toolchain wins over support and staged.
            env.pop("VIOLET_TOOLCHAIN_DIR")
            self.assertEqual(tc.find_toolchain_root(repo=bundle_runtime, env=env), bundle_tc)

            # 3. VIOLET_AGENT_SUPPORT_DIR/toolchain/active wins over staged.
            non_bundle_repo = base / "repo"
            self.assertEqual(tc.find_toolchain_root(repo=non_bundle_repo, env=env), support_tc)

            # 4. <repo>/build/toolchain/staged when support dir has no active toolchain.
            env.pop("VIOLET_AGENT_SUPPORT_DIR")
            self.assertEqual(tc.find_toolchain_root(repo=non_bundle_repo, env=env), staged_tc)

            # 5. Disabled or absent returns None.
            self.assertIsNone(tc.find_toolchain_root(repo=base / "empty", env={"PATH": "/usr/bin:/bin"}))
            self.assertIsNone(tc.find_toolchain_root(repo=non_bundle_repo, env={"VIOLET_HERMETIC_TOOLCHAIN": "0"}))

    def test_split_bundle_paths_never_realpath_away_from_helpers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            app_root = base / "Violet Agent Preview.app/Contents"
            runtime = app_root / "Resources/violet-runtime"
            runtime.mkdir(parents=True)
            helpers_tc = _make_fake_toolchain(
                app_root / "Helpers/toolchain",
                split_resources=app_root / "Resources/toolchain",
            )
            env = {"PATH": "/usr/bin:/bin"}
            with patch.object(tc.sys, "platform", "darwin"), patch.object(tc, "XCODE_SDK_GLOBS", ()):
                built = tc.apply_build_env(env, repo=runtime)
            self.assertEqual(built["VIOLET_TOOLCHAIN_DIR"], str(helpers_tc))
            self.assertEqual(built["RUSTC"], str(helpers_tc / "bin/rustc"))
            self.assertEqual(built["CARGO"], str(helpers_tc / "bin/cargo"))
            self.assertEqual(built["CC_aarch64_unknown_linux_musl"], str(helpers_tc / "bin/clang"))
            self.assertEqual(built["AR_aarch64_unknown_linux_musl"], str(helpers_tc / "bin/llvm-ar"))
            self.assertEqual(built["CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER"], str(helpers_tc / "bin/ld.lld"))
            self.assertEqual(built["CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER"], str(helpers_tc / "bin/host-cc"))
            self.assertEqual(built["SDKROOT"], str(helpers_tc / "sdk/macosx-tbd"))
            self.assertEqual(built["CC_aarch64_apple_darwin"], str(helpers_tc / "bin/host-cc"))
            self.assertEqual(built["AR_aarch64_apple_darwin"], str(helpers_tc / "bin/llvm-ar"))
            self.assertEqual(built["VIOLET_HOST_PYTHON"], str(helpers_tc / "bin/python3.12"))
            self.assertEqual(built["PYTHONDONTWRITEBYTECODE"], "1")
            self.assertNotIn("DYLD_FALLBACK_LIBRARY_PATH", built)
            self.assertNotIn("CARGO_HOME", built)
            self.assertTrue(built["PATH"].startswith(str(helpers_tc / "bin")))
            self.assertEqual(tc.find_musl_sysroot("aarch64", repo=runtime, env=env),
                             helpers_tc / "sysroot/aarch64-unknown-linux-musl")
            self.assertEqual(tc.find_builtins("aarch64", repo=runtime, env=env),
                             helpers_tc / "lib/clang/19/lib/linux/libclang_rt.builtins-aarch64-android.a")
            self.assertEqual(tc.find_cargo_home(repo=runtime, env=env), helpers_tc / "cargo-home")

    @patch.object(tc.sys, "platform", "darwin")
    def test_host_cc_linker_with_xcode_sdk_present(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            tc_root = _make_fake_toolchain(base / "tc")
            fake_sdk = base / "MacOSX.sdk"
            fake_sdk.mkdir()
            env = {"VIOLET_TOOLCHAIN_DIR": str(tc_root), "SDKROOT": str(fake_sdk), "PATH": "/usr/bin:/bin"}
            host_cc, sdk = tc.find_host_cc_linker(repo=base, env=env)
            self.assertEqual(host_cc, tc_root / "bin/host-cc")
            self.assertIsNone(sdk)
            built = tc.apply_build_env(env, repo=base)
            self.assertEqual(built["CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER"], str(tc_root / "bin/host-cc"))
            self.assertEqual(built["SDKROOT"], str(fake_sdk))
            self.assertEqual(built["PYTHONDONTWRITEBYTECODE"], "1")
            self.assertNotIn("CC_aarch64_apple_darwin", built)

    def test_non_hermetic_rust_lld_sets_dyld_only_when_libllvm_present(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            sysroot = base / "rustup/toolchains/1.98-aarch64-apple-darwin"
            host = "aarch64-apple-darwin"
            rustc = _make_exe(
                sysroot / "bin/rustc",
                f'#!/bin/sh\nif [ "$1" = "--print" ]; then echo "{sysroot}"; fi\n'
                f'if [ "$1" = "-vV" ]; then echo "host: {host}"; fi\n',
            )
            lld = _make_exe(sysroot / "lib/rustlib" / host / "bin/rust-lld")
            (sysroot / "lib/rustlib/aarch64-unknown-linux-musl").mkdir(parents=True)
            # Without libLLVM.dylib -> no DYLD fallback needed.
            found_lld, dyld = tc.find_lld(rustc, repo=base, env={"VIOLET_HERMETIC_TOOLCHAIN": "0"})
            self.assertEqual(found_lld, lld)
            self.assertIsNone(dyld)
            # With libLLVM.dylib -> DYLD fallback returned.
            (sysroot / "lib/libLLVM.dylib").write_bytes(b"")
            found_lld, dyld = tc.find_lld(rustc, repo=base, env={"VIOLET_HERMETIC_TOOLCHAIN": "0"})
            self.assertEqual(found_lld, lld)
            self.assertEqual(dyld, sysroot / "lib")


class ReadOnlyCasAndMuslCloneTests(unittest.TestCase):
    def test_cas_dir_falls_back_on_app_bundle_and_readonly_repo(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base / "tmp").mkdir()
            bundle_repo = base / "Violet Agent.app/Contents/Resources/violet-runtime"
            bundle_repo.mkdir(parents=True)
            prev_tempdir = tempfile.tempdir
            tempfile.tempdir = None
            try:
                with patch.dict(os.environ, {"TMPDIR": str(base / "tmp")}, clear=False):
                    os.environ.pop("VIOLET_CAS_DIR", None)
                    d = cas.cas_dir(bundle_repo, "initfs")
                    self.assertTrue(cas.cas_writable(d))
                    self.assertFalse((bundle_repo / "build/cas").exists())
                    self.assertTrue(str(d.resolve()).startswith(str((base / "tmp").resolve())))

                # Read-only checkout outside .app also falls back cleanly.
                ro_repo = base / "ro-repo"
                ro_repo.mkdir()
                ro_repo.chmod(0o555)
                try:
                    with patch.dict(os.environ, {"TMPDIR": str(base / "tmp")}, clear=False):
                        os.environ.pop("VIOLET_CAS_DIR", None)
                        d2 = cas.cas_dir(ro_repo, "initfs")
                        self.assertTrue(cas.cas_writable(d2))
                        with cas.cas_lock(ro_repo / "unwritable/a.lock"):
                            pass
                finally:
                    ro_repo.chmod(0o755)
            finally:
                tempfile.tempdir = prev_tempdir

            # VIOLET_CAS_DIR override wins.
            explicit = base / "custom-cas"
            with patch.dict(os.environ, {"VIOLET_CAS_DIR": str(explicit)}):
                self.assertEqual(cas.cas_dir(bundle_repo, "initfs"), explicit / "initfs")

    def test_relro_seal_uses_cas_when_repo_readonly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            bundle_repo = base / "Violet Agent Preview.app/Contents/Resources/violet-runtime"
            (bundle_repo / "tools").mkdir(parents=True)
            (bundle_repo / "tools/relro_seal.rs").write_text("#[no_mangle] pub static SEAL: u8 = 0;\n")
            fake_tc = _make_fake_toolchain(base / "tc")
            fake_cas = base / "cas"
            real_run = subprocess.run

            def fake_run(cmd, **kwargs):
                if "-o" in cmd:
                    out_idx = cmd.index("-o") + 1
                    Path(cmd[out_idx]).write_bytes(b"\x7fELF" + b"\0" * 60)
                    return subprocess.CompletedProcess(cmd, 0)
                return real_run(cmd, **kwargs)

            with patch.dict(os.environ, {
                "VIOLET_TOOLCHAIN_DIR": str(fake_tc),
                "VIOLET_CAS_DIR": str(fake_cas),
                "PATH": "/usr/bin:/bin",
            }), patch.object(build_initfs, "ROOT", bundle_repo), \
                    patch.dict(build_initfs.ARCHES["aarch64"], {"seal": bundle_repo / "build/open-toolchain/aarch64/relro-seal.o"}), \
                    patch.object(build_initfs, "seals", return_value=True), \
                    patch.object(subprocess, "run", side_effect=fake_run):
                seal_path = build_initfs.relro_seal(arch="aarch64")
            self.assertTrue(seal_path.is_file())
            self.assertTrue(str(seal_path).startswith(str(fake_cas)))
            self.assertFalse((bundle_repo / "build").exists())

    def test_guest_python_metadata_and_cache(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            t = build_python.Target("aarch64", "", "aarch64-linux-musl", "aarch64-android", Path(tmp))
            lib = t.pyroot / "lib/python3.12"
            lib.mkdir(parents=True)
            config = lib / "_sysconfigdata__linux_aarch64-linux-gnu.py"
            binary = t.pyroot / "bin/python3"
            binary.parent.mkdir()
            binary.write_bytes(b"interpreter")
            source = "/Users/test/Build Folder"
            settings = {"CC": source + "/bin/clang", "SIZEOF_VOID_P": 8,
                        "CFLAGS": "-I" + source + "/include", "prefix": "/"}
            config.write_text("build_time_vars = " + repr(settings))
            build_python.portable_sysconfig(lib, [(source, "/violet"), (source + "/bin/clang", "clang")])
            result = ast.literal_eval(ast.parse(config.read_text()).body[0].value)
            self.assertEqual(result, dict(settings, CC="clang", CFLAGS="-I/violet/include"))
            self.assertFalse(build_python.runtime_current(t))
            t.python_build.mkdir()
            stamp = t.python_build / ".installed-runtime"
            stamp.write_text(build_python.runtime_stamp(t))
            self.assertTrue(build_python.runtime_current(t))
            binary.write_bytes(b"old interpreter")
            self.assertFalse(build_python.runtime_current(t))
            binary.write_bytes(b"interpreter")
            config.write_text("build_time_vars = " + repr(settings))
            self.assertFalse(build_python.runtime_current(t))

    def test_build_musl_clones_verified_hermetic_sysroot_without_network(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            app_root = base / "Violet Agent Preview.app/Contents"
            tc_root = _make_fake_toolchain(
                app_root / "Helpers/toolchain",
                split_resources=app_root / "Resources/toolchain",
                musl_libc_bytes=b"hermetic-musl-libc-bytes",
            )
            work = base / "work-out/aarch64"
            t = build_python.Target(
                "aarch64",
                build_python.TARGETS["aarch64"].flags,
                "aarch64-linux-musl",
                "aarch64-android",
                work,
            )
            with patch.dict(os.environ, {"VIOLET_TOOLCHAIN_DIR": str(tc_root)}), \
                    patch.object(build_python, "fetch", side_effect=AssertionError("must not fetch")):
                build_python.build_musl(t)
            self.assertEqual((t.sysroot / "lib/libc.a").read_bytes(), b"hermetic-musl-libc-bytes")
            self.assertTrue((t.sysroot / ".violet-musl-key").is_file())
            self.assertTrue(os.access(str(t.sysroot / "lib/libc.a"), os.W_OK))
            # Tampered libc.a sha256 fails verification.
            (tc_root / "sysroot/aarch64-unknown-linux-musl/lib/libc.a").write_bytes(b"corrupted")
            with patch.dict(os.environ, {"VIOLET_TOOLCHAIN_DIR": str(tc_root)}):
                self.assertIsNone(build_python._verified_hermetic_musl_sysroot(t))


class AgentBuildAndEmuTests(unittest.TestCase):
    def setUp(self) -> None:
        tc._rustc_info.cache_clear()
        tc._python_version.cache_clear()

    def test_agent_build_setup_and_environment_hermetic_with_spaces(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = base / "Violet Agent Preview.app/Contents/Resources/violet-runtime"
            helpers_tc = _make_fake_toolchain(
                base / "Violet Agent Preview.app/Contents/Helpers/toolchain",
                split_resources=base / "Violet Agent Preview.app/Contents/Resources/toolchain",
            )
            shutil.copytree(ROOT / "tools/agent-workspace", repo / "tools/agent-workspace")
            (repo / "apps/lib/python").mkdir(parents=True)
            (repo / "apps/lib/python/violet.py").write_text("# stub\n")
            (repo / "apps/lib/python/studio.py").write_text("# stub\n")
            (repo / "apps/lib/violet").mkdir(parents=True)
            (repo / "apps/Cargo.lock").write_text("# lock\n")
            (repo / "tools/agent-example/stopwatch/src").mkdir(parents=True)
            (repo / "tools/agent-example/stopwatch/Cargo.toml").write_text('[package]\nname = "stopwatch"\n')
            (repo / "tools/agent-example/stopwatch/src/main.rs").write_text("fn main() {}\n")

            work = base / "Application Support/Violet Agent/studio-workspace"
            # Request the bundled linker without making Linux use the macOS copy utility.
            env = {"PATH": "/usr/bin:/bin", "VIOLET_CAS_DIR": str(base / "cas"),
                   "VIOLET_HERMETIC_HOST_CC": "1"}
            with patch.dict(os.environ, env, clear=True), \
                    patch.object(agent_build, "ROOT", repo), \
                    patch.object(agent_build, "TEMPLATE", repo / "tools/agent-workspace"), \
                    patch.object(build_initfs, "ROOT", repo), \
                    patch.object(agent_build, "build", return_value=0):
                rc = agent_build.setup(work)
                self.assertEqual(rc, 0)
                cargo, env, arch = agent_build.environment(work, target_flags=False)

            self.assertEqual(arch, "aarch64")
            self.assertEqual(cargo, helpers_tc / "bin/cargo")
            self.assertEqual(env["RUSTC"], str(helpers_tc / "bin/rustc"))
            self.assertEqual(env["CC_aarch64_unknown_linux_musl"], str(helpers_tc / "bin/clang"))
            self.assertEqual(env["AR_aarch64_unknown_linux_musl"], str(helpers_tc / "bin/llvm-ar"))
            self.assertEqual(env["CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER"], str(helpers_tc / "bin/ld.lld"))
            self.assertEqual(env["CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER"], str(helpers_tc / "bin/host-cc"))
            self.assertTrue(env["PATH"].startswith(str(helpers_tc / "bin")))

            # Cargo.toml uses json.dumps absolute path (not relative cross-volume path).
            toml = (work / "Cargo.toml").read_text()
            self.assertIn(json.dumps(str(repo / "apps/lib/violet")), toml)
            self.assertNotIn("@VIOLET@", toml)

            # .cargo-home was cloned as a writable directory, not a symlink into the app bundle.
            self.assertTrue((work / ".cargo-home/registry/cache/fake.crate").is_file())
            self.assertFalse((work / ".cargo-home").is_symlink())
            self.assertTrue(os.access(str(work / ".cargo-home"), os.W_OK))

            # Generated build / build-server / release scripts use hermetic python, not hardcoded /usr/bin/python3.
            for cmd_name in ("build", "build-server", "release"):
                script_text = (work / cmd_name).read_text()
                self.assertNotIn("exec /usr/bin/python3", script_text)
                self.assertIn("VIOLET_HOST_PYTHON", script_text)
                self.assertIn(str(helpers_tc / "bin/python3"), script_text)
                self.assertNotIn("@ROOT@", script_text)
                self.assertNotIn("@PYTHON@", script_text)

            # refresh_sdk propagates updated @PYTHON@ / Cargo.toml into cloned workspaces.
            clone_ws = base / "cloned-ws"
            with patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}, clear=True), \
                    patch.object(agent_build, "ROOT", repo):
                agent_build.clone_workspace(work, clone_ws)
            self.assertIn(str(helpers_tc / "bin/python3"), (clone_ws / "build").read_text())
            self.assertIn(json.dumps(str(repo / "apps/lib/violet")), (clone_ws / "Cargo.toml").read_text())

    def test_violet_emu_root_override_and_stripped_env(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            tc_root = _make_fake_toolchain(base / "tc")
            override_root = base / "os-workspace"
            override_root.mkdir()
            parser = violet_emu.build_parser()
            args_app = parser.parse_args(["build-app", "home", "--offline", "--root", str(override_root)])
            args_os = parser.parse_args(["build-os", "--initfs-only", "--root", str(override_root)])
            self.assertEqual(violet_emu._effective_root(args_app), override_root.resolve())
            self.assertEqual(violet_emu._effective_root(args_os), override_root.resolve())

            with patch.dict(os.environ, {"VIOLET_TOOLCHAIN_DIR": str(tc_root), "PATH": "/usr/bin:/bin"}, clear=True):
                self.assertEqual(violet_emu._find_python_310_plus(repo=override_root), tc_root / "bin/python3.12")
                self.assertEqual(
                    violet_emu._find_rustc_for_target("aarch64-unknown-linux-musl", repo=override_root),
                    tc_root / "bin/rustc",
                )
                env = violet_emu._configured_build_env("aarch64-unknown-linux-musl", repo=override_root)
                self.assertEqual(env["RUSTC"], str(tc_root / "bin/rustc"))
                self.assertEqual(env["CC_aarch64_unknown_linux_musl"], str(tc_root / "bin/clang"))
                self.assertEqual(env["CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER"], str(tc_root / "bin/ld.lld"))
                self.assertTrue(env["PATH"].startswith(str(tc_root / "bin")))


if __name__ == "__main__":
    unittest.main()
