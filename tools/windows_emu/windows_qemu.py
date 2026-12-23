"""Bounded Windows-only host adapters for a QEMU child owned by Violet."""

from __future__ import annotations

import ctypes
from ctypes import wintypes
import json
import msvcrt
import os
from pathlib import Path
import queue
import re
import socket
import stat
import struct
import subprocess
import threading
import time

RAM_BASE = 0x40000000
RAM_SIZE = 1024**3


def check_regular(path: Path, directory=False):
    """Reject reparse points and unexpected file kinds before opening state."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if (getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT or
            not (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode))):
        raise ValueError(f"Unexpected emulator state path: {path}")


def require_owner(path: Path):
    if not path.exists():
        return
    advapi = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel.LocalFree.argtypes = [ctypes.c_void_p]
    kernel.LocalFree.restype = ctypes.c_void_p
    advapi.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    advapi.GetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
    advapi.GetNamedSecurityInfoW.argtypes = [wintypes.LPWSTR, ctypes.c_int, wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    advapi.GetNamedSecurityInfoW.restype = wintypes.DWORD
    advapi.EqualSid.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    token, owner, descriptor = wintypes.HANDLE(), ctypes.c_void_p(), ctypes.c_void_p()
    if not advapi.OpenProcessToken(kernel.GetCurrentProcess(), 8, ctypes.byref(token)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        size = wintypes.DWORD()
        advapi.GetTokenInformation(token, 1, None, 0, ctypes.byref(size))
        if not size.value:
            raise ctypes.WinError(ctypes.get_last_error())
        user = ctypes.create_string_buffer(size.value)
        if not advapi.GetTokenInformation(token, 1, user, size, ctypes.byref(size)):
            raise ctypes.WinError(ctypes.get_last_error())
        status = advapi.GetNamedSecurityInfoW(str(path), 1, 1, ctypes.byref(owner), None, None, None, ctypes.byref(descriptor))
        if status:
            raise ctypes.WinError(status)
        sid = ctypes.cast(user, ctypes.POINTER(ctypes.c_void_p)).contents
        if not owner.value or not advapi.EqualSid(owner, sid):
            raise ValueError(f"Emulator state is owned by a different Windows account: {path}")
    finally:
        if descriptor.value:
            kernel.LocalFree(descriptor)
        kernel.CloseHandle(token)


def validate_state_directory(path: Path):
    for ancestor in reversed(path.absolute().parents):
        check_regular(ancestor, directory=True)
    check_regular(path, directory=True)
    path.mkdir(parents=True, exist_ok=True)
    check_regular(path, directory=True)
    require_owner(path)
    for name in ("root-key.dpapi", "root-key.next", "profile-binding.dpapi", "emulator.disk", "emulator.packages", "emulator.lock", "studio-pending", "guest.log", "guest-serial.log", "viewer-crash.log"):
        check_regular(path / name)
        require_owner(path / name)


class QMP:
    """The monitor is carried over inherited child pipes, with no TCP listener."""

    def __init__(self, process: subprocess.Popen, timeout: float = 20):
        if process.stdin is None or process.stdout is None:
            raise ValueError("QEMU monitor pipes are unavailable")
        self.stdin = process.stdin
        self.responses = queue.Queue()
        self.next_id = 0
        self.reader = threading.Thread(
            target=self.read_monitor, args=(process.stdout,), daemon=True
        )
        self.reader.start()
        try:
            if "QMP" not in self._receive(time.monotonic() + timeout):
                raise RuntimeError("Unexpected QEMU monitor greeting")
            self.command("qmp_capabilities")
        except BaseException:
            self.close()
            raise

    def read_monitor(self, stream):
        try:
            with stream:
                for line in stream:
                    self.responses.put(line)
        finally:
            self.responses.put(None)

    def _receive(self, deadline: float):
        try:
            raw = self.responses.get(timeout=max(0, deadline - time.monotonic()))
        except queue.Empty:
            raise TimeoutError("QEMU monitor did not respond; check guest.log") from None
        if raw is None:
            raise ConnectionError("QEMU monitor closed; check guest.log")
        return json.loads(raw)

    def command(self, name: str, **arguments):
        self.next_id += 1
        request = {"execute": name, "id": self.next_id}
        if arguments:
            request["arguments"] = arguments
        self.stdin.write(json.dumps(request).encode() + b"\r\n")
        self.stdin.flush()
        deadline = time.monotonic() + 15
        while True:
            response = self._receive(deadline)
            if response.get("id") == self.next_id:
                if "error" in response:
                    raise RuntimeError(f"QEMU {name}: {response['error']['desc']}")
                return response.get("return")

    def host_address(self, guest_address: int) -> int:
        response = self.command(
            "human-monitor-command", **{"command-line": f"gpa2hva {guest_address:#x}"}
        )
        match = re.search(
            r"Host virtual address for .* is (?:0x)?([0-9a-fA-F]+)", response
        )
        if not match:
            raise RuntimeError(
                f"QEMU could not map guest address {guest_address:#x}: {response.strip()}"
            )
        return int(match.group(1), 16)

    def close(self):
        self.stdin.close()
        self.reader.join(timeout=2)


class GuestRAM:
    """Only the RAM of the exact QEMU process launched by this host."""

    def __init__(self, process: subprocess.Popen, monitor: QMP):
        if os.name != "nt":
            raise RuntimeError("This host adapter is specific to Windows QEMU")
        self.process = process
        self.base = monitor.host_address(RAM_BASE)
        last = monitor.host_address(RAM_BASE + RAM_SIZE - 1)
        if not self.base or last != self.base + RAM_SIZE - 1:
            raise RuntimeError("QEMU returned a non-contiguous guest RAM region")
        self.kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        self.kernel.OpenProcess.argtypes = [
            wintypes.DWORD,
            wintypes.BOOL,
            wintypes.DWORD,
        ]
        self.kernel.OpenProcess.restype = wintypes.HANDLE
        for name in ("ReadProcessMemory", "WriteProcessMemory"):
            method = getattr(self.kernel, name)
            method.argtypes = [
                wintypes.HANDLE,
                ctypes.c_void_p,
                ctypes.c_void_p,
                ctypes.c_size_t,
                ctypes.POINTER(ctypes.c_size_t),
            ]
            method.restype = wintypes.BOOL
        self.kernel.CloseHandle.argtypes = [wintypes.HANDLE]
        self.kernel.CloseHandle.restype = wintypes.BOOL
        # Query limited, read, write, VM operation. No thread or code rights.
        self.handle = self.kernel.OpenProcess(
            0x1000 | 0x0010 | 0x0020 | 0x0008, False, process.pid
        )
        if not self.handle:
            raise ctypes.WinError(ctypes.get_last_error())

    def _address(self, address: int, length: int) -> int:
        offset = address - RAM_BASE
        if length < 0 or offset < 0 or offset + length > RAM_SIZE:
            raise ValueError("Memory access outside QEMU guest RAM")
        if not self.handle or self.process.poll() is not None:
            raise RuntimeError("QEMU guest is no longer running")
        return self.base + offset

    def read(self, address: int, length: int) -> bytes:
        target = self._address(address, length)
        if not length:
            return b""
        buffer = ctypes.create_string_buffer(length)
        done = ctypes.c_size_t()
        if (
            not self.kernel.ReadProcessMemory(
                self.handle, target, buffer, length, ctypes.byref(done)
            )
            or done.value != length
        ):
            raise ctypes.WinError(ctypes.get_last_error())
        return buffer.raw

    def write(self, address: int, data: bytes):
        target = self._address(address, len(data))
        if not data:
            return
        buffer = ctypes.create_string_buffer(data)
        done = ctypes.c_size_t()
        if not self.kernel.WriteProcessMemory(
            self.handle, target, buffer, len(data), ctypes.byref(done)
        ) or done.value != len(data):
            raise ctypes.WinError(ctypes.get_last_error())

    def word(self, address: int) -> int:
        return struct.unpack("<I", self.read(address, 4))[0]

    def put(self, address: int, value: int):
        self.write(address, struct.pack("<I", value & 0xFFFFFFFF))

    def close(self):
        if self.handle:
            self.kernel.CloseHandle(self.handle)
            self.handle = None


class MemoryWindow:
    """Fixed-size guest address window for the upstream network relay."""

    def __init__(self, guest: GuestRAM, address: int, size: int):
        self.guest, self.address, self.size = guest, address, size

    def _span(self, key):
        if isinstance(key, int):
            if not 0 <= key < self.size:
                raise IndexError(key)
            return key, key + 1
        start = 0 if key.start is None else key.start
        stop = self.size if key.stop is None else key.stop
        step = 1 if key.step is None else key.step
        if step != 1 or not 0 <= start <= stop <= self.size:
            raise ValueError("Guest memory accepts contiguous slices only")
        return start, stop

    def __getitem__(self, key):
        start, stop = self._span(key)
        data = self.guest.read(self.address + start, stop - start)
        return data[0] if isinstance(key, int) else data

    def __setitem__(self, key, value):
        start, stop = self._span(key)
        data = bytes([value]) if isinstance(key, int) else bytes(value)
        if len(data) != stop - start:
            raise ValueError("Guest memory windows cannot resize")
        self.guest.write(self.address + start, data)

    def flush(self):
        pass  # WriteProcessMemory has synchronously completed.

    def close(self):
        pass  # the owning QEMU session closes its process handle


class _Blob(ctypes.Structure):
    _fields_ = [("length", wintypes.DWORD), ("data", ctypes.c_void_p)]


def dpapi(data: bytes, encrypt: bool) -> bytes:
    """Protect this emulator's runtime-generated guest storage identities."""
    crypt = ctypes.WinDLL("crypt32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    method = crypt.CryptProtectData if encrypt else crypt.CryptUnprotectData
    method.argtypes = [
        ctypes.POINTER(_Blob),
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        wintypes.DWORD,
        ctypes.POINTER(_Blob),
    ]
    method.restype = wintypes.BOOL
    kernel.LocalFree.argtypes = [ctypes.c_void_p]
    kernel.LocalFree.restype = ctypes.c_void_p
    buffer = ctypes.create_string_buffer(data)
    source = _Blob(len(data), ctypes.addressof(buffer))
    result = _Blob()
    try:
        if not method(
            ctypes.byref(source), None, None, None, None, 1, ctypes.byref(result)
        ):
            raise ctypes.WinError(ctypes.get_last_error())
        return ctypes.string_at(result.data, result.length)
    finally:
        ctypes.memset(buffer, 0, len(buffer))
        if result.data:
            if not encrypt:
                ctypes.memset(result.data, 0, result.length)
            kernel.LocalFree(result.data)


def persistent_secret(path: Path, length: int, *, existing=False) -> bytes:
    check_regular(path)
    if path.exists():
        value = dpapi(path.read_bytes(), False)
    else:
        if existing:
            raise ValueError("Existing emulator profile is missing its protected root key")
        value = os.urandom(length)
        temporary = path.with_suffix(".next")
        with temporary.open("xb") as stream:
            stream.write(dpapi(value, True))
        os.replace(temporary, path)
    if len(value) != length:
        raise ValueError(f"Invalid protected emulator state: {path.name}")
    return value


def serial_listener() -> socket.socket:
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        listener.bind(("127.0.0.1", 0))
        listener.listen(4)
        listener.settimeout(0.2)
        return listener
    except BaseException:
        listener.close()
        raise


def tcp_peer_pid(connection: socket.socket) -> int | None:
    """Use Windows' IPv4 owner-PID table to identify the connecting process."""
    local_host, local_port = connection.getsockname()
    peer_host, peer_port = connection.getpeername()
    local_address = int.from_bytes(socket.inet_aton(local_host), "little")
    peer_address = int.from_bytes(socket.inet_aton(peer_host), "little")
    get_table = ctypes.WinDLL("iphlpapi", use_last_error=True).GetExtendedTcpTable
    get_table.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.DWORD),
                          wintypes.BOOL, wintypes.ULONG, ctypes.c_int, wintypes.ULONG]
    get_table.restype = wintypes.DWORD
    size = wintypes.DWORD()
    # TCP_TABLE_OWNER_PID_CONNECTIONS (4), ERROR_INSUFFICIENT_BUFFER (122).
    result = get_table(None, ctypes.byref(size), False, socket.AF_INET, 4, 0)
    for _ in range(5):
        if result != 122:
            break
        buffer = ctypes.create_string_buffer(size.value)
        result = get_table(buffer, ctypes.byref(size), False, socket.AF_INET, 4, 0)
    if result:
        raise ctypes.WinError(result)
    count = struct.unpack_from("<I", buffer)[0]
    for index in range(count):
        state, source, source_port, dest, dest_port, pid = struct.unpack_from(
            "<6I", buffer, 4 + 24 * index
        )
        if (state == 5 and source == peer_address and dest == local_address
                and socket.ntohs(source_port & 0xffff) == peer_port
                and socket.ntohs(dest_port & 0xffff) == local_port):
            return pid
    return None


