#!/usr/bin/env python3
"""The one place VioletOS's build scripts find their host tools.

A *hermetic toolchain* is a self-contained arm64 macOS tree (staged by
companion/mac/scripts/bundle_toolchain.py) holding everything the OS and app
builds need, so a Mac without Xcode, the Android NDK, rustup or Homebrew can
still build:

    <root>/manifest.json
    <root>/bin/{clang-19,clang,lld,ld.lld,ld64.lld,rust-lld,llvm-ar,llvm-ranlib,
               llvm-objcopy,llvm-strip,llvm-nm,llvm-objdump,llvm-readobj,
               llvm-readelf,rustc,cargo,host-cc,python3.12,python3,cmake,ninja,dtc}
    <root>/lib/{libc++.dylib,librustc_driver-*.dylib,clang/19/...,rustlib/...}
    <root>/sysroot/aarch64-unknown-linux-musl/{include,lib/libc.a,...,.violet-musl-manifest.json}
    <root>/sdk/macosx-tbd/usr/lib/*.tbd
    <root>/cargo-home/          (read-only seed: copy it before running cargo)

The root is found, in order, at:
    1. $VIOLET_TOOLCHAIN_DIR (when it holds manifest.json or bin/)
    2. <App>.app/Contents/Helpers/toolchain, when this file runs from
       <App>.app/Contents/Resources/violet-runtime/tools
    3. $VIOLET_AGENT_SUPPORT_DIR/toolchain/active
    4. <repo>/build/toolchain/staged
Otherwise there is none, and every finder falls back to what the build always
used (ANDROID_NDK_HOME, RUSTC, PATH, build/*/rustup, ~/.rustup, ...), so CI and
existing developer machines build exactly as before.
VIOLET_HERMETIC_TOOLCHAIN=0 turns discovery off.

Inside an app bundle the toolchain is split by codesign (Mach-Os in
Contents/Helpers/toolchain, data in Contents/Resources/toolchain, joined by
relative symlinks), so paths here are never realpath()ed before their
siblings are joined. Python 3.9 compatible, no dependencies.

    python3 tools/violet_toolchain.py            # what was found, as JSON
    python3 tools/violet_toolchain.py env        # the build environment, as shell exports
"""
from __future__ import annotations

from functools import lru_cache
import glob
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

HERE = Path(os.path.abspath(__file__)).parent
ROOT = HERE.parent

NDK_VERSION = "28.2.13676358"
PINNED_RUST = "1.91.1"
OK_X20_HOST_TOOLS = Path.home() / "Documents/Codex/2026-11-23/ok-x20/work/host-tools"
UV_PYTHON_ROOT = Path.home() / ".local/share/uv/python"

# Rust's musl target per VioletOS architecture, and the compiler-rt builtins name.
MUSL_TRIPLES = {"aarch64": "aarch64-unknown-linux-musl", "aarch32": "armv7-unknown-linux-musleabihf"}
_ARCH_ALIASES = {"aarch64": "aarch64", "arm64": "aarch64", "aarch32": "aarch32", "arm": "aarch32",
                 "armv7": "aarch32", "armhf": "aarch32"}
_BUILTINS_ARCH = {"aarch64": "aarch64", "aarch32": "arm"}
_MUSL_ALT_DIRS = {"aarch64": ("aarch64-linux-musl",), "aarch32": ("armv7-linux-musleabihf", "arm-linux-musleabihf")}

# Apple SDK locations that mean "Xcode or the Command Line Tools are really installed".
XCODE_SDK_GLOBS = (
    "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
    "/Applications/Xcode*.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
)


def _in_app_bundle(path) -> bool:
    return ".app/Contents/" in str(path)


# A sealed app bundle must never get __pycache__ written into it.
if _in_app_bundle(HERE):
    sys.dont_write_bytecode = True


def _env(env=None):
    return os.environ if env is None else env


