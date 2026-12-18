"""Independent behavioral, UI-invariant, persistence, and crash-recovery judge for Python VioletOS apps."""
from __future__ import annotations

import os
import random
import runpy
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from catalog import AppSpec, BY_NAME  # noqa: E402


class _InjectedCrash(BaseException):
    pass


def _check_ui(spec: AppSpec, frame: tuple[list[tuple[str, int, int, int, int]], dict[str, tuple[int, int, int, int]]], expected: str) -> None:
    labels, boxes = frame
    words = [lbl[0] for lbl in labels]
    # studio shows "Count" over "0" for Label("Count") + BigNumber("Count 0"): two labels in a row count too
    if expected not in words and not any(f"{a} {b}" == expected for a, b in zip(words, words[1:])):
        raise AssertionError(f"expected status {expected!r}; visible={words}")
    if "‹ Home" in boxes or "< Home" in boxes:
        raise AssertionError("an old '< Home' button: apps go home with the swipe up (DESIGN.md)")
    for btn in spec.buttons:
        if btn not in boxes:
            raise AssertionError(f"missing button {btn!r}; buttons={list(boxes)}")
        x, y, w, h = boxes[btn]
        if not (0 <= x and x + w <= 720 and 0 <= y and y + h <= 1600):
            raise AssertionError(f"button {btn!r} out of bounds: {(x, y, w, h)}")
        if h < 100:
            raise AssertionError(f"button {btn!r} too short ({h}px < 100px)")
    # Check non-overlap among app buttons
    items = [(k, boxes[k]) for k in spec.buttons]
    for i in range(len(items)):
        n1, (x1, y1, w1, h1) = items[i]
        for j in range(i + 1, len(items)):
            n2, (x2, y2, w2, h2) = items[j]
            if x1 < x2 + w2 and x2 < x1 + w1 and y1 < y2 + h2 and y2 < y1 + h1:
                raise AssertionError(f"overlapping buttons {n1!r} and {n2!r}: {(x1,y1,w1,h1)} vs {(x2,y2,w2,h2)}")
    for word, x, y, tw, _size in labels:
        if x < -2 or x + tw > 722 or y < 0 or y >= 1600:
            raise AssertionError(f"clipped label {word!r} at x={x}, y={y}, w={tw}")


