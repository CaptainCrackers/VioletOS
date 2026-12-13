"""Tests for tools/ota_bundle.py, tools/ota_boot.py and phone_image.v2_payload_length.

    python3 tools/test_ota_bundle.py                 # the unit tests (seconds)
    python3 tools/test_ota_bundle.py --fixtures DIR  # manifests for test_ota.rs

Keys are made with openssl in a temporary directory; nothing here reads a
build directory.
"""
import hashlib
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "image/packages"))
import ota_boot  # noqa: E402
import ota_bundle  # noqa: E402
import ota_feed  # noqa: E402
import phone_image  # noqa: E402
import sign  # noqa: E402


def new_key(path, seed=None):
    if seed is None:
        subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", path], check=True)
        return path
    trainer = str(ROOT / "tools/shield-trainer")
    if trainer not in sys.path:
        sys.path.insert(0, trainer)
    import pairing  # noqa: E402

    d = (int.from_bytes(hashlib.sha256(seed).digest(), "big") % (pairing.N - 1)) + 1
    x, y = pairing._mul(d, pairing.G)
    der = (
        bytes.fromhex("30770201010420")
        + d.to_bytes(32, "big")
        + bytes.fromhex("a00a06082a8648ce3d030107a14403420004")
        + x.to_bytes(32, "big")
        + y.to_bytes(32, "big")
    )
    pem = subprocess.run(["openssl", "ec", "-inform", "DER", "-outform", "PEM"],
                         input=der, capture_output=True, check=True).stdout
    Path(path).write_bytes(pem)
    return path


class Keys:
    def __init__(self, directory, target="qemu", deterministic=False):
        d = Path(directory)
        self.developer = new_key(d / "developer.pem", b"violet-fixture-developer" if deterministic else None)
        self.release = new_key(d / "release.pem", b"violet-fixture-release" if deterministic else None)
        self.stranger = new_key(d / "stranger.pem", b"violet-fixture-stranger" if deterministic else None)
        self.points = {1: sign.public_point(self.release), 2: sign.public_point(self.developer)}
        self.dev = sign.Signer(target, 2, self.points, private=self.developer)
        self.root = sign.Signer(target, 1, self.points, private=self.release, release=True)
        self.other = sign.Signer(target, 2, {2: sign.public_point(self.stranger)}, private=self.stranger)


def raw_manifest(signer, fields, digest, key_id=None):
    """A manifest signed without ota_bundle's checks, for fixtures that must be refused."""
    signed = b"VOT1" + struct.pack("<2I", signer.key_id if key_id is None else key_id, fields["version"]) + \
        fields.get("target", signer.target) + struct.pack("<4I", fields["layout"], fields["length"],
                                                         fields.get("r1", 0), fields.get("r2", 0)) + digest
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "m"
        path.write_bytes(signed)
        der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", signer.private, path],
                             capture_output=True, check=True).stdout
    return (signed + sign.der_to_raw(der)).ljust(512, b"\0")


IMAGE = bytes(range(256)) * 20 + b"tail"  # 5124 bytes: 11 sectors, the last one partial


def phone_boot_image(seed, sectors=16):
    """The least that the Moto G Play's Storage takes for a boot image: the
    Android v4 header and, in the kernel, ARM64's magic and the loader's stamp."""
    image = bytearray((seed + i) & 0xff for i in range(sectors * 512))
    image[:9 * 512] = bytes(9 * 512)
    image[:8] = b"ANDROID!"
    struct.pack_into("<I", image, 8, (sectors - 8) * 512)
    struct.pack_into("<I", image, 20, 1584)
    struct.pack_into("<I", image, 40, 4)
    image[8 * 512 + 56:8 * 512 + 60] = b"ARM\x64"
    image[8 * 512 + 64:8 * 512 + 104] = b"FGIMAGE1" + bytes([seed]) * 32
    return bytes(image)


