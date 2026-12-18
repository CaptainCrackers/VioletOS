#!/usr/bin/env python3
"""Python for the phone as one installable package (runtime/open/appstore.rs).

    python3 tools/build_python_package.py [OUT]   # default build/python-package-https-v1-aarch64.vgz

VIOLET_ARCH=aarch32 packs the 32-bit Python instead (build/python-package-https-v1-aarch32.vgz).

The Moto G Play image bundles these runtime files. On images that omit
Python, the agent can install the same files as a package. Its format is
"VGZ1", the gzip length
and the gzip of a cpio archive holding:

- /bin/python3: CPython 3.12, static for AArch64 (or ARMv7) musl (tools/build_python.py python)
- /lib/python312.zip: the standard library, compiled to .pyc on this Mac
  (Homebrew's python3.12, the same release), minus what cannot run on the phone
- /lib/python3.12/violet.py and violet_font.bin: the phone's API for Python apps
  (apps/lib/python) and the Go fonts baked at fixed sizes

About 5 MB, unpacked into /bin and /lib at every start.
"""
import gzip
import io
import os
import py_compile
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import build_initfs  # noqa: E402
import build_python  # noqa: E402

FONT = ROOT / "build/violet-font.bin"
# Homebrew's or uv's python3.12, else the first python3.12 on PATH (as tools/build_python.py looks).
def _find_host_python():
    uv_pythons = sorted(
        str(p) for p in Path.home().glob(".local/share/uv/python/cpython-3.12*-macos-*/bin/python3.12")
    )
    for candidate in (
        os.environ.get("VIOLET_HOST_PYTHON"),
        os.environ.get("VIOLET_HOST_PYTHON312"),
        "/opt/homebrew/bin/python3.12",
        "/opt/homebrew/opt/python@3.12/bin/python3.12",
        str(Path.home() / ".local/bin/python3.12"),
        *uv_pythons,
        shutil.which("python3.12"),
    ):
        if candidate and Path(candidate).exists():
            return candidate
    return "/opt/homebrew/bin/python3.12"


HOST_PYTHON = _find_host_python()
# Parts of the standard library that need what the phone lacks (a terminal,
# Tk, a compiler, pip) or that only test CPython.
# violet.py is shipped alongside its font atlas and should resolve there.
LEAVE_OUT = {"violet.py", "idlelib", "tkinter", "turtledemo", "test", "ensurepip", "lib2to3", "venv", "site-packages",
             "pydoc_data", "curses", "dbm", "sqlite3", "__phello__", "turtle.py", "idle.py",
             # No processes, consoles, mail or debuggers on the phone.
             "multiprocessing", "concurrent", "unittest", "doctest.py", "pdb.py", "pydoc.py", "bdb.py", "profile.py",
             "cProfile.py", "pstats.py", "trace.py", "tracemalloc.py", "timeit.py", "pty.py", "tty.py", "getpass.py",
             "imaplib.py", "nntplib.py", "poplib.py", "smtplib.py", "ftplib.py", "telnetlib.py", "mailbox.py",
             "mailcap.py", "xmlrpc", "wsgiref", "cgi.py", "cgitb.py", "webbrowser.py", "subprocess.py", "venv",
             "ctypes", "_pydecimal.py", "pydoc.py", "lzma.py", "bz2.py", "crypt.py", "msilib", "zipapp.py",
             "tabnanny.py", "pyclbr.py", "modulefinder.py", "symtable.py", "compileall.py", "aifc.py", "sunau.py",
             "sndhdr.py", "chunk.py", "uu.py", "xdrlib.py", "nturl2path.py", "_aix_support.py", "_osx_support.py",
             "antigravity.py", "this.py", "__hello__.py", "asyncio"}
# Text encodings beyond these are rare in an app; the rest of encodings/ is 1.7 MB.
ENCODINGS = {"__init__.py", "aliases.py", "utf_8.py", "utf_8_sig.py", "ascii.py", "latin_1.py", "utf_16.py",
             "utf_16_le.py", "utf_16_be.py", "utf_32.py", "utf_32_le.py", "utf_32_be.py", "idna.py", "punycode.py",
             "raw_unicode_escape.py", "unicode_escape.py", "charmap.py", "cp1252.py", "cp437.py", "base64_codec.py",
             "hex_codec.py", "zlib_codec.py"}


def font():
    """The glyph atlas from apps/lib/violet/examples/font_atlas.rs."""
    # Also rebuild an atlas left by a previous version of the app generator.
    library = ROOT / "apps/lib/violet"
    inputs = (library / "examples/font_atlas.rs", library / "fonts/faceplate/Inter-Regular.ttf",
              library / "fonts/faceplate/Inter-Medium.ttf")
    if not FONT.exists() or any(path.exists() and path.stat().st_mtime_ns > FONT.stat().st_mtime_ns for path in inputs):
        rustc, _ = build_initfs.toolchain(build_initfs.app()["target"])   # any toolchain the build has: this runs on the Mac
        env = dict(os.environ, RUSTC=str(rustc), CARGO_HOME=str(ROOT / "build/cargo-home"))
        subprocess.run([str(rustc.parent / "cargo"), "run", "-q", "--release", "--example", "font_atlas", "-p", "violet",
                        "--target-dir", str(ROOT / "build/open-cargo-host"), "--", str(FONT)],
                       cwd=ROOT / "apps", env=env, check=True)
    return FONT.read_bytes()


