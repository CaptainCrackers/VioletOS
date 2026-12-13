# USB Diagnostics

The Moto supervisor starts [USB Diagnostics](process.rs) as a separate Rust process from package 21. It owns the handset USB controller and exposes read-only snapshots of Radio, Power and startup status. Mac clients use the same connection to stage signed replacements, request a scan or join, read the saved stopwatch value, and request a reboot. Radio owns Wi-Fi, Storage owns the catalog and checkpoint, and the supervisor verifies package signatures and decides which package runs.

The [host clients](host/) run on the Mac. Build them with `make build/moto-debug build/moto-package`. Run `build/moto-debug` for a JSON snapshot and `build/moto-package diagnostics-status` for the running package checksum and trial generation. Images that answer vendor request 0x59 add `word_bits` (32 or 64: which architecture's VioletOS answered), `entry_el` (the level LK entered the AArch64 loader at), `last_fault` (the supervisor's last fault record on AArch64: process, label, four message words) and `boot_disk` (why the AArch64 loader could not open the boot history, when it could not); older images stall the request and the fields are absent. Request 0x5b adds `cores`: each core's PSCI `CPU_ON` answer from the AArch64 loader, whether it reached EL1 (`up`), the step its entry reached and, for a probe image, the exception it took; request 0x5c adds `smp_notes`, all 128 words of the loader's notes on the cores in ten pages ([targets/moto-g-pure](../../targets/moto-g-pure/README.md#smp)).

`build/moto-package display-status` reads Display's status page (vendor request 0x46, 64 bytes per index, a page Display writes and USB Diagnostics maps read-only at 0x09209000): Display's frame budget record (compositions, over budget, last, worst and average time), whether the hardware layer is on (and which layers Display turned off at start because an earlier Display had left them on), the Open Runtime's front surface, the flips at the end of a frame and the end-of-frame interrupts, DISP_OVL0's, SMI larb0's and the M4U's registers as they read now, the M4U, interrupt polarity and larb0 as the bootloader left them, Display's confinement probe ([services/display](../display/README.md)), and, at index 64, the supervisor's record of the M4U on a page Display cannot write (mapped read-only at 0x0920a000): its table, the display ports translated, whether DISP_OVL0 is Display's to write, and the faults since boot. An image without it answers zeros, and the command says the page was not written.

With more than one handset attached, set `VIOLET_USB_PORT` to the USB port of the one to use, for `moto-debug`, `moto-package` and `moto-flash` alike. `VIOLET_USB_PORT=list build/moto-debug` prints the port of each attached VioletOS handset, for example `3-1.2`. Unset, the tools take the only handset; `moto-package` refuses to choose between two. fastboot and adb name no device, so `moto-flash` runs one at a time on a computer (it waits for `/tmp/violet-moto-flash.lock`) and stops if two phones are in fastboot at once.

Run `build/moto-package reboot-bootloader` to restart the handset into fastboot, or `host/moto-flash IMAGE` to flash slot B and wait for VioletOS to return. See [hands-free image flashing](../../targets/moto-g-pure/README.md#hands-free-image-flashing).

## USB access

As on the Moto G Play, a computer on the cable gets most of this only while **Settings › USB access** is on and the phone is unlocked ([gate.rs](gate.rs); the rules are in the [Play's guide](../../targets/moto-g-play-2024/README.md#usb-access)). Diagnostics reads Display's word (status page word 451) before each request and again before it hands over an install, a program or a screenshot. Always open: the counters and fault records, what is installed, keeping a Diagnostics trial (0x6e) and a restart. Waiting for USB access: programs and `@sys` commands, installs, packages, Wi-Fi scans and profiles, the log, the camera, audio, Bluetooth's state and the Wi-Fi name. A screenshot is also refused while the passcode pad or a system question is up.

## Replace Diagnostics over USB

Build a replacement with `make moto-component NAME=usb-diagnostics`. On a handset running a baseline with package 21 and USB access on, run `tools/moto-install-diagnostics build/sel4/moto/packages/usb-diagnostics.vpk`. The package already carries the build's signature; the installer adds a detached signature by this build's developer key, which a developer image requires to start the trial without a tap on the handset (release images have no such path, so there Diagnostics changes only with the boot image), and waits for a status snapshot from the replacement. The supervisor restarts the managed processes for the trial. It commits the catalog only after the Mac confirms the new generation. A candidate fault or a 45-second confirmation timeout restarts the previous catalog. A reboot before confirmation also loads the previous catalog.

Use `build/moto-package diagnostics-recovery` to read the most recent trial failure in this boot.

Run `make test-moto-diagnostics` to exercise a confirmed replacement, a process fault and a missed confirmation. QEMU runs the Moto supervisor. The test signs its edited packages again with the build's developer key, since the supervisor runs nothing else. The confirmation test substitutes a storage acknowledgment and checks the resulting catalog bytes. The timeout test shortens the trial on a disposable copy of the image. USB enumeration, transfer and persistence across a physical reboot require the Moto.

## Physical validation on the XT2163DL

On November 21, 2026, the Mac flashed slot B once with image `2748c642024e`. The factory Diagnostics payload checksum was `26be4ec3`. The following trials used signed package 21 transfers over the running USB connection. The two working packages differed in the USB device release descriptor so the Mac could distinguish them during enumeration.

| Trial | Handset observation |
| --- | --- |
| Confirm a working replacement | The Mac transferred 12,320 bytes. Diagnostics `52406cf1` answered after confirmation, with trial 0, supervisor generation 3 and catalog bank 2. |
| Withhold confirmation | Diagnostics `cf420aa7` answered in trial 4. After the confirmation window expired, `52406cf1` answered in generation 5 and reported `confirmation timeout`. |
| Crash at process entry | Signed candidate `e0414e57` executed an undefined instruction on startup. The Mac reconnected to `52406cf1` in generation 7 and read `Diagnostics fault`. |

After both failures, Runtime and disk reported ready. Radio remained `7427e789` and the committed catalog remained in bank 2. Both recoveries completed without handset input or another flash.
