"""Read the same GitHub account for Settings and an explicit publish."""
import os
import re
import shutil
import subprocess

GH_DIRS = ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin")


def find_gh(path=None):
    bundled = os.environ.get("VIOLET_GH_BIN")
    if bundled and os.path.isabs(bundled) and os.path.isfile(bundled) and os.access(bundled, os.X_OK):
        return bundled
    return shutil.which("gh", path=os.pathsep.join([path or os.environ.get("PATH", ""), *GH_DIRS]))


def publishing_account(run=subprocess.run, gh=None):
    gh = gh or find_gh()
    if not gh:
        return {"state": "missing", "message": "The GitHub CLI isn't installed on the Mac."}
    try:
        result = run([gh, "api", "--hostname", "github.com", "user", "--jq", ".login"],
                     env={**os.environ, "GH_PROMPT_DISABLED": "1"}, timeout=15,
                     capture_output=True, text=True)
    except (OSError, subprocess.TimeoutExpired):
        result = None
    if result:
        login = result.stdout.strip()
        if result.returncode == 0 and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}", login):
            return {"state": "ready", "username": login}
        error = result.stderr.lower()
        if result.returncode == 4 or any(s in error for s in ("http 401", "bad credentials", "gh auth login", "not logged in")):
            return {"state": "signed-out", "message": "GitHub isn't connected. Connect it in Violet Agent on the Mac: Settings, Models, GitHub."}
    return {"state": "unavailable", "message": "Could not reach GitHub. Check the internet connection and try again."}


if __name__ == "__main__":
    import json
    print(json.dumps(publishing_account()))
