"""Build signed full-system update (OTA) bundles.

A bundle is one 512-byte manifest sector, then the slot image zero-padded to
whole sectors. The manifest format is documented in
system/package-manager/ota.rs, which the supervisor uses to check it; it is
signed with the same keys and target tags as VPK2 packages
(image/packages/sign.py), so a developer image accepts bundles signed by its
build directory's developer key and a release image only release-signed ones.

The slot image is what the bootloader starts:

- fogona: the Android v4 boot image VioletOS's build writes (build/sel4/fogona/
  boot.img), validated for its v4 header, ARM64 magic, and FGIMAGE1 stamp.
- moto: the Android v2 boot image VioletOS's build writes (build/sel4/moto/
  boot.img) up to the end of its payload. The storage volume, boot history
  and catalog banks that follow it in boot_b are not part of a slot.
- qemu: a small container of the four files QEMU is started with (zImage,
  entry.bin, handoff.dtb, initfs.cpio), which tools/ota_boot.py (the QEMU
  model of a bootloader) unpacks:

      "VSL1" | count u32 | count x (name[16], offset u32, length u32) | data

  every file starting on a 512-byte boundary.

The manifest's version is the image's own: the supervisor carries the
VIOLET_SYSTEM_VERSION it was built with as a note (system/package-manager/
ota.rs, version_note), and once the phone runs the image that is its
rollback floor. A bundle whose --version differs from the note is refused,
so a release can never be labelled newer than the floor it installs.

    python3 tools/ota_bundle.py qemu -o build/ota/qemu.vota
    python3 tools/ota_bundle.py moto --version 2 -o build/ota/moto-v2.vota

With --owner-key and --owner-name the bundle is the phone's owner's own
build: the manifest has key ID 3 and carries the owner's public key and the
name of the Mac it comes from, and the phone installs it only once the
person has approved that manifest on its screen (ota.rs, OWNER_KEY_ID).

    python3 tools/ota_bundle.py fogona --owner-key key.pem --owner-name "Studio Mac" -o build/ota/own.vota
"""
import argparse
import hashlib
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "image/packages"))
sys.path.insert(0, str(ROOT / "tools"))
import sign  # noqa: E402

SECTOR = 512
MANIFEST = 128
SIGNED = 64
MAGIC = b"VOT1"
LAYOUT_QEMU = 1
LAYOUT_ANDROID = 2
LAYOUT_ANDROID_V4 = 3
LAYOUTS = (LAYOUT_QEMU, LAYOUT_ANDROID, LAYOUT_ANDROID_V4)
QEMU_FILES = ("zImage", "entry.bin", "handoff.dtb", "initfs.cpio")
CONTAINER = b"VSL1"
# ota.rs version_note: magic, version and its complement (u32 LE).
VERSION_NOTE = b"VIOLETSYSVER"
# usb_access.h FG_USB_TEST_MARK: a computer can answer this image's questions and
# see its passcode pad (VIOLET_TEST_USB_PROMPTS).
TEST_MARK = b"VIOLETUSBTESTIMAGE"
FGIMAGE_MAGIC = b"FGIMAGE1"
# ota.rs OWNER_KEY_ID and owner_block: a manifest that carries its own key.
OWNER_KEY_ID = 3
OWNER_MAGIC = b"OWN1"
OWNER_NAME = 24
OWNER_BLOCK = 224
OWNER_TARGETS = {LAYOUT_QEMU: "qemu", LAYOUT_ANDROID: "moto", LAYOUT_ANDROID_V4: "fogona"}


def pad(data):
    return bytes(data) + bytes(-len(data) % SECTOR)


def container(files):
    """The QEMU slot image: {name: bytes} in a VSL1 container."""
    names = list(files)
    if not names or len(names) > 20:
        raise ValueError("a slot container holds 1 to 20 files")
    header = bytearray(CONTAINER + struct.pack("<I", len(names)))
    offset = SECTOR
    table = []
    for name in names:
        raw = name.encode()
        if not raw or len(raw) > 16 or b"/" in raw or raw.startswith(b"."):
            raise ValueError(f"bad file name {name!r}")
        table.append((raw, offset, len(files[name])))
        offset += len(pad(files[name]))
    for raw, at, length in table:
        header += raw.ljust(16, b"\0") + struct.pack("<2I", at, length)
    if len(header) > SECTOR:
        raise ValueError("container header too large")
    body = bytearray(pad(header))
    for name in names:
        body += pad(files[name])
    return bytes(body)


