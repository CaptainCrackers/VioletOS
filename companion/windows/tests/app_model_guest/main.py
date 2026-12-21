#!/bin/python3
"""Synthetic app-model acceptance fixture; no personal data or account access."""

import time
import violet

screen = violet.Screen()


def show(color, message):
    screen.fill(violet.rgb(*color))
    screen.text(40, 200, message, color=violet.rgb(255, 255, 255))
    screen.show()


show((12, 60, 90), "Asking the local model")
time.sleep(1)
try:
    if not violet.ask("llm"):
        raise RuntimeError("Permission refused")
    answer = violet.llm(
        '{"answer":7}',
        schema={
            "type": "object",
            "required": ["answer"],
            "properties": {"answer": {"enum": [7]}},
            "additionalProperties": False,
        },
        images=[(1, 1, bytes([255, 0, 0]))],
        max_tokens=64,
    )
    if answer != {"answer": 7}:
        raise RuntimeError("Unexpected structured reply")
    show((15, 128, 80), "App model OK")
except Exception as error:
    print("app-model-acceptance: " + str(error))
    show((150, 45, 35), "App model failed")
for _event in violet.events():
    pass
