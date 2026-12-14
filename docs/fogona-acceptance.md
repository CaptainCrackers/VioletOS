# Releasing a dual-slot Moto G Play 2024

Keep each phone with its private station directory until acceptance. Use only
the identified XT2413-2 RETUS and the [pinned ZIP](../targets/moto-g-play-2024/README.md#factory-zip-and-extracted-firmware).
A successful flash, a RAM trial and a single factory readback each leave work pending.

## Collect three readbacks

1. Start with the directory from the guided setup's final factory check
   (called `build/initial` below). Confirm the signed versions, both successful
   marks, saved item, saved Wi-Fi and working SIM. Keep the original signed bundles,
   backups and the known working slot available. If setup was interrupted,
   follow [the factory guide](fogona-factory-and-repair.md) before proceeding.
2. Follow [the update checks](fogona-factory-and-repair.md#update-and-boot-acceptance)
   using a private feed. For each update, record the slot and version actually
   observed after Settings restarts the phone. Check touch with a finger before any
   USB input injection. Confirm the saved item, Wi-Fi reconnect, live Wi-Fi and
   LTE requests and restored Wi-Fi. Check both successful marks in Fastboot,
   restart normally, repeat the checks and return to bootloader Fastboot.
3. Run factory-check after **each** update with the two signed bundles actually
   installed at that point. For example, if setup left B active with version 19
   on each side, update to A with 20 and then back to B with 21. Use actual
   version numbers and paths. If A starts active, reverse the bundle positions.

```sh
umask 077
# After the first Settings update and normal restart
./violet-moto factory-check --serial "$serial" --firmware "$factory_zip" \
  --bundle-a "$v20" --bundle-b "$v19" --out build/first
shasum -a 256 build/first/handoff.json
# Boot normally, complete the reverse update and repeat the checks above
./violet-moto factory-check --serial "$serial" --firmware "$factory_zip" \
  --bundle-a "$v20" --bundle-b "$v21" --out build/second
shasum -a 256 build/second/handoff.json
```

For a phone set up [on the June 2025 build](fogona-factory-and-repair.md#unused-stock-on-the-june-2025-build),
add `--avbtool "$avbtool"` to both commands. Each check then authenticates the phone's own A
again and requires the same firmware on B and in all three readbacks.

Stop on any failure. Keep the proven fallback and the evidence. Never force a
refused activation, clear the successful mark, reset storage or advance a public
feed as a repair. Developer keys and a lab CA belong on an isolated spare only.
A development round trip does not qualify a production unit. If three approved
releases are unavailable, leave the unit pending.

## Check the operator record

Save the following as `build/observations.json`. Fill in the operator, serial,
observed slots, versions and the two handoff.json SHA-256 values. Change a field
to true only when the check passed on both boots for that update.

```json
{
  "serial": "", "operator": "",
  "updates": [
    {
      "slot": "a", "version": 20, "receipt_sha256": "",
      "settings_update": false, "stored_restart": false, "saved_item": false,
      "physical_touch": false, "wifi_reconnect": false, "wifi_request": false,
      "lte_request": false, "wifi_restored": false
    },
    {
      "slot": "b", "version": 21, "receipt_sha256": "",
      "settings_update": false, "stored_restart": false, "saved_item": false,
      "physical_touch": false, "wifi_reconnect": false, "wifi_request": false,
      "lte_request": false, "wifi_restored": false
    }
  ]
}
```

```sh
python3 tools/fogona_accept.py --serial "$serial" --handoff build/initial \
  --first build/first --second build/second --evidence build/observations.json \
  --out build/accepted
```

Keep `accepted.json`, the three complete readback directories, station logs and
observations together. Use a fresh directory for each attempt. The offline tool
checks records from a trusted station. The live factory checks verify signatures
and read back the phone. The operator attests to the Settings actions, restarts,
data, touch and network checks. Local hashes detect accidental mismatches.
Anyone able to rewrite all station records can fabricate evidence. Finally,
return the verified handset to normal boot and confirm Home on the final release.