def fixtures(directory):
    out = Path(directory)
    out.mkdir(parents=True, exist_ok=True)
    keys = Keys(out, deterministic=True)
    digest = hashlib.sha256(ota_bundle.pad(IMAGE)).digest()
    base = {"version": 3, "layout": 1, "length": len(IMAGE)}
    files = {
        "good.manifest": ota_bundle.manifest(keys.dev, 3, 1, IMAGE, check_version=False),
        "developer.manifest": ota_bundle.manifest(keys.dev, 4, 1, IMAGE, check_version=False),
        "release.manifest": ota_bundle.manifest(keys.root, 7, 2, IMAGE, check_version=False),
        "version0.manifest": raw_manifest(keys.dev, {**base, "version": 0}, digest),
        "other-target.manifest": raw_manifest(keys.dev, {**base, "target": b"MOTO"}, digest),
        "unknown-key.manifest": raw_manifest(keys.other, base, digest, key_id=5),
        "wrong-key.manifest": raw_manifest(keys.other, base, digest),
        "reserved.manifest": raw_manifest(keys.dev, {**base, "r2": 1}, digest),
        "layout.manifest": raw_manifest(keys.dev, {**base, "layout": 3}, digest),
        "empty.manifest": raw_manifest(keys.dev, {**base, "length": 0}, digest),
        "huge.manifest": raw_manifest(keys.dev, {**base, "length": 0xffffffff}, digest),
        "fogona.manifest": raw_manifest(keys.dev, {**base, "target": b"FOGO", "layout": ota_bundle.LAYOUT_ANDROID_V4}, digest),
        "fogona-release.manifest": raw_manifest(
            keys.root,
            {"version": 7, "target": b"FOGO", "layout": ota_bundle.LAYOUT_ANDROID_V4, "length": len(IMAGE)},
            digest,
        ),
        "fogona-bad-layout.manifest": raw_manifest(keys.dev, {**base, "target": b"FOGO", "layout": ota_bundle.LAYOUT_ANDROID}, digest),
        "moto-v4-layout.manifest": raw_manifest(keys.dev, {**base, "target": b"MOTO", "layout": ota_bundle.LAYOUT_ANDROID_V4}, digest),
        "fogona-wrong-key.manifest": raw_manifest(keys.other, {**base, "target": b"FOGO", "layout": ota_bundle.LAYOUT_ANDROID_V4}, digest),
        "fogona-unknown-key.manifest": raw_manifest(keys.other, {**base, "target": b"FOGO", "layout": ota_bundle.LAYOUT_ANDROID_V4}, digest, key_id=5),
    }
    def owner(pem, version, layout, name):
        return ota_bundle.owner_manifest(pem, version, layout, IMAGE, name, check_version=False)
    files.update({
        "owner.manifest": owner(keys.stranger, 4, 1, "Studio Mac"),
        "owner-new.manifest": owner(keys.stranger, 5, 1, "Studio Mac"),
        "owner-old.manifest": owner(keys.stranger, 3, 1, "Studio Mac"),
        "owner-other-key.manifest": owner(keys.release, 4, 1, "Studio Mac"),
        "owner-target.manifest": owner(keys.stranger, 4, ota_bundle.LAYOUT_ANDROID, "Studio Mac"),
        "owner-fogona.manifest": owner(keys.stranger, 4, ota_bundle.LAYOUT_ANDROID_V4, "Studio Mac"),
        "owner-try.manifest": ota_bundle.owner_manifest(
            keys.stranger, 5, ota_bundle.LAYOUT_ANDROID_V4, phone_boot_image(0x44), "Studio Mac", check_version=False),
        "try.bin": phone_boot_image(0x44),
        # Key ID 3 on a manifest that carries no key.
        "owner-bare.manifest": raw_manifest(keys.other, {**base, "version": 4}, digest, key_id=3),
    })
    for name, data in files.items():
        (out / name).write_bytes(data)
    (out / "image.bin").write_bytes(ota_bundle.pad(IMAGE))
    # The keys and target, in the form verify.rs's build includes.
    sign.write_keys(keys.dev, out)
    for private in ("developer.pem", "release.pem", "stranger.pem"):
        (out / private).unlink()


