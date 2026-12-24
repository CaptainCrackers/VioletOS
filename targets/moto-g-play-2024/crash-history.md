# Crash history on the Moto G Play 2024

Settings → About → Crash Logs shows up to eight records, newest first. A virtual
memory fault in a supervised service includes the service number, seL4 label,
program counter (PC) and link register (LR). A supervisor stop includes the
available caller. An explicit USB restart or bootloader request carries a reason.
"Fault observed" means a fault was seen in the previous boot and could have
been recovered. "Unknown" means there was no usable observation for that boot.
A cold start or firmware that scrubs reserved memory may erase this history.

The clear button asks for confirmation. Settings requests deletion of the
published generation. The supervisor clears all eight slots and publishes
an empty snapshot. A more recent crash invalidates a pending clear request.
This reset affects the retained records alone. A console archive already
saved on a computer is separate.

## Archive

Use the matching developer build and host on macOS. Enable USB access, unlock
the phone and dismiss any private prompt. Connect one Fogona over USB. From
the repository root run

~~~sh
python3 tools/moto.py pstore --output retained.txt
python3 tools/moto.py pstore --console --output current-console.txt
~~~

The default command reads a single 272-byte snapshot through the log request
with value 0xffff. An old build may reply with zero bytes. The tool refuses
short reads and bad cursors. Use --console on older builds to read the live
console. The host refuses to overwrite existing archives. Keep them private.
Code addresses are sensitive and the live console may include personal data.

Use --from-file with a saved binary snapshot or the complete 64 KiB region.
With --console, pass the complete region. The console parser accepts the
current bounded prefix and reconstructs wrapped full buffers before UTF-8
decoding. This preserves a multibyte character split across the boundary.

## Retention and isolation

The loader and kernel keep publishing the current boot's text from the start
of the 64 KiB console. They stop below 0xfc00. Bytes 0xfc00 through 0xfd0f
hold VCH1. The independent watchdog heartbeat starts at 0xffc0. Only structured
fields enter history. The header contains little-endian magic, next write slot,
count and a checksum over the eight fixed records and cursor state. The checksum
detects interrupted writes. Treat the contents as diagnostic input.

Only the supervisor touches the retained storage for diagnostics. The Open
Runtime gets a dedicated page with the sequence, boot number, clear request
and a fixed snapshot. Settings receives bounded display rows from the runtime.
The runtime checks the signed Settings identity, focus, lock and trusted UI
before reads and clears. USB snapshots require USB access, an unlocked device
and a clear screen, including on test images.

## Verification

Run the host checks from the repository root.

~~~sh
cc -std=gnu11 -Wall -Wextra -Werror targets/moto-g-play-2024/test_crash_history.c -o build/test-history
build/test-history build/test-history.bin
python3 tools/moto.py pstore --from-file build/test-history.bin
python3 tools/test_pstore_console.py
rustc --edition=2021 --test runtime/open/crash_history.rs -o build/test-history-reader
build/test-history-reader
~~~

The fixture should decode boots 9 through 2, newest first, with 64-bit addresses.
Check the hardware with a disposable developer handset before release. Capture
a known service fault with a debugger, compare the PC and LR, perform a warm
reset and compare Settings and the USB archive. Lock the handset and verify
USB refuses the archive. After unlocking, cancel a clear, then confirm one.
Wait for the empty view, reboot again and verify the archived records stay
cleared. A release build also needs the normal handset memory-map and
capability checks.
