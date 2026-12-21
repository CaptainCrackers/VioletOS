#!/bin/python3
"""A simple deterministic display/touch fixture for real emulator tests."""

import violet

screen = violet.Screen()
pressed = False


def draw():
    screen.fill(violet.rgb(12, 60, 90) if not pressed else violet.rgb(15, 128, 80))
    screen.show()


draw()
for event in violet.events():
    if event.down:
        pressed = not pressed
        draw()
