#!/usr/bin/env python3
"""The Violet Agent's app workspace: where Codex writes and builds the apps a
user asks for on the phone (docs/agent-protocol.md, companion/mac).

    python3 tools/agent_build.py setup [DIR]   # create or refresh it, warm the build cache
    python3 tools/agent_build.py build NAME    # build DIR/apps/NAME for the phone

`setup` copies tools/agent-workspace (the recipe in AGENTS.md and the build
script), one working native example (Stopwatch, as apps/example), a Python
example (apps/pyexample) with the violet Python module, and the crates the
apps may use into DIR (default build/agent-workspace), then builds the native
example once so later builds reuse the compiled violet crate. `build` works
offline and writes only inside DIR, so it runs inside Codex's workspace-write
sandbox. It prints a JSON line: the program's path, size and build time.

An app's manifest.txt (next to its app.txt) says what it may use on the
phone ("caps: net mic camera audio-out bluetooth llm"; runtime/open/policy.rs;
raw "hci" is for the boot image's apps only). The
program at `path` then ends with it (the manifest, its length, "VMF1"),
which the phone splits off at install.

Native apps are built for the phone's architecture: AArch64 by default,
VIOLET_ARCH=aarch32 for the 32-bit system (tools/build_initfs.py ARCHES). Without one the app gets only its
own /data, the screen and touch. Net, the microphone, the camera and the
Agent's model (llm) are asked of the user the first time the app uses them.

A folder python/NAME with main.py is a Python app: `build` checks it with this Mac's
Python 3.12, runs it once against a fake screen with taps across it (errors
fail the build), and writes it as one #!/bin/python3 file.
"""
import ast
import fcntl
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import build_initfs  # noqa: E402
import elf_check  # noqa: E402
import violet_toolchain as tc  # noqa: E402

DEFAULT = ROOT / "build/agent-workspace"
TEMPLATE = ROOT / "tools/agent-workspace"


def _default_host_python():
    return str(tc.find_host_python(ROOT))


HOST_PYTHON = _default_host_python()
# Taps the check run makes: down the middle and across the usual button rows.
CHECK_TAPS = ";".join(f"{x},{y}" for y in (300, 500, 700, 900, 1100, 1300, 1500) for x in (180, 540))
CHECK_SECONDS = 8


def environment(work, *, target_flags=False):
    arch = build_initfs.arch_of()
    a = build_initfs.ARCHES[arch]
    target = a["target"]
    rustc, lld = build_initfs.toolchain(target)
    cargo = tc.find_cargo(rustc, repo=ROOT)
    if cargo is None:
        raise SystemExit("Install cargo alongside rustc")
    clang = tc.find_llvm_bin("clang", repo=ROOT)
    ar = tc.find_llvm_bin("llvm-ar", repo=ROOT)
    if clang is None or ar is None:
        raise SystemExit("Install the hermetic toolchain or Android NDK (its clang builds ring)")
    key = target.replace("-", "_")
    env = tc.apply_build_env(
        os.environ,
        arch=arch,
        rust_target=target,
        repo=ROOT,
        cargo_home=work / ".cargo-home",
    )
    env.update({
        f"CC_{key}": str(clang),
        f"AR_{key}": str(ar),
        f"CFLAGS_{key}": a["cflags"],
        f"CARGO_TARGET_{key.upper()}_LINKER": str(lld),
        "CARGO_TARGET_DIR": str(work / "target"),
        "CARGO_HOME": str(work / ".cargo-home"),
        "RUSTC": str(rustc),
        "VIOLET_HOST_RUSTC": str(rustc),
        "TMPDIR": str(work / "target/tmp"),
    })
    if target_flags:
        # The target's link inputs live in the phone's own workspace. Keep
        # Application Support paths intact when Cargo passes them to rustc.
        seal = build_initfs.relro_seal(work / "target" / target / "relro-seal.o", arch=arch) if build_initfs.pie() else None
        flags = ["-C", "linker-flavor=ld.lld", *a["cpu"], *build_initfs.pie_flags(rustc, seal=seal, arch=arch)]
        env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(map(str, flags))
    (work / "target/tmp").mkdir(parents=True, exist_ok=True)
    return cargo, env, arch


