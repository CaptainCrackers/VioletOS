# Bluetooth host

VioletOS's Bluetooth host serves `/dev/violet/bluetooth`. It supports LE Secure Connections, GATT client and server, HID over GATT and, on AArch64, [Bluetooth headphones](#bluetooth-headphones-on-aarch64). The code here is plain Rust with no hardware in it: H4 packets in and out, time and random bytes handed in, text lines to and from its clients, the bond store as bytes.

| File | What it holds |
| --- | --- |
| [host.rs](host.rs) | The host: links, the commands it gives the controller, L2CAP reassembly and fragmentation, the LE signalling channel, the app interface's lines, pairing, bonds, HID devices, the store's format. |
| [smp.rs](smp.rs) | The Security Manager on one link, both roles. |
| [crypto.rs](crypto.rs), [crypto.c](crypto.c) | AES-CMAC, f4, f5, f6, g2, h6, ah; P-256 key pairs and Diffie-Hellman from BearSSL (constant-time `aes_ct` and `ec_prime_i31`, already in the Open Runtime for Violet Shield's signatures). |
| [gatt.rs](gatt.rs) | The phone's attribute server (GAP, GATT and the apps' services) and the client procedures. |
| [hid.rs](hid.rs) | Report maps, reports, keyboards' keys and text (US layout), mice. |
| [text.rs](text.rs) | Hex, decimal and addresses for the lines. |
| [edr.rs](edr.rs) | BR/EDR inquiry, connection, pairing, saved headphones and output selection. |
| [classic/](classic/mod.rs) | L2CAP signalling, AVDTP, SBC and AVRCP. |

## Where it runs

On AArch64 (the default build, and the handset) in a process of its own, the **Bluetooth service**, component 23:

| File | What it holds |
| --- | --- |
| [process.rs](process.rs) | The service's loop: one endpoint only the Open Runtime holds, the HCI pages, its heap, its own random generator (timer jitter, [entropy.rs](../../runtime/open/entropy.rs)), and its restart after a fault. |
| [seed.rs](seed.rs) | The generator's seed: gathered at the services' priority (100), never at 150, where a yield reaches none of the services on core 0 and holds them all off it. It is gathered in parts, only after a request has been answered, never inside one. A part lasts at most 200 ms and starts at most every 5 s. The handset kernel is not MCS, so at 100 each yield can cost a 10 ms timeslice when a thread there never blocks, and one whole gather could take minutes. Each part keeps the credit of the parts before it (entropy.rs `gather_part`), so the Open Runtime waits at most one part for its next call. Pure, behind a `Cpu` trait. |
| [server.rs](server.rs) | Its answers: the Open Runtime's forwarded `/dev/violet/hci` and `/dev/violet/bluetooth` calls, the host's pass, the pairing prompt asked of Display, the bond store, HID input, the USB client. Pure, behind a `Board` trait, so the integration tests build it unchanged. |
| [proto.rs](proto.rs) | The requests, shared with the Open Runtime's side. |

The supervisor ([supervisor.c](../../system/supervisor/supervisor.c) `BT`) gives it:

