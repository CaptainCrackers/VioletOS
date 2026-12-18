---
name: violet-app-design
description: Design and check a VioletOS phone app before it is built, so it looks and works like Violet (DESIGN.md). Use for every app you write or change in this workspace, Python or Rust.
---

# Designing a Violet app

Every app made here looks like Violet and works like a finished app, not a demo. DESIGN.md has the values and
the rules; this is the order to apply them in, and the checks to run before you build.

## 1. Decide the screen before drawing it

- Name the one thing the app is for, and its **one main action**: that is the round black key. Everything else
  is a grey tile. If two actions feel equally important, the screen is doing two jobs: pick one.
- Write down what the screen shows, in order of importance: the title, then the one figure or list that is the
  point of the app, then the actions. The most important thing is the largest, not the most decorated.
- One screen. Anything more goes on the same screen as a second state (for example a list and, tapped, its
  item), never a menu of screens.

## 2. Lay it out on the grid

- Rust uses the Studio example's Inter typography, centered title and grouped rows. Use studio::gap() and the shared key sizes. On a detail screen copy the example's icon-only back control and hit target. Python uses the `studio` module (`from studio import ui`), which draws the header, the back chevron (`ui.Page`), tiles, rows and the key; direct drawing follows the Tally example.
- Keep secondary actions separate from navigation and give the main action a black key. The home indicator goes last. Keep the bottom 112 px free for the system gesture.
- Verify a long row title, a detail screen, the back control and an empty list in Preview. Keep debug output in logs.
- One ink. Status in words, never in colour.

## 3. Make every touch answer

- Pressed tiles draw in TILE_DOWN on `down`; the action happens on `up` inside the same tile.
- The main key shrinks by 6 while pressed and can beep.
- Anything that throws data away asks once or offers Undo.
- Redraw everything on `focus`; otherwise redraw only what changed.

## 4. Break it on purpose before you build

Run through these in your head (or in the check run) and fix what breaks:

- **Empty**: the first open, nothing saved. One line in SOFT says what to do.
- **One, and many**: one item, then fifty. Lists either scroll or show the newest few and say how many more.
- **Long**: the longest name or number a person could enter. It fits its tile or ends in "…", never runs off.
- **Big numbers**: 0, 1, 1 000 000, negative where it can be. Units and plurals read right ("1 tap", "2 taps").
- **Restart**: close and open again; everything that matters is where it was (`violet.save` / `violet.load`),
  and an older saved shape still loads.
- **Fast fingers**: two taps at once, a tap while something is pressed, a press that slides off the tile.

## 5. Build and look

`./build NAME` runs the app against a fake screen with taps across it, and for a Python app prints `screen`: a PNG
of its first screen as a person sees it on first open. Open it and look at it against DESIGN.md: margins, sizes, one
ink, the title at the top, the home bar, nothing cut off, nothing repeated. Fix the first difference you see, rebuild
once, and stop.
