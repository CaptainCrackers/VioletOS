#!/bin/python3
"""A multi-file Python app whose picture depends on its bundled module and asset."""
from pathlib import Path
import violet
from palette import decode_color

screen = violet.Screen()
color = decode_color(Path(__file__).with_name("color.txt").read_text())
screen.fill(violet.rgb(*color))
screen.show()
for event in violet.events():
    if event.down:
        screen.fill(violet.rgb(15, 128, 80))
        screen.show()
