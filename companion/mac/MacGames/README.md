These three self-contained games are the original HTML files from Leander Lorenzo's
[Violet Apps release](https://github.com/Leanderlorenzo/Violet-Apps/releases/tag/v2026.12.20).
The accompanying checksums come from that release. Run `shasum -a 256 -c SHA256SUMS.txt` here
to verify the assets. Third-party credits are embedded in the games and in Notices.

The Games page offers these titles in a local WebKit window on macOS only.
A matching installable release from the same creator takes priority.
The web versions do not enter the VioletOS installation or Mod flows.

The 1.4.9 candidate prefers the published native driving preview for MAD MAX.
Dead West ships the [v1.2.1 offline fallback](https://github.com/Leanderlorenzo/Dead-West-Violet-OS/releases/tag/v1.2.1). Catalog releases take precedence for both games. Roadkill includes a standalone QuickJS
build without audio. Both ELF files are signed bundle resources, independent of
the HTML files. Their checksums are appended after the original HTML hashes.
Mulholland Drive retains its original Mac edition until the native port is ready.

## Updating a catalog title

Publish a stable GitHub release in the public repository assigned to that package
in `VioletAgent/catalog-selection.json`. Keep its `violetos` topic. Use
`<package>-aarch64.elf` (up to 32 MiB) or, for Python apps,
`<package>-violet.py` (up to 8 MiB). A source commit or a VBDL-only release
does not update the Mac catalog. Prefer a new tag. Replacing an asset on the
current release also works when the catalog reports a new asset ID or modification time.

Violet checks the hosted catalog while Apps or Games is open, at most once a
minute. Allow for the server's own refresh. The most recently published compatible
release wins. MAD MAX and Roadkill can publish separate native files on the same
Violet-Apps release. The streaming-only releases of Synth, Scanner and Mulholland
Drive are excluded. Publish a standalone build before listing a new version.

Get installs the selected file. Update offers to replace the original package in
Preview or open the installed copy. Older installs without a receipt get the
same choice once until updated. Successful installs store the release metadata
in the Preview profile. Keep save formats compatible across releases. Built-in
system apps, screenshots and private Mod build recipes have separate lifecycles.
