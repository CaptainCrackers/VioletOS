#!/usr/bin/env python3
"""Tests for tools/owner_os.py, with a stand-in for the board's build.py in a checkout
of its own: nothing here builds VioletOS or reads a real build directory."""
import contextlib
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS))
import ota_bundle  # noqa: E402
import owner_os  # noqa: E402
import sign  # noqa: E402

REPO = TOOLS.parent
FIXTURE = REPO / "companion/mac/Tests/owner_os_manifest.json"

# What the real build.py leaves behind, and what it says on the way.
BUILD = '''
import gzip, json, os, struct, subprocess, sys, time
from pathlib import Path
REPO = Path(__file__).resolve().parents[2]
def firmware_cache():
    return Path(os.environ.get("FAKE_CACHE", REPO / "build/moto-fogona"))
if __name__ == "__main__":
    out = Path(sys.argv[sys.argv.index("--out") + 1])
    (out / "seen.json").write_text(json.dumps({"args": sys.argv[1:], "env": dict(os.environ)}))
    print("[1/2] Building C object", flush=True)
    print("[2/2] Linking kernel.elf", flush=True)
    print("warning: unused", file=sys.stderr, flush=True)
    if os.environ.get("FAKE") == "fail":
        sys.exit("the linker had no room")
    if os.environ.get("FAKE") == "hang":
        sleeper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        (out / "sleeper").write_text(str(sleeper.pid))
        time.sleep(60)
    if os.environ.get("FAKE") == "edit":
        (REPO / "new-file").write_text("typed during the build")
    print("fogona root.bin: 1 bytes", flush=True)
    version = int(os.environ["FAKE_VERSION"] if "FAKE_VERSION" in os.environ else os.environ["VIOLET_SYSTEM_VERSION"])
    kernel = bytearray(4096)
    kernel[0x38:0x3c] = b"ARM\\x64"
    kernel[64:104] = b"FGIMAGE1" + bytes([7] * 32)
    kernel[256:276] = b"VIOLETSYSVER" + struct.pack("<2I", version, version ^ 0xffffffff)
    head = bytearray(4096)
    head[:8] = b"ANDROID!"
    struct.pack_into("<I", head, 8, len(kernel))
    struct.pack_into("<I", head, 20, 1584)
    struct.pack_into("<I", head, 40, 4)
    apps = [a for a in ("home", "agent", "settings") if a != os.environ.get("FAKE_WITHOUT")]
    cpio = gzip.compress(b"".join(b"070701 apps/%s\\0" % a.encode() for a in apps))
    (out / "initfs.cpio").write_bytes(b"VGZ1" + struct.pack("<I", len(cpio)) + cpio)
    print("open apps image: 3 files, 1 bytes -> x", flush=True)
    (out / "package-keys.json").write_text(json.dumps({"target": "FOGO", "release": False, "keys":
        json.loads(os.environ.get("FAKE_KEYS") or (REPO / "keys.json").read_text())}))
    (out / "boot.img").write_bytes(bytes(head) + bytes(kernel))
    print("fogona: built x", flush=True)
'''


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


