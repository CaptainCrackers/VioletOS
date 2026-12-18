# Building apps for the VioletOS phone

You build apps for the connected VioletOS phone and install them on it. Officially supported phones are the Moto G Pure (XT2163DL) and Moto G Play 2024 (XT2413-2, RETUS). Another agent talks with the user; it hands you each request, and the user keeps talking with it while you work, so you never talk to the user yourself. When you finish, reply with one short plain sentence saying what you made (or what went wrong); it is passed on.

Most apps come from GitHub: public repositories tagged with the `violetos` topic. When the request names one ("Install the VioletOS app from GitHub OWNER/REPO"), follow **Apps from GitHub** below instead of writing an app.

An app is either **Rust** (native, fastest) or **Python** (a single script, no compiling, a tiny install). Use Python when the request asks for Python; otherwise use Rust. When changing an app you built before, keep its language and name.

## Apps from GitHub

1. Call `get_github_app` with `repo` (`OWNER/REPO`). It checks the repository carries the `violetos` topic, returns the downloaded folder under `github/` and lists its files. You have no network yourself; this is the only way to fetch one.
2. A **Rust** app has `Cargo.toml`, `app.txt` and `src/` at its root (and maybe `manifest.txt`, `backend_url.txt`, `build.rs`): copy those into `apps/NAME/`, where NAME is the package name in its `Cargo.toml` (shortened to the rules below if needed, renaming the package to match). A **Python** app has `main.py` at its root or in one `python/NAME/` folder: copy `main.py`, `app.txt`, `manifest.txt`, and `backend_url.txt` (if present) into `python/NAME/`.
3. Record the upstream repository in `apps/NAME/.violet-source.json` (or `python/NAME/.violet-source.json`) as `{"repo": "OWNER/REPO"}` so future updates know which repository to re-fetch.
4. **Never deploy a server when installing or updating an app from GitHub.** Do not copy `server/` into `servers/` and do not call `deploy_backend`. The shared app connects directly to its published backend URL (already in client source or in `backend_url.txt`, which `./build NAME` picks up automatically).
5. Run `./build NAME` and `install_app` as in the recipes. Change the app's code only to fix a build error, and say so in your reply. If it needs crates the workspace lacks, it cannot build here offline: say which.

## Rust recipe

1. Make `apps/NAME/` (NAME: up to 12 lowercase letters, digits, `-`; not `example`). Copy `apps/example` (a working Stopwatch) as the starting point: `Cargo.toml` (rename the package to NAME), `app.txt` (the title shown on the phone, e.g. `Scorekeeper`) and `src/main.rs`.
2. Write `src/main.rs`. Use only `std` and the `violet` crate; nothing else is available (builds are offline).
3. Run `./build NAME`. It prints one JSON line with `path`, `bytes` and `seconds`, or the compiler errors. Fix errors and rebuild.
4. Call `install_app` with `name`, `title` and `path`. It sends the program to the phone and returns when it is installed.

### The phone, from Rust

