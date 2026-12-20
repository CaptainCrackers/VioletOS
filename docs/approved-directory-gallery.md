# Approved directory gallery

The Mac catalog carries fourteen approved card/full image pairs. Image 1 is the
card crop; image 2 is the full screen shown on the app detail page. Resource names
include the GitHub owner so existing package-only artwork stays intact.

| Owner | Catalog title | Package |
| --- | --- | --- |
| Leanderlorenzo | Arrakis | arrakis |
| Leanderlorenzo | Synth | synth |
| Leanderlorenzo | MAD MAX | madmax |
| Leanderlorenzo | Dead Air | hurlink |
| nskpaun | Sketch | sketch |
| Leanderlorenzo | Mulholland Drive | mulholland |
| Leanderlorenzo | Scanner | scanner |
| Leanderlorenzo | Sunslip | sunslip |
| Leanderlorenzo | Roadkill | roadkill |
| Leanderlorenzo | Typewriter | typewriter |
| Leanderlorenzo | Night Shift | nightshift |
| Leanderlorenzo | Dead West | highmoon |
| Leanderlorenzo | Out Of Office | outofoffice |
| Leanderlorenzo | Sandwake | sandwake |

Owner-scoped entries require an exact package and case-insensitive owner match.
A matching title from another repository cannot take the selected slot. Entries
without owner metadata retain their existing selection behavior.

Images are copied byte-for-byte from the approved `art-prep/gallery.html` root
`directory-*.jpg` set, including its revised six action images. These are renderer
captures, not evidence that a native release passed qualification. In particular,
Dead Air/Dead West use hurlink/highmoon aliases; the Sketch renderer identifies
itself as Sketch Feed from nskpaun/sketch, and Synth was rendered from the native
port described as Leander's Synth. Publication must compare the actual release
and these identities before exposing it to users.

No release, package or publication qualification was changed. A selection entry
alone never creates a visible card: the hosted catalog must contain a public
violetos repository with a compatible published release. Catalog publication
and native release/runtime qualification remain separate work.

Verification performed:

- The shipped HostedDirectory parser read the live production feed: nine selected
  apps, zero of these fourteen approved titles currently eligible.
- The host test constructs all fourteen future compatible releases plus owner
  collisions, then exercises the normal AppDirectoryStore refresh path. All
  fourteen appear automatically; absent and draft releases remain excluded.
- All 28 copied files match the approved source bytes and decode with NSImage.
- The generated Xcode project lists all 28 files in its Resources build phase.
- The existing package-only Sketch artwork remains unchanged.

No full Mac application build or GUI session was run for this change.
