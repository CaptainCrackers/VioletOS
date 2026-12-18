# How a Violet app looks and works

Every app made here follows this. It is Violet's own look ("studio", the same as the Violet app on the Mac):
a white page of soft grey tiles, one black ink, and one round black key for the main action. Calm,
large and plain. Read it before you write the app; `python/tally` follows it line by line.

## Studio for native Rust apps

Use the example’s header and touch handling for every page. Load Inter through violet::faceplate::Typography. Use studio::page, name, words, row, key and figure. Studio coordinates are points on a 360 × 800 canvas. Multiply by two only for pixel rectangles and touch input. The page name is centered at NAME_TOP. On a detail page add the 44 pt rounded chevron at (12, 38) from the example. Back belongs in the header and is icon only. Use studio::EDGE, ROW_H and gap() for rows. A primary key uses black and white, a secondary key uses TILE. Draw the home indicator last. Keep diagnostics in logs.

## Python drawing

The `studio` module (`from studio import ui`, AGENTS.md) draws all of this for you; the values and rules below are
what it follows, and what drawing of your own (a `ui.Canvas`, or a screen drawn like `python/tally`) must follow.
The screen is 720 x 1600 px (2 px to a point). Sizes below are in px.

## The values

```python
from violet import rgb
GROUND = rgb(255, 255, 255)      # the page
TILE = rgb(240, 240, 240)        # every surface: rows, cards, buttons (black 6% on white)
TILE_DOWN = rgb(224, 224, 224)   # a tile pressed or chosen: one tone darker, never a colour
INK = rgb(0, 0, 0)               # all words that matter
SOFT = rgb(112, 112, 112)        # secondary words (black 56%)
FAINT = rgb(143, 143, 143)       # hints and units (black 44%)
KEY = rgb(0, 0, 0)               # the one round key; its label is GROUND
```

## Rules

- **One ink.** Black on white and grey. No other colours, no gradients, no shadows, no outlines. Status is
  said in words (and a tone), not in red or green.
- **Everything is a tile.** Surfaces are TILE with radius 46 (rows, cards) or 38 (buttons); tiles sit 2 px
  apart in a stack, or 16 px apart in a grid. Margins 40 on both sides, so tiles are 640 wide.
- **Type.** Words in the regular face (`bold=False`); bold only for a title and a number that is the point of
  the screen. Body 32, secondary 24 (SOFT), row titles 40, the one big figure 120 (regular, INK). Text on a
  tile passes `bg=TILE` (or `bg=TILE_DOWN` while pressed).
- **Navigation.** Center the title at y 96 with size 32. Inner screens use the icon-only chevron in the Tally example. Reserve the bottom 112 px for the home gesture. Draw the home bar last.
- **One main action** is the round black key: a KEY circle, diameter 200, centred near the bottom (centre y
  about 1340), its label or symbol in GROUND at 64. Everything else is a grey tile button, 126 tall.
- **Rows** (lists, settings, results) are tiles 140 to 172 tall, text inset 40 from the tile's edge, the
  value or chevron at the right in SOFT.
- **Pressed.** On `down` inside a tile, draw it as TILE_DOWN and `show` those rows; act on `up` inside the
  same tile, then draw it back. The key gets a slightly smaller circle (radius - 6) while pressed.

## What every app does

- **Keeps what matters** with `violet.save` / `violet.load` (the count, the list, the settings), so it opens
  where it was.
- **Says what is there**: an empty list shows one line in SOFT saying what to do ("Tap + to add your first
  one"), never a blank screen.
- **Can be undone**: anything that throws away data (reset, delete, clear) either asks once ("Tap Reset
  again to clear") or offers Undo for a few seconds.
- **Answers every touch** at once: the pressed tile, and `violet.beep(880, 40)` for the main action if it
  has sound.
- **Redraws everything on `focus`** (coming back from Home), and only what changed otherwise.
- **Big targets**: nothing to tap smaller than 120 px tall; text never below 24.

## Helpers to copy

```python
import violet
from violet import rgb
GROUND, TILE, TILE_DOWN = rgb(255, 255, 255), rgb(240, 240, 240), rgb(224, 224, 224)
INK, SOFT, FAINT, KEY = rgb(0, 0, 0), rgb(112, 112, 112), rgb(143, 143, 143), rgb(0, 0, 0)


def studio_header(s, title):
    """The top in Violet's look: the page and the title. No Home button: a swipe up from the bottom goes home."""
    s.fill(GROUND)
    s.text_center(120, 96, 480, title, size=32, color=INK, bg=GROUND)


def home_bar(s):
    """The small bar at the foot where the swipe home starts; draw it last in every full draw."""
    s.rect(312, 1588, 96, 4, rgb(179, 179, 179), radius=2)


def tile_button(s, box, label, down=False, size=40):
    """A grey tile button; darker while pressed."""
    x, y, w, h = box
    bg = TILE_DOWN if down else TILE
    s.rect(x, y, w, h, bg, radius=38)
    s.text_center(x, y + (h - s.line_height(size)) // 2, w, label, size=size, color=INK, bg=bg)


def round_key(s, cx, cy, label, down=False, d=200):
    """The one round black key, for the main action; a little smaller while pressed."""
    r = d // 2 - (6 if down else 0)
    s.rect(cx - d // 2, cy - d // 2, d, d, GROUND)
    s.circle(cx, cy, r, KEY)
    s.text_center(cx - r, cy - s.line_height(64) // 2, 2 * r, label, size=64, color=GROUND, bg=KEY)
```