def setup(work):
    work.mkdir(parents=True, exist_ok=True)
    for f in TEMPLATE.iterdir():
        dest = work / f.name
        if f.is_file():
            shutil.copy2(f, dest)
    (work / "apps").mkdir(exist_ok=True)
    # Python: the example app and the violet module (with its fonts) for check runs.
    pyexample = work / "python/tally"
    if pyexample.exists():
        shutil.rmtree(pyexample)
    shutil.rmtree(work / "apps/pyexample", ignore_errors=True)
    pyexample.parent.mkdir(exist_ok=True)
    shutil.copytree(TEMPLATE / "pyexample", pyexample)
    # The design skill every app goes through (.agents/skills, where coding agents look for skills).
    skills = work / ".agents/skills"
    shutil.rmtree(skills, ignore_errors=True)
    shutil.copytree(TEMPLATE / ".agents/skills", skills)
    # Full-stack apps: the backend template deploy_backend puts on Chariot.
    servers = work / "servers/example"
    shutil.rmtree(servers, ignore_errors=True)
    shutil.copytree(TEMPLATE / "servers/example", servers)
    rust_server = work / "servers/rust-example"
    shutil.copytree(TEMPLATE / "servers/rust-example", rust_server, dirs_exist_ok=True)
    pylib = work / "pylib"
    pylib.mkdir(exist_ok=True)
    for module in ("violet.py", "studio.py"):
        shutil.copy2(ROOT / "apps/lib/python" / module, pylib / module)
        shutil.copy2(ROOT / "apps/lib/python" / module, work / module)
    font = ROOT / "build/violet-font.bin"
    if font.exists():
        shutil.copy2(font, pylib / "violet_font.bin")
    host_py = tc.workspace_python(ROOT)
    for command in ("build", "build-server", "release"):
        script = work / command
        script.write_text(script.read_text().replace("@ROOT@", str(ROOT)).replace("@PYTHON@", host_py))
        script.chmod(0o755)
    has_native_sources = (ROOT / "apps/lib/violet").is_dir() and (ROOT / "tools/agent-example/stopwatch").is_dir()
    if not has_native_sources:
        (work / "Cargo.toml").unlink(missing_ok=True)
        print(json.dumps({"ok": True, "mode": "python-only", "workspace": str(work)}))
        return 0
    example = work / "apps/example"
    if example.exists():
        shutil.rmtree(example)
    shutil.copytree(ROOT / "tools/agent-example/stopwatch", example)
    toml = (example / "Cargo.toml").read_text().replace('name = "stopwatch"', 'name = "example"')
    (example / "Cargo.toml").write_text(toml)
    (example / "app.txt").write_text("Example\n")
    violet_literal = json.dumps(str(ROOT / "apps/lib/violet"))
    cargo_toml = (work / "Cargo.toml").read_text().replace('"@VIOLET@"', violet_literal).replace("@VIOLET@", str(ROOT / "apps/lib/violet"))
    (work / "Cargo.toml").write_text(cargo_toml)
    # The crates violet needs, from the image build's or toolchain's registry, so builds run offline.
    home = work / ".cargo-home"
    if not home.exists():
        src = tc.find_cargo_home(ROOT)
        if src and src.exists():
            resolved = src.resolve()
            if sys.platform == "darwin":
                subprocess.run(["/bin/cp", "-RHc", str(resolved), str(home)], check=True)
                subprocess.run(["/bin/chmod", "-R", "u+w", str(home)], check=False)
            else:
                shutil.copytree(resolved, home, symlinks=True)
        else:
            home.mkdir()
    try:
        cargo, env, _ = environment(work)
    except SystemExit as exc:
        if os.environ.get("VIOLET_TRIAL_AGENT"):
            raise
        sys.stderr.write(f"Native Rust workspace warmup skipped: {exc}\n")
        print(json.dumps({"ok": True, "mode": "python-only", "workspace": str(work)}))
        return 0
    lock = work / "Cargo.lock"
    if not lock.exists() and (ROOT / "apps/Cargo.lock").exists():
        shutil.copy2(ROOT / "apps/Cargo.lock", lock)
    subprocess.run([cargo, "fetch"], cwd=work, env=env, check=True)
    if os.environ.get("VIOLET_TRIAL_AGENT"):
        name = os.environ["VIOLET_TRIAL_APP"]
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,11}", name):
            raise SystemExit("invalid trial app name")
        # Only this app's own sources and build recipe belong in its repository.
        (work / ".gitignore").write_text(
            "/*\n!/.gitignore\n!/README.md\n" + "".join(
                f"!/{group}/\n/{group}/*\n!/{group}/{name}/\n"
                for group in ("apps", "python", "servers")
            ) + "**/target/\n**/__pycache__/\n"
        )
        (work / "README.md").write_text(
            f"# {name}\n\nBuild the server with `./build-server {name} ARCH`. "
            "Submit its output with `./release BINARY --channel CHANNEL` using this app's grant. "
            f"Build the client with `VIOLET_APP_BASE_URL=URL ./build {name}`.\n"
        )
        subprocess.run([sys.executable, ROOT / "tools/chariot-host/build_server.py", "--prepare",
                        work, os.environ["VIOLET_TRIAL_ARCH"]], check=True)
        subprocess.run(["git", "init", "-q", str(work)], check=True)
        subprocess.run([cargo, "fetch", "--locked", "--manifest-path", rust_server / "Cargo.toml"],
                       cwd=work, env=env, check=True)
    return build(work, "example")


