"""Shared AArch64 emulator app smoke-test protocol (host-independent)."""
from __future__ import annotations

import json
import re
import struct
import time

# runtime/open/shm_ring.rs, runtime/open/shm.rs: VSHM version 1.
MAGIC = 0x4D485356
VERSION = 1
HOST = 0x49124000
GUEST = 0x49128000
COMMANDS = 0x49140000
EVENTS = 0x49129000
MASK = 0xFFFFFFFF

LOG_RING = 0x49130000
LOG_CAPACITY = 32768
LARGE_RESPONSE = 0x49138000
APP_NAME = re.compile(r"[a-zA-Z0-9_-]{1,64}")
EXIT = re.compile(r"\(pid (\d+)\) exited with status (-?\d+)")
FAULT = re.compile(r"\(pid (\d+)\): fault (\d+) at pc (0x[0-9a-fA-F]+)")


def read_log_delta(ram, cursor):
    """Read only a bounded suffix of the live guest log, with overwrite detection."""
    for _ in range(3):
        head = struct.unpack("<Q", ram.read(GUEST + 0x28, 8))[0]
        if head < cursor:
            raise RuntimeError("Guest log counter reset")
        start = max(cursor, head - LOG_CAPACITY)
        count = head - start
        offset = start % LOG_CAPACITY
        first = min(count, LOG_CAPACITY - offset)
        data = ram.read(LOG_RING + offset, first) if first else b""
        if first < count:
            data += ram.read(LOG_RING, count - first)
        if struct.unpack("<Q", ram.read(GUEST + 0x28, 8))[0] == head:
            return head, data.decode("utf-8", errors="replace"), start != cursor
    raise RuntimeError("Guest log is changing too quickly to inspect safely")


def crash_records(text, pid):
    """Extract only structured crash details, without copying raw guest log text."""
    records = []
    for match in FAULT.finditer(text):
        if int(match[1]) == pid:
            records.append({"kind": "fault", "code": int(match[2]), "pc": match[3]})
    for match in EXIT.finditer(text):
        if int(match[1]) == pid:
            records.append({"kind": "exit", "status": int(match[2])})
    return records


class Control:
    """A single VSHM producer for headless app commands; no keyboard or touch injection."""
    def __init__(self, guest):
        self.guest = guest
        self.ram = guest.ram
        self.session = guest.keyboard.session
        self.head = 0
        self.events = 0

    def wait(self, predicate, timeout=15):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.guest.process.poll() is not None:
                raise RuntimeError("QEMU exited during smoke testing")
            result = predicate()
            if result is not None:
                return result
            time.sleep(.02)
        raise TimeoutError("Guest did not respond within the smoke-test deadline")

    def ready(self):
        magic, version, session, state, caps, epoch = struct.unpack("<6I", self.ram.read(GUEST, 24))
        if (magic, version, session) == (MAGIC, VERSION, self.session) and state == 2 and caps & 4:
            return epoch
        return None

    def epoch(self):
        magic, version, session, _, caps, epoch = struct.unpack("<6I", self.ram.read(GUEST, 24))
        if (magic, version, session) == (MAGIC, VERSION, self.session) and caps & 4:
            return epoch
        return None

    def command(self, opcode, text=""):
        if opcode not in (1, 5, 6, 7) or (opcode == 5 and not APP_NAME.fullmatch(text)):
            raise ValueError("Unsupported smoke-test command")
        if self.ready() is None:
            raise RuntimeError("Guest app command session unavailable")
        tail, _ = struct.unpack("<II", self.ram.read(GUEST + 24, 8))
        if tail != self.head:
            raise RuntimeError("Unexpected pending guest command")
        request = (self.head + 1) & MASK or 1
        payload = text.encode()
        header = struct.pack("<IHHIIQHH", request, opcode, 0, 0, 0, 0, len(payload), 0)
        self.ram.write(COMMANDS + (self.head % 128) * 512, (header + payload).ljust(512, b"\0"))
        self.head = (self.head + 1) & MASK
        self.ram.put(HOST + 0x10, self.head)

        def response():
            event_head = self.ram.word(GUEST + 0x1c)
            if (event_head - self.events) & MASK > 64:
                raise RuntimeError("Guest command event ring overrun")
            while self.events != event_head:
                event = self.ram.read(EVENTS + (self.events % 64) * 256, 256)
                self.events = (self.events + 1) & MASK
                _, kind, flags, req, status, arg0, arg1, _, size, _ = struct.unpack_from("<IHHIiIIQHH", event)
                if kind != 1 or req != request:
                    continue
                if status:
                    raise RuntimeError(f"Guest command {opcode} returned status {status}")
                if flags & 1:
                    if arg0 > LOG_CAPACITY or self.ram.word(GUEST + 0x34) != arg1:
                        raise RuntimeError("Invalid large guest response")
                    body = self.ram.read(LARGE_RESPONSE, arg0)
                    if self.ram.word(GUEST + 0x34) != arg1:
                        raise RuntimeError("Guest large response changed during read")
                else:
                    if size > 220:
                        raise RuntimeError("Invalid guest event length")
                    body = event[36:36 + size]
                return json.loads(body)
            return None

        return self.wait(response)


