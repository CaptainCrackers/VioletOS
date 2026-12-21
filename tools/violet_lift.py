#!/usr/bin/env python3
"""Play phone-frame accelerometer samples into a live AArch64 Violet Agent emulator.

Turn on Raise to Wake, set a test passcode and sleep with the power key.
Run with the isolated emulator session's guest.ram. This sensor fixture
does not send a wake, change settings, or simulate authentication.
"""
import argparse
import math
import mmap
import struct
import time
from pathlib import Path

# EmulatorShmRing.swift and runtime/open/shm_ring.rs
VSHM = 0x49120000 - 0x40000000
HOST, GUEST = 0x4000, 0x8000
MOTION = HOST + 0x100
FLAGS = GUEST + 0x84


def sample(case, t):
    u = max(0, min(1, t / 0.46))
    ease = u*u*(3-2*u)
    pitch = math.radians(57*ease)
    if case == "pocket":
        pitch = math.radians(-86 + 143*ease)
    if case == "face-down":
        return (0, round(1000*math.sin(pitch)), -round(1000*math.cos(pitch)))
    if case == "walking":
        return (200, -930 + round(230*math.sin(12*t)), round(200*math.cos(12*t)))
    if case == "vibration":
        return (round(95*math.sin(62*t)), 0, 985)
    if case == "vehicle":
        return (round(255*math.cos(4*t)), round(280*math.sin(5*t)), 935)
    if case == "held":
        return (10, 849, 510)
    return (0, round(1000*math.sin(pitch)), round(1000*math.cos(pitch)))


def play(buf, case):
    for offset in (HOST, GUEST):
        if struct.unpack_from("<II", buf, offset) != (0x4D485356, 1):
            raise ValueError("Expected an active Violet Agent VSHM v1 session")
    seq, = struct.unpack_from("<I", buf, MOTION)
    start = time.monotonic() + 2.8
    last = None
    try:
        while (t := time.monotonic() - start) < 1.6:
            seq = ((seq + 2) & 0xfffffffe) or 2
            struct.pack_into("<I", buf, MOTION, seq - 1)
            struct.pack_into("<iii", buf, MOTION + 4, *sample(case, t))
            struct.pack_into("<I", buf, MOTION, seq)
            flags, = struct.unpack_from("<I", buf, FLAGS)
            if flags & 17 != last:
                print(f"{case} {t:+.3f}s asleep={bool(flags & 16)} locked={bool(flags & 1)}", flush=True)
                last = flags & 17
            time.sleep(0.04)
    finally:
        struct.pack_into("<I", buf, MOTION, 0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ram", type=Path)
    parser.add_argument("case", choices=["desk", "pocket", "walking", "vibration", "vehicle", "face-down", "held"])
    args = parser.parse_args()
    if args.ram.name != "guest.ram" or args.ram.stat().st_size != 1 << 30:
        parser.error("Expected the emulator's 1 GiB guest.ram")
    with args.ram.open("r+b") as f, mmap.mmap(f.fileno(), 0x9000, offset=VSHM) as buf:
        play(buf, args.case)
