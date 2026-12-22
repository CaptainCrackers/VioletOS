"""Build native Rust and C VioletOS apps on Windows, with the upstream ELF checks."""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
WINDOWS = Path(__file__).resolve().parent
TOOLCHAIN = WINDOWS / "target/native-toolchain"
ZIG_VERSION = "0.17.1"
sys.path.append(str(ROOT / "tools"))
import elf_check
from violet_dev import build_vmf1_envelope


@dataclass(frozen=True)
class Architecture:
    rust_target: str
    zig_target: str
    rust_cpu: tuple[str, ...]
    c_cpu: tuple[str, ...]


# The handset CPU features are the same as tools/build_initfs.py::ARCHES.
ARCHES = {
    "aarch64": Architecture("aarch64-unknown-linux-musl", "aarch64-linux-musl",
                           ("target-cpu=cortex-a53", "target-feature=-outline-atomics"),
                           ("-mcpu=cortex_a53", "-mno-outline-atomics")),
    "aarch32": Architecture("armv7-unknown-linux-musleabihf", "arm-linux-musleabihf",
                           ("target-cpu=cortex-a53", "target-feature=+neon"),
                           ("-mcpu=cortex_a53", "-mfpu=neon", "-mfloat-abi=hard")),
}


def zig_executable() -> Path:
    override = os.environ.get("VIOLET_WINDOWS_ZIG")
    path = Path(override) if override else TOOLCHAIN / f"zig-x86_64-windows-{ZIG_VERSION}" / "zig.exe"
    if not path.is_file():
        raise RuntimeError("Zig is missing. Run python companion/windows/prepare_native.py first.")
    return path.resolve()


def rust_tools(architecture: Architecture):
    rustc = shutil.which("rustc")
    cargo = shutil.which("cargo")
    if not rustc or not cargo:
        raise RuntimeError("Install Rust using rustup and run prepare_native.py first")
    sysroot = Path(subprocess.check_output([rustc, "--print", "sysroot"], text=True).strip())
    version = subprocess.check_output([rustc, "-vV"], text=True)
    host = next(line.split(": ", 1)[1] for line in version.splitlines() if line.startswith("host: "))
    linker = sysroot / "lib/rustlib" / host / "bin/rust-lld.exe"
    crt = sysroot / "lib/rustlib" / architecture.rust_target / "lib/self-contained"
    if not linker.is_file() or not (crt / "rcrt1.o").is_file():
        raise RuntimeError(f"Prepare the Rust target {architecture.rust_target} first")
    return rustc, cargo, linker, crt, version


def seal_object(rustc: str, architecture: Architecture, work: Path, version: str) -> Path:
    """Compile Violet's own RELRO initializer with a stable, content-keyed path."""
    source = ROOT / "tools/relro_seal.rs"
    key = hashlib.sha256(source.read_bytes() + version.encode()).hexdigest()[:16]
    output = work / f"relro-{key}.o"
    if output.is_file():
        return output
    with tempfile.TemporaryDirectory(dir=work) as folder:
        staged = Path(folder) / "relro.o"
        subprocess.run([rustc, "--edition=2021", "--crate-type=lib", "--emit=obj", "-C", "opt-level=2",
                        "-C", "panic=abort", "-C", "relocation-model=pic", "-C", "codegen-units=1",
                        "--target", architecture.rust_target, source, "-o", staged], check=True)
        os.replace(staged, output)
    return output


def rust_flags(architecture: Architecture, linker: Path, crt: Path, seal: Path) -> list[str]:
    """The same static-PIE startup objects and constraints as upstream pie_flags."""
    flags = ["-C", "relocation-model=pic", "-C", "link-self-contained=no", "-C", f"linker={linker}", "-C", "linker-flavor=ld.lld"]
    for cpu in architecture.rust_cpu:
        flags.extend(("-C", cpu))
    for argument in ("-pie", "--no-dynamic-linker", "-static", "-z", "text", "-z", "relro",
                     crt / "rcrt1.o", crt / "crti.o", crt / "crtbeginS.o", f"-L{crt}", seal,
                     crt / "crtendS.o", crt / "crtn.o"):
        flags.extend(("-C", f"link-arg={argument}"))
    return flags


