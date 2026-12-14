#!/usr/bin/env python3
"""Host tests for the phone's "What's new" notes tooling (tools/whats_new.py,
tools/whats_new_shared.py): the limit it shares with the screen, and the notes as a board's
image carries them. Run by `make test-unit` (tools/run_unit_tests.py)."""
from __future__ import annotations

import json
import pathlib
import re
import sys
import unittest

TOOLS = pathlib.Path(__file__).resolve().parent
REPO = TOOLS.parent
sys.path.insert(0, str(TOOLS))

import whats_new  # noqa: E402
import whats_new_shared  # noqa: E402

SCREEN = REPO / "apps/open/home/src/whats_new.rs"


def feature(title: str, phones: str | None = "both", line: str = "One plain sentence.") -> dict:
    item = {"title": title, "line": line, "mark": "settings"}
    if phones is not None:
        item["phones"] = phones
    return item


def notes(features: list) -> dict:
    return {"version": "20", "date": "13 December", "features": features}


class WhatsNew(unittest.TestCase):
    def test_the_limits_are_the_screens(self):
        source = SCREEN.read_text(encoding="utf-8")
        for name in ("MAX_ITEMS", "ROOMY_ITEMS"):
            found = re.search(rf"^const {name}: usize = (\d+);", source, re.MULTILINE)
            self.assertIsNotNone(found, f"{name} in {SCREEN}")
            self.assertEqual(getattr(whats_new, name), int(found.group(1)), name)

    def test_six_for_one_phone_pass_and_seven_do_not(self):
        six = [feature(f"Item {i}") for i in range(6)]
        self.assertEqual(whats_new.validate_notes(notes(six)), [])
        # A seventh for the other phone only: each still has six.
        self.assertEqual(whats_new.validate_notes(notes(six[:5] + [feature("Play", "play"), feature("Pure", "pure")])), [])
        errs = whats_new.validate_notes(notes(six + [feature("Item 6", "play")]))
        self.assertEqual(len(errs), 1)
        self.assertIn("7 features for play", errs[0])
        both = whats_new.validate_notes(notes(six + [feature("Item 6")]))
        self.assertEqual([e.split(":")[0] for e in both], ["7 features for play", "7 features for pure"])

    def test_long_sentences_warn_only_where_a_phone_has_two_lines(self):
        long = "A sentence that is longer than the characters that two lines of it hold."
        self.assertGreater(len(long), whats_new.TWO_LINE_CHARS)
        four = notes([feature(f"Item {i}", line=long) for i in range(4)])
        self.assertEqual(whats_new.validate_notes(four), [])
        self.assertEqual(whats_new.two_line_warnings(four), [])
        five = notes([feature(f"Item {i}", "play", line=long) for i in range(5)] + [feature("Pure", "pure", line=long)])
        warnings = whats_new.two_line_warnings(five)
        self.assertEqual(len(warnings), 5)
        self.assertTrue(all(w.startswith("play shows 5 features") for w in warnings))

    def test_a_board_s_image_has_its_own_features_without_phones(self):
        raw = json.dumps(notes([
            feature("Play only", "play"), feature("Both"), feature("Fogona", "fogona"),
            feature("Pure only", "pure"), feature("Moto", "moto"), feature("Unmarked", None), feature("Other", "tablet"),
        ])).encode()
        titles = lambda packed: [f["title"] for f in json.loads(packed)["features"]]
        play = whats_new_shared.pack_for_board(raw, "play")
        pure = whats_new_shared.pack_for_board(raw, "pure")
        self.assertEqual(titles(play), ["Play only", "Both", "Fogona", "Unmarked"])
        self.assertEqual(titles(pure), ["Both", "Pure only", "Moto", "Unmarked"])
        # Home on a phone filters as a Moto G Play 2024 whatever the handset (the runtime says
        # "Violet phone" on both), so nothing may be left for it to filter.
        for packed in (play, pure):
            data = json.loads(packed)
            self.assertTrue(all("phones" not in f for f in data["features"]))
            self.assertEqual((data["version"], data["date"]), ("20", "13 December"))
        # Without a board (QEMU) the file is packed as it is; so is one that does not parse.
        self.assertEqual(whats_new_shared.pack_for_board(raw, None), raw)
        self.assertEqual(whats_new_shared.pack_for_board(b"not json", "pure"), b"not json")
        self.assertEqual(json.loads(whats_new_shared.pack_for_board(json.dumps(notes([feature("Play only", "play")])).encode(), "pure"))["features"], [])
        with self.assertRaises(ValueError):
            whats_new_shared.pack_for_board(raw, "tablet")

    def test_every_shipped_notes_file_packs_for_both_boards(self):
        for path in sorted((REPO / "image/whats-new").glob("v*.json")):
            raw = path.read_bytes()
            whole = json.loads(raw)["features"]
            for board in whats_new_shared.BOARDS:
                packed = json.loads(whats_new_shared.pack_for_board(raw, board))["features"]
                want = [{k: v for k, v in f.items() if k != "phones"} for f in whats_new.for_board(whole, board)]
                self.assertEqual(packed, want, f"{path.name} for {board}")
                self.assertLessEqual(len(packed), whats_new.MAX_ITEMS, f"{path.name} for {board}")

    def test_the_handset_builds_name_their_board(self):
        for script, board in (("targets/moto-g-play-2024/build.py", "play"), ("targets/moto-g-pure/build64.py", "pure"), ("platform/sel4/loader/build.py", "pure")):
            self.assertIn(f'board="{board}"', (REPO / script).read_text(encoding="utf-8"), script)


if __name__ == "__main__":
    unittest.main()
