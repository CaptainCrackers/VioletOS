"""Rebuild Android boot images locally, including a stock v2 round-trip check."""
import hashlib
import re
import struct



# Size fields in Android boot_img_hdr_v2, in on-disk section order.
V2_SECTIONS = (("kernel", 8), ("ramdisk", 16), ("second", 24),
               ("recovery_dtbo", 1632), ("dtb", 1648))
V2_HEADER_SIZE = 1660
V4_HEADER_SIZE = 1584
V4_PAGE_SIZE = 4096


def rebuild_v2(stock, replacement=None, *, kernel=None):
    """Recompute layout, padding and the legacy ID from the unpacked sections."""
    if len(stock) < V2_HEADER_SIZE or stock[:8] != b"ANDROID!":
        raise ValueError("Expected a complete Android v2 header")
    page, version = struct.unpack_from("<II", stock, 36)
    header_size, = struct.unpack_from("<I", stock, 1644)
    if version != 2 or header_size != V2_HEADER_SIZE:
        raise ValueError("Expected boot header version 2 and size 1660")
    if page < header_size or page > len(stock) or page & (page - 1):
        raise ValueError("Invalid v2 page size")

    # Retain load addresses, command line, OS version and fixed-width fields.
    header = bytearray(stock[:header_size])
    body = bytearray()
    digest = hashlib.sha1()
    cursor = page
    for name, size_field in V2_SECTIONS:
        size, = struct.unpack_from("<I", stock, size_field)
        end = cursor + size
        next_page = end + (-end % page)
        if next_page > len(stock) or (name in ("kernel", "ramdisk") and not size):
            raise ValueError(f"Invalid v2 {name} extent")
        if name == "recovery_dtbo" and size:
            recorded, = struct.unpack_from("<Q", stock, 1636)
            if recorded != cursor:
                raise ValueError("Unexpected recovery DTBO offset")
            struct.pack_into("<Q", header, 1636, page + len(body))
        section = stock[cursor:end]
        cursor = next_page
        if name == "kernel" and kernel is not None:
            if not kernel:
                raise ValueError("Expected a nonempty kernel")
            section = kernel
        if name == "ramdisk" and replacement is not None:
            if not replacement:
                raise ValueError("Expected a nonempty ramdisk")
            section = replacement
        size_bytes = struct.pack("<I", len(section))
        header[size_field:size_field + 4] = size_bytes
        digest.update(section)
        digest.update(size_bytes)
        body.extend(section)
        body.extend(bytes(-len(section) % page))
    header[576:608] = digest.digest().ljust(32, b"\0")
    rebuilt = header.ljust(page, b"\0") + body
    if replacement is None and kernel is None:
        # Only a byte-identical payload can reuse the original partition trailer.
        if rebuilt != stock[:cursor]:
            raise ValueError("Regenerated v2 payload differs from the stock payload")
        rebuilt.extend(stock[cursor:])
    return bytes(rebuilt)


def v2_payload_length(image):
    """Bytes of an Android v2 boot image up to the end of its last section.

    This is what the bootloader reads of a boot partition, and so what a
    full-system update (tools/ota_bundle.py) puts in a slot: VioletOS's
    boot.img continues with the storage volume, boot history and catalog
    banks, which belong to boot_b and not to the slot image.
    """
    if len(image) < V2_HEADER_SIZE or image[:8] != b"ANDROID!":
        raise ValueError("Expected a complete Android v2 header")
    page, version = struct.unpack_from("<II", image, 36)
    if version != 2 or page < V2_HEADER_SIZE or page & (page - 1):
        raise ValueError("Expected boot header version 2 with a valid page size")
    cursor = page
    for _, size_field in V2_SECTIONS:
        size, = struct.unpack_from("<I", image, size_field)
        cursor += size + (-size % page)
    if cursor > len(image):
        raise ValueError("Boot image sections run past its end")
    return cursor