class OwnerBuild(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="owner-os-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / "checkout"
        self.out = Path(tmp.name).resolve() / "out"
        board = self.root / "targets/moto-g-play-2024"
        board.mkdir(parents=True)
        (board / "build.py").write_text(BUILD)
        (self.root / "image/keys").mkdir(parents=True)
        shutil.copy(REPO / "image/keys/release-root.pub.pem", self.root / "image/keys")
        self.release = sign.public_point(REPO / "image/keys/release-root.pub.pem").hex()
        (self.root / "keys.json").write_text(json.dumps({"1": self.release, "2": self.release}))
        self.cache = self.root / "build/moto-fogona"
        (self.cache / "touch-ref/fw").mkdir(parents=True)
        (self.cache / "touch-ref/fw/chipone_firmware.bin").write_bytes(b"touch")
        (self.root / ".gitignore").write_text("/build/\n__pycache__/\n")
        (self.root / "tracked").write_text("one\n")
        self.git("init", "-q")
        self.git("add", "-A")
        self.git("commit", "-qm", "first")
        patches = [mock.patch.object(owner_os, "ROOT", self.root)]
        patches.append(mock.patch.dict(os.environ))
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        for name in (*owner_os.FIXED, "FAKE"):
            os.environ.pop(name, None)

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                        *args], cwd=self.root, check=True, capture_output=True)

    def run_tool(self, *args, **environ):
        text = io.StringIO()
        with mock.patch.dict(os.environ, environ), contextlib.redirect_stdout(text):
            status = owner_os.main(list(args))
        return status, [json.loads(line) for line in text.getvalue().splitlines()]

    def build(self, *args, **environ):
        return self.run_tool("build", "--version", "6", "--out", str(self.out), *args, **environ)

    def refused(self, why, *args, **environ):
        status, lines = self.build(*args, **environ)
        self.assertEqual(status, 1)
        self.assertRegex(lines[-1]["error"], why)
        self.assertFalse((self.out / "owner-os.img").exists())

    def test_a_build_reports_its_parts_and_its_image(self):
        status, lines = self.build()
        self.assertEqual(status, 0, lines)
        parts = lines[:-1]
        self.assertEqual([p["pct"] for p in parts], sorted({p["pct"] for p in parts}))
        self.assertEqual([p["message"] for p in parts], [
            "Building the kernel", "Building the kernel", "Building the kernel", "Building the system",
            "Building the apps", "Putting the system together", "Checking the system"])
        done = lines[-1]
        data = Path(done["image"]).read_bytes()
        self.assertEqual(set(done), {"image", "size", "sha256", "version", "warnings"})
        self.assertEqual((done["size"], done["sha256"], done["version"]), (len(data), hashlib.sha256(data).hexdigest(), 6))
        self.assertEqual(len(data) % 512, 0)
        seen = json.loads((self.out / "seen.json").read_text())
        self.assertEqual(seen["args"], ["--out", str(self.out)])
        self.assertEqual(seen["env"]["VIOLET_SYSTEM_VERSION"], "6")
        self.assertIn("warning: unused", (self.out / "build.log").read_text())

    def test_never_a_release_build_and_never_a_shared_key(self):
        self.assertEqual(self.build(VIOLET_RELEASE="1", VIOLET_SIGNING_KEY="/x", VIOLET_RELEASE_PUBLIC_KEY="/y")[0], 0)
        seen = json.loads((self.out / "seen.json").read_text())["env"]
        for name in ("VIOLET_RELEASE", "VIOLET_SIGNING_KEY", "VIOLET_RELEASE_PUBLIC_KEY"):
            self.assertNotIn(name, seen)
        (self.out / "owner-os.img").unlink()
        self.refused("VIOLET_DEV_KEY_SEED", VIOLET_DEV_KEY_SEED="shared")

    def test_the_image_must_trust_the_release_key(self):
        self.refused("official updates", FAKE_KEYS=json.dumps({"2": self.release}))
        other = "04" + "11" * 64
        self.refused("official updates", FAKE_KEYS=json.dumps({"1": other, "2": self.release}))
        self.refused("ID 3", FAKE_KEYS=json.dumps({"1": self.release, "3": self.release}))

    def test_the_image_must_be_this_version_and_have_its_apps(self):
        self.refused("made version 5, not 6", FAKE_VERSION="5")
        self.refused("no settings app", FAKE_WITHOUT="settings")
        for version in ("0", "1000000000"):
            status, lines = self.run_tool("build", "--version", version, "--out", str(self.out))
            self.assertEqual((status, "version" in lines[-1]["error"]), (1, True))

    def test_a_failed_build_says_why(self):
        self.refused("the linker had no room", FAKE="fail")

    def test_the_source_is_the_one_that_was_tried(self):
        clean = self.run_tool("source")[1][-1]["source"]
        self.assertRegex(clean, r"^[0-9a-f]{40}$")
        self.assertEqual(self.build("--source", clean)[0], 0)
        (self.out / "owner-os.img").unlink()
        (self.root / "tracked").write_text("two\n")
        edited = owner_os.source_id()
        self.assertRegex(edited, "^" + clean + r"\+[0-9a-f]{16}$")
        self.refused("source changed after", "--source", clean)
        (self.root / "untracked").write_text("a")
        added = owner_os.source_id()
        (self.root / "untracked").write_text("b")
        self.assertEqual(len({edited, added, owner_os.source_id()}), 3)
        self.refused("while it was being built", "--source", owner_os.source_id(), FAKE="edit")

    def test_whether_it_can_be_tried_first(self):
        says = lambda: self.run_tool("source")[1][-1]["tries"]
        health = self.root / "targets/moto-g-play-2024/slot_health.rs"
        self.assertIs(says(), False)
        health.write_text("const TRIAL_ATTR: u8 = 0x37;\n")
        self.assertIs(says(), False)
        shutil.copy(REPO / "targets/moto-g-play-2024/slot_health.rs", health)
        self.assertIs(says(), False)
        shutil.copy(REPO / "targets/moto-g-play-2024/usb_access.h", health.parent)
        self.assertIs(says(), True)

    def test_recorded_arguments(self):
        record = self.cache / "owner-build.json"
        record.write_text(json.dumps({"args": ["--fp-service"], "env": {"VIOLET_OPEN_SKIP": "maps"}}))
        status, lines = self.build()
        self.assertEqual(status, 0, lines)
        seen = json.loads((self.out / "seen.json").read_text())
        self.assertEqual(seen["args"], ["--fp-service", "--out", str(self.out)])
        self.assertEqual(seen["env"]["VIOLET_OPEN_SKIP"], "maps")
        (self.out / "owner-os.img").unlink()
        for bad in ('{"args": "--fp-service"}', '{"env": {"A": 1}}', "[]", "{"):
            record.write_text(bad)
            self.refused("must hold")
        record.write_text(json.dumps({"env": {"VIOLET_RELEASE": "1"}}))
        self.refused("sets VIOLET_RELEASE")
        self.refused("is missing", "--args-file", str(self.root / "none.json"))

    def test_missing_firmware(self):
        warnings = self.build()[1][-1]["warnings"]
        self.assertEqual([w.split(":")[0] for w in warnings],
                         ["No cellular data", "No graphics chip", "No fingerprint unlock"])
        (self.cache / "ipa-firmware.tar").write_bytes(b"")
        (self.cache / "gpu-firmware").mkdir()
        (self.cache / "gpu-firmware/a630_sqe.fw").write_bytes(b"")
        record = self.cache / "owner-build.json"
        record.write_text('{"args": ["--fp-service"]}')
        # build.py leaves the graphics chip out without all three files, from where it looks for them.
        zap = self.cache / "gpu-zap"
        zap.mkdir()
        (zap / "a610_zap.mdt").write_bytes(b"")
        self.assertEqual(self.build()[1][-1]["warnings"], [f"No graphics chip: {zap} has no a610_zap.b02."])
        (zap / "a610_zap.b02").write_bytes(b"")
        self.assertEqual(self.build()[1][-1]["warnings"], [])
        zap.rename(self.root / "build/zap")
        self.assertEqual(self.build()[1][-1]["warnings"], [f"No graphics chip: {zap} has no a610_zap.mdt and no a610_zap.b02."])
        record.write_text('{"args": ["--fp-service", "--gpu-zap-dir=build/zap"]}')
        self.assertEqual(self.build()[1][-1]["warnings"], [])
        record.write_text('{"args": ["--fp-service"]}')
        for name in ("a610_zap.mdt", "a610_zap.b02"):
            (self.cache / "gpu-firmware" / name).write_bytes(b"")
        self.assertEqual(self.build()[1][-1]["warnings"], [])
        (self.out / "owner-os.img").unlink()
        # Touch is not optional: nobody could type the passcode.
        (self.cache / "touch-ref/fw/chipone_firmware.bin").unlink()
        self.refused("would not feel touches")

    def test_a_linked_worktree_uses_the_primary_checkouts_firmware(self):
        shared = self.root.parent / "primary"
        shutil.move(self.cache, shared)
        status, lines = self.build(FAKE_CACHE=str(shared))
        self.assertEqual(status, 0, lines)
        (self.out / "owner-os.img").unlink()
        (shared / "touch-ref/fw/chipone_firmware.bin").unlink()
        self.refused(f"{shared}.*would not feel touches", FAKE_CACHE=str(shared))

    def test_one_build_at_a_time(self):
        import fcntl
        self.out.mkdir()
        with (self.out / "owner-build.lock").open("a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            self.refused("Another build")

    def test_stopping_it_stops_the_build(self):
        script = f"import sys; sys.path.insert(0, {str(TOOLS)!r}); import owner_os; from pathlib import Path; " \
                 f"owner_os.ROOT = Path({str(self.root)!r}); sys.exit(owner_os.main(sys.argv[1:]))"
        p = subprocess.Popen([sys.executable, "-c", script, "build", "--version", "6", "--out", str(self.out)],
                             env={**os.environ, "FAKE": "hang"}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            sleeper = self.out / "sleeper"
            deadline = time.monotonic() + 20
            while not (sleeper.is_file() and sleeper.read_text()) and time.monotonic() < deadline:
                time.sleep(0.02)
            pid = int(sleeper.read_text())
            self.assertTrue(alive(pid))
            p.send_signal(signal.SIGTERM)
            self.assertEqual(p.wait(20), 128 + signal.SIGTERM)
            while alive(pid) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertFalse(alive(pid), "the compiler outlived the build")
        finally:
            p.kill()
            p.wait()

    @unittest.skipUnless(hasattr(ota_bundle, "owner_manifest"), "tools/ota_bundle.py signs no owner builds yet")
    def test_sign(self):
        self.assertEqual(self.build()[0], 0)
        key, bundle = self.out / "key.pem", self.out / "x.vota"
        subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key], check=True)
        status, lines = self.run_tool("sign", "--key", str(key), "--name", "My Mac", str(self.out / "boot.img"), "-o", str(bundle))
        self.assertEqual(status, 0, lines)
        data = bundle.read_bytes()
        self.assertEqual(ota_bundle.fields(data[:512])[:2], (3, 6))
        self.assertEqual(ota_bundle.verify(data, {}, "fogona"), 6)


