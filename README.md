# VioletOS

[![Runtime formally verified](https://github.com/Immortal-Protocols/VioletOS/actions/workflows/runtime-proofs.yml/badge.svg?branch=main)](https://github.com/Immortal-Protocols/VioletOS/actions/workflows/runtime-proofs.yml)

VioletOS is a smartphone operating system built on the seL4 microkernel. It runs on [supported phones](#handset) and in QEMU on a Mac. Drivers and services are separate seL4 processes, mostly written in Rust. Apps come in two kinds:

- **System components** (the boot [launcher](apps/launcher/README.md)) are small `no_std` Rust programs that talk to **Runtime**, VioletOS's own app interface.
- **Open apps** are ordinary Linux ARM programs (Rust `std`, C, Go, or a `#!/bin/python3` script) dropped into `/apps`. The phone ships with [Home](apps/open/home), [Ladybird Browser](apps/open/ladybird/README.md), [Bitchat](apps/open/bitchat/README.md), [Violet Agent](apps/open/agent/README.md), Locomo Music and [Settings](apps/open/settings/README.md), all open apps written in Rust. Apps Violet Agent builds get their own icons on Home after these. The **Open Runtime** runs them unmodified by answering their Linux system calls. See the [Open Runtime](runtime/open/README.md) and its [RFC](docs/open-app-model-rfc.md).

The look is dark layered paper with cream icons pressed into it ([paper.rs](apps/lib/violet/src/paper.rs)). Wi-Fi, Bluetooth, the phone link (Violet Shield and Phone Internet), the clock's city, deleting Agent-built apps and the passcode are all in Settings. The top 32 rows of the screen are the system's: a band no app can draw over says which app is in front, and turns violet with `VIOLET SYSTEM` for the system's permission prompts, passcode keypad and lock screen. Display draws all of these and reads touches first; the Open Runtime, which runs the apps, cannot write or read them ([compositor](system/compositor/README.md)). The power button turns the screen off, which locks the phone when a passcode is set, and turns it on again; holding it offers to power off.

**Rust is the preferred language for new VioletOS code**, including services, drivers and application logic.

## Run it on the Mac

| Command | What you get |
| --- | --- |
| `make emulator` | A clickable seL4 window (the AArch64 system; `make emulator32` for the 32-bit one) that boots straight to Home. Sound plays through the Mac's speakers; the arrow keys are the volume buttons, **H** plugs in headphones and **P** is the power button (tap to turn the screen off or on, hold to power off). Close the window or press Escape to quit. |
| `make sim` | The original native SDL simulator, including its clock and system screens. Use it for quick layout and interaction experiments. |
| `make test-emulator` | Eight QEMU scenarios covering touch transfer failures, controller recovery and watchdog handling; where touch works, a tap on Home must open Settings. |
| `make test-isolation` | Boots a diagnostic image and checks that seL4 faults when the UI tries to read touch registers, disk registers or the disk transfer buffer. |
| `make test-audio` | Holds the virtual volume buttons, plugs in headphones, plays sounds and records a tone from the Sounds test program, then checks the PCM, the recording and the on-screen volume. |
| `make test-local` | **The loop to run before pushing**: `make test-unit` (host tests, with the integration tests), `make test-system` (the AArch64 end-to-end test), `make test-ci` (the QEMU test CI runs) and `make test-system32` (the 32-bit end-to-end test). See [Testing](#testing). |
| `make test-integration` | Host only, about 8 seconds: some 360 tests that run the shipped Open Runtime, network and file bridges, Storage, Power and package-manager sources against in-memory fakes of the kernel and hardware, in parallel. The capability policy, memory protection, signals, the app lifecycle and low-memory killer, sockets, the trusted UI and passcode lock, encryption at rest and the integrity of `/data` and the installed apps, Shield enforcement, wake locks and governors, network time and full-system updates. See [tests/integration](tests/integration/README.md). |
| `make test-system` | The AArch64 end-to-end test: verified boot (the image starts; a changed kernel byte, a changed root task byte and an old version are refused), then one boot through every layer to Home, 64-bit programs' signals, posix_spawn, fork and the 47-bit layout, the timekeeper's timer, which apps cannot touch, an open app's frames composed by Display, a passcode set on Display's pad locking and unlocking the phone, and `/data` encrypted on the raw disk with its metadata's integrity record. See [targets/qemu64](targets/qemu64/README.md#the-violetos-system-on-aarch64). |
| `make test-system32` | The 32-bit end-to-end test, for what needs the real kernel, MMU or boot path: one image, two boots. The Linux ABI from C, Rust and Go (signals, fork, execve, the dynamic loader), W^X on real page tables, the capability policy and the Shield's side doors through the real system call dispatch, an older and a forged update refused, a signed system update staged in the other slot, booted as a trial and marked successful, and a passcode set in the first boot locking the second, with `/data` closed until it is typed. See [test_system.py](targets/qemu/test_system.py). |
| `make test-net-lwip` | Radio's socket code for open apps against lwIP itself, on this Mac (a second; needs lwIP's source from an image build): a slot reused mid-stream, connections that never finish closing, names nobody answers. |
| `make test-open` | Runs unmodified Linux ARM programs under the Open Runtime, started from their Home icons: Rust, C, Go and Python, including drawing, touch, PCM audio and TCP. The programs live in [targets/qemu/open-test-apps](targets/qemu/open-test-apps) and only this test's image carries them. |
| `make test-wifi-app` | Drives Settings › Wi-Fi by touch: scans, types a wrong and then the right WPA2 password on the on-screen keyboard, switches to an open network, and rejoins with the saved key after a reboot. |
| `make test-wpa` | Host only, no QEMU: the handset's 4-way handshake against an independent authenticator: PSK and PSK-SHA256 with and without 802.11w protected management frames, SAE (WPA3) and 802.1X (fetches hostap's sources once). |
| `make test-open-apps` | Drives Home, Settings (a chosen city kept in `/data` across a restart, Wi-Fi, Agent Apps) and Music. |
| `make test-lock` | The power key, the screen lock and power off: the key turns the screen off and on, Settings sets a passcode, the key then locks, the passcode unlocks, the phone starts locked after a restart, and the power sheet powers off. See [Power](services/power/README.md). |
| `make test-shield` | Violet Shield end to end in QEMU with the Python companion simulator. Signed warnings appear on Home while the demo apps keep running. See [the proof of concept](docs/violet-shield-poc.md). |
| `make test-agent` | The voice agent in QEMU with the real Mac app: QR pairing through a local relay, an encrypted install that survives a restart and gets a Home icon, Python installed as a package with a Python app, listening from the background, deleting an app from Settings, reconnect and unpair. See [the agent](apps/open/agent/README.md) and [Violet Agent for macOS](companion/mac/README.md). |
| `make test-voice` | Violet voice agent end to end in QEMU with the real Mac app: a typed request becomes a build task, the app is built and installed on the phone, Violet talks during the build and announces it. Needs `companion/mac/voice/setup.sh`. |
| `make test-locomo` | Generates a Cool Jazz track in the signed Locomo Music release, transfers it over the paired connection and checks audio in QEMU. See [Locomo Music](companion/mac/README.md#locomo-music). |
| `make test-ladybird` | Drives the Ladybird browser by touch: links, a linked style sheet, Back, scrolling and a typed address against a local web server, and HTTPS when the Mac is online. |
| `make` or `make moto` | The ellis image, AArch64, at `build/sel4/moto-aarch64/boot.img` (`make moto64` is the same). This command builds locally; installing it is a separate step (see [Handset](#handset)). |
| `make moto32` | The 32-bit handset image at `build/sel4/moto/boot.img` (same factory inputs). |
| `make moto-debug` | Reads handset status over USB. See [USB Diagnostics](services/usb-diagnostics/README.md). |
| `make bitchat-peer` | A Mac bitchat peer for testing the handset's [bitchat](apps/open/bitchat/README.md) app over Bluetooth. |

### Fast local iteration

[`tools/violet_dev.py`](tools/violet_dev.py) provides fast local loops for open apps and the `fogona` board using only the Python 3 standard library:

| Command | What you get |
| --- | --- |
| `tools/violet_dev.py mac <app>` | Native Mac preview (~2 s incremental) via `VIOLET_MAC_HOST=1 cargo run --manifest-path apps/Cargo.toml -p <app>` in a managed `VIOLET_HOST_SESSION` (supports `--scene` and `--screenshot`). |
| `tools/violet_dev.py push <app> [--location 0x...]` | Cross-compiles `<app>` for `aarch64-unknown-linux-musl` (`--release --features violet/image-fonts`), builds its `VMF1` envelope when `manifest.txt` exists, and hot-pushes over USB via `fogona-host` (`bundle-push` or `--mode data`) with zero reboot. Needs [USB access](targets/moto-g-play-2024/README.md#usb-access) on the phone, and says so before it builds. Warns when `manifest.txt` declares `tmp:` dot-files that require an `Origin::Image` `boot.img` flash. |
| `tools/violet_dev.py handset [--branches b1,b2] [--serial SERIAL] [--build-only]` | Merges branches in a detached integration worktree, runs a warm incremental [handset build](targets/moto-g-play-2024/build.py) (~35 s), verifies the exact `fastboot devices` serial + `fogona` / `current-slot: a`, flashes only `boot_a` (never `misc`/`xbl`/`abl`/`tz`/`userdata`/`boot_b` or `set_active`), and checks `fogona-host status` (with USB access off: the phone's own health check, and Home is not checked). |
| `tools/violet_dev.py list-devices` | Lists connected `VioletOS Fogona` USB devices and their IOKit `location=0x...` IDs via macOS `ioreg`. |

### Prerequisites

On an Apple Silicon Mac, install the Xcode command-line tools, Python 3 and these Homebrew packages. The native simulator needs only the host C toolchain, Make and SDL2.

```sh
brew install qemu sdl2 cmake ninja dtc
```

The seL4 targets need Rust 1.91.1 with the `aarch64-unknown-none` target (`armv7a-none-eabi` for the 32-bit `qemu32-image` and `moto32`) and Android NDK **28.2.13676358** for its ARM cross-compiler. The build looks under `~/Library/Android/sdk/ndk/28.2.13676358`; set `ANDROID_NDK_HOME` if it lives elsewhere. Put `rustc` on PATH (or set `RUSTC`). The first build downloads pinned seL4, libfdt and TLS sources, checks their SHA-256 hashes and installs the Python build dependencies in a local virtual environment. QEMU builds and runs without a handset or factory files.

The open apps in [`apps/open`](apps/open) need their own toolchains. Each is optional: a program whose toolchain is missing is left out of the image, and `make test-open` reports it as skipped.

| For | Install |
| --- | --- |
| Rust `std` programs | `rustup target add aarch64-unknown-linux-musl` (`armv7-unknown-linux-musleabihf` for the 32-bit image); or `python3 targets/qemu64/toolchain.py` |
| The Ladybird browser | `rustup toolchain install 1.98.0 --target aarch64-unknown-linux-musl` (and `armv7-unknown-linux-musleabihf` for the 32-bit image; Ladybird's Rust version); the build fetches the pinned Ladybird sources |
| Go programs | `brew install go` |
| C programs | `make qemu-image` builds the AArch64 musl sysroot with the NDK's clang (`VIOLET_ARCH=aarch64 python3 tools/build_python.py musl`; `VIOLET_ARCH=aarch32` for the 32-bit one) |
| `/bin/python3` | Install host Python with `brew install python@3.12`. The default ellis build cross-builds and bundles CPython 3.12 with its standard library. For 32-bit QEMU, prepare Python with `VIOLET_ARCH=aarch32 python3 tools/build_python.py python`. |

## Architecture

[View the VioletOS architecture diagram](docs/open-violetos-app-stack.png)

From the bottom up:

1. **seL4 kernel** ([kernel/sel4](kernel/sel4/README.md)). A pinned upstream seL4, for AArch64 by default ([kernel/sel4/aarch64](kernel/sel4/aarch64/README.md)) and for AArch32, built per target with the [board configuration](platform/sel4/board/). It is not a verified seL4 configuration; the kernel README lists every difference from upstream, and the build checks the list. The [loader](boot/loader/README.md) checks the handset's live memory map, stages the kernel and first task, and enters seL4.
2. **Supervisor** ([system/supervisor](system/supervisor/README.md)). The first task. It reads the package catalog, builds every process's address space and capabilities, maps each device into exactly one process, starts everything, and restarts the group or rolls back to the previous catalog after a fault or stall. The [package manager](system/package-manager/README.md) installs and removes components.
3. **Services**, one process per device or function. Only the service that owns a device can touch it.
4. **Two app interfaces.** [Runtime](runtime/README.md) gives built-in apps Subscribe, Get and Execute operations over a 14-word IPC message, decides which app is in front, and routes requests to services through worker threads. The [Open Runtime](runtime/open/README.md) gives open apps the Linux ARM system call interface plus `/dev/violet/{screen,events,sys,audio}`, and is itself one of Runtime's clients.
5. **Apps.** Built-in apps draw into a private 240 × 400 surface that Display scales to the screen. Open apps `mmap` a full 720 × 1600 buffer; the Open Runtime copies what they present into its own surface and Display composes it.

USB Diagnostics runs only on the handset and serves developer tools on a connected Mac. The [iPhone companion](companion/ios/README.md) relays the handset's traffic over cellular data (Phone Internet).

**The voice agent.** [Agent](apps/open/agent/README.md) on the phone pairs with [Violet Agent for macOS](companion/mac/README.md) by a one-time QR code and then meets it through the [Chariot relay](tools/chariot-relay/README.md) at `relay.chariots.sh` from any network, encrypted end to end ([protocol](docs/agent-protocol.md)). Violet's Mac voice server ([companion/mac/voice](companion/mac/voice)) runs local speech detection, streaming ASR, and Phonon TTS on MLX, paired with Local Inkling 2 Mini by default, optional ChatGPT Codex CLI (with journal and background tasks), or the external Bro (`pixel-voice`) backend. Ask for an app ("Make me a simple scorekeeper") and Violet builds and installs it on the phone, where it stays. Apps can be Rust or Python ("make it in Python"), and Violet keeps listening when you leave the Agent app and keeps talking with you while an app builds.

### Components

Each component is a package in the [catalog](image/catalog/components.json); its number is also its identity to the supervisor.

| ID | Component | Role |
| --- | --- | --- |
| 1 | [Launcher](apps/launcher/README.md) | The boot process: hands the screen to the Open Runtime, restores QEMU's radio choice, and starts the handset's USB Wi-Fi jobs. |
| 3 | [Runtime](runtime/README.md) | The built-in app interface, focus and routing. |
| 4 | [Touch](services/touch/README.md) | Novatek touch controller over SPI. |
| 5 | [Display](services/display/README.md) | The [compositor](system/compositor/README.md) and the trusted UI: the only process that maps scanout. Composes built-in apps' surfaces and the Open Runtime's (below the band, never under system UI), with damage tracking and a measured frame budget; draws the band, the lock screen, the passcode pad and the prompts, routes every touch, and checks the passcode with Storage. |
| 6 | [Storage](services/storage/README.md) | Checkpoints, per-app files and the package catalog on disk (virtio in QEMU, eMMC on the handset). |
| 7 | [Radio](services/radio/README.md) | Wi-Fi: scan, WPA2, WPA3 and 802.1X, DHCP, DNS, TCP and TLS; hosts the Phone Internet network; serves open apps' TCP sockets and, on the handset, the Bluetooth controller's HCI. |
| 8 | [Power](services/power/README.md) | Battery, the power key, sleep and shutdown, wake locks, the thermal and frequency governors (on the handset: the CPU's clock and supply by the load, throttled by the battery's temperature); brokers the PMIC for Audio and Camera. |
| 9 | [Package manager](system/package-manager/README.md) | Installs, removes and rolls back components. Always loaded from the factory image. |
| 15–20 | Runtime workers | Runtime's per-service request threads. |
| 21 | [USB Diagnostics](services/usb-diagnostics/README.md) | Handset only: status, package staging, flashing and test requests from the Mac. |
| 22 | [Audio](services/audio/README.md) | Speaker, headphones, jack, volume buttons, microphone, and open apps' PCM. |
| 23 | [Bluetooth service](services/bluetooth/README.md) | AArch64: the Bluetooth controller's HCI pages (Radio carries the controller on the handset), the HCI multiplexer and the Bluetooth host (pairing, bonds, GATT, HID), and the pairing prompt, asked of Display on its own capability and answered to it alone. The Open Runtime forwards its apps' `/dev/violet/hci` and `/dev/violet/bluetooth` calls and maps none of those pages; the bond store goes through its file system sealed with a key Storage derives from the device root key, which it never holds. The 32-bit Open Runtime runs the host itself. |
| 24 | [Open Runtime](runtime/open/README.md) | Runs Linux ARM programs from `/apps`. |
| 25 | [Camera](services/camera/README.md) | The rear camera's sensor, receiver and frames, for open apps' `/dev/violet/camera` (no app uses it now). |
| 26 | [Sentinel](system/sentinel/README.md) | Decides the Open Runtime's capability policy and paths, keeps the user's consent answers (sealed on disk) and runs the Shield's on-device scorer, in its own address space. The Open Runtime asks it and refuses without a clear yes; it does not constrain a compromised Open Runtime, which supplies every input. |
| 27 | [Process manager](system/procmgr/README.md) | Every open app's memory: the app pool's pages, the apps' page directories, CNodes, threads and kernel memory, the frame ledger and the ELF loader. The Open Runtime asks it to map a fault, copy into or out of an app (checked against that app's own regions), load a program or fork; it holds none of those capabilities and sees no app page but the screen surfaces it shares. |
| 28 | [Network bridge](services/net/README.md) | AArch64: open apps' TCP and UDP sockets and the phone's resolver, over the pages Radio (in QEMU the emulator's relay) serves them through. The Open Runtime forwards each socket call and maps none of those pages; a request about a slot is served only for the owner it was opened for. The 32-bit Open Runtime keeps them itself. |
| 29 | [File bridge](services/files/README.md) | AArch64: open apps' `/data` and its write-back to Storage, with Storage's window and Runtime's Storage lane. The Open Runtime forwards each file call under `/data`, naming the app, and holds no Storage capability (Runtime refuses it Storage's lane and private files while the bridge runs); the bridge applies the policy's path rule to every path of an app's call. The 32-bit Open Runtime keeps `/data` itself. |

Radio carries the Bluetooth controller's HCI on the handset, since the controller shares the connectivity chip and its BTIF port with Wi-Fi ([bring-up notes](targets/moto-g-pure/bluetooth-bringup.md)); the [Bluetooth host](services/bluetooth/README.md) (L2CAP, LE Secure Connections pairing and bonds, GATT, HID over GATT, `/dev/violet/bluetooth`) and the HCI multiplexer run in the Bluetooth service (23) on AArch64 and in the Open Runtime on AArch32.

### What runs today

| | QEMU on a Mac | ellis | fogona |
| --- | --- | --- | --- |
| Boot, supervisor, recovery and rollback | Yes | Dedicated VioletOS on both slots (fallback on A, active on B), or optional dual-boot on B | Dedicated VioletOS on slot A (default) or A/B VioletOS across slots A and B; slot-success marking verified (`mark_result 0x2`). Optional bring-up dual-boot on B. |
| Touch and display | Mouse clicks become touch reports | Novatek touch on either DJN panel | Chipone ICNL9916C touch, 720 × 1600 display |
| Storage | Virtual disks | eMMC volume inside boot B; app data survives reboot | Dedicated install: 10 GB for apps, remaining userdata for encrypted files; 500 MiB dual boot |
| Wi-Fi | Virtual access points, open and WPA2; HTTPS through the Mac | Scan, choose and type the password in Settings › Wi-Fi (WPA2-Personal; WPA3-Personal and Enterprise are host-tested only, never tried on a real access point), or provision over USB; HTTPS UUID | WPA2-Personal in Settings. Saved profile, scan and DHCP verified on the handset. |
| Phone Internet | — | Hosts a Wi-Fi network for the iPhone relay; traffic leaves over cellular | Unverified |
| Audio | Mac speakers and microphone | Speaker, headphones, jack, Volume Down and microphone (Volume Up not yet) | RAM fixture |
| Bluetooth LE | — (no controller) | While Wi-Fi is joined: the [Bluetooth host](services/bluetooth/README.md) for apps (`/dev/violet/bluetooth`: scan, connect, GATT client and server) and Settings › Bluetooth (pair on the trusted UI, forget); pairing with a Mac, an encrypted GATT read and the bond across a restart checked on the phone; BLE keyboards and mice host-tested only. Raw HCI (`/dev/violet/hci`) for the image's apps: [bitchat](apps/open/bitchat/README.md) chats with the iOS app. Classic audio (A2DP, HFP) host-tested only | Unverified |
| Camera | A synthetic sensor (colour bars) | Rear Hi-1336 at 1280 × 720, 30 frames per second (the service; no app ships for it now) | RAM fixture |
| Open apps | Rust, C, Go and Python, with screen, touch, audio and TCP | Rust, C, Go and Python; PCM audio; TCP over Wi-Fi | Home and Settings verified on the handset |
| Cores | Four (AArch64; the apps on cores 1-3) | Eight, both MT6762 clusters (the app in front on core 1, the others on 2-7; [SMP](targets/moto-g-pure/README.md#smp)) | One active AArch64 core |

On the ellis board, apps are started from Home by touch, or from the Mac over USB (for example `build/moto-package open-run=/apps/hello` and `build/moto-package open-log`).

## Code organization

```
apps/                 Built-in apps (no_std Rust) and open apps
  launcher/           the boot process (no_std); drawing.rs is shared
  open/               the phone's apps for /apps: home, settings, ladybird, bitchat, agent, music
  lib/violet/         the open apps' shared Rust crate: devices, drawing, the paper look and icons, text, HTTPS
  examples/           Sketches from the open app model RFC
runtime/              Runtime: protocol.rs (wire format and keys), process.rs, lanes.rs (workers), sdk.rs (app side)
  open/               Open Runtime: syscalls, devices, sockets, file system, memory pool
  arch/               What differs between AArch32 and AArch64 (the qemu64 bootstrap task and the Open Runtime's AArch64 calls)
services/             One folder per service: touch, display, storage, radio, power, audio, camera, usb-diagnostics, net (the network bridge), files (the file bridge)
system/
  supervisor/         The first task (supervisor.c)
  procmgr/            The process manager (component 27): open apps' memory, the frame ledger, the ELF loader
  compositor/         Who owns which rows and touches, damage, software blits, the frame budget, the trusted UI (run by Display)
  package-manager/    Catalog transactions on the device and manage.py on the Mac
image/                Component catalog and the package format and builder
kernel/sel4/          seL4 download, patches and build
platform/sel4/        Board configuration, shared headers, the loader and image build
boot/loader/          The loader that runs before seL4
targets/              Handset image builders, drivers and tests
  qemu/               QEMU backends (audio, power, touch fixture) and the QEMU test suites
  board/              Board descriptions (handset, QEMU, QEMU AArch64): memory map and device windows as data
  qemu64/             The AArch64 target: a 64-bit kernel, a bootstrap task, and stack.py, the whole system for AArch64 QEMU
  mac-simulator/      The native SDL simulator
tests/integration/    Host integration tests: the shipped sources joined by in-memory fakes of the kernel and hardware
tools/                Build and run on the Mac: run.py, the emulator viewer, image builders, network and USB helpers
companion/ios/        Violet Relay, the iPhone app for Phone Internet
companion/mac/        Violet Agent, the Mac half of the voice agent
docs/                 Architecture slides, the open app model RFC and the relay plan
spikes/               Earlier experiments and the handset bring-up log
src/, include/        The native simulator's UI, the bitmap font and shared headers
```

Code that differs between QEMU and the handset lives under `targets/` behind a common interface. For example, Audio builds [services/audio/process.rs](services/audio/process.rs) with either [targets/qemu/audio.rs](targets/qemu/audio.rs) or [the handset audio backend](targets/moto-g-pure/audio.rs).

## Where to change the code

| If you want to change… | Start here | Where it runs |
| --- | --- | --- |
| Home, Settings or another app's screen | Its folder under [apps/open](apps/open); the shared look (paper, icons, buttons) is [paper.rs](apps/lib/violet/src/paper.rs). `HOME_PREVIEW=out.raw cargo test -p home` and `SETTINGS_PREVIEW=dir cargo test -p settings` draw previews on the Mac. | Handset and QEMU |
| What built-in apps can ask for | [protocol.rs](runtime/protocol.rs) defines the keys; [router.rs](runtime/router.rs) decides who may use them and routes them (verified with Kani in [runtime/verify](runtime/verify/README.md)); [process.rs](runtime/process.rs) connects it to seL4 IPC. | Handset and QEMU |
| Which Linux calls open apps get | [syscall.rs](runtime/open/syscall.rs), with [sockets.rs](runtime/open/sockets.rs) (its sockets and resolver: [net.rs](runtime/open/net.rs), in the [network bridge](services/net/README.md) on AArch64), [device.rs](runtime/open/device.rs) for `/dev/violet` and the app list, and [vfs.rs](runtime/open/vfs.rs) with [fs.rs](runtime/open/fs.rs) for files (`/data` in the [file bridge](services/files/README.md) on AArch64). | Handset and QEMU |
| How open apps are loaded and paged | The [process manager](system/procmgr/README.md): [procmgr.rs](system/procmgr/procmgr.rs), [server.rs](system/procmgr/server.rs) and [pool.rs](runtime/open/pool.rs); the Open Runtime's side is [memory.rs](runtime/open/memory.rs). | Handset and QEMU |
| What goes into `/apps` | [build_initfs.py](tools/build_initfs.py); Python itself comes from [build_python.py](tools/build_python.py). | Build host |
| Which process gets which device, memory or endpoint | [supervisor.c](system/supervisor/supervisor.c) and [platform.h](platform/sel4/include/platform.h). | Handset and QEMU |
| How a touch becomes a tap | [touch.rs](services/touch/touch.rs) and [spi.rs](services/touch/spi.rs); [spi_mmio.c](targets/moto-g-pure/spi_mmio.c) accesses real registers, [fixture.c](targets/qemu/fixture.c) models them, and [events.c](services/touch/events.c) carries events to Runtime. | Shared driver, one backend per target |
| Durable app data | [storage.rs](services/storage/storage.rs), [files.rs](services/storage/files.rs), [journal.rs](services/storage/journal.rs); [block.rs](services/storage/block.rs) (virtio) or [emmc.rs](targets/moto-g-pure/emmc.rs). | Handset and QEMU |
| Wi-Fi, TCP and TLS on the handset | [radio.rs](targets/moto-g-pure/radio.rs) (Radio's event loop), [wlan_axi.rs](targets/moto-g-pure/wlan_axi.rs) (the chip), [wpa.rs](targets/moto-g-pure/wpa.rs), [join.rs](targets/moto-g-pure/join.rs) (WPA3 and 802.1X), and lwIP glue in [ip/](targets/moto-g-pure/ip/) ([sockets.c](targets/moto-g-pure/ip/sockets.c) serves open apps). | Handset |
| Bluetooth on the handset | [bt.rs](targets/moto-g-pure/bt.rs) (the controller and the HCI pages) and [wmt.rs](targets/moto-g-pure/wmt.rs) (STP and WMT); [hci.rs](runtime/open/hci.rs) is `/dev/violet/hci`, run by the Bluetooth service on AArch64. | Handset |
| The Bluetooth host: pairing, GATT, HID, `/dev/violet/bluetooth` | [services/bluetooth](services/bluetooth/README.md) (host.rs, smp.rs, gatt.rs, hid.rs; the service's process.rs, server.rs and proto.rs); its pass is [bluetooth.rs](runtime/open/bluetooth.rs); the Open Runtime's side is [btremote.rs](runtime/open/btremote.rs) on AArch64 and [btlink.rs](runtime/open/btlink.rs) on AArch32; Settings' page is [bluetooth.rs](apps/open/settings/src/bluetooth.rs). | Handset (QEMU has no controller) |
| Networking in QEMU | [services/radio](services/radio/README.md) with the Mac-side [emulator_endpoint.py](tools/emulator_endpoint.py) and, for open apps' sockets, [net_relay.py](tools/net_relay.py). | QEMU and the Mac |
| The power key, the screen lock and power off | [power.rs](runtime/open/power.rs) and its rules in [lock.rs](runtime/open/lock.rs); Home's lock screen is [lock.rs](apps/open/home/src/lock.rs); the key itself comes from [Power](services/power/README.md). | Handset and QEMU |
| The band, the passcode pad, the lock screen and the prompts | Display's: [server.rs](system/compositor/server.rs), [trusted.rs](system/compositor/trusted.rs) (the rules) and [ui.rs](system/compositor/ui.rs) (the drawing); the Open Runtime's side is [trusted_ui.rs](runtime/open/trusted_ui.rs). | Handset and QEMU |
| Sound and the microphone | [services/audio](services/audio/README.md) and the board backend under `targets/`. | Handset and QEMU |
| Watchdog behavior | [watchdog.c](platform/sel4/board/watchdog.c) | Handset and QEMU |
| Where seL4 comes from and how it boots | [kernel/sel4/build.py](kernel/sel4/build.py), the [board configuration](platform/sel4/board/) and the [loader](boot/loader/). | Build host and early ARM boot |
| The handset image layout | [loader/build.py](platform/sel4/loader/build.py) links the payload; [phone_image.py](tools/phone_image.py) writes the Android v2 boot format, with the `/apps` image as its ramdisk. | Build host |
| How the Mac window talks to the guest | [run.py](tools/run.py) starts QEMU and the Mac-side helpers; [viewer.c](tools/emulator/viewer.c) shows the 720 × 1600 framebuffer, plays and records sound, and turns mouse events into touch reports. | Mac |
| The native simulator | [screen.c](src/screen.c) and [simulator.c](targets/mac-simulator/simulator.c). | Native host process |

For example, change a label in `apps/open/settings/src/pages.rs` to update both seL4 targets. Change `spi_mmio.c` and only the handset build changes.

## Try it in QEMU

`make emulator` boots to Home: the date, the Violet Shield pill, and an icon for each app. Tap an icon to open it; every app has a **‹ Home** button, and holding the top edge for a second also comes back. Tap **Settings** for Wi-Fi (the emulator offers three virtual networks), Bluetooth, Phone Link, Date & Time (the city whose date Home shows), Agent Apps, Passcode, Power and About. Press **P** to turn the screen off and again to turn it on; once a passcode is set, that locks the phone. **Ladybird Browser** opens a start page of links; tap the address bar to type any address.

### Persistence

Open apps keep files in `/data`, which the Open Runtime (on AArch64 the [file bridge](services/files/README.md)) writes back to Storage and loads on the next boot: Settings' saved networks and Phone Internet code, the shared settings, and so on. `/data` and the installed apps are encrypted (XTS-AES-256) under a key the passcode unlocks, and `/data`'s metadata and the installed apps are checked against an integrity record so that a part of either put back from an older state is refused ([encryption at rest](docs/encryption-at-rest.md#integrity); the record is on the same eMMC, so the whole disk put back is not, [hardware root of trust](docs/hardware-root-of-trust.md)). QEMU keeps them on a raw disk in `build/sel4/qemu` with its root key in a blob beside it; fogona stores its encrypted volume on UFS, and ellis uses the same code with an MSDC0 block driver (see the [handset storage layout](targets/moto-g-pure/README.md#handset-storage)). Apps Violet Agent installs live in their own extent of the disk and survive restarts too.

### AArch64 (the default) and AArch32

Since November 28, 2026 AArch64 is the default architecture for every build and the tests that cover it (`image/packages/violet_arch.py`). On QEMU `virt` (Cortex-A53) `make qemu-image` builds the same pinned seL4 as a 64-bit kernel, the Supervisor, the Rust and C services, Storage's `/data`, the Sentinel and the Open Runtime with its policy and Shield, and Home, Settings, Music and Ladybird as 64-bit Linux programs (see [targets/qemu64](targets/qemu64/README.md) for the layer table and each check). `make emulator`, `make test-emulator`, `make test-system`, `make test-ci` (and CI), `make test-open-apps` and `make test-ladybird` boot it. The 32-bit system stays buildable and tested: `make qemu32-image`, `make emulator32`, `make test-system32` (in `make test-local`), `make moto32`; the suites whose test programs exist only for it (`test-isolation`, `test-audio`, `test-open`, `test-memory`, `test-wifi-app`, `test-packages`, `test-agent`, `test-shield`, the `test-moto-*` handset tests) build and boot the 32-bit image.

The supervisor's timekeeper runs there too, with a timer only it can program: the 64-bit kernel enables the EL0 physical timer only while a thread the supervisor flagged runs ([kernel/sel4/aarch64](kernel/sel4/aarch64/README.md#why-the-physical-timer-is-given-per-thread)), so services and the Open Runtime sleep (QEMU at idle Home: 18% of a host core instead of 100%) and no app can stop or move anyone's wake-up. Verified boot is there too (the entry stub checks the kernel and the supervisor against the signed manifest and the rollback floor, [verify.c](targets/qemu64/verify.c)), as are fork without `CLONE_VM` and the 47-bit address layout (`vma::Layout64`). What is not there on AArch64: a few calls whose structures are not converted, and the policy probe and C/Go ABI programs `make test-system32` runs on AArch32. `test_system.py` prints any layer `differences.json` lists as absent, never as a pass (now none), checks that an app's access to the timer traps, and locks and unlocks the phone on Display's pad within the same boot.

The ellis board also runs AArch64: `make moto64` builds a boot image whose header asks MediaTek's LK for a 64-bit kernel, with a 64-bit loader ([loader64.S](boot/loader/loader64.S) and the shared [loader.c](boot/loader/loader.c)), the AArch64 kernel built for the handset, and the handset's Supervisor, services (display, touch, eMMC storage, power, USB Diagnostics, Radio with Wi-Fi), Sentinel, Open Runtime and open apps for AArch64. It boots in about 8 s to the Open Runtime's screen (Home, behind the lock screen when a passcode is saved), answers on USB Diagnostics, keeps the saved `/data`, scans Wi-Fi and fetches a UUID over verified HTTPS ([the record](targets/moto-g-pure/README.md#aarch64-boot-path)). It also carries Camera (its frame window as two 2 MiB frames, not yet exercised on the phone) and the timekeeper with the per-thread timer. Its loader verifies the kernel and the supervisor (accepted and, with one changed kernel byte, refused on the phone; the bootloader is unlocked, so this catches corruption, not a replaced image), and once the system is healthy it marks its boot slot successful in Android's `bootloader_control` record, which LK reads: B's tries are no longer spent on every boot. This is the default handset build (`make moto`); `make moto32` builds the 32-bit one.

## Handset

Check your board and firmware before flashing. The [handset setup guide](docs/handset-setup.md) covers [fogona](docs/handset-setup.md#fogona) and [ellis](docs/handset-setup.md#ellis). Follow the instructions for your board only. A first install can erase Android and your data.

## Testing

`make test-local` is the loop to run before pushing. It has four parts:

| Part | What |
| --- | --- |
| `make test-unit` | Every host test, starting with the [integration tests](tests/integration/README.md): the shipped sources of the Open Runtime, Storage, Power and the package manager, built for the Mac and joined by in-memory fakes of the kernel and hardware edges, twice (the shipped 4 KiB pages and the 64 KiB configuration). CI runs this. The whole of `test-unit`: about 50 s measured. |
| `make test-system` | The AArch64 end-to-end test: four short verified-boot boots, then one boot through every layer and the 64-bit programs. |
| `make test-ci` | The QEMU test CI runs (`test_open_apps.py`, two boots), on the AArch64 image `test-system` built. |
| `make test-system32` | The 32-bit end-to-end test: one image, two boots, for what needs the real kernel, MMU, boot path or the real system call dispatch; it rebuilds the normal 32-bit image afterwards. |

The target is the whole loop in under 10 minutes. `make test-local` as one command took 362 s (6 min 2 s) on November 28, 2026, on an Apple Silicon Mac with the images already built once (the builds are incremental), with the AArch64 system on four QEMU cores and other agents' builds running beside it (261 s before, on one core and an idle Mac).

**Write a host integration test, not a QEMU suite.** A new QEMU suite builds its own image and boots it, serially, and eleven of them had grown to about 15 minutes. A test in `tests/integration` builds its own phone in memory, runs in milliseconds beside the others and runs in CI. Use QEMU only for what a host cannot show (real page tables, real signal delivery, the boot path), and add it to [test_system.py](targets/qemu/test_system.py) within its two boots. [docs/test-map.md](docs/test-map.md) lists where every assertion of the old suites went, including the few that were dropped and why.

**A Python host test is any file named `test_*.py`.** `make test-unit` finds them by name and runs each as `python3 <file>` from the repository root, so a new one needs no entry anywhere; it runs its own tests when run that way (`if __name__ == "__main__": unittest.main()`). A file that exits 0 having run no test fails (unittest must report a test run; a script that checks things itself must print its result), and one whose tests all skipped is named in the run's last line. It must run in seconds without a phone or the network; one that needs macOS, a phone or a tool CI's Linux runner lacks skips itself with a one-line reason (`unittest.skipUnless`). The scripts that boot QEMU (`targets/qemu` and a few others) are left out by name in `NOT_HOST_TESTS` in [tools/run_unit_tests.py](tools/run_unit_tests.py).

The older suites (`test-open`, `test-audio`, `test-memory`, `test-wifi-app`, `test-ladybird`, `test-shield`, `test-agent`, `test-packages`, ...) are separate local targets outside the loop: run the one for the area you changed.

## Continuous integration

[GitHub Actions](https://github.com/Immortal-Protocols/VioletOS/actions/workflows/ci.yml) runs on pull requests and pushes to `main`. The Linux job builds the 32-bit QEMU image and runs the host unit tests (`make test-unit`); the macOS job builds the AArch64 system with the open apps it needs and runs one QEMU test on it (`make test-ci`: `test_open_apps.py`, whose first boot also makes `test_guest.py --spi normal --watchdog-enabled`'s checks, and a second boot on the same disk). Every other QEMU suite (`make test-open`, `test-agent`, `test-ladybird`, `test-shield`, ...) runs locally.

The AArch64 move was sized before it was made: from an empty tree with CI's settings (no caches, `VIOLET_OPEN_SKIP`, Rust 1.91.1 with the two AArch64 targets), `make test-ci` took 55 s for the 32-bit image and 83 s for the AArch64 one on the same Mac (November 28, 2026). The last 32-bit CI run's `make test-ci` step took 100 s of a 157 s macOS job, so about 150 s and a job near 3.5 minutes are expected; the first AArch64 run will tell.

On November 30, 2026 CI jobs took 5.5 to 6.5 minutes, and up to 10.6 on a slow macOS runner (the same steps two to three times slower). The macOS job sets the pace. It now boots once fewer (`test_guest.py`'s checks moved into `test_open_apps.py`'s first boot), builds the system's components in parallel (`image/packages/build.py`, the Open Runtime first), and keeps the build's Python packages and the apps' musl C library between runs; the Linux job keeps the apps' host test dependencies (`build/host-tests`).

**Keep CI under 5 minutes.** Don't add QEMU suites to `test-ci` or new jobs to the workflow. If CI must cover something new, add a host integration test (`tests/integration`, run by `make test-unit`) or another host test that runs in seconds, and leave apps CI doesn't need out of its build (`VIOLET_OPEN_SKIP` in the workflow).

The handset image and handset tests need the factory files and run locally. The public HTTPS endpoint test is separate: `make test-wifi-live`.

## Design documents

- [Developing on your Violet](docs/developing-on-your-violet.md): official release vs. local dev builds, key pinning (Key ID 1 vs. Key ID 2), A/B OTA channels, and returning to production OTAs.
- [Open app model RFC](docs/open-app-model-rfc.md), with its implementation status.
- [Cellular relay plan](docs/cellular-relay-plan.md) for Phone Internet.
- [Cellular](docs/cellular.md), [Biometrics](docs/biometrics.md) and [GPU, video and the display engine](docs/gpu-video.md): what the device has, what VioletOS drives of it, and why the rest is not done.
- [Shield data](docs/shield-data.md) and [Shield pairing](docs/shield-pairing.md): collecting real traces, and enrolling a companion's key.
- [Verified boot](docs/verified-boot.md): what the loader checks on QEMU, and why the handset stays unlocked and unverified.
- [Locking the fogona bootloader to its owner's key](docs/fogona-bootloader-lock.md): a plan, not a feature: what is known, what has to be built first, and the order to try it in.
- [Encryption at rest](docs/encryption-at-rest.md): `/data` and the installed apps under the passcode, and what the handset's root key is not.
- The original design-review slides: [complete lifecycle stack](docs/violetos-complete-lifecycle-stack.png), [folders and layers](docs/violetos-folders-layer-cake.png), [Runtime contract and updates](docs/violetos-runtime-contract-updates.png) and the [earlier proposed stack](docs/proposed-violetos-stack.png).
