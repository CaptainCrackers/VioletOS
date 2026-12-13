"""Home on the owner's phone (9 Dec, Faceplate 5ba683f): a long hold on a tile opens the black
menu by it (owner-hold-menu), its Edit Home is the old edit mode with Studio's size key
(owner-edit), its Rename is a sheet from the bottom (owner-rename, made on the design side from
My Violet's "Rounds": here a tile of that name on Home), and the held power key's sheet
(owner-power). The tile held is Recorder, 40 in from its top left corner, as the design's export
holds it (tools/export-handoff.mjs).

(9 Dec, Faceplate 138bc58) The build on Home: while the Mac builds an app, a black tile first on
Home with its picture, "Building Rounds" and the stage (owner-building-ring: waiting its turn, the
agent's ring; owner-building-plant: installing it, the plant). The agent tells Home through the
shared setting agent.build (violet::faceplate::building), set here as the agent would.

(9 Dec, Faceplate f82231a) The agent's key at the foot of Home (key.rs), in its three forms (the
look's agentKey: capsule, thumb, bar), each saying what the agent does as the agent tells Home:
at rest; listening (agent.ui); and Rounds on Home a moment after it was installed (agent.build saying so).
(13 Dec) The design's fourth, owner-akey-*-build, is not shot: while the Mac builds, the phone says so
once, in the tile first on Home, and the key stays at rest."""
import json

from faceplate_scenes import CATALOG
from faceplate_scenes_owner import OWNER, ORDER

KEY_DOWN, KEY_POWER = 4, 4
RECORDER = (222, 250)
# the menu's rows under Recorder (owner-hold-menu.json, e5e53c9: no sizes since): 390, then 52 a row;
# Edit Home first, Rename under it since 9 Dec evening (faceplate e096896)
EDIT_HOME, RENAME = (214, 416), (214, 468)


# (Missions, first on the owner's Home, is not in faceplate_scenes' catalogue; My Violet is, but
# these pictures were taken before it was on Home)
OWNED = [(n, t) for n, t in CATALOG if n != "myviolet"] + [("missions", "Missions")]


def owner_home(then=None, catalog=OWNED, order=ORDER, extra=None, answers=None):
    def make(Session):
        layout = {"order": order, "hidden": [], "sizes": {}}
        session = Session("home", settings={"fp.reduce": "on", **{f"fp.{k}": v for k, v in OWNER.items()}, **(extra or {})},
                          catalog=catalog, files={"home.layout": json.dumps(layout)}, answers=answers)
        session.settle()
        if then:
            then(session)
        return session
    return make


def hold_menu(session):
    """As the design's export shoots it: the finger still down on the tile, 1.2 s on."""
    session.down(*RECORDER)
    session.wait(1.2)


def edit_home(session):
    hold_menu(session)
    session.tap(*EDIT_HOME)
    session.wait(1.0)


def rename(session):
    session.tap(*RECORDER, hold=.75)
    session.wait(.9)
    session.tap(*RENAME)
    session.wait(1.1)


def power(session):
    session.send(KEY_DOWN, code=KEY_POWER)
    session.wait(1.2)


# (Rounds, one of the owner's own apps on the design side: here Recorder's tile is called so; the
# phone's Home shows only the applications built for it)
ROUNDS = [(n, "Rounds" if n == "recorder" else t) for n, t in OWNED]

def installed(session):
    """The build was being installed; then the agent says it is: the key says Rounds is on Home."""
    session.wait(2.6)
    session.settings["agent.build"] = "installed|Rounds"
    session.wait(2.6)


def agent_key(form, doing):
    extra = {"fp.agentKey": form}
    if doing == "listen":
        extra["agent.ui"] = "1|listening|40"
    elif doing == "done":
        extra["agent.build"] = "installing|Rounds"
    return owner_home(installed if doing == "done" else None, extra=extra)


# (9 Dec, Faceplate e5e53c9) The first run at Home's foot, as the radio and the runtime tell it:
# no network (Connect to Wi-Fi), one being joined (the ring and its name, "Studio"), online and
# not paired (Pair with your Mac). Home at its top, as the design shoots it (the foot keeps 104
# free under the last tile once Home is at its end).
WIFI_DOWN = "state=idle link=down connected=0 hosting=0 last=- keys=0 td=0"
WIFI_JOINING = "state=joining link=connecting connected=0 ssid=53747564696f hosting=0 last=- keys=0 td=0"
STATUS_UNPAIRED = "listening=0 battery=91 wifi=up volume=12 headphones=0 paired=0"


SETUP = {
    "owner-setup-wifi": {"wifi": WIFI_DOWN},
    "owner-setup-joining": {"wifi": WIFI_JOINING},
    "owner-setup-pair": {"status": STATUS_UNPAIRED},
}


SCENES = {
    **{name: owner_home(answers=answers) for name, answers in SETUP.items()},
    "owner-hold-menu": owner_home(hold_menu),
    "owner-edit": owner_home(edit_home),
    # (owner-rename is My Violet's scene, faceplate_scenes_mine_owner.py: Home's Rename is measured
# against the same picture as owner-rename-home, with FACEPLATE pointing at a folder that has it
# under that name)
    "owner-rename-home": owner_home(rename, catalog=ROUNDS),
    "owner-power": owner_home(power),
    "owner-building-ring": owner_home(extra={"agent.build": "queued|Rounds", "fp.buildIcon": "ring"}),
    "owner-building-plant": owner_home(extra={"agent.build": "installing|Rounds", "fp.buildIcon": "plant"}),
    **{f"owner-akey-{form}-{doing}": agent_key(form, doing) for form in ("capsule", "thumb", "bar") for doing in ("rest", "listen", "done")},
}