class OwnerManifest(unittest.TestCase):
    """The bytes the Mac writes (companion/mac/VioletAgent/OwnerOSBundle.swift, which made the
    fixture; OwnerOSBundleHost.swift checks it still would)."""

    def setUp(self):
        f = json.loads(FIXTURE.read_text())
        self.name, self.code, self.version = f["name"], f["key_code"], f["version"]
        self.image = bytes(i * 7 & 0xff for i in range(f["image_bytes"]))
        self.sector = bytes.fromhex(f["manifest"]).ljust(512, b"\0")

    def test_layout(self):
        s = self.sector
        self.assertEqual(ota_bundle.fields(s), (3, self.version, b"FOGO", ota_bundle.LAYOUT_ANDROID_V4, len(self.image),
                                                hashlib.sha256(self.image).digest()))
        point = s[132:197]
        self.assertEqual((s[128:132], point[0], s[197]), (b"OWN1", 4, len(self.name)))
        self.assertEqual(s[198:222], self.name.encode().ljust(24, b"\0"))
        self.assertEqual(s[222:224], bytes(2))
        self.assertTrue(sign.openssl_verify(point, s[:64], s[64:128]))
        code = hashlib.sha256(point).hexdigest()[:8].upper()
        self.assertEqual(f"{code[:4]}-{code[4:]}", self.code)

    @unittest.skipUnless(hasattr(ota_bundle, "owner_manifest"), "tools/ota_bundle.py checks no owner builds yet")
    def test_the_bundle_tool_accepts_it(self):
        self.assertEqual(ota_bundle.verify(self.sector + self.image, {}, "fogona"), self.version)


if __name__ == "__main__":
    unittest.main()
