"""Bundle and manage the companion's Chariot CLI; bundle the pinned GitHub CLI, Codex CLI and Node. Stdout carries only UI fields."""
import concurrent.futures
import contextlib
import ctypes
import fcntl
import hashlib
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import uuid
import zipfile
from pathlib import Path

from publishing_account import publishing_account

VERSION = "0.1.22"
PIN = {"arm64": "081abbc009503271ce97ac8b062803b4d5263f324a696cfa4e7714e0611ba2b0",
       "amd64": "962f059085fcc783a030861b3e9450ff9d32e8520d68b281dbc41d29c1bbfa2e"}
GH_VERSION = "2.106.0"
GH_PIN = {
    "arm64": "22b2b723dfbc69b6022b1b08604ff51c0db5aa8b6774b4ced1a47b8413a995d6",
    "amd64": "f43a04a5ffe0717e2e39d7591cbc50db24c6c38d09d0ea4998be27cd197758e3",
}
CODEX_VERSION = "0.167.1"
CODEX_PIN = {
    "aarch64": "4c97fbdafba21e172254107939489691195f34712cf0cb31293e5e21be8f5bfa",
    "x86_64": "1639c947f200d0ca8094534c910688512b2effc3c4a4ff32b8c8522605cfe064",
}
CODEX_NOTICES = {
    "LICENSE": "d17f227e4df5da1600391338865ce0f3055211760a36688f816941d58232d8dc",
    "NOTICE": "9d71575ecfd9a843fc1677b0efb08053c6ba9fd686a0de1a6f5382fd3c220915",
}
# The voice server's ChatGPT bridge (voice/codex-bridge) runs on this Node. Pin from https://nodejs.org/dist/v<version>/SHASUMS256.txt.
NODE_VERSION = "24.24.0"
NODE_PIN = {"arm64": "a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14"}
UPSTREAM = "https://github.com/chariots-sh/Chariot-CLI"
RELEASE = "https://api.github.com/repos/chariots-sh/Chariot-CLI/releases/latest"
LIMIT = 64 << 20
ROOT = Path.home() / "Library/Application Support/Violet Agent/Chariot"
BUNDLE = Path(__file__).resolve().parent


def download(url, limit=LIMIT):
    with urllib.request.urlopen(url, timeout=30) as response:
        data = response.read(limit + 1)
    if len(data) > limit:
        raise ValueError("Download too large")
    return data


def filename(version, arch):
    return f"chariot_{version}_darwin_{arch}.tar.gz"


def release_url(name, version):
    return f"{UPSTREAM}/releases/download/v{version}/{name}"


def checked(data, digest):
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("Chariot archive checksum did not match")
    return data


def bundle(resources, archs, helpers=None, cache_dir=None):
    resources.mkdir(parents=True, exist_ok=True)
    helpers = helpers or resources
    helpers.mkdir(parents=True, exist_ok=True)
    tasks = []
    for architecture in archs:
        arch = {"x86_64": "amd64", "arm64": "arm64"}[architecture]
        codex_arch = {"arm64": "aarch64", "x86_64": "x86_64"}[architecture]
        tasks.append((bundle_github, (resources, arch, helpers, cache_dir)))
        tasks.append((bundle_codex, (resources, codex_arch, helpers, cache_dir)))
        if arch in NODE_PIN:
            tasks.append((bundle_node, (resources, arch, helpers, cache_dir)))
    if len(tasks) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(tasks)) as pool:
            futs = [pool.submit(fn, *a) for fn, a in tasks]
            for fut in futs:
                fut.result()
    else:
        for fn, a in tasks:
            fn(*a)


_clonefile_fn = None
if sys.platform == "darwin":
    try:
        _libc = ctypes.CDLL("libc.dylib", use_errno=True)
        _cf = _libc.clonefile
        _cf.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
        _cf.restype = ctypes.c_int
        _clonefile_fn = _cf
    except OSError:
        _clonefile_fn = None


def _digest_file(path):
    result = hashlib.sha256()
    with path.open("rb") as data:
        for chunk in iter(lambda: data.read(1 << 20), b""):
            result.update(chunk)
    return result.hexdigest()


def _clone_atomic(src, dst, mode):
    dst.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dst.parent, delete=False) as tmp:
        tmp_path = Path(tmp.name)
    tmp_path.unlink(missing_ok=True)
    try:
        if _clonefile_fn is not None and _clonefile_fn(os.fsencode(src), os.fsencode(tmp_path), 0) == 0:
            tmp_path.chmod(mode)
        else:
            shutil.copyfile(src, tmp_path)
            tmp_path.chmod(mode)
        os.replace(tmp_path, dst)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def _archive_cache_dir(explicit=None):
    if explicit is not None:
        path = Path(explicit)
        path.mkdir(parents=True, exist_ok=True)
        return path
    configured = os.environ.get("VIOLET_CLI_ARCHIVES")
    if configured:
        path = Path(configured)
        path.mkdir(parents=True, exist_ok=True)
        return path
    return None