def unpack(image):
    """{name: bytes} of a VSL1 container; ValueError if it is not one."""
    if len(image) < SECTOR or image[:4] != CONTAINER:
        raise ValueError("not a VioletOS QEMU slot container")
    count, = struct.unpack_from("<I", image, 4)
    if not 0 < count <= 20:
        raise ValueError("bad container file count")
    files = {}
    for i in range(count):
        raw, at, length = struct.unpack_from("<16s2I", image, 8 + 24 * i)
        name = raw.rstrip(b"\0").decode()
        if at % SECTOR or at < SECTOR or at + length > len(image) or not name or name in files:
            raise ValueError(f"bad container entry {name!r}")
        files[name] = bytes(image[at:at + length])
    return files


def qemu_image(directory):
    d = Path(directory)
    return container({name: (d / name).read_bytes() for name in QEMU_FILES})


def moto_image(boot):
    sys.path.insert(0, str(ROOT / "tools"))
    from phone_image import v2_payload_length
    data = Path(boot).read_bytes()
    return data[:v2_payload_length(data)]


FOGONA_BOOT_V4_MAX_BYTES = (96 * 1024 * 1024) - 4096
FGINITFS_MAGIC = b"FGINITFS"


def fogona_image(boot):
    """Validate and return a Fogona Android boot v4 slot image."""
    sys.path.insert(0, str(ROOT / "tools"))
    from phone_image import V4_PAGE_SIZE, v4_payload_length
    data = Path(boot).read_bytes()
    payload = data[:v4_payload_length(data)]
    if len(payload) > FOGONA_BOOT_V4_MAX_BYTES:
        raise ValueError(
            f"Fogona boot image ({len(payload)} bytes) exceeds 96 MiB slot + VOT1 tail ceiling "
            f"({FOGONA_BOOT_V4_MAX_BYTES} bytes)"
        )
    if len(payload) < V4_PAGE_SIZE + 104:
        raise ValueError("Fogona boot image kernel is truncated")
    kernel_size, ramdisk_size = struct.unpack_from("<2I", payload, 8)
    kernel = payload[V4_PAGE_SIZE:V4_PAGE_SIZE + kernel_size]
    if kernel[0x38:0x3c] != b"ARM\x64":
        raise ValueError("Fogona boot image kernel is missing ARM64 magic")
    if kernel[64:72] != FGIMAGE_MAGIC or kernel[72:104] == bytes(32):
        raise ValueError("Fogona boot image kernel is missing a valid FGIMAGE1 stamp")
    if ramdisk_size and len(kernel) >= 152 and kernel[104:112] == FGINITFS_MAGIC:
        ramdisk_off = V4_PAGE_SIZE + kernel_size + (-kernel_size % V4_PAGE_SIZE)
        ramdisk = payload[ramdisk_off:ramdisk_off + ramdisk_size]
        recorded_len, = struct.unpack_from("<Q", kernel, 112)
        if recorded_len != ramdisk_size or hashlib.sha256(ramdisk).digest() != kernel[120:152]:
            raise ValueError("Fogona boot image FGINITFS metadata does not match boot v4 ramdisk")
    return payload


def image_version(image):
    """The system version the image's supervisor was built with (its version
    notes, which must all agree); ValueError if it carries none."""
    found = set()
    at = image.find(VERSION_NOTE)
    while at >= 0:
        if at + 20 <= len(image):
            v, inverse = struct.unpack_from("<2I", image, at + 12)
            if v and inverse == v ^ 0xffffffff:
                found.add(v)
        at = image.find(VERSION_NOTE, at + 1)
    if not found:
        raise ValueError("the image carries no system version note (is it a VioletOS build?)")
    if len(found) > 1:
        raise ValueError(f"the image carries several system versions: {sorted(found)}")
    return found.pop()


