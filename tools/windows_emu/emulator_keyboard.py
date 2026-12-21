"""VioletOS VSHM host keyboard input (runtime/open/shm_ring.rs)."""

from collections import deque
import secrets
import struct
import time

MAGIC = 0x4D485356
VERSION = 1
HOST = 0x49124000
GUEST = 0x49128000
COMMANDS = 0x49140000
EVENTS = 0x49129000
MASK = 0xFFFFFFFF
KEYS = {
    "Return": 0x28,
    "KP_Enter": 0x28,
    "Escape": 0x29,
    "BackSpace": 0x2A,
    "Delete": 0x2A,
    "Tab": 0x2B,
    "Right": 0x4F,
    "Left": 0x50,
    "Down": 0x51,
    "Up": 0x52,
    "Home": 0x4A,
    "End": 0x4D,
}


class KeyboardRing:
    """Single ordered producer; never block the Tk frame loop waiting on guest I/O."""

    def __init__(self, ram):
        self.ram = ram
        self.session = secrets.randbits(32) or 1
        self.head = 0
        self.events = 0
        self.pending = None
        self.queue = deque()
        self.error = ""
        # RAM belongs to our paused QEMU before boot. Leave the touch/UART
        # fixture intact; only the command-ring header is initialized.
        self.ram.write(
            HOST, struct.pack("<IIIIIIQ", MAGIC, VERSION, self.session, 0, 0, 0, 0)
        )

    def ready(self):
        magic, version, session, _, caps = struct.unpack(
            "<5I", self.ram.read(GUEST, 20)
        )
        return (magic, version, session) == (MAGIC, VERSION, self.session) and bool(
            caps & 2
        )

    def _enqueue(self, operations):
        if not self.ready():
            self.error = "Phone keyboard is awaiting guest startup."
            return False
        if len(self.queue) + len(operations) > 256:
            self.error = "Phone keyboard queue is full."
            return False
        self.queue.extend(operations)
        return True

    def text(self, value):
        # Smaller batches than the 484-byte payload maximum keep guest app
        # input queues responsive during a clipboard paste.
        value = value.replace("\r\n", "\n").replace("\r", "\n")
        value = "".join(c for c in value if c.isprintable() or c in "\n\t")
        if len(value) > 4096:
            self.error = "Phone paste is limited to 4096 characters."
            return False
        return self._enqueue(
            [
                (3, 0, 0, value[i : i + 24].encode("utf-8"))
                for i in range(0, len(value), 24)
            ]
        )

    def key(self, symbol):
        code = KEYS.get(symbol)
        return False if code is None else self._enqueue([(4, 0x100 | code, 2, b"")])

    def poll(self):
        if not self.ready():
            return
        tail, event_head = struct.unpack("<II", self.ram.read(GUEST + 0x18, 8))
        available = (event_head - self.events) & MASK
        if available > 64:
            self.events = (event_head - 64) & MASK
        while self.events != event_head:
            offset = EVENTS + (self.events % 64) * 256
            seq, kind, _, request, status = struct.unpack(
                "<IHHIi", self.ram.read(offset, 16)
            )
            self.events = (self.events + 1) & MASK
            if kind == 1 and self.pending and request == self.pending[0]:
                self.pending = None
                if status:
                    self.queue.clear()
                    self.error = (
                        "Phone rejected keyboard input (locked or unavailable)."
                    )
        if self.pending:
            if time.monotonic() - self.pending[1] > 3:
                self.queue.clear()
                self.pending = None
                self.error = "Phone keyboard acknowledgement timed out."
            return
        if not self.queue or tail != self.head:
            return
        op, arg0, arg1, payload = self.queue.popleft()
        request = (self.head + 1) & MASK or 1
        header = struct.pack(
            "<IHHIIQHH", request, op, 0, arg0, arg1, 0, len(payload), 0
        )
        self.ram.write(
            COMMANDS + (self.head % 128) * 512, (header + payload).ljust(512, b"\0")
        )
        self.head = (self.head + 1) & MASK
        self.ram.put(HOST + 0x10, self.head)
        self.pending = (request, time.monotonic())

    @property
    def idle(self):
        return not self.queue and self.pending is None
