#!/usr/bin/env python3
"""Generate, fact-check, and validate VioletOS 'What's new' release notes.

Release notes are shipped inside the signed OS image at `/etc/whats-new.json`
(packed by `tools/build_initfs.py` from `image/whats-new/v<N>.json` when present;
missing notes never fail a build).

Workflow (two LLM passes, never template-only):
  1. Range:     collect commits since the previous `os-v*` git tag (or `--since`).
  2. Draft:     ask an LLM (`codex` or `claude` CLI) for up to 6 owner-facing
                changes per board, in plain sentence case (<= 75 chars each;
                about 60 where one phone gets 5 or 6, which have two lines each).
  3. Fact-check: run a second LLM pass with repo access to refute any claim that
                does not exist, is unreachable on that phone, or misspells a label.
  4. Approve:   validate schema + Studio marks and save `image/whats-new/v<N>.json`.

Examples:
    # Draft + fact-check + validate notes for v9 using local codex/claude CLI
    python3 tools/whats_new.py generate --version 9 --date "10 December"

    # Print the exact prompts & commit range for an interactive agent session
    python3 tools/whats_new.py generate --version 9 --date "10 December" --print-prompt

    # Validate an existing release notes file
    python3 tools/whats_new.py validate image/whats-new/v9.json
"""
from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import re
import shutil
import subprocess
import sys

REPO = pathlib.Path(__file__).resolve().parent.parent
OUT_DIR = REPO / "image" / "whats-new"

from whats_new_shared import VALID_MARKS, MAX_LINE_CHARS, extract_json, run_llm_cli

VALID_PHONES = {"both", "play", "pure", "fogona", "moto"}
# The phone's screen (apps/open/home/src/whats_new.rs): at most MAX_ITEMS features on one
# phone. Up to ROOMY_ITEMS of them have a sentence in three lines; 5 and 6 have two lines of
# about 30 characters, and a longer sentence is cut with an ellipsis. Home's own test
# (`shipped_notes_are_shown_whole`, in `make test-unit`) measures the real text; the count
# below only warns.
MAX_ITEMS = 6
ROOMY_ITEMS = 4
TWO_LINE_CHARS = 60
BOARDS = {"play": {"both", "play", "fogona"}, "pure": {"both", "pure", "moto"}}


def for_board(features: list, board: str) -> list[dict]:
    """The features one phone shows, as `ReleaseNotes::for_board` filters them (uncapped)."""
    return [f for f in features if isinstance(f, dict) and str(f.get("phones", "both")).strip() in BOARDS[board]]


