#!/usr/bin/env python3
"""Prepare Mac release notes on the release machine, before signing.

Customer apps read only the resulting bundled JSON and Studio images.
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import urllib.request
import unicodedata

REPO = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'tools'))
from whats_new_shared import VALID_MARKS, MAX_LINE_CHARS, extract_json, run_llm_cli

BASELINE = REPO / 'companion/mac/releases/public-baseline.json'
LATEST = 'https://tellviolet.com/download/mac/latest.json'
MAC_MARKS = {mark for mark in VALID_MARKS if (REPO / f'companion/mac/VioletAgent/WhatsNewArt/whats-new-{mark}.png').is_file()}
SHA = re.compile(r'^[0-9a-f]{40}$')
VERSION = re.compile(r'^[0-9]+\.[0-9]+\.[0-9]+$')


def git(*args: str, repo: pathlib.Path = REPO) -> str:
    return subprocess.check_output(['git', *args], cwd=repo, text=True).strip()


def source_identity(repo: pathlib.Path = REPO) -> str:
    if git('status', '--porcelain', '--untracked-files=all', repo=repo):
        raise ValueError('Release source is dirty. Commit the intended source before preparing notes. Dev builds do not generate notes.')
    return git('rev-parse', 'HEAD', repo=repo)


def version_tuple(version: str) -> tuple[int, ...]:
    if not isinstance(version, str) or not VERSION.fullmatch(version):
        raise ValueError('version must be major.minor.patch')
    components = tuple(map(int, version.split('.')))
    if any(value > 9223372036854775807 for value in components):
        raise ValueError('version component exceeds supported integer range')
    return components


def load_baseline(path: pathlib.Path, version: str, build: str, source: str,
                  *, repo: pathlib.Path = REPO, verify_live: bool = False) -> dict:
    data = json.loads(path.read_text())
    if (not isinstance(data, dict) or data.get('product') != 'Violet Agent' or data.get('bundle_id') != 'com.immortal.violet.agent'
            or not SHA.fullmatch(str(data.get('source_commit', '')))
            or not data.get('published_at') or not data.get('evidence')):
        raise ValueError('Baseline requires verified public Mac metadata, publication date and evidence.')
    if version_tuple(data.get('version')) >= version_tuple(version):
        raise ValueError('Baseline version must precede the release version.')
    if not str(build).isdigit() or not str(data.get('build', '')).isdigit() or int(build) <= int(data['build']):
        raise ValueError('Refresh verified public baseline. Release build must exceed the verified public build number.')
    subprocess.run(['git', 'merge-base', '--is-ancestor', data['source_commit'], source], cwd=repo, check=True)
    if verify_live:
        # The download endpoint refuses urllib's generic client identification.
        request = urllib.request.Request(LATEST, headers={
            'User-Agent': 'Violet-Agent-Mac-Release/1.0', 'Accept': 'application/json',
        })
        with urllib.request.urlopen(request, timeout=30) as response:
            latest = json.load(response)
        if not isinstance(latest, dict):
            raise ValueError('Invalid public Mac release manifest')
        for key in ('product', 'bundle_id', 'version', 'build', 'source_commit'):
            if str(latest.get(key)) != str(data.get(key)):
                raise ValueError(f'Public Mac release changed ({key}). Refresh the baseline receipt.')
    return {key: data[key] for key in ('version', 'build', 'source_commit', 'evidence')}


def validate_notes(data: object, *, version: str | None = None, build: str | None = None,
                   source: str | None = None, baseline: dict | None = None) -> list[str]:
    if not isinstance(data, dict):
        return ['notes must be an object']
    errors = []
    if len((json.dumps(data, indent=2) + '\n').encode('utf-8')) > 65536:
        errors.append('notes exceed runtime size limit')
    if type(data.get('schema')) is not int or data.get('schema') != 1 or data.get('product') != 'mac':
        errors.append('schema/product must be 1/mac')
    try:
        version_tuple(data.get('version'))
    except (ValueError, TypeError):
        errors.append('invalid version')
    if not isinstance(data.get('build'), str) or not data['build'].isdigit():
        errors.append('build must be a numeric string')
    if not isinstance(data.get('date'), str) or not data['date'].strip() or len(data['date']) > 40 or has_controls(data['date']) or data['date'] != data['date'].strip():
        errors.append('date must be 1..40 characters')
    if not SHA.fullmatch(str(data.get('source_commit', ''))):
        errors.append('source_commit must be a full SHA')
    prior = data.get('baseline')
    if not isinstance(prior, dict) or not SHA.fullmatch(str(prior.get('source_commit', ''))) or not prior.get('evidence'):
        errors.append('missing baseline provenance')
    for key, expected in (('version', version), ('build', build), ('source_commit', source), ('baseline', baseline)):
        if expected is not None and data.get(key) != expected:
            errors.append(f'{key} does not match release source')
    features = data.get('features')
    if not isinstance(features, list) or len(features) > 3:
        return errors + ['features must contain 0..3 items']
    seen = set()
    for item in features:
        if not isinstance(item, dict):
            errors.append('feature must be an object')
            continue
        title, line, mark = (item.get(k) for k in ('title', 'line', 'mark'))
        if not isinstance(title, str) or not 1 <= len(title.split()) <= 4 or len(title) > 60 or has_controls(title) or title != title.strip():
            errors.append('title must contain 1..4 words and at most 60 characters')
        if not isinstance(line, str) or not line.strip() or len(line) > MAX_LINE_CHARS or has_controls(line) or line != line.strip() or len(re.findall(r'[.!?](?:\s|$)', line)) != 1 or line[-1] not in '.!?':
            errors.append('line must be a single sentence of 1..75 characters')
        if not isinstance(mark, str) or mark not in MAC_MARKS:
            errors.append(f'invalid Studio mark {mark!r}')
        if isinstance(title, str) and title.lower() in seen:
            errors.append('duplicate feature')
        if isinstance(title, str):
            seen.add(title.lower())
        if 'phones' in item:
            errors.append('Mac notes must not have a phones selector')
    return errors


def has_controls(text: str) -> bool:
    return any(unicodedata.category(char) in ('Cc', 'Cf', 'Zl', 'Zp') for char in text)


def prompts(version: str, date: str, commits: str, baseline: dict, source: str) -> tuple[str, str]:
    rules = f'''Write What's new for Violet Agent for Mac {version} ({date}).
Select UP TO 3 NEW owner-visible Mac features strictly introduced since public Mac {baseline['version']} at {baseline['source_commit']} through source {source}.
Zero, one or two items are valid. Never pad with previously shipped, internal, test, phone-only or unreleased draft changes. Inspect actual shipping Mac code and exact reachable UI labels, including packaging. The checkout is the exact target source.
Prefer separate actions over multiple descriptions of the same change. Skip a self-referential announcement of the notes screen.
Use plain sentence case, title 1..4 words, line ONE complete sentence ending with a period. Aim for 50 characters. Count spaces and the period towards the hard limit of {MAX_LINE_CHARS} characters. Choose a corresponding Studio illustration mark from {', '.join(sorted(MAC_MARKS))}.
Output ONLY JSON {{"features":[{{"title":"...","line":"A short sentence.","mark":"settings"}}]}}.
Full Mac commit history in the verified range follows. Inspect files/diffs for details, do not assume commit messages prove shipped behavior.
{commits}
'''
    check = f'''Act as an adversarial second-pass fact checker. {rules}
Refute each proposed feature against the shipping source and labels and the verified public baseline. Drop anything old, unreachable, unsupported or phone-only. Do not invent replacement features. Output only the final JSON object.
Correct any validation_errors while rechecking the draft. Shorten long lines without changing the facts. Draft follows.\n'''
    return rules, check


def generate(version: str, build: str, date: str, source: str, baseline: dict,
             *, provider: str = 'auto', repo: pathlib.Path = REPO) -> dict:
    commits = git('log', '--format=%H %s%n%b', f"{baseline['source_commit']}..{source}", '--', 'companion/mac', 'companion/ios/App/Socks5Server.swift', repo=repo)
    if len(commits) > 60000:
        raise ValueError('Mac release history exceeds prompt limit. Review the verified baseline or use a reviewed override.')
    draft, check = prompts(version, date, commits, baseline, source)
    failures = []
    model = os.environ.get("VIOLET_MAC_WHATS_NEW_CODEX_MODEL")
    for selected in (['codex', 'claude'] if provider == 'auto' else [provider]):
        try:
            print(f'[mac-whats-new] Draft and independent fact check via {selected}', flush=True)
            candidate = extract_json(run_llm_cli(selected, draft, timeout=600, repo=repo, codex_model=model))
            if not isinstance(candidate, dict):
                raise ValueError('Draft must be an object')
            for attempt in range(2):
                checked = extract_json(run_llm_cli(selected, check + json.dumps(candidate), timeout=600,
                                                   repo=repo, codex_model=model))
                if not isinstance(checked, dict):
                    raise ValueError('Fact check must be an object')
                data = dict(schema=1, product='mac', version=version, build=build, date=date,
                            source_commit=source, baseline=baseline, features=checked.get('features'))
                errors = validate_notes(data, version=version, build=build, source=source, baseline=baseline)
                if not errors:
                    break
                if attempt:
                    raise ValueError('; '.join(errors))
                # Ask the fact checker to repair its own response. Do not truncate or pad it.
                print('[mac-whats-new] Rechecking invalid copy: ' + '; '.join(errors), flush=True)
                candidate = dict(checked, validation_errors=errors)
            if source_identity(repo) != source:
                raise ValueError('Source changed during generation')
            return data
        except (ValueError, RuntimeError, subprocess.SubprocessError, OSError) as exc:
            # CalledProcessError includes the entire private release prompt in its string.
            if isinstance(exc, subprocess.CalledProcessError):
                detail = next((s for s in (exc.stderr or '').splitlines() if s.startswith('ERROR:')), '')
                reason = f'exit {exc.returncode} {detail[:240]}'.strip()
            elif isinstance(exc, subprocess.TimeoutExpired):
                reason = f'timed out after {exc.timeout}s'
            else:
                reason = str(exc)
            failures.append(f'{selected}: {reason}')
            print(f'[mac-whats-new] {selected} failed. {reason}', file=sys.stderr)
    raise ValueError('No provider produced verified notes. Use a reviewed override or recover CLI access. ' + '; '.join(failures))


def read_bundle(app: pathlib.Path, *, source: str | None = None) -> dict:
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    raw = (app / 'Contents/Resources/whats-new.json').read_bytes()
    if len(raw) > 65536:
        raise ValueError('notes exceed runtime size limit')
    data = json.loads(raw)
    errors = validate_notes(data, version=str(info['CFBundleShortVersionString']), build=str(info['CFBundleVersion']), source=source)
    if errors:
        raise ValueError('; '.join(errors))
    for feature in data['features']:
        bundled = app / f"Contents/Resources/whats-new-{feature['mark']}.png"
        original = REPO / f"companion/mac/VioletAgent/WhatsNewArt/whats-new-{feature['mark']}.png"
        if not bundled.is_file() or bundled.read_bytes() != original.read_bytes():
            errors.append('missing or modified bundled Studio illustration')
    if errors:
        raise ValueError('; '.join(errors))
    return data


def prepare(app: pathlib.Path, *, baseline_path: pathlib.Path | None = None,
            override: pathlib.Path | None = None, provider: str = 'auto', verify_live: bool = True, repo: pathlib.Path = REPO) -> dict:
    source = source_identity(repo)
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    version, build = str(info['CFBundleShortVersionString']), str(info['CFBundleVersion'])
    if info.get('VioletSourceCommit') != source:
        raise ValueError('Compiled app lacks a matching release source stamp. Rebuild with build_release_app.sh or release_pipeline.py.')
    baseline_path = baseline_path or BASELINE
    baseline = load_baseline(baseline_path, version, build, source, repo=repo, verify_live=verify_live)
    cache = repo / f'build/mac-whats-new/{version}-{build}-{source}.json'
    path = override or cache
    if path.is_file():
        data = json.loads(path.read_text())
        errors = validate_notes(data, version=version, build=build, source=source, baseline=baseline)
        if errors:
            raise ValueError('Stale or invalid notes. ' + '; '.join(errors))
    elif override:
        raise ValueError(f'Reviewed override missing: {override}')
    else:
        data = generate(version, build, datetime.datetime.now().strftime('%-d %B'), source, baseline, provider=provider, repo=repo)
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps(data, indent=2) + '\n')
    resources = app / 'Contents/Resources'
    resources.mkdir(parents=True, exist_ok=True)
    (resources / 'whats-new.json').write_text(json.dumps(data, indent=2) + '\n')
    read_bundle(app, source=source)
    print(f"[mac-whats-new] Verified {version} ({build}), {len(data['features'])} owner-visible features")
    return data


def stamp_build(app: pathlib.Path, source: str, *, repo: pathlib.Path = REPO) -> None:
    if source_identity(repo) != source:
        raise ValueError('Source changed during compilation. Rebuild from a clean checkout.')
    path = app / 'Contents/Info.plist'
    info = plistlib.loads(path.read_bytes())
    info['VioletSourceCommit'] = source
    path.write_bytes(plistlib.dumps(info))


def verify_for_signing(app: pathlib.Path, source: str, *, repo: pathlib.Path = REPO) -> dict:
    if source_identity(repo) != source:
        raise ValueError('Signing source differs from compiled source')
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if info.get('VioletSourceCommit') != source:
        raise ValueError('Missing or stale compilation source stamp')
    notes = read_bundle(app, source=source)
    receipt_path = os.environ.get('VIOLET_MAC_WHATS_NEW_BASELINE')
    baseline = load_baseline(pathlib.Path(receipt_path) if receipt_path else BASELINE,
                             notes['version'], notes['build'], source, repo=repo,
                             verify_live=not bool(receipt_path))
    if notes['baseline'] != baseline:
        raise ValueError('Public baseline changed since notes were prepared')
    return notes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['prepare', 'validate', 'source', 'stamp-build'])
    parser.add_argument('--app', type=pathlib.Path)
    parser.add_argument('--source-commit')
    parser.add_argument('--baseline', type=pathlib.Path)
    parser.add_argument('--notes', type=pathlib.Path)
    parser.add_argument('--provider', choices=['auto', 'codex', 'claude'], default='auto')
    args = parser.parse_args()
    if args.command != "source" and args.app is None:
        parser.error("--app is required for this command")
    if args.command == "stamp-build" and not args.source_commit:
        parser.error("--source-commit is required for stamp-build")
    try:
        if args.command == 'source':
            print(source_identity())
        elif args.command == 'stamp-build':
            stamp_build(args.app, args.source_commit)
        elif args.command == 'prepare':
            prepare(args.app, baseline_path=args.baseline, override=args.notes, provider=args.provider, verify_live=args.baseline is None)
        else:
            read_bundle(args.app)
        return 0
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        print(f'ERROR: Mac release notes preparation failed. {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