def refresh_sdk(template, work):
    """Refresh the generated SDK at its current checkout path, leaving phone projects intact."""
    has_native = (ROOT / "apps/lib/violet").is_dir() and (template / "Cargo.toml").is_file()
    manifest = None
    if has_native:
        original = os.path.relpath(ROOT / "apps/lib/violet", template)
        violet_json = json.dumps(str(ROOT / "apps/lib/violet"))
        manifest = (template / "Cargo.toml").read_text().replace(
            f'path = "{original}"', "path = " + violet_json).replace('path = "@VIOLET@"', "path = " + violet_json)
        manifest = re.sub(
            r'(violet\s*=\s*\{\s*path\s*=\s*)"(?:[^"\\]|\\.)*"',
            lambda m: m.group(1) + violet_json,
            manifest,
        )
    host_py = tc.workspace_python(ROOT)
    paths = ("build", "build-server", "release", "AGENTS.md", "DESIGN.md", "violet.py",
             "pylib/violet.py", "studio.py", "pylib/studio.py", "pylib/violet_font.bin", "python/tally/main.py",
             *sorted(str(f.relative_to(template)) for f in (template / ".agents/skills").rglob("*") if f.is_file()))
    if has_native:
        paths = ("Cargo.toml", *paths)
    for path in paths:
        src, dest = template / path, work / path
        if not src.is_file():
            continue
        if dest.parent.is_symlink() or dest.is_symlink():
            raise ValueError(f"Expected a regular workspace SDK path: {dest}")
        if path == "Cargo.toml" and manifest is not None:
            data = manifest.encode()
        elif path in ("build", "build-server", "release"):
            data = src.read_text().replace("@ROOT@", str(ROOT)).replace("@PYTHON@", host_py).encode()
        else:
            data = src.read_bytes()
        if dest.is_file() and dest.read_bytes() == data and dest.stat().st_mode == src.stat().st_mode:
            continue
        dest.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as out:
            pending = Path(out.name)
            try:
                out.write(data)
                out.flush()
                pending.chmod(src.stat().st_mode & 0o777)
                pending.replace(dest)
            finally:
                pending.unlink(missing_ok=True)


def clone_workspace(template, work, legacy=None):
    """Install a tenant workspace atomically. Clone immutable starter bytes on APFS.
    A legacy workspace is copied only for the explicitly identified original phone."""
    if work.is_symlink():
        raise ValueError("The phone workspace must be a directory in its profile.")
    if work.is_dir():
        refresh_sdk(template, work)
        return
    work.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=work.parent, prefix=".workspace-") as staging:
        scratch = Path(staging) / "workspace"
        if sys.platform == "darwin":
            subprocess.run(["/bin/cp", "-cR", str(template), str(scratch)], check=True)
        else:
            shutil.copytree(template, scratch, symlinks=True)
        refresh_sdk(template, scratch)
        if legacy and legacy.is_dir():
            # Keep the existing user's projects; today's SDK and warmed compiler
            # cache come from the clean template, even for the migrating phone.
            for folder in ("apps", "python", "servers", "github"):
                source = legacy / folder
                if source.is_dir() and not source.is_symlink():
                    shutil.copytree(source, scratch / folder, dirs_exist_ok=True, symlinks=True)
        try:
            scratch.rename(work)
        except OSError:
            if not work.is_dir() or work.is_symlink():
                raise