# Guest ABI probe output, matching targets/qemu/test_system.py C64_LINES.
C64_MARKERS = (
    "c64: fork 1 child exit 27, parent kept 1 10 3, fp 1",
    "c64: above 4 GiB 1",
    "c64: reserve 64 GiB 1",
    "c64: fixed 1 copy 4 'high', low word -1 errno 14",
    "c64: wx refused 1 1",
    "c64 done",
)


def check_c64(log, pid):
    """Require the guest probe's own completion marker and the launched parent's exit."""
    records = crash_records(log, pid)
    if any(record["kind"] == "fault" or record["status"] != 0 for record in records):
        raise RuntimeError("C64 probe faulted or exited unsuccessfully")
    if not records:
        return None
    # The probe returns 0 even if an individual ABI assertion printed 0.
    # Check all its verdicts in order, tolerating a logger prefix on each line.
    lines = iter(log.splitlines())
    for expected in C64_MARKERS:
        if not any(line.rstrip().endswith(expected) for line in lines):
            raise RuntimeError(f"C64 missing expected result: {expected}")
    return True


def run_apps(guest, output, selected, dwell):
    control = Control(guest)
    epoch = control.wait(control.ready, timeout=120)
    inventory = control.command(7)["apps"]
    names = [item["name"] for item in inventory if item["name"] != "home" and APP_NAME.fullmatch(item["name"])]
    if selected:
        unknown = set(selected) - set(names)
        if unknown:
            raise ValueError("Unknown guest apps: " + ", ".join(sorted(unknown)))
        names = selected
    if not names:
        raise RuntimeError("Guest reported no testable apps")
    results = []
    for index, name in enumerate(names):
        started = time.monotonic()
        result = {"app": name, "status": "failed"}
        cursor = struct.unpack("<Q", guest.ram.read(GUEST + 0x28, 8))[0]
        pid = None
        try:
            before, previous_frame = guest.frame()
            launched = control.command(5, name)
            pid = launched["pid"]

            def foreground():
                current = control.command(7)
                app = next((item for item in current["apps"] if item["name"] == name), None)
                return app if app and app["pid"] == pid and app["fg"] else None

            if name == "c64":
                # targets/qemu64/test-apps/c64 is a console ABI probe. It may
                # finish before an interactive foreground frame is observed.
                def completed():
                    _, log, overrun = read_log_delta(guest.ram, cursor)
                    if overrun:
                        raise RuntimeError("C64 diagnostic log was overwritten")
                    return check_c64(log, pid)

                control.wait(completed, timeout=60)
                result["check"] = "abi"
                result["status"] = "passed"
            else:
                control.wait(foreground, timeout=15)
                def new_frame():
                    sequence, frame = guest.frame()
                    if sequence != before or frame.tobytes() != previous_frame.tobytes():
                        return frame
                    return None

                control.wait(new_frame, timeout=15)
                time.sleep(dwell)
                if control.epoch() != epoch or foreground() is None:
                    raise RuntimeError("App exited or lost foreground during smoke test")
                _, frame = guest.frame()
                frame.save(output / f"{index:02d}-{name}.png")
                result["status"] = "passed"
        except (OSError, RuntimeError, ValueError, TimeoutError, KeyError) as error:
            result["error"] = str(error)[:256]
            try:
                _, frame = guest.frame()
                frame.save(output / f"{index:02d}-{name}-failure.png")
            except (OSError, RuntimeError, ValueError):
                pass
        try:
            _, log_text, overrun = read_log_delta(guest.ram, cursor)
            records = crash_records(log_text, pid) if pid else []
            result["exits"] = [record for record in records if record["kind"] == "exit"]
            result["crashes"] = [record for record in records if record["kind"] == "fault" or record["status"] != 0]
            if result["crashes"]:
                result["status"] = "failed"
            result["log_overrun"] = overrun
            if overrun:
                result["status"] = "failed"
        except (OSError, RuntimeError) as error:
            result["diagnostics_error"] = str(error)[:256]
            result["status"] = "failed"
        result["seconds"] = round(time.monotonic() - started, 2)
        results.append(result)
        (output / "report.json").write_text(json.dumps(results, indent=2), encoding="utf-8")
        print(f"{name}: {result['status']} ({result['seconds']} s)", flush=True)
        if control.epoch() != epoch:
            raise RuntimeError("Guest boot epoch changed during smoke testing")
        control.command(6)
    return results
