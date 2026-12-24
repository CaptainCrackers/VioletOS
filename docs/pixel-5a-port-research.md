# Pixel 5a board research

Discussion for [#394](https://github.com/Immortal-Protocols/VioletOS/issues/394).
This is a bring-up plan. There is no bootable Pixel target here.

## First experiment

Use an unlockable spare **Pixel 5a (barbet)** as a reference for Qualcomm SM7250.
Aim for one repeatable result first. Boot from RAM, enter seL4, start the first
task, observe a timer interrupt and return to stock with the original storage
intact. Keep all storage, modem, camera, wireless and AI devices unassigned for
that experiment. Record the exact variant and firmware build with the result.
The 5a has [ended Google update support](https://support.google.com/pixelphone/answer/4457705).
Treat it as a laboratory device. Current vendor firmware support is a separate
requirement for a phone holding daily-use data.

Google's [per-device board file](https://android.googlesource.com/device/google/barbet/%2B/c940ca8a574dab7f9ff875649968774df3ed688e/barbet/BoardConfig.mk)
names barbet and includes the common redbull configuration. Start with both
sources and compare them with the final device tree from the exact firmware.
The Android build configuration alone cannot establish safe physical addresses.
Cross-check [seL4 platform coverage](https://docs.sel4.systems/Hardware/) against
the Violet kernel revision and the interrupt controller actually exposed at boot.

## How to split the work

| Step | Evidence needed for this board | Reusable work |
| --- | --- | --- |
| Inventory | Device and firmware identifiers, selected DTB and overlays, reserved RAM, firmware carve-outs, boot image layout | Host checks that the memory map excludes every reserved region, with source provenance for each address |
| Kernel | Entry exception level, CPU topology, timer, interrupt controller and shutdown interface | AArch64 boot handoff and a timer test that can also run in QEMU |
| Display | Panel variant, live framebuffer geometry and stride, actual touch controller and interrupt | Framebuffer conversion, orientation and touch replay fixtures |
| Storage | Storage controller, I/O translation and power dependencies, tested recovery | Block-service interface and read-only fixtures before enabling writes |
| Audio and connectivity | Board-specific routes, codecs, clocks, radio firmware and isolation boundaries | Tests for stream continuity, permissions and recovery after a service restart |
| Inference | Available user-space runtime, firmware interfaces, sustained speed, temperature and current draw | Common model loader, CPU baseline and an isolated inference service |

Start with the [board validator](../targets/board/README.md) and the
[Fogona loader](../targets/moto-g-play-2024/loader/loader.c) as references.
The [Fogona supervisor](../targets/moto-g-play-2024/fogona_supervisor.h) shows
which mappings belong to which services. Recheck each one against the Pixel.
Keep unknown addresses explicitly unresolved in the research notes. A buildable
board file should wait for evidence for each memory window and interrupt.
The [QEMU64 board](../targets/board/qemu64.json) can exercise the generic
handoff and application interfaces. Only handset traces can demonstrate that
the Pixel firmware leaves the necessary resources available.

## Daily-use security and local inference

For the eventual daily driver, verify that an owner-signed image can boot
with the bootloader locked, that signed updates enforce a rollback floor and
that user data keys are tied to the expected boot state. Document the handset's
recovery path and firmware update horizon. Google's [verified boot device states](https://source.android.com/docs/security/features/verifiedboot/device-state)
describe the owner-key mechanism. Check the [VioletOS trust requirements](hardware-root-of-trust.md)
on the selected handset before claiming support. An Android port on the same
phone provides evidence for the bootloader, while access to key services
from seL4 still needs a working driver and protocol.

For a flagship comparison, start with a CPU-only 4-bit model with a fixed
context and prompt. Measure time to first token, generated tokens per second,
peak resident memory, energy per answer and the slowest minute during a
15-minute unplugged run. Record speech recognition and synthesis latency
separately. Test in airplane mode with network access denied to the model
service. Repeat the same workload with the GPU and NPU only when their driver
and firmware paths can be isolated. Count accelerator and speech buffers in
the memory budget. Keep personal prompts and recorded audio out of shared
test results.

For a higher-end target, investigate an unlockable Motorola or OnePlus
Snapdragon flagship first. A recent Pixel Pro XL with Tensor requires its own
board and firmware investigation. Include actively cooled gaming phones in the
thermal comparison when available. Check the exact retail variant for owner
keys, authorised OS installation, sustained thermal performance and firmware
support before buying.

## Hand-off for a volunteer with a device

Share the board codename, build fingerprint with personal identifiers removed,
a public source revision for each hardware claim and a pass/fail/unknown
column for each milestone. Keep original handset data, keys and serial numbers
private. The first reviewable contribution is a verified board inventory and a
test of its memory exclusions. Driver work can then proceed one service at a
time with a named hardware tester.