class Bundle(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.keys = Keys(cls.directory.name)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def test_manifest_layout_and_signature(self):
        data = ota_bundle.bundle(self.keys.dev, 4, ota_bundle.LAYOUT_QEMU, IMAGE, check_version=False)
        self.assertEqual(len(data), 512 + 11 * 512)
        key_id, version, target, layout, length, digest = ota_bundle.fields(data[:512])
        self.assertEqual((key_id, version, target, layout, length), (2, 4, b"QEMU", 1, len(IMAGE)))
        self.assertEqual(digest, hashlib.sha256(IMAGE + bytes(-len(IMAGE) % 512)).digest())
        self.assertEqual(data[128:512], bytes(384))
        self.assertEqual(ota_bundle.verify(data, self.keys.points, "qemu"), 4)

    def test_every_signed_byte_and_the_image_are_covered(self):
        data = bytearray(ota_bundle.bundle(self.keys.dev, 4, ota_bundle.LAYOUT_QEMU, IMAGE, check_version=False))
        for at in list(range(0, 128)) + [512, 512 + len(IMAGE) - 1]:
            bad = bytearray(data)
            bad[at] ^= 0x01
            with self.assertRaises(ValueError, msg=f"byte {at}"):
                ota_bundle.verify(bytes(bad), self.keys.points, "qemu")
        with self.assertRaises(ValueError):
            ota_bundle.verify(bytes(data[:-512]), self.keys.points, "qemu")
        with self.assertRaises(ValueError):
            ota_bundle.verify(bytes(data), self.keys.points, "moto")
        with self.assertRaises(ValueError):
            ota_bundle.verify(bytes(data), {1: self.keys.points[1]}, "qemu")
        stranger = ota_bundle.bundle(self.keys.other, 4, 1, IMAGE, check_version=False)
        with self.assertRaises(ValueError):
            ota_bundle.verify(stranger, self.keys.points, "qemu")

    def test_a_package_signature_is_not_a_manifest(self):
        # A VPK2 record signed by the same key: its message starts "VPK2".
        body = struct.pack("<4s5I", b"VPK2", 1, 7, 64, 64, 0) + bytes(64)
        record = self.keys.dev.sign(body, 3)
        with self.assertRaises(ValueError):
            ota_bundle.verify(record.ljust(4096, b"\0"), self.keys.points, "qemu")

    def test_bad_arguments(self):
        for version in (0, 1 << 32):
            with self.assertRaises(ValueError):
                ota_bundle.manifest(self.keys.dev, version, 1, IMAGE, check_version=False)
        with self.assertRaises(ValueError):
            ota_bundle.manifest(self.keys.dev, 1, 9, IMAGE, check_version=False)
        with self.assertRaises(ValueError):
            ota_bundle.manifest(self.keys.dev, 1, 1, b"", check_version=False)

    def test_an_owners_manifest_carries_its_key_and_name(self):
        pem = self.keys.stranger
        point = sign.public_point(pem)
        sector = ota_bundle.owner_manifest(pem, 4, ota_bundle.LAYOUT_QEMU, IMAGE, "Studio Mac", check_version=False)
        self.assertEqual(len(sector), 512)
        self.assertEqual(ota_bundle.fields(sector)[:3], (3, 4, b"QEMU"))
        self.assertEqual(sector[128:132] + sector[132:197], b"OWN1" + point)
        self.assertEqual(sector[197:222], b"\x0aStudio Mac" + bytes(14))
        self.assertEqual(sector[222:], bytes(290))
        self.assertEqual(ota_bundle.owner_block(sector), (point, "Studio Mac"))
        digest = hashlib.sha256(point).digest()
        self.assertEqual(ota_bundle.key_code(point), digest[:2].hex().upper() + "-" + digest[2:4].hex().upper())
        data = sector + ota_bundle.pad(IMAGE)
        # Checked with the key it carries, whatever the image pins.
        self.assertEqual(ota_bundle.verify(data, {}, "qemu"), 4)
        with self.assertRaises(ValueError):
            ota_bundle.verify(data, {}, "moto")
        for at in (4, 8, 40, 64, 127, 128, 132, 133, 196, 197, 210, 222, 223, 224, 511, 512):
            bad = bytearray(data)
            bad[at] ^= 1
            with self.assertRaises(ValueError, msg=f"byte {at}"):
                ota_bundle.verify(bytes(bad), self.keys.points, "qemu")
        for layout, target in ((ota_bundle.LAYOUT_ANDROID, b"MOTO"), (ota_bundle.LAYOUT_ANDROID_V4, b"FOGO")):
            made = ota_bundle.owner_manifest(pem, 4, layout, IMAGE, "", check_version=False)
            self.assertEqual((ota_bundle.fields(made)[2], ota_bundle.owner_block(made)[1]), (target, ""))
        for name in ("x" * 25, "caf\u00e9", "two\nlines", "nul\0"):
            with self.assertRaises(ValueError, msg=name):
                ota_bundle.owner_manifest(pem, 4, 1, IMAGE, name, check_version=False)
        # The official bundles' own sector has no owner's part.
        with self.assertRaises(ValueError):
            ota_bundle.owner_block(ota_bundle.manifest(self.keys.dev, 4, 1, IMAGE, check_version=False))

    def test_the_command_line_signs_as_the_owner(self):
        note = ota_bundle.VERSION_NOTE + struct.pack("<2I", 6, 6 ^ 0xffffffff)
        with tempfile.TemporaryDirectory() as d:
            for name in ota_bundle.QEMU_FILES:
                (Path(d) / name).write_bytes(b"Z" * 64 + note)
            out = Path(d) / "own.vota"
            base = ["qemu", "--image", d, "-o", str(out), "--owner-key", str(self.keys.stranger)]
            with mock.patch("sys.stdout"), mock.patch.object(sign, "config") as config:
                ota_bundle.main(base + ["--owner-name", "Studio Mac"])
            config.assert_not_called()
            data = out.read_bytes()
            self.assertEqual(ota_bundle.verify(data, {}, "qemu"), 6)
            self.assertEqual(ota_bundle.owner_block(data[:512])[1], "Studio Mac")
            with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
                ota_bundle.main(base)
            with self.assertRaisesRegex(SystemExit, "24 printable"):
                ota_bundle.main(base + ["--owner-name", "x" * 25])

    def test_the_version_is_the_images_own(self):
        def note(v, inverse=None):
            return ota_bundle.VERSION_NOTE + struct.pack("<2I", v, v ^ 0xffffffff if inverse is None else inverse)
        # A supervisor built with VIOLET_SYSTEM_VERSION=2, and the magic alone
        # elsewhere (ota.rs keeps it as a constant too).
        image = IMAGE + note(2) + b"x" * 100 + ota_bundle.VERSION_NOTE + bytes(8) + note(5, inverse=7)
        self.assertEqual(ota_bundle.image_version(image), 2)
        data = ota_bundle.bundle(self.keys.dev, 2, ota_bundle.LAYOUT_QEMU, image)
        self.assertEqual(ota_bundle.verify(data, self.keys.points, "qemu"), 2)
        # Signed as 3 around a version-2 image: the phone's floor after the
        # install would be 2, so this is refused.
        for version in (1, 3):
            with self.assertRaises(ValueError, msg=f"version {version}"):
                ota_bundle.bundle(self.keys.dev, version, ota_bundle.LAYOUT_QEMU, image)
        with self.assertRaises(ValueError):
            ota_bundle.image_version(IMAGE)
        with self.assertRaises(ValueError):
            ota_bundle.image_version(image + note(3))
        with self.assertRaises(ValueError):
            ota_bundle.bundle(self.keys.dev, 4, ota_bundle.LAYOUT_QEMU, IMAGE)
        # The command line reads the version from the image and refuses another.
        with tempfile.TemporaryDirectory() as d:
            files = {name: (b"Z" * 64 + note(6) if name == "zImage" else b"F") for name in ota_bundle.QEMU_FILES}
            for name, data in files.items():
                (Path(d) / name).write_bytes(data)
            container = ota_bundle.qemu_image(d)
            self.assertEqual(ota_bundle.image_version(container), 6)
            with self.assertRaisesRegex(SystemExit, "not the image's own"):
                ota_bundle.main(["qemu", "--version", "7", "--image", d, "-o", str(Path(d) / "out.vota")])
            self.assertFalse((Path(d) / "out.vota").exists())

    def test_container_round_trip_and_damage(self):
        files = {"zImage": b"Z" * 1000, "entry.bin": b"E" * 76, "handoff.dtb": b"\xd0\x0d" * 9, "initfs.cpio": b"C" * 4097}
        image = ota_bundle.container(files)
        self.assertEqual(len(image) % 512, 0)
        self.assertEqual(ota_bundle.unpack(image), files)
        for bad in (image[:100], b"XSL1" + image[4:], image[:4] + struct.pack("<I", 0) + image[8:]):
            with self.assertRaises(ValueError):
                ota_bundle.unpack(bad)
        cut = bytearray(image)
        struct.pack_into("<I", cut, 8 + 16 + 4, len(image))  # zImage length past the end
        with self.assertRaises(ValueError):
            ota_bundle.unpack(bytes(cut))
        for name in ("", "a/b", ".hidden", "x" * 17):
            with self.assertRaises(ValueError):
                ota_bundle.container({name: b"1"})

    def test_android_payload_length(self):
        page = 2048
        header = bytearray(1660)
        header[:8] = b"ANDROID!"
        struct.pack_into("<II", header, 36, page, 2)
        struct.pack_into("<I", header, 8, 5000)     # kernel
        struct.pack_into("<I", header, 16, 3000)    # ramdisk
        struct.pack_into("<I", header, 1648, 100)   # dtb
        struct.pack_into("<I", header, 1644, 1660)
        image = bytes(header).ljust(page, b"\0") + bytes(3 * page + 2 * page + page) + b"\0" * (16 << 10)
        self.assertEqual(phone_image.v2_payload_length(image), page + 3 * page + 2 * page + page)
        with self.assertRaises(ValueError):
            phone_image.v2_payload_length(image[:5000])
        with self.assertRaises(ValueError):
            phone_image.v2_payload_length(b"NOTANDRO" + image[8:])

    def _make_fogona_boot_v4(self, version=3, stamp=None, arm64=True, trailing=b""):
        kernel = bytearray(4096)
        if arm64:
            kernel[0x38:0x3C] = b"ARM\x64"
        kernel[64:104] = (b"FGIMAGE1" + bytes([0x42] * 32)) if stamp is None else stamp
        if version is not None:
            note = ota_bundle.VERSION_NOTE + struct.pack("<2I", version, version ^ 0xFFFFFFFF)
            kernel[256:256 + len(note)] = note
        hdr = bytearray(phone_image.V4_PAGE_SIZE)
        hdr[:8] = b"ANDROID!"
        struct.pack_into("<I", hdr, 8, len(kernel))
        struct.pack_into("<I", hdr, 12, 0)
        struct.pack_into("<I", hdr, 20, phone_image.V4_HEADER_SIZE)
        struct.pack_into("<I", hdr, 40, 4)
        return bytes(hdr) + bytes(kernel) + trailing

    def test_fogona_requires_verified_touch(self):
        import fogona_firmware
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "chipone_firmware.bin"
            with self.assertRaises(FileNotFoundError):
                fogona_firmware.require_touch(path)
            for data in (b"", bytes(81076)):
                path.write_bytes(data)
                with self.assertRaises(ValueError):
                    fogona_firmware.require_touch(path)

    def test_fogona_refuses_missing_touch_before_signing(self):
        firmware = b"known-good-controller-firmware"
        with tempfile.TemporaryDirectory() as directory:
            boot = Path(directory) / "boot.img"
            out = Path(directory) / "out.vota"
            boot.write_bytes(self._make_fogona_boot_v4(trailing=firmware))
            with mock.patch("fogona_firmware.require_touch", return_value=firmware), \
                    mock.patch.object(sign, "config") as signer:
                with self.assertRaisesRegex(ValueError, "touchscreen firmware"):
                    ota_bundle.main(["fogona", "--image", str(boot), "-o", str(out)])
                signer.assert_not_called()
                self.assertFalse(out.exists())

    def test_fogona_v4_bundle_and_cross_target_refusals(self):
        v4 = self._make_fogona_boot_v4(version=5, trailing=b"\x00" * 4096)
        self.assertEqual(phone_image.v4_payload_length(v4), 2 * phone_image.V4_PAGE_SIZE)
        with self.assertRaises(ValueError):
            phone_image.v4_payload_length(v4[:4096])
        with self.assertRaises(ValueError):
            phone_image.v4_payload_length(b"BADMAGIC" + v4[8:])
        bad_ver = bytearray(v4)
        struct.pack_into("<I", bad_ver, 40, 2)
        with self.assertRaises(ValueError):
            phone_image.v4_payload_length(bytes(bad_ver))

        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            boot = d / "boot.img"
            boot.write_bytes(v4)
            payload = ota_bundle.fogona_image(boot)
            self.assertEqual(len(payload), 2 * phone_image.V4_PAGE_SIZE)
            self.assertEqual(ota_bundle.image_version(payload), 5)

            fogo_keys = Keys(d, target="fogona")
            data = ota_bundle.bundle(fogo_keys.dev, 5, ota_bundle.LAYOUT_ANDROID_V4, payload)
            self.assertEqual(ota_bundle.verify(data, fogo_keys.points, "fogona"), 5)
            # Cross-target & cross-layout refusals.
            for other in ("qemu", "moto"):
                with self.assertRaises(ValueError, msg=other):
                    ota_bundle.verify(data, fogo_keys.points, other)
            with self.assertRaises(ValueError):
                ota_bundle.manifest(fogo_keys.dev, 5, ota_bundle.LAYOUT_ANDROID, payload)
            with self.assertRaises(ValueError):
                ota_bundle.manifest(self.keys.dev, 5, ota_bundle.LAYOUT_ANDROID_V4, payload, check_version=False)
            # Version mismatch against VIOLETSYSVER note is refused.
            with self.assertRaises(ValueError):
                ota_bundle.bundle(fogo_keys.dev, 6, ota_bundle.LAYOUT_ANDROID_V4, payload)
            # Bad ARM64 magic or zeroed FGIMAGE1 stamp is refused by fogona_image().
            for bad_img in (
                self._make_fogona_boot_v4(arm64=False),
                self._make_fogona_boot_v4(stamp=b"FGIMAGE1" + bytes(32)),
                self._make_fogona_boot_v4(stamp=b"NOTSTAMP" + bytes([1] * 32)),
            ):
                bad_path = d / "bad.img"
                bad_path.write_bytes(bad_img)
                with self.assertRaises(ValueError):
                    ota_bundle.fogona_image(bad_path)

    def test_fogona_v4_with_ramdisk_fginitfs_and_96mib_ceiling(self):
        ramdisk = b"070701" + b"R" * 4994  # unaligned 5000 bytes
        kernel = bytearray(4096)
        kernel[0x38:0x3c] = b"ARM\x64"
        kernel[64:104] = b"FGIMAGE1" + bytes([0x5a] * 32)
        kernel[104:112] = b"FGINITFS"
        struct.pack_into("<Q", kernel, 112, len(ramdisk))
        kernel[120:152] = hashlib.sha256(ramdisk).digest()
        note = ota_bundle.VERSION_NOTE + struct.pack("<2I", 7, 7 ^ 0xffffffff)
        kernel[256:256 + len(note)] = note

        hdr = bytearray(phone_image.V4_PAGE_SIZE)
        hdr[:8] = b"ANDROID!"
        struct.pack_into("<2I", hdr, 8, len(kernel), len(ramdisk))
        struct.pack_into("<I", hdr, 20, phone_image.V4_HEADER_SIZE)
        struct.pack_into("<I", hdr, 40, 4)
        v4 = bytes(hdr) + bytes(kernel) + ramdisk + bytes(-len(ramdisk) % phone_image.V4_PAGE_SIZE)
        self.assertEqual(phone_image.v4_payload_length(v4), 4096 + 4096 + 8192)

        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            boot = d / "boot-rd.img"
            boot.write_bytes(v4)
            payload = ota_bundle.fogona_image(boot)
            self.assertEqual(len(payload), len(v4))
            self.assertEqual(ota_bundle.image_version(payload), 7)

            fogo_keys = Keys(d, target="fogona")
            data = ota_bundle.bundle(fogo_keys.dev, 7, ota_bundle.LAYOUT_ANDROID_V4, payload)
            self.assertEqual(ota_bundle.verify(data, fogo_keys.points, "fogona"), 7)

            # Tampered ramdisk byte fails FGINITFS SHA-256 check in fogona_image().
            tampered = bytearray(v4)
            tampered[8192] ^= 0x01
            bad_boot = d / "boot-bad-rd.img"
            bad_boot.write_bytes(tampered)
            with self.assertRaisesRegex(ValueError, "FGINITFS"):
                ota_bundle.fogona_image(bad_boot)

            # Oversized boot.img exceeding the slot ceiling is rejected cleanly.
            over_boot = d / "boot-over.img"
            over_boot.write_bytes(v4)
            with mock.patch.object(ota_bundle, "FOGONA_BOOT_V4_MAX_BYTES", len(v4) - 4096):
                with self.assertRaisesRegex(ValueError, "96 MiB"):
                    ota_bundle.fogona_image(over_boot)


class Feed(unittest.TestCase):
    """Tests for tools/ota_feed.py: signed feed build, verify, fault injection, and local HTTPS server."""

    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.d = Path(cls.directory.name)
        cls.keys = Keys(cls.d, target="fogona")
        kernel = bytearray(4096)
        kernel[0x38:0x3C] = b"ARM\x64"
        kernel[64:104] = b"FGIMAGE1" + bytes([0x33] * 32)
        note = ota_bundle.VERSION_NOTE + struct.pack("<2I", 4, 4 ^ 0xFFFFFFFF)
        kernel[256:256 + len(note)] = note
        hdr = bytearray(phone_image.V4_PAGE_SIZE)
        hdr[:8] = b"ANDROID!"
        struct.pack_into("<I", hdr, 8, len(kernel))
        struct.pack_into("<I", hdr, 20, phone_image.V4_HEADER_SIZE)
        struct.pack_into("<I", hdr, 40, 4)
        cls.payload = bytes(hdr) + bytes(kernel)
        cls.bundle = ota_bundle.bundle(cls.keys.dev, 4, ota_bundle.LAYOUT_ANDROID_V4, cls.payload)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def test_build_and_verify_feed_round_trip(self):
        feed = ota_feed.build_feed(self.bundle, "https://updates.violet.test/fogona-v4.vota", board="fogona")
        self.assertEqual((feed["schema"], feed["board"], feed["version"]), (ota_feed.FEED_SCHEMA, "fogona", 4))
        self.assertEqual(feed["bundle_size"], len(self.bundle))
        info = ota_feed.verify_feed(feed, self.keys.points, expected_board="fogona", bundle_bytes=self.bundle)
        self.assertEqual((info["board"], info["version"], info["layout"]), ("fogona", 4, ota_bundle.LAYOUT_ANDROID_V4))

    def test_feed_refuses_tampering_wrong_board_downgrade_and_malformed(self):
        feed = ota_feed.build_feed(self.bundle, "https://updates.violet.test/fogona-v4.vota")
        # Wrong expected board, tampered version, bad URL, bad schema, truncated manifest_hex.
        with self.assertRaises(ValueError):
            ota_feed.verify_feed(feed, self.keys.points, expected_board="moto")
        for patch in (
            {"schema": 99},
            {"version": 5},
            {"version": 0},
            {"board": "qemu"},
            {"bundle_url": "http://updates.violet.test/fogona-v4.vota"},
            {"bundle_size": len(self.bundle) - 512},
            {"bundle_sha256": "0" * 64},
            {"manifest_hex": feed["manifest_hex"][:-2]},
            {"manifest_hex": "zz" * ota_bundle.MANIFEST},
        ):
            bad = dict(feed, **patch)
            with self.assertRaises(ValueError, msg=f"patch {patch}"):
                ota_feed.verify_feed(bad, self.keys.points, expected_board="fogona", bundle_bytes=self.bundle)
        # Flipped signature bit in manifest_hex.
        raw_m = bytearray.fromhex(feed["manifest_hex"])
        raw_m[ota_bundle.SIGNED + 3] ^= 1
        with self.assertRaises(ValueError):
            ota_feed.verify_feed(dict(feed, manifest_hex=raw_m.hex()), self.keys.points, expected_board="fogona")
        # Fault injection helpers: corrupt payload, downgrade (signed & unsigned), truncate.
        wire_c, _, _ = ota_feed.apply_fault(self.bundle, corrupt=True)
        with self.assertRaises(ValueError):
            ota_feed.verify_feed(feed, self.keys.points, expected_board="fogona", bundle_bytes=wire_c)
        wire_d, _, _ = ota_feed.apply_fault(self.bundle, downgrade=True, signing_key=self.keys.developer)
        self.assertEqual(ota_bundle.fields(wire_d[:512])[1], 3)
        self.assertEqual(ota_bundle.verify(wire_d, self.keys.points, "fogona"), 3)
        wire_u, _, _ = ota_feed.apply_fault(self.bundle, downgrade=True)
        with self.assertRaises(ValueError):
            ota_bundle.verify(wire_u, self.keys.points, "fogona")
        wire_t, declared_len, _ = ota_feed.apply_fault(self.bundle, truncate=1024)
        self.assertEqual((len(wire_t), declared_len), (1024, len(self.bundle)))

    def test_local_https_feed_server_serves_feed_and_bundle(self):
        import json
        import ssl
        import threading
        import urllib.request

        with tempfile.TemporaryDirectory() as td:
            cert_dir = Path(td) / "tls"
            server, tls_info = ota_feed.make_https_server(
                "127.0.0.1", 0, cert_dir, b"{}", "fogona.vota", self.bundle, len(self.bundle)
            )
            port = server.server_address[1]
            bundle_url = f"https://127.0.0.1:{port}/fogona.vota"
            feed = ota_feed.build_feed(self.bundle, bundle_url, board="fogona")
            server.server_close()

            server, tls_info = ota_feed.make_https_server(
                "127.0.0.1", 0, cert_dir, (json.dumps(feed) + "\n").encode(), "fogona.vota", self.bundle, len(self.bundle)
            )
            port = server.server_address[1]
            # Update feed_bytes isn't needed for URL check if we bind same port or fetch bundle directly.
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                ctx = ssl.create_default_context(cafile=str(tls_info["ca_pem"]))
                with urllib.request.urlopen(f"https://127.0.0.1:{port}/feed.json", context=ctx, timeout=5) as r:
                    got_feed = json.loads(r.read().decode())
                with urllib.request.urlopen(f"https://127.0.0.1:{port}/fogona.vota", context=ctx, timeout=5) as r:
                    got_bundle = r.read()
                self.assertEqual(got_bundle, self.bundle)
                info = ota_feed.verify_feed(got_feed, self.keys.points, expected_board="fogona", bundle_bytes=got_bundle)
                self.assertEqual(info["version"], 4)
            finally:
                server.shutdown()
                server.server_close()


class Bootloader(unittest.TestCase):
    """The QEMU bootloader model against the same record slot.rs is tested on."""

    GOLDEN = bytes.fromhex("5f62000042434142013a00007700f700000000000000000000000000e4fcd57e")

    def test_codec_matches_slot_rs(self):
        c = ota_boot.Control.decode(self.GOLDEN)
        self.assertEqual(c.encode(), self.GOLDEN)
        self.assertEqual(ota_boot.Control.initial(1).encode(), self.GOLDEN)
        self.assertEqual(c.suffix(), 1)
        for at in (4, 8, 12, 28):
            bad = bytearray(self.GOLDEN)
            bad[at] ^= 1
            with self.assertRaises(ValueError):
                ota_boot.Control.decode(bytes(bad))

    def test_trial_fallback_and_success(self):
        c = ota_boot.Control.initial(0)
        c.set_unbootable(1)
        self.assertEqual(c.choose(), 0)
        c.set_active(1, 0)
        for _ in range(6):
            self.assertEqual(c.choose(), 1)
        self.assertEqual(c.choose(), 0)
        self.assertEqual(c.suffix(), 0)
        c.set_active(1, 0)
        self.assertEqual(c.choose(), 1)
        c.mark_successful(1)
        for _ in range(10):
            self.assertEqual(c.choose(), 1)

    def test_disk_provision_and_boot(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            disk = d / "disk"
            files = {name: name.encode() * 50 for name in ota_bundle.QEMU_FILES}
            # The model checks the slot's signed manifest and the version the loader states.
            import boot_manifest
            keys = Keys(d)
            files["zImage"] += ota_bundle.VERSION_NOTE + struct.pack("<2I", 1, 0xFFFFFFFE) + \
                boot_manifest.build(keys.dev, 1, b"kernel", b"root task")
            disk.write_bytes(b"\x5a" * (1 << 20))  # existing data must stay
            ota_boot.provision(disk, ota_bundle.container(files), geometry=ota_boot.SMALL, signer=keys.dev)
            self.assertEqual(disk.read_bytes()[:1 << 20], b"\x5a" * (1 << 20))
            out = d / "boot"
            slot = ota_boot.boot(disk, out, geometry=ota_boot.SMALL)
            self.assertEqual(slot, 0)
            for name, data in files.items():
                self.assertEqual((out / name).read_bytes(), data)
            control = ota_boot.read_control(disk, ota_boot.SMALL)
            self.assertEqual(control.suffix(), 0)
            self.assertFalse(control.bootable(1))
            # Stage a trial in B by hand (what Storage does) and boot it; a
            # garbled container fails the bootloader's check: B is marked
            # unbootable and A boots in the same power-on.
            g = ota_boot.SMALL
            with disk.open("r+b") as f:
                f.seek(g.first[1] * 512)
                f.write(b"garbage!" * 64)
            control.set_active(1, 0)
            ota_boot.write_control(disk, control, g)
            self.assertEqual(ota_boot.boot(disk, out, geometry=g), 0)
            self.assertFalse(ota_boot.read_control(disk, g).bootable(1))
            self.assertEqual(ota_boot.boot(disk, out, geometry=g), 0)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--fixtures":
        fixtures(sys.argv[2])
    else:
        unittest.main()
