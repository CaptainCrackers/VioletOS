"""Share an app the builder made: a public GitHub repository with the VioletOS
app store's topic, under the owner's own GitHub account (the `gh` CLI's sign-in).

The builder can't do this itself: it runs in Codex's workspace-write sandbox,
which has no network. The voice server calls share_app from the conversation,
and the Mac app runs this file (`python3 -m scripts.share`, see the end) once the
owner pressed "Share publicly"; both run on the Mac, outside that sandbox.

The client stays at the repository root. A full-stack app also carries
`backend_url.txt` (pointing to its published Chariot backend), a `server/`
directory, and build instructions so installers can build and install the
client directly without redeploying the server.
"""
from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import tempfile
from pathlib import Path

from .publishing_account import GH_DIRS, find_gh, publishing_account

TOPIC = "violetos"
NAME = re.compile(r"^[a-z0-9-]{1,12}$")
HTTPS_URL = re.compile(r"^https://[a-zA-Z0-9.-]+(?::[0-9]{1,5})?(?:/[a-zA-Z0-9._~-]+)*/?$")
CHARIOT_URL = re.compile(r"https://(?:agent-[0-9a-f]{32}|a[0-9a-f]{40})\.apps\.chariots\.sh(?:/[a-zA-Z0-9._~-]+)*")


class ShareError(Exception):
    pass


