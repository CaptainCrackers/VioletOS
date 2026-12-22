"""Tests for the Android Verified Boot metadata in tools/phone_image.py (seconds).

Keys are made with openssl in a temporary directory. When the XT2163DL
factory files are present (VIOLET_FACTORY_DIR, or the default download
folder), Motorola's own vbmeta images are read with the same code: their
signatures verify under the key they carry and their boot descriptor matches
the factory boot image. Without them those checks are skipped.
"""
import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import phone_image  # noqa: E402

FACTORY = Path(os.environ.get("VIOLET_FACTORY_DIR", ROOT / "build/xt2163dl/S3RHS32.20-42-13-2-3-2/stock"))
IMAGE = bytes(range(256)) * 37 + b"boot image"
SALT = bytes(range(32))


class FogonaFirmwarePages(unittest.TestCase):
    def test_repeated_pages_and_partial_tail(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("fogona_firmware", ROOT / "targets/moto-g-play-2024/modem_firmware.py")
        firmware = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(firmware)
        page = bytes(range(256)) * 16
        for data in (page, page * 3, page + bytes(4096) + page + b"tail"):
            packed = firmware.pack_pages(data)
            length, unique = struct.unpack_from("<II", packed)
            count = (length + 4095) // 4096
            indices = struct.unpack_from(f"<{count}H", packed, 8)
            start = (8 + 2 * count + 7) & ~7
            pool = packed[start:]
            self.assertEqual(len(pool), 4096 * unique)
            self.assertEqual(unique, len(set(indices)))
            rebuilt = b"".join(pool[i * 4096:(i + 1) * 4096] for i in indices)
            self.assertEqual(rebuilt[:length], data)
            self.assertEqual(rebuilt[length:], bytes(-length % 4096))


class Key:
    def __init__(self, directory, bits):
        self.pem = Path(directory) / f"rsa{bits}.pem"
        subprocess.run(["openssl", "genrsa", "-out", self.pem, str(bits)], check=True, capture_output=True)
        text = subprocess.run(["openssl", "rsa", "-in", self.pem, "-noout", "-modulus"], check=True, capture_output=True).stdout
        self.modulus = int(text.decode().strip().split("=")[1], 16)

    def sign(self, message):
        return subprocess.run(["openssl", "dgst", "-sha256", "-sign", self.pem], input=message, check=True,
                              capture_output=True).stdout


class Vbmeta(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        cls.key = Key(cls.directory.name, 2048)
        (Path(cls.directory.name) / "other").mkdir()
        cls.other = Key(Path(cls.directory.name) / "other", 2048)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def make(self, **changes):
        arguments = dict(image=IMAGE, modulus=self.key.modulus, sign=self.key.sign, rollback_index=7, salt=SALT)
        arguments.update(changes)
        return phone_image.avb_vbmeta(**arguments)

    def test_layout_and_what_it_says(self):
        v = self.make()
        self.assertEqual(v[:4], b"AVB0")
        self.assertEqual(len(v) % 64, 0)
        self.assertEqual(struct.unpack_from(">2I", v, 4), (1, 0))
        said = phone_image.avb_verify(v, {"boot": IMAGE})
        self.assertEqual(said["key_bits"], 2048)
        self.assertEqual(said["key_sha256"], hashlib.sha256(phone_image.avb_public_key(self.key.modulus)).hexdigest())
        self.assertEqual((said["rollback_index"], said["rollback_index_location"], said["flags"]), (7, 0, 0))
        self.assertEqual(said["descriptors"], [("hash", "boot", len(IMAGE))])
        # Bytes of the partition after the image (VioletOS's storage window) are not covered.
        phone_image.avb_verify(v, {"boot": IMAGE + b"storage that changes"})

    def test_every_byte_is_covered(self):
        v = self.make()
        header_and_aux = set(range(256)) | set(range(256 + struct.unpack_from(">Q", v, 12)[0], len(v)))
        for at in range(len(v)):
            bad = bytearray(v)
            bad[at] ^= 0x04
            try:
                phone_image.avb_verify(bytes(bad), {"boot": IMAGE})
            except ValueError:
                continue
            # Only padding inside the authentication block may change unnoticed.
            self.assertNotIn(at, header_and_aux, f"byte {at} of the signed part changed unnoticed")
            self.assertGreaterEqual(at, 256 + 32 + 256, f"hash or signature byte {at} changed unnoticed")

    def test_a_changed_image_or_another_key_is_refused(self):
        v = self.make()
        for image in (IMAGE[:-1], IMAGE[:100] + b"X" + IMAGE[101:], b""):
            with self.assertRaisesRegex(ValueError, "boot does not match"):
                phone_image.avb_verify(v, {"boot": image})
        with self.assertRaisesRegex(ValueError, "no hash descriptor for dtbo"):
            phone_image.avb_verify(v, {"dtbo": IMAGE})
        # Signed by one key but carrying another's: the builder itself refuses.
        other = self.other
        with self.assertRaisesRegex(ValueError, "signature is invalid"):
            self.make(sign=other.sign)
        # The same image under the other key verifies, with the other key's identity:
        # a signature alone proves nothing until the bootloader pins the key.
        theirs = phone_image.avb_verify(self.make(modulus=other.modulus, sign=other.sign), {"boot": IMAGE})
        self.assertNotEqual(theirs["key_sha256"], phone_image.avb_verify(v)["key_sha256"])

    def test_slot_metadata_checks_every_partition_and_chain(self):
        parts = {name: (IMAGE + name.encode(), SALT) for name in
                 ("boot", "init_boot", "vendor_boot", "dtbo", "recovery")}
        images = {name: image for name, (image, _) in parts.items()}
        chains = {"vbmeta_system": (2, self.other.modulus)}
        blob = phone_image.avb_vbmeta_partitions(parts, self.key.modulus, self.key.sign, 16, chains=chains)
        def verify(data=blob, slot=images, owner=self.key.modulus, floor=16, links=chains):
            return phone_image.avb_verify_slot(data, slot, owner_key=owner, rollback_floor=floor, chains=links)

        self.assertEqual(len(verify()["descriptors"]), 6)
        # Swapped A/B image, truncation, and a malicious trailing image all fail.
        for name, original in images.items():
            for changed in (original[:-1], original + b"tail", b"X" + original[1:]):
                with self.assertRaises(ValueError):
                    verify(slot=dict(images, **{name: changed}))
        with self.assertRaisesRegex(ValueError, "exactly"):
            verify(slot={k: v for k, v in images.items() if k != "dtbo"})
        with self.assertRaisesRegex(ValueError, "pinned owner"):
            verify(owner=self.other.modulus)
        with self.assertRaisesRegex(ValueError, "below"):
            verify(floor=17)
        for wrong in ({}, {"vbmeta_system": (3, self.other.modulus)}, {"vbmeta_system": (2, self.key.modulus)}):
            with self.assertRaises(ValueError):
                verify(links=wrong)
        # Fully signed but incomplete metadata cannot pass a complete slot policy.
        partial = phone_image.avb_vbmeta_partitions({"boot": parts["boot"]}, self.key.modulus, self.key.sign, 16)
        with self.assertRaises(ValueError):
            verify(data=partial)

    def test_slot_rejects_ambiguous_partition_and_chain_names(self):
        cases = [
            ({"boot_a": (IMAGE, SALT)}, {}),
            ({"boot": (IMAGE, SALT)}, {"boot": (2, self.other.modulus)}),
            ({"boot": (IMAGE, SALT)}, {"vbmeta_system": (0, self.other.modulus)}),
            ({"boot": (IMAGE, SALT)}, {"vbmeta_system": (2, self.other.modulus), "vbmeta_vendor": (2, self.key.modulus)}),
        ]
        for partitions, chains in cases:
            with self.assertRaises(ValueError):
                phone_image.avb_vbmeta_partitions(partitions, self.key.modulus, self.key.sign, 16, chains=chains)

    def test_signed_disabled_or_malformed_descriptors_are_rejected(self):
        image = self.make()
        auth_size, = struct.unpack_from(">Q", image, 12)
        start = 256 + auth_size
        def resign(changed):
            header = bytes(changed[:256])
            auxiliary = bytes(changed[start:])
            auth = hashlib.sha256(header + auxiliary).digest() + self.key.sign(header + auxiliary)
            return header + auth.ljust(auth_size, b"\0") + auxiliary
        for offset, value in ((start + 16 + 52, 1), (start + 16 + 56, 1),
                              (start + 16 + 40, 255)):
            bad = bytearray(image)
            bad[offset] = value
            with self.assertRaises(ValueError):
                phone_image.avb_verify_slot(resign(bad), {"boot": IMAGE},
                                           owner_key=self.key.modulus, rollback_floor=7)
        disabled = bytearray(image)
        struct.pack_into(">I", disabled, 120, 2)
        with self.assertRaises(ValueError):
            phone_image.avb_verify_slot(resign(disabled), {"boot": IMAGE},
                                       owner_key=self.key.modulus, rollback_floor=7)

    def test_fogona_offline_preparation(self):
        import fogona_slot_vbmeta
        images = {name: IMAGE + name.encode() for name in fogona_slot_vbmeta.REQUIRED_PARTITIONS}
        child = phone_image.avb_vbmeta(IMAGE, self.other.modulus, self.other.sign, 13, SALT, "system")
        def prepare(slot=images, metadata=child, top=16, floor=16, system_floor=13, signer=self.key.sign):
            return fogona_slot_vbmeta.prepare_slot(slot, metadata, owner_key=self.key.modulus,
                system_key=self.other.modulus, sign=signer, rollback_index=top,
                rollback_floor=floor, system_floor=system_floor)

        blob, evidence = prepare()
        self.assertEqual(evidence["rollback_indices"], [16, 13])
        self.assertEqual(evidence["system_chain_location"], 2)
        self.assertEqual(evidence["vbmeta_sha256"], hashlib.sha256(blob).hexdigest())
        self.assertFalse(evidence["child_contents_verified"])
        for kwargs in (
            {"slot": {"boot": IMAGE}}, {"top": 15}, {"floor": 15}, {"system_floor": 12},
            {"system_floor": 14}, {"signer": self.other.sign}, {"metadata": child + b"unexpected"},
            {"metadata": phone_image.avb_vbmeta(IMAGE, self.key.modulus, self.key.sign, 13, SALT, "system")},
        ):
            with self.assertRaises(ValueError):
                prepare(**kwargs)

    def test_fogona_cli_only_publishes_a_complete_new_image(self):
        import fogona_slot_vbmeta
        child = phone_image.avb_vbmeta(IMAGE, self.other.modulus, self.other.sign, 13, SALT, "system")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in fogona_slot_vbmeta.REQUIRED_PARTITIONS:
                (root / f"{name}_a.img").write_bytes(IMAGE + name.encode())
            (root / "vbmeta_system_a.img").write_bytes(child)
            owner_pub = root / "owner.avbpubkey"
            owner_pub.write_bytes(phone_image.avb_public_key(self.key.modulus))
            system_pub = root / "system.avbpubkey"
            system_pub.write_bytes(phone_image.avb_public_key(self.other.modulus))
            output = root / "vbmeta_a.img"
            command = [sys.executable, str(ROOT / "tools/fogona_slot_vbmeta.py"), "--slot", "a",
                       "--inputs", str(root), "--owner-key", str(self.key.pem), "--owner-public-key",
                       str(owner_pub), "--system-public-key", str(system_pub), "--rollback-index",
                       "16", "--rollback-floor", "16", "--system-floor", "13", "--output", str(output)]
            result = subprocess.run(command, check=True, capture_output=True)
            evidence = json.loads(result.stdout)
            before = output.read_bytes()
            self.assertEqual(evidence["slot"], "a")
            self.assertEqual(evidence["vbmeta_sha256"], hashlib.sha256(before).hexdigest())
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertEqual(output.read_bytes(), before)
            command[3] = "b"
            command[-1] = str(root / "vbmeta_b.img")
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertFalse((root / "vbmeta_b.img").exists())

    @unittest.skipUnless(os.environ.get("VIOLET_AVBTOOL"), "pinned reference avbtool not supplied")
    def test_fogona_slot_is_compatible_with_reference_avbtool(self):
        import fogona_slot_vbmeta
        reference = Path(os.environ["VIOLET_AVBTOOL"])
        self.assertEqual(hashlib.sha256(reference.read_bytes()).hexdigest(),
                         "78a50c8620985709f2e131cf948dcd66ecc43f09ed735e09d75751a7e21e4eb8")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            images = {name: IMAGE + name.encode() for name in fogona_slot_vbmeta.REQUIRED_PARTITIONS}
            child = phone_image.avb_vbmeta(IMAGE, self.other.modulus, self.other.sign, 13, SALT, "system")
            blob, _ = fogona_slot_vbmeta.prepare_slot(images, child, owner_key=self.key.modulus,
                system_key=self.other.modulus, sign=self.key.sign, rollback_index=16,
                rollback_floor=16, system_floor=13)
            for name, data in dict(images, system=IMAGE, vbmeta=blob, vbmeta_system=child).items():
                (root / (name + ".img")).write_bytes(data)
            (root / "system.avbpubkey").write_bytes(phone_image.avb_public_key(self.other.modulus))
            subprocess.run([sys.executable, str(reference), "verify_image", "--image", str(root / "vbmeta.img"),
                            "--key", str(self.key.pem), "--expected_chain_partition",
                            f"vbmeta_system:2:{root / 'system.avbpubkey'}"], check=True, capture_output=True)
            subprocess.run([sys.executable, str(reference), "verify_image", "--image", str(root / "vbmeta_system.img"),
                            "--key", str(self.other.pem)], check=True, capture_output=True)

    def test_bad_arguments(self):
        for changes in (dict(image=b""), dict(rollback_index=-1), dict(rollback_index=1 << 64), dict(salt=b"short"),
                        dict(modulus=(1 << 1023) + 1)):
            with self.assertRaises(ValueError):
                self.make(**changes)
        with self.assertRaises(ValueError):
            phone_image.avb_verify(b"AVB0" + bytes(100))

    @unittest.skipUnless((FACTORY / "vbmeta.img").is_file() and (FACTORY / "boot.img").is_file(), "factory files not present")
    def test_the_factory_metadata_reads_the_same_way(self):
        boot = (FACTORY / "boot.img").read_bytes()
        said = phone_image.avb_verify((FACTORY / "vbmeta.img").read_bytes(), {"boot": boot})
        self.assertEqual(said["key_bits"], 2048)
        self.assertEqual(said["rollback_index_location"], 0)
        self.assertIn(("hash", "boot", 22202368), said["descriptors"])
        chains = [d for d in said["descriptors"] if d[0] == "chain"]
        self.assertEqual([(d[1], d[2]) for d in chains], [("vbmeta_system", 2)])
        system = phone_image.avb_verify((FACTORY / "vbmeta_system.img").read_bytes())
        # One Motorola key signs both and is the chained key.
        self.assertEqual(system["key_sha256"], said["key_sha256"])
        self.assertEqual(chains[0][3], said["key_sha256"])
        self.assertEqual(system["rollback_index"], said["rollback_index"])
        # A VioletOS boot image is not what Motorola signed.
        with self.assertRaisesRegex(ValueError, "boot does not match"):
            phone_image.avb_verify((FACTORY / "vbmeta.img").read_bytes(), {"boot": b"V" + boot[1:]})


def synthetic_v2(cmdline=b"bootopt=64S3,32S1,32S1 buildvariant=user"):
    """A small Android v2 boot image shaped like the XT2163DL's: kernel, ramdisk, a DTB."""
    page = 2048
    kernel, ramdisk, dtb = b"K" * 3000, b"R" * 1000, b"D" * 500
    header = bytearray(phone_image.V2_HEADER_SIZE)
    header[:8] = b"ANDROID!"
    struct.pack_into("<10I", header, 8, len(kernel), 0x40008000, len(ramdisk), 0x51b00000, 0, 0, 0x47880000, page, 2, 0)
    header[64:64 + len(cmdline)] = cmdline
    struct.pack_into("<I", header, 1644, phone_image.V2_HEADER_SIZE)
    struct.pack_into("<IQ", header, 1648, len(dtb), 0x47880000)
    body = b"".join(s + bytes(-len(s) % page) for s in (kernel, ramdisk, dtb))
    return phone_image.rebuild_v2(bytes(header).ljust(page, b"\0") + body, ramdisk, kernel=kernel)


class AArch64Boot(unittest.TestCase):
    """The boot image LK starts in AArch64 (targets/moto-g-pure/build64.py)."""
    IMAGE = b"\0" * 0x38 + b"ARM\x64" + bytes(range(256)) * 64

    def test_header_asks_lk_for_a_64_bit_kernel(self):
        import gzip
        stock = synthetic_v2()
        boot = phone_image.aarch64_v2(stock, b"ramdisk", self.IMAGE)
        self.assertEqual(struct.unpack_from("<I", boot, 12)[0], 0x40080000)
        line = boot[64:64 + 512].split(b"\0")[0]
        self.assertEqual(line, b"bootopt=64S3,32N2,64N2 buildvariant=user")
        page, kernel_size = struct.unpack_from("<I", boot, 36)[0], struct.unpack_from("<I", boot, 8)[0]
        self.assertEqual(gzip.decompress(boot[page:page + kernel_size]), self.IMAGE)
        # Everything else the stock header said stays: load addresses, page size, version.
        for offset in (20, 32, 36, 40):
            self.assertEqual(boot[offset:offset + 4], stock[offset:offset + 4], offset)
        self.assertEqual(phone_image.v2_payload_length(boot) % page, 0)

    def test_only_an_arm64_image_is_taken(self):
        with self.assertRaises(ValueError):
            phone_image.aarch64_v2(synthetic_v2(), b"ramdisk", b"\0" * 4096)

    def test_a_command_line_without_bootopt_gets_one(self):
        boot = phone_image.set_bootopt(synthetic_v2(b"buildvariant=user"), b"64S3,32N2,64N2")
        self.assertEqual(boot[64:64 + 512].split(b"\0")[0], b"bootopt=64S3,32N2,64N2 buildvariant=user")

    def test_storage_layout_is_the_32_bit_builds(self):
        image = phone_image.handset_storage(b"boot" * 1000, 0x140000)
        marker = 16 * 1024 ** 2
        self.assertTrue(image[marker:marker + 512].startswith(b"VioletOS XT2163DL boot_b storage v1\n"))
        history = marker + 512 + 1024 ** 2
        self.assertTrue(image[history:].startswith(b"VioletOS boot history v1\n"))
        self.assertTrue(image[history + 1536:].startswith(b"VioletOS catalog banks v1\n"))
        # The size services/usb-diagnostics/host/moto-flash and storage_volume.rs expect.
        self.assertEqual(len(image), 20450816)
        with self.assertRaises(ValueError):
            phone_image.handset_storage(bytes(16 * 1024 ** 2 + 1))

    @unittest.skipUnless((FACTORY / "boot.img").is_file(), "no XT2163DL factory boot.img")
    def test_factory_header_keeps_its_fields(self):
        stock = (FACTORY / "boot.img").read_bytes()
        boot = phone_image.aarch64_v2(stock, b"ramdisk", self.IMAGE)
        self.assertEqual(boot[64:64 + 512].split(b"\0")[0], b"bootopt=64S3,32N2,64N2 buildvariant=user")
        for offset in (20, 32, 36, 40, 44):
            self.assertEqual(boot[offset:offset + 4], stock[offset:offset + 4], offset)


class FogonaBootV4Tests(unittest.TestCase):
    @staticmethod
    def _load_fogona_build():
        import importlib.util
        spec = importlib.util.spec_from_file_location(
            "fogona_build_under_test", ROOT / "targets/moto-g-play-2024/build.py"
        )
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_pack_boot_v4_with_ramdisk_and_empty_init_boot_stub(self):
        fb = self._load_fogona_build()
        kernel = b"K" * 5000
        ramdisk = b"R" * 4100
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "boot.img"
            fb.pack_boot_v4(kernel, out, ramdisk_bytes=ramdisk)
            data = out.read_bytes()
            self.assertEqual(len(data), phone_image.v4_payload_length(data))
            self.assertEqual(len(data), 4096 + 8192 + 8192)
            k_sz, r_sz, os_ver, hdr_sz = struct.unpack_from("<4I", data, 8)
            self.assertEqual((k_sz, r_sz, os_ver, hdr_sz), (5000, 4100, 0, phone_image.V4_HEADER_SIZE))
            self.assertEqual(struct.unpack_from("<I", data, 40)[0], 4)
            self.assertEqual(data[4096:4096 + 5000], kernel)
            self.assertEqual(data[4096 + 8192:4096 + 8192 + 4100], ramdisk)

            stub = Path(d) / "empty_init_boot.img"
            fb.pack_empty_init_boot_v4(stub)
            sdata = stub.read_bytes()
            self.assertEqual(len(sdata), 4096)
            self.assertEqual(sdata[:8], b"ANDROID!")
            self.assertEqual(struct.unpack_from("<4I", sdata, 8), (0, 0, 0, 1584))
            self.assertEqual(struct.unpack_from("<I", sdata, 40)[0], 4)
            self.assertEqual(sdata[1584:], b"\0" * (4096 - 1584))

    def test_abl_dynamic_fdt_budget_and_96mib_ceiling(self):
        fb = self._load_fogona_build()
        self.assertEqual(fb.FOGONA_ABL_LEGACY_FDT_PA, 0x44bdf000)
        self.assertLessEqual(fb.abl_fdt_pa(2_009_545), 0x44bdf000)
        self.assertGreater(fb.abl_fdt_pa(0), fb.abl_fdt_pa(20 * 1024 * 1024))
        self.assertEqual(fb.resolve_initfs_layout("auto", 0x41100000), "image")
        self.assertEqual(fb.resolve_initfs_layout("auto", 0x44bdf000), "image")
        self.assertEqual(fb.resolve_initfs_layout("auto", 0x44bdf001), "ramdisk")
        self.assertEqual(fb.resolve_initfs_layout("ramdisk", 0x41100000), "ramdisk")
        with self.assertRaisesRegex(ValueError, "0x44bdf000"):
            fb.resolve_initfs_layout("image", 0x44bdf001)
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "too-big.img"
            with self.assertRaisesRegex(ValueError, "96 MiB"):
                fb.pack_boot_v4(bytes(fb.FOGONA_BOOT_V4_MAX_BYTES), out)


if __name__ == "__main__":
    unittest.main()
