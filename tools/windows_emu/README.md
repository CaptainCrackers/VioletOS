# Windows emulator

The standalone Windows host belongs in this directory. It boots the VioletOS AArch64 guest using QEMU and the released emulator bundle, independently of any companion app.

- Accept explicit `--bundle` and `--qemu` paths for offline use. Downloads are optional preparation, separate from launching the guest.
- Bind QEMU control endpoints to loopback. Access only the QEMU child process created by the launcher; bound every GuestRAM access to the declared guest RAM and every memory window to its assigned range.
- Reuse the shared network relay and install mailbox through slice-addressable memory windows. Read slot headers live and use bounded slice writes, including at ring wraparound. Existing mmap callers work on macOS and Linux.
- Platform-specific tests self-skip before importing Windows APIs on other hosts. Keep shared protocol tests cross-platform.
- Use the Studio visual defaults for a fresh emulator state and preserve subsequent user preferences.

## Run on Windows

Requires 64-bit Windows, Python 3.12 with Tk, and native QEMU for Windows. From the repository root:

```powershell
python -m pip install -r tools/windows_emu/emulator-requirements.txt
python tools/windows_emu/prepare_emulator.py
python tools/windows_emu/emulator.py
```

Preparation extracts the AArch64 guest from Violet's published Mac release and verifies its artifact checksums. It also obtains native QEMU and verifies the pinned archive checksums. The launcher itself performs no downloads; to use existing files offline:

```powershell
python tools/windows_emu/emulator.py --qemu C:\path\qemu-system-aarch64.exe --bundle C:\path\Emulator --state C:\path\profile
```

The guest uses persistent encrypted storage and a Windows DPAPI-protected root key in the profile. A new profile imports Studio + Scrawl preferences through the existing guest mailbox, restarting the guest once if its new disk is not yet writable. Later launches preserve the settings you choose in the guest. The viewer supports touch, PC keyboard input, selectable audio devices, and optional microphone/speaker audio with echo cancellation. Click the guest home indicator or the Home button (Ctrl+H) to return to the app grid; ordinary touch swipes still work. Use `--live-audio` to enable audio at startup, or `--screenshot path.png` to capture the actual guest framebuffer and exit.

## Tests

```powershell
python -B tools/test_net_relay.py
python -B tools/test_emulator_push.py
python -B tools/windows_emu/test_windows_qemu.py
```

The first two exercise both mmap and slice windows on any platform. The native host suite self-skips on non-Windows hosts.
