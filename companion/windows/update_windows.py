"""Check the Windows release feed and launch a verified side-by-side update."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
from zipfile import BadZipFile, ZipFile

REPOSITORY = "CaptainCrackers/VioletOS"
RELEASES = f"https://api.github.com/repos/{REPOSITORY}/releases?per_page=30"
ASSET = "violet-agent-windows-x64.zip"
MANIFEST = "windows-release.json"
EXECUTABLE = Path("companion/windows/target/release/violet-desktop.exe")
MAX_ARCHIVE = 300 * 1024 * 1024
MAX_EXTRACTED = 512 * 1024 * 1024
VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def version(text: str) -> tuple[int, int, int]:
    if not isinstance(text, str) or not VERSION.fullmatch(text):
        raise ValueError("Expected a stable major.minor.patch Windows release")
    return tuple(map(int, text.split(".")))


def installed_version(directory: Path) -> str:
    manifest = json.loads((directory / MANIFEST).read_text(encoding="utf-8"))
    if manifest.get("schema") != 1 or manifest.get("repository") != REPOSITORY:
        raise ValueError("Invalid Windows distribution manifest")
    text = manifest["version"]
    version(text)
    if not (directory / EXECUTABLE).is_file():
        raise ValueError("Windows distribution executable is missing")
    return text


def choose_release(releases: list, current: str):
    candidates = []
    for release in releases:
        if release.get("draft") or release.get("prerelease"):
            continue
        tag = release.get("tag_name", "")
        if not tag.startswith("windows-v"):
            continue
        text = tag.removeprefix("windows-v")
        try:
            parsed = version(text)
        except ValueError:
            continue
        if parsed <= version(current):
            continue
        for asset in release.get("assets", []):
            expected_url = f"https://github.com/{REPOSITORY}/releases/download/{tag}/{ASSET}"
            digest = asset.get("digest") or ""
            size = asset.get("size", 0)
            if (asset.get("name") == ASSET and asset.get("browser_download_url") == expected_url
                    and re.fullmatch(r"sha256:[a-f0-9]{64}", digest)
                    and isinstance(size, int) and 0 < size <= MAX_ARCHIVE):
                candidates.append((parsed, text, expected_url, digest[7:], size))
    return max(candidates, default=None)


def fetch_releases():
    request = Request(RELEASES, headers={"Accept": "application/vnd.github+json", "User-Agent": "Violet-Windows-Updater"})
    with urlopen(request, timeout=5) as response:
        if response.geturl() != RELEASES:
            raise ValueError("Unexpected release feed redirect")
        data = response.read(2 * 1024 * 1024 + 1)
    if len(data) > 2 * 1024 * 1024:
        raise ValueError("Release feed is too large")
    return json.loads(data)


def download(url: str, expected: str, size: int, destination: Path):
    request = Request(url, headers={"User-Agent": "Violet-Windows-Updater"})
    digest = hashlib.sha256()
    total = 0
    with urlopen(request, timeout=20) as response, destination.open("xb") as file:
        final = urlsplit(response.geturl())
        if final.scheme != "https" or final.hostname not in {"github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"}:
            raise ValueError("Unexpected release asset host")
        while chunk := response.read(1024 * 1024):
            total += len(chunk)
            if total > size:
                raise ValueError("Release archive exceeds its declared size")
            digest.update(chunk)
            file.write(chunk)
    if total != size or digest.hexdigest() != expected:
        raise ValueError("Release archive checksum or size mismatch")


def extract_archive(archive: Path, destination: Path):
    with ZipFile(archive) as package:
        files = package.infolist()
        if len(files) > 10000 or sum(item.file_size for item in files) > MAX_EXTRACTED:
            raise ValueError("Release archive exceeds extraction limits")
        names = set()
        for item in files:
            path = PurePosixPath(item.filename)
            if (path.is_absolute() or not path.parts or "\\" in item.filename
                    or any(part in {".", ".."} or ":" in part or part.rstrip(" .") != part
                           or PureWindowsPath(part).is_reserved() for part in path.parts)
                    or stat.S_ISLNK(item.external_attr >> 16)):
                raise ValueError("Unsafe release archive path")
            key = str(path).casefold()
            if key in names:
                raise ValueError("Duplicate release archive path")
            names.add(key)
        package.extractall(destination)


def stage_update(root: Path, release) -> Path:
    _, text, url, digest, size = release
    versions = root / ".violet-versions"
    versions.mkdir(exist_ok=True)
    if versions.resolve().parent != root.resolve():
        raise ValueError("Invalid version cache location")
    target = versions / text
    if target.exists():
        if (target / ".launch-failed").exists():
            raise ValueError("This release previously failed to launch")
        if installed_version(target) != text or target.resolve().parent != versions.resolve():
            raise ValueError("Invalid cached update")
        return target
    with tempfile.TemporaryDirectory(dir=versions) as folder:
        archive = Path(folder) / ASSET
        download(url, digest, size, archive)
        stage = Path(folder) / "distribution"
        stage.mkdir()
        extract_archive(archive, stage)
        if installed_version(stage) != text:
            raise ValueError("Release tag and distribution version differ")
        stage.rename(target)
    return target


def latest_installed(root: Path) -> Path:
    baseline = installed_version(root)
    candidates = [(version(baseline), root)]
    versions = root / ".violet-versions"
    if versions.is_dir() and versions.resolve().parent == root.resolve():
        for folder in versions.iterdir():
            try:
                if (folder.is_dir() and not (folder / ".launch-failed").exists()
                        and folder.resolve().parent == versions.resolve() and installed_version(folder) == folder.name):
                    candidates.append((version(folder.name), folder))
            except (OSError, ValueError, KeyError):
                continue
    return max(candidates, key=lambda item: item[0])[1]


def launch(directory: Path):
    try:
        process = subprocess.Popen([str(directory / EXECUTABLE)], cwd=directory)
        return process.wait(timeout=3) == 0
    except subprocess.TimeoutExpired:
        return True
    except OSError:
        return False


def setup(root: Path, component: str) -> int:
    directory = latest_installed(root) / "companion/windows"
    if component == "native":
        args = [str(directory / "prepare_native.py")]
    else:
        args = [str(directory / "setup_portable.py"), f"--{component}"]
    return subprocess.run([sys.executable, "-B", *args], cwd=directory).returncode

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--setup", choices=("emulator", "voice", "native"))
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    if args.setup:
        return setup(root, args.setup)
    current = latest_installed(root)
    selected = current
    try:
        release = choose_release(fetch_releases(), installed_version(current))
        if release:
            print(f"Installing Violet Windows {release[1]}…", flush=True)
            selected = stage_update(root, release)
    except (OSError, ValueError, KeyError, BadZipFile) as error:
        print(f"Update check skipped: {error}", file=sys.stderr)
    if launch(selected):
        return 0
    while selected != root:
        (selected / ".launch-failed").touch()
        selected = latest_installed(root)
        if launch(selected):
            return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
