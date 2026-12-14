"""VisionSession on VioletPhone with a fake device:
    python3 companion/mac/voice/violet_voice/tests/test_phone.py"""
import base64
import io
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

try:  # Pillow comes with the voice server's packages, not with a bare Python (CI)
    from PIL import Image  # noqa: E402
except ImportError:
    Image = None
from violet_voice.phone import VioletPhone  # noqa: E402


def png(color):
    out = io.BytesIO()
    Image.new("RGB", (360, 800), color).save(out, format="PNG")
    return base64.b64encode(out.getvalue()).decode()


class FakeDevice:
    def __init__(self):
        self.calls, self.shots = [], 0

    def __call__(self, name, args):
        action, a = args["action"], args["args"]
        self.calls.append((action, a))
        if action == "list_apps":
            return {"status": "ok", "apps": [{"package": "coin-flip", "label": "Coin Flip"}]}
        if action == "screenshot":
            self.shots += 1
            return {
                "status": "ok",
                "imageBase64": png((20, 14, 30)),
                "width": 360,
                "height": 800,
                "displayWidth": 720,
                "displayHeight": 1600,
                "packageName": "coin-flip",
                "screenshotId": f"violet-{self.shots}",
            }
        if action == "open_app":
            return {"status": "opened", "observation": self(name, {"action": "screenshot", "args": {}})}
        if action == "gesture":
            return {"status": "gesture_dispatched"}
        return {"status": "unsupported"}


@unittest.skipUnless(Image, "needs Pillow")
class VioletPhoneTest(unittest.TestCase):
    def setUp(self):
        self.device = FakeDevice()
        self.phone = VioletPhone(self.device)
        self.phone.set_connected(True)

    def test_apps_resolve_by_name_or_title(self):
        self.assertEqual(self.phone.resolve_app("coin flip"), ("coin-flip", "Coin Flip"))
        self.assertEqual(self.phone.resolve_app("Coin-Flip"), ("coin-flip", "Coin Flip"))
        self.assertEqual(self.phone.resolve_app("Weather"), (None, None))

    def test_look_at_screen(self):
        self.assertEqual(self.phone.look().size, (360, 800))

    def test_vision_session_opens_taps_and_verifies(self):
        view = self.phone.session("app-1", independent=True, visual=True)
        view.workspace.package = "coin-flip"
        opened = view.execute("open_app", {"app": "coin-flip"})
        self.assertTrue(opened["ok"], opened)
        frame = view.frame_id
        tapped = view.execute(
            "tap_point",
            {"frame_id": frame, "x": 500, "y": 600, "target": "the Flip button", "label": "Flip", "icon": "", "effect": "interact"},
        )
        self.assertTrue(tapped["ok"], tapped)
        self.assertIn(("gesture", {"points": [360, 960]}), self.device.calls)
        self.assertNotEqual(view.frame_id, frame)
        reused = view.execute(
            "tap_point",
            {"frame_id": frame, "x": 1, "y": 1, "target": "x", "label": "", "icon": "", "effect": "interact"},
        )
        self.assertFalse(reused["ok"])
        typed = view.execute("type_text", {"frame_id": view.frame_id, "text": "hi", "replace": True, "purpose": "text"})
        self.assertFalse(typed["ok"])

    def test_sends_stay_with_the_owner(self):
        view = self.phone.session("app-2", independent=True, visual=True)
        view.execute("open_app", {"app": "coin-flip"})
        sent = view.execute(
            "tap_point",
            {"frame_id": view.frame_id, "x": 500, "y": 500, "target": "send button", "label": "Send", "icon": "send arrow", "effect": "interact"},
        )
        self.assertFalse(sent["ok"])

    def test_offline_phone_answers_plainly(self):
        self.phone.set_connected(False)
        self.assertIsNone(self.phone.look())
        self.assertEqual(self.phone.look_status, "offline")
        self.assertIn("not connected", self.phone.look_error)

    def test_look_preserves_consent_and_isolation_errors(self):
        cases = [
            ({"status": "denied", "errorCode": "consent_denied", "reason": "Screen sharing was declined on the phone."}, "denied", "declined"),
            ({"status": "consent_required", "errorCode": "consent_timeout", "reason": "Approve the screen-sharing prompt on your phone and try again."}, "consent_required", "Approve"),
            ({"status": "restricted", "errorCode": "sensitive_ui", "reason": "Sensitive system screens cannot be shared."}, "restricted", "Sensitive"),
            ({"status": "restricted", "errorCode": "wrong_app", "reason": "Screen sharing is limited to the authorized app."}, "restricted", "authorized app"),
            ({"status": "locked", "errorCode": "locked", "reason": "Unlock the phone first."}, "locked", "Unlock"),
        ]
        for payload, want_status, want_sub in cases:
            phone = VioletPhone(lambda _name, _args, p=payload: p)
            phone.set_connected(True)
            self.assertIsNone(phone.look())
            self.assertEqual(phone.look_status, want_status)
            self.assertIn(want_sub, phone.look_error)

    def test_one_shot_and_stop_screen_share_calls(self):
        seen = []

        def fake(_name, args):
            seen.append((args["action"], args["args"]))
            if args["action"] == "screenshot":
                return {
                    "status": "ok",
                    "imageBase64": png((10, 20, 30)),
                    "width": 360,
                    "height": 800,
                    "displayWidth": 720,
                    "displayHeight": 1600,
                    "packageName": "coin-flip",
                    "screenshotId": "violet-1",
                }
            if args["action"] == "screen_share_stop":
                return {"status": "ok", "sharing": False}
            if args["action"] == "screen_share_status":
                return {"status": "ok", "sharing": False}
            return {"status": "unsupported"}

        phone = VioletPhone(fake)
        phone.set_connected(True)
        img = phone.look(mode="once")
        self.assertIsNotNone(img)
        self.assertEqual(phone.look_error, "")
        self.assertEqual(phone.stop_screen_share(), {"status": "ok", "sharing": False})
        self.assertEqual(phone.screen_share_status(), {"status": "ok", "sharing": False})
        self.assertEqual(
            seen,
            [
                ("screenshot", {"mode": "once"}),
                ("screen_share_stop", {}),
                ("screen_share_status", {}),
            ],
        )


if __name__ == "__main__":
    unittest.main()