def _copy_source(src: Path, dst: Path, *, skip_names=frozenset()):
    """The app's files, without dot files, caches, or local-only metadata."""
    for f in sorted(src.rglob("*")):
        rel = f.relative_to(src)
        if (any(p.startswith(".") or p in {"__pycache__", "target", "node_modules"} for p in rel.parts)
                or rel.name in skip_names
                or f.is_symlink() or not f.is_file()):
            continue
        (dst / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(f, dst / rel)


def _valid_https_url(raw):
    value = str(raw or "").strip()
    if HTTPS_URL.fullmatch(value):
        return value.rstrip("/")
    return None


def _resolve_backend_url(src: Path, server: Path, language: str):
    """Find the app's deployed HTTPS backend URL from backend_url.txt, deployment.json, or client source."""
    url_file = src / "backend_url.txt"
    if url_file.is_file() and not url_file.is_symlink():
        found = _valid_https_url(url_file.read_text(errors="replace"))
        if found:
            return found
    deployment = server / "deployment.json"
    if deployment.is_file() and not deployment.is_symlink():
        try:
            meta = json.loads(deployment.read_text(errors="replace"))
        except ValueError:
            meta = {}
        if isinstance(meta, dict):
            found = _valid_https_url(meta.get("url"))
            if found:
                return found
    files = [src / "main.py"] if language == "Python" else sorted((src / "src").rglob("*.rs"))
    for f in files:
        if f.is_file() and not f.is_symlink():
            match = CHARIOT_URL.search(f.read_text(errors="replace"))
            if match:
                return match.group(0).rstrip("/")
    return None


def update_sources(staged, work):
    """Replace only files previously exported by Violet. Keep other repository content."""
    index = work / ".violet-published-files.json"
    if index.is_symlink():
        raise ShareError("The repository source index must be a regular file.")
    try:
        previous = json.loads(index.read_text()) if index.is_file() else []
    except ValueError as exc:
        raise ShareError("The repository source index is invalid.") from exc
    if not isinstance(previous, list) or not all(isinstance(p, str) for p in previous):
        raise ShareError("The repository source index is invalid.")
    current = sorted(str(p.relative_to(staged)) for p in staged.rglob("*") if p.is_file())
    for name in set(previous) | set(current):
        path = Path(name)
        dest = work / path
        if (not path.parts or path.is_absolute() or any(part.startswith(".") for part in path.parts)
                or dest.resolve() != dest or (dest.exists() and not dest.is_file())):
            raise ShareError("The repository contains an invalid source path.")
    for name in set(previous) - set(current):
        (work / name).unlink(missing_ok=True)
    for name in current:
        dest = work / name
        dest.parent.mkdir(exist_ok=True, parents=True)
        shutil.copy2(staged / name, dest)
    index.write_text(json.dumps(current, indent=2) + "\n")


def share_app(workspace, name, description="", run=subprocess.run, gh=None, *, namespace=""):
    """Publish the app sources; returns {"ok": True, "url": ..., "repository": ..., "topic": ...} or {"ok": False, "reason": ...}."""
    try:
        return _share(Path(workspace).resolve(), str(name).strip(), str(description or "").strip(), run, gh or find_gh(), namespace)
    except (ShareError, OSError, UnicodeError, subprocess.TimeoutExpired) as e:
        return {"ok": False, "reason": str(e)}


def _share(workspace, name, description, run, gh, namespace):
    if namespace and not re.fullmatch(r"[0-9a-f]{12,64}", namespace):
        raise ShareError("Invalid phone publishing namespace.")
    if not NAME.fullmatch(name):
        raise ShareError(f"{name!r} is not an app name (the app's folder name: up to 12 lowercase letters, digits, -).")
    py_src = workspace / "python" / name
    rs_src = workspace / "apps" / name
    has_py = (py_src / "main.py").is_file()
    has_rs = (rs_src / "Cargo.toml").is_file() and (rs_src / "src/main.rs").is_file()
    if has_py and has_rs:
        raise ShareError(f"Both python/{name} and apps/{name} exist; keep only one before publishing.")
    if has_py:
        src = py_src
        language = "Python"
    else:
        src = rs_src
        language = "Rust"
        if not has_rs:
            raise ShareError(f"Incomplete Rust app {name}." if src.is_dir() else f"There is no app named {name} in the workspace.")
    server = workspace / "servers" / name
    if any((src / file).is_symlink() for file in ("app.txt", "main.py", "Cargo.toml", "src", "src/main.rs")):
        raise ShareError("Publishing requires regular client source files.")
    for directory in (src, server):
        if directory.resolve() != directory.absolute():
            raise ShareError(f"{directory.name} must be a source directory inside the workspace.")
    if server.exists() and not any((server / f).is_file() and not (server / f).is_symlink()
                                   for f in ("worker.mjs", "server.py", "Cargo.toml")):
        raise ShareError(f"The backend for {name} needs a worker.mjs, Rust Cargo.toml or legacy server.py.")
    if gh is None:
        raise ShareError("The GitHub CLI isn't installed on the Mac (brew install gh, then gh auth login).")
    env = {**os.environ, "GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1", "GIT_TERMINAL_PROMPT": "0",
           "PATH": os.pathsep.join([os.path.dirname(gh), os.environ.get("PATH", ""), *GH_DIRS])}

    def sh(*args, cwd=None, check=True):
        r = run(list(args), cwd=cwd, env=env, capture_output=True, text=True, timeout=90)
        if check and r.returncode != 0:
            detail = (r.stderr or r.stdout or "").strip().splitlines()
            raise ShareError(f"{os.path.basename(args[0])} {args[1]} failed: {detail[-1] if detail else r.returncode}")
        return r

    account = publishing_account(run, gh)
    if account["state"] != "ready":
        raise ShareError(account["message"])
    owner = account["username"]
    repo_name = f"{name}-{namespace}" if namespace else name
    repo = f"{owner}/{repo_name}"
    title = (src / "app.txt").read_text(errors="replace").strip() if (src / "app.txt").is_file() else name
    description = description or f"{title}, a {language} app for VioletOS"
    git = ["git", "-c", f"user.name={owner}", "-c", f"user.email={owner}@users.noreply.github.com"]
    metadata = sh(gh, "repo", "view", repo, "--json", "repositoryTopics", "--jq", ".repositoryTopics[]?.name", check=False)
    exists = metadata.returncode == 0
    if exists and TOPIC not in metadata.stdout.splitlines():
        raise ShareError(f"{repo} already exists and is not a published VioletOS app.")
    with tempfile.TemporaryDirectory(prefix="violet-share-") as tmp:
        work = Path(tmp).resolve() / repo_name
        staged = Path(tmp).resolve() / ".sources"
        if exists:
            sh(gh, "repo", "clone", repo, str(work), "--", "--depth", "1")
        else:
            work.mkdir()
            sh("git", "init", "-q", "-b", "main", cwd=work)
        _copy_source(src, staged)
        if server.is_dir():
            backend_url = _resolve_backend_url(src, server, language)
            if not backend_url:
                raise ShareError(
                    f"Deploy the backend for {name} first so backend_url.txt can be included in the shared repository."
                )
            (staged / "backend_url.txt").write_text(backend_url + "\n")
            _copy_source(server, staged / "server", skip_names=frozenset({"deployment.json"}))
            if not (staged / "README.md").exists():
                client_dir = "python" if language == "Python" else "apps"
                (staged / "README.md").write_text(
                    f"# {title}\n\nCopy the client files at the repository root (including `backend_url.txt`) "
                    f"into `{client_dir}/{name}/` in the Violet Agent workspace. Run `./build {name}` "
                    f"and install the returned artifact over the paired link. The client connects to "
                    f"the published backend in `backend_url.txt`; do not redeploy `server/` just to install the app.\n")
        update_sources(staged, work)
        sh("git", "add", "-A", cwd=work)
        changed = sh("git", "diff", "--cached", "--quiet", cwd=work, check=False).returncode != 0
        if changed:
            sh(*git, "commit", "-q", "-m", f"{'Update' if exists else 'Add'} {title}", cwd=work)
        if not exists:
            sh(gh, "repo", "create", repo, "--public", "--description", description, "--source", str(work), "--push")
        elif changed:
            # gh's sign-in is the credential, as it is for gh's own pushes: an owner who connected GitHub
            # in the app has no git credential of their own for github.com
            sh("git", "-c", "credential.helper=", "-c", f"credential.helper=!{shlex.quote(gh)} auth git-credential",
               "push", "-q", "origin", "HEAD", cwd=work)
    sh(gh, "repo", "edit", repo, "--add-topic", TOPIC)
    url = f"https://github.com/{repo}"
    return {"ok": True, "repository": repo, "url": url, "topic": TOPIC,
            "updated": exists, "unchanged": exists and not changed,
            "note": "Public. The app store lists it once GitHub's search indexes it, usually within minutes."}


CONFIRMATION = "Sharing makes the app public: it needs the owner's confirmation first."


def main(argv=None):
    """The Mac app's entry: one line of JSON, share_app's answer. It refuses without --owner-confirmed, which
    the app passes only after the owner pressed "Share publicly" for this app."""
    import argparse
    import sys

    parser = argparse.ArgumentParser(prog="scripts.share")
    parser.add_argument("--workspace", required=True)
    parser.add_argument("--name", required=True)
    parser.add_argument("--description", default="")
    parser.add_argument("--namespace", default="")
    parser.add_argument("--owner-confirmed", action="store_true")
    args = parser.parse_args(argv)
    if not args.owner_confirmed:
        print(json.dumps({"ok": False, "reason": CONFIRMATION}))
        return 2
    result = share_app(args.workspace, args.name, args.description, namespace=args.namespace)
    print(json.dumps(result))
    sys.stdout.flush()
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
