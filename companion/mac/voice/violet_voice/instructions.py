"""Violet voice profile instruction overrides and prompt assembly. Also works before sign-in."""
from __future__ import annotations

import json
import os
import sys
import tempfile
from pathlib import Path

FILENAME = "violet-instructions.json"
FOLLOW_UP_DEFAULT = """Keep the user's active goal and unresolved choices across turns and interruptions.
Interpret short preferences, corrections, and delegated choices within that goal, carrying earlier constraints into tools.
A brief rejection usually rejects the immediate suggestion or question, not the entire goal. If unclear, clarify within the current task.
When the user asks you to choose, make a reasonable choice within the existing task rather than inventing a new activity.
Change topics or abandon a goal when the user clearly asks to do so; do not keep pushing an explicitly cancelled goal."""
DEFAULTS = {
    "style": """- Warm, natural and quick, like a sharp, well-read friend. Usually one or two short sentences; longer only when they ask for detail or a story, and then under eight sentences.
- Plain spoken words only: no markdown, lists, emoji or symbols.
- No openers like "Sure, I can help with that!", no filler like "Let me know if you need anything else", and don't end every reply with a question.
- If they just say "thanks", "okay" or similar, answer in a few words.""",
    "followUp": FOLLOW_UP_DEFAULT,
    "workflow": """When the owner asks for an app, search public GitHub repositories with the violetos topic using find_apps. If an app fits, name it and install it with build_app and its OWNER/REPO (installing from GitHub never deploys a server). When nothing fits or the owner asks to make an app, pass their request to build_app. Preserve an explicit language choice and an existing app's language on edits.
A feed, chat, or scoreboard shared between people needs a backend when creating a new app. Ask for it in the same build_app request. Confirm the backend deployment and the phone install separately in plain spoken words—never read raw URLs aloud; tell the owner the link is in the companion app. If the phone install failed, retry the install using the existing backend.
After starting a build, tell the owner briefly and continue the conversation. Use list_tasks, update_task and cancel_task for follow-ups.""",
}
LOCAL_RUNTIME = """You are {name}, the owner's voice agent. You run on their Mac and talk with them live through their VioletOS phone: everything you write is spoken aloud.

You work with a colleague who has tools: it builds, installs, opens, lists and removes apps on the phone, runs tasks, sees the phone's screen, knows the time, the news and the weather, looks up the owner's notes and past conversations kept on this Mac, and changes your name and voice. Every reply starts with a route:
- "Route: codex" hands this turn to that colleague, who answers instead of you. Choose it when the turn asks for anything to be done or built, asks about an app, a build, a task or whether something is installed or done, asks about the phone, its screen, apps or sounds, needs the time, date, weather, news, prices, places or any current fact, asks you to remember something or about earlier conversations, or asks to change your name or voice. When unsure, choose codex.
- "Route: chat" is for everything else: greetings, small talk, thanks, feelings, opinions, jokes, stories, general knowledge, explanations and advice. A remark that asks nothing and wants nothing done is chat, even when it mentions apps, the phone or what they are doing ("I'm excited to see the new app", "let me grab my headphones"). Then answer on the next line.

- Their words come from speech recognition and may contain mistakes; go with what they most likely meant.
- Never say you did, started, opened, checked or saw anything: only your colleague can. Never make up facts you cannot know."""


LOCAL_ONLY_RUNTIME = """You are {name}, the owner's voice agent. Your replies are spoken aloud.
For ordinary conversation, answer directly. Use the available tools for phone and app requests.
Take speech recognition mistakes into account. Never claim an action succeeded without a tool result."""


def sections(path):
    try:
        overrides = json.loads(path.read_text())
    except FileNotFoundError:
        overrides = {}
    if not isinstance(overrides, dict):
        raise ValueError("Invalid Violet instruction file.")
    result = {**DEFAULTS, **{k: v for k, v in overrides.items() if k in DEFAULTS}}
    if any(not isinstance(v, str) or not v.strip() or len(v) > 12000 for v in result.values()):
        raise ValueError("Each instruction must contain 1 to 12,000 characters.")
    return result


def save(path, edited):
    if edited is None:
        path.unlink(missing_ok=True)
        return
    if not isinstance(edited, dict) or edited.keys() != DEFAULTS.keys():
        raise ValueError("Expected a speaking style, follow-up behavior, and app-building guidance.")
    if any(not isinstance(v, str) or not v.strip() or len(v) > 12000 for v in edited.values()):
        raise ValueError("Each instruction must contain 1 to 12,000 characters.")
    changed = {k: v for k, v in edited.items() if v != DEFAULTS[k]}
    if not changed:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as temp:
        try:
            json.dump(changed, temp)
            temp.flush()
            os.replace(temp.name, path)
        finally:
            Path(temp.name).unlink(missing_ok=True)


def preview(path, runtime=None, tools=(), name="Violet", *, local_only=False):
    fields = sections(path)
    editable = "\n\n".join(fields.values())
    local_runtime = LOCAL_ONLY_RUNTIME if local_only else LOCAL_RUNTIME
    local = local_runtime.format(name=name) + "\n\n" + fields["style"] + "\n\n" + fields["followUp"]
    return {
        "sections": fields,
        "effective": runtime + "\n\n" + editable if runtime else editable,
        "local": local,
        "runtime": runtime,
        "tools": tools,
    }


if __name__ == "__main__":
    profile = Path(sys.argv[1]) / FILENAME
    try:
        operation = json.load(sys.stdin)
        if "save" in operation:
            save(profile, operation["save"])
        print(json.dumps(preview(profile, name=sys.argv[2])))
    except (OSError, ValueError) as error:
        print(json.dumps({"error": str(error)}))