def _is_exe(path) -> bool:
    p = Path(path)
    try:
        return p.is_file() and os.access(str(p), os.X_OK)
    except OSError:
        # (a place this process may not look at, as under the build sandbox, holds no tool for it)
        return False


def _is_toolchain_root(path) -> bool:
    p = Path(path)
    return p.is_dir() and ((p / "manifest.json").is_file() or (p / "bin").is_dir())


# --------------------------------------------------------------------------- discovery

def bundle_toolchain_candidates(repo=ROOT) -> list:
    """<App>.app/Contents/Helpers/toolchain for a runtime at <App>.app/Contents/Resources/violet-runtime."""
    out = []
    for base in (HERE.parent, Path(repo)):
        base = Path(os.path.abspath(str(base)))
        if base.parent.name == "Resources" and base.parent.parent.name == "Contents":
            cand = base.parent.parent / "Helpers/toolchain"
            if cand not in out:
                out.append(cand)
    return out


def find_toolchain_root(repo=ROOT, env=None):
    """The hermetic toolchain's root, or None (see the module docstring for the order)."""
    e = _env(env)
    if e.get("VIOLET_HERMETIC_TOOLCHAIN") == "0":
        return None
    explicit = e.get("VIOLET_TOOLCHAIN_DIR")
    if explicit and _is_toolchain_root(Path(explicit).expanduser()):
        return Path(explicit).expanduser()
    for cand in bundle_toolchain_candidates(repo):
        if _is_toolchain_root(cand):
            return cand
    support = e.get("VIOLET_AGENT_SUPPORT_DIR")
    if support:
        cand = Path(support).expanduser() / "toolchain/active"
        if _is_toolchain_root(cand):
            return cand
    cand = Path(repo) / "build/toolchain/staged"
    if _is_toolchain_root(cand):
        return cand
    return None