def latest_os_tag() -> str | None:
    res = subprocess.run(
        ["git", "tag", "--list", "os-v*", "--sort=-version:refname"],
        cwd=REPO,
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        return None
    tags = [t.strip() for t in res.stdout.splitlines() if t.strip()]
    return tags[0] if tags else None


def collect_commits(since: str | None, until: str = "HEAD") -> str:
    rev_range = f"{since}..{until}" if since else f"{until}~25..{until}"
    res = subprocess.run(
        ["git", "log", "--no-merges", "--format=%h %s%n%b---", rev_range],
        cwd=REPO,
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def draft_prompt(version: int, date: str, commits: str) -> str:
    marks = ", ".join(sorted(VALID_MARKS))
    return f"""You are writing the "What's new" screen for VioletOS {version} ({date}).

Rules (follow strictly):
- Pick UP TO {MAX_ITEMS} owner-facing phone changes for each phone, strictly from the commits below (since the previous release), the most important first.
- {MAX_ITEMS} is the MAXIMUM, not a quota: most releases have 1 to 3. If only 1 or 2 user-facing things changed, output only 1 or 2 items. NEVER pad with older features from earlier releases.
- If none of the commits below are owner-facing phone changes, output `"features": []`.
- The list may hold more than {MAX_ITEMS} items only where some are specific to `play` or `pure`: no phone may be shown more than {MAX_ITEMS} (items for `both` count on each).
- Ignore Mac companion changes, CI, build scripts, tests, and internal refactors.
- Each item has:
  - `title`: 1 to 4 words, plain sentence case, no jargon or marketing fluff.
  - `line`: ONE plain sentence of at most {MAX_LINE_CHARS} characters (fits within 3 lines on the phone). If one phone gets more than {ROOMY_ITEMS} items, each of its lines has only 2 lines there: keep those to about {TWO_LINE_CHARS} characters. Spell UI labels exactly as they appear on the phone.
  - `phones`: one of `"both"`, `"play"` (Moto G Play 2024 / Fogona), or `"pure"` (Moto G Pure).
  - `mark`: one Studio marker picture name from: {marks}.
- Output ONLY valid JSON matching:
  {{"version": "{version}", "date": "{date}", "features": [{{"title": "...", "line": "...", "phones": "both", "mark": "settings"}}]}}

Commits:
{commits[:18000]}
"""


def factcheck_prompt(draft_json: str) -> str:
    return f"""You are the second-pass fact-checker for VioletOS "What's new" release notes.

Try to refute every feature in the JSON below against the actual codebase in this repository:
1. Does the feature actually exist on HEAD, and is it genuinely new in this release (not padded from an older release)?
2. Can a phone owner actually reach and use it?
3. Is `phones` (`both`, `play`, `pure`) accurate for what ships on each handset?
4. Are every UI label and app name spelled exactly as the phone spells them?
5. Is every `line` a single plain sentence <= {MAX_LINE_CHARS} characters with a valid `mark`?

6. Does either phone get more than {MAX_ITEMS} items (those for `both` count on each), or more than {ROOMY_ITEMS} with a `line` much over {TWO_LINE_CHARS} characters? Then drop the least important or shorten.

Drop any inaccurate or stale item (1 or 2 items is completely fine — {MAX_ITEMS} for one phone is a maximum, not a quota; `"features": []` is valid if nothing owner-facing changed) and output ONLY the final verified JSON object (no markdown fences).

Draft JSON:
{draft_json}
"""




def validate_notes(data: dict) -> list[str]:
    errs: list[str] = []
    if not isinstance(data, dict):
        return ["root must be a JSON object"]
    ver = str(data.get("version", "")).strip()
    if not ver.isdigit():
        errs.append("version must be a numeric string")
    if not str(data.get("date", "")).strip():
        errs.append("date must be non-empty")
    features = data.get("features")
    if not isinstance(features, list) or not features:
        errs.append("features must be a non-empty list")
        return errs
    for i, item in enumerate(features):
        if not isinstance(item, dict):
            errs.append(f"features[{i}] must be an object")
            continue
        title = str(item.get("title", "")).strip()
        line = str(item.get("line", "")).strip()
        mark = str(item.get("mark", "")).strip()
        phones = str(item.get("phones", "both")).strip()
        if not title or len(title.split()) > 5:
            errs.append(f"features[{i}].title must be 1-4 words (got {title!r})")
        if not line or len(line) > MAX_LINE_CHARS:
            errs.append(f"features[{i}].line must be 1..={MAX_LINE_CHARS} chars (got {len(line)})")
        if mark not in VALID_MARKS:
            errs.append(f"features[{i}].mark {mark!r} is not in VALID_MARKS")
        if phones not in VALID_PHONES:
            errs.append(f"features[{i}].phones {phones!r} must be one of {sorted(VALID_PHONES)}")
    for board in BOARDS:
        count = len(for_board(features, board))
        if count > MAX_ITEMS:
            errs.append(f"{count} features for {board}: the phone shows the first {MAX_ITEMS} only")
    return errs


def two_line_warnings(data: dict) -> list[str]:
    """Sentences that may be cut where a phone shows them in two lines (more than ROOMY_ITEMS)."""
    out: list[str] = []
    for board in BOARDS:
        shown = for_board(data.get("features") or [], board)[:MAX_ITEMS]
        if len(shown) <= ROOMY_ITEMS:
            continue
        for item in shown:
            line = str(item.get("line", "")).strip()
            if len(line) > TWO_LINE_CHARS:
                out.append(f"{board} shows {len(shown)} features, two lines each: {item.get('title')!r} has {len(line)} characters (about {TWO_LINE_CHARS} fit); Home's test shipped_notes_are_shown_whole says whether it is cut")
    return out


def cmd_validate(args: argparse.Namespace) -> int:
    path = pathlib.Path(args.file)
    data = json.loads(path.read_text(encoding="utf-8"))
    errs = validate_notes(data)
    if errs:
        for e in errs:
            print(f"ERROR: {e}", file=sys.stderr)
        return 1
    for w in two_line_warnings(data):
        print(f"WARN: {w}", file=sys.stderr)
    shown = ", ".join(f"{len(for_board(data['features'], b))} on {b}" for b in BOARDS)
    print(f"OK: {path} (VioletOS {data['version']} · {data['date']}, {len(data['features'])} features: {shown})")
    return 0


def cmd_generate(args: argparse.Namespace) -> int:
    since = args.since or latest_os_tag()
    date = args.date or datetime.datetime.now().strftime("%-d %B")
    commits = collect_commits(since, args.until)
    p1 = draft_prompt(args.version, date, commits)

    if args.print_prompt:
        print("=== PASS 1: DRAFT PROMPT ===")
        print(p1)
        print("\n=== PASS 2: FACT-CHECK TEMPLATE ===")
        print(factcheck_prompt("<paste draft JSON here>"))
        return 0

    provider = args.provider
    if provider == "auto":
        provider = "codex" if shutil.which("codex") else ("claude" if shutil.which("claude") else "")
    if not provider:
        print("WARN: No local LLM CLI (`codex` or `claude`) found; skipping notes generation gracefully.", file=sys.stderr)
        return 0

    print(f"[whats_new] Pass 1: drafting VioletOS {args.version} notes via `{provider}` (since={since or 'HEAD~25'})...")
    draft_raw = run_llm_cli(provider, p1)
    draft_obj = extract_json(draft_raw)

    print(f"[whats_new] Pass 2: fact-checking draft against repo via `{provider}`...")
    checked_raw = run_llm_cli(provider, factcheck_prompt(json.dumps(draft_obj, indent=2)))
    final_obj = extract_json(checked_raw)

    if isinstance(final_obj, dict) and final_obj.get("features") == []:
        print(f"[whats_new] No owner-facing phone changes since {since or 'HEAD~25'}; skipping notes file gracefully.")
        return 0

    errs = validate_notes(final_obj)
    if errs:
        print("Validation errors in generated notes:", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1

    for w in two_line_warnings(final_obj):
        print(f"WARN: {w}", file=sys.stderr)

    out_path = pathlib.Path(args.out) if args.out else (OUT_DIR / f"v{args.version}.json")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(final_obj, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote verified release notes to {out_path}:")
    print(json.dumps(final_obj, indent=2))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate and validate VioletOS 'What's new' release notes.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    g = sub.add_parser("generate", help="Draft and fact-check release notes via local LLM CLI")
    g.add_argument("--version", type=int, required=True, help="Target VIOLET_SYSTEM_VERSION")
    g.add_argument("--date", default=None, help="Release date string (default: today, e.g. '10 December')")
    g.add_argument("--since", default=None, help="Git ref/tag to diff from (default: latest os-v* tag)")
    g.add_argument("--until", default="HEAD", help="Git ref to diff to (default: HEAD)")
    g.add_argument("--provider", choices=["auto", "codex", "claude"], default="auto")
    g.add_argument("--out", default=None, help="Output JSON path (default: image/whats-new/v<N>.json)")
    g.add_argument("--print-prompt", action="store_true", help="Print the draft/fact-check prompts instead of running a CLI")
    g.set_defaults(func=cmd_generate)

    v = sub.add_parser("validate", help="Validate a release notes JSON file")
    v.add_argument("file", help="Path to JSON file")
    v.set_defaults(func=cmd_validate)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
