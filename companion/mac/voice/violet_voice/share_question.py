"""The yes before an app is made public, for share_app in a conversation (conductor.py).

A press is not possible on the phone, so the owner is asked aloud. The model carries the question and the answer,
and a model can be told things by what it reads (an app's source, a search result, a mission), so its word alone is
not the owner's. What is held to here: the question was returned for this app, and the confirmed call comes in the
owner's very next turn of the same chat, from the same place (spoken or typed on the phone), soon after, and that
turn's own words say yes. Anything else asks again.

In the Mac chat nothing is shared this way: the Mac has the "Share publicly" key.
"""
from __future__ import annotations

import re
import time
from dataclasses import dataclass, field

LIFE = 300  # seconds a question stays open
ON_THE_MAC_WHY = "In the Mac chat an app is shared with its Share key, not by this tool. Nothing was shared."
ON_THE_MAC = "Press More, then Share to the Store, on the app's card."

YES = {"yes", "yeah", "yep", "yup", "sure", "ok", "okay", "please", "share", "publish", "confirm", "confirmed",
       "absolutely", "definitely", "certainly", "affirmative", "correct", "right", "fine", "go", "do"}
NO = {"no", "nope", "nah", "not", "don't", "dont", "never", "cancel", "stop", "wait", "later", "hold", "private"}


@dataclass(frozen=True)
class Asked:
    """The question as it was returned: for which app, where (chat and origin), and in which of the owner's turns."""
    app: str
    here: tuple
    turn: int
    at: float = field(default_factory=time.monotonic)


def said_yes(words):
    said = set(re.findall(r"[a-z']+", str(words).lower().replace("\u2019", "'")))
    return bool(said & YES) and not said & NO


def answered(asked, app, here, turn, words, now=None):
    """True when the owner's turn `turn` (its `words`) is their yes to `asked`."""
    now = time.monotonic() if now is None else now
    return (asked is not None and asked.app == app and asked.here == here and turn == asked.turn + 1
            and 0 <= now - asked.at <= LIFE and said_yes(words))