def toolchain_manifest(root=None, repo=ROOT, env=None) -> dict:
    root = root or find_toolchain_root(repo, env)
    if not root:
        return {}
    try:
        data = json.loads((Path(root) / "manifest.json").read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _manifest_path(root, key):
    paths = toolchain_manifest(root).get("paths")
    if isinstance(paths, dict) and isinstance(paths.get(key), str):
        return Path(root) / paths[key]
    return None


def toolchain_bin(name, repo=ROOT, env=None):
    """<root>/bin/<name> in the hermetic toolchain, or None."""
    root = find_toolchain_root(repo, env)
    if root:
        cand = Path(root) / "bin" / name
        if _is_exe(cand):
            return cand
    return None


def checkout_roots(repo=ROOT) -> list:
    """`repo`, then the main checkout when `repo` is a git worktree (read from .git, no git binary:
    on a Mac without the Command Line Tools /usr/bin/git only opens an install prompt)."""
    repo = Path(repo)
    roots = [repo]
    dot_git = repo / ".git"
    try:
        if dot_git.is_file():
            line = dot_git.read_text().strip()
            if line.startswith("gitdir:"):
                gitdir = Path(line.split(":", 1)[1].strip())
                if not gitdir.is_absolute():
                    gitdir = (repo / gitdir)
                common = gitdir
                if (gitdir / "commondir").is_file():
                    common = gitdir / (gitdir / "commondir").read_text().strip()
                elif gitdir.parent.name == "worktrees":
                    common = gitdir.parent.parent
                main = Path(os.path.normpath(str(common))).parent
                if main != repo and main.is_dir() and main not in roots:
                    roots.append(main)
    except OSError:
        pass
    return roots


# --------------------------------------------------------------------------- LLVM / NDK

def ndk_root(env=None):
    return Path(_env(env).get("ANDROID_NDK_HOME") or (Path.home() / f"Library/Android/sdk/ndk/{NDK_VERSION}"))


def ndk_bin_dir(env=None):
    found = sorted(ndk_root(env).glob("toolchains/llvm/prebuilt/*/bin"))
    return found[0] if found else None


def _path_which(name, env=None):
    found = shutil.which(name, path=_env(env).get("PATH", os.defpath))
    if not found:
        return None
    # macOS's /usr/bin/clang, ar, strip, ... are Apple tools (or Command Line
    # Tools install stubs): none of them builds or links ELF for the phone.
    if sys.platform == "darwin" and os.path.dirname(found) in ("/usr/bin", "/bin"):
        return None
    return Path(found)


def find_llvm_bin(name, repo=ROOT, env=None):
    """An LLVM tool (clang, ld.lld, llvm-ar, llvm-objcopy, ...): hermetic bin/, the NDK, then PATH."""
    hermetic = toolchain_bin(name, repo, env)
    if hermetic:
        return hermetic
    nb = ndk_bin_dir(env)
    if nb and _is_exe(nb / name):
        return nb / name
    return _path_which(name, env)


def llvm_bin_dir(repo=ROOT, env=None):
    """One folder holding clang, llvm-ar, llvm-ranlib, llvm-strip, ld.lld together (for Makefiles that
    take a folder): the hermetic bin/, the NDK's, then clang's folder on PATH."""
    root = find_toolchain_root(repo, env)
    if root and _is_exe(Path(root) / "bin/clang") and _is_exe(Path(root) / "bin/llvm-ar"):
        return Path(root) / "bin"
    nb = ndk_bin_dir(env)
    if nb and _is_exe(nb / "clang"):
        return nb
    clang = _path_which("clang", env)
    return clang.parent if clang else None


def _norm_arch(arch):
    return _ARCH_ALIASES.get(str(arch), str(arch))


def builtins_name(arch):
    return f"libclang_rt.builtins-{_BUILTINS_ARCH.get(_norm_arch(arch), arch)}-android.a"


def find_builtins(arch, clang_bin=None, repo=ROOT, env=None):
    """compiler-rt's builtins archive for `arch` (musl needs its soft-fp128 helpers)."""
    a = _norm_arch(arch)
    short = _BUILTINS_ARCH.get(a, a)
    names = (builtins_name(a), f"libclang_rt.builtins-{short}.a", f"libclang_rt.builtins-{short}*.a")
    bases = []
    if clang_bin:
        bases.append(Path(clang_bin).parent.parent)
    root = find_toolchain_root(repo, env)
    if root:
        if a == "aarch64":
            listed = _manifest_path(root, "builtins_aarch64")
            if listed and listed.is_file():
                return listed
        bases.append(Path(root))
    nb = ndk_bin_dir(env)
    if nb:
        bases.append(nb.parent)
    for base in bases:
        for name in names:
            found = sorted(base.glob(f"lib/clang/*/lib/linux/{name}"))
            if found:
                return found[0]
    return None


def find_musl_sysroot(arch, repo=ROOT, env=None):
    """The hermetic toolchain's prebuilt static musl sysroot for `arch`, or None."""
    a = _norm_arch(arch)
    root = find_toolchain_root(repo, env)
    if not root:
        return None
    cands = []
    if a == "aarch64":
        listed = _manifest_path(root, "musl_sysroot_aarch64")
        if listed:
            cands.append(listed)
    triple = MUSL_TRIPLES.get(a, str(arch))
    cands.append(Path(root) / "sysroot" / triple)
    cands += [Path(root) / "sysroot" / alt for alt in _MUSL_ALT_DIRS.get(a, ())]
    for cand in cands:
        if (cand / "lib/libc.a").is_file() and (cand / "include").is_dir():
            return cand
    return None


def musl_sysroot_manifest(sysroot) -> dict:
    try:
        data = json.loads((Path(sysroot) / ".violet-musl-manifest.json").read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


# --------------------------------------------------------------------------- Rust

@lru_cache(maxsize=64)
def _rustc_info(rustc, mtime):
    try:
        out = subprocess.run([rustc, "-vV"], capture_output=True, text=True, timeout=60).stdout
        sysroot = subprocess.run([rustc, "--print", "sysroot"], capture_output=True, text=True,
                                 timeout=60).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    info = dict(line.split(": ", 1) for line in out.splitlines() if ": " in line)
    info["sysroot"] = sysroot
    return info


def rustc_info(rustc) -> dict:
    p = Path(rustc)
    try:
        mtime = p.stat().st_mtime
    except OSError:
        return {}
    return _rustc_info(str(p), mtime) or {}


def rust_sysroot(rustc):
    s = rustc_info(rustc).get("sysroot")
    return Path(s) if s else None


def rust_host(rustc):
    return rustc_info(rustc).get("host")


def rust_version(rustc):
    release = rustc_info(rustc).get("release", "0")
    return tuple(int(n) for n in release.split("-")[0].split(".") if n.isdigit())


def rustc_has_target(rustc, target) -> bool:
    p = Path(rustc)
    if not _is_exe(p):
        return False
    # A toolchain's own rustc: its sysroot is the folder above bin/ (no process to start).
    if (p.parent.parent / "lib/rustlib" / target).is_dir() and (p.parent.parent / "lib/rustlib").is_dir():
        return True
    sysroot = rust_sysroot(p)
    return bool(sysroot) and (sysroot / "lib/rustlib" / target).is_dir()


def rustc_candidates(repo=ROOT, env=None) -> list:
    e = _env(env)
    cands = [e.get("VIOLET_HOST_RUSTC"), e.get("RUSTC")]
    hermetic = toolchain_bin("rustc", repo, env)
    cands.append(str(hermetic) if hermetic else None)
    cands.append(shutil.which("rustc", path=e.get("PATH", os.defpath)))
    for root in checkout_roots(repo):
        cands += sorted(glob.glob(str(root / f"build/spike1/rustup/toolchains/{PINNED_RUST}-*/bin/rustc")))
        # Any rustup toolchain under build/ with the target (Ladybird's, for one).
        cands += sorted(glob.glob(str(root / "build/*/rustup/toolchains/*/bin/rustc")))
    if not _in_app_bundle(HERE) and not hermetic and "Application Support/Violet Agent" not in str(HERE):
        cands += sorted(glob.glob(str(OK_X20_HOST_TOOLS / f"rustup/toolchains/{PINNED_RUST}-*/bin/rustc")))
    home = Path(e.get("RUSTUP_HOME") or (Path.home() / ".rustup"))
    cands += sorted(glob.glob(str(home / f"toolchains/{PINNED_RUST}-*/bin/rustc")))
    cands += sorted(glob.glob(str(home / "toolchains/stable-*/bin/rustc")))
    cands += sorted(glob.glob(str(home / "toolchains/*/bin/rustc")))
    seen, out = set(), []
    for c in cands:
        if c and c not in seen:
            seen.add(c)
            out.append(Path(c))
    return out


def find_rustc(target, repo=ROOT, env=None):
    """A rustc whose sysroot has `target`'s standard library (VIOLET_HOST_RUSTC, RUSTC, the hermetic
    toolchain, PATH, build/*/rustup, ok-x20 host-tools, ~/.rustup), or None."""
    for rustc in rustc_candidates(repo, env):
        if rustc_has_target(rustc, target):
            return rustc
    return None


def find_cargo(rustc=None, repo=ROOT, env=None):
    """cargo beside `rustc`, the hermetic one, then PATH and ~/.cargo/bin."""
    e = _env(env)
    cands = []
    if e.get("VIOLET_HOST_CARGO"):
        cands.append(Path(e["VIOLET_HOST_CARGO"]))
    if rustc:
        cands.append(Path(rustc).parent / "cargo")
    hermetic = toolchain_bin("cargo", repo, env)
    if hermetic:
        cands.append(hermetic)
    which = shutil.which("cargo", path=e.get("PATH", os.defpath))
    if which:
        cands.append(Path(which))
    cands.append(Path(e.get("CARGO_HOME") or (Path.home() / ".cargo")) / "bin/cargo")
    cands.append(Path.home() / ".cargo/bin/cargo")
    for c in cands:
        if _is_exe(c):
            return c
    return None


def _needs_llvm_dylib(lib_dir) -> bool:
    lib_dir = Path(lib_dir)
    return any(lib_dir.glob("libLLVM*.dylib")) or any(lib_dir.glob("libLLVM*.so*"))


def find_lld(rustc=None, repo=ROOT, env=None):
    """(ELF linker for the musl targets, folder its dylibs need on DYLD_FALLBACK_LIBRARY_PATH or None).
    A hermetic rustc links with the toolchain's ld.lld; any other rustc with the rust-lld that ships
    with it (newer ones link it against <sysroot>/lib/libLLVM.dylib, which only rustc itself finds)."""
    root = find_toolchain_root(repo, env)
    sysroot = rust_sysroot(rustc) if rustc else None
    hermetic_rustc = bool(root and rustc and Path(rustc).parent == Path(root) / "bin")
    if root and (rustc is None or hermetic_rustc):
        for name in ("ld.lld", "rust-lld"):
            cand = Path(root) / "bin" / name
            if _is_exe(cand):
                return cand, None
    if sysroot:
        host = rust_host(rustc)
        cand = sysroot / "lib/rustlib" / (host or "") / "bin/rust-lld"
        if host and cand.exists():
            lib = sysroot / "lib"
            return cand, (lib if _needs_llvm_dylib(lib) else None)
    other = find_llvm_bin("ld.lld", repo, env)
    return (other, None) if other else (None, None)


# --------------------------------------------------------------------------- host (macOS) side

def xcode_sdk_path(env=None):
    """A real Apple SDK (SDKROOT, the Command Line Tools' or an Xcode's), or None. Never runs xcrun:
    without the Command Line Tools that only opens an install prompt."""
    e = _env(env)
    sdk = e.get("SDKROOT")
    if sdk and Path(sdk).is_dir() and "macosx-tbd" not in sdk:
        return Path(sdk)
    dev = e.get("DEVELOPER_DIR")
    if dev:
        cand = Path(dev) / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
        if cand.is_dir():
            return cand
        cand = Path(dev) / "SDKs/MacOSX.sdk"
        if cand.is_dir():
            return cand
    for pattern in XCODE_SDK_GLOBS:
        found = sorted(glob.glob(pattern))
        if found:
            return Path(found[0])
    return None


def find_host_cc_linker(repo=ROOT, env=None):
    """(host linker/cc, hermetic SDKROOT or None) for Cargo's macOS build scripts and proc-macros.
    Returns (host-cc, None) when Xcode/CLT's MacOSX.sdk is present (host-cc still links Rust host
    crates without Xcode), (host-cc, sdk/macosx-tbd) when no Apple SDK is present or
    VIOLET_HERMETIC_HOST_CC=1, and (None, None) when no hermetic host-cc exists."""
    e = _env(env)
    if sys.platform != "darwin" and e.get("VIOLET_HERMETIC_HOST_CC") != "1":
        return None, None
    host_cc = toolchain_bin("host-cc", repo, env)
    if not host_cc or e.get("VIOLET_HERMETIC_HOST_CC") == "0":
        return None, None
    need_sdk = e.get("VIOLET_HERMETIC_HOST_CC") == "1" or xcode_sdk_path(env) is None
    if not need_sdk:
        return host_cc, None
    root = find_toolchain_root(repo, env)
    sdk = _manifest_path(root, "sdk") if root else None
    if not (sdk and sdk.is_dir()):
        sdk = Path(root) / "sdk/macosx-tbd" if root else None
    return host_cc, (sdk if sdk and sdk.is_dir() else None)


def find_cargo_home(repo=ROOT, env=None):
    """A crate registry to build offline from: build/cargo-home, the main checkout's, then the
    hermetic toolchain's (read-only: copy it into a writable CARGO_HOME before running cargo)."""
    for root in checkout_roots(repo):
        cand = root / "build/cargo-home"
        if cand.is_dir():
            return cand
    root = find_toolchain_root(repo, env)
    if root:
        cand = _manifest_path(root, "cargo_home") or Path(root) / "cargo-home"
        if cand.is_dir():
            return cand
    return None


def is_writable_dir(path) -> bool:
    p = Path(path)
    if _in_app_bundle(os.path.abspath(str(p))):
        return False
    while not p.exists():
        if p.parent == p:
            return False
        p = p.parent
    return p.is_dir() and os.access(str(p), os.W_OK | os.X_OK)


# --------------------------------------------------------------------------- Python and build tools

@lru_cache(maxsize=64)
def _python_version(py, mtime):
    try:
        out = subprocess.run([py, "-c", "import sys; print('%d.%d' % sys.version_info[:2])"],
                             capture_output=True, text=True, timeout=30).stdout.strip()
        return tuple(int(n) for n in out.split("."))
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def python_version(py):
    p = Path(py)
    try:
        return _python_version(str(p), p.stat().st_mtime)
    except OSError:
        return None


def _uv_pythons(minor_glob):
    return sorted(glob.glob(str(UV_PYTHON_ROOT / f"cpython-{minor_glob}*/bin/python3.*")), reverse=True)


def find_python312(repo=ROOT, env=None):
    """A Python 3.12 (CPython's cross-build needs its own version on the build machine)."""
    e = _env(env)
    cands = [e.get("VIOLET_HOST_PYTHON312")]
    for name in ("python3.12", "python3"):
        hermetic = toolchain_bin(name, repo, env)
        if hermetic:
            cands.append(str(hermetic))
    cands += ["/opt/homebrew/opt/python@3.12/bin/python3.12", "/opt/homebrew/bin/python3.12",
              shutil.which("python3.12", path=e.get("PATH", os.defpath))]
    cands += [p for p in _uv_pythons("3.12") if p.endswith("python3.12")]
    for c in cands:
        if c and _is_exe(c) and (python_version(c) == (3, 12) or c == e.get("VIOLET_HOST_PYTHON312")):
            return Path(c)
    return None


def find_python_310_plus(repo=ROOT, env=None):
    """A Python 3.10 or newer (the seL4 / image build scripts)."""
    e = _env(env)
    cands = []
    if e.get("VIOLET_HOST_PYTHON"):
        cands.append(e["VIOLET_HOST_PYTHON"])
    for name in ("python3.12", "python3"):
        hermetic = toolchain_bin(name, repo, env)
        if hermetic:
            cands.append(str(hermetic))
    if sys.version_info >= (3, 10):
        cands.append(sys.executable)
    for root in checkout_roots(repo):
        cands.append(str(root / "build/sel4/venv/bin/python3"))
    for name in ("python3.13", "python3.12", "python3.11", "python3.10"):
        found = shutil.which(name, path=e.get("PATH", os.defpath))
        if found:
            cands.append(found)
    cands += _uv_pythons("3.1")
    cands += sorted(glob.glob("/opt/homebrew/opt/python@3.*/bin/python3.*"), reverse=True)
    seen = set()
    for c in cands:
        if not c or c in seen:
            continue
        seen.add(c)
        if not _is_exe(c):
            continue
        if c == sys.executable and sys.version_info >= (3, 10):
            return Path(c)
        v = python_version(c)
        if v and v >= (3, 10):
            return Path(c)
    return None


def find_host_python(repo=ROOT, env=None):
    """The Python agent builds run (VIOLET_HOST_PYTHON, else 3.12, else any 3.10+, else this one)."""
    e = _env(env)
    configured = e.get("VIOLET_HOST_PYTHON")
    if configured and _is_exe(configured):
        return Path(configured)
    return find_python312(repo, env) or find_python_310_plus(repo, env) or Path(sys.executable)


def workspace_python(repo=ROOT, env=None) -> str:
    """The interpreter the generated workspace scripts (work/build, ...) fall back to:
    the hermetic python3, else python3.12 / python3 on PATH, else /usr/bin/python3."""
    e = _env(env)
    for name in ("python3", "python3.12"):
        hermetic = toolchain_bin(name, repo, env)
        if hermetic:
            return str(hermetic)
    for name in ("python3.12", "python3"):
        found = shutil.which(name, path=e.get("PATH", os.defpath))
        if found:
            return found
    return "/usr/bin/python3"


def _android_sdk_tool(name):
    found = sorted((Path.home() / "Library/Android/sdk/cmake").glob(f"*/bin/{name}"), reverse=True)
    return found[0] if found else None


def find_cmake(repo=ROOT, env=None):
    return toolchain_bin("cmake", repo, env) or _which_path("cmake", env) or _android_sdk_tool("cmake")


def find_ninja(repo=ROOT, env=None):
    return toolchain_bin("ninja", repo, env) or _which_path("ninja", env) or _android_sdk_tool("ninja")


def find_dtc(repo=ROOT, env=None):
    found = toolchain_bin("dtc", repo, env) or _which_path("dtc", env)
    if found:
        return found
    for root in checkout_roots(repo):
        cand = root / "build/sel4/dtc-1.7.2/dtc"
        if _is_exe(cand):
            return cand
    if _in_app_bundle(HERE) or "Application Support/Violet Agent" in str(HERE):
        return None
    cand = OK_X20_HOST_TOOLS / "dtc-1.7.2/dtc"
    return cand if _is_exe(cand) else None


def _which_path(name, env=None):
    found = shutil.which(name, path=_env(env).get("PATH", os.defpath))
    return Path(found) if found else None


# --------------------------------------------------------------------------- environment

def _prepend_path(env, dirs):
    parts = [p for p in env.get("PATH", "").split(os.pathsep) if p] or ["/usr/bin", "/bin"]
    for d in reversed([str(d) for d in dirs if d]):
        if d in parts:
            parts.remove(d)
        parts.insert(0, d)
    env["PATH"] = os.pathsep.join(parts)


def _append_unique(env, key, value):
    parts = [p for p in env.get(key, "").split(os.pathsep) if p]
    if str(value) not in parts:
        parts.append(str(value))
    env[key] = os.pathsep.join(parts)


def apply_build_env(env=None, *, arch="aarch64", rust_target="aarch64-unknown-linux-musl", repo=ROOT,
                    cargo_home=None) -> dict:
    """A copy of `env` (os.environ by default) set up to cross-build Rust and C for `rust_target`:
    PATH, RUSTC/VIOLET_HOST_RUSTC, CC_<key>/AR_<key>, CARGO_TARGET_<KEY>_LINKER, the macOS-side linker
    and SDKROOT when the hermetic host-cc is needed, DYLD_FALLBACK_LIBRARY_PATH when rust-lld needs
    its libLLVM, VIOLET_HOST_PYTHON and (with a hermetic toolchain) VIOLET_TOOLCHAIN_DIR. Works with
    PATH=/usr/bin:/bin and with spaces in every path (each value is one path, never split)."""
    out = dict(os.environ if env is None else env)
    root = find_toolchain_root(repo, out)
    prepend = []
    if root:
        out["VIOLET_TOOLCHAIN_DIR"] = str(root)
        prepend.append(Path(root) / "bin")
    rustc = find_rustc(rust_target, repo, out) if rust_target else None
    if rustc:
        out["RUSTC"] = str(rustc)
        out["VIOLET_HOST_RUSTC"] = str(rustc)
        prepend.append(rustc.parent)
        cargo = find_cargo(rustc, repo, out)
        if cargo:
            out["CARGO"] = str(cargo)
            if cargo.parent != rustc.parent:
                prepend.append(cargo.parent)
    if rust_target:
        key = rust_target.replace("-", "_")
        clang = find_llvm_bin("clang", repo, out)
        ar = find_llvm_bin("llvm-ar", repo, out)
        if clang:
            out[f"CC_{key}"] = str(clang)
        if ar:
            out[f"AR_{key}"] = str(ar)
        lld, dyld = find_lld(rustc, repo, out)
        if lld:
            out[f"CARGO_TARGET_{key.upper()}_LINKER"] = str(lld)
        if dyld:
            _append_unique(out, "DYLD_FALLBACK_LIBRARY_PATH", dyld)
    host_cc, sdk = find_host_cc_linker(repo, out)
    if host_cc:
        out.setdefault("CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER", str(host_cc))
        if sdk:
            if not out.get("SDKROOT"):
                out["SDKROOT"] = str(sdk)
            out.setdefault("CC_aarch64_apple_darwin", str(host_cc))
            if ar := find_llvm_bin("llvm-ar", repo, out):
                out.setdefault("AR_aarch64_apple_darwin", str(ar))
    for tool in (find_cmake(repo, out), find_ninja(repo, out), find_dtc(repo, out)):
        if tool and tool.parent not in prepend:
            prepend.append(tool.parent)
    _prepend_path(out, prepend)
    if cargo_home:
        out["CARGO_HOME"] = str(cargo_home)
    elif "CARGO_HOME" not in out:
        found = find_cargo_home(repo, out)
        if found and is_writable_dir(found):
            out["CARGO_HOME"] = str(found)
    if not out.get("VIOLET_HOST_PYTHON"):
        py = find_python312(repo, out) or find_python_310_plus(repo, out)
        if py:
            out["VIOLET_HOST_PYTHON"] = str(py)
    out.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    return out


def describe(repo=ROOT, env=None) -> dict:
    root = find_toolchain_root(repo, env)
    rustc = find_rustc("aarch64-unknown-linux-musl", repo, env)
    lld, dyld = find_lld(rustc, repo, env)
    host_cc, sdk = find_host_cc_linker(repo, env)

    def s(p):
        return str(p) if p else None

    return {
        "toolchain_root": s(root),
        "hermetic": bool(root),
        "manifest": {k: v for k, v in toolchain_manifest(root).items() if k in (
            "schema_version", "arch", "rust_version", "llvm_version", "python_version", "musl_version")},
        "rustc": s(rustc), "cargo": s(find_cargo(rustc, repo, env)), "lld": s(lld), "dyld_fallback": s(dyld),
        "clang": s(find_llvm_bin("clang", repo, env)), "llvm_ar": s(find_llvm_bin("llvm-ar", repo, env)),
        "builtins_aarch64": s(find_builtins("aarch64", repo=repo, env=env)),
        "musl_sysroot_aarch64": s(find_musl_sysroot("aarch64", repo, env)),
        "host_cc": s(host_cc), "sdkroot": s(sdk), "xcode_sdk": s(xcode_sdk_path(env)),
        "cargo_home": s(find_cargo_home(repo, env)),
        "python312": s(find_python312(repo, env)), "python310": s(find_python_310_plus(repo, env)),
        "cmake": s(find_cmake(repo, env)), "ninja": s(find_ninja(repo, env)), "dtc": s(find_dtc(repo, env)),
    }


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    if args and args[0] == "env":
        target = args[1] if len(args) > 1 else "aarch64-unknown-linux-musl"
        base = dict(os.environ)
        built = apply_build_env(base, rust_target=target)
        for k in sorted(built):
            if base.get(k) != built[k]:
                print(f"export {k}={shlex.quote(built[k])}")
        return 0
    if args and args[0] in ("-h", "--help"):
        print(__doc__)
        return 0
    print(json.dumps(describe(), indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
