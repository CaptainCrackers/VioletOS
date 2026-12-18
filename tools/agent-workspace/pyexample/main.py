#!/bin/python3
"""Tally: a counter that keeps its count. The working Python example for the agent, in Violet's look
(DESIGN.md): a white page, grey tiles, one black ink, one round black key for the main action."""
import violet
from violet import rgb

GROUND, TILE, TILE_DOWN = rgb(255, 255, 255), rgb(240, 240, 240), rgb(224, 224, 224)
INK, SOFT, FAINT, KEY = rgb(0, 0, 0), rgb(112, 112, 112), rgb(143, 143, 143), rgb(0, 0, 0)

saved = violet.load("tally", 0)               # older versions kept the count alone
count, history = (saved, []) if isinstance(saved, int) else (saved[0], list(saved[1]))
s = violet.Screen()
CARD = (40, 300, 640, 560)          # the count, on one tile
KEY_AT = (360, 1080)                # the round key: +1
UNDO = (40, 1260, 316, 126)         # tile buttons under it
RESET = (364, 1260, 316, 126)
pressed = None                      # which of "key", "undo", "reset" is down
confirm = False                     # Reset asks once before it clears


def studio_header(title, detail=False, pressed=False):
    """On a detail page the back control occupies the left side of the header."""
    s.fill(GROUND)
    s.text_center(120, 96, 480, title, size=32, color=INK, bg=GROUND)
    if detail:
        s.rect(24, 76, 88, 88, TILE_DOWN if pressed else TILE, radius=38)
        s.line(75, 106, 61, 120, INK, width=4)
        s.line(61, 120, 75, 134, INK, width=4)


def back_hit(x, y):
    return 16 <= x < 144 and 60 <= y < 180


def home_bar():
    """The small bar at the foot where the swipe home starts."""
    s.rect(312, 1588, 96, 4, rgb(179, 179, 179), radius=2)


def tile_button(box, label, down=False, size=40, color=INK):
    x, y, w, h = box
    bg = TILE_DOWN if down else TILE
    s.rect(x, y, w, h, bg, radius=38)
    s.text_center(x, y + (h - s.line_height(size)) // 2, w, label, size=size, color=color, bg=bg)


def round_key(label, down=False, d=200):
    cx, cy = KEY_AT
    r = d // 2 - (6 if down else 0)
    s.rect(cx - d // 2, cy - d // 2, d, d, GROUND)
    s.circle(cx, cy, r, KEY)
    s.text_center(cx - r, cy - s.line_height(64) // 2, 2 * r, label, size=64, color=GROUND, bg=KEY)


def draw_card():
    x, y, w, h = CARD
    s.rect(x, y, w, h, TILE, radius=46)
    s.text_center(x, y + 90, w, "Count", size=32, color=SOFT, bg=TILE)
    s.text_center(x, y + 200, w, str(count), size=120, color=INK, bg=TILE)
    hint = "Tap the key to add one" if count == 0 else ("1 tap so far" if count == 1 else f"{count} taps so far")
    s.text_center(x, y + h - 110, w, hint, size=24, color=FAINT, bg=TILE)


def draw_keys():
    round_key("+1", pressed == "key")
    tile_button(UNDO, "Undo", pressed == "undo", color=INK if history else FAINT)
    tile_button(RESET, "Tap again to clear" if confirm else "Reset", pressed == "reset", size=32 if confirm else 40)


def draw():
    studio_header("Tally")
    draw_card()
    draw_keys()
    home_bar()
    s.show()


def on_key():
    cx, cy = KEY_AT
    return lambda e: (e.x - cx) ** 2 + (e.y - cy) ** 2 <= 100 ** 2


def keep():
    violet.save("tally", [count, history[-20:]])


hit_key = on_key()
draw()
for e in violet.events():
    if e.focus:
        pressed, confirm = None, False
        draw()
    elif e.down:
        pressed = "key" if hit_key(e) else "undo" if e.inside(*UNDO) else "reset" if e.inside(*RESET) else None
        if pressed:
            draw_keys()
            s.show(900, 500)
    elif e.kind == "up" and pressed:
        was, pressed = pressed, None
        if was == "key" and hit_key(e):
            history.append(count)
            count += 1
            confirm = False
            violet.beep(880, 40)
        elif was == "undo" and e.inside(*UNDO) and history:
            count = history.pop()
            confirm = False
        elif was == "reset" and e.inside(*RESET):
            if confirm:
                history.append(count)
                count, confirm = 0, False
            else:
                confirm = True
        keep()
        draw_card()
        draw_keys()
        s.show()