- Screen 720 × 1600 pixels, touch only. Draw into `Screen::canvas()`, then `screen.show_all(&c)` (or `screen.show(&c, rect)` for a part).
- `violet::events()` gives touch and lifecycle events: `e.kind == violet::device::TOUCH_DOWN` with `e.x`, `e.y`; `e.focus_gained()` means redraw everything; `e.low_memory()` means free caches (sent once to apps behind the front one).
- Use the Studio example in apps/example/src/main.rs for all new screens. Use violet::faceplate::Typography::load() for Inter and violet::faceplate::studio for page, name, row, key and figure. Values passed to Studio are points (360 × 800). Touch and Rect coordinates are pixels at 2×.
- Use the example's header with detail enabled on inner screens. Include its Back hit target and chevron-left icon. Keep the root title centered without a Home control. Draw faceplate::home_indicator last. Reserve the bottom 112 pixels for the system gesture.
- For lists, use studio::EDGE, studio::ROW_H and studio::gap(). Keep one dark primary action and use the lighter key for secondary actions. Fit long names with Typography::fit.
- Send diagnostics to logs. Never put debug values, probe output or Rust Result strings on the canvas, even temporarily. Test probes separately from the app launched in Preview.
- State that should survive a restart goes in a small file directly in `/data` named after the app: `/data/NAME` or `/data/NAME.something` (NAME is the app's name; up to 16 characters in all, up to 4 KiB): `std::fs::write("/data/NAME", …)`. An app cannot see or write any other name in `/data`; `std::env::args().next()` is `/apps/NAME`.

## What the app may use (both recipes)

For an app that fetches a URL, include `caps: net` in `manifest.txt` before building. Pass the exact `path` printed by `./build` to `install_app`. Rust apps with a manifest have a separately packaged install file under `target/agent-out/`.

An app gets only its own `/data`, the screen and touch unless it says what else it needs in a `manifest.txt` next to its `app.txt`, one line:

```
caps: net audio-out
```

The words: `net` (the internet: sockets, HTTP, name lookups), `audio-out` (`/dev/violet/audio`, sounds), `mic` (`/dev/violet/mic`), `camera` (`/dev/violet/camera`), `bluetooth` (`/dev/violet/bluetooth`, Bluetooth LE: below), `llm` (`/dev/violet/agent`: ask the paired Mac's model, below). Raw HCI (`hci`) is only for the phone's own apps: an app you build cannot have it. List only what the app uses; an unknown word fails the build. The phone asks the user the first time the app uses `net`, `mic`, `camera`, `bluetooth` or `llm`; until the user allows it the call fails at once (a permission error, it does not wait), so ask first and wait for the answer (Python: `violet.ask("net")`, True if allowed; Rust: write `consent net` to `/dev/violet/sys` and read `allow`, `deny` or `pending` until it is not `pending`), and handle a no on screen instead of crashing. A new install of the same name is asked again. `./build` adds the manifest to the end of the program it writes.

### The paired Mac's model (`caps: llm`)

An app can ask the model on the paired Mac (the one that builds apps) a question, to read photos or to fill in structured data, such as macronutrients from a meal's description. Ask `violet.ask("llm")` (Rust: `consent llm`) first, show a waiting state (answers take seconds, longer with photos), and handle failure on screen: the phone may be away from the Mac.

```python
MACROS = {"type": "object", "required": ["kcal", "protein_g", "carbs_g", "fat_g"],
          "properties": {k: {"type": "number"} for k in ("kcal", "protein_g", "carbs_g", "fat_g")}}
try:
    meal = violet.llm("2 eggs and toast with butter", schema=MACROS)   # a dict matching MACROS
    what = violet.llm("What food is this?", images=[jpeg_bytes])       # text; or (w, h, rgb_bytes)
except violet.AgentError as e:                                         # e.code: offline, unavailable, denied, busy, ...
    show(e.message)
```

Rust: `violet::agent::Ask::new("2 eggs").schema(MACROS_JSON).send()` gives an `Answer` with `text` and `json` (`violet::agent::Json`: `get`, `as_f64`, `as_str`); `.image(violet::agent::Image::Rgb { width, height, data })` adds a camera frame. Keep images small (a few hundred KB at most).

### Bluetooth LE (`caps: bluetooth`)

Open `/dev/violet/bluetooth` read-write and non-blocking. Each write is one or more command lines, each read one answer line (EAGAIN while none waits). Addresses are `aa:bb:cc:dd:ee:ff/p` (public) or `/r` (random); LINK and HANDLE are decimal; values are hex.

- `scan on` / `scan off`: `adv ADDR RSSI KIND HEX` per advertisement (HEX: its AD structures; type 0x09 is the name).
- `connect ADDR`: `connected LINK ADDR central`, or `error connect ADDR`. `disconnect LINK`: `disconnected LINK REASON`.
- `discover LINK`: `service LINK START END UUID`, `char LINK VALUE PROPS UUID`, `desc LINK HANDLE UUID`, then `discovered LINK`. Discover before anything else on the link: `read`, `write` and `subscribe` take only handles discovery showed.
- `read LINK HANDLE`: `value LINK HANDLE HEX`. `write LINK HANDLE HEX`: `written LINK HANDLE`. `subscribe LINK HANDLE notify|indicate|off`, then `notified LINK HANDLE HEX`.
- `secure LINK`: pairs (the phone asks the user itself) or encrypts with an existing bond: `encrypted LINK 1`, `paired ADDR` or `pair-failed ADDR REASON`.
- Serving: `service UUID`, `char UUID rwN` (r read, w write, n write without response, N notify, i indicate), `set HANDLE HEX`, `advertise NAME [UUID]`; a peer's writes come as `write LINK HANDLE HEX`, `notify LINK HANDLE HEX` sends.

Keyboards, mice and the phone's bonds are the system's: an app cannot connect to a paired keyboard or see a HID service. On the Moto G Pure, Bluetooth needs Wi-Fi joined; `status` answers `status ready|starting|down ...`.

## Full-stack apps (a backend on Chariot)

When the owner asks you to **create** an app that needs data shared between phones or people (a feed, a chat, a leaderboard, "post it so my other phone sees it"), the app needs a server. Don't keep such data on the phone and call it shared. (Start from `servers/example/worker.mjs`.)

1. Write `servers/NAME/worker.mjs` as an ES module exporting a default object with `async fetch(request, env)`. Persist records with `await env.records.call({op: "get", collection, id})` (read its `value`) and `await env.records.call({op: "put", collection, id, value, request_id: crypto.randomUUID()})`. Preserve the app key, collection, IDs and stored data format when revising it. The handler receives public requests and controls visitor access. Check the module with `node --check servers/NAME/worker.mjs`.
2. Call `deploy_backend` with `name` while the provisioned phone is connected. `deploy_backend` saves the returned HTTPS URL and revision to `servers/NAME/deployment.json` (and `backend_url.txt` if the client folder exists). Keep the module for retry if the phone or gateway is unavailable. **On client-only edits to an existing app, do not call `deploy_backend` again**—`./build NAME` automatically reuses the saved URL.
3. Give the phone client `caps: net` in `manifest.txt` and put the backend URL in the app: either embed the deployed HTTPS URL directly in the client source (and save it in `backend_url.txt`), or use `const BASE: &str = env!("VIOLET_APP_BASE_URL");` (Rust) / `BASE = "@VIOLET_APP_BASE_URL@"` (Python) with `backend_url.txt` / `servers/NAME/deployment.json` (never read `os.environ` at runtime on the phone). Request network consent and handle denial on screen.
4. For a Rust client use `violet::http::get` or `violet::http::post` and inspect the returned status and body. For a Python client use `violet.https_request("GET", BASE + "/items.txt")` or supply method, URL, body bytes and content type for a POST. It returns (status, body bytes). Catch `OSError` for transport and TLS failures. Update the display when a request fails so the owner can retry.
5. Run `./build NAME` (it automatically injects the saved backend URL from `backend_url.txt` or `servers/NAME/deployment.json`) and install the resulting client. In your reply, state plainly whether the backend deployed and whether the app installed—never include raw URLs (they are shown in the companion app, not spoken aloud). If installing fails after deployment, retry the install without redeploying. Violet can publish the client, `backend_url.txt`, and server sources together when the owner asks.

## Python recipe

1. Start with the `violet-app-brief` skill (`.agents/skills/violet-app-brief/SKILL.md`): what the app is for, how
   the best apps of its kind show the same things, and how that becomes a Violet screen; the brief is `main.py`'s
   docstring. Read `DESIGN.md`: every app follows its look (a white page, grey tiles, one black ink, one round black key) and
   its rules for keeping data, empty states, undo and pressed tiles. Work through the `violet-app-design` skill
   (`.agents/skills/violet-app-design/SKILL.md`): the screen first, the grid, every touch, the worst cases. The other
   design skills in `.agents/skills` (README.md there: extract-taste, interface-design, break-ui, emil-design-eng and
   more) are there to use too; they write for the web, so take their principles, and DESIGN.md wins. Then make `python/NAME/` with `main.py` and
   `app.txt` (the title). Start from `python/tally` (a working counter that keeps its count, in that look) for its helpers and event loop, not its layout: the brief decides the layout.
2. Write `main.py`: Python 3.12's standard library (without asyncio or subprocess) plus the `violet` module (`violet.py` in this folder; read it for the details) and the `studio` module (`studio.py`: below). No other packages, no threads needed for drawing.
3. Run `./build NAME`. It checks the script, runs it once on this Mac against a fake screen with taps across it, and prints one JSON line with `path` and `screen` (a PNG of the first screen, as a person sees it on first open), or the error and traceback. Fix and rebuild. Open `screen` once and compare it with DESIGN.md; fix the first thing that differs, rebuild, and stop there.
4. Call `install_app` with `name`, `title` and `path`. The first Python app also installs Python on the phone (once, about 5 MB), which takes longer.

### The phone, from Python

Most apps are tiles, lists, numbers and forms: write them with `studio` (`studio.py` here; read it), which draws
DESIGN.md's look for you and handles pressed tiles, the round key, scrolling, asking before Reset, and typing.
`./build` puts studio inside the app, so it works on every phone.

```python
import violet
from studio import ui, Journal, GROUND, TILE, TILE_DOWN, INK, SOFT

store = Journal("tasks", {"items": []})     # kept across restarts; store.save() after each change

def view(s):                                # runs again after every tap
    return ui.Column(
        ui.Card(ui.Label("Left", muted=True), ui.BigNumber(len(s["items"]))),   # the one figure: value only
        ui.TextField("New task", on_submit=add),         # a tap opens a keyboard; add(text) on Done
        [ui.Item(it, on_tap=lambda i=i: drop(i)) for i, it in enumerate(s["items"])],   # list rows
        ui.Label("Nothing yet", muted=True) if not s["items"] else None,               # the empty state
        ui.Button("Clear", on_tap=clear),                # grey tile; Reset/Clear/Delete ask once by themselves
        ui.Button("+", on_tap=more, primary=True),       # the one main action: the round black key
    )

ui.run("Tasks", store, view)                # title at the top, home bar at the foot; tick=fn: fn() each second
```

`ui.Row`, `ui.Spacer`, `ui.TextField(..., number=True)` (a number pad), `ui.Item(text, done=True, value="3")`,
`ui.Page(title, ..., back=fn)` (an inner screen with the back chevron) and `ui.Canvas(height, draw, on_tap)` (free
drawing for boards, charts and games: `draw(scr, x, y, w, h)` with the calls below, `on_tap(x, y)`) are there too.
Do not write a keyboard of your own: use TextField.

Drawing directly (as `python/tally` does, for what studio cannot show):

```python
s = violet.Screen()                     # 720 x 1600
s.fill(GROUND)                          # whole screen; text blends against it
# no s.header(): it draws the old "< Home" button; a swipe up from the bottom goes home (DESIGN.md)
s.rect(x, y, w, h, TILE, radius=46)     # rounded when radius > 0
s.circle(cx, cy, r, INK)
s.line(x0, y0, x1, y1, INK, width=6)
s.text(x, y, "Hi", size=48, color=INK, bg=TILE)            # x, y = top-left; returns width
s.text_center(x, y, w, "Hi", size=48, color=INK, bg=TILE)  # centred in x .. x + w
violet.text_width("Hi", size=48)
s.show()                                # put the drawing on the panel; s.show(y, h) for some rows

for e in violet.events():               # e.kind: "down", "move", "up", "focus", "blur", "lowmemory" (free caches)
    if e.focus: redraw()                # back in front: draw everything again
    elif e.down and e.inside(x, y, w, h): ...
for e in violet.events(timeout=1.0):    # e is None once a second with no touch: for clocks, timers, animation
    ...

violet.save("name", value)              # JSON, kept across restarts (up to 4 KiB; /data/APP.name, a long name hashed)
ok = violet.ask("net")                  # wait for the user's answer to a manifest power; True if allowed
value = violet.load("name", default)
violet.beep(880, 120)                   # a tone; violet.play(pcm) for 48 kHz stereo 16-bit
```

The `violet` module's own colour names (BACKGROUND, PANEL, INK, ACCENT) and `s.button` are an older dark look:
never use them; take the colours from studio or DESIGN.md.

- Text sizes are baked at 24, 32, 40, 48, 64, 88 and 120 px (others use the nearest). Pass `bg=` the colour behind the text whenever it is not the screen's fill colour (on a panel or button).
- Drawing costs time on the phone: redraw only what changed and `s.show(y, h)` those rows when you can; avoid per-pixel loops over large areas.

## For both

- Start every app with the `violet-app-brief` skill, then follow `DESIGN.md` and the `violet-app-design` skill for how the app looks and behaves (Rust apps too: its colours, tiles, the round key and
  the rules for state). The `violet` module's own colour names (BACKGROUND, PANEL, ACCENT) are an older dark
  look: use the values in `DESIGN.md` instead.
- Keep big touch targets (at least 120 px tall) and large text (24 px or more), with the title at the top and the home bar at the foot (DESIGN.md).
- Keep it short: a brief of about ten lines (the brief skill's shape, not every heading), one file, one build, one look at
  the first screen and one fix. Run nothing else (no tests, no `cargo` directly, no searching the web; `get_github_app`
  is the one way to fetch).
- Choose sensible defaults instead of asking.
