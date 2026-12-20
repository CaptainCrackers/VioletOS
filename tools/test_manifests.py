"""App manifests as the image build packs them (tools/build_initfs.py) and the
Agent's build wraps them (tools/agent_build.py), for runtime/open/policy.rs.
Part of `make test-unit` (well under a second)."""
import os
import struct
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import build_initfs  # noqa: E402
import agent_build  # noqa: E402


def folder(base, name, manifest=None):
    d = Path(base) / name
    d.mkdir()
    if manifest is not None:
        (d / "manifest.txt").write_text(manifest)
    return d


class Manifests(unittest.TestCase):
    def test_python_https_preserves_consent_status_and_errors(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("violet", ROOT / "apps/lib/python/violet.py")
        violet = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(violet)
        native = Mock()
        url = "https://example.test/feed"
        with patch.dict(sys.modules, _violet_https=native), patch.object(violet, "ask") as consent:
            consent.return_value = False
            with self.assertRaises(PermissionError):
                violet.https_request("GET", url)
            native.request.assert_not_called()
            consent.assert_called_once_with("net")
            consent.return_value = True
            native.request.return_value = (409, b"already present")
            self.assertEqual(violet.https_request("POST", url, b"123", "text/plain"), (409, b"already present"))
            native.request.assert_called_once_with("POST", url, "text/plain", b"123")
            native.request.side_effect = OSError("certificate expired")
            with self.assertRaisesRegex(OSError, "certificate expired"):
                violet.https_request("GET", url)

    def test_checked_in_manifests_pass(self):
        # Every manifest in the tree packs, for the image and the test images.
        for top in ["apps/open", "apps/shield-demo", "targets/qemu/open-test-apps", "targets/qemu/memory-test-apps"]:
            apps = [a for a in (ROOT / top).iterdir() if a.is_dir()]
            text = build_initfs.pack_manifests(apps)
            for a in apps:
                self.assertEqual(f"@{a.name}\n" in text, (a / "manifest.txt").exists(), a)
        text = build_initfs.pack_manifests([a for a in (ROOT / "apps/open").iterdir() if a.is_dir()])
        self.assertIn("@settings\ncaps: net wifi-admin system audio-out bluetooth biometrics\ndata: networks relay certificates\n", text)
        self.assertIn("@home\ncaps: net system\n", text)

    def test_phone_workspaces_clone_the_warm_template_without_copying_another_phone(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            template = root / "build/template"
            (template / "target").mkdir(parents=True)
            (template / "target/warm").write_bytes(b"cached")
            relative_sdk = os.path.relpath(ROOT / "apps/lib/violet", template)
            (template / "Cargo.toml").write_text(f'violet = {{ path = "{relative_sdk}" }}')
            legacy = root / "legacy"
            (legacy / "apps/private").mkdir(parents=True)
            (legacy / "apps/private/app.txt").write_text("Owner only")
            one = root / "phones/a/workspace"
            two = root / "phones/b/workspace"
            agent_build.clone_workspace(template, one, legacy=legacy)
            agent_build.clone_workspace(template, two)
            self.assertEqual((one / "apps/private/app.txt").read_text(), "Owner only")
            self.assertFalse((two / "apps/private").exists())
            self.assertIn(str(ROOT / "apps/lib/violet"), (two / "Cargo.toml").read_text())
            (one / "target/warm").write_bytes(b"modified")
            self.assertEqual((two / "target/warm").read_bytes(), b"cached")
            self.assertEqual((template / "target/warm").read_bytes(), b"cached")
            agent_build.clone_workspace(template, one)
            self.assertEqual((one / "target/warm").read_bytes(), b"modified")

    def test_trusted_registry_lock_preserves_existing_and_seeds_offline_versions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "apps").mkdir()
            work = root / "work"
            work.mkdir()
            (root / "apps/Cargo.lock").write_text('version = 4\n[[package]]\nname = "serde"\nversion = "1.0.229"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\nchecksum = "trusted"\n')
            (work / "Cargo.lock").write_text('version = 4\n[[package]]\nname = "existing"\nversion = "1.0.0"\n')
            with patch.object(agent_build, "ROOT", root):
                agent_build.seed_trusted_registry_lock(work)
                once = (work / "Cargo.lock").read_text()
                agent_build.seed_trusted_registry_lock(work)
            self.assertIn('name = "existing"', once)
            self.assertIn('name = "serde"', once)
            self.assertEqual((work / "Cargo.lock").read_text(), once)

    def test_c_entry_dispatch_never_runs_repository_build_script(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            app = work / "apps/cdemo"
            app.mkdir(parents=True)
            (app / "phone.c").write_text("int main(void) { return 0; }")
            marker = work / "ran-hook"
            (app / "build.py").write_text("open(" + repr(str(marker)) + ", 'w').write('bad')")
            with patch.object(agent_build, "build_c_app", return_value=0) as build:
                self.assertEqual(agent_build.build(work, "cdemo"), 0)
                build.assert_called_once_with(work, "cdemo")
            self.assertFalse(marker.exists())
            (app / "Cargo.toml").touch()
            with self.assertRaisesRegex(SystemExit, "one entry point"):
                agent_build.build(work, "cdemo")

    def test_c_entry_rejects_symlinked_sources_before_toolchain(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            app = work / "apps/cdemo"
            app.mkdir(parents=True)
            (app / "phone.c").symlink_to(work / "outside.c")
            with patch.object(agent_build.build_initfs, "arch_of", return_value="aarch64"):
                with self.assertRaisesRegex(SystemExit, "regular files"):
                    agent_build.build_c_app(work, "cdemo")

    def test_agent_build_rejects_misnamed_capabilities_before_compiling(self):
        for language, entry, manifest in [("apps", "Cargo.toml", "manifest.yaml"), ("python", "main.py", "manifest.yml")]:
            with self.subTest(language=language), tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp)
                app = work / language / "store"
                app.mkdir(parents=True)
                (app / entry).touch()
                (app / manifest).write_text("caps: net\n")
                with self.assertRaisesRegex(SystemExit, "manifest.txt"):
                    agent_build.build(work, "store")

    def test_python_app_base_url_is_injected_only_in_install_artifact(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            app = work / "python" / "feed"
            app.mkdir(parents=True)
            source = 'base = "@VIOLET_APP_BASE_URL@"\nassert base.startswith("https://")\n'
            (app / "main.py").write_text(source)
            (app / "manifest.txt").write_text("caps: net")
            url = "https://example.test/alice/feed"
            with patch.dict(os.environ, VIOLET_APP_BASE_URL=url), patch.object(agent_build, "HOST_PYTHON", sys.executable):
                self.assertEqual(agent_build.build(work, "feed"), 0)
            binary = (work / "target/python/feed").read_bytes()
            self.assertIn(url.encode(), binary)
            self.assertTrue(binary.endswith(b"VMF1"))
            self.assertEqual((app / "main.py").read_text(), source)
            with patch.dict(os.environ, VIOLET_APP_BASE_URL="http://example.test"):
                with self.assertRaisesRegex(SystemExit, "HTTPS"):
                    agent_build.build(work, "feed")

    def test_python_app_auto_resolves_backend_url_and_guards_mistakes(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            app = work / "python" / "feed"
            app.mkdir(parents=True)
            source = 'base = "@VIOLET_APP_BASE_URL@"\nassert base.startswith("https://")\n'
            (app / "main.py").write_text(source)
            (app / "manifest.txt").write_text("caps: net\n")
            deployed = "https://a" + "f" * 40 + ".apps.chariots.sh"
            server = work / "servers" / "feed"
            server.mkdir(parents=True)
            (server / "deployment.json").write_text('{"url": "' + deployed + '", "revision": 2}\n')
            with patch.dict(os.environ, {}, clear=False), patch.object(agent_build, "HOST_PYTHON", sys.executable):
                os.environ.pop("VIOLET_APP_BASE_URL", None)
                self.assertEqual(agent_build.build(work, "feed"), 0)
            self.assertIn(deployed.encode(), (work / "target/python/feed").read_bytes())

            shared = "https://a" + "e" * 40 + ".apps.chariots.sh"
            (app / "backend_url.txt").write_text(shared + "\n")
            with patch.object(agent_build, "HOST_PYTHON", sys.executable):
                self.assertEqual(agent_build.build(work, "feed"), 0)
            self.assertIn(shared.encode(), (work / "target/python/feed").read_bytes())

            (app / "main.py").write_text('import os\nbase = os.environ.get("VIOLET_APP_BASE_URL", "")\n')
            with self.assertRaisesRegex(SystemExit, "os.environ"):
                agent_build.build(work, "feed")

            (app / "main.py").write_text(source)
            rust = work / "apps" / "feed"
            rust.mkdir(parents=True)
            (rust / "Cargo.toml").write_text('[package]\nname = "feed"\n')
            with self.assertRaisesRegex(SystemExit, "keep only one language"):
                agent_build.build(work, "feed")

    def test_pack_format(self):
        with tempfile.TemporaryDirectory() as t:
            apps = [folder(t, "b", "caps: net, mic # the microphone\n\n# nothing\n"), folder(t, "a", "caps:\n"), folder(t, "c")]
            self.assertEqual(build_initfs.pack_manifests(apps), "@a\ncaps: \n@b\ncaps: net mic\n")
        # serve: (runtime/open/loopback.rs serve_words) is packed as written,
        # in the form tests/integration's World hands manifest.rs.
        with tempfile.TemporaryDirectory() as t:
            apps = [folder(t, "srv", "caps: net\nserve: apps, lan # loopback and the wildcard\n")]
            self.assertEqual(build_initfs.pack_manifests(apps), "@srv\ncaps: net\nserve: apps lan\n")
        self.assertEqual(build_initfs.read_manifest("serve: lan", "x"), ["serve: lan"])
        for text in ["serve: world", "serve: apps internet", "serves: lan"]:
            with self.assertRaises(SystemExit, msg=text):
                build_initfs.read_manifest(text, "x")

    def test_mistakes_fail_the_build(self):
        bad = ["caps: network", "cap: net", "net", "data: ../agent", "data: .grants", "data: a/b", "data: other", "data: other.keys"]
        for text in bad:
            with self.assertRaises(SystemExit, msg=text):
                build_initfs.read_manifest(text, "x", {"other"})
        self.assertEqual(build_initfs.read_manifest("data: networks relay.saved", "x", {"other"}), ["data: networks relay.saved"])
        # Reserved /tmp names start with '.' (runtime/open/policy.rs path_rule).
        self.assertEqual(build_initfs.read_manifest("tmp: .ota-chunk, .locomo", "x"), ["tmp: .ota-chunk .locomo"])
        for text in ["tmp: plain", "tmp: ./x", "tmp: .a/b", "tmp: ."]:
            with self.assertRaises(SystemExit, msg=text):
                build_initfs.read_manifest(text, "x")
        # why: is kept as written, its commas too (Studio's prompt prints it: sysui.rs manifest_why)
        self.assertEqual(build_initfs.read_manifest("why: Type these figures on it,  then press Enter. # a note", "x"),
                         ["why: Type these figures on it, then press Enter."])
        for text in ["why:", "why: Café au lait", "why: " + "a" * 97]:
            with self.assertRaises(SystemExit, msg=text):
                build_initfs.read_manifest(text, "x")
        text = build_initfs.pack_manifests([a for a in (ROOT / "apps/open").iterdir() if a.is_dir()])
        self.assertIn("@compass\ncaps: location\ndata: lastbook-map.vmap\ntmp: .faceplate-target .faceplate-open\nwhy: It shows the way to water and to places near you.\n", text)

    def test_reserved_tmp_names_are_declared_by_both_ends(self):
        text = build_initfs.pack_manifests([a for a in (ROOT / "apps/open").iterdir() if a.is_dir()])
        self.assertIn("@settings\ncaps: net wifi-admin system audio-out bluetooth biometrics\ndata: networks relay certificates\ntmp: .ota-chunk .faceplate-ask .faceplate-open\n", text)
        def tmp_names(app):
            section = text.split(f"@{app}\n", 1)[1].split("@", 1)[0]
            return {name for line in section.splitlines() if line.startswith("tmp:") for name in line[4:].split()}
        for app in ("agent", "music"):
            self.assertIn(".locomo", tmp_names(app), app)
        for app in ("agent", "home", "music", "store"):
            self.assertIn(".faceplate-ask", tmp_names(app), app)
        # The two ends of the Locomo exchange (the music app's is in sync.rs since d774b54).
        for app, file in (("agent", "locomo.rs"), ("music", "sync.rs")):
            src = (ROOT / f"apps/open/{app}/src/{file}").read_text()
            self.assertNotIn('"/tmp/locomo', src)
            self.assertIn('"/tmp/.locomo.', src)

    def test_envelope(self):
        blob = build_initfs.envelope("caps: net camera # scans codes\n", b"#!/bin/python3\n")
        self.assertTrue(blob.startswith(b"#!/bin/python3\n") and blob.endswith(b"VMF1"))
        n = struct.unpack("<H", blob[-6:-4])[0]
        self.assertEqual(blob[-6 - n:-6], b"caps: net camera\n")
        self.assertEqual(blob[:-6 - n], b"#!/bin/python3\n")
        with self.assertRaises(SystemExit):
            build_initfs.envelope("caps: root", b"")


if __name__ == "__main__":
    unittest.main()