def v4_payload_length(image):
    """Bytes of an Android v4 boot image up to the end of its last section.

    Android boot_img_hdr_v4 uses a fixed 4096-byte page size with:
      header (1584 bytes, padded to 4096) | kernel | ramdisk | boot signature.
    """
    if len(image) < V4_PAGE_SIZE or image[:8] != b"ANDROID!":
        raise ValueError("Expected a complete Android v4 header")
    kernel_size, ramdisk_size, _os_version, header_size = struct.unpack_from("<4I", image, 8)
    header_version, = struct.unpack_from("<I", image, 40)
    signature_size, = struct.unpack_from("<I", image, 1580)
    if header_version != 4 or header_size != V4_HEADER_SIZE:
        raise ValueError("Expected boot header version 4 and size 1584")
    if kernel_size == 0:
        raise ValueError("Android v4 boot image has an empty kernel")
    cursor = V4_PAGE_SIZE
    for size in (kernel_size, ramdisk_size, signature_size):
        cursor += size + (-size % V4_PAGE_SIZE)
    if cursor > len(image):
        raise ValueError("Boot image sections run past its end")
    return cursor


# MediaTek LK reads `bootopt=` in the command line; its last field is the
# kernel's execution state. The stock image asks for 32-bit (64S3,32S1,32S1);
# this asks for a 64-bit kernel at EL2, the layout 64-bit MediaTek phones ship
# (targets/moto-g-pure/README.md, "AArch64 boot path": measured on the XT2163DL,
# with an arm64 Image.gz at kernel_addr 0x40080000).
AARCH64_BOOTOPT = b"64S3,32N2,64N2"
AARCH64_KERNEL_ADDR = 0x40080000


def set_bootopt(image, bootopt):
    """The v2 image with its command line's bootopt= replaced (put first). The
    header's id does not cover the command line, and LK does not check it."""
    image = bytearray(image)
    line = bytes(image[64:64 + 512]).split(b"\0")[0]
    words = [w for w in line.split(b" ") if w and not w.startswith(b"bootopt=")]
    line = b" ".join([b"bootopt=" + bootopt] + words)
    if len(line) >= 512:
        raise ValueError("command line too long")
    image[64:64 + 512] = line + bytes(512 - len(line))
    return bytes(image)


def aarch64_v2(stock, ramdisk, image):
    """A v2 boot image whose kernel LK starts in AArch64: `image` (an arm64
    Image: "ARM\\x64" at 0x38) gzip-compressed, loaded at 0x40080000, with
    the 64-bit bootopt. Everything else is the stock header's."""
    if len(image) < 64 or image[0x38:0x3c] != b"ARM\x64":
        raise ValueError("expected an arm64 Image")
    import gzip
    boot = bytearray(rebuild_v2(stock, ramdisk, kernel=gzip.compress(image, 9, mtime=0)))
    struct.pack_into("<I", boot, 12, AARCH64_KERNEL_ADDR)
    return set_bootopt(bytes(boot), AARCH64_BOOTOPT)


