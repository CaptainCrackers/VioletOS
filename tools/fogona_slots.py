"""Decode the slot LUN partition tables and UFS boot units from a RAM audit.

ABL switches slots by swapping type GUIDs between every _a/_b pair and then
selecting a UFS boot unit. It skips a pair whose peer lacks the inactive GUID
and still reports success, so check the live tables before any activation.
"""
import struct
import uuid
import zlib

from fogona_repair import RepairError

LUNS = (1, 2, 3, 5)
HEAD, TAIL = 6, 8
DESCRIPTORS = 128
INACTIVE = '77036cd4-03d5-42bb-8ed1-37e5a88baa34'
XBL = ('xbl', 'xbl_config')


def page_id(index, block=0):
    return 1 + index * 16 + block


def header(block, at):
    size, crc = struct.unpack_from('<II', block, 12)
    if block[:8] != b'EFI PART' or size != 92 or zlib.crc32(block[:16] + bytes(4) + block[20:92]) != crc:
        raise RepairError('Invalid GPT header.')
    current, peer, first, last = struct.unpack_from('<4Q', block, 24)
    table, count, width, table_crc = struct.unpack_from('<QIII', block, 72)
    if current != at or width != 128 or not 1 <= count <= 128:
        raise RepairError('Unsupported GPT geometry.')
    return dict(peer=peer, first=first, last=last, table=table, count=count, crc=table_crc)


def parse_gpt(head, tail):
    """Both copies of one LUN. Returns {name: entry} in 4 KiB blocks."""
    if len(head) != HEAD * 4096 or len(tail) != TAIL * 4096:
        raise RepairError('Short GPT read.')
    main = header(head[4096:8192], 1)
    end = main['peer']
    copy = header(tail[-4096:], end)
    start = end - TAIL + 1
    size = main['count'] * 128
    tables = []
    for source, base, entry in ((head, 0, main), (tail, start, copy)):
        offset = (entry['table'] - base) * 4096
        table = source[offset:offset + size] if offset >= 0 else b''
        if len(table) != size or zlib.crc32(table) != entry['crc']:
            raise RepairError('Invalid GPT entry table.')
        tables.append(table)
    if copy['peer'] != 1 or tables[0] != tables[1] or any(main[k] != copy[k] for k in ('first', 'last', 'count')):
        raise RepairError('Primary and backup GPT disagree.')
    found = {}
    for i in range(0, size, 128):
        e = tables[0][i:i + 128]
        if not any(e[:16]):
            continue
        name = e[56:128].decode('utf-16le').rstrip('\0')
        first, last = struct.unpack_from('<QQ', e, 32)
        if not main['first'] <= first <= last <= main['last'] or name in found:
            raise RepairError(f'Invalid or duplicate GPT entry {name}.')
        found[name] = dict(type=str(uuid.UUID(bytes_le=e[:16])), first=first, blocks=last - first + 1, attr=e[54])
    used = sorted((e['first'], e['first'] + e['blocks']) for e in found.values())
    if any(a[1] > b[0] for a, b in zip(used, used[1:])):
        raise RepairError('Overlapping GPT entries.')
    return found


def boot_units(page):
    """Device descriptor then units 0..7, 64 bytes each. Zero length means unread."""
    device = page[:64]
    units = {}
    for lun in range(8):
        d = page[64 * (lun + 1):64 * (lun + 2)]
        if d[0] >= 6 and d[1] == 2 and d[2] == lun and d[3]:
            units[lun] = dict(boot_id=d[4], write_protect=d[5])
    return dict(boot_enable=device[8] if device[0] > 8 and device[1] == 0 else None, units=units)


def read_map(read):
    """read(id, count) returns consecutive 4 KiB pages from the RAM reader."""
    luns = {}
    for i, lun in enumerate(LUNS):
        luns[str(lun)] = parse_gpt(read(page_id(i), HEAD), read(page_id(i, HEAD), TAIL))
    return dict(luns=luns, ufs=boot_units(read(DESCRIPTORS, 1)))


def switch_problems(before, after):
    """Compare the live tables after A to B with the ones approved before it."""
    problems = []

    def fixed(table):
        return {name: {k: v for k, v in entry.items() if k != 'attr'} for name, entry in table.items()}
    for lun in ('1', '2'):
        if fixed(after['luns'][lun]) != fixed(before['luns'][lun]):
            problems.append(f'Boot unit table {lun} changed')
    was_a, was_b, now_a, now_b = (table['luns'][n] for table in (before, after) for n in ('3', '5'))
    if [set(now_a), set(now_b)] != [set(was_a), set(was_b)]:
        return problems + ['Partition list changed']
    for name, entry in now_a.items():
        other = now_b.get(name[:-2] + '_b') if name.endswith('_a') else None
        if other and (entry['type'], other['type']) != (INACTIVE, was_a[name]['type']):
            problems.append(f'{name[:-2]} types were not swapped')
    for now, was in ((now_a, was_a), (now_b, was_b)):
        problems += [f'{name} moved' for name in now
                     if (now[name]['first'], now[name]['blocks']) != (was[name]['first'], was[name]['blocks'])]
    return problems


def swap_issues(slots):
    """Reasons a switch from A to B would be incomplete. Empty when ready."""
    issues = []
    xbl_a, xbl_b, main_a, main_b = (slots['luns'][str(n)] for n in LUNS)
    for side, table in (('a', xbl_a), ('b', xbl_b)):
        for part in XBL:
            entry = table.get(f'{part}_{side}')
            if entry is None or entry['type'] == INACTIVE:
                issues.append(f'{part}_{side} is missing or inactive on its boot unit')
    for part in XBL:
        a, b = xbl_a.get(part + '_a'), xbl_b.get(part + '_b')
        if a and b and (a['type'], a['blocks']) != (b['type'], b['blocks']):
            issues.append(f'{part} differs between boot units')
    a_names = {n[:-2] for n in main_a if n.endswith('_a')}
    b_names = {n[:-2] for n in main_b if n.endswith('_b')}
    if a_names != b_names:
        issues.append('Slot tables list different partitions: ' + ', '.join(sorted(a_names ^ b_names)))
    for part in sorted(a_names & b_names):
        a, b = main_a[part + '_a'], main_b[part + '_b']
        if a['blocks'] != b['blocks']:
            issues.append(f'{part} sizes differ between slots')
        if a['type'] == INACTIVE:
            issues.append(f'{part}_a carries the inactive type while A is selected')
        if b['type'] != INACTIVE:
            issues.append(f'{part}_b lacks the inactive type, so ABL would skip it')
    if slots['ufs']['boot_enable'] != 1:
        issues.append('UFS boot is not reported as enabled')
    for lun, boot_id in ((1, 1), (2, 2)):
        unit = slots['ufs']['units'].get(lun) or slots['ufs']['units'].get(str(lun))
        if unit is None or unit['boot_id'] != boot_id:
            issues.append(f'LUN {lun} is not reported as UFS boot unit {boot_id}')
    return issues
