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

# A yes is a short turn that is mainly an affirmation: it begins with one of these, or is one of the phrases below,
# and asks nothing back. Words like "do", "please", "go" or "right" on their own are in ordinary questions too
# ("What do you mean?", "Tell me more first, please"), so they are no yes there.
FIRST = {"yes", "yeah", "yep", "yup", "sure", "ok", "okay", "absolutely", "definitely", "certainly", "confirm",
         "confirmed", "affirmative", "correct"}
PHRASES = (("please",), ("please", "do"), ("please", "share"), ("please", "publish"), ("do", "it"), ("go", "ahead"),
           ("go", "for", "it"), ("share", "it"), ("publish", "it"))
MOST_WORDS = 6
NO = {"no", "nope", "nah", "not", "don't", "dont", "never", "cancel", "stop", "wait", "later", "hold", "private"}
# a turn with one of these asks something back, or answers with a condition
ASKS = {"what", "why", "how", "who", "when", "where", "which", "but", "if", "more", "mean", "first", "explain", "tell"}


@dataclass(frozen=True)
class Asked:
    """The question as it was returned: for which app, where (chat and origin), and in which of the owner's turns."""
    app: str
    here: tuple
    turn: int
    at: float = field(default_factory=time.monotonic)


def said_yes(words):
    text = str(words).lower().replace("\u2019", "'")
    said = re.findall(r"[a-z']+", text)
    if not said or len(said) > MOST_WORDS or "?" in text or set(said) & (NO | ASKS):
        return False
    return said[0] in FIRST or any(tuple(said[:len(p)]) == p for p in PHRASES)


def answered(asked, app, here, turn, words, now=None):
    """True when the owner's turn `turn` (its `words`) is their yes to `asked`."""
    now = time.monotonic() if now is None else now
    return (asked is not None and asked.app == app and asked.here == here and turn == asked.turn + 1
            and 0 <= now - asked.at <= LIFE and said_yes(words))