def endpoint_url(work=None, app=None, name=None):
    url = os.environ.get("VIOLET_APP_BASE_URL")
    if not url and app is not None:
        url_file = app / "backend_url.txt"
        if url_file.is_file():
            url = url_file.read_text().strip() or None
    if not url and work is not None and name:
        deployment = work / "servers" / name / "deployment.json"
        if deployment.is_file():
            try:
                meta = json.loads(deployment.read_text())
            except ValueError:
                meta = {}
            if isinstance(meta, dict) and isinstance(meta.get("url"), str):
                url = meta["url"].strip() or None
    if url is not None:
        # This value becomes a string literal in the client. Allow an HTTPS
        # origin and plain route segments, with no credentials, query or escape.
        if not re.fullmatch(r"https://[a-zA-Z0-9.-]+(?::[0-9]{1,5})?(?:/[a-zA-Z0-9._~-]+)*/?", url):
            raise SystemExit("VIOLET_APP_BASE_URL must be an HTTPS app route")
        return url.rstrip("/")


def build_python(work, name):
    """Check a Python app on this Mac, then write it as one file for /apps."""
    app = work / "python" / name
    check_script = app / "main.py"
    source = check_script.read_text()
    out_dir = work / "target/python"
    out_dir.mkdir(parents=True, exist_ok=True)
    if re.search(r"""os\.environ(?:\.get)?\s*[\[(]\s*["']VIOLET_APP_BASE_URL["']""", source):
        raise SystemExit(
            'Do not read VIOLET_APP_BASE_URL from os.environ on the phone; put the HTTPS URL directly in main.py or use "@VIOLET_APP_BASE_URL@".'
        )
    if "@VIOLET_APP_BASE_URL@" in source:
        url = endpoint_url(work, app, name)
        if not url:
            raise SystemExit("Set VIOLET_APP_BASE_URL, add backend_url.txt, or deploy servers/" + name + " when building this client")
        source = source.replace("@VIOLET_APP_BASE_URL@", url)
        check_script = out_dir / f"{name}.check.py"
        check_script.write_text(source)
    start = time.monotonic()
    title = (app / "app.txt").read_text().strip() if (app / "app.txt").exists() else name.title()

    def fail(text):
        sys.stderr.write(text[-6000:])
        print(json.dumps({"ok": False, "name": name, "seconds": round(time.monotonic() - start, 1)}))
        return 1

    if not Path(HOST_PYTHON).exists():
        return fail(f"Python 3.12 is not installed on this Mac ({HOST_PYTHON})\n")
    data = out_dir / f"check-data-{name}"
    shutil.rmtree(data, ignore_errors=True)
    data.mkdir()
    env = dict(os.environ, VIOLET_FAKE="1", VIOLET_FAKE_EVENTS=CHECK_TAPS, VIOLET_FAKE_DATA=str(data),
               VIOLET_FAKE_SCREEN=str(out_dir / f"{name}.ppm"), PYTHONPATH=str(work / "pylib"),
               PYTHONDONTWRITEBYTECODE="1", TMPDIR=str(work / "target/tmp"))
    (work / "target/tmp").mkdir(parents=True, exist_ok=True)
    # Single-process AST check + fake-screen smoke run (avoids double interpreter startup).
    runner = (
        "import ast, runpy, sys\n"
        "p = sys.argv[1]\n"
        "ast.parse(open(p).read(), p)\n"
        "runpy.run_path(p, run_name='__main__')\n"
    )
    try:
        r = subprocess.run([HOST_PYTHON, "-c", runner, str(check_script)], cwd=data, env=env, capture_output=True, text=True,
                           timeout=CHECK_SECONDS)
        if r.returncode:
            return fail("The app failed its check run (a fake screen, taps across it):\n" + r.stderr)
        checked = "ran to the end of its check taps"
    except subprocess.TimeoutExpired:
        checked = f"still running after {CHECK_SECONDS} s of check taps, without errors"
    out = out_dir / name
    try:
        source = with_studio(source)
    except SystemExit as e:
        return fail(f"{e}\n")
    if not source.startswith("#!"):
        source = "#!/bin/python3\n" + source
    try:
        out.write_bytes(with_manifest(app, source.encode()))
    except SystemExit as e:
        return fail(f"{e}\n")
    shown = first_screen(check_script, data.parent / f"first-{name}", env, out_dir / f"{name}.png")
    seconds = round(time.monotonic() - start, 1)
    line = {"ok": True, "name": name, "title": title, "path": str(out), "bytes": out.stat().st_size,
            "seconds": seconds, "language": "python", "check": checked}
    if shown:
        line["screen"] = str(shown)
    print(json.dumps(line))
    return 0


