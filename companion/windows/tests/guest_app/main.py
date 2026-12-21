#!/bin/python3
"""A simple deterministic display/touch fixture for real emulator tests."""

import violet

screen = violet.Screen()
pressed = False
text = ""


def draw():
    screen.fill(violet.rgb(12, 60, 90) if not pressed else violet.rgb(15, 128, 80))
    screen.show()


draw()
for event in violet.events():
    if event.down:
        pressed = not pressed
        draw()
    elif event.kind == "other" and event.code == 0 and 32 <= event.value < 127:
        text += chr(event.value)
    elif event.kind == "key" and event.value == 1:
        if event.code == 0x12A:
            text = text[:-1]
        elif event.code == 0x128 and text == "Violet!":
            screen.fill(violet.rgb(110, 75, 150))
            screen.show()
