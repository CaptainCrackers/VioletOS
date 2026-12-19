#!/usr/bin/env python3
"""Offline evidence for the two observed RETUS MBN v6 layouts. Never authorizes a flash.

Compare OEM certificates and QTI issuers with the pinned ZIP. Verify the
historical chain at build date, not revocation status, fuses or current validity.
The Motorola label and outer padding are outside the ELF signature.
"""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess
import tempfile

import fogona_repair as repair
from fogona_recover import verified_backup


def check(condition, message):
    if not condition:
        raise ValueError(message)


def segments(data):
    check(data[:4] == b'\x7fELF' and data[4] in (1, 2) and data[5] == 1, 'Unexpected ELF')
    wide = data[4] == 2
    offset = struct.unpack_from('<Q' if wide else '<I', data, 32 if wide else 28)[0]
    size, count = struct.unpack_from('<HH', data, 54 if wide else 42)
    check(3 <= count <= 64 and size == (56 if wide else 32), 'Unexpected header table')
    result = []
    for i in range(count):
        p = struct.unpack_from('<II6Q' if wide else '<8I', data, offset + size * i)
        start, length = (p[2], p[5]) if wide else (p[1], p[4])
        check(not length or start + length <= len(data), 'Out of bounds segment')
        result.append((start, length))
    check(result[0] == (0, offset + count * size) and result[1][0] == 4096, 'Unexpected hash offset')
    return result


def certificates(chain):
    result = []
    for _ in range(3):
        check(chain[:2] == b'\x30\x82', 'Missing DER certificate')
        end = 4 + int.from_bytes(chain[2:4], 'big')
        check(end <= len(chain), 'Short certificate')
        result.append(chain[:end])
        chain = chain[end:]
    check(chain == b'\xff' * len(chain), 'Unknown certificate padding')
    return result


def parse(data):
    parts = segments(data)
    start, length = parts[1]
    raw = data[start:start + length]
    fields = struct.unpack_from('<12I', raw)
    _, version, qs, qc, total, table, _, oem_sig, _, oc, qm, om = fields
    check(version == 6 and table == 48 * len(parts) and om == 120 and oem_sig == 256
          and (qs, qc, qm, oc) in ((0, 0, 0, 6144), (256, 6144, 120, 12288)),
          'Unsupported MBN header')
    h = 48 + qm + om
    check(h + total <= length, 'Truncated MBN')
    for i, (offset, size) in enumerate(parts):
        digest = bytes(48) if i == 1 or not size else hashlib.sha384(data[offset:offset+size]).digest()
        check(digest == raw[h+48*i:h+48*(i+1)], f'ELF segment {i} digest mismatch')
    end = h + table
    signers = {}
    for name, sig_len, chain_len in [('qti', qs, qc), ('oem', oem_sig, oc)]:
        if not sig_len:
            continue
        # Each authority signs its own lengths and metadata. The other
        # authority's fields are represented by zeroes in the signed message.
        message = bytearray(raw[:h + table])
        if name == 'qti':
            message[28:32] = message[36:40] = bytes(4)
            message[48+qm:h] = bytes(om)
        else:
            message[8:16] = bytes(8)
            message[48:48+qm] = bytes(qm)
        sig = raw[end:end+sig_len]
        end += sig_len
        signers[name] = (message, sig, certificates(raw[end:end+chain_len]))
        end += chain_len
    check(end <= length and raw[end:] == b'\xff' * (length-end), 'Unknown MBN trailing bytes')
    return parts, signers


def openssl(*args, data=None):
    return subprocess.run(['openssl', *args], input=data, stdout=subprocess.PIPE, check=True).stdout


