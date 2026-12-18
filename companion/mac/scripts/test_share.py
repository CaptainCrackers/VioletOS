"""share_app with a fake gh and git (no network, no GitHub):
    python3 companion/mac/scripts/test_share.py"""
import io
import json
import os
import tarfile
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from scripts.share import share_app  # noqa: E402


class FakeGitHub:
    """Answers gh as a signed-in account `owner`; runs git for real except push."""

    def __init__(self, signed_in=True, existing=()):
        self.signed_in, self.repos, self.calls = signed_in, set(existing), []
        self.contents = {}
        self.pushed = {}  # repo -> files at the root of what was pushed

    def __call__(self, args, cwd=None, env=None, **kw):
        self.calls.append(args)
        ok = SimpleNamespace(returncode=0, stdout="", stderr="")
        tool = os.path.basename(args[0])
        if tool == "gh":
            sub = args[1:3]
            if sub[0] == "auth":
                return ok if self.signed_in else SimpleNamespace(returncode=1, stdout="", stderr="not logged in")
            if sub[0] == "api":
                if not self.signed_in:
                    return SimpleNamespace(returncode=4, stdout="", stderr="not logged in")
                return SimpleNamespace(returncode=0, stdout="owner\n", stderr="")
            if sub == ["repo", "view"]:
                return SimpleNamespace(returncode=0, stdout="violetos\n", stderr="") if args[3] in self.repos else SimpleNamespace(returncode=1, stdout="", stderr="not found")
            if sub == ["repo", "clone"]:
                dst = Path(args[4])
                subprocess.run(["git", "init", "-q", "-b", "main", str(dst)], check=True)
                (dst / "old.py").write_text("gone")
                (dst / ".violet-published-files.json").write_text('["old.py"]')
                (dst / "LICENSE").write_text("retain")
                return ok
            if sub == ["repo", "create"]:
                src = Path(args[args.index("--source") + 1])
                self.contents = {str(p.relative_to(src)): p.read_bytes() for p in src.rglob("*")
                                 if ".git" not in p.parts and p.is_file()}
                self.repos.add(args[3])
                self.pushed[args[3]] = sorted(p.name for p in src.iterdir() if not p.name.startswith("."))
                return ok
            if sub == ["repo", "edit"]:
                return ok
            raise AssertionError(f"unexpected gh {args}")
        if args[0] == "git" and "push" in args:
            # the push signs in with gh, never with a credential of git's own
            assert args[1:4] == ["-c", "credential.helper=", "-c"] and args[5] == "push", args
            assert args[4].startswith("credential.helper=!") and args[4].endswith("gh auth git-credential"), args
            self.pushed["owner/" + Path(cwd).name] = sorted(p.name for p in Path(cwd).iterdir() if not p.name.startswith("."))
            return ok
        return subprocess.run(args, cwd=cwd, env=env, **kw)


class ShareTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self.tmp.name)
        app = self.ws / "python" / "wifispeed"
        (app / "__pycache__").mkdir(parents=True)
        (app / "main.py").write_text("print('hi')\n")
        (app / "app.txt").write_text("Wi-Fi Speed\n")
        (app / "manifest.txt").write_text("caps: net\n")
        (app / ".DS_Store").write_text("x")
        (app / "__pycache__" / "main.pyc").write_text("x")
        (self.ws / "apps" / "stopwatch").mkdir(parents=True)

    def tearDown(self):
        self.tmp.cleanup()

    def test_creates_public_repo_with_store_topic(self):
        gh = FakeGitHub()
        r = share_app(self.ws, "wifispeed", run=gh, gh="/opt/homebrew/bin/gh")
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["url"], "https://github.com/owner/wifispeed")
        self.assertEqual(gh.pushed["owner/wifispeed"], ["app.txt", "main.py", "manifest.txt"])
        create = next(c for c in gh.calls if c[1:3] == ["repo", "create"])
        self.assertIn("--public", create)
        self.assertIn("Wi-Fi Speed, a Python app for VioletOS", create)
        self.assertIn(["/opt/homebrew/bin/gh", "repo", "edit", "owner/wifispeed", "--add-topic", "violetos"], gh.calls)

    def test_phones_publish_separate_repositories_under_the_same_account(self):
        gh = FakeGitHub()
        for namespace in ("123456789abc", "fedcba987654"):
            result = share_app(self.ws, "wifispeed", run=gh, gh="gh", namespace=namespace)
            self.assertTrue(result["ok"], result)
            self.assertEqual(result["repository"], "owner/wifispeed-" + namespace)
        self.assertEqual(len(gh.repos), 2)

    def test_sharing_again_pushes_current_code(self):
        gh = FakeGitHub(existing={"owner/wifispeed"})
        r = share_app(self.ws, "wifispeed", run=gh, gh="/opt/homebrew/bin/gh")
        self.assertTrue(r["ok"] and r["updated"] and not r["unchanged"], r)
        self.assertEqual(gh.pushed["owner/wifispeed"], ["LICENSE", "app.txt", "main.py", "manifest.txt"])
        self.assertFalse(any(c[1:3] == ["repo", "create"] for c in gh.calls))

    def test_phone_authorized_backend_preserves_url_and_exports_backend_url_txt(self):
        url = "https://a" + "f" * 40 + ".apps.chariots.sh"
        app = self.ws / "python/wifispeed/main.py"
        app.write_text(f'url = "{url}/items"\n')
        server = self.ws / "servers/wifispeed"
        server.mkdir(parents=True)
        (server / "worker.mjs").write_text("export default {}")
        (server / "deployment.json").write_text(json.dumps({"url": url, "revision": 3}))
        gh = FakeGitHub()
        published = share_app(self.ws, "wifispeed", run=gh, gh="gh", namespace="def012345678")
        self.assertTrue(published["ok"], published)
        self.assertEqual(gh.contents["server/worker.mjs"], b"export default {}")
        self.assertNotIn("server/deployment.json", gh.contents)
        self.assertEqual(gh.contents["backend_url.txt"].decode().strip(), url)
        self.assertIn(f"{url}/items".encode(), gh.contents["main.py"])
        self.assertIn("do not redeploy".encode(), gh.contents["README.md"].lower())

    def test_full_stack_exports_both_languages_with_backend_url_and_no_stripping(self):
        url = "https://agent-" + "f" * 32 + ".apps.chariots.sh"
        for language, name in [("Rust", "stopwatch"), ("Python", "wifispeed")]:
            with self.subTest(language=language):
                server = self.ws / "servers" / name
                (server / "src").mkdir(parents=True)
                (server / "Cargo.toml").write_text('[package]\nname="server"')
                (server / "src/main.rs").write_text("fn main() {}")
                (server / ".env").write_text("private")
                (server / "target").mkdir()
                (server / "target/debug").write_text("private")
                app = self.ws / ("apps" if language == "Rust" else "python") / name
                if language == "Rust":
                    (app / "Cargo.toml").touch()
                    (app / "src").mkdir()
                    entry = "src/main.rs"
                    code = f'const BASE: &str = "{url}";'
                else:
                    entry = "main.py"
                    code = f'base = "{url}"'
                (app / entry).write_text(code)
                gh = FakeGitHub()
                result = share_app(self.ws, name, run=gh, gh="/x/gh")
                self.assertTrue(result["ok"], result)
                self.assertEqual(gh.contents["server/src/main.rs"], b"fn main() {}")
                self.assertIn("server/Cargo.toml", gh.contents)
                self.assertIn("README.md", gh.contents)
                self.assertNotIn("server/.env", gh.contents)
                self.assertNotIn("server/target/debug", gh.contents)
                self.assertEqual(gh.contents["backend_url.txt"].decode().strip(), url)
                self.assertIn(url.encode(), gh.contents[entry])
                self.assertEqual((app / entry).read_text(), code)

    def test_full_stack_requires_backend_url_in_shared_repo(self):
        server = self.ws / "servers/wifispeed"
        server.mkdir(parents=True)
        (server / "worker.mjs").write_text("export default {}")
        (self.ws / "python/wifispeed/main.py").write_text('base = "@VIOLET_APP_BASE_URL@"\n')
        result = share_app(self.ws, "wifispeed", run=FakeGitHub(), gh="gh")
        self.assertFalse(result["ok"])
        self.assertIn("backend_url.txt", result["reason"])

    def test_import_preserves_full_stack_source_and_refuses_links(self):
        from scripts.github_source import unpack
        archive = self.ws / "app.tar.gz"
        source = {"main.py": b"print('OK')", "manifest.txt": b"caps: net",
                  "server/Cargo.toml": b"[package]", "server/src/main.rs": b"fn main() {}"}
        with tarfile.open(archive, "w:gz") as tar:
            for path, data in source.items():
                member = tarfile.TarInfo("repo-sha/" + path)
                member.size = len(data)
                tar.addfile(member, io.BytesIO(data))
        dest = self.ws / "imported"
        unpack(archive, dest)
        self.assertEqual({str(p.relative_to(dest)): p.read_bytes() for p in dest.rglob("*") if p.is_file()}, source)
        with tarfile.open(archive, "w:gz") as tar:
            member = tarfile.TarInfo("repo-sha/server")
            member.type = tarfile.SYMTYPE
            member.linkname = "/tmp"
            tar.addfile(member)
        with self.assertRaisesRegex(ValueError, "regular source"):
            unpack(archive, self.ws / "other")

    def test_the_apps_entry_refuses_without_the_owners_confirmation(self):
        from scripts import share
        out = io.StringIO()
        with patch("scripts.share.share_app") as publish, patch("sys.stdout", out):
            code = share.main(["--workspace", str(self.ws), "--name", "wifispeed"])
        publish.assert_not_called()
        self.assertEqual(code, 2)
        self.assertEqual(json.loads(out.getvalue()), {"ok": False, "reason": share.CONFIRMATION})

    def test_the_apps_entry_shares_once_confirmed_and_prints_one_json_line(self):
        from scripts import share
        answer = {"ok": True, "repository": "owner/wifispeed-aabbcc001122", "url": "https://github.com/owner/wifispeed-aabbcc001122"}
        out = io.StringIO()
        with patch("scripts.share.share_app", return_value=answer) as publish, patch("sys.stdout", out):
            code = share.main(["--workspace", str(self.ws), "--name", "wifispeed", "--namespace", "aabbcc001122", "--owner-confirmed"])
        publish.assert_called_once_with(str(self.ws), "wifispeed", "", namespace="aabbcc001122")
        self.assertEqual((code, json.loads(out.getvalue())), (0, answer))
        self.assertEqual(out.getvalue().count("\n"), 1)
        out = io.StringIO()
        with patch("scripts.share.share_app", return_value={"ok": False, "reason": "no"}), patch("sys.stdout", out):
            self.assertEqual(share.main(["--workspace", str(self.ws), "--name", "wifispeed", "--owner-confirmed"]), 1)
        self.assertEqual(json.loads(out.getvalue())["reason"], "no")

    def test_refusals(self):
        def reason(name, **kw):
            return share_app(self.ws, name, **{"run": FakeGitHub(), "gh": "/x/gh", **kw})["reason"]
        self.assertIn("Rust app", reason("stopwatch"))
        self.assertIn("no app named", reason("nothere"))
        self.assertIn("not an app name", reason("../etc"))
        self.assertIn("isn't connected", reason("wifispeed", run=FakeGitHub(signed_in=False)))
        r = share_app(self.ws, "wifispeed", run=FakeGitHub(), gh=None)
        if not r["ok"]:  # this Mac may have a real gh, found on PATH; only a missing one is checked here
            self.assertIn("isn't installed", r["reason"])


