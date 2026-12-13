"""Partition-table checks that decide whether a slot switch can be complete."""
import copy
import struct
import unittest
import uuid
import zlib

import fogona_repair as repair
import fogona_slots as slots

CAPACITY = 4096
MAIN = ('tz', 'abl', 'modem', 'fsg', 'boot')


def real(name):
    return str(uuid.uuid5(uuid.NAMESPACE_DNS, name))


def gpt(entries):
    """entries: [(name, type, first, blocks, attr)] -> (head, tail) pages."""
    table = bytearray(32 * 128)
    for i, (name, kind, first, blocks, attr) in enumerate(entries):
        e = memoryview(table)[i * 128:(i + 1) * 128]
        e[:16] = uuid.UUID(kind).bytes_le
        e[16] = i + 1
        struct.pack_into('<QQ', e, 32, first, first + blocks - 1)
        e[54] = attr
        raw = name.encode('utf-16le')
        e[56:56 + len(raw)] = raw
    last = CAPACITY - 1

    def head(at, peer, where):
        h = bytearray(4096)
        struct.pack_into('<8sIIII4Q', h, 0, b'EFI PART', 0x10000, 92, 0, 0, at, peer, 6, last - 6)
        h[56:72] = b'\3' * 16
        struct.pack_into('<QIII', h, 72, where, 32, 128, zlib.crc32(table))
        struct.pack_into('<I', h, 16, zlib.crc32(h[:92]))
        return bytes(h)
    first = bytes(4096) + head(1, last, 2) + bytes(table).ljust(4 * 4096, b'\0')
    tail = bytes(2 * 4096) + bytes(table).ljust(5 * 4096, b'\0') + head(last, 1, last - 5)
    return first, tail


def lun(side, names, active):
    return [(f'{n}_{side}', real(n) if active else slots.INACTIVE, 6 + 8 * i, 8, 0x44 if side == 'a' else 0)
            for i, n in enumerate(names)]


def descriptors():
    page = bytearray(4096)
    page[0:2] = b'\x59\0'
    page[8] = 1
    for n, boot in ((0, 0), (1, 1), (2, 2), (3, 0), (4, 0), (5, 0)):
        page[64 * (n + 1):64 * (n + 1) + 6] = bytes([0x2d, 2, n, 1, boot, 0])
    return bytes(page)


class SlotMapTests(unittest.TestCase):
    def setUp(self):
        self.tables = [lun('a', slots.XBL, True), lun('b', slots.XBL, True),
                       lun('a', MAIN, True), lun('b', MAIN, False)]
        self.page = descriptors()

    def map(self):
        images = [gpt(t) for t in self.tables]

        def read(page, count):
            if page == slots.DESCRIPTORS:
                return self.page
            index, block = divmod(page - 1, 16)
            data = images[index][0 if block == 0 else 1]
            self.assertEqual(len(data), count * 4096)
            return data
        return slots.read_map(read)

    def test_complete_pair_can_switch(self):
        self.assertEqual(slots.swap_issues(self.map()), [])

    def test_each_bypass_or_mismatch_is_reported(self):
        def retype(table, i, kind):
            name, _, *rest = self.tables[table][i]
            self.tables[table][i] = (name, kind, *rest)
        cases = [
            lambda: retype(3, 0, real('tz')),               # ABL skips this pair
            lambda: retype(2, 1, slots.INACTIVE),            # torn earlier switch
            lambda: retype(1, 0, slots.INACTIVE),            # XBL units never swap types
            lambda: self.tables[3].pop(),
            lambda: self.tables[3].__setitem__(1, ('abl_b', slots.INACTIVE, 14, 4, 0)),
            lambda: self.tables[1].pop(),
        ]
        original = copy.deepcopy(self.tables)
        for change in cases:
            self.tables = copy.deepcopy(original)
            change()
            self.assertTrue(slots.swap_issues(self.map()))

    def test_switch_is_compared_pair_by_pair(self):
        before = self.map()
        original = copy.deepcopy(self.tables)
        a, b = (list(zip(*original[n]))[1] for n in (2, 3))
        for skipped in (None, *range(len(MAIN))):
            self.tables = copy.deepcopy(original)
            for i in range(len(MAIN)):
                if i != skipped:
                    for table, kind in ((2, b[i]), (3, a[i])):
                        name, _, *rest = self.tables[table][i]
                        self.tables[table][i] = (name, kind, *rest)
            found = slots.switch_problems(before, self.map())
            self.assertEqual(found, [] if skipped is None else [f'{MAIN[skipped]} types were not swapped'])
        self.tables = original
        self.assertEqual(len(slots.switch_problems(before, self.map())), len(MAIN))

    def test_boot_unit_must_be_proven(self):
        for at in (8, 64 * 3 + 4, 64 * 3):
            page = bytearray(descriptors())
            page[at] = 0
            self.page = bytes(page)
            self.assertTrue(slots.swap_issues(self.map()))

    def test_damaged_copies_are_rejected(self):
        head, tail = gpt(self.tables[2])
        for which, at in (('head', 4096 + 40), ('head', 8192 + 33), ('tail', 2 * 4096 + 3), ('tail', -4096 + 24)):
            h, t = bytearray(head), bytearray(tail)
            (h if which == 'head' else t)[at] ^= 1
            with self.subTest(which=which, at=at), self.assertRaises(repair.RepairError):
                slots.parse_gpt(bytes(h), bytes(t))
        # Valid checksums on two different tables still disagree.
        with self.assertRaises(repair.RepairError):
            slots.parse_gpt(head, gpt(self.tables[3])[1])

    def test_overlap_is_rejected(self):
        self.tables[2][1] = ('abl_a', real('abl'), 8, 8, 0)
        with self.assertRaises(repair.RepairError):
            self.map()


if __name__ == '__main__':
    unittest.main()