def verify(data, reference, directory, build=repair.JUNE_BUILD):
    feb = build == repair.FEB_BUILD
    check(feb or build == repair.JUNE_BUILD, 'Unsupported MBN build')
    date = (2026, 2, 19) if feb else (2025, 6, 18)
    when = datetime.datetime(*date, tzinfo=datetime.timezone.utc)
    parts, signers = parse(data)
    _, pinned = parse(reference)
    check(signers.keys() == pinned.keys(), 'Different signer set')
    metadata = 48 + int.from_bytes(data[4136:4140], 'little') + 120
    check(data[4144:4096+metadata] == reference[4144:4096+metadata], 'Different signer metadata')
    chain_results = {}
    for name, (message, signature, chain) in signers.items():
        trusted = pinned[name][2]
        check(chain[1:] == trusted[1:] and (name == 'qti' or chain[0] == trusted[0]),
              'Certificate differs from reference trust anchors')
        for filename, cert in zip(('leaf', 'issuer', 'root'), chain):
            (directory / filename).write_bytes(openssl('x509', '-inform', 'DER', data=cert))
        validation = subprocess.run(['openssl', 'verify', '-attime', str(int(when.timestamp())),
                                     '-CAfile', directory/'root', '-untrusted', directory/'issuer',
                                     directory/'leaf'], capture_output=True)
        if validation.returncode:
            check(chain == trusted and b'certificate has expired' in
                  (validation.stdout + validation.stderr).lower(),
                  'Unverified historical certificate chain')
            chain_results[name] = 'FAILED: expired at reference date, exact pinned leaf'
        else:
            check(validation.stdout.rstrip().endswith(b': OK'), 'Unexpected verification output')
            chain_results[name] = 'verified at reference date'
        (directory/'key').write_bytes(openssl('x509', '-in', directory/'leaf', '-pubkey', '-noout'))
        (directory/'sig').write_bytes(signature)
        openssl('dgst', '-sha256', '-verify', directory/'key', '-signature', directory/'sig',
                '-sigopt', 'rsa_padding_mode:pss', '-sigopt', 'rsa_pss_saltlen:32', data=message)
    cursor = 0
    for offset, size in sorted(parts):
        if size:
            check(not any(data[cursor:offset]), 'Nonzero ELF gap')
            cursor = max(cursor, offset + size)
    check(cursor <= len(data)-1024 and data[cursor:-1024] == b'\xff' * (len(data)-1024-cursor),
          'Unexpected image padding')
    suffix = (rb'260219(?:-U1TFS34\.100-35-14-1-14-fdc32)?' if feb else
              rb'250618(?:-U1TF34\.100-35-14-98d43)?')
    label = re.fullmatch(rb'BEGIN BUILD SIGNATURE\0(MBM-3\.0-fogona-[0-9a-f]+-' + suffix +
                         rb')\0END BUILD SIGNATURE\0+', data[-1024:])
    check(label and not any(data[-896:]), 'Unexpected unsigned Motorola trailer')
    return dict(label=label[1].decode(), historical_chain=chain_results, verified_signatures=sorted(signers),
                different_leaf=[n for n in signers if signers[n][2][0] != pinned[n][2][0]],
                program_headers=len(parts), sha256=hashlib.sha256(data).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--audit', type=Path, required=True)
    parser.add_argument('--firmware', type=Path, required=True)
    parser.add_argument('--build', choices=(repair.JUNE_BUILD, repair.FEB_BUILD), default=repair.JUNE_BUILD)
    args = parser.parse_args()
    report = json.loads((args.audit/'report.json').read_bytes())
    images = repair.factory_images(args.firmware)
    entries = {p['name']: p for p in report['parts']}
    evidence = {}
    with tempfile.TemporaryDirectory() as tmp:
        for part in repair.BOOTLOADERS:
            data = verified_backup(args.audit, report, entries[part + '_a'])
            evidence[part] = verify(data, images[part], Path(tmp), args.build)
    print(json.dumps(dict(serial=report['serial'], authority='offline evidence only',
                          historical_chain_date='2026-02-19' if args.build == repair.FEB_BUILD else '2025-06-18', parts=evidence), indent=2))


if __name__ == '__main__':
    main()
