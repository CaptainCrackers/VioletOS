"""Missions on the owner's phone (8 Dec; faceplate os/apps/missions.js in Studio): the
owner-* pictures of tools/export-handoff.mjs. Missions opens on its first place; Leaderboard
and Built are touched in the places at the foot; a mission's page is the first row touched."""
import tempfile
from pathlib import Path

from faceplate_scenes_owner import owner_app


def place(x):
    def then(session):
        session.tap(x, 748)
        session.settle(quiet=.6)
    return then


def mission(session):
    session.tap(180, 361)
    session.settle(quiet=.8)


# (9 Dec, Faceplate e5e53c9) A mission taken on is being built: Built lists it in progress, and
# its page says "Focus Timer." and "taken on" over the key "Open Violet" (owner-built-open). The phone
# keeps what was taken on in /data/missions/started.json; Focus Timer is mission 178.
def taken(*numbers):
    folder = Path(tempfile.mkdtemp(prefix="fph-missions-"))
    (folder / "missions").mkdir()
    (folder / "missions/started.json").write_text('{"started":[%s]}' % ",".join(map(str, numbers)))
    return {"VIOLET_FAKE_DATA": str(folder)}


def built_open(session):
    place(292)(session)
    session.tap(180, IN_PROGRESS)
    session.settle(quiet=.8)


# the first row In progress on Built
IN_PROGRESS = 345


# (9 Dec, faceplate 3c69650) a person's page: the leaderboard, then a person's row touched (the
# leader, the first row at 284, 86 high; you, the fourth row on the phone's board of three with
# you on it in its order). The phone's board is the real one (docs/leaderboard.json): its places
# and what each shipped are not the design's draft.
def person(row):
    def then(session):
        place(180)(session)
        session.tap(180, 284 + 43 + row * 90)
        session.settle(quiet=.8)
    return then


SCENES = {
    "owner-built-open": lambda Session: owner_app("missions", then=built_open, env=taken(178))(Session),
    "owner-missions": owner_app("missions"),
    "owner-missions-board": owner_app("missions", then=place(180)),
    "owner-missions-built": owner_app("missions", then=place(292)),
    "owner-mission-page": owner_app("missions", then=mission),
    "owner-missions-person": owner_app("missions", then=person(0)),
    "owner-missions-person-you": owner_app("missions", then=person(2)),
}