- the two HCI pages Radio serves the controller through ([targets/moto-g-pure/bt.rs](../../targets/moto-g-pure/bt.rs); in QEMU inert until the [test controller](#qemu-stereo-sink) attaches) at 0x09440000. On AArch64 nobody else maps them: the Open Runtime does not;
- the receive side of one endpoint, which only the Open Runtime holds (its slot 19, badge 9), and a 64 KiB window both map (0x09300000 here, 0x091a0000 in the Open Runtime);
- a Display capability of its own, badged 23, for the pairing prompt;
- 960 KiB of private heap at 0x02800000 and a 64 KiB stack, one 1 MiB section (on the handset from a spare 1 MiB untyped, `spare_heap_pages`, as the network bridge's heap);
- read-only at 0x09320000, a page Storage writes the bond store's sealing key into once `/data` is open (below);
- its own thread (slot 12, `BT_SLOT_TCB`), allowed up to priority 150, so it can step down to 100 while it gathers its seed and back ([seed.rs](seed.rs));

and nothing else. It runs at the Open Runtime's priority, since the Open Runtime waits for each answer. In it run [hci.rs](../../runtime/open/hci.rs) (the pages), [hcimux.rs](../../runtime/open/hcimux.rs) (the multiplexer) and [bluetooth.rs](../../runtime/open/bluetooth.rs) (the host's pass over the `Edge` trait), the same files the 32-bit Open Runtime builds into itself.

The Open Runtime's side is [runtime/open/btremote.rs](../../runtime/open/btremote.rs), under hci.rs's and btlink.rs's names (`hci`, `btlink`), so device.rs and syscall.rs call it unchanged. It forwards each call naming the app (its pid) as the owner, and the service refuses a request about a client that owner did not open (EBADF). It keeps a handle of its own for each client (an app's file holds that), each one's readiness for one pass, and the controller's state from the last pass; it ticks the service each pass while a client is open or the service asks for another, and every 250 ms otherwise. A tick's answer brings:

- the service's log lines, which the Open Runtime logs (so `build/moto-package open-log` shows `bluetooth: ...` and `bt-usb: ...` as before);
- a HID keyboard's or mouse's events, for the app in front; the Open Runtime drops them while system UI covers the screen, as before;
- the bond store's comings and goings (below).

The same IPC window carries [Audio's stereo mix](../audio/README.md#bluetooth-playback), the number of frames accepted, the selected route, volume updates and headset controls.

**The pairing prompt** is the service's. It asks Display on its own capability; Display shows it only while the phone is unlocked, the screen is on, the passcode pad is down and an app is in front (the Open Runtime's SYNC says which pid), makes it wait while a consent prompt is up, takes it down if that app leaves the front, the phone locks or the screen goes off, and hands the user's answer to the service alone ([system/compositor](../../system/compositor/README.md), `pair_by`). Display built for AArch64 refuses a pairing prompt from the Open Runtime, and the Open Runtime cannot withdraw the service's.

**The bond store** goes through the Open Runtime to the file bridge ([services/files](../files/README.md), component 29), which holds `/data` on AArch64: the service asks for it once `/data` is open (STORE_GIVE, taken once per start) and hands every change back (STORE_TAKE), and btremote.rs's `Bonds` reads and writes `/data/.bluetooth-sealed` there. A bridge failure other than "no such file" is not taken for an empty store (the service asks again), and a store that could not be written is written again on later passes. The store leaves the service only sealed ([server.rs](server.rs) `seal`, the Sentinel's [seal.rs](../../system/sentinel/seal.rs): encrypt-then-MAC from HMAC-SHA-256) under a key Storage derives from the device root key, HMAC(root, "violet bluetooth seal v1") ([mount.rs](../storage/mount.rs) `derived`), and writes into a page only Storage and this service map, once `/data` is open (storage.rs `publish_bluetooth_key`). On the handset that root key is the one Storage keeps on the eMMC, on QEMU the provisioning blob's: neither is in any package or reachable by the Open Runtime. So the Open Runtime reads no link key or IRK, and the service loads no store it did not seal: a store planted in the file (plain text, or sealed under another key) or damaged is not loaded (`bluetooth: the bond store was not sealed by this phone's Bluetooth service, or is older than one it has seen: no bonds loaded`) and the host starts with no bonds. Each store carries a generation; one older than a store the service sealed or took since boot is refused too, so after a fault neither the Open Runtime nor the file bridge can hand back a store that still had a bond the user has since forgotten. Across a reboot they can, and either can delete or withhold the store (losing the bonds): the generation is not kept anywhere they cannot write. Neither can read or forge it. The in-runtime host's `/data/.bluetooth` (AArch32, and older images) is never loaded here, so bonds made under such an image are paired again.

**A fault** in the service (a panic is `udf`) restarts it alone, under the network bridge's limits ([open_recover.h](../../system/supervisor/open_recover.h): three in a row, eight per boot; `bt_warm_restart`). The service answers the request it was serving with `EIO`, starts its heap (the host and the multiplexer) afresh, resets the controller at once (hci.rs `restart`: an HCI Reset into the command ring and the power request dropped, so nothing the old multiplexer started, links, scanning or advertising, goes on with no owner; no new multiplexer opens until the reset is answered or a second has passed), takes down a pairing prompt the old start had up on Display, and asks for the bond store again. The Open Runtime logs `bluetooth: the Bluetooth service faulted and was started again (N since boot)`, and every Bluetooth file an app had open reads end of file; the app opens it again. Past the limits a fault is handled as any component's.

On AArch32 the 32-bit Open Runtime keeps the multiplexer and the host itself (mod.rs selects btremote.rs on AArch64 only), maps the HCI pages and asks Display for the pairing prompt over its own capability: the 32-bit handset catalog has under 1 KiB free and no room for package 23. The supervisor refuses an AArch64 catalog with an Open Runtime and no Bluetooth service.

On the handset the service adds 123 KB to the catalog (8 KB of it for sealing the bond store) and the Open Runtime loses 86 KB: 1,465,916 of 1,507,328 bytes (November 29, 2026).

The host holds the multiplexer's place only while something needs it: an open `/dev/violet/bluetooth`, a link or pending headphone connection, a scheduled retry, or a bonded keyboard or mouse to wait for. On the Moto G Pure, Radio powers the connectivity chip while Wi-Fi is joined or Phone Internet is hosted.

## LE pairing and bonds

- **LE Secure Connections only.** A peer that offers only legacy pairing (whose keys a passive listener can recover) is refused with Authentication Requirements (0x03), and so are keys shorter than 128 bits, a peer in the specification's debug mode, a public key that is not on P-256 (BearSSL refuses it: the invalid-curve attack) and our own public key sent back.
- The phone is DisplayYesNo with MITM: **numeric comparison** with phones and computers, **passkey entry** with keyboards (the phone shows six digits, the keyboard types them), **Just Works** with devices that have no display or keys.
- **Every pairing is confirmed on the trusted UI.** Display draws the prompt (PAIR WITH, the device's name, the six digits, CANCEL and PAIR) over the app in front, owns its touches and hands back only the answer ([system/compositor](../../system/compositor/README.md), `CAP_PAIR`), to the Bluetooth service that asked (AArch64; the Open Runtime on AArch32). No app sees the digits or can answer. Just Works is confirmed too, so an app cannot pair a device silently. A pairing while the phone is locked, asleep, with the passcode pad up or with no app on screen is refused at once; while a consent prompt is up it waits (at most until SMP's 30 s timeout) and is shown after that prompt is answered; if the app in front leaves while the prompt is up, the prompt goes and the pairing fails. A pairing that times out, or whose connection never holds, ends with `pair-failed` to whoever asked.
- **A pairing never takes over another bond.** A device that is bonded already (by its address, an address its IRK resolves, or the identity address it sends during key distribution) is paired again only from Settings, and never more weakly (Just Works over numeric comparison or a passkey). Anything else is refused with Key Rejected (0x0e) before the user is asked, or, when only the identity it sends gives it away, after: then no bond is written and the link is dropped. A new key never inherits the old bond's HID mark; Settings' discovery sets it again. So a device that lost its keys for the phone is forgotten in Settings first, then paired again.
- **Bonds** (the identity address, the LTK, the peer's IRK, whether a MITM was excluded, whether it is a HID device, the name) are kept in `/data/.bluetooth-sealed` (AArch32: `/data/.bluetooth`), a runtime dot file: no app can open, list or rename it, and Storage keeps `/data` encrypted at rest. The host keeps them in the Bluetooth service's memory; the file reaches the disk through the Open Runtime and the file bridge, sealed (above). The phone's own IRK is there too. Nothing is read or written until `/data` is open, so a store is never written over unread.
- **No pairing before the seed.** Until the service's generator is seeded, it refuses random bytes. The host then starts no pairing: Settings hears `pair-failed ADDR 08` (unspecified), a peer that asked is refused with the same reason, and a link made only to pair is dropped. The phone's IRK is made only from the generator, and only when 80 bytes are in hand: 16 for the key and 64 for the pairing. A pairing whose bytes run out partway is aborted, and nothing made from stand-in bytes is sent. Before this, the host used zeros: it saved an all-zero IRK and tried key pairs and nonces of zeros.
- **This side's address** is the controller's public address (on this handset the unprogrammed `00:00:46:76:63:01`, the same on every unit), and it is the identity the phone hands out when it bonds. Bitchat's random address is its own.

## HID over GATT

A device paired from Settings that serves the HID service (0x1812) becomes the system's (an app's own `secure` never makes one): the host reads its report map and Report References, subscribes to its input reports and, after a restart or when it comes back into range, connects to it by itself (it scans while a bonded HID device is away, and resolves a resolvable private address with the bond's IRK).

- **Reports count only over an encrypted link.** An unencrypted peer cannot type.
- **No app reaches a keyboard or mouse.** An app's `connect` to a bonded HID device is refused (`error not allowed`), and a connection of an app's that reaches one anyway (a resolvable address) is handed to HID. When a bonded HID device that is away advertises again while an app's connection attempt is pending, the app's attempt is cancelled (`error connect busy ADDR`) and for 2 s apps' new attempts wait (`error busy`), so the keyboard reconnects first. On any link, an app's discovery never lists the HID service, its characteristics or descriptors, and the app may not read, write or subscribe to them; an ordinary app's `read`, `write`, `send` and `subscribe` take only handles inside a service its own `discover` found (so a report cannot be reached by guessing its handle), and it hears notifications only from those.
- **Keys go to the app in front**, as `/dev/violet/events`: KEY_DOWN and KEY_UP with code `0x100 | usage` (keyboard page) or `0x1000 | usage` (consumer page), EVENT_TEXT (8) with the character typed, EVENT_POINTER (9) for mice.
- **A Bluetooth keyboard never types on the lock screen, the passcode pad or a prompt.** While system UI covers the screen (or the open apps are not in front) its keys go to no one and are not queued. The passcode is typed on the glass only. This is deliberate: a keyboard that paired once could otherwise try passcodes at the rate it types, and a spoofed keyboard (after a bond leaked) could unlock the phone. Display's own keyboard and pad remain the only way to unlock.
- The shared on-screen keyboard's text fields take a Bluetooth keyboard too (`violet::keyboard::from_event`: characters, Backspace, Enter): Settings' Wi-Fi password and bitchat's message box.

## `/dev/violet/bluetooth`

Each write is one or more lines; each read returns one line. An app needs the `bluetooth` capability: the boot image's apps by their manifest, an app Violet Agent installed after the user says yes on the trusted UI's prompt (USE BLUETOOTH). Raw HCI (`/dev/violet/hci`, capability `hci`) is now for the image's apps only: bitchat keeps it.

Commands:

| Line | Does |
| --- | --- |
| `status` | `status STATE ADDR links=N bonds=N`. STATE is `ready`, `starting` or `down`. The bond count includes saved headphones. |
| `scan on`, `scan off` | `scanning on` or `scanning off`, then while scanning `adv ADDR RSSI KIND HEX` for every advertising report (KIND 0 connectable, 4 scan response; HEX the AD structures) |
| `connect ADDR`, `cancel` | `connected LINK ADDR central`, or `error connect ADDR` (`error connect timeout ADDR` after 15 s, `error connect busy ADDR` when a bonded keyboard comes back first); a connection the controller fails to establish (0x3e, common on this handset) is tried twice more; a bonded keyboard or mouse: `error not allowed` |
| `disconnect LINK` | `disconnected LINK REASON` |
| `discover LINK` | `service LINK START END UUID`, `char LINK VALUE PROPS UUID`, `desc LINK HANDLE UUID`, `discovered LINK` |
| `read LINK HANDLE` | `value LINK HANDLE HEX` (long values with Read Blob, up to 512 bytes); for an ordinary app, after `discover` and inside a service it found (else `error not allowed: ...`) |
| `write LINK HANDLE HEX`, `send LINK HANDLE HEX` | with response (`written LINK HANDLE`) or without |
| `subscribe LINK HANDLE notify\|indicate\|off` | after `discover`; then `notified LINK HANDLE HEX`, `indicated ...` |
| `secure LINK` | encrypt with the bond's key, or pair (the trusted UI asks): `encrypted LINK 1`, `paired ADDR` or `pair-failed ADDR REASON`. Bonds are the phone's, not one app's: an app's link to any bonded device that is not HID is encrypted with the bond's key (on a central link, at once), as on Android. |
| `service UUID`, `char UUID [r][w][n][N][i] [encrypted]`, `set HANDLE HEX` | the app's GATT service on the phone (removed when the app closes the device); peers' writes come as `write LINK HANDLE HEX`, subscriptions as `subscribed LINK HANDLE BITS` |
| `notify LINK HANDLE HEX`, `indicate ...` | to a peer that subscribed |
| `advertise [NAME] [UUID]`, `advertise off` | connectable advertising; a central's link is the app's |

Only for an app with the system capability (Settings): `bonds` (LE only, `bond ADDR hid|device authenticated|unauthenticated NAMEHEX` lines, then `bonds N`), `pair ADDR`, `forget ADDR`, `features` (the controller's LMP features and whether it does BR/EDR), `inquiry` (a BR/EDR inquiry: `inquiry ADDR CLASS`, `inquiry done N`), `trace on|off` (LE L2CAP and selected HCI events, omitting Classic link keys and confirmations and redacting SMP key distribution).

Places: 8 clients at once, at most 2 per app, and ordinary apps leave the last 2 for the system's clients (Settings, the USB client), so one app cannot keep Settings out. A place that closes keeps nothing for whoever opens it next: a pairing it asked for goes on without it (a keyboard paired from Settings still becomes the system's), a connection attempt it had pending is cancelled.

An app sees only its own links. Another app's link, a HID device's and Settings' pairing links are not visible to it.

Over USB (the developer's cable only, and never while the phone is locked: sysui.rs refuses `bt` then): `build/moto-package "open-run=@sys bt LINE"` gives the host a line from a system client of its own; what it hears is logged as `bt-usb: ...` (`build/moto-package open-log`), advertisers once each. `then LINE` and `after LINE` queue a line for the next link that holds (its MTU exchange answered) or finishes discovery, with `$` for its number: the cable is slower than a peer that drops an idle link. `close` ends that client.

## Bluetooth headphones on AArch64

Open **Settings › Bluetooth**, scan and choose a headset. Display asks for confirmation even for Just Works. After pairing, switch between the headphones and this phone via **Audio output** or Music's output pill. The local route follows the jack. Switching manually keeps playback going. If the selected link drops, [Audio and the Open Runtime](../audio/README.md#bluetooth-playback) interrupt private playback before reopening local output. Reconnection leaves playback paused.

The following `/dev/violet/bluetooth` commands are for system clients (Settings and the developer USB client). `ADDR` is a public address such as `02:02:03:04:05:06/p`. `NAMEHEX` is hex-encoded UTF-8.

| Command | Reply or effect |
| --- | --- |
| `audio status` | `audio bond ADDR NAMEHEX` per saved headset, then any current link and scan state or `audio unavailable REASON` (`controller`, `ssp` or `buffers`). |
| `audio scan`, `audio stop` | `audio scanning on` after inquiry is accepted, `audio found ADDR NAMEHEX` for Audio/Video or Rendering devices, then `audio scanning off`. LE scans run independently. Devices without an extended inquiry name show their address. |
| `audio connect ADDR` | `audio connecting ADDR`. A new bond adds `audio paired ADDR` and `audio bond ADDR NAMEHEX`. Only an acknowledged AVDTP Start yields `audio connected ADDR` followed by `audio active ADDR` when selected. A remote suspension returns to connected. Failures give `audio failed ADDR REASON`. |
| `audio select speaker`, `audio select headphones` | `audio speaker ADDR` keeps the link open. Reselecting the headset resumes the stream if needed. `GET VOLUME` reports `AUDIO_BLUETOOTH` when Audio has switched. |
| `audio disconnect`, `audio forget ADDR` | `audio disconnected ADDR` on link removal. Forget also removes the Classic bond (`audio forgot ADDR`), leaving LE bonds intact. |

[edr.rs](edr.rs) opens one outgoing ACL link. The controller performs Secure Simple Pairing (Just Works or numeric comparison). A new link key enters the sealed store only after user confirmation, authentication and encryption. Up to 16 headsets are stored separately from 16 LE bonds. Forget and pair again if the peer lost its key. The host tries the preferred headset on startup and retries after unexpected loss with delays of 2, 5 and 15 seconds. Choosing local output or disconnecting clears that preference.

[hcimux.rs](../../runtime/open/hcimux.rs) routes ACL packets by handle and owner, using shared or separate controller credits. [source.rs](classic/source.rs) opens AVDTP directly on PSM `0x19` and sends RTP with stereo or joint stereo SBC at 48 or 44.1 kHz (16 blocks, 8 subbands, loudness, bitpool up to 53). [sbc.rs](classic/sbc.rs) uses a computed Kaiser-windowed sinc filter. [check_sbc.sh](classic/check_sbc.sh) checks decoding independently with FFmpeg. [AVRCP](classic/avrcp.rs) over AVCTP on PSM `0x17` handles play, pause, next, previous, volume steps and optional absolute volume with notifications.

The headset path does not support SDP discovery, incoming pairing, legacy PIN, AAC, LE Audio, a headset microphone or SCO. [RFCOMM](classic/rfcomm.rs) and [HFP](classic/hfp.rs) remain host tests only. AArch32 supports LE only.

- **Moto G Pure (ellis)** uses [Radio's H4 rings](../../targets/moto-g-pure/bt.rs) and [STP channel 0](../../targets/moto-g-pure/wmt.rs). H4 packets are limited to 1,028 bytes including the header. The XT2163DL reported dual-mode support and completed inquiry. Headphone pairing, sustained media throughput and sound over the air remain unverified.
- **Moto G Play 2024 (fogona)** [reserves the HCI pages](../../targets/moto-g-play-2024/fogona_supervisor.h) at `0xc4040000` and `0xc4041000`. No Bluetooth transport populates them, so [hci.rs](../../runtime/open/hci.rs) never sees a ready controller.

## QEMU stereo sink

[headset.py](../../tools/emulator/headset.py) emulates a controller and **Studio Headphones** through QEMU's two HCI pages. It uses a synthetic link key and captures raw SBC without accessing the Mac's radio. Use a running Violet Agent **test** profile and set `SUPPORT` to that profile's support directory. Build and apply the full image from the checkout root. An initfs update alone leaves the old services running.

```sh
out=build/sel4/qemu-aarch64
python3 tools/violet_emu.py build-os
python3 tools/violet_emu.py ctl --support-dir "$SUPPORT" os apply \
  --image "$out/qemu64.bin" --plan "$out/qemu64.json" --initfs "$out/initfs.cpio"
