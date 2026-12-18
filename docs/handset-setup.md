# Handset setup

Run commands from the repository root. Check the model and firmware before flashing.

## fogona

The supported model is the Moto G Play 2024 **XT2413-2** (board **fogona**, RETUS). The daily image plays Music through the built-in speakers while connected to Wi-Fi. Get the [factory ZIP or cached firmware](../targets/moto-g-play-2024/README.md#factory-zip-and-extracted-firmware) for touch, WLAN, audio DSP and speaker calibration. A dedicated VioletOS install runs VioletOS on both A and B for A/B OTA and combines the 500 MiB `violetdata` UFS logical partition with physical `userdata` to provide 10 GB for installed apps and approximately 45.5 GB for encrypted files on the tested 64 GB model. Optional bring-up dual-boot keeps stock Android on slot A and boots VioletOS from slot B inside `violetdata`. See the [large-storage install procedure](../targets/moto-g-play-2024/README.md#violetos-only-first-install-on-a-64-gb-g-play). See the [build instructions](../targets/moto-g-play-2024/README.md), the [migration procedure for existing files and saved Wi-Fi](../targets/moto-g-play-2024/storage-migration.md), and [Developing on your Violet](developing-on-your-violet.md) (release vs. local dev builds, key pinning, and OTA channels).

### Build and flash with `violet-moto`

**New stock phones start with [guided setup](fogona-factory-and-repair.md#new-dedicated-units).**
After setting the variables in the guide, preview with

```sh
./violet-moto setup --serial "$serial" --firmware "$factory_zip" --release-bundle "$bundle" --out "build/setup-$serial"
```

Keep Android A until the separate conversion checkpoint. Require both stored
boot checks and [update acceptance](fogona-acceptance.md) before handoff.
For a previously used Violet, start with [USB diagnosis](fogona-factory-and-repair.md#existing-phones).
Public OS 18 cannot apply the new checks to its own first upgrade.

### Existing development handsets

Run the CLI from the repository root with Python 3.11 or newer and Android Platform-Tools on your PATH. Prepare the [build dependencies and factory firmware](../targets/moto-g-play-2024/README.md#reproduce-the-image). Install `libusb` and `pkg-config` for the storage preflight. Before writing a boot image, `flash --apply` boots a read-only check of the storage map, UFS selection, slot attributes and firmware headers, then returns to Fastboot. Missing or invalid storage blocks installation. Both legacy and large storage layouts are supported. If you plan to provision a Chariot key, build the USB helper.

```sh
mkdir -p build/sel4/fogona
cc -O2 targets/moto-g-play-2024/fogona_host.c $(pkg-config --cflags --libs libusb-1.0) -o build/sel4/fogona/fogona-host
```

Connect one unlocked XT2413-2 RETUS in bootloader Fastboot. For an already provisioned development handset on A, test the image in RAM and return to Fastboot before applying it.

```sh
./violet-moto flash --apply
```

**The default updates an existing Violet image on active slot A.** To keep Android on A, use `--slot b` on a phone with a working slot B bootloader. Use `./violet-moto trial` to test the image in RAM before installing on B. Run `./violet-moto flash` to preview the operation.

To update VioletOS on an active slot B that Fastboot marks successful, run `./violet-moto flash --apply --slot b`. This updates B in place and leaves slot A and `violetdata` intact.

The CLI builds or reuses one validated `build/sel4/fogona/boot.img` in the ignored `build/` directory. A different Git commit or tracked edit triggers a rebuild. Use `--rebuild` to force a fresh build or `--image PATH` to flash a specific image.

Choose a provisioning mode from the Chariot menu.

| Choice | What it does |
| --- | --- |
| **p** or Return | Paste the station token at a hidden prompt. The CLI creates a test shipment ticket using your Google Cloud login. |
| **g** | Fetch the station token from Google Cloud Secret Manager and create the test shipment ticket automatically. |
| **s** | Skip provisioning or keep the existing Chariot key. |

Use `--paste-token`, `--gcloud`, or `--skip-provision` to select a mode directly. For the test-ticket workflow, sign in with `gcloud auth login` and use an account with access to the Chariot fulfillment signing key in `chariot-500921`. The Google Cloud option also needs access to the station token. Fulfillment stations with a signed ticket can use `--shipment-ticket`.

After the phone reboots, the CLI waits for VioletOS USB and writes the issued key. To provision an already-running phone or retry just the key, run `./violet-moto provision`. A phone that already has a passcode, a paired Mac or a key takes a new one only with [USB access](../targets/moto-g-play-2024/README.md#usb-access) on (Settings › USB access). Once the handset acknowledges it, link the phone in [Settings → Chariot](../companion/mac/README.md#metered-chariot-publishing) on the Mac.

### Reset a Moto G Play for testing

For a clean test install on a dedicated 64 GB XT2413-2 RETUS, start in bootloader Fastboot with slot A active and the 500 MiB `violetdata` partition already set up. Install `libusb` and `pkg-config` for the temporary USB helper. Run `./violet-moto reset` for a read-only storage check. It boots a temporary image from RAM and returns the phone to bootloader Fastboot. The following command **removes access to existing VioletOS data**, initializes fresh storage, and reinstalls on A.

```sh
./violet-moto reset --apply
```

Keep the phone plugged in. The RAM image writes and reads back about 2 MiB of storage metadata, including the [large-volume marker](../targets/moto-g-play-2024/README.md#violetos-only-first-install-on-a-64-gb-g-play). Old payload blocks can remain on disk until reused. A pending Android update or recovery request stops the format before it begins.

After `Quick format verified.`, the phone briefly returns to bootloader Fastboot. The CLI then flashes slot A and reboots. Verify that VioletOS reaches Home. The fresh install starts without the previous apps, Chariot key, or Agent pairing.

If the format was verified and the CLI stopped **before the slot A flash**, leave the phone in bootloader Fastboot. To finish the install using the image from that reset and keep the phone unprovisioned, run:

```sh
./violet-moto flash --apply --image build/sel4/fogona/boot.img --skip-provision
```

## ellis

The supported model is the Moto G Pure **XT2163DL** (board **ellis**) with firmware **S3RHS32.20-42-13-2-3-2**, on either DJN NT36525B panel revision: the loader reads which panel the bootloader lit, and Touch loads the matching firmware. Supply the stock boot image and both panel firmware files. Next to the stock boot image, create a `wifi/` folder with the files listed in the [radio firmware manifest](../targets/moto-g-pure/wifi_firmware.py), copied from the factory vendor image's firmware directory. The build checks each input against its pinned SHA-256 digest.

```sh
export VIOLET_STOCK_BOOT=/path/to/exact-factory/boot.img
export VIOLET_TOUCH_FW=/path/to/djn_nt36525b_a_novatek_ts_fw.bin
make moto
```

**First flash: give VioletOS at least 2 GiB.** Without its own partition, VioletOS keeps `/data` in a 464 KiB volume inside `boot_b` and its installed apps in the 12 MiB after it. So the first install on a handset claims Android's `userdata` partition (23 GiB on the XT2163DL). VioletOS then keeps the first 1 GiB for installed apps and the second 1 GiB for an encrypted `/data`. **This erases Android's data and Android itself**: slot A gets VioletOS too, as a fallback. With USB connected and the phone in Android (adb authorized) or in fastboot:

```sh
services/usb-diagnostics/host/moto-flash --take-userdata build/sel4/moto-aarch64/boot.img
```

`moto-flash` reads `partition-size:userdata` from fastboot and writes nothing if the partition is smaller than 2 GiB plus its 4 KiB header. The first start takes longer, once, while it copies any installed apps over and makes the 1 GiB `/data` volume; later starts answer in about 11 s. Do this before saving anything on the phone. A handset that first ran on the small volume keeps `/data` there even after `userdata` is claimed (moving it is not done), so it only gets the 2 GiB after `--wipe-storage`. On a unit whose slot B has no valid bootloader, use [the slot-A-only steps](../targets/moto-g-pure/README.md#flashing-and-recovering-a-slot-a-only-handset-empty-or-locked-slot-b), which claim `userdata` the same way.

**Updates.** After that, `services/usb-diagnostics/host/moto-flash build/sel4/moto-aarch64/boot.img` (`build/sel4/moto/boot.img` for `make moto32`) reaches fastboot without touching the phone, flashes slot B, keeps the saved data and waits for VioletOS to answer. Leaving Android on slot A (plain `moto-flash` on a phone still running Android) also works, but VioletOS then has only the small volume in `boot_b`. On a handset whose slot B has no valid or unlocked bootloader images (`WARNING: Bootloader images on target slot b are not valid!!`), see [flashing and recovering a slot-A-only handset](../targets/moto-g-pure/README.md#flashing-and-recovering-a-slot-a-only-handset-empty-or-locked-slot-b). The boot image carries the loader, seL4, the first task and its catalog, the Wi-Fi firmware and, in place of Android's ramdisk, the compressed `/apps` image. A 1 MiB storage volume and the catalog banks follow it in the partition.

Useful tools on the Mac:

- `build/moto-debug` prints a status snapshot; `build/moto-package` stages packages, reboots, plays sounds, reads the Open Runtime's log and starts open apps. See [USB Diagnostics](../services/usb-diagnostics/README.md). Apart from the snapshot and a restart these need **Settings › USB access** on the phone; a refusal says so.
- `services/usb-diagnostics/host/moto-wifi-profile` provisions a WPA2 network for the current boot (it asks for the password privately), then `build/moto-package join-wifi` joins it and fetches a UUID over HTTPS.
- `services/usb-diagnostics/host/moto-relay` hosts the Phone Internet network for [Violet Relay](../companion/ios/README.md) on an iPhone.

The [handset README](../targets/moto-g-pure/README.md) records the bring-up and each validation. The [handset bring-up log](../spikes/sel4-ellis/) covers the first trials, and the [original architecture deck](VioletOS-architecture.pdf) the earlier Linux prototype.
