# Locking the Moto G Play's bootloader to its owner's key

The offline per-slot AVB metadata generator is implemented; the locked boot and OTA path is still a plan. No VioletOS tool locks a phone. Do not lock one by hand: today's VioletOS would not start on a locked phone, and a locked phone that does not start may not be recoverable.

## What it would add

An unlocked bootloader starts whatever is written to the boot partition, so anyone with the phone and a cable can replace the system. Locked to the owner's key, it starts only a system the owner's key vouches for. The owner keeps changing the system over the air, from the paired Mac ([Developing on your Violet](developing-on-your-violet.md)); a cable alone no longer can.

It does not protect a phone that is on and unlocked, and it does not check Motorola's own stages, which keep Motorola's keys.

## What is known

Read on one RETUS XT2413-2, bootloader `MBM-3.0-fogona-8a6797a117f-250618`.

| Fact | Source |
|---|---|
| The bootloader's code names an owner key partition, `avb_custom_key`, with its own messages for writing, reading and erasing it. It checks both the vbmeta key and a chained partition's key against it, and has a "yellow" state beside "orange" (unlocked) | Strings in the installed `abl`. They show the code is there, not that it works |
| `fastboot getvar securestate` says `flashing_unlocked`; `flashing lock` exists | The phone; strings |
| `flashing get_unlock_ability` gives no number, only a pointer to Motorola's unlock web page | The phone |
| Unlocking checks "OEM unlocking", an Android setting | Strings. VioletOS has no such setting and does not know its value |
| Motorola's `vbmeta` is RSA-2048, rollback index 16 at location 0, and covers `boot`, `init_boot`, `vendor_boot`, `dtbo` and `recovery` by hash, with `vbmeta_system` chained at location 2 (index 13) | `vbmeta_a`, parsed |
| The `vbmeta_a` on that phone carries flags 3 (checks off), so it no longer matches Motorola's signature | The same. It would fail on a locked phone |

Not known: whether an enrolled owner key is honoured when locked, which partitions must verify, the rollback indexes stored in the phone, whether locking erases anything, and whether the phone can be unlocked again without Android.

## What has to be built first

1. **A `vbmeta` per slot.** [tools/fogona_slot_vbmeta.py](../tools/fogona_slot_vbmeta.py) prepares and checks owner-signed metadata offline for the exact authenticated `boot`, `init_boot`, `vendor_boot`, `dtbo` and `recovery` payload prefixes and a pinned `vbmeta_system` chain at rollback location 2. It refuses incomplete slots, wrong keys and low rollback indices. Actual bootloader acceptance and full child content verification remain required.
2. **Storage writes it.** An update replaces `boot_<target>` but only checks that `vbmeta_<target>` starts with `AVB0`. The new `vbmeta` has to be written and read back with the slot marked unbootable, before the switch, as `boot` already is.
3. **Two kinds of system, one key.** The bootloader holds one owner key.
   - A system from the owner's Mac comes with a `vbmeta` the Mac signed for it.
   - For official updates the Mac signs one `vbmeta` when the phone is locked. It chains `boot` to the VioletOS release key, so a release needs no Mac. The phone keeps a copy for returning to official VioletOS.
   - A chained `boot` needs a signed footer in the partition's last 64 bytes, where the update manifest is now. The manifest has to move.
4. **Somewhere to keep the key.** It is an RSA key, which the Mac's Secure Enclave cannot hold, so it lives in the Keychain, with a recovery copy the owner writes down or prints. Losing it means no more systems of their own; official ones keep working.
5. **A reset that needs no cable.** `violet-moto reset` starts an image from RAM, which a locked phone should refuse.
6. **An honest status line.** The loader is given `androidboot.verifiedbootstate`. Settings can show it, as what the bootloader said, not as proof.

## Trying it

On a phone that can be lost, in this order. Stop at the first answer that differs from the one expected.

1. Back up every small partition of both slots, and note the bootloader's answers.
2. Find out whether the phone can be unlocked again: the "OEM unlocking" value, and Motorola's unlock code for this phone in hand.
3. Write slots A and B, each with its own owner-signed `vbmeta`, rollback index at least 16. Start both, still unlocked.
4. Enrol the owner key. Start again. The state should still be "orange".
5. Lock. Expect "yellow", the key's fingerprint and VioletOS. Note what was erased.
6. Check that a system signed by another key is refused, and that the phone then falls back to the good slot.
7. Install a system from the Mac, then an official update, then go back.
8. Unlock. Note what was erased.

Only when all eight pass, including the last, is a lock worth offering, and then as a choice the owner makes, never as how a phone is sold. Before erasing is known to work, VioletOS should destroy its own storage key around a change of the lock.

The Moto G Pure is a separate question with less evidence: see [Verified boot](verified-boot.md#the-handset).
