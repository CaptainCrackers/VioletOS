"""Decode the Fogona reserved pstore console, including standard full-ring dumps.

The current loader resets the header at boot, and the seL4 writer resets its
length at capacity. Only the published prefix is valid in that format.
"""
import struct
import unicodedata

MAGIC = 0x43474244
REGION_SIZE = 0x10000
TRACE_OFFSET = 0xFFC0
CAPACITY = TRACE_OFFSET - 16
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