def first_screen(script, data, env, png):
    """The app's first screen as a person sees it on first open (nothing kept, no taps), as a PNG.
    Best effort: an app that fails or keeps running here still built."""
    png.unlink(missing_ok=True)
    shutil.rmtree(data, ignore_errors=True)
    data.mkdir(parents=True)
    ppm = data / "screen.ppm"
    env = dict(env, VIOLET_FAKE_EVENTS="", VIOLET_FAKE_DATA=str(data), VIOLET_FAKE_SCREEN=str(ppm))
    try:
        subprocess.run([HOST_PYTHON, str(script)], cwd=data, env=env, capture_output=True, timeout=5)
        head, size, depth, raw = ppm.read_bytes().split(b"\n", 3)
        w, h = map(int, size.split())
        rows = b"".join(b"\x00" + raw[y * w * 3:(y + 1) * w * 3] for y in range(h))
        chunk = lambda kind, body: (struct.pack(">I", len(body)) + kind + body
                                    + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF))
        png.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                        + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))
        return png
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    finally:
        shutil.rmtree(data, ignore_errors=True)


def _imports_studio(tree):
    for node in ast.walk(tree):
        if isinstance(node, ast.Import) and any(a.name.split(".")[0] == "studio" for a in node.names):
            return True
        if isinstance(node, ast.ImportFrom) and (node.module or "").split(".")[0] == "studio" and not node.level:
            return True
    return False


def with_studio(source):
    """An app written with the studio module carries it: phones have no studio.py, and the phone's
    violet.py may predate it. A one-line loader goes before the app's first statement (after a
    docstring and `from __future__` imports), wherever and however the app imports studio."""
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return source
    if not _imports_studio(tree):
        return source
    studio = (ROOT / "apps/lib/python/studio.py").read_text()
    loader = ("import sys as _vs, types as _vt; _vm = _vt.ModuleType('studio'); _vm.__file__ = 'studio.py'; "
              f"exec(compile({studio!r}, 'studio.py', 'exec'), _vm.__dict__); _vs.modules['studio'] = _vm")
    body = list(tree.body)
    i = 0
    if body and isinstance(body[0], ast.Expr) and isinstance(getattr(body[0], "value", None), ast.Constant) \
            and isinstance(body[0].value.value, str):
        i = 1
    while i < len(body) and isinstance(body[i], ast.ImportFrom) and body[i].module == "__future__":
        i += 1
    lines = source.splitlines(keepends=True)
    if i > 0:
        # on the end of the docstring's or last future import's line: the app's line numbers stay
        end = body[i - 1].end_lineno - 1
        line = lines[end].rstrip("\r\n")
        nl = lines[end][len(line):] or "\n"
        code, hash_, comment = line.partition("#") if not isinstance(body[i - 1], ast.Expr) else (line, "", "")
        lines[end] = code.rstrip() + "; " + loader + ("  " + hash_ + comment if hash_ else "") + nl
        return "".join(lines)
    first = body[0] if body else None
    at = 0
    if first is not None:
        at = min([first.lineno] + [d.lineno for d in getattr(first, "decorator_list", [])]) - 1
    if lines and lines[0].startswith("#!") and at == 0:
        at = 1
    lines.insert(at, loader + "\n")
    return "".join(lines)


def with_manifest(app, program):
    """The program as the phone installs it: with the app's manifest at the end, if it has one."""
    manifest = app / build_initfs.MANIFEST
    if not manifest.exists():
        return program
    return build_initfs.envelope(manifest.read_text(), program)