def judge_python(spec: AppSpec, work: Path) -> tuple[bool, str]:
    pylib = work / "pylib"
    if str(pylib) not in sys.path:
        sys.path.insert(0, str(pylib))
    os.environ["VIOLET_FAKE"] = "1"

    # Check manifest capabilities if required
    manifest_path = work / "python" / spec.name / "manifest.txt"
    if spec.caps:
        if not manifest_path.is_file():
            return False, f"Missing manifest.txt for caps {spec.caps}"
        mtxt = manifest_path.read_text()
        for cap in spec.caps:
            if cap not in mtxt:
                return False, f"manifest.txt missing required capability {cap!r}"

    import importlib
    import violet
    importlib.reload(violet)

    real_save = violet.save
    real_screen = violet.Screen
    real_events = violet.events
    real_beep = violet.beep
    real_play = violet.play
    real_https = getattr(violet, "https_request", None)

    fault = [False]
    frames: list = []
    finished: list = []
    seq: list[str] = []
    state = spec.init_state()

    def hooked_save(k, v):
        if fault[0]:
            fault[0] = False
            data_dir = Path(os.environ["VIOLET_FAKE_DATA"])
            (data_dir / violet._file(k)).write_text('{"truncated":')
            raise _InjectedCrash()
        return real_save(k, v)

    def no_audio(*_a, **_kw):
        if not spec.allow_audio:
            raise AssertionError("audio prohibited for silent app")

    def fake_https(*_a, **_kw):
        if spec.http_fixture is not None:
            return (200, spec.http_fixture.encode("utf-8"))
        raise OSError("offline test stub")

    class Display(real_screen):
        def fill(self, *a, **kw):
            self._labels = []
            self._boxes = {}
            return super().fill(*a, **kw)

        def text(self, x, y, s, size=40, color=violet.INK, bold=False, bg=None):
            if not hasattr(self, "_labels"):
                self._labels = []
            self._labels.append((str(s), int(x), int(y), violet.text_width(str(s), size, bold), size))
            return super().text(x, y, s, size, color, bold, bg)

        def button(self, x, y, w, h, label, *a, **kw):
            if not hasattr(self, "_boxes"):
                self._boxes = {}
            self._boxes[str(label)] = (int(x), int(y), int(w), int(h))
            return super().button(x, y, w, h, label, *a, **kw)

        def show(self, *a, **kw):
            boxes = dict(getattr(self, "_boxes", {}))
            studio = sys.modules.get("studio")
            if studio is not None and hasattr(studio, "targets"):
                boxes.update(studio.targets())   # studio draws its own tiles, not Screen.button
            frames.append((list(getattr(self, "_labels", [])), boxes))
            return super().show(*a, **kw)

    def hooked_events(*_a, **_kw):
        yield violet.Event("focus", value=1)
        if not frames:
            raise AssertionError("app did not draw/show on startup/focus")
        _check_ui(spec, frames[-1], spec.status_fn(state))
        for action in seq:
            _, boxes = frames[-1]
            if action == "__outside__":
                x, y = 715, 1590
            else:
                if action not in boxes:
                    raise AssertionError(f"cannot tap missing button {action!r}")
                bx, by, bw, bh = boxes[action]
                x, y = bx + bw // 2, by + bh // 2
            yield violet.Event("down", x, y)
            yield violet.Event("up", x, y)
            if any(w.startswith("Tap again") or w == "Sure?" for w, *_ in frames[-1][0]):
                # studio asks once before Reset, Clear or Delete: confirm it
                yield violet.Event("down", x, y)
                yield violet.Event("up", x, y)
            if action != "__outside__":
                spec.step_fn(state, action)
            _check_ui(spec, frames[-1], spec.status_fn(state))
        finished.append(True)

    violet.save = hooked_save
    violet.Screen = Display
    violet.events = hooked_events
    violet.beep = no_audio
    violet.play = no_audio
    if real_https is not None:
        violet.https_request = fake_https

    packaged = work / "target" / "python" / spec.name
    if spec.caps and packaged.is_file():
        raw_pkg = packaged.read_bytes()
        if not raw_pkg.endswith(b"VMF1"):
            return False, "Packaged Python app missing VMF1 manifest trailer"
    # Always execute main.py directly (packaged file appends binary VMF1 manifest trailer for the phone)
    script = work / "python" / spec.name / "main.py"

    def launch(actions: tuple[str, ...] | list[str], crash: bool = False):
        nonlocal seq
        seq = list(actions)
        frames.clear()
        finished.clear()
        fault[0] = crash
        try:
            runpy.run_path(str(script), run_name="__main__")
        except _InjectedCrash:
            if not crash:
                raise AssertionError("unexpected crash")
            return
        if crash:
            raise AssertionError("fault injection never reached violet.save")
        if not finished:
            raise AssertionError("event loop did not consume all scripted taps")

    try:
        with tempfile.TemporaryDirectory(dir=work / "tmp" if (work / "tmp").is_dir() else None) as d:
            os.environ["VIOLET_FAKE_DATA"] = d
            # 1. Cold start
            launch(())
            # 2. Run scripted sessions (testing persistence across relaunches)
            for idx, sess in enumerate(spec.sessions):
                if idx > 0 and not spec.persistent:
                    # Non-persistent transient flags (like playing/running) reset on relaunch
                    if "playing" in state:
                        state["playing"] = False
                    if "running" in state:
                        state["running"] = False
                    if "on" in state:
                        state["on"] = False
                launch(list(sess) + ["__outside__"])
            # 3. Crash-safe torn-write recovery for Tier 3 apps
            if spec.crash_safe:
                pre_crash = {k: (list(v) if isinstance(v, list) else v) for k, v in state.items()}
                launch([spec.buttons[0]], crash=True)
                state = pre_crash
                launch(())
                launch([spec.buttons[0]])
            # 4. Relaunch check
            if spec.persistent:
                launch(())
            # 5. Short randomized fuzz sequence
            rng = random.Random(hash(spec.name) & 0xFFFF)
            fuzz = [rng.choice(list(spec.buttons) + ["__outside__"]) for _ in range(6)]
            launch(fuzz)
        return True, "PASS Python behavior, UI invariants, persistence" + (", crash recovery" if spec.crash_safe else "")
    except Exception as exc:
        return False, f"FAIL {type(exc).__name__}: {exc}"
    finally:
        violet.save = real_save
        violet.Screen = real_screen
        violet.events = real_events
        violet.beep = real_beep
        violet.play = real_play
        if real_https is not None:
            violet.https_request = real_https


if __name__ == "__main__":
    if len(sys.argv) < 3:
        raise SystemExit("usage: judge_py.py APP_NAME WORKSPACE_DIR")
    ok, msg = judge_python(BY_NAME[sys.argv[1]], Path(sys.argv[2]))
    print(msg)
    sys.exit(0 if ok else 1)