class SerialTransport:
    """Accept a serial connection only from the exact QEMU child."""

    def __init__(self, listener: socket.socket, process: subprocess.Popen, log_path: Path | None):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and process.poll() is None:
            try:
                connection, _ = listener.accept()
            except socket.timeout:
                continue
            try:
                if tcp_peer_pid(connection) == process.pid and process.poll() is None:
                    self.socket = connection
                    break
            except BaseException:
                connection.close()
                raise
            connection.close()
        else:
            raise TimeoutError("QEMU serial connection from expected process did not open")
        self.socket.settimeout(0.5)
        self.stopped = threading.Event()
        try:
            self.log = log_path.open("wb") if log_path is not None else None
            self.reader = threading.Thread(target=self.read_uart, daemon=True)
            self.reader.start()
        except BaseException:
            self.socket.close()
            raise

    def read_uart(self):
        while not self.stopped.is_set():
            try:
                data = self.socket.recv(8192)
                if not data:
                    return
                if self.log is not None:
                    self.log.write(data)
                    self.log.flush()
            except socket.timeout:
                continue
            except OSError:
                return

    def send(self, report: bytes):
        self.socket.sendall(report)

    def close(self):
        self.stopped.set()
        self.socket.close()
        self.reader.join(timeout=2)
        if self.log is not None:
            self.log.close()


class StateLock:
    """A Windows kernel file lock prevents two hosts using the same guest disk."""

    def __init__(self, state: Path):
        validate_state_directory(state)
        self.file = (state / "emulator.lock").open("a+b")
        if self.file.tell() == 0:
            self.file.write(b"0")
            self.file.flush()
        self.file.seek(0)
        try:
            msvcrt.locking(self.file.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError:
            self.file.close()
            raise RuntimeError("This emulator state is already running.") from None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.file.close()
