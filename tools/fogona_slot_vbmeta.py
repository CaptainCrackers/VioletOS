#!/usr/bin/env python3
"""Prepare owner-signed Fogona top-level AVB metadata entirely offline.

Each input file is the exact authenticated payload prefix for its named
slot partition. The child vbmeta is checked against an independently
pinned public key and rollback floor. This tool does not flash, enroll,
lock, or validate the child's hashtree-covered contents.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile

import phone_image

REQUIRED_PARTITIONS = ("boot", "init_boot", "vendor_boot", "dtbo", "recovery")
# Observed RETUS stock metadata; actual stored device floors must also be known.
REFERENCE_TOP_FLOOR = 16
REFERENCE_SYSTEM_FLOOR = 13


def read_public_modulus(path):
    raw = Path(path).read_bytes()
    if len(raw) < 8:
        raise ValueError("truncated AVB public key")
    bits, = struct.unpack_from(">I", raw)
    if bits not in phone_image.AVB_ALGORITHMS or len(raw) != 8 + bits // 4:
        raise ValueError("invalid AVB public key length")
    modulus = int.from_bytes(raw[8:8 + bits // 8], "big")
    if phone_image.avb_public_key(modulus) != raw:
        raise ValueError("invalid AVB public key encoding")
    return modulus


def prepare_slot(images, child, *, owner_key, system_key, sign, rollback_index,
                 rollback_floor, system_floor):
    """Check a complete slot and its signed child metadata, then sign the root."""
    if set(images) != set(REQUIRED_PARTITIONS) or any(not data for data in images.values()):
        raise ValueError("Fogona slot requires exactly its five nonempty payloads")
    if not REFERENCE_TOP_FLOOR <= rollback_floor <= rollback_index < 1 << 64:
        raise ValueError("top rollback index or floor is below the Fogona reference")
    if not REFERENCE_SYSTEM_FLOOR <= system_floor < 1 << 64:
        raise ValueError("system rollback floor is below the Fogona reference")
    child_info = phone_image.avb_verify(child)
    auth_size, aux_size = struct.unpack_from(">2Q", child, 12)
    if any(child[phone_image.AVB_HEADER + auth_size + aux_size:]):
        raise ValueError("vbmeta_system has unexpected trailing data")
    pinned_child = hashlib.sha256(phone_image.avb_public_key(system_key)).hexdigest()
    if child_info["key_sha256"] != pinned_child:
        raise ValueError("vbmeta_system signer does not match pinned system key")
    if child_info["flags"] or child_info["rollback_index_location"] != 0:
        raise ValueError("vbmeta_system has unexpected flags or rollback location")
    if child_info["rollback_index"] < system_floor:
        raise ValueError("vbmeta_system rollback index below the required floor")
    if any(d[0] == "chain" for d in child_info["descriptors"]):
        raise ValueError("nested system chains need an explicit verification policy")
    chains = {"vbmeta_system": (2, system_key)}
    partitions = {name: (image, os.urandom(32)) for name, image in images.items()}
    blob = phone_image.avb_vbmeta_partitions(partitions, owner_key, sign, rollback_index, chains=chains)
    info = phone_image.avb_verify_slot(blob, images, owner_key=owner_key,
                                       rollback_floor=rollback_floor, chains=chains)
    return blob, {
        "owner_key_sha256": info["key_sha256"],
        "system_key_sha256": pinned_child,
        "rollback_indices": [info["rollback_index"], child_info["rollback_index"]],
        "system_chain_location": 2,
        "payloads": {name: {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
                     for name, data in sorted(images.items())},
        "vbmeta_sha256": hashlib.sha256(blob).hexdigest(),
        "child_contents_verified": False,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--slot", choices=("a", "b"), required=True)
    parser.add_argument("--inputs", type=Path, required=True, help="exact PREFIX_<slot>.img payloads")
    parser.add_argument("--owner-key", type=Path, required=True, help="existing RSA private PEM used by OpenSSL")
    parser.add_argument("--owner-public-key", type=Path, required=True, help="pinned AVB public key")
    parser.add_argument("--system-public-key", type=Path, required=True, help="independently pinned system AVB public key")
    parser.add_argument("--rollback-index", type=int, required=True)
    parser.add_argument("--rollback-floor", type=int, required=True, help="confirmed top rollback floor")
    parser.add_argument("--system-floor", type=int, required=True, help="confirmed system rollback floor")
    parser.add_argument("--output", type=Path, required=True, help="new vbmeta image file; never overwrites")
    args = parser.parse_args()

    def read(partition):
        return (args.inputs / f"{partition}_{args.slot}.img").read_bytes()

    def sign(message):
        return subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(args.owner_key)],
                              input=message, capture_output=True, check=True).stdout

    try:
        blob, evidence = prepare_slot(
            {name: read(name) for name in REQUIRED_PARTITIONS}, read("vbmeta_system"),
            owner_key=read_public_modulus(args.owner_public_key),
            system_key=read_public_modulus(args.system_public_key), sign=sign,
            rollback_index=args.rollback_index, rollback_floor=args.rollback_floor,
            system_floor=args.system_floor,
        )
        # Publish only a complete output, and never replace a prior image.
        with tempfile.NamedTemporaryFile(dir=args.output.parent, prefix=".vbmeta-", delete=False) as output:
            temporary = Path(output.name)
            try:
                output.write(blob)
                output.flush()
                os.fsync(output.fileno())
                output.close()
                os.link(temporary, args.output)
            finally:
                output.close()
                temporary.unlink()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(json.dumps(dict(slot=args.slot, **evidence), indent=2))


if __name__ == "__main__":
    main()