def handset_storage(image, catalog_limit=0x140000):
    """The rest of boot_b after the boot image (both handset builds): the
    storage marker at 16 MiB, the 1 MiB volume, the boot history and the two
    catalog banks (catalog_volume.rs BANK sectors each), all before the
    installed apps' extent at 20 MiB (storage_volume.rs)."""
    marker_offset = 16 * 1024 ** 2
    if len(image) > marker_offset:
        raise ValueError("boot payload overlaps the storage window")
    # Only the 1 MiB after this explicit slot-B marker belongs to the filesystem.
    marker = b"VioletOS XT2163DL boot_b storage v1\n".ljust(512, b"\0")
    image = image.ljust(marker_offset, b"\0") + marker + bytes(1024 ** 2)
    image += b"VioletOS boot history v1\n".ljust(512, b"\0") + bytes(1024)
    banks = 2 * (1 + catalog_limit // 512)
    image += b"VioletOS catalog banks v1\n".ljust(512, b"\0") + bytes(banks * 512)
    if len(image) > 20 * 1024 ** 2:
        raise ValueError("catalog banks overlap the installed apps (storage_volume.rs APPS)")
    return image


def factory_dtb(stock):
    """Extract the single MT6765 base tree from the pinned Motorola image."""
    if hashlib.sha256(stock).hexdigest() != "36adc5df15662da6140e14b81dbd2de4b0701164c2198f99608bee710d4dac0a":
        raise ValueError("expected the XT2163DL S3RHS32.20-42-13-2-3-2 factory boot image")
    page, version = struct.unpack_from("<II", stock, 36)
    start = page
    for field in (8, 16, 24, 1632):
        size, = struct.unpack_from("<I", stock, field)
        start += (size + page - 1) // page * page
    magic, total, _, entry_size, count, entries = struct.unpack_from(">6I", stock, start)
    assert version == 2 and magic == 0xd7b7ab1e and count == 1 and entry_size == 32
    size, offset = struct.unpack_from(">II", stock, start + entries)
    assert offset + size <= total and struct.unpack_from(">II", stock, start + offset) == (0xd00dfeed, size)
    return stock[start + offset:start + offset + size]


# --- Android Verified Boot metadata -----------------------------------------
# What a locked XT2163DL bootloader checks before it starts a boot image
# (docs/verified-boot.md): a vbmeta image, signed with RSA, whose hash
# descriptor gives the salted SHA-256 of the first `image_size` bytes of the
# boot partition. avb_verify reads the factory vbmeta the same way (the tests
# check Motorola's own signature with it); avb_vbmeta writes one for a
# VioletOS boot image and a key of the user's. No build uses it: the handset's
# bootloader is unlocked and checks nothing, and whether it would accept a
# user's key is not known from the factory files.
AVB_HEADER = 256
AVB_ALGORITHMS = {2048: 1, 4096: 2}  # SHA256_RSA2048, SHA256_RSA4096
# PKCS #1 v1.5 DigestInfo for SHA-256.
_SHA256_INFO = bytes.fromhex("3031300d060960864801650304020105000420")


def avb_public_key(modulus):
    """AVB's key format: bits, -1/n mod 2^32, n, R^2 mod n (the exponent is 65537)."""
    bits = modulus.bit_length()
    if bits not in AVB_ALGORITHMS:
        raise ValueError("an AVB key here is RSA-2048 or RSA-4096")
    size = bits // 8
    return struct.pack(">II", bits, -pow(modulus, -1, 1 << 32) % (1 << 32)) + \
        modulus.to_bytes(size, "big") + pow(2, 2 * bits, modulus).to_bytes(size, "big")


def _avb_pad(data, to):
    return bytes(data) + bytes(-len(data) % to)


def _avb_partition_name(partition):
    # AVB uses unsuffixed partition names for A/B partitions. Restrict the
    # names to the printable partition syntax used by VioletOS tooling.
    if not isinstance(partition, str) or not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", partition):
        raise ValueError("invalid AVB partition name")
    if partition.endswith(("_a", "_b")):
        raise ValueError("AVB A/B partition names must omit the slot suffix")
    return partition.encode("ascii")


def avb_hash_descriptor(image, salt, partition="boot"):
    name = _avb_partition_name(partition)
    if not image or len(salt) != 32:
        raise ValueError("AVB hash needs a nonempty image and a 32-byte salt")
    body = struct.pack(">Q32s4I60x", len(image), b"sha256", len(name), len(salt), 32, 0) + name + salt + \
        hashlib.sha256(salt + image).digest()
    body = _avb_pad(body, 8)
    return struct.pack(">QQ", 2, len(body)) + body


def avb_chain_descriptor(partition, location, modulus):
    name = _avb_partition_name(partition)
    if not 1 <= location < 32:
        raise ValueError("AVB chain rollback location must be 1 through 31")
    key = avb_public_key(modulus)
    body = _avb_pad(struct.pack(">3I64x", location, len(name), len(key)) + name + key, 8)
    return struct.pack(">QQ", 4, len(body)) + body


def avb_vbmeta_partitions(partitions, modulus, sign, rollback_index, *, chains=None):
    """Build signed top-level metadata for an explicit slot.

    partitions maps unsuffixed names to (exact authenticated bytes, 32-byte salt).
    chains maps names to (rollback location, RSA modulus). All names and chain
    locations must be unique. This writes metadata only, never a device.
    """
    chains = {} if chains is None else chains
    if not partitions or not 0 <= rollback_index < 1 << 64:
        raise ValueError("vbmeta needs partitions and a 64-bit rollback index")
    if set(partitions) & set(chains):
        raise ValueError("a partition cannot be both hashed and chained")
    locations = [location for location, _ in chains.values()]
    if len(locations) != len(set(locations)):
        raise ValueError("duplicate AVB chain rollback location")
    key = avb_public_key(modulus)
    size = modulus.bit_length() // 8
    descriptors = b"".join(avb_hash_descriptor(image, salt, name)
                           for name, (image, salt) in sorted(partitions.items()))
    descriptors += b"".join(avb_chain_descriptor(name, location, child)
                            for name, (location, child) in sorted(chains.items()))
    aux = _avb_pad(descriptors + key, 64)
    auth_size = 32 + size + (-(32 + size) % 64)
    header = b"AVB0" + struct.pack(
        ">2I2QI10QQ2I", 1, 0, auth_size, len(aux), AVB_ALGORITHMS[size * 8], 0, 32, 32, size,
        len(descriptors), len(key), len(descriptors) + len(key), 0, 0, len(descriptors), rollback_index, 0, 0)
    header = (header + b"VioletOS tools/phone_image.py".ljust(48, b"\0")).ljust(AVB_HEADER, b"\0")
    signature = sign(header + aux)
    if len(signature) != size:
        raise ValueError("the signature is not the key's size")
    vbmeta = header + _avb_pad(hashlib.sha256(header + aux).digest() + signature, 64) + aux
    avb_verify_slot(vbmeta, {name: image for name, (image, _) in partitions.items()},
                    owner_key=modulus, rollback_floor=rollback_index, chains=chains)
    return vbmeta


def avb_vbmeta(image, modulus, sign, rollback_index, salt, partition="boot"):
    """Compatibility wrapper for the existing single-partition generator."""
    return avb_vbmeta_partitions({partition: (image, salt)}, modulus, sign, rollback_index)


def avb_verify_slot(vbmeta, images, *, owner_key, rollback_floor, chains=None):
    """Verify signed top-level metadata against the supplied slot and pinned policy.

    Every hash must cover exactly the provided authenticated image prefix.
    Each chain declaration must match the expected location and public key.
    Independently verifying the child metadata and its partition contents is
    a separate required step before enrolling an owner key or flashing.
    """
    chains = {} if chains is None else chains
    if not images or not 0 <= rollback_floor < 1 << 64:
        raise ValueError("slot policy needs images and a valid rollback floor")
    for name in (*images, *chains):
        _avb_partition_name(name)
    if set(images) & set(chains):
        raise ValueError("invalid overlapping slot policy")
    locations = [location for location, _ in chains.values()]
    if len(locations) != len(set(locations)) or any(not 1 <= loc < 32 for loc in locations):
        raise ValueError("invalid slot chain rollback locations")
    said = avb_verify(vbmeta, images, strict=True)
    if said["key_sha256"] != hashlib.sha256(avb_public_key(owner_key)).hexdigest():
        raise ValueError("vbmeta signer does not match the pinned owner key")
    if said["flags"] != 0 or said["rollback_index_location"] != 0:
        raise ValueError("top-level vbmeta must enable verification at location zero")
    if said["rollback_index"] < rollback_floor:
        raise ValueError("vbmeta rollback index below the required floor")
    expected = [("hash", name, len(image)) for name, image in images.items()]
    expected += [("chain", name, location, hashlib.sha256(avb_public_key(child)).hexdigest())
                 for name, (location, child) in chains.items()]
    if sorted(said["descriptors"]) != sorted(expected):
        raise ValueError("vbmeta descriptors do not exactly match the slot policy")
    return said


def avb_verify(vbmeta, images=None, *, strict=False):
    """Check a vbmeta image's signature with the key it carries, and each hash
    descriptor whose partition is in `images`. Returns what it says: the key's
    SHA-256 (what a bootloader compares with its root of trust), rollback
    index and location, and descriptors. ValueError on any mismatch.
    A valid signature says only that the holder of that key signed it."""
    vbmeta = bytes(vbmeta)
    if len(vbmeta) < AVB_HEADER or vbmeta[:4] != b"AVB0":
        raise ValueError("not a vbmeta image")
    (major, minor, auth_size, aux_size, algorithm, hash_at, hash_size, sig_at, sig_size, key_at, key_size,
     _meta_at, _meta_size, desc_at, desc_size, rollback, flags, location) = struct.unpack_from(">2I2QI10QQ2I", vbmeta, 4)
    if major != 1 or algorithm not in AVB_ALGORITHMS.values() or len(vbmeta) < AVB_HEADER + auth_size + aux_size:
        raise ValueError("unsupported or truncated vbmeta")
    auth = vbmeta[AVB_HEADER:AVB_HEADER + auth_size]
    aux = vbmeta[AVB_HEADER + auth_size:AVB_HEADER + auth_size + aux_size]
    signed = vbmeta[:AVB_HEADER] + aux
    key = aux[key_at:key_at + key_size]
    if (hash_size != 32 or hash_at + 32 > len(auth) or sig_at + sig_size > len(auth)
            or len(key) != key_size or key_size < 8 or desc_at + desc_size > len(aux)
            or auth_size % 64 or aux_size % 64):
        raise ValueError("vbmeta blocks out of range")
    if strict and (minor != 0 or hash_at != 0 or sig_at != 32 or desc_at != 0
                   or key_at != desc_size or _meta_size != 0
                   or any(aux[key_at + key_size:]) or any(vbmeta[AVB_HEADER + auth_size + aux_size:])):
        raise ValueError("unsupported strict vbmeta layout")
    bits, = struct.unpack_from(">I", key)
    size = bits // 8
    if AVB_ALGORITHMS.get(bits) != algorithm or key_size != 8 + 2 * size or sig_size != size:
        raise ValueError("vbmeta key does not fit its algorithm")
    modulus = int.from_bytes(key[8:8 + size], "big")
    if key != avb_public_key(modulus):
        raise ValueError("vbmeta key is not well formed")
    digest = hashlib.sha256(signed).digest()
    if auth[hash_at:hash_at + 32] != digest:
        raise ValueError("vbmeta hash does not match")
    expected = b"\0\1" + b"\xff" * (size - 3 - len(_SHA256_INFO) - 32) + b"\0" + _SHA256_INFO + digest
    signature = int.from_bytes(auth[sig_at:sig_at + sig_size], "big")
    if signature >= modulus or pow(signature, 65537, modulus).to_bytes(size, "big") != expected:
        raise ValueError("vbmeta signature is invalid")
    descriptors, at, table = [], 0, aux[desc_at:desc_at + desc_size]
    while at < len(table):
        if at + 16 > len(table):
            raise ValueError("truncated vbmeta descriptor header")
        tag, length = struct.unpack_from(">QQ", table, at)
        body = table[at + 16:at + 16 + length]
        if len(body) != length or length % 8:
            raise ValueError("vbmeta descriptor out of range")
        at += 16 + length
        if tag == 2:
            if len(body) < 116:
                raise ValueError("truncated hash descriptor")
            image_size, algorithm_name, name_len, salt_len, digest_len, _flags = struct.unpack_from(">Q32s4I", body)
            if 116 + name_len + salt_len + digest_len > len(body):
                raise ValueError("hash descriptor fields out of range")
            name = body[116:116 + name_len].decode("ascii")
            if strict and (_flags or not image_size or salt_len != 32 or digest_len != 32
                           or any(body[56:116]) or any(body[116 + name_len + salt_len + digest_len:])):
                raise ValueError("unsupported strict hash descriptor")
            salt = body[116 + name_len:116 + name_len + salt_len]
            stored = body[116 + name_len + salt_len:116 + name_len + salt_len + digest_len]
            if algorithm_name.rstrip(b"\0") != b"sha256" or len(stored) != 32:
                raise ValueError("unsupported hash descriptor")
            if images and name in images:
                image = images[name]
                if len(image) < image_size or hashlib.sha256(salt + image[:image_size]).digest() != stored:
                    raise ValueError(f"{name} does not match its hash descriptor")
            descriptors.append(("hash", name, image_size))
        elif tag == 4:
            if len(body) < 76:
                raise ValueError("truncated chain descriptor")
            chain_location, name_len, chain_key_len = struct.unpack_from(">3I", body)
            if 76 + name_len + chain_key_len > len(body) or not name_len or not chain_key_len:
                raise ValueError("chain descriptor fields out of range")
            if strict and (not 1 <= chain_location < 32 or any(body[12:76])
                           or any(body[76 + name_len + chain_key_len:])):
                raise ValueError("unsupported strict chain descriptor")
            descriptors.append(("chain", body[76:76 + name_len].decode("ascii"), chain_location,
                                hashlib.sha256(body[76 + name_len:76 + name_len + chain_key_len]).hexdigest()))
        else:
            descriptors.append(({0: "property", 1: "hashtree", 3: "cmdline"}.get(tag, f"tag {tag}"),))
    for name in images or {}:
        if not any(d[:2] == ("hash", name) for d in descriptors):
            raise ValueError(f"vbmeta has no hash descriptor for {name}")
    return {"key_bits": bits, "key_sha256": hashlib.sha256(key).hexdigest(), "rollback_index": rollback,
            "rollback_index_location": location, "flags": flags, "descriptors": descriptors}
