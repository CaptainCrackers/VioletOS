#!/usr/bin/env python3
"""Opt-in QEMU Bluetooth controller and independent stereo test sink.

Point at this emulator's live guest.ram and a new .sbc capture file.
Only the two HCI pages are mapped. The guest must run its normal host,
pairing prompt, L2CAP/AVDTP, audio mixer, encoder and AVRCP implementation.
Commands on stdin: play, pause, next, previous, louder, quieter, volume N
(0..127), drop, away, nearby, off, on, stats, quit. No host radio access.
"""
import argparse
from collections import deque
import mmap
import os
import select
import struct
import sys
import time

HCI = 0x49270000 - 0x40000000
ADDR = bytes.fromhex('060504030202')
HANDLE = b'\x42\0'
KEY = bytes(range(16))  # synthetic controller's test link only
NAME = b'Studio Headphones'
KEYS = dict(play=0x44, pause=0x46, next=0x4b, previous=0x4c, louder=0x41, quieter=0x42)


def le(n):
    return struct.pack('<H', n)


def word(p, at=0):
    return struct.unpack_from('<H', p, at)[0]


class Headset:
    def __init__(self, ram, sink):
        self.ram, self.sink = ram, sink
        self.queue = deque()
        self.near = True
        self.count = self.frames = self.gaps = 0
        self.reset()

    def reset(self):
        self.channels = {}
        self.av = self.media = self.control = None
        self.subscription = self.until = self.seq = self.timestamp = None
        self.partial = b''
        self.started = self.link = False
        self.volume = 0

    def event(self, code, p):
        self.queue.append(bytes([4, code, len(p)]) + p)

    def command(self, op, data):
        print('command', hex(op))
        def complete(reply=b'', error=0):
            self.event(14, b'\1' + le(op) + bytes([error]) + reply)

        def status():
            self.event(15, b'\0\1' + le(op))

        if op == 0x0401:
            status()
            self.until = time.monotonic() + 4
            if self.near:
                eir = bytes([len(NAME)+1, 9]) + NAME + bytes.fromhex('03 03 0b 11')
                self.event(0x2f, b'\1' + ADDR + bytes.fromhex('01 00 18 04 24 00 00 d4') + eir.ljust(240, b'\0'))
        elif op == 0x0402:
            self.until = None
            complete()
        elif op == 0x0405:
            status()
            self.link = self.near and data[:6] == ADDR
            self.event(3, bytes([0 if self.link else 4]) + HANDLE + data[:6] + b'\1\0')
        elif op == 0x0411:
            status()
            self.event(0x17, ADDR)
        elif op == 0x040c:
            complete(ADDR)
            self.event(0x31, ADDR)
        elif op == 0x042b:
            complete(ADDR)
            self.event(0x32, ADDR + b'\3\0\2')
            self.event(0x33, ADDR + struct.pack('<I', 356021))
        elif op == 0x042c:
            complete(ADDR)
            self.event(0x36, b'\0' + ADDR)
            self.event(0x18, ADDR + KEY + b'\4')
            self.event(6, b'\0' + HANDLE)
        elif op in (0x042d, 0x0434):
            complete(ADDR)
            self.event(0x36, b'\5' + ADDR)
            self.event(6, b'\5' + HANDLE)
        elif op == 0x040b:
            complete(ADDR)
            self.event(6, bytes([0 if data == ADDR + KEY else 5]) + HANDLE)
        elif op == 0x0413:
            status()
            self.event(8, b'\0' + HANDLE + b'\1')
        elif op == 0x0406:
            status()
            self.drop(0x16)
        elif op == 0x0419:
            status()
            self.event(7, b'\0' + ADDR + NAME.ljust(248, b'\0'))
        else:
            if op == 0x0c03:
                self.reset()
            replies = {0x1009: bytes.fromhex('016376460000'), 0x1003: bytes.fromhex('bffe0ffedbff7b87'),
                       0x1005: bytes.fromhex('fd034008000000'), 0x2002: bytes([27, 0, 8])}
            complete(replies.get(op, b''))

    def drop(self, reason):
        if self.link:
            self.event(5, b'\0' + HANDLE + bytes([reason]))
        self.reset()

    def send(self, cid, p):
        body = le(len(p)) + le(cid) + p
        self.queue.append(b'\2\x42\x20' + le(len(body)) + body)

    def signal(self, code, ident, p):
        self.send(1, bytes([code, ident]) + le(len(p)) + p)

    def acl(self, handle, p):
        self.event(0x13, b'\1' + HANDLE + le(1))
        if not self.link or handle & 0xfff != 0x42:
            return
        self.partial = self.partial + p if handle & 0x3000 == 0x1000 else p
        if len(self.partial) < 4 or len(self.partial) != 4 + word(self.partial):
            return
        cid, p = word(self.partial, 2), self.partial[4:]
        self.partial = b''
        if cid == 1:
            code, ident, data = p[0], p[1], p[4:]
            if code == 2:
                psm, other = word(data), word(data, 2)
                local = 0x70 + len(self.channels)  # different CIDs at the two ends
                print('PSM', hex(psm), 'local', local, 'remote', other)
                if psm not in (0x19, 0x17):
                    self.signal(3, ident, le(0) + le(other) + le(2) + le(0))
                    return
                self.channels[local] = other
                if psm == 0x17:
                    self.control = local
                elif self.av is None:
                    self.av = local
                else:
                    self.media = local
                self.signal(3, ident, le(local) + le(other) + bytes(4))
                self.signal(4, local, le(other) + bytes.fromhex('0000 0102 a002'))
            elif code == 4:
                self.signal(5, ident, le(self.channels[word(data)]) + bytes(4))
            elif code == 6:
                self.signal(7, ident, data)
        elif cid == self.av:
            sig = p[1]
            print('AVDTP', p.hex())
            result = {1: b'\x0c\x08', 2: bytes.fromhex('0100070600003f151235'), 3: b'', 6: b'', 7: b'', 8: b'', 9: b''}
            if sig == 3:
                assert p[2] == 12 and p[10] & 0x30 and p[10] & 3, 'not stereo'
            if sig in (7, 8, 9):
                self.started = sig == 7 and self.media is not None
            self.send(self.channels[cid], bytes([p[0] | 2, sig]) + result[sig])
        elif cid == self.media:
            assert self.started and len(p) <= 672 and p[0:2] == b'\x80\x60' and p[13] == 0x9c
            seq, stamp = struct.unpack_from('>HI', p, 2)
            if self.seq is not None and (seq, stamp) != (self.seq, self.timestamp):
                self.gaps += 1
            self.seq, self.timestamp = (seq + 1) % 65536, (stamp + 128 * p[12]) % (2**32)
            self.count += 1
            self.frames += p[12]
            self.sink.write(p[13:])
            if self.count == 1 or self.count % 200 == 0:
                self.stats()
        elif cid == self.control:
            print('AVRCP', p.hex())
            if p[0] & 2:
                return
            if p[9] == 0x31:
                self.subscription = p[:11]
                self.notify(15)
            elif p[9] == 0x50:
                self.volume = p[13]
                self.send(self.channels[cid], bytes([p[0] | 2]) + p[1:3] + b'\x09' + p[4:])

    def notify(self, status):
        if self.subscription:
            p = self.subscription
            self.send(self.channels[self.control], bytes([p[0] | 2]) + p[1:3] + bytes([status]) + p[4:] + bytes([0, 2, 13, self.volume]))
            if status == 13:
                self.subscription = None

    def stats(self):
        self.sink.flush()
        print(f'link={self.link} started={self.started} packets={self.count} frames={self.frames} gaps={self.gaps} volume={self.volume}', flush=True)

    def key(self, line):
        print('headset:', line)
        if line == 'quit':
            return False
        if line in ('away', 'drop', 'nearby'):
            self.near = line != 'away'
            if line != 'nearby':
                self.drop(8)
        if line in ('off', 'on'):
            self.reset()
            self.queue.clear()
            self.ram[1] = 2 if line == 'on' else 0
        if self.control is not None:
            if line.startswith('volume '):
                self.volume = min(127, max(0, int(line.split()[1])))
                self.notify(13)
            if line in KEYS:
                for flag in [0, 128]:
                    self.send(self.channels[self.control], bytes.fromhex('70 11 0e 00 48 7c') + bytes([flag | KEYS[line], 0]))
        self.stats()
        return True

    def pump(self):
        m = self.ram
        if self.until and time.monotonic() >= self.until:
            self.until = None
            self.event(1, b'\0')
        if m[1] != 2 or not m[3]:
            return
        buf = m.cast('B')
        while (have := (m[4] - m[5]) & 0xffffffff) >= 4:
            start = m[5] % 2048
            n = min(2048 - start, have)
            p = bytes(buf[2048+start:2048+start+n]) + bytes(buf[2048:2048+have-n])
            length = 4 + p[3] if p[0] == 1 else 5 + word(p, 3)
            if length > have:
                break
            if p[0] == 1:
                self.command(word(p, 1), p[4:length])
            else:
                assert p[0] == 2
                self.acl(word(p, 1), p[5:length])
            m[5] = (m[5] + length) & 0xffffffff
        while self.queue and ((m[6] - m[7]) & 0xffffffff) + len(self.queue[0]) <= 4096:
            p = self.queue.popleft()
            start = m[6] % 4096
            n = min(len(p), 4096 - start)
            buf[4096+start:4096+start+n] = p[:n]
            buf[4096:4096+len(p)-n] = p[n:]
            m[6] = (m[6] + len(p)) & 0xffffffff


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ram')
    parser.add_argument('capture')
    args = parser.parse_args()
    with open(args.ram, 'r+b') as backing, open(args.capture, 'xb', buffering=0) as sink:
        with mmap.mmap(backing.fileno(), 8192, offset=HCI) as pages:
            m = memoryview(pages).cast('I')
            if m[0] not in (0, 0x31494348) or m[1] != 0:
                m.release()
                raise SystemExit('Not an unused VioletOS QEMU HCI page')
            m[0], m[1] = 0x31494348, 2
            peer = Headset(m, sink)
            inputs = [sys.stdin]
            try:
                while os.path.exists(args.ram) and os.stat(args.ram).st_ino == os.fstat(backing.fileno()).st_ino:
                    peer.pump()
                    if select.select(inputs, [], [], .002)[0]:
                        line = sys.stdin.readline()
                        if not line:
                            inputs = []
                        elif not peer.key(line.strip()):
                            break
            finally:
                m[1] = 0
                m.release()


if __name__ == '__main__':
    main()
