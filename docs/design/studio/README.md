# Studio: the design of VioletOS on the phone

Studio is the design system the OS moved to on 8 December 2026: white ground, grey tiles (#f0f0f0, radius 23), one black key,
Inter, the rough marker pictures that draw themselves once and then live, gaps of 4, Home padding 12. Every built-in
application, the system's own screens and the gestures are ported from the Faceplate design reference screen for screen.

| File | What it is |
| --- | --- |
| `studio.md` | the rules: values, page order, parts, what an app must and must not do |
| `interactions.json` | every number of every interaction (springs, thresholds, times), the same values the handset's generated `interactions.rs` holds |
| `handoff-8-9-dec.md` | the design notes of the last two rounds: what changed, with its numbers |
| `screens/*.jpg` | the reference: each screen as the design draws it (360 × 800) |

## The gestures

| Gesture | What it does | Numbers |
| --- | --- | --- |
| Power key, one press | the screen on or off (from sleep it wakes at once; awake, it waits for a second press) | `powerKey.double` 0.32 s |
| Power key, held | the agent, at that moment, before the key is let go | `powerKey.hold` 0.42 s |
| Power key, two presses | the power sheet (hold to power off) | `powerKey.double`, `hold.seconds` 3 |
| Swipe up from the foot | close an app or send the agent away | `glide`, `push` |
| Hold a tile on Home | the hold menu: Small / Square / Wide, Rename, Open source, Edit Home | `holdMenu` |
| The agent's key at the foot of Home (Settings › Look, off by default) | capsule, thumb key or bar; the ring says what the agent is doing | `agentKey` |

## The screens (in `screens/`)

- **Home**: `home`, `edit`, `hold-menu`, `rename`, `not-built`, `building-ring`, `building-plant`, `akey-*` (the agent's key, three forms, four states; on the phone the key does not repeat a build, which only the tile first on Home shows)
- **The system**: `ask-*` (the eight questions an app can ask), `pair`, `power`, `band-*` (the status bar: LTE, low battery, no SIM, charging)
- **Applications**: `missions*`, `music*`, `recorder*`, `compass`, `calculator`, `notes`, `arcade`, `health`, `store*`, `myviolet*`, `open-source`, `agent`, `agent-typing`, `keyboard`
- **Settings**: `settings*`, `cell` (Mobile data), `nettest` (the connection test), `privacy`
- **Not on the phone yet**: `store-count`, `store-shelves`, `store-index` (three first pages for the Store, to choose from)

## Keeping the phone in step with the design

`tools/owner_sync.py` re-shoots the design, imports its values, pictures and numbers (`tools/import_faceplate.py`),
draws every owner screen on the Mac host and compares it with the reference, pixel for pixel. `tools/moto.py ship`
builds the phone image, starts it from memory, and only then writes it to slot A.