def build(work, name):
    # runtime/open/appstore.rs NEW_NAME: /data/NAME.KEY must fit Storage's 16 characters.
    if not re.fullmatch(r"[a-z0-9_-]{1,12}", name):
        raise SystemExit(f"app name {name!r}: up to 12 of a-z 0-9 _ - (the phone keeps /data/NAME.KEY in 16 characters)")
    python_app = work / "python" / name
    rust_app = work / "apps" / name
    is_python = (python_app / "main.py").is_file()
    is_rust = (rust_app / "Cargo.toml").is_file()
    if is_python and is_rust:
        raise SystemExit(f"Both python/{name} and apps/{name} exist; keep only one language for {name}")
    app = python_app if is_python else rust_app
    if not (app / build_initfs.MANIFEST).exists():
        for filename in ("manifest.yaml", "manifest.yml"):
            candidate = app / filename
            if candidate.is_file() and re.search(r"^\s*caps\s*:", candidate.read_text(), re.MULTILINE):
                raise SystemExit(f"Put the app capabilities in {app / build_initfs.MANIFEST} before building; {filename} is ignored.")
    if is_python:
        return build_python(work, name)
    if not is_rust:
        raise SystemExit(f"no app at {app} (make python/{name}/main.py, or apps/{name}/Cargo.toml and src/main.rs)")
    cargo, env, arch = environment(work, target_flags=True)
    if (url := endpoint_url(work, app, name)) is not None:
        env["VIOLET_APP_BASE_URL"] = url
    target = build_initfs.ARCHES[arch]["target"]
    start = time.monotonic()
    r = subprocess.run([cargo, "build", "--offline", "--profile", "agent", "--target", target, "-p", name],
                       cwd=work, env=env, capture_output=True, text=True)
    seconds = round(time.monotonic() - start, 1)
    if r.returncode:
        sys.stderr.write(r.stderr[-6000:])
        print(json.dumps({"ok": False, "name": name, "seconds": seconds}))
        return 1
    out = work / "target" / target / "agent" / name
    # The same gate as the system image: a position-independent program the
    # phone's loader takes (W^X, code in its own pages, relocations it can apply).
    try:
        elf_check.check({name: out.read_bytes()}, allow_fixed=elf_check.fixed_allowed(), arch=arch)
    except SystemExit as e:
        sys.stderr.write(f"{e}\n")
        print(json.dumps({"ok": False, "name": name, "seconds": seconds}))
        return 1
    if (app / build_initfs.MANIFEST).exists():
        # Cargo's own output stays as it is; the phone gets the program with its manifest.
        packed = work / "target/agent-out" / name
        packed.parent.mkdir(parents=True, exist_ok=True)
        try:
            packed.write_bytes(with_manifest(app, out.read_bytes()))
        except SystemExit as e:
            sys.stderr.write(f"{e}\n")
            print(json.dumps({"ok": False, "name": name, "seconds": seconds}))
            return 1
        out = packed
    title = (app / "app.txt").read_text().strip() if (app / "app.txt").exists() else name.title()
    print(json.dumps({"ok": True, "name": name, "title": title, "path": str(out), "bytes": out.stat().st_size, "seconds": seconds,
                      "arch": arch}))
    return 0


def main():
    args = sys.argv[1:]
    if not args or args[0] not in ("setup", "warm", "build", "clone"):
        raise SystemExit(__doc__)
    if args[0] == "clone":
        if len(args) not in (3, 4):
            raise SystemExit("usage: agent_build.py clone TEMPLATE WORKSPACE [LEGACY]")
        template = Path(args[1]).resolve()
        with template.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_SH)
            return clone_workspace(template, Path(args[2]).absolute(),
                                   Path(args[3]).resolve() if len(args) == 4 else None)
    if args[0] == "warm":
        template = Path(args[1]).resolve()
        template.parent.mkdir(parents=True, exist_ok=True)
        # Other companion profiles may warm or clone the same checkout concurrently.
        with template.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            return setup(template)
    if args[0] == "setup":
        work = Path(args[1]).resolve() if len(args) > 1 else DEFAULT
        return setup(work)
    if len(args) < 2:
        raise SystemExit("usage: agent_build.py build NAME [DIR]")
    work = Path(args[2]).resolve() if len(args) > 2 else Path(os.environ.get("VIOLET_AGENT_WORKSPACE", Path.cwd())).resolve()
    return build(work, args[1])


if __name__ == "__main__":
    sys.exit(main())
