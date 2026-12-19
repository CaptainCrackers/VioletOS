#!/usr/bin/env python3
"""Offline AVB evidence for the six Fogona A auxiliaries. No device access.

Supply AOSP avbtool.py from platform/external/avb tag android-15.0.0_r1
on PYTHONPATH, with OpenSSL on PATH. Source SHA-256:
78a50c8620985709f2e131cf948dcd66ecc43f09ed735e09d75751a7e21e4eb8
The result cannot authorize a repair or establish bootability.
"""
import argparse
import hashlib
import json
from pathlib import Path

import avbtool as avb
import fogona_repair as repair

METADATA = ('vbmeta', 'vbmeta_system')
PAYLOADS = set(repair.AUXILIARY) - set(METADATA)
# The keys sign every release. Require a complete set from one build.
JUNE = {('vbmeta', f'com.android.build.{part}.fingerprint'):
        b'motorola/fogona/fogona:13/U1TF34.100-35-14/98d43:user/release-keys'
        for part in ('boot', 'init_boot', 'vendor_boot', 'recovery', 'dtbo')}
JUNE['vbmeta_system', 'com.android.build.system.fingerprint'] = (
    b'motorola/fogona_g/msi:14/U1TF34M.100-35-14/1082f4:user/release-keys')

FEB = {('vbmeta', f'com.android.build.{part}.fingerprint'):
       b'motorola/fogona/fogona:13/U1TFS34.100-35-14-1-14/fdc32:user/release-keys'
       for part in ('boot', 'init_boot', 'vendor_boot', 'recovery', 'dtbo', 'vendor', 'vendor_dlkm', 'system_dlkm')}
for table, part in (('vbmeta', 'product'), ('vbmeta_system', 'system'), ('vbmeta_system', 'system_ext')):
    FEB[table, f'com.android.build.{part}.fingerprint'] = (
        b'motorola/fogona_g/msi:14/U1TFS34M.100-35-14-1-14/406269:user/release-keys')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def signed_metadata(raw):
    header = avb.AvbVBMetaHeader(raw[:256])
    start = 256 + header.authentication_data_block_size
    end = start + header.auxiliary_data_block_size
    require(header.algorithm_type == 1 and header.flags == 0 and header.public_key_size == 520
            and end <= len(raw) and not any(raw[end:]), 'Unexpected RSA2048 metadata layout or flags')
    require(avb.verify_vbmeta_signature(header, raw[:end]), 'Invalid AVB digest or signature')
    aux = raw[start:end]
    key = aux[header.public_key_offset:header.public_key_offset + header.public_key_size]
    descriptors = avb.parse_descriptors(aux[header.descriptors_offset:
                                            header.descriptors_offset + header.descriptors_size])
    require(all(getattr(d, 'flags', 0) == 0 for d in descriptors), 'Unexpected AVB descriptor flags')
    return key, header, descriptors


def chain(images):
    key, top, descriptors = signed_metadata(images['vbmeta'])
    child_key, system, child_descriptors = signed_metadata(images['vbmeta_system'])
    links = [d for d in descriptors if isinstance(d, avb.AvbChainPartitionDescriptor)]
    require(len(links) == 1 and links[0].partition_name == 'vbmeta_system'
            and links[0].public_key == child_key and links[0].rollback_index_location == 2,
            'Unrecognized vbmeta_system chain')
    names = {}
    for table, entries in (('vbmeta', descriptors), ('vbmeta_system', child_descriptors)):
        for d in entries:
            if isinstance(d, avb.AvbPropertyDescriptor):
                names.setdefault((table, d.key), []).append(d.value)
    return key, child_key, descriptors, names, dict(
        root_key_sha256=sha(key), system_key_sha256=sha(child_key),
        rollback_indices=[top.rollback_index, system.rollback_index],
        system_chain_rollback_location=links[0].rollback_index_location,
        signatures_verified=list(METADATA), all_descriptor_flags_zero=True,
        unchecked_hashtrees=sorted(d.partition_name for d in descriptors + child_descriptors
                                  if isinstance(d, avb.AvbHashtreeDescriptor)))


