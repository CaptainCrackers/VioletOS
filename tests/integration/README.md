# Host integration tests

`make test-integration` (also the first step of `make test-unit`, so CI runs it). It builds the test binary twice in parallel, with the 4 KiB pages `runtime/open/sys.rs` ships and with 64 KiB pages (`--cfg page64`, the other configuration `procmgr.rs` supports), and runs each (about 670 tests, in parallel): about 6 seconds on an Apple Silicon Mac including both compiles, 1.2 seconds per run.

These tests replace the QEMU suites that waves 1 and 2 of the security work added. [docs/test-map.md](../../docs/test-map.md) says where each of their assertions went.

## What they are

The **shipped sources**, pulled in by `#[path]` and compiled unchanged for this machine, joined by **in-memory fakes of the kernel and hardware edges**. When `policy.rs` or `lifecycle.rs` changes, these tests run the new code. The exception is the stand-ins below: where a shipped file cannot be built for a host, its glue is copied, and a test of what that glue does checks the copy (docs/test-map.md marks those rows **stand-in**).

| Shipped, unchanged | From |
| --- | --- |
| `policy`, `manifest`, `fs`, `shield`, `scorer`, `sysui`, `lifecycle`, `signal`, `vma`, `elf`, `entropy`, `loopback`, `sockaddr`, `slots`, `names`, `sntp`, `inflate`, `hcimux`, `frames`, `powerctl`, `abi`, `bluetooth` (with the whole Bluetooth host, [services/bluetooth](../../services/bluetooth/README.md), and its BearSSL crypto, `crypto.c`) | [runtime/open](../../runtime/open) (list: [open/mod.rs](open/mod.rs)) |
| AArch64 Bluetooth headphones ([scenarios/headset.rs](scenarios/headset.rs)), L2CAP signalling, AVDTP/A2DP with SBC, AVRCP and the host-only RFCOMM and HFP tests ([scenarios/classic.rs](scenarios/classic.rs)) | [edr.rs](../../services/bluetooth/edr.rs), [services/bluetooth/classic](../../services/bluetooth/classic/mod.rs) |
| `procmgr` (address spaces, the ELF loader, copies to and from app memory) | [system/procmgr/procmgr.rs](../../system/procmgr/procmgr.rs) |
| `server`, `proto` (the process manager's requests) and `memory` (the Open Runtime's side of them), joined by an in-memory link in [scenarios/procmgr.rs](scenarios/procmgr.rs), with `contain` (what a warm start of the Open Runtime closes and gives back) and `sender` (which messages on the fault endpoint the kernel can have sent) | [system/procmgr](../../system/procmgr), [runtime/open/memory.rs](../../runtime/open/memory.rs), [runtime/open/contain.rs](../../runtime/open/contain.rs) |
| The network bridge (component 28): `server`, `proto` and the `net.rs` it runs over the socket pages (a buffer per test, `net::host`), and `netlink` (the Open Runtime's AArch64 side), joined by an in-memory link with a stand-in Radio in [netbridge.rs](netbridge.rs); a fault in the bridge as the supervisor and process.rs handle it (`fault_next`). The test binary's allocator counts each thread's allocations as the phone's heap.rs would (`heapcount` in [main.rs](main.rs)), so a test can check what a component takes of its heap | [services/net](../../services/net), [runtime/open/net.rs](../../runtime/open/net.rs), [runtime/open/netlink.rs](../../runtime/open/netlink.rs) |
| The Bluetooth service (component 23): `server` and `proto` over the air's fake controller and the shipped Display (asked on the service's own badge), and `btremote` (the Open Runtime's AArch64 side), joined by an in-memory link in [btservice.rs](btservice.rs); a fault as the supervisor and process.rs handle it (a fresh server, `after_fault`); the bond store sealed with the key the World's Storage derives (mount.rs `derived`); the service's hci.rs over two pages in memory (hci.rs `pages`), for the controller's reset after a fault | [services/bluetooth/server.rs](../../services/bluetooth/server.rs), [proto.rs](../../services/bluetooth/proto.rs), [runtime/open/btremote.rs](../../runtime/open/btremote.rs) |
| USB access ([scenarios/usb_access.rs](scenarios/usb_access.rs)): the Moto G Play's check of what the cable may ask, and the Moto G Pure's, asked with the word the shipped Display writes, and the runtime's rules behind them; the Moto G Play's control endpoint after a request that was cut short | [targets/moto-g-play-2024/usb_access.h](../../targets/moto-g-play-2024/usb_access.h), [usb_ep0.h](../../targets/moto-g-play-2024/usb_ep0.h), [services/usb-diagnostics/gate.rs](../../services/usb-diagnostics/gate.rs) |
| Waiting on core 0 ([scenarios/corewait.rs](scenarios/corewait.rs)): the Bluetooth service's seed (`seed`) against a model of the handset kernel's scheduler: fixed priorities, a yield reaches only the yielder's priority, not MCS, and a thread that never blocks takes a whole 10 ms timeslice. The model checks that the Open Runtime waits at most one 200 ms part, and that the parts' credit adds up. The watchdog's gate on the supervisor's heartbeat (`watchdog_gate.h`, compiled from C by run.sh) runs against a model of the chain that kicks it, with LK's 30 s TOPRGU length and 60 s for dual mode. One case is a first boot whose Storage serves only 20 s to 400 s in: the supervisor's loop uses the shipped `ota.rs` `Mark` and calls Storage only once it serves | [services/bluetooth/seed.rs](../../services/bluetooth/seed.rs), [platform/sel4/include/watchdog_gate.h](../../platform/sel4/include/watchdog_gate.h), [system/supervisor/supervisor.c](../../system/supervisor/supervisor.c) `storage_call` |
| The file bridge (component 29): `server`, `proto`, `data` (the write-back's link, with Storage's edge `host_storage` joined to the shipped Storage) and `decide` (the policy's path rule it applies), and the Open Runtime's AArch64 side, `vfs` (paths routed to the bridge or kept here) and `datalink`, joined by an in-memory link in [filebridge/](filebridge/mod.rs); a fault in the bridge as the supervisor and services/files/process.rs handle it | [services/files](../../services/files/README.md), [runtime/open/data.rs](../../runtime/open/data.rs), [vfs.rs](../../runtime/open/vfs.rs), [datalink.rs](../../runtime/open/datalink.rs) |
| `protocol` (the IPC message) | [runtime/protocol.rs](../../runtime/protocol.rs) |
| Power's wake locks and governors, and suspend to RAM's decisions | [services/power/policy.rs](../../services/power/policy.rs), [suspend.rs](../../services/power/suspend.rs) |
| The boot slot writer, its SHA-256, the slot metadata and the bootloader's choice | [services/storage/slotwrite.rs](../../services/storage/slotwrite.rs), [targets/moto-g-pure/slot.rs](../../targets/moto-g-pure/slot.rs) |
| The update manifest check, with BearSSL's real P-256 verification | [system/package-manager/ota.rs](../../system/package-manager/ota.rs), [verify_crypto.c](../../system/package-manager/verify_crypto.c) |
| Trying a system first on the Moto G Play 2024 ([scenarios/try_first.rs](scenarios/try_first.rs), [storage/fogona_slot.rs](storage/fogona_slot.rs)): its GPTs, a model of its bootloader that spends tries, the watchdog's decision and the mark | [slot_health.rs](../../targets/moto-g-play-2024/slot_health.rs), [slotwrite.rs](../../services/storage/slotwrite.rs), [trial_watchdog.h](../../targets/moto-g-play-2024/trial_watchdog.h) |
| The supervisor's own entry to it, `ota_verify` (built as the image builds it, not as a test, with `VIOLET_SYSTEM_VERSION=4` as its floor) | [system/package-manager/verify.rs](../../system/package-manager/verify.rs) |
| What a restart keeps of `/data` (`writeback::key`: everything under `/data`, nested folders included, but not `*.ota-staging`) and the volume key requests (`key_call`) | [services/storage/writeback.rs](../../services/storage/writeback.rs) |
| The data volume's key and cipher: Storage's mount.rs (the root key, the key block, `UNLOCK` and `SETPIN`, the app store's `APPS_SEAL` and `APPS_CHECK`), volume.rs, crypt/ (XTS-AES-256, the key block, PBKDF2, the integrity key), VioletFS with its metadata tag and integrity record (violetfs/seal.rs) and the filesystem server, over Storage's own stand-in disk driver | [services/storage](../../services/storage), [tests/block.rs](../../services/storage/tests/block.rs) |
| The installed apps' directory, its hash table and Storage's tag (`appstore.rs`, through its `Medium`; the World keeps its own stand-in `Store` for the policy's tests) | [runtime/open/appstore.rs](../../runtime/open/appstore.rs) |
| Home's, Settings' and the Agent's manifests | `apps/open/*/manifest.txt` |
| The Open Runtime's two screen surfaces: which one it draws into and what it carries over (`flip`), against the shipped Display over a board with the hardware layer | [runtime/open/flip.rs](../../runtime/open/flip.rs), [scenarios/swap.rs](scenarios/swap.rs) |
| The supervisor's M4U table for the display engine and the order it is turned on in | [system/supervisor/m4u.rs](../../system/supervisor/m4u.rs) |
| Display: the compositor and the trusted UI (`server.rs`: presents, touch routing, the band, the lock screen, the pad, the prompts, the passcode against the shipped Storage through Display's own page; `trusted.rs`, `ui.rs`, `scene.rs`, `display.rs`, `blit.rs`), reached by the Open Runtime's stand-in through its Display capability as on the phone | [system/compositor](../../system/compositor), [display.rs](display.rs) |
| The Open Runtime's Wi-Fi commands and auto-connector (`wifi`) | [runtime/open/wifi.rs](../../runtime/open/wifi.rs) |
| Radio's handset Wi-Fi station: the scan, station frames, driver, frame protection, SAE, EAP with its BearSSL TLS client, the credential record and join.rs (the whole join radio.rs runs for a network with a credential, its rejoin, and its answer to `WIFI_SECRET`), against the firmware's register model (`test_radio_bus.rs`); radio.rs's message loop itself is not built here | [targets/moto-g-pure](../../targets/moto-g-pure) (list: [radio/mod.rs](radio/mod.rs)) |

The core 0 scenarios also compile Fogona's shipped [USB priority policy](../../targets/moto-g-play-2024/usb_schedule.h) through a C bridge. They check that polling without the timekeeper lets the supervisor and services run, while notification-driven USB retains priority over busy services.

Compiling those modules with `--test` also runs the unit tests inside them, which is why `make test-unit` no longer builds `inflate.rs`, `slots.rs`, `names.rs`, `loopback.rs`, `sockaddr.rs`, `sntp.rs` and `lifecycle.rs` one by one.

| Fake ([kernel/mod.rs](kernel/mod.rs)) | Stands in for |
| --- | --- |
| `clock` | The timer: `sys::now_ns`, `sys::pause`, `ticks`. Time moves only when a test says so. |
| `ipc` | seL4 endpoints (`ipc_call`, the symbol `runtime/protocol.rs` declares) and notification badges. A service is a closure behind a capability slot. |
| `sys`, `pool` | The frame and page-table calls and the page pool `procmgr.rs` maps app memory with. The fake MMU records every mapping and panics on one that is writable and executable. |
| `Disk` | A block device that can lose power (Storage's own `tests/testdisk.rs`). |
| `Screen`, `Link` | The panel (a view of Display's scanout, which only Display writes), the network link with a scripted peer. Display's board ([display.rs](display.rs)) holds scanout, the Open Runtime's surface, the touch controller's state as Touch would sample it, and the system font from src/glyphs.h. |
| `serial` | The log page: every `log!` line the shipped code writes. |
| `bluetooth::Air` ([bluetooth/mod.rs](bluetooth/mod.rs)) | The phone's Bluetooth controller under the shipped multiplexer, and remote devices on its air, each the shipped `Host` over a controller of its own: advertising and reports, connections in both roles, the LTK handshake of encryption, disconnection, ACL in 27-byte fragments, connections that fail to be established (0x3e). `Bench` is a phone's Bluetooth service on it without the rest of the runtime. |
| `radio::ap` ([radio/ap.rs](radio/ap.rs)) | A Wi-Fi access point on the register model's air: SAE (IEEE 802.11-2020 Annex J.10's peer, or a second sae.rs), Open System authentication and association, and an EAP server for PEAP/MSCHAPv2 and EAP-TLS on BearSSL's server engine ([radio/eap_server.c](radio/eap_server.c)), which refuses an untrusted client certificate with an unknown_ca alert as FreeRADIUS does; `Many` puts several on the air. The WPA2 handshake after association is the test's stand-in (`Env::psk_handshake`). hostap's 4-way handshake is the one piece of Radio's join not here: the tests check the PMK join.rs hands it against the access point's (`make test-wpa` runs hostap's handshake). |

Every fake is a `thread_local!`. The test runner gives each test its own thread, so each test has its own phone and they all run in parallel. Nothing is a file or a port. Two shipped pieces keep state of their own: `procmgr.rs`'s frame ledger is per thread on the host and `World::boot_with` empties it, so a new boot starts with every page free; `powerctl.rs` keeps a process-wide static of wake-lock holders, so only one scenario may use it (below).

A restart (`w.reboot()`, `w.shutdown()`) is a clean shutdown: it keeps what the write-back sends (`writeback::key`). A power cut, and whether a file was committed by `fsync`, is not modelled here; Storage's `tests/writeback_tests.rs` covers it.

## What they are not

Seven files of the Open Runtime are **not** built here: `mod.rs`, `syscall.rs`, `device.rs`, `sockets.rs`, `trusted_ui.rs`, `data.rs` and `guard.rs` (data.rs's `AppWindow`, the app store's window and calls, is among them). They reach memory at fixed 32-bit addresses (the pool at `0x2000_0000`, the framebuffer, the shared pages) or seL4 directly, and a 64-bit host cannot map those addresses (macOS reserves everything below 4 GiB).

Stand-ins take their place: the same decisions called in the same order, each function naming the one it follows. Some of them are copies of shipped glue, not just calls (guard.rs `subject`, `gate_open`, `fd_write_error`; syscall.rs `fault_signal`'s classification; trusted_ui.rs `caller`, `ui_tick` with its SYNC, prompt and events, `bt_prompt` and its EV_ANSWER branch (the gate itself is bluetooth.rs `prompt_gate`, shipped), `ui_sys`, and data.rs's boot `unlock`; mod.rs's touch poll in `display_touch`), so a change to the shipped copy is not seen here. docs/test-map.md lists each property that rests on one.

- [open/mod.rs](open/mod.rs): `Runtime`, with the fields the shipped `impl Runtime` blocks use. `manifest.rs` is built unchanged against it.
- [open/front.rs](open/front.rs): the system call dispatch. A scripted app issues real Linux ARM call numbers with pointers into its own memory (a real `procmgr::Space`).
- [open/trusted_ui.rs](open/trusted_ui.rs) and [open/life.rs](open/life.rs): the Open Runtime's side of the trusted UI, calling the shipped Display (each phone has a Storage on a 1 MiB disk that a reboot keeps; `/data`'s files are kept beside it, `Persisted`, and held back until the passcode opens the volume); `lifecycle.rs` applied to running apps. The band, the lock screen, the pad, the prompts and the touch routing are the shipped Display's, not a stand-in.

So a host test proves the decisions and how they combine. It cannot prove that `syscall.rs` calls them. That is what the one QEMU test is for: [targets/qemu/test_system.py](../../targets/qemu/test_system.py) (`make test-system32` on the 32-bit system; `make test-system` on AArch64) runs the real dispatch, real page tables, real signal delivery and one real slot switch across a reboot.

When a file leaves that list (its fixed addresses go behind a function), add it to `shipped!` in `open/mod.rs` and delete its stand-in.

## Add a test

Put it in the file for its area under [scenarios/](scenarios/) (or add a file and name it in `scenarios/mod.rs`). A test builds a phone, acts and asserts:

```rust
use crate::world::*;

#[test]
fn an_app_cannot_read_settings_networks() {
    // An image with Home, Settings and the Agent (their shipped manifests) and one more app.
    let mut w = World::boot(Image::new().app("notes", ""));
    let notes = w.open_app("notes");                        // as a tap on its Home icon
    assert_eq!(w.app(notes).read_file("/data/networks"), Err(ENOENT));
    assert!(w.app(notes).sys("wifi join 0 00").starts_with("error not allowed"));
    assert_eq!(w.logged("policy: notes"), 1);               // the shipped code's own log line
}
```

| Call | Does |
| --- | --- |
| `Image::new().app(name, manifest).file(path, bytes)` | The boot image. `Image::bare()` has no Home. |
| `World::boot(image)`, `w.reboot()`, `w.shutdown()` + `World::boot_with(image, kept, seed)` | Power on; restart on the same `/data`; a boot with a chosen seed for the random generator. |
| `w.open_app(name)`, `w.start(path, caller)`, `w.fork(parent)`, `w.front(Some(i))`, `w.install(name, manifest)`, `w.uninstall(name)` | Run apps: from Home, by another app, a child process, an Agent-installed app. |
| `w.app(i).open / read_file / write_file / stat / unlink / rename / mkdir / listdir / socket / mmap / mprotect / munmap / brk / sigaction / kill` | Linux system calls by app `i`. `Ok(value)` or `Err(errno)`. |
| `w.app(i).syscall(number, [r0..r5])` | A raw call. `w.app(i).string(offset, "text")` puts an argument in the app's memory. |
| `w.app(i).sys("consent mic")` | A `/dev/violet/sys` command and its answer. |
| `w.app(i).touch(address, Access::Write)` | The app reads, writes or runs memory: `Ok`, a signal to its handler, or the status it was ended with. |
| `w.advance_secs(n)`, `w.advance_ms(n)` | Time passes; the runtime's loop runs throughout. |
| `w.tap(x, y)`, `w.finger(x, y, down)`, `w.enter("1357")`, `w.answer_prompt(true)` | The touch controller, read by Display first. `tap` returns the app that got the touch. |
| `w.present(i, colour)`, `w.screen.pixel(x, y)`, `crate::display::with(\|d, board\| ...)` | What the app draws (into the Open Runtime's surface, then `SCREEN_SHOW`; Display's answer code), what the panel shows, and Display itself (`d.tick(board)` is a pass of Display's own timer, with no call from the Open Runtime). |
| `w.log()`, `w.logged("text")`, `w.mark()` + `w.since(mark)` | The log. |
| `w.rt` | The runtime itself, for anything else (`w.rt.shield`, `w.rt.fs`, `w.rt.pool`, ...). |
| `serve_through_runtime(handler)` | Put a service's request handler behind Runtime's tickets, as an open app reaches one. |
| `kernel::ipc::serve(slot, handler)`, `kernel::Link`, `kernel::Disk` | The fakes directly, for a component that has no `World` (see `scenarios/ota.rs` and `scenarios/time.rs`; no scenario uses `Disk` yet). |
| `w.type_code("Violet-pass.2026")`, `Persisted { disk, root, .. }`, `crate::storage::disk()`, `crate::storage::diag()` | Type a passcode on the trusted UI's pad or keyboard; boot on a chosen Storage disk or root key (`RootFrom::Missing`, `Other`, `Disk` for the handset's); the disk and Storage's diagnostic now (`scenarios/encryption.rs`). |
| `crate::storage::apps(write, first, count, buf)`, `crate::storage::seal_event()`, `crate::open::appstore::Store::load(fs, medium)` | Storage's app extent through the window; what /data's metadata check found; the shipped app store over a `Medium` (`scenarios/integrity.rs` has one on the shipped Storage, on a 16 MiB disk so there is an app extent). |

Rules for a new test:

- Keep it parallel: no files outside what `run.sh` prepares, no ports, no statics. One shipped module, `powerctl.rs`, keeps a static of its own; only `scenarios/power.rs` may use it, in one test.
- Assert on what the shipped code decided or logged, not on a log line a stand-in wrote.
- To join a new component, give its hardware or kernel access a narrow function or trait, add the source to `shipped!` (or a `#[path]` in `main.rs`) and fake only that edge.
- If the property needs the real kernel, page tables or the boot path, it belongs in `targets/qemu/test_system.py`, within its two boots.

## Run one test

```sh
tests/integration/run.sh trusted_ui            # a filter on the test name
tests/integration/run.sh --nocapture           # any option of the test binary
```

`run.sh` needs BearSSL's sources (`make setup` or any image build fetches them), `cc`, `python3` and `openssl`, the same as `system/package-manager/test_ota.sh`. It builds all of BearSSL for the host once (for the Wi-Fi scenarios' TLS client and server; again only when a source changes) and makes a throwaway PKI with `openssl` for them, renewed weekly (`WIFI_PKI`).
