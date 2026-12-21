#!/usr/bin/env python3
"""Bundle clean-Mac read-only runtime assets and third-party notices into Violet Agent.app.

Usage:
    python3 bundle_runtime.py <repo_root> <app_resources_dir>

Populates `<app_resources_dir>/violet-runtime/` with the minimal read-only scripts,
guides, workspace template inputs, Python library, font atlas, and the Rust app
workspace sources (apps/Cargo.*, apps/lib/{violet,atlas}, apps/open) needed when Violet
Agent runs on a Mac with no local VioletOS checkout and builds apps with the bundled
hermetic toolchain. Never copies `.git`, tests, private keys (`companion-signing.pem`),
developer build outputs (target/, build/, node_modules/), or bytecode caches, and fails
if any copied file leaks a local `/Users/<name>` developer path or is suspiciously large.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys
from pathlib import Path

from mac_build_utils import clear_xattrs, clone_file, clone_tree_filtered, scan_user_paths, sha256_file
from scan_macos_bundle import USER_PATH_RE

RUNTIME_MANIFEST_NAME = ".violet-runtime-manifest.json"

SKIP_DIRS = frozenset({
    "__pycache__",
    ".git",
    "node_modules",
    "test",
    "tests",
    "target",
    ".pytest_cache",
})
# Source trees copied from apps/ and tools/agent-example also drop developer build
# outputs and per-crate test dirs (e.g. apps/open/ladybird/build/).
SOURCE_SKIP_DIRS = SKIP_DIRS | frozenset({
    "build",
    "dist",
    ".cargo",
    ".venv",
    "venv",
    ".mypy_cache",
    ".ruff_cache",
    ".idea",
    ".vscode",
})
SKIP_FILES = frozenset({
    ".DS_Store",
    "bro-chat.patch",
    "bro-task-models.patch",
})

# Companion helper scripts (explicit allowlist: no tests, no build/signing scripts)
COMPANION_SCRIPTS = (
    "__init__.py",
    "companion_accounts.py",
    "publishing_account.py",
    "github_source.py",
    "share.py",
    "publish_release.py",
)

# Minimal build & relay & USB tools + hermetic-toolchain build helpers (all required)
REQUIRED_FILES = (
    "tools/agent_build.py",
    "tools/roadkill_build.py",
    "tools/deadwest_build.py",
    "tools/deadwest-engine.json.gz",
    "tools/roadkill-renderer/renderer.a.gz",
    "tools/roadkill-renderer/renderer.a.sha256",
    "tools/build_initfs.py",
    "tools/violet_build_cas.py",
    "tools/plain_path.py",
    "tools/font_trim.py",
    "tools/relro_seal.rs",
    "tools/no-unwind.ld",
    "tools/violet_emu.py",
    "tools/vbundle.py",
    "tools/elf_check.py",
    "tools/locomo_usb_sync.py",
    "tools/usb_access.py",
    "tools/chariot-relay/relay.py",
    "tools/chariot-host/build_server.py",
    "tools/chariot-host/deploy.py",
    "tools/chariot-host/host.py",
    "tools/build_python.py",
    "tools/build_python_package.py",
    "image/packages/violet_arch.py",
    "targets/board/board.py",
    "targets/moto-g-pure/credential.rs",
    "docs/missions.json",
    "docs/leaderboard.json",
    "apps/lib/python/violet.py",
    "apps/Cargo.toml",
    "apps/Cargo.lock",
)

# Copied only when present in the checkout.
OPTIONAL_FILES = (
    "tools/violet_toolchain.py",
)

# (source tree, skip-dir set) — every tree is required.
REQUIRED_TREES = (
    ("companion/mac/mod-sources", SOURCE_SKIP_DIRS),
    ("companion/mac/voice", SKIP_DIRS),
    ("companion/mac/violet_builder", SKIP_DIRS),
    ("tools/agent-workspace", SKIP_DIRS),
    ("tools/agent-example", SOURCE_SKIP_DIRS),
    ("apps/lib/violet", SOURCE_SKIP_DIRS),
    ("apps/lib/atlas", SOURCE_SKIP_DIRS),
    ("apps/open", SOURCE_SKIP_DIRS),
    ("apps/shield-demo", SOURCE_SKIP_DIRS),
    ("targets/qemu/open-test-apps/sounds", SOURCE_SKIP_DIRS),
)

# Guard rails against accidentally bundling build outputs (largest legit source file
# today is ~1.2 MiB apps/lib/atlas/maps/berlin.vmap; whole runtime is ~15 MiB).
MAX_FILE_BYTES = 8 << 20
MAX_RUNTIME_BYTES = 96 << 20


def _should_skip_file(name: str) -> bool:
    if name in SKIP_FILES:
        return True
    low = name.lower()
    if low.startswith("test_") and low.endswith(".py"):
        return True
    if low.endswith("_test.py"):
        return True
    if low.endswith((".pyc", ".pyo", ".pem", ".key")):
        return True
    return False


def _copy_file(src: Path, dst: Path) -> None:
    mode = 0o755 if (src.stat().st_mode & 0o111) else 0o644
    clone_file(src, dst, mode=mode)


def _copy_tree(src: Path, dst: Path, skip_dirs: frozenset = SKIP_DIRS) -> None:
    if not src.is_dir():
        raise FileNotFoundError(f"Required runtime tree missing: {src}")
    clone_tree_filtered(src, dst, skip_dirs=skip_dirs, skip_file_pred=_should_skip_file)


def compute_runtime_manifest(runtime_dir: Path) -> dict:
    """Compute sorted per-file SHA-256 digests and an aggregate digest for `runtime_dir`."""
    files: dict[str, str] = {}
    for root, dirs, names in os.walk(runtime_dir):
        dirs.sort()
        for name in sorted(names):
            p = Path(root) / name
            if p.is_symlink() or not p.is_file():
                continue
            rel = p.relative_to(runtime_dir).as_posix()
            if rel == RUNTIME_MANIFEST_NAME:
                continue
            files[rel] = sha256_file(p)
    digest = hashlib.sha256()
    for rel in sorted(files):
        digest.update(f"F:{rel}:{files[rel]}\n".encode("utf-8"))
    return {
        "schema_version": 1,
        "runtime_sha256": digest.hexdigest(),
        "files": files,
    }


def write_runtime_manifest(runtime_dir: Path) -> dict:
    """Write `.violet-runtime-manifest.json` atomically at the root of `violet-runtime`."""
    manifest = compute_runtime_manifest(runtime_dir)
    manifest_path = runtime_dir / RUNTIME_MANIFEST_NAME
    tmp_path = runtime_dir / f".{RUNTIME_MANIFEST_NAME}.tmp.{os.getpid()}"
    tmp_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tmp_path.chmod(0o644)
    os.replace(tmp_path, manifest_path)
    return manifest


def audit_runtime(runtime_dir: Path) -> dict:
    """Fail-closed audit of the copied runtime: no /Users/<name> leaks, no oversized files."""
    leaks: list[str] = []
    oversized: list[str] = []
    total = 0
    files = 0
    for root, dirs, names in os.walk(runtime_dir):
        dirs.sort()
        for name in sorted(names):
            p = Path(root) / name
            if p.is_symlink() or not p.is_file():
                continue
            rel = p.relative_to(runtime_dir).as_posix()
            size = p.stat().st_size
            total += size
            files += 1
            if size > MAX_FILE_BYTES:
                oversized.append(f"{rel} ({size} bytes)")
            for uname in scan_user_paths(p, USER_PATH_RE):
                leaks.append(f"/Users/{uname} in {rel}")
    problems: list[str] = []
    if leaks:
        problems.append("developer /Users/<name> paths leaked into violet-runtime: " + "; ".join(leaks[:20]))
    if oversized:
        problems.append(f"files larger than {MAX_FILE_BYTES} bytes in violet-runtime: " + "; ".join(oversized[:20]))
    if total > MAX_RUNTIME_BYTES:
        problems.append(f"violet-runtime is {total} bytes (> {MAX_RUNTIME_BYTES}); a build output was probably bundled")
    return {"passed": not problems, "problems": problems, "total_bytes": total, "file_count": files}


def bundle_runtime(repo_root: Path, resources_dir: Path) -> dict:
    repo_root = repo_root.resolve()
    resources_dir = resources_dir.resolve()
    resources_dir.mkdir(parents=True, exist_ok=True)

    runtime_dir = resources_dir / "violet-runtime"
    if runtime_dir.exists():
        shutil.rmtree(runtime_dir)
    runtime_dir.mkdir(parents=True, exist_ok=True)
    runtime_dir.chmod(0o755)

    # 1. Companion helper scripts
    for script_name in COMPANION_SCRIPTS:
        src = repo_root / "companion/mac/scripts" / script_name
        if not src.is_file():
            raise FileNotFoundError(f"Required companion script missing: {src}")
        _copy_file(src, runtime_dir / "companion/mac/scripts" / script_name)

    # 2. Source trees: voice server & codex-bridge, Inkling builder harness, agent workspace
    #    template, agent example, and the Rust app workspace crates.
    for rel, skip_dirs in REQUIRED_TREES:
        _copy_tree(repo_root / rel, runtime_dir / rel, skip_dirs)

    # 3. Single-file tools/sources
    for rel in REQUIRED_FILES:
        src = repo_root / rel
        if not src.is_file():
            raise FileNotFoundError(f"Required runtime asset missing: {src}")
        _copy_file(src, runtime_dir / rel)
    for rel in OPTIONAL_FILES:
        src = repo_root / rel
        if src.is_file():
            _copy_file(src, runtime_dir / rel)

    # 4. Pre-rendered glyph atlas for Python apps (2.1 MB)
    font_atlas = repo_root / "build/violet-font.bin"
    if font_atlas.is_file():
        _copy_file(font_atlas, runtime_dir / "build/violet-font.bin")

    # 5. Third-party notices
    notices = repo_root / "companion/mac/THIRD_PARTY_NOTICES.txt"
    if notices.is_file():
        _copy_file(notices, resources_dir / "THIRD_PARTY_NOTICES.txt")

    # 6. Deterministic source manifest (used by Violet Agent to sync stale `<support>/os-workspace`)
    manifest = write_runtime_manifest(runtime_dir)
    clear_xattrs(runtime_dir)

    report = audit_runtime(runtime_dir)
    if not report["passed"]:
        raise SystemExit("bundle_runtime audit failed:\n  - " + "\n  - ".join(report["problems"]))
    report["runtime_sha256"] = manifest["runtime_sha256"]
    return report


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.stderr.write("usage: bundle_runtime.py <repo_root> <app_resources_dir>\n")
        return 2
    rep = bundle_runtime(Path(argv[1]), Path(argv[2]))
    print(f"violet-runtime: {rep['file_count']} files, {rep['total_bytes'] / (1024 * 1024):.2f} MiB")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