def bundle_codex(resources, arch, helpers=None, cache_dir=None):
    helpers = helpers or resources
    tag = f"rust-v{CODEX_VERSION}"
    stem = f"codex-{arch}-apple-darwin"
    name = stem + ".tar.gz"
    cache_dir = _archive_cache_dir(cache_dir)
    if cache_dir is None:
        raise KeyError("VIOLET_CLI_ARCHIVES")
    cache = cache_dir / name
    pin = CODEX_PIN[arch]
    unpacked_dir = cache_dir / "unpacked"
    unpacked_bin = unpacked_dir / f"codex-{arch}-{pin}"
    unpacked_meta = unpacked_dir / f"codex-{arch}-{pin}.json"
    dst_bin = helpers / ("codex-" + arch)

    # Fast path: verified unpacked binary + verified archive digest -> instant APFS clone
    unpacked_sha = None
    if unpacked_meta.is_file() and unpacked_bin.is_file() and cache.is_file():
        try:
            meta = json.loads(unpacked_meta.read_text(encoding="utf-8"))
            if meta.get("archive_sha256") == pin and _digest_file(cache) == pin:
                expected_bin_sha = meta.get("binary_sha256")
                if expected_bin_sha and _digest_file(unpacked_bin) == expected_bin_sha:
                    unpacked_sha = expected_bin_sha
        except (ValueError, OSError):
            unpacked_sha = None

    if unpacked_sha is None:
        if not cache.is_file() or _digest_file(cache) != pin:
            url = f"https://github.com/openai/codex/releases/download/{tag}/{name}"
            atomic(cache, checked(download(url, 128 << 20), pin))
        unpacked_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(cache) as archive:
            member = archive.getmember(stem)
            if not member.isfile() or member.size > 512 << 20:
                raise ValueError("Invalid Codex CLI binary")
            with archive.extractfile(member) as source, tempfile.TemporaryDirectory(dir=unpacked_dir) as temporary:
                staged = Path(temporary) / stem
                h = hashlib.sha256()
                with staged.open("wb") as output:
                    while True:
                        chunk = source.read(1 << 20)
                        if not chunk:
                            break
                        output.write(chunk)
                        h.update(chunk)
                staged.chmod(0o755)
                unpacked_sha = h.hexdigest()
                os.replace(staged, unpacked_bin)
        if sys.platform == "darwin":
            subprocess.run(["/usr/bin/xattr", "-cr", str(unpacked_bin)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        atomic(unpacked_meta, (json.dumps({"archive_sha256": pin, "binary_sha256": unpacked_sha}) + "\n").encode("utf-8"), mode=0o644)

    if not dst_bin.is_file() or _digest_file(dst_bin) != unpacked_sha:
        _clone_atomic(unpacked_bin, dst_bin, 0o755)

    for filename, expected in CODEX_NOTICES.items():
        cached = cache.parent / ("codex-" + tag + "-" + filename)
        if not cached.is_file() or _digest_file(cached) != expected:
            url = f"https://raw.githubusercontent.com/openai/codex/{tag}/{filename}"
            atomic(cached, checked(download(url, 1 << 20), expected))
        dst_notice = resources / ("Codex-" + filename)
        if not dst_notice.is_file() or _digest_file(dst_notice) != expected:
            atomic(dst_notice, cached.read_bytes(), mode=0o644)


def bundle_node(resources, arch, helpers=None, cache_dir=None):
    helpers = helpers or resources
    stem = f"node-v{NODE_VERSION}-darwin-{arch}"
    name = stem + ".tar.gz"
    cache_dir = _archive_cache_dir(cache_dir)
    if cache_dir is None:
        raise KeyError("VIOLET_CLI_ARCHIVES")
    cache = cache_dir / name
    pin = NODE_PIN[arch]
    unpacked_dir = cache_dir / "unpacked"
    unpacked_bin = unpacked_dir / f"node-{arch}-{pin}"
    unpacked_lic = unpacked_dir / f"node-{arch}-{pin}.LICENSE"
    unpacked_meta = unpacked_dir / f"node-{arch}-{pin}.json"
    dst_bin = helpers / "node"
    dst_lic = resources / "Node-LICENSE"

    # Fast path: verified unpacked binary and license + verified archive digest -> instant APFS clone
    bin_sha = lic_sha = None
    if unpacked_meta.is_file() and unpacked_bin.is_file() and unpacked_lic.is_file() and cache.is_file():
        try:
            meta = json.loads(unpacked_meta.read_text(encoding="utf-8"))
            if meta.get("archive_sha256") == pin and _digest_file(cache) == pin:
                exp_bin = meta.get("binary_sha256")
                exp_lic = meta.get("license_sha256")
                if exp_bin and exp_lic and _digest_file(unpacked_bin) == exp_bin and _digest_file(unpacked_lic) == exp_lic:
                    bin_sha, lic_sha = exp_bin, exp_lic
        except (ValueError, OSError):
            bin_sha = lic_sha = None

    if bin_sha is None:
        if not cache.is_file() or _digest_file(cache) != pin:
            url = f"https://nodejs.org/dist/v{NODE_VERSION}/{name}"
            atomic(cache, checked(download(url, 128 << 20), pin))
        unpacked_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(cache) as archive:
            member = archive.getmember(f"{stem}/bin/node")
            if not member.isfile() or member.size > 512 << 20:
                raise ValueError("Invalid Node binary")
            with archive.extractfile(member) as source, tempfile.TemporaryDirectory(dir=unpacked_dir) as temporary:
                staged = Path(temporary) / "node"
                h = hashlib.sha256()
                with staged.open("wb") as output:
                    while True:
                        chunk = source.read(1 << 20)
                        if not chunk:
                            break
                        output.write(chunk)
                        h.update(chunk)
                staged.chmod(0o755)
                bin_sha = h.hexdigest()
                os.replace(staged, unpacked_bin)
            license = archive.getmember(f"{stem}/LICENSE")
            if not license.isfile() or license.size > 1 << 20:
                raise ValueError("Invalid Node license")
            with archive.extractfile(license) as source:
                lic_bytes = source.read()
        lic_sha = hashlib.sha256(lic_bytes).hexdigest()
        atomic(unpacked_lic, lic_bytes, mode=0o644)
        if sys.platform == "darwin":
            subprocess.run(["/usr/bin/xattr", "-cr", str(unpacked_bin)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        atomic(
            unpacked_meta,
            (json.dumps({"archive_sha256": pin, "binary_sha256": bin_sha, "license_sha256": lic_sha}) + "\n").encode("utf-8"),
            mode=0o644,
        )

    if not dst_bin.is_file() or _digest_file(dst_bin) != bin_sha:
        _clone_atomic(unpacked_bin, dst_bin, 0o755)
    if not dst_lic.is_file() or _digest_file(dst_lic) != lic_sha:
        _clone_atomic(unpacked_lic, dst_lic, 0o644)


def bundle_github(resources, arch, helpers=None, cache_dir=None):
    helpers = helpers or resources
    stem = f"gh_{GH_VERSION}_macOS_{arch}"
    name = stem + ".zip"
    cache_dir = _archive_cache_dir(cache_dir)
    dest = (cache_dir / name) if cache_dir is not None else None
    pin = GH_PIN[arch]
    dst_bin = helpers / ("gh-" + arch)
    dst_lic = resources / "GitHub-CLI-LICENSE"
    # Remove any legacy zip previously cached directly in Resources/.
    (resources / name).unlink(missing_ok=True)

    if cache_dir is not None:
        unpacked_dir = cache_dir / "unpacked"
        unpacked_bin = unpacked_dir / f"gh-{arch}-{pin}"
        unpacked_lic = unpacked_dir / f"gh-{arch}-{pin}.LICENSE"
        unpacked_meta = unpacked_dir / f"gh-{arch}-{pin}.json"
        if dest is not None and dest.is_file() and unpacked_meta.is_file() and unpacked_bin.is_file() and unpacked_lic.is_file():
            try:
                meta = json.loads(unpacked_meta.read_text(encoding="utf-8"))
                if meta.get("archive_sha256") == pin and _digest_file(dest) == pin:
                    exp_bin = meta.get("binary_sha256")
                    exp_lic = meta.get("license_sha256")
                    if exp_bin and exp_lic and _digest_file(unpacked_bin) == exp_bin and _digest_file(unpacked_lic) == exp_lic:
                        if not dst_bin.is_file() or _digest_file(dst_bin) != exp_bin:
                            _clone_atomic(unpacked_bin, dst_bin, 0o755)
                        if not dst_lic.is_file() or _digest_file(dst_lic) != exp_lic:
                            _clone_atomic(unpacked_lic, dst_lic, 0o644)
                        return
            except (ValueError, OSError):
                pass

    if dest is not None and dest.is_file() and _digest_file(dest) == pin:
        data = dest.read_bytes()
    else:
        url = f"https://github.com/cli/cli/releases/download/v{GH_VERSION}/{name}"
        data = checked(download(url), pin)
        if dest is not None:
            atomic(dest, data)
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        binary = archive.getinfo(f"{stem}/bin/gh")
        if binary.is_dir() or binary.file_size > LIMIT:
            raise ValueError("Invalid GitHub CLI binary")
        bin_bytes = archive.read(binary)
        lic_bytes = archive.read(f"{stem}/LICENSE")
    if cache_dir is not None:
        unpacked_dir = cache_dir / "unpacked"
        unpacked_dir.mkdir(parents=True, exist_ok=True)
        unpacked_bin = unpacked_dir / f"gh-{arch}-{pin}"
        unpacked_lic = unpacked_dir / f"gh-{arch}-{pin}.LICENSE"
        unpacked_meta = unpacked_dir / f"gh-{arch}-{pin}.json"
        atomic(unpacked_bin, bin_bytes, mode=0o755)
        atomic(unpacked_lic, lic_bytes, mode=0o644)
        if sys.platform == "darwin":
            subprocess.run(["/usr/bin/xattr", "-cr", str(unpacked_bin)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        atomic(
            unpacked_meta,
            (json.dumps({
                "archive_sha256": pin,
                "binary_sha256": hashlib.sha256(bin_bytes).hexdigest(),
                "license_sha256": hashlib.sha256(lic_bytes).hexdigest(),
            }) + "\n").encode("utf-8"),
            mode=0o644,
        )
        _clone_atomic(unpacked_bin, dst_bin, 0o755)
        _clone_atomic(unpacked_lic, dst_lic, 0o644)
    else:
        atomic(dst_bin, bin_bytes, mode=0o755)
        atomic(dst_lic, lic_bytes, mode=0o644)


def atomic(path, data, mode=None):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        try:
            f.write(data)
            if mode is not None:
                os.fchmod(f.fileno(), mode)
            f.flush()
            os.fsync(f.fileno())
        except BaseException:
            os.unlink(f.name)
            raise
    os.replace(f.name, path)


@contextlib.contextmanager
def locked(root):
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (root / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def version_of(binary):
    r = subprocess.run([binary, "version"], timeout=5, capture_output=True, text=True, check=True)
    return re.fullmatch(r"chariot ([0-9]+\.[0-9]+\.[0-9]+)", r.stdout.strip())[1]


def activate(root, data, digest, version):
    checked(data, digest)
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        staged = Path(tmp) / "chariot"
        with tarfile.open(fileobj=io.BytesIO(data)) as archive:
            member = archive.getmember("chariot")
            if not member.isfile() or member.size > LIMIT:
                raise ValueError("Invalid Chariot binary")
            with archive.extractfile(member) as src, staged.open("wb") as dst:
                shutil.copyfileobj(src, dst)
        staged.chmod(0o700)
        if version_of(staged) != version:
            raise ValueError("Chariot CLI version did not match the release")
        target = root / ("chariot-" + version)
        os.replace(staged, target)
        link = Path(tmp) / "active"
        link.symlink_to(target.name)
        os.replace(link, root / "active")


def managed(root, resources, update=False):
    arch = {"arm64": "arm64", "x86_64": "amd64"}[platform.machine()]
    active = root / "active"
    with locked(root):
        if not active.is_file():
            activate(root, (resources / filename(VERSION, arch)).read_bytes(), PIN[arch], VERSION)
        version = version_of(active)
        if update:
            release = json.loads(download(RELEASE, 4 << 20))
            latest = re.fullmatch(r"v(\d+\.\d+\.\d+)", release["tag_name"])[1]
            if tuple(map(int, latest.split("."))) > tuple(map(int, version.split("."))):
                name = filename(latest, arch)
                asset = next(item for item in release["assets"] if item["name"] == name)
                digest = re.fullmatch(r"sha256:([0-9a-f]{64})", asset["digest"])[1]
                activate(root, download(release_url(name, latest)), digest, latest)
                version = latest
        return {"path": str(active.resolve()), "version": version}


def credential_revision():
    try:
        info = (Path.home() / ".chariot/config.json").stat()
        return [info.st_ino, info.st_mtime_ns, info.st_size]
    except FileNotFoundError:
        return None


def target_path(root, identity):
    key = hashlib.sha256(identity.casefold().encode()).hexdigest()
    return root / ("host-" + key)


def account(binary, root, run=subprocess.run, revision=credential_revision):
    cache = root / "account.json"
    with locked(root):
        stamp = revision()
        try:
            old = json.loads(cache.read_text())
        except (ValueError, FileNotFoundError):
            old = {}
        if old.get("revision") != stamp:
            old = {}
            cache.unlink(missing_ok=True)
        try:
            r = run([binary, "account"], capture_output=True, text=True, timeout=15)
        except (OSError, subprocess.TimeoutExpired):
            r = None
        if r and r.returncode == 0 and revision() == stamp:
            fields = {}
            for line in r.stdout.splitlines():
                key, _, value = line.partition(":")
                if key.strip() in ("credits", "email", "wallet", "status"):
                    fields[key.strip()] = value.strip()
            identity = next((s for s in (fields.get("email"), fields.get("wallet")) if s and s != "-"), None)
            if identity and old.get("identity") != identity:
                old = {}
                cache.unlink(missing_ok=True)
            if identity and re.fullmatch(r"\$-?[0-9,]+(?:\.[0-9]+)?", fields.get("credits", "")):
                saved = {"identity": identity, "credits": fields["credits"], "timestamp": int(time.time()),
                         "revision": stamp, "status": fields.get("status", "unknown")}
                target = target_path(root, identity)
                if target.is_file():
                    saved["target"] = target.read_text()
                atomic(cache, json.dumps(saved).encode())
                return {**saved, "state": "ready"}
        error = (r.stderr or "").lower() if r else ""
        if any(s in error for s in ("401", "unauthorized", "not logged in", "chariot login", "expired token")) or revision() != stamp:
            cache.unlink(missing_ok=True)
            return {"state": "signed-out"}
        return {**old, "state": "unavailable"}


def main(args):
    cmd = args[0]
    if cmd == "bundle":
        resources = Path(args[1])
        rest = args[2:]
        helpers = None
        if len(rest) >= 2 and rest[0] == "--helpers":
            helpers = Path(rest[1])
            rest = rest[2:]
        bundle(resources, rest, helpers=helpers)
        return {}
    if cmd == "github":
        arch = {"arm64": "arm64", "x86_64": "amd64"}[platform.machine()]
        candidates = [
            BUNDLE.parent / "Helpers" / ("gh-" + arch),
            BUNDLE / ("gh-" + arch),
        ]
        bundled = next((p for p in candidates if os.access(p, os.X_OK)), None)
        return publishing_account(gh=os.environ.get("VIOLET_GH_BIN") or (str(bundled) if bundled else None))
    cli = managed(ROOT, BUNDLE, cmd == "update")
    if cmd in ("binary", "update"):
        return cli
    if cmd == "login":
        with locked(ROOT):
            (ROOT / "account.json").unlink(missing_ok=True)
        # The CLI opens the approval page itself. Never forward its output to the UI.
        subprocess.run([cli["path"], "login"], timeout=300, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, check=True)
    elif cmd == "trial-target":
        stamp = credential_revision()
        target = str(uuid.UUID(args[1]))
        listing = subprocess.run([cli["path"], "list"], check=True, timeout=20, capture_output=True, text=True)
        if stamp != credential_revision() or not any(row.split()[:1] == [target] for row in listing.stdout.splitlines()):
            return {"state": "error", "message": "The test agent is unavailable to the active Chariot account."}
    elif cmd != "account":
        raise ValueError("Unknown command")
    result = account(cli["path"], ROOT)
    if cmd == "trial-target":
        if result.get("state") != "ready" or result.get("revision") != stamp:
            return {"state": "unavailable"}
        # Every paired profile on this Mac resolves the same account's host.
        owned = {row.split()[0] for row in listing.stdout.splitlines() if row.split()}
        with locked(ROOT):
            if credential_revision() != stamp:
                return {"state": "unavailable"}
            saved = target_path(ROOT, result["identity"])
            current = saved.read_text() if saved.exists() else None
            if current and current != target and current in owned:
                return {"state": "error", "message": f"This account’s apps use shared test agent {current}."}
            atomic(saved, target.encode())
            result["target"] = target
    return {**cli, **result}


if __name__ == "__main__":
    try:
        print(json.dumps(main(sys.argv[1:])))
    except Exception:
        if sys.argv[1:2] == ["bundle"]:
            raise
        print(json.dumps({"state": "error", "message": {
            "update": "Could not verify or install the CLI update. Your installed CLI is still available.",
            "login": "Chariot sign-in did not complete. Try signing in again.",
        }.get(sys.argv[1], "Could not load the managed Chariot CLI.")}))
