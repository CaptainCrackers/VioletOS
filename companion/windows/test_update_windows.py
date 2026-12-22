import hashlib
import io
import json
from pathlib import Path
import tempfile
import sys
import unittest
from unittest.mock import patch
from zipfile import ZipFile

import update_windows as updater


def release(tag, digest, size):
    return {"tag_name": tag, "draft": False, "prerelease": False, "assets": [{
        "name": updater.ASSET, "digest": f"sha256:{digest}", "size": size,
        "browser_download_url": f"https://github.com/{updater.REPOSITORY}/releases/download/{tag}/{updater.ASSET}",
    }]}


def manifest(version):
    return json.dumps({"schema": 1, "repository": updater.REPOSITORY, "version": version})


class UpdateTests(unittest.TestCase):
    def test_newest_stable_matching_release(self):
        older = release("windows-v1.2.0", "a" * 64, 123)
        newest = release("windows-v1.10.0", "b" * 64, 123)
        unsigned = release("windows-v1.11.0", "", 123)
        preview = release("windows-v2.0.0", "c" * 64, 123)
        preview["prerelease"] = True
        self.assertEqual(updater.choose_release([older, newest, unsigned, preview], "1.1.0")[1], "1.10.0")
        self.assertIsNone(updater.choose_release([older], "1.2.0"))

    def test_download_checks_content_digest_and_length(self):
        class Response(io.BytesIO):
            def geturl(self):
                return "https://release-assets.githubusercontent.com/asset"

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data = b"release zip"
            expected = hashlib.sha256(data).hexdigest()
            with patch.object(updater, "urlopen", return_value=Response(data)):
                updater.download("https://github.com/example", expected, len(data), root / "good.zip")
            self.assertEqual((root / "good.zip").read_bytes(), data)
            with patch.object(updater, "urlopen", return_value=Response(data)):
                with self.assertRaisesRegex(ValueError, "checksum"):
                    updater.download("https://github.com/example", "0" * 64, len(data), root / "bad.zip")

    def test_rejects_path_traversal_and_case_collisions(self):
        for names in (["../escape.exe"], ["folder/File", "folder/file"], ["folder/CON"], ["C:/escape.exe"]):
            with self.subTest(names=names), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                archive = root / "test.zip"
                with ZipFile(archive, "w") as package:
                    for name in names:
                        package.writestr(name, "bad")
                with self.assertRaises(ValueError):
                    updater.extract_archive(archive, root / "stage")
                self.assertFalse((root / "stage").exists())

    def test_verified_stage_and_rollback_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / updater.MANIFEST).write_text(manifest("1.0.0"))
            (root / updater.EXECUTABLE).parent.mkdir(parents=True)
            (root / updater.EXECUTABLE).write_bytes(b"old")
            archive = root / "test.zip"
            with ZipFile(archive, "w") as package:
                package.writestr(updater.MANIFEST, manifest("1.1.0"))
                package.writestr(updater.EXECUTABLE.as_posix(), "new")
            data = archive.read_bytes()
            selected = updater.choose_release([release("windows-v1.1.0", hashlib.sha256(data).hexdigest(), len(data))], "1.0.0")
            with patch.object(updater, "download", side_effect=lambda url, digest, size, dest: dest.write_bytes(data)):
                updated = updater.stage_update(root, selected)
            self.assertEqual(updater.latest_installed(root), updated)
            self.assertEqual((root / updater.EXECUTABLE).read_bytes(), b"old")
            (updated / ".launch-failed").touch()
            self.assertEqual(updater.latest_installed(root), root)

    def test_setup_launchers_use_latest_healthy_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / updater.EXECUTABLE
            base.parent.mkdir(parents=True)
            base.write_bytes(b"old")
            (root / updater.MANIFEST).write_text(manifest("1.0.0"))
            new = root / ".violet-versions/1.1.0"
            exe = new / updater.EXECUTABLE
            exe.parent.mkdir(parents=True)
            exe.write_bytes(b"new")
            (new / updater.MANIFEST).write_text(manifest("1.1.0"))
            directory = new / "companion/windows"
            with patch.object(updater.subprocess, "run") as run:
                run.return_value.returncode = 0
                for component in ("emulator", "voice", "native"):
                    self.assertEqual(updater.setup(root, component), 0)
                    arguments = [str(directory / "prepare_native.py")] if component == "native" else [str(directory / "setup_portable.py"), f"--{component}"]
                    run.assert_called_with([sys.executable, "-B", *arguments], cwd=directory)
            (new / ".launch-failed").touch()
            with patch.object(updater.subprocess, "run") as run:
                updater.setup(root, "voice")
                directory = root / "companion/windows"
                run.assert_called_with([sys.executable, "-B", str(directory / "setup_portable.py"), "--voice"], cwd=directory)

    def test_rejects_manifest_mismatch_before_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "test.zip"
            with ZipFile(archive, "w") as package:
                package.writestr(updater.MANIFEST, manifest("1.0.0"))
                package.writestr(updater.EXECUTABLE.as_posix(), "wrong")
            data = archive.read_bytes()
            selected = updater.choose_release([release("windows-v1.1.0", hashlib.sha256(data).hexdigest(), len(data))], "1.0.0")
            with patch.object(updater, "download", side_effect=lambda url, digest, size, dest: dest.write_bytes(data)):
                with self.assertRaisesRegex(ValueError, "version differ"):
                    updater.stage_update(root, selected)
            self.assertFalse((root / ".violet-versions/1.1.0").exists())


if __name__ == "__main__":
    unittest.main()
