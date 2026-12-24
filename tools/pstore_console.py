"""Decode the Fogona reserved pstore console, including standard full-ring dumps.

The current loader resets the header at boot, and the seL4 writer resets its
length at capacity. Only the published prefix is valid in that format.
"""
import struct
import unicodedata


MAGIC = 0x43474244
REGION_SIZE = 0x10000
TRACE_OFFSET = 0xFFC0
HISTORY_OFFSET = 0xFC00
CAPACITY = HISTORY_OFFSET - 16
HISTORY_MAGIC = int.from_bytes(b"VCH1", "little")
HISTORY_HEADER = struct.Struct("<IIII")
RECORD = struct.Struct("<IIIIQQ")
SLOTS = 8
HISTORY_SIZE = HISTORY_HEADER.size + SLOTS * RECORD.size
HEADER = struct.Struct("<III")


def sanitize(data):
    """Decode log bytes and remove terminal controls and Unicode format controls."""
    return "".join(ch for ch in data.decode("utf-8", errors="replace")
                   if ch in "\n\t" or unicodedata.category(ch) not in {"Cc", "Cf"})


def parse_console(raw):
    """Return chronological console text from a complete reserved-region dump."""
    if len(raw) != REGION_SIZE:
        raise ValueError("expected exactly 64 KiB of reserved pstore memory")
    magic, head, size = HEADER.unpack_from(raw)
    if magic != MAGIC:
        raise ValueError("invalid pstore magic")
    if size > CAPACITY or head > CAPACITY:
        raise ValueError("pstore cursor or size exceeds console capacity")
    data = raw[HEADER.size:HEADER.size + CAPACITY]
    if head == size:
        # Fogona publishes head == size even after resetting the buffer.
        return sanitize(data[:size])
    if size != CAPACITY or head >= CAPACITY:
        raise ValueError("inconsistent pstore cursor and size")
    # A full conventional circular buffer starts at its next write position.
    return sanitize(data[head:] + data[:head])


def parse_history(raw):
    """Decode the bounded, newest-first VCH1 history, excluding raw console bytes."""
    if len(raw) != HISTORY_SIZE:
        raise ValueError("expected exactly 272 bytes of crash history")
    magic, head, count, check = HISTORY_HEADER.unpack_from(raw)
    if magic != HISTORY_MAGIC:
        raise ValueError("unrecognised crash history header")
    if head >= SLOTS or count > SLOTS or (count < SLOTS and head != count):
        raise ValueError("invalid crash history cursor or count")
    value = 2166136261
    for byte in raw[HISTORY_HEADER.size:]:
        value = ((value ^ byte) * 16777619) & 0xffffffff
    if check != (value ^ (count << 8) ^ head):
        raise ValueError("incomplete crash history write")
    rows = []
    for index in range(count):
        slot = (head - 1 - index) % SLOTS
        boot, reason, service, label, pc, lr = RECORD.unpack_from(raw, HISTORY_HEADER.size + slot * RECORD.size)
        if reason == 1:
            rows.append(f"Boot {boot}: service {service} fault {label}  PC {pc:#018x}  LR {lr:#018x}")
        elif reason == 2:
            rows.append(f"Boot {boot}: supervisor stop  caller {lr:#018x}")
        elif reason in (3, 4):
            name = "requested restart" if reason == 3 else "bootloader request"
            rows.append(f"Boot {boot}: {name}")
        else:
            raise ValueError("unknown crash record type")
    return "".join(row + "\n" for row in rows)