def manifest(signer, version, layout, image, check_version=True):
    """The signed 512-byte manifest sector for `image`. Unless `check_version`
    is false (tests' deliberately wrong bundles), `version` must be the one
    the image was built with."""
    if not 0 < version < 1 << 32:
        raise ValueError("an OTA version is 1 or more")
    if check_version and image_version(bytes(image)) != version:
        raise ValueError(f"version {version} is not the image's own (built with VIOLET_SYSTEM_VERSION="
                         f"{image_version(bytes(image))})")
    if layout not in LAYOUTS or not image or len(image) >= 1 << 32:
        raise ValueError("bad layout or image")
    if signer.key_id == sign.RELEASE_KEY_ID and TEST_MARK in bytes(image):
        raise ValueError("this is a test image (VIOLET_TEST_USB_PROMPTS): the release key never signs one. Build it again without that")
    if (signer.target == sign.TARGETS["fogona"]) != (layout == LAYOUT_ANDROID_V4):
        raise ValueError("manifest layout does not match target")
    digest = hashlib.sha256(pad(image)).digest()
    signed = MAGIC + struct.pack("<2I", signer.key_id, version) + signer.target + struct.pack(
        "<4I", layout, len(image), 0, 0) + digest
    assert len(signed) == SIGNED
    return (signed + signer.signature(signed)).ljust(SECTOR, b"\0")


def bundle(signer, version, layout, image, check_version=True):
    return manifest(signer, version, layout, image, check_version) + pad(image)


def owner_manifest(private_pem, version, layout, image, name, check_version=True):
    """The 512-byte manifest sector of the owner's own build: `manifest` signed
    by the P-256 key in the file `private_pem`, with that key's public half and
    the Mac's `name` (printable ASCII, at most 24 characters) after it."""
    raw = name.encode("ascii", "replace")
    if len(raw) > OWNER_NAME or raw.decode() != name or not all(0x20 <= c <= 0x7e for c in raw):
        raise ValueError("the Mac's name must be at most 24 printable ASCII characters")
    if layout not in OWNER_TARGETS:
        raise ValueError("bad layout or image")
    point = sign.public_point(private_pem)
    signer = sign.Signer(OWNER_TARGETS[layout], OWNER_KEY_ID, {OWNER_KEY_ID: point}, private=private_pem)
    signed = manifest(signer, version, layout, image, check_version)[:MANIFEST]
    return (signed + OWNER_MAGIC + point + bytes([len(raw)]) + raw).ljust(SECTOR, b"\0")


def owner_block(sector):
    """(public key, name) of an owner's manifest sector; ValueError if it is not one."""
    if len(sector) < OWNER_BLOCK or fields(sector)[0] != OWNER_KEY_ID or sector[MANIFEST:MANIFEST + 4] != OWNER_MAGIC:
        raise ValueError("not an owner's manifest")
    point, length, name = bytes(sector[132:197]), sector[197], bytes(sector[198:222])
    if point[0] != 4 or length > OWNER_NAME or any(name[length:]) or any(sector[222:]) \
            or not all(0x20 <= c <= 0x7e for c in name[:length]):
        raise ValueError("malformed owner's manifest")
    return point, name[:length].decode()


def key_code(point):
    """What both screens show for an owner's public key (65 bytes): "XXXX-XXXX"."""
    digest = hashlib.sha256(point).hexdigest().upper()
    return f"{digest[:4]}-{digest[4:8]}"


def fields(sector):
    """(key_id, version, target, layout, image_len, digest) of a manifest sector."""
    if len(sector) < MANIFEST or sector[:4] != MAGIC:
        raise ValueError("not an OTA manifest")
    key_id, version, target, layout, length, r1, r2 = struct.unpack_from("<2I4s4I", sector, 4)
    if r1 or r2:
        raise ValueError("reserved manifest fields are not zero")
    return key_id, version, target, layout, length, bytes(sector[32:64])