class PolicyTest(unittest.TestCase):
    def test_next_conversation_receives_effective_preview(self):
        voice_root = Path(__file__).resolve().parents[1] / "voice"
        sys.path.insert(0, str(voice_root))
        from violet_voice.conductor import VioletConductor
        from violet_voice.bus import Bus
        from violet_voice.transcripts import Transcripts
        from violet_voice import instructions
        opened = []

        def request(action, name, **params):
            if action == "open":
                opened.append(params)
                return {"threadId": str(len(opened)), "model": params["model"]}

        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, VIOLET_VOICE_CONFIG_DIR=tmp):
            store = Transcripts(tmp)
            self.addCleanup(store.db.close)
            conductor = VioletConductor(None, Bus(), None, store, client_factory=lambda _: SimpleNamespace(request=request, close=lambda: None))
            original = conductor.instruction_settings()
            conductor.start()
            try:
                self.assertIn("share_app", original["tools"])
                self.assertNotIn("phone_task", original["tools"])
                self.assertEqual(opened[-1]["instructions"], original["effective"])
                self.assertEqual(sorted(tool["name"] for tool in opened[-1]["tools"]), original["tools"])
                editor = Path(instructions.__file__)
                def edit(payload):
                    p = subprocess.run([sys.executable, "-I", str(editor), tmp, conductor.identity.name],
                                       input=json.dumps(payload), capture_output=True, text=True, check=True)
                    return json.loads(p.stdout)
                self.assertEqual(edit({})["sections"], original["sections"])
                self.assertEqual(conductor.local_system(), original["local"])
                for field, phrase in (("style", "Speak in rhyming couplets."),
                                      ("followUp", "Ask one follow-up at a time."),
                                      ("workflow", "Keep the owner informed.")):
                    with self.subTest(field=field):
                        fields = {**original["sections"], field: phrase}
                        saved = edit({"save": fields})
                        self.assertEqual(saved["sections"], fields)
                        self.assertEqual(json.loads(conductor.instruction_file.read_text()), {field: phrase})
                        changes = conductor.instruction_settings()
                        self.assertEqual(changes["sections"], fields)
                        self.assertEqual(original["runtime"], changes["runtime"])
                        self.assertEqual(conductor._policy(), opened[-1]["instructions"])
                        conductor.reset()
                        self.assertEqual(opened[-1]["instructions"], changes["effective"])
                        self.assertIn(phrase, changes["effective"])
                        self.assertNotIn(original["sections"][field], changes["effective"])
                        self.assertEqual(conductor.local_system(), saved["local"])
                        self.assertEqual(phrase in conductor.local_system(), field != "workflow")
                        self.assertIn("Never send messages, pay, publish,", conductor._policy())
                edit({"save": None})
                self.assertFalse(conductor.instruction_file.exists())
                conductor.reset()
                self.assertEqual(opened[-1]["instructions"], original["effective"])
            finally:
                conductor.stop()

    def test_publish_exception_matches_conductor_policy(self):
        """conductor.py amends the line of codex_conductor's policy that forbids publishing."""
        voice = Path(__file__).resolve().parents[1] / "voice" / "violet_voice"
        ours = (voice / "conductor.py").read_text()
        base = (voice / "codex_conductor.py").read_text()
        marker = ours.split('NO_PUBLISH = "', 1)[1].split('"', 1)[0]
        self.assertIn(marker, base)
        self.assertIn('"name": "share_app"', ours)


if __name__ == "__main__":
    unittest.main()
