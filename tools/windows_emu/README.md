# Windows emulator

The standalone Windows host belongs in this directory. It boots the VioletOS AArch64 guest using QEMU and the released emulator bundle, independently of any companion app.

- Accept explicit `--bundle` and `--qemu` paths for offline use. Downloads are optional preparation, separate from launching the guest.
- Bind QEMU control endpoints to loopback. Access only the QEMU child process created by the launcher; bound every GuestRAM access to the declared guest RAM and every memory window to its assigned range.
- Reuse the shared network relay and install mailbox through slice-addressable memory windows. Read slot headers live and use bounded slice writes, including at ring wraparound. Existing mmap callers work on macOS and Linux.
- Platform-specific tests self-skip before importing Windows APIs on other hosts. Keep shared protocol tests cross-platform.
- Use the Studio visual defaults for a fresh emulator state and preserve subsequent user preferences.

## Review this PR on Windows

Use an ordinary Windows x64 account with Git and 64-bit Python 3.12 (including pip and Tk).
From a clean checkout of the revision under review, run this at the repository root:

~~~powershell
python -B tools/windows_emu/review.py
~~~

The command creates a temporary Python environment, installs binary wheels,
runs the shared relay, push and Windows host tests, prepares verified QEMU
and the official guest, and boots a disposable profile with live audio off.
First use needs internet access for packages, QEMU, 7-Zip and the Violet release.
Allow several minutes. The temporary environment and profile are removed at exit.
Verified downloads stay in tools/windows_emu/target/emulator-cache for reuse.

Success exits 0 and writes result.json and guest.png in a new
tools/windows_emu/target/review-* folder. Inspect the screenshot for a usable
Home screen. The automated check catches blank or wrong-sized frames.
On failure, share the failing step, commit and test output after checking for
personal paths. Keep disks and keys private. Use --host-only for tests without
preparing or starting the guest.

For a manual check, follow the launch steps below with a fresh --state
directory. Open Notes, paste a long sentence and switch apps mid-paste. Check
that the remaining text stops. Close and reopen the same profile to check
persistence. Use disposable data throughout.

## Run on Windows

Requires 64-bit Windows, Python 3.12 with Tk, and native QEMU for Windows. From the repository root:

```powershell
python -m pip install -r tools/windows_emu/emulator-requirements.txt
python tools/windows_emu/prepare_emulator.py
python tools/windows_emu/emulator.py
```

Preparation obtains release metadata over HTTPS, verifies the published DMG checksum, and extracts the AArch64 guest into a fresh staging directory. A Windows DPAPI-protected provenance record binds the bundle tree to that release metadata. The Windows QEMU and archive reader have pinned installer and extracted-tree hashes, including their DLLs. The launcher verifies these records before opening an established profile. Re-run preparation if a cached artifact fails verification.

The launcher itself performs no downloads. To use existing files offline:

```powershell
python tools/windows_emu/emulator.py --qemu C:\path\qemu-system-aarch64.exe --bundle C:\path\Emulator --state C:\path\profile
```

Explicit unprepared executables are a user trust decision. An unprepared executable or guest bundle uses a separate identity-bound custom profile by default. If you supply `--state`, use a new directory or a matching custom profile. Established official profiles cannot be opened with custom artifacts. The launcher requires the existing protected root key when opening an existing disk and rejects unexpected file kinds, reparse points and state owned by another Windows account.

The guest uses persistent encrypted storage and a Windows DPAPI-protected root key in the profile. A new profile imports Studio + Scrawl preferences through the existing guest mailbox, restarting the guest once if its new disk is not yet writable. Later launches preserve the settings you choose in the guest. The viewer supports touch, PC keyboard input, selectable audio devices, and optional microphone/speaker audio with echo cancellation. Click the guest home indicator or the Home button (Ctrl+H) to return to the app grid; ordinary touch swipes still work. Use `--live-audio` to enable audio at startup, or `--screenshot path.png` to capture the actual guest framebuffer and exit.

Queued keyboard input stops when the foreground app, session, focus or lock state changes, when the viewer loses focus, or when navigation begins. The launcher validates the AArch64 board and image regions and forwards the optional verified-boot rollback floor. Raw QEMU and UART output is discarded by default. Use `--diagnostics` on a test profile to opt into persistent guest logs, which may contain sensitive guest data.

## Tests

```powershell
python -B tools/test_net_relay.py
python -B tools/test_emulator_push.py
python -B tools/windows_emu/test_windows_qemu.py
```

The first two exercise both mmap and slice windows on any platform. The native host suite self-skips on non-Windows hosts.