def hash_matches(data, desc):
    require(desc.hash_algorithm == 'sha256' and len(desc.digest) == 32
            and 0 < desc.image_size <= len(data), 'Invalid signed hash extent')
    return hashlib.sha256(desc.salt + data[:desc.image_size]).digest() == desc.digest


def verify_payload(data, desc, signed):
    require(hash_matches(data, desc), f'{desc.partition_name} differs from signed hash')
    # The footer is not signed. Require zero gaps and the same descriptors
    # as the signed root instead of trusting the embedded unsigned hashes.
    footer = avb.AvbFooter(data[-64:])
    start = footer.vbmeta_offset
    end = start + footer.vbmeta_size
    require(footer.encode() == data[-64:] and footer.original_image_size == desc.image_size
            and desc.image_size <= start < end <= len(data)-64
            and not any(data[desc.image_size:start]) and not any(data[end:-64]),
            'Invalid AVB footer bounds or unexplained nonzero padding')
    blob = data[start:end]
    header = avb.AvbVBMetaHeader(blob[:256])
    require(header.encode() == blob[:256] and not header.flags and not header.algorithm_type
            and header.authentication_data_block_size == header.descriptors_offset == 0
            and 256 + header.auxiliary_data_block_size == len(blob), 'Unexpected footer metadata')
    stop = 256 + header.descriptors_size
    descriptors = avb.parse_descriptors(blob[256:stop])
    hashes = [d.encode() for d in descriptors if isinstance(d, avb.AvbHashDescriptor)]
    require(hashes == [desc.encode()] and all(d.encode() in signed for d in descriptors)
            and b''.join(d.encode() for d in descriptors) == blob[256:stop] and not any(blob[stop:]),
            'Unsigned footer disagrees with signed metadata')
    return dict(signed_payload_bytes=desc.image_size, signed_payload_sha256=sha(data[:desc.image_size]),
                full_partition_sha256=sha(data), unsigned_footer_descriptors_match=True)


def require_june(names):
    for name, value in JUNE.items():
        require(names.get(name) == [value], f'{name[1]} is not the reviewed {repair.JUNE_BUILD} release')


def analyze(directory, serial, firmware, stock=False):
    """stock also requires Android's own signed boot image on A."""
    report = json.loads((directory / 'report.json').read_text())
    require(report['serial'] == serial, 'Wrong backup serial')
    images = {}
    for name in (*repair.AUXILIARY, 'boot'):
        part = name + '_a'
        data = (directory / (part + '.before.bin')).read_bytes()
        backup = report['backups'][part]
        require(len(data) == backup['bytes'] and sha(data) == backup['sha256'],
                f'{part} backup changed')
        images[name] = data
    ref_key, ref_child, _, _, reference = chain(repair.factory_images(firmware))
    key, child, descriptors, names, source = chain(images)
    require((key, child) == (ref_key, ref_child), 'AVB keys differ from the pinned factory ZIP')
    if not stock and all(names.get(k) == [v] for k, v in FEB.items()):
        build = repair.FEB_BUILD
    else:
        require_june(names)
        build = repair.JUNE_BUILD
    hashes = [d for d in descriptors if isinstance(d, avb.AvbHashDescriptor)]
    lookup = {d.partition_name: d for d in hashes}
    require(len(hashes) == len(lookup) and set(lookup) == PAYLOADS | {'boot'},
            'Unexpected signed hash descriptor set')
    signed = {d.encode() for d in descriptors}
    source['payloads'] = {p: verify_payload(images[p], lookup[p], signed) for p in sorted(PAYLOADS | ({'boot'} if stock else set()))}
    source['boot_matches_stock_hash'] = hash_matches(images['boot'], lookup['boot'])
    return dict(serial=serial, factory_zip_sha256=repair.FACTORY_SHA256, reference=reference,
                build=build, slot_a=source, keys_match=True, scope='AVB auxiliaries only. No bootability verdict.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--audit', type=Path, required=True)
    parser.add_argument('--serial', required=True)
    parser.add_argument('--firmware', type=Path, required=True)
    args = parser.parse_args()
    try:
        print(json.dumps(analyze(args.audit, args.serial, args.firmware), indent=2))
    except Exception as exc:
        parser.exit(1, f'AVB evidence failed: {exc}\n')


if __name__ == '__main__':
    main()
