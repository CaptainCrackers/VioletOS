# Local Time Machine

Open Settings → Time Machine. Set a device passcode first, then unlock with the system keypad. Save a checkpoint before changing Notes. Return and unlock again, then drag the ruler or use its arrows. Select Notes and a row for a single change, review all Notes, or review the full checkpoint. Read the changes, continue, and confirm. The selected recovery point after a restore holds the prior state. Review and restore it to undo. A second restore replaces that point.

## Coverage

- Notes participates with its versioned two-slot store. Item restore merges by stable ID. A note created since the checkpoint can be removed, an edited note reverted, or a deleted one recovered. A whole Notes restore also restores ordering and edit dates.
- Full restore covers Notes, Home layout and six preferences for appearance, feedback and time. Incompatible layouts, note formats and differences in the participating installed program set can block full restore. No app is installed or removed by full restore.
- Small installed programs share a 64 KiB allowance after reserving space for Notes, Home, preferences and the record seal. Eligible programs include raw executables and the companion’s one-file VBDL1 format with one code chunk. Zero padding is verified and omitted. The installer receives the exact reconstructed bytes. Program restore is a separate operation using the app installer. It requires an installed, closed app, matching manifest and executable kind, compatible architecture and loader, and reset permission decisions. The preview compares program hashes. The app's data stays in place. Built-in apps, multi-file bundles, OS packages, compressed installers and other apps' private data do not participate.
- The system takes local checkpoints on request. Six dated records rotate oldest first. A separate recovery slot is reserved. Each sealed record is limited to 192 KiB. Temporary writes and filesystem metadata need additional space. Oversize records and failed saves report errors.

## Boundaries and recovery

The runtime selects the paths and preference keys. No volume images, credentials, signing material, boot metadata or permission databases are imported. Records are stored under encrypted VioletFS data and their digests authenticated through Sentinel. The trusted Settings process can read previews only after an owner check. Its temporary transfer file is private. Losing foreground or locking revokes access. Both current state and checkpoint digests must still match on confirmation.

A restore first persists the recovery point. For Notes, Home and preferences, a sealed intent names its sequence and the affected participants. The runtime synchronizes the intent before applying changes and removes it after synchronization. An outstanding intent is rolled back before normal launch. An unrecoverable intent fails closed. For program-only changes, the existing installer owns the copy-on-write commit.

See tests/integration/scenarios/history.rs for isolated volume, reboot, corruption, interrupted-write and space tests, and the Settings history tests for preview, gesture and confirmation coverage.