def default_out(arch):
    """Where the package for `arch` goes: one file per architecture, so a Mac that
    built for one phone never sends the other phone's Python."""
    return ROOT / f"build/python-package-https-v1-{arch}.vgz"


def stdlib_zip(python_root):
    """The standard library as sourceless .pyc files in a zip (zipimport reads them)."""
    lib = python_root / "lib/python3.12"
    check = subprocess.run([HOST_PYTHON, "-c", "import sys; print(sys.version.split()[0])"], capture_output=True, text=True)
    version = check.stdout.strip()
    if not version.startswith("3.12."):
        raise SystemExit(f"Need Python 3.12 on this Mac to compile the library (brew install python@3.12); {HOST_PYTHON} is {version or 'missing'}")
    def wanted(p):
        parts = p.relative_to(lib).parts
        if any(part in LEAVE_OUT for part in parts):
            return False
        return parts[0] != "encodings" or parts[-1] in ENCODINGS
    sources = [p for p in sorted(lib.rglob("*.py")) if wanted(p)]
    buf = io.BytesIO()
    with tempfile.TemporaryDirectory() as tmp:
        # Compile with the Mac's 3.12 (the same bytecode as the phone's), one process.
        listing = Path(tmp) / "files.txt"
        listing.write_text("\n".join(f"{p}\t{Path(tmp) / p.relative_to(lib)}c\t/lib/python3.12/{p.relative_to(lib)}" for p in sources))
        script = ("import py_compile,sys\n"
                  "for line in open(sys.argv[1]).read().splitlines():\n"
                  "    src, out, shown = line.split('\\t')\n"
                  "    try:\n"
                  "        py_compile.compile(src, out, shown, doraise=True, optimize=2,\n"
                  "            invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)\n"
                  "    except py_compile.PyCompileError as e:\n"
                  "        print('skipped', shown, e.msg.splitlines()[-1], file=sys.stderr)\n")
        subprocess.run([HOST_PYTHON, "-c", script, str(listing)], check=True)
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
            for p in sources:
                pyc = Path(tmp) / f"{p.relative_to(lib)}c"
                if pyc.exists():
                    z.write(pyc, f"{p.relative_to(lib)}c")
    return buf.getvalue()


def runtime_files(arch):
    python_root = build_python.TARGETS[arch].pyroot
    binary = python_root / "bin/python3"
    if not binary.exists():
        build_python.build_python(build_python.TARGETS[arch])
    # Use the same ELF checks for the bundled runtime and the downloadable package.
    import elf_check
    try:
        elf_check.check({"bin/python3": binary.read_bytes()}, allow_fixed=elf_check.fixed_allowed(), arch=arch)
    except SystemExit as e:
        raise SystemExit(f"{e}\nrelink it with VIOLET_ARCH={arch} python3 tools/build_python.py python")
    # Reject unsafe binaries before deciding whether a cached runtime needs refreshing.
    if not build_python.runtime_current(build_python.TARGETS[arch]) or not build_python.has_https(binary):
        build_python.build_python(build_python.TARGETS[arch])
    stdlib = stdlib_zip(python_root)
    return {
        "bin/python3": (binary.read_bytes(), 0o100755),
        "lib/python3.12/violet-https-v1": (b"1\n", 0o100644),
        "lib/python312.zip": (stdlib, 0o100644),
        # The landmark CPython looks for to find its library (the code is in the zip).
        "lib/python3.12/os.py": (b"", 0o100644),
        "lib/python3.12/lib-dynload/.keep": (b"", 0o100644),
        "lib/python3.12/violet.py": ((ROOT / "apps/lib/python/violet.py").read_bytes(), 0o100644),
        "lib/python3.12/violet_font.bin": (font(), 0o100644),
    }


def archive(arch):
    files = runtime_files(arch)
    blob = bytearray()
    dirs = sorted({str(q) for p in files for q in Path(p).parents if str(q) != "."})
    for d in dirs:
        blob += build_initfs.entry(d, b"", stat.S_IFDIR | 0o755)
    for name, (data, mode) in sorted(files.items()):
        blob += build_initfs.entry(name, data, mode)
    blob += build_initfs.entry("TRAILER!!!", b"", 0)
    packed = gzip.compress(bytes(blob), compresslevel=9, mtime=0)
    return b"VGZ1" + struct.pack("<I", len(packed)) + packed, len(blob)


def main():
    arch = build_initfs.arch_of()
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else default_out(arch)
    data, raw = archive(arch)
    # A second companion may open this path as soon as it appears.
    with tempfile.NamedTemporaryFile(dir=out.parent, delete=False) as stage:
        try:
            stage.write(data)
            stage.flush()
            os.replace(stage.name, out)
        finally:
            Path(stage.name).unlink(missing_ok=True)
    print(f"python package: {len(data)} bytes ({raw} unpacked) -> {out}")


if __name__ == "__main__":
    main()