def verify(data, keys, target):
    """Check a bundle as the phone will (signature, target, digest); returns its version.
    An owner's bundle is checked with the key it carries, not `keys`: the phone
    also needs the person's approval, which `owner_block` and `key_code` say what
    to show for. A caller that trusts only `keys` refuses key ID 3 first (ota_boot.py)."""
    key_id, version, tag, layout, length, digest = fields(data[:SECTOR])
    if layout not in LAYOUTS:
        raise ValueError("unsupported bundle layout")
    if tag != sign.TARGETS[target]:
        raise ValueError("bundle was signed for another target")
    if (tag == sign.TARGETS["fogona"]) != (layout == LAYOUT_ANDROID_V4):
        raise ValueError("bundle layout does not match target")
    if key_id == OWNER_KEY_ID:
        key = owner_block(data[:SECTOR])[0]
    elif key_id in keys:
        key = keys[key_id]
    else:
        raise ValueError("bundle is signed by a key this image does not trust")
    if not sign.openssl_verify(key, bytes(data[:SIGNED]), bytes(data[SIGNED:MANIFEST])):
        raise ValueError("bundle signature is invalid")
    if not version:
        raise ValueError("bundle version 0")
    image = data[SECTOR:SECTOR + len(pad(bytes(length)))]
    if len(image) != len(pad(bytes(length))) or hashlib.sha256(image).digest() != digest:
        raise ValueError("bundle image does not match its manifest")
    return version


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("target", choices=("qemu", "moto", "fogona"))
    p.add_argument("--version", type=int, help="security version of this system; must be the VIOLET_SYSTEM_VERSION "
                   "the image was built with (the default: read from the image)")
    p.add_argument("--image", help="QEMU image directory (default build/sel4/qemu), Moto boot.img (default build/sel4/moto/boot.img), "
                   "or Fogona boot.img (default build/sel4/fogona/boot.img)")
    p.add_argument("--owner-key", help="sign as the phone's owner with this P-256 private key (PEM) instead of the build's key")
    p.add_argument("--owner-name", help="with --owner-key: the Mac's name the phone shows (at most 24 ASCII characters)")
    p.add_argument("-o", "--output", required=True)
    a = p.parse_args(argv)
    if (a.owner_key is None) != (a.owner_name is None):
        p.error("--owner-key and --owner-name go together")
    if a.target == "qemu":
        image = qemu_image(a.image or ROOT / "build/sel4/qemu")
        layout = LAYOUT_QEMU
    elif a.target == "fogona":
        image = fogona_image(a.image or ROOT / "build/sel4/fogona/boot.img")
        from fogona_firmware import require_touch, touch_path, verify_touch
        from phone_image import V4_PAGE_SIZE
        kernel_size, = struct.unpack_from("<I", image, 8)
        verify_touch(image[V4_PAGE_SIZE:V4_PAGE_SIZE + kernel_size], require_touch(touch_path()))
        layout = LAYOUT_ANDROID_V4
    else:
        image = moto_image(a.image or ROOT / "build/sel4/moto/boot.img")
        layout = LAYOUT_ANDROID
    try:
        version = image_version(image)
        if a.version is not None and a.version != version:
            raise ValueError(f"--version {a.version} is not the image's own: it was built with VIOLET_SYSTEM_VERSION={version}")
    except ValueError as e:
        raise SystemExit(f"ota_bundle: {e}")
    a.version = version
    out = Path(a.output)
    if a.owner_key:
        try:
            sector = owner_manifest(a.owner_key, version, layout, image, a.owner_name)
        except ValueError as e:
            raise SystemExit(f"ota_bundle: {e}")
        data, keys = sector + pad(image), {}
        key = f"{OWNER_KEY_ID} (owner, code {key_code(owner_block(sector)[0])})"
    else:
        signer = sign.config(ROOT, a.target)
        try:
            data, keys = bundle(signer, version, layout, image), signer.keys
        except ValueError as e:
            raise SystemExit(f"ota_bundle: {e}")
        key = f"{signer.key_id} ({'release' if signer.release else 'developer'})"
    out.parent.mkdir(parents=True, exist_ok=True)
    verify(data, keys, a.target)
    out.write_bytes(data)
    print(f"{out}: {a.target} system version {a.version}, {len(image)} image bytes, key {key}"
          f", sha256 {hashlib.sha256(data).hexdigest()}")


if __name__ == "__main__":
    main()