python3 tools/violet_emu.py ctl --support-dir "$SUPPORT" os status
python3 tools/violet_emu.py ctl --support-dir "$SUPPORT" status
```

Check that the new image is active and the emulator is running with RAM attached. Set `SESSION` to the **live** session directory name under `$SUPPORT/emulator/sessions`. Use a fresh capture filename each run.

```sh
python3 -u tools/emulator/headset.py "$SUPPORT/emulator/sessions/$SESSION/guest.ram" "$out/headset.sbc"
```

Pair in Settings and play a track in Music. Type `stats` into the fixture to check that packets and SBC frames advance. `gaps` counts RTP sequence or timestamp discontinuities. Try `pause`, `play`, `next`, `previous`, `louder`, `quieter` and `volume 64` (0–127). Use `drop` for a temporary loss, `away` then `nearby` for range changes, `off` or `on` for controller power, and `quit` to detach. Decode the capture with `ffmpeg -v error -f sbc -i "$out/headset.sbc" -f null -`.

## Tests

`make test-unit` runs them, in [tests/integration](../../tests/integration/README.md):

- [scenarios/btservice.rs](../../tests/integration/scenarios/btservice.rs): the shipped server.rs behind the shipped btremote.rs over the fake controller, with the shipped Display asked on the service's badge ([tests/integration/btservice.rs](../../tests/integration/btservice.rs)): the Open Runtime's sources map no HCI page and build no host on AArch64 and the supervisor maps the pages to the service alone (read from the sources); Settings' pairing asked of Display by the service and answered to it alone (a pairing prompt of the Open Runtime's refused, its withdrawal of the service's ignored, no request or line of it answering, a bond store handed in again not taken, no answer reaching it), the bond written through it, sealed (the file holds no address the Open Runtime could read); the bond store: a store of the service's own older generation, the host's plain text with a bond, and a store sealed under another key, each handed in after a fault, load no bond, and the computer holding the old key is not encrypted with it; the sealing key is Storage's (mount.rs `derived` of the root key, none before the volume opens); Display's rules for the service's prompt (refused with the screen off, waiting behind a consent prompt, taken down when the app leaves); raw HCI (a command, a scan hearing the advertiser) and bitchat-style GATT (a served characteristic written, notified, then an encrypted read after a pairing the user confirms) through the forwarded calls, another app's requests refused; a fault: the request failed, the pairing prompt up on Display taken down, the app's files read end of file, the bond read back, a new client working; hci.rs over two pages in memory: after a fault the HCI Reset written at once and the power request dropped, no multiplexer opened until the reset's Command Complete (or a second), an event for no one dropped.
- [scenarios/bluetooth.rs](../../tests/integration/scenarios/bluetooth.rs): AES-CMAC against RFC 4493; P-256 keys and the DHKey, f4, f5, f6, g2, h6 and ah against the Core specification's sample data (v5.4 Vol 3 Part H Appendix D, Vol 2 Part G 7.1.2); a pairing traced against that data (the LTK the phone encrypts with is the specification's); legacy (either role), short keys, debug keys, off-curve keys, our own key sent back, a confirm that does not match, a wrong DHKey check and a no refused; then the shipped host and multiplexer over a fake controller with remote hosts on its air ([tests/integration/bluetooth](../../tests/integration/bluetooth/mod.rs)): scanning, connecting, discovery, reads (long ones too, over 27-byte ACL fragments), writes, notifications, another app shut out of a link; the phone as a GATT server with an encrypted characteristic and a central pairing for it; Settings pairing by numeric comparison (both sides show the same digits), the bond surviving a restart (the reconnection encrypts with the stored key, no prompt) and forgetting; a refused pairing keeps no bond; a keyboard paired by passkey typing "hi!", reconnecting by itself after going out of range and after a restart; connections that fail to be established tried again; HID report maps (a keyboard, consumer keys and a mouse in one map); the BR/EDR probe; raw HCI only for the image's apps and the `bluetooth` capability asked of an installed app; the bond store hidden from apps; the pairing prompt through the shipped Display and trusted_ui.rs's gate (`prompt_gate`, from Display's state word: shown over the app in front, answered by Display's button, waiting behind a consent prompt, refused with the screen off, the passcode pad up or the phone locked, withdrawn when the app leaves); no Bluetooth keyboard input under the lock screen, the pad or a prompt; an app refused a bonded keyboard's link, its connection giving way to the keyboard's return, the HID service hidden from an app's discovery and its handles refused, an app's own pairing of a keyboard not making it the system's; a pairing that would replace a bond from outside Settings, or more weakly, refused before the prompt; SMP's timeout and a pairing whose connection never holds reported to Settings; a closed client's place inheriting nothing, places per app; the trace logging no keys.
- [scenarios/headset.rs](../../tests/integration/scenarios/headset.rs) exercises controller failure, confirmation, key handling, reconnect, LE coexistence, fragmented ACL and malformed L2CAP negotiation. [scenarios/classic.rs](../../tests/integration/scenarios/classic.rs) covers the profiles and codecs. [hci_host.rs](../../runtime/open/tests/hci_host.rs) checks ACL ownership and credits.

## What was checked on the handset

Before November 29, 2026 the host ran in the Open Runtime; the records below are of that build (the trusted UI's lines were `trusted ui: pairing prompt` and `trusted ui: pairing confirmed` then; the service logs `bluetooth: pairing prompt on the trusted UI` and `bluetooth: pairing confirmed on the trusted UI`). The Bluetooth service on the phone: see the end of this section.

On the XT2163DL, AArch64 image, November 28, 2026, with this Mac as the peer (`make bitchat-peer`, `build/BitchatPeer.app --gatt` and `--central`). The first session's logs are build/olog.txt, paired-log.txt, central.log, peer.log and bitchat.log; the session after the review's fixes (the image from those fixes, 19:55 to 20:01) kept build/review-ready-olog.txt, review-central-olog.txt, review-gatt.log and review-bitchat-peer.log (build/ is not committed: the logs hold the room's advertisers).

- The host starts and reads its bond back from `/data/.bluetooth` after a new flash: `bluetooth: host ready 00:00:46:76:63:01/p acl=251 br/edr=supported bonds=1`, `bt-usb: bond d0:11:e5:29:c5:17/p device authenticated` (review-ready-olog.txt).
- Scanning hears the room's advertisers (olog.txt).
- As central, with the Mac's GATT server (review-central-olog.txt, review-gatt.log): the first attempt ended with a supervision timeout (0x08), the next held; the link encrypted with the stored bond's key with no prompt (`bt-usb: encrypted 512 1`), MTU 247, discovery found the Mac's services, the host read "hello violet" (`value 512 27 68656c6c6f2076696f6c6574`), subscribed, got "notify from mac" (`notified 512 27 ...`), wrote (the Mac printed `write 6869`) and read the Mac's encrypted characteristic (`value 512 31 736563726574206f6b`, "secret ok").
- As peripheral (paired-log.txt): the Mac connected to a service the USB client served, read its encrypted characteristic, macOS started LE Secure Connections pairing, the trusted UI showed the prompt (`trusted ui: pairing prompt`), the user confirmed on both screens (`trusted ui: pairing confirmed`), the link encrypted, the keys were exchanged (`bluetooth: paired d0:11:e5:29:c5:17/p`) and the Mac read, subscribed and wrote. After a restart the Mac reconnected and read the encrypted value with no prompt (central.log: `value 6261636b error nil`).
- Bitchat (raw HCI) still chats with the Mac peer, after the fixes too (review-bitchat-peer.log: `PASS: verified announce from the phone, posted`; the phone logged `bitchat: <macpeer> hello from the Mac`).
- The controller says it does BR/EDR (`bt-usb: features bf3e8dfedbff5b87 br/edr=supported`). A BR/EDR inquiry runs; the one after the fixes found no device (`BR/EDR inquiry done, 0 devices`). The first session's inquiry that found one device, and its `host ready ... bonds=0`, were seen in the terminal only.

**The Bluetooth service on the phone** (XT2163DL, AArch64 image of this change, November 29, 2026, 02:08). It booted from slot B in about 12 s, and the Open Runtime logged `bluetooth: the Bluetooth service (component 23) answers (controller off); it holds the HCI pages, the host and the bonds, this process maps none of them` beside the network bridge's line, then Home showed. Wi-Fi had not joined by itself yet, so the controller was off. About a minute later `build/moto-package join-wifi` timed out on its USB request (0x6c, which the supervisor answers at once), and from then on USB Diagnostics stayed enumerated but answered nothing; `moto-flash` of the known-good image could not reach fastboot, and the phone had not recovered 20 minutes later. Why is not known: nothing was readable over USB after it. So the service with the controller on (the host's start, a scan, the Mac peer, a pairing) is not checked on the phone, and whether this image hangs when Wi-Fi joins is the first thing to find out. At 02:58 it was still enumerated and still answered nothing (`No VioletOS diagnostic device responded.`), so the image with the sealed bond store and the reset after a fault (later the same day) has not run on the phone at all.

Not checked on the handset: a BLE keyboard or mouse (none here we own; HID and the rules that keep apps from one are host-tested), the phone pairing *as central* with the Mac (macOS answers a central's Pairing Request with Pairing Failed 0x08, unspecified: paired-log.txt ends `pair-failed d0:11:e5:29:c5:17/p 08`), the USB `bt` command refused while locked (the phone was not locked; sysui.rs's rule is host-tested), Settings › Bluetooth driven by touch (it is drawn and host-tested; the USB bench taps did not open it), A2DP and HFP (above).

## Limits

- No LE privacy for this side (no resolvable private address of its own), no LE Data Length or PHY updates asked for, no LE credit-based channels (refused), no Signed Write, no GATT caching or Service Changed indications when apps add or remove services.
- LE allows one connection attempt at a time, legacy advertising and scanning only (the multiplexer's rules: one advertiser).
- On AArch64 a compromised Open Runtime cannot pair without the user, spoof a pairing prompt or answer one: the Bluetooth service asks Display and Display answers it. It cannot read the bond store or plant a bond in it (it is sealed with Storage's key). It can still refuse to forward an app's calls, claim an app is a system one (Settings' `pair`, `forget`, `bonds`; raw HCI's every command), keep a pairing prompt from showing (by what it tells Display is in front), delete or withhold the bond store (the bonds are then gone), and, at the next boot, hand back an older store this phone sealed (one with a bond the user has forgotten since). The 32-bit Open Runtime still runs the host, so there a compromised Open Runtime holds everything.