def rust_binary(source: Path, architecture: Architecture, work: Path, bin_name: str | None):
    rustc, cargo, linker, crt, version = rust_tools(architecture)
    manifest = source / "Cargo.toml"
    metadata = json.loads(subprocess.check_output([cargo, "metadata", "--format-version=1", "--no-deps", "--manifest-path", manifest], text=True))
    package = next((item for item in metadata["packages"] if Path(item["manifest_path"]).resolve() == manifest.resolve()), None)
    if package is None:
        raise ValueError("Select a Rust package folder containing its own Cargo.toml")
    binaries = [target["name"] for target in package["targets"] if "bin" in target["kind"]]
    chosen = bin_name or package.get("default_run") or (binaries[0] if len(binaries) == 1 else None)
    if chosen not in binaries:
        raise ValueError(f"Select a Rust binary with --bin (available: {', '.join(binaries)})")
    zig = zig_executable()
    seal = seal_object(rustc, architecture, work, version)
    target_key = architecture.rust_target.replace("-", "_")
    env = dict(os.environ)
    env.update({"PATH": str(zig.parent) + os.pathsep + env.get("PATH", ""), "CRATE_CC_NO_DEFAULTS": "1", "CARGO_TARGET_DIR": str(work / "cargo"), "RUSTC": rustc,
                "CARGO_ENCODED_RUSTFLAGS": "\x1f".join(rust_flags(architecture, linker, crt, seal)),
                f"CC_{target_key}": f'zig.exe cc -target {architecture.zig_target}',
                f"AR_{target_key}": "zig.exe ar",
                f"CFLAGS_{target_key}": " ".join(("-fPIC", *architecture.c_cpu)),
                "CARGO_PROFILE_RELEASE_PANIC": "abort", "CARGO_PROFILE_RELEASE_STRIP": "symbols"})
    command = [cargo, "build", "--release", "--target", architecture.rust_target, "--manifest-path", manifest, "--bin", chosen, "--message-format=json-render-diagnostics"]
    if (Path(metadata["workspace_root"]) / "Cargo.lock").is_file():
        command.append("--locked")
    binary = None
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, text=True, encoding="utf-8", errors="replace") as process:
        for line in process.stdout:
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                print(line, end="")
                continue
            if message.get("reason") == "compiler-message":
                print(message["message"].get("rendered") or "", end="", file=sys.stderr)
            elif message.get("reason") == "compiler-artifact" and message.get("executable") and message["target"]["name"] == chosen:
                binary = Path(message["executable"])
        if process.wait() != 0:
            raise RuntimeError("Rust app compilation failed")
    if binary is None or not binary.is_file():
        raise RuntimeError("Cargo did not report an executable for the requested app")
    return binary.read_bytes()


def c_binary(source: Path, architecture: Architecture, work: Path):
    zig = zig_executable()
    rustc, _, linker, crt, version = rust_tools(architecture)
    seal = seal_object(rustc, architecture, work, version)
    sources = sorted(source.glob("*.c"))
    if not sources:
        raise ValueError("C app folder must contain at least one .c file")

    with tempfile.TemporaryDirectory(dir=work) as folder:
        folder = Path(folder)
        runtime_source = folder / "compiler_rt.zig"
        runtime_source.write_text("comptime {}\n", encoding="utf-8")
        builtins = folder / "libcompiler_rt.a"
        subprocess.run([zig, "build-lib", runtime_source, "-target", architecture.zig_target,
                        "-O", "ReleaseFast", "-fPIC", "-fcompiler-rt", f"-femit-bin={builtins}"], check=True)
        objects = []
        for index, path in enumerate(sources):
            obj = folder / f"source-{index}.o"
            subprocess.run([zig, "cc", "-target", architecture.zig_target, *architecture.c_cpu,
                            "-O2", "-fPIE", "-pthread", "-c", path, "-o", obj], check=True)
            objects.append(obj)
        binary = folder / "app.elf"
        # Use the same lld, musl static-PIE entrypoint and RELRO initializer as
        # Rust. Zig supplies compatible cross-target C headers and objects.
        subprocess.run([linker, "-flavor", "gnu", "-pie", "--no-dynamic-linker", "-static", "-z", "text", "-z", "relro", "-s", "-o", binary,
                        crt / "rcrt1.o", crt / "crti.o", crt / "crtbeginS.o", *objects, seal,
                        f"-L{crt}", "--start-group", "-lc", "-lunwind", builtins, "--end-group",
                        crt / "crtendS.o", crt / "crtn.o"], check=True)
        return binary.read_bytes()


def build(source: Path, output: Path, arch: str, bin_name: str | None = None) -> Path:
    source, output = source.resolve(), output.resolve()
    if not source.is_dir():
        raise ValueError("Select an app source folder")
    if output.suffix.lower() not in {".pkg", ".elf"}:
        raise ValueError("Select a native app package or ELF output file")
    if bin_name and not (source / "Cargo.toml").is_file():
        raise ValueError("--bin applies only to Rust packages")
    architecture = ARCHES[arch]
    key = hashlib.sha256(str(source).encode()).hexdigest()[:16]
    work = WINDOWS / "target/native-builds" / arch / key
    work.mkdir(parents=True, exist_ok=True)
    data = rust_binary(source, architecture, work, bin_name) if (source / "Cargo.toml").is_file() else c_binary(source, architecture, work)
    if elf_check.elf_arch(data) != arch:
        raise ValueError("Native compiler did not produce a matching ARM executable")
    elf_check.check({"app": data}, arch=arch)
    manifest = source / "manifest.txt"
    if manifest.is_file():
        data = build_vmf1_envelope(data, manifest.read_text(encoding="utf-8-sig"))
    if len(data) > 8 << 20:
        raise ValueError("Native app exceeds the handset's 8 MiB transfer limit")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as folder:
        staged = Path(folder) / "app.pkg"
        staged.write_bytes(data)
        os.replace(staged, output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--arch", choices=ARCHES, default="aarch64")
    parser.add_argument("--bin", help="Rust binary target if the crate has more than one")
    args = parser.parse_args()
    print(build(args.source, args.output, args.arch, args.bin))


if __name__ == "__main__":
    main()
