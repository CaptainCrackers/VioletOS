"""Studio: Violet's look for Python apps, as a small declarative layer (DESIGN.md).

    import violet
    from studio import ui, Journal

    store = Journal("tasks", {"items": []})

    def add(text):
        store.data["items"].append({"t": text, "done": False})
        store.save()

    def view(s):
        rows = [ui.Item(it["t"], on_tap=lambda i=i: flip(i), done=it["done"]) for i, it in enumerate(s["items"])]
        return ui.Column(ui.TextField("New task", on_submit=add), *rows, ui.Label("Nothing yet", muted=True) if not rows else None)

    ui.run("Tasks", store, view)

A white page of grey tiles, one black ink, the title centred at the top, the home bar at the foot.
The first primary Button is the screen's one main action: the round black key, at a fixed place near
the foot; other buttons are grey tiles, and plain Buttons at the end of the screen sit with the key.
Tiles darken while pressed and act when the finger lifts. Buttons that throw data away (Reset,
Clear, Delete) ask once. A long screen scrolls with a drag. TextField opens a keyboard.

./build puts this module inside the app it builds, so an app looks and works the same on every
phone, whatever violet.py the phone has: it uses only the violet calls every phone with Python has
had (Screen drawing, events, save and load, home, log).
"""
import copy

import violet

W, H = 720, 1600


def rgb(r, g, b):
    return 0xFF000000 | (r << 16) | (g << 8) | b


GROUND = rgb(255, 255, 255)      # the page
TILE = rgb(240, 240, 240)        # every surface: rows, cards, buttons
TILE_DOWN = rgb(224, 224, 224)   # a tile pressed or chosen
INK = rgb(0, 0, 0)               # all words that matter
SOFT = rgb(112, 112, 112)        # secondary words
FAINT = rgb(143, 143, 143)       # hints and units
KEY = rgb(0, 0, 0)               # the round key; its label is GROUND
BAR = rgb(179, 179, 179)         # the home bar
BLACK, WHITE = INK, GROUND
# The violet module's older names, so code written for them keeps to one ink.
BACKGROUND, PANEL, MUTED, ACCENT, GREEN, RED = GROUND, TILE, SOFT, INK, INK, INK

EDGE = 40                        # margins: tiles are 640 wide
TOP = 176                        # content starts under the title
FOOT = H - 112                   # the bottom 112 px belong to the swipe home
KEY_D = 200                      # the round key's diameter
TEXT_MAX = 60                    # typed text kept short: an app keeps 4 KiB

# The phone's font draws ASCII and these; anything else would draw "?".
_DRAWN = set("‹›…•°×÷–—‘’“”↑↓€£¥±·")
_SWAP = {"←": "‹", "→": "›", "✓": "", "✔": "", "✗": "x", "✘": "x", "○": "", "●": "•", "◯": "", "−": "-", "★": "*", "☆": "*",
         "⏸": "", "▶": "", "⏹": "", "\u00a0": " ", "é": "e", "è": "e", "ê": "e", "á": "a", "à": "a",
         "ñ": "n", "ö": "o", "ü": "u", "ä": "a", "ç": "c", "≤": "<=", "≥": ">="}
_DESTRUCTIVE = ("reset", "clear", "delete", "remove", "erase", "start over", "new game")


def plain(text):
    """The text as the phone draws it: a symbol it has no glyph for is dropped or spelled, not shown as "?"."""
    out = []
    for ch in str(text):
        if ch in _SWAP:
            out.append(_SWAP[ch])
        elif " " <= ch <= "~" or ch in _DRAWN:
            out.append(ch)
    return "".join(out).strip()


def _wrap(text, max_w, size, bold=False, lines=3):
    """Words broken into lines that fit max_w at size (at most `lines`; the last ends in an ellipsis if cut)."""
    out, line = [], ""
    for word in text.split():
        trial = (line + " " + word).strip()
        if not line or violet.text_width(trial, size=size, bold=bold) <= max_w:
            line = trial
        else:
            out.append(line)
            line = word
    if line:
        out.append(line)
    if len(out) > lines:
        out = out[:lines]
        out[-1] = out[-1] + "…"
    return out or [""]


def _label_lines(w, width):
    """A Label's size and lines: its own size, on up to three lines; smaller only when a word alone is too wide."""
    size = w.size
    if violet.text_width(w.text, size=size, bold=w.bold) <= width:
        return size, [w.text]
    lines = _wrap(w.text, width, size, w.bold)
    if any(violet.text_width(l, size=size, bold=w.bold) > width for l in lines):
        sz, text = _fit(w.text, width, size, w.bold)
        return sz, [text]
    return size, lines


def _fit(text, max_w, size, bold=False):
    """The largest baked size up to size that fits max_w; at 24 the end is cut with an ellipsis."""
    for sz in (120, 88, 64, 48, 40, 32, 24):
        if sz <= size and violet.text_width(text, size=sz, bold=bold) <= max_w:
            return sz, text
    t = text
    while t and violet.text_width(t + "…", size=24, bold=bold) > max_w:
        t = t[:-1]
    return 24, t.rstrip() + "…"


# ---- Keeping data (the same slots and records as violet.Journal) ----

class Journal:
    """Crash-safe persistent state using alternating a/b slots with monotonic sequence numbers.

    A truncated or corrupted write to the active slot falls back to the last valid slot.
    """

    def __init__(self, key, default):
        self.key = key
        self._default = default
        self._slot_a = key[:10] + "_a"
        self._slot_b = key[:10] + "_b"
        self._seq = 0
        self._next_slot = 0
        self.data = self.load()

    def _copy(self, val):
        import json
        return json.loads(json.dumps(val))

    def load(self):
        best_seq = -1
        best_val = None
        best_idx = -1
        for idx, slot in enumerate((self._slot_a, self._slot_b)):
            rec = violet.load(slot, None)
            if isinstance(rec, dict) and isinstance(rec.get("seq"), int) and "data" in rec:
                if rec["seq"] > best_seq:
                    best_seq = rec["seq"]
                    best_val = rec["data"]
                    best_idx = idx
        if best_val is not None:
            self._seq = best_seq
            self._next_slot = 1 - best_idx
            if isinstance(self._default, dict) and isinstance(best_val, dict):
                # keys added to the default since this was kept
                for k, v in self._default.items():
                    if k not in best_val:
                        best_val[k] = self._copy(v)
            self.data = best_val
            return self.data
        self._seq = 0
        self._next_slot = 0
        self.data = self._copy(self._default)
        return self.data

    def save(self, value=None):
        if value is not None:
            self.data = value
        self._seq += 1
        slot = self._slot_b if self._next_slot else self._slot_a
        self._next_slot = 1 - self._next_slot
        violet.save(slot, {"seq": self._seq, "data": self.data})
        return self.data


# ---- Widgets (the names of violet.ui; unknown keywords are accepted and ignored) ----

class _Widget:
    pass


class Label(_Widget):
    """Words. muted=True: secondary, in grey. Regular weight; bold only for a title."""

    def __init__(self, text, size=32, color=None, bold=False, muted=False, center=True, **_):
        self.text = plain(text)
        self.size = max(24, int(size or 32))
        self.color = SOFT if muted else (INK if color is None else color)
        self.bold = bold
        self.center = center


class BigNumber(_Widget):
    """The one figure that is the point of the screen: large, regular, black."""

    def __init__(self, text, color=INK, **_):
        self.text = plain(text)
        self.color = color


class Button(_Widget):
    """A grey tile button. primary=True: the screen's one main action, the round black key."""

    def __init__(self, label, on_tap=None, primary=False, confirm=None, bg=None, ink=None, height=126, size=40, **_):
        self.label = plain(label)
        self.on_tap = on_tap
        self.primary = primary
        self.confirm = confirm
        self.bg = bg
        self.ink = ink
        self.height = max(120, int(height or 126))
        self.size = size or 40


class Item(_Widget):
    """A row of a list: words at the left (struck through and grey when done), a value at the right."""

    def __init__(self, text, on_tap=None, done=False, value="", note="", **_):
        self.text = plain(text)
        self.value = plain(value)
        self.note = plain(note)
        self.on_tap = on_tap
        self.done = done
        self.height = 172 if self.note else 140


class TextField(_Widget):
    """A tile to type into: a tap opens the keyboard; on_submit(text) runs on Done.
    number=True: a number pad, and on_submit gets an int or float."""

    def __init__(self, placeholder="", on_submit=None, value="", number=False, **_):
        self.placeholder = plain(placeholder)
        self.on_submit = on_submit
        value = plain("" if value is None else value)
        if value.endswith(".0") and value[:-2].lstrip("-").isdigit():
            value = value[:-2]                  # 15.0 reads as 15
        self.value = value
        self.number = number
        self.height = 140


class Spacer(_Widget):
    def __init__(self, height=24, **_):
        self.height = int(height)


class Canvas(_Widget):
    """Free drawing: draw_fn(scr, x, y, w, h). on_tap() or on_tap(x, y), x and y inside the canvas."""

    def __init__(self, height, draw_fn=None, on_tap=None, **_):
        self.height = int(height)
        self.draw_fn = draw_fn
        self.on_tap = on_tap


class Card(_Widget):
    """A grey tile holding words and figures."""

    def __init__(self, *children, gap=16, **_):
        self.children = [c for c in _flat(children) if c is not None]
        self.gap = gap


class Row(_Widget):
    def __init__(self, *children, gap=16, **_):
        self.children = [c for c in _flat(children) if c is not None]
        self.gap = gap
        # three or more buttons with a mark each (a board, a keypad) are square cells
        cells = len(self.children) >= 3 and all(isinstance(c, Button) and len(c.label) <= 2 for c in self.children)
        for c in self.children:
            if isinstance(c, Button):
                c.cell = cells


def _square(button, width):
    """A board or keypad cell's height: as tall as it is wide (up to 200)."""
    return min(width, 200) if getattr(button, "cell", False) and width >= 120 else 0


class Column(_Widget):
    def __init__(self, *children, gap=16, **_):
        self.children = [c for c in _flat(children) if c is not None]
        self.gap = gap


class Page(_Widget):
    """A second screen: its own title and the back chevron at the top left; back() goes back."""

    def __init__(self, title, *children, back=None, **_):
        self.title = plain(title)
        self.child = Column(*children)
        self.back = back


def _flat(children):
    for c in children:
        if isinstance(c, (list, tuple)):
            yield from _flat(c)
        elif isinstance(c, (str, int, float)):
            yield Label(c)
        else:
            yield c


def _arity(fn):
    try:
        code = fn.__code__
    except AttributeError:
        # a builtin (list.append), functools.partial or callable object: ask its signature
        try:
            import inspect
            ps = inspect.signature(fn).parameters.values()
        except (TypeError, ValueError, ImportError):
            return 9
        if any(p.kind == p.VAR_POSITIONAL for p in ps):
            return 9
        return sum(1 for p in ps if p.kind in (p.POSITIONAL_ONLY, p.POSITIONAL_OR_KEYWORD) and p.default is p.empty)
    n = code.co_argcount - (1 if hasattr(fn, "__self__") else 0)
    if code.co_flags & 0x04:
        return 9
    return n - len(fn.__defaults__ or ())


def _call(fn, *args):
    """Call fn with as many of args as it takes (a lambda with no arguments is fine)."""
    if fn is None:
        return
    need = _arity(fn)
    return fn(*args[:need]) if need < len(args) else fn(*args)


# ---- Layout ----

def _measure(w, width):
    if isinstance(w, Label):
        sz, lines = _label_lines(w, width)
        return max(40, int(sz * 1.35) * len(lines))
    if isinstance(w, BigNumber):
        sz, _ = _fit(w.text, width, 120)
        return int(sz * 1.3)
    if isinstance(w, (Item, TextField, Spacer, Canvas)):
        return w.height
    if isinstance(w, Button):
        return _square(w, width) or w.height
    if isinstance(w, Card):
        hs = [_measure(c, width - 80) for c in w.children]
        return 64 + sum(hs) + w.gap * max(0, len(hs) - 1)
    if isinstance(w, Row):
        n = max(1, len(w.children))
        cw = (width - w.gap * (n - 1)) // n
        return max((_measure(c, cw) for c in w.children), default=0)
    if isinstance(w, Column):
        total = 0
        for i, c in enumerate(w.children):
            if i:
                total += _gap(w, i)
            total += _measure(c, width)
        return total
    if isinstance(w, Page):
        return _measure(w.child, width)
    return 0


def _gap(col, i):
    a, b = col.children[i - 1], col.children[i]
    return 2 if isinstance(a, Item) and isinstance(b, Item) else col.gap


def _tidy(w, title, found):
    """Take the first primary Button out (it becomes the key), make later ones plain tiles, and drop
    words that only repeat: a Label that is the title, a Label repeated at the start of the next figure."""
    if isinstance(w, Button) and w.primary:
        if not found:
            found.append(w)
            return None
        w = copy.copy(w)
        w.primary = False
        return w
    if isinstance(w, Page):
        w = copy.copy(w)
        w.child = _tidy(w.child, w.title or title, found) or Column()
        return w
    kids = getattr(w, "children", None)
    if kids is None:
        return w
    w = copy.copy(w)                 # the app may build its widgets once: change only copies
    kept = []
    for c in kids:
        c = _tidy(c, title, found)
        if c is None:
            continue
        if isinstance(c, Label) and c.text and c.text.lower() == title.lower():
            continue
        if isinstance(c, BigNumber) and kept and isinstance(kept[-1], Label) and kept[-1].text:
            lead = kept[-1].text
            if c.text.lower().startswith(lead.lower() + " ") and len(c.text) > len(lead) + 1:
                c = copy.copy(c)
                c.text = c.text[len(lead) + 1:].lstrip(": ")
        kept.append(c)
    w.children = kept
    return w


def _dock(root, key):
    """Plain Buttons at the end of the screen (one or two, or a Row of them) sit with the key: the key
    a little higher and the tiles under it, as in Tally."""
    if key is None or not isinstance(root, Column) or not root.children:
        return []
    last = root.children[-1]
    tiles = []
    if isinstance(last, Row) and last.children and all(isinstance(c, Button) for c in last.children) and len(last.children) <= 3:
        tiles = list(last.children)
        root.children.pop()
    else:
        while root.children and isinstance(root.children[-1], Button) and len(tiles) < 2:
            tiles.insert(0, root.children.pop())
    return tiles


class _Hit:
    def __init__(self, x, y, w, h, fn, round_=False, widget=None):
        self.x, self.y, self.w, self.h, self.fn, self.round, self.widget = x, y, w, h, fn, round_, widget
        self.at = (x, y)            # where its widget was drawn, before any clipping

    @property
    def label(self):
        """What a person reads on it (for tests): a button's label, an item's text, a field's placeholder."""
        w = self.widget
        if isinstance(w, str):
            return w
        return getattr(w, "label", None) or getattr(w, "text", None) or getattr(w, "placeholder", None) or ""

    def inside(self, px, py):
        if self.round:
            cx, cy, r = self.x + self.w // 2, self.y + self.h // 2, self.w // 2
            return (px - cx) ** 2 + (py - cy) ** 2 <= r * r
        return self.x <= px < self.x + self.w and self.y <= py < self.y + self.h


def targets():
    """The screen's tap targets as {label: (x, y, w, h)}, for tests that tap by name."""
    run = _Runner.current
    return {h.label: (h.x, h.y, h.w, h.h) for h in (run.hits if run else [])}


class _UI:
    Label = Label
    BigNumber = BigNumber
    Button = Button
    Item = Item
    TextField = TextField
    Spacer = Spacer
    Canvas = Canvas
    Card = Card
    Row = Row
    Column = Column
    Page = Page

    def run(self, title, state, view_fn, tick=None, bg=None, **_):
        """Run the app. view_fn(data) gives the screen's widgets; it runs again after every tap.
        tick: a function run once a second (then the screen is drawn again), or a number of seconds."""
        _Runner(plain(title), state, view_fn, tick).loop()


ui = _UI()


class _Runner:
    current = None

    def __init__(self, title, state, view_fn, tick):
        _Runner.current = self
        self.title = title
        self.state = state
        self.view_fn = view_fn
        self.tick_fn = tick if callable(tick) else None
        self.timeout = 1.0 if callable(tick) else tick
        self.s = violet.Screen()
        self.hits = []
        self.pressed = None
        self.armed = None           # a Button that asks "Tap again" before it acts
        self.kb = None              # the keyboard while one is open
        self.scroll = 0
        self.max_scroll = 0
        self.drag = None            # (start y, start scroll) while a finger is down
        self.dragging = False
        self.page_key = None
        self.content = (TOP, FOOT)
        # phones imaged before 2 December have no swipe home: give them a way out
        self.home_key = not hasattr(violet, "ui")

    def data(self):
        st = self.state
        return st.data if hasattr(st, "data") and not isinstance(st, dict) else st

    # -- drawing --

    def draw(self):
        s = self.s
        self.hits = []
        if self.kb is not None:
            self.kb.draw(s, self.hits, self.pressed)
            _home_bar(s)
            s.show()
            return
        root = self.view_fn(self.data())
        if root is None:
            root = Column()
        elif not isinstance(root, (Column, Page)):
            root = Column(root)
        title, back = self.title, None
        if isinstance(root, Page):
            title, back = root.title or self.title, root.back
        if (title, back is None) != self.page_key:
            self.scroll, self.page_key = 0, (title, back is None)
        found = []
        root = _tidy(root, title, found)
        key = found[0] if found else None
        if key is not None and not _key_fits(key.label):
            key = copy.copy(key)
            key.primary = False          # too long for the round key: a plain tile in its place
            body = root.child if isinstance(root, Page) else root
            body.children.append(key)
            key = None
        body = root.child if isinstance(root, Page) else root
        tiles = _dock(body, key)
        if key is None:
            bottom = FOOT - 24
            key_cy = None
        elif tiles:
            key_cy, bottom = 1080, 1080 - KEY_D // 2 - 40
        else:
            key_cy, bottom = 1340, 1340 - KEY_D // 2 - 40
        self.content = (TOP, bottom)

        s.fill(GROUND)
        width = W - 2 * EDGE
        content_h = _measure(root, width)
        area = bottom - TOP
        self.max_scroll = max(0, content_h - area)
        self.scroll = min(max(0, self.scroll), self.max_scroll)
        _render(s, root, EDGE, TOP - self.scroll, width, GROUND, self.hits, self)
        if self.max_scroll:
            # what scrolled under the title or past the end is covered again, and a thin mark says where you are
            s.rect(0, 0, W, TOP - 8, GROUND)
            s.rect(0, bottom + 8, W, H - bottom - 8, GROUND)
            shown = []
            for h in self.hits:      # only the part of a row that shows takes a tap
                y0, y1 = max(h.y, TOP - 8), min(h.y + h.h, bottom + 8)
                if y1 > y0:
                    h.y, h.h = y0, y1 - y0
                    shown.append(h)
            self.hits = shown
            knob = max(60, area * area // max(1, content_h))
            ky = TOP + (area - knob) * self.scroll // max(1, self.max_scroll)
            s.rect(W - 16, ky, 6, knob, TILE_DOWN, radius=3)
        _title(s, title)
        if back is not None:
            _chevron(s, self._down("back"))
            self.hits.append(_Hit(16, 60, 128, 120, back, widget="back"))
        elif self.home_key:
            _chevron(s, self._down("home"))
            self.hits.append(_Hit(16, 60, 128, 120, violet.home, widget="home"))
        if key is not None:
            self._draw_key(key, key_cy)
        if tiles:
            n = len(tiles)
            tw = (width - 16 * (n - 1)) // n
            for i, b in enumerate(tiles):
                _render(s, b, EDGE + i * (tw + 16), 1260, tw, GROUND, self.hits, self)
        _home_bar(s)
        s.show()

    def _down(self, widget, x=None, y=None):
        """Is this pressed? Widgets are made again on every draw, so a widget is matched by its place."""
        p = self.pressed
        if p is None:
            return False
        if isinstance(widget, str):
            return p.widget == widget
        return p.widget is widget or (type(p.widget) is type(widget) and p.x == x and p.y == y)

    def _draw_key(self, key, cy):
        s = self.s
        cx = W // 2
        r = KEY_D // 2 - (6 if self._down(key, cx - KEY_D // 2, cy - KEY_D // 2) else 0)
        s.rect(cx - KEY_D // 2, cy - KEY_D // 2, KEY_D, KEY_D, GROUND)
        s.circle(cx, cy, r, KEY)
        label = key.label
        if _same(self.armed, key, cx - KEY_D // 2, cy - KEY_D // 2):
            label = "Sure?"
        sz, text = _fit(label, 2 * r - 28, 64)
        s.text_center(cx - r, cy - s.line_height(sz) // 2, 2 * r, text, size=sz, color=GROUND, bg=KEY)
        self.hits.append(_Hit(cx - KEY_D // 2, cy - KEY_D // 2, KEY_D, KEY_D, key, round_=True, widget=key))

    # -- events --

    def loop(self):
        self.draw()
        events = violet.events(timeout=self.timeout) if self.timeout else violet.events()
        for e in events:
            if e is None:
                if self.tick_fn is not None and self.kb is None:
                    self.tick_fn()
                if self.pressed is None and self.drag is None:
                    self.draw()
            elif e.focus:
                self.pressed, self.drag, self.dragging, self.armed = None, None, False, None
                self.draw()
            elif e.down:
                if e.y >= FOOT and self.kb is None:
                    continue            # the swipe home starts here
                self.drag, self.dragging = (e.y, self.scroll), False
                self.pressed = next((h for h in reversed(self.hits) if h.inside(e.x, e.y)), None)
                if self.pressed is not None:
                    self.draw()
                elif self.armed is not None:
                    self.armed = None       # a tap somewhere else: it does not ask any more
                    self.draw()
            elif e.kind == "move" and self.drag is not None:
                dy = e.y - self.drag[0]
                if self.max_scroll and self.kb is None and (self.dragging or abs(dy) > 24):
                    self.dragging = True
                    self.pressed = None
                    self.scroll = self.drag[1] - dy
                    self.draw()
            elif e.kind == "up":
                hit, self.pressed = self.pressed, None
                was_drag, self.drag, self.dragging = self.dragging, None, False
                if hit is not None and not was_drag and hit.inside(e.x, e.y):
                    self.fire(hit, e)
                self.draw()

    def fire(self, hit, e):
        target = hit.fn
        if isinstance(target, Button):
            b = target
            asks = b.confirm is not False and (b.confirm or b.label.lower().startswith(_DESTRUCTIVE))
            if asks and not _same(self.armed, b, *hit.at):
                self.armed = (b.label,) + hit.at
                return
            self.armed = None
            _call(b.on_tap)
            return
        self.armed = None
        if isinstance(target, TextField):
            self.kb = _Keyboard(self, target)
            return
        if hit.widget == "canvas":
            _call(target, e.x - hit.x, e.y - hit.y)
            return
        _call(target)


def _same(armed, b, x, y):
    """Is this button, at this place, the one waiting for a second tap?"""
    return armed is not None and b is not None and armed == (b.label, x, y)


def _key_fits(label):
    return bool(label) and violet.text_width(label, size=48) <= KEY_D - 28


def _title(s, title):
    sz, text = _fit(title, 480, 32)
    s.text_center(120, 96, 480, text, size=sz, color=INK, bg=GROUND)


def _chevron(s, down=False):
    s.rect(24, 76, 88, 88, TILE_DOWN if down else TILE, radius=38)
    s.line(75, 106, 61, 120, INK, width=4)
    s.line(61, 120, 75, 134, INK, width=4)


def _home_bar(s):
    s.rect(312, 1588, 96, 4, BAR, radius=2)


def _render(s, w, x, y, width, bg, hits, run):
    """Draw w at x, y in width; returns its height."""
    if isinstance(w, Label):
        sz, lines = _label_lines(w, width)
        step = int(sz * 1.35)
        h = max(40, step * len(lines))
        ty = y + (h - step * len(lines)) // 2 + (step - s.line_height(sz, w.bold)) // 2
        for i, text in enumerate(lines):
            if w.center:
                s.text_center(x, ty + i * step, width, text, size=sz, color=w.color, bold=w.bold, bg=bg)
            else:
                s.text(x, ty + i * step, text, size=sz, color=w.color, bold=w.bold, bg=bg)
        return h
    if isinstance(w, BigNumber):
        sz, text = _fit(w.text, width, 120)
        h = int(sz * 1.3)
        s.text_center(x, y + (h - s.line_height(sz)) // 2, width, text, size=sz, color=w.color, bg=bg)
        return h
    if isinstance(w, Button):
        down = run._down(w, x, y)
        base = TILE if bg != TILE else GROUND
        fill = TILE_DOWN if down else base
        h = _square(w, width) or w.height
        s.rect(x, y, width, h, fill, radius=38)
        label = ("Tap again to " + w.label.lower()) if _same(run.armed, w, x, y) else w.label
        big = 64 if h > w.height else 40
        sz, text = _fit(label, width - 32, big if label == w.label else 32)
        s.text_center(x, y + (h - s.line_height(sz)) // 2, width, text, size=sz, color=INK, bg=fill)
        if w.on_tap is not None:
            hits.append(_Hit(x, y, width, h, w, widget=w))
        return h
    if isinstance(w, Item):
        fill = TILE_DOWN if run._down(w, x, y) else TILE
        s.rect(x, y, width, w.height, fill, radius=46)
        right = w.value
        rw = violet.text_width(right, size=32) if right else 0
        avail = width - 80 - (rw + 32 if rw else 0) - (56 if w.done else 0)
        sz, text = _fit(w.text, avail, 40)
        color = SOFT if w.done else INK
        tx = x + 40
        if w.done:
            # a drawn tick: the font has none
            cy = y + w.height // 2
            s.line(tx, cy, tx + 12, cy + 12, INK, width=5)
            s.line(tx + 12, cy + 12, tx + 34, cy - 14, INK, width=5)
            tx += 56
        if w.note:
            s.text(tx, y + 34, text, size=sz, color=color, bg=fill)
            nsz, note = _fit(w.note, avail, 24)
            s.text(tx, y + 102, note, size=nsz, color=SOFT, bg=fill)
        else:
            s.text(tx, y + (w.height - s.line_height(sz)) // 2, text, size=sz, color=color, bg=fill)
        if right:
            s.text(x + width - 40 - rw, y + (w.height - s.line_height(32)) // 2, right, size=32, color=SOFT, bg=fill)
        if w.on_tap is not None:
            hits.append(_Hit(x, y, width, w.height, w.on_tap, widget=w))
        return w.height
    if isinstance(w, TextField):
        fill = TILE_DOWN if run._down(w, x, y) else TILE
        s.rect(x, y, width, w.height, fill, radius=46)
        mid = y + w.height // 2
        if w.value:
            # a field that holds something reads as a row: its name at the left, the value at the right
            vsz, value = _fit(w.value, width // 2 - 40, 48)
            vw = violet.text_width(value, size=vsz)
            s.text(x + width - 40 - vw, mid - s.line_height(vsz) // 2, value, size=vsz, color=INK, bg=fill)
            if w.placeholder:
                nsz, name = _fit(w.placeholder, width - 120 - vw, 32)
                s.text(x + 40, mid - s.line_height(nsz) // 2, name, size=nsz, color=SOFT, bg=fill)
        else:
            sz, text = _fit(w.placeholder or "Type here", width - 140, 40)
            s.text(x + 40, mid - s.line_height(sz) // 2, text, size=sz, color=FAINT, bg=fill)
            # a drawn plus at the right says a tap adds by typing
            px = x + width - 70
            s.line(px - 16, mid, px + 16, mid, INK, width=4)
            s.line(px, mid - 16, px, mid + 16, INK, width=4)
        hits.append(_Hit(x, y, width, w.height, w, widget=w))
        return w.height
    if isinstance(w, Spacer):
        return w.height
    if isinstance(w, Canvas):
        if w.draw_fn is not None:
            w.draw_fn(s, x, y, width, w.height)
        if w.on_tap is not None:
            hits.append(_Hit(x, y, width, w.height, w.on_tap, widget="canvas"))
        return w.height
    if isinstance(w, Card):
        h = _measure(w, width)
        s.rect(x, y, width, h, TILE, radius=46)
        cy = y + 32
        for i, c in enumerate(w.children):
            if i:
                cy += w.gap
            cy += _render(s, c, x + 40, cy, width - 80, TILE, hits, run)
        return h
    if isinstance(w, Row):
        n = max(1, len(w.children))
        cw = (width - w.gap * (n - 1)) // n
        tall = 0
        for i, c in enumerate(w.children):
            tall = max(tall, _render(s, c, x + i * (cw + w.gap), y, cw, bg, hits, run))
        return tall
    if isinstance(w, Column):
        cy = y
        for i, c in enumerate(w.children):
            if i:
                cy += _gap(w, i)
            cy += _render(s, c, x, cy, width, bg, hits, run)
        return cy - y
    if isinstance(w, Page):
        return _render(s, w.child, x, y, width, bg, hits, run)
    return 0


# ---- The keyboard ----

_LETTERS = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
_SYMBOLS = ["1234567890", "-/:;()&@\"", ".,?!'+%"]


class _Keyboard:
    """Typing for a TextField, drawn over the whole screen: the field at the top, keys under it."""

    def __init__(self, run, field):
        self.run = run
        self.field = field
        self.text = field.value if not field.number else ""
        self.shift = not self.text
        self.symbols = False

    def finish(self, ok):
        self.run.kb = None
        if not ok:
            return
        t = self.text.strip()
        if self.field.number:
            if not t or t in ("-", ".", "-."):
                return
            try:
                value = float(t) if "." in t else int(t)
            except ValueError:
                return
            _call(self.field.on_submit, value)
        elif t:
            _call(self.field.on_submit, t)

    def type(self, ch):
        if self.field.number:
            if (ch == "." and "." in self.text) or len(self.text) >= 12:
                return
            self.text += ch
            return
        if len(self.text) < TEXT_MAX:
            self.text += ch.upper() if self.shift else ch
            self.shift = False

    def back(self):
        self.text = self.text[:-1]

    def _sign(self):
        self.text = self.text[1:] if self.text.startswith("-") else "-" + self.text

    def draw(self, s, hits, pressed):
        s.fill(GROUND)
        down = pressed.widget if pressed is not None else None
        _title(s, self.field.placeholder or "Type")
        _chevron(s, down == "cancel")
        hits.append(_Hit(16, 60, 128, 120, lambda: self.finish(False), widget="cancel"))
        s.rect(EDGE, 220, W - 2 * EDGE, 160, TILE, radius=46)
        shown = self.text
        while shown and violet.text_width(shown, size=48) > W - 2 * EDGE - 110:
            shown = shown[1:]
        if shown != self.text:
            shown = "…" + shown
        tx, ty = EDGE + 40, 300 - s.line_height(48) // 2
        if shown:
            tx += s.text(tx, ty, shown, size=48, color=INK, bg=TILE)
        else:
            s.text(tx, ty, "0" if self.field.number else (self.field.placeholder or "Type here"), size=48, color=FAINT, bg=TILE)
        s.rect(tx + 4, 264, 4, 72, INK)

        def key(box, label, fn, tag, size=40, dark=False):
            x, y, w, h = box
            fill = KEY if dark else (TILE_DOWN if down == tag or tag == "shift-on" else TILE)
            s.rect(x, y, w, h, fill, radius=24)
            sz, text = _fit(label, w - 8, size)
            s.text_center(x, y + (h - s.line_height(sz)) // 2, w, text, size=sz, color=GROUND if dark else INK, bg=fill)
            hits.append(_Hit(x, y, w, h, fn, widget=tag))

        if self.field.number:
            kw, kh, gap = (W - 2 * EDGE - 32) // 3, 132, 16
            for r, row in enumerate(("123", "456", "789", ".0<")):
                for c, ch in enumerate(row):
                    box = (EDGE + c * (kw + gap), 440 + r * (kh + gap), kw, kh)
                    if ch == "<":
                        key(box, "Delete", self.back, "del", size=32)
                    else:
                        key(box, ch, (lambda ch=ch: self.type(ch)), "k" + ch, size=48)
            yd = 440 + 4 * (kh + gap) + 24
            key((EDGE, yd, kw, 126), "+/-", self._sign, "sign", size=40)
            key((EDGE + kw + gap, yd, W - 2 * EDGE - kw - gap, 126), "Done", lambda: self.finish(True), "done", dark=True)
            return
        rows = _SYMBOLS if self.symbols else _LETTERS
        kw, kh, gap = 60, 120, 4
        y = 440
        for r, row in enumerate(rows):
            n = len(row)
            x0 = EDGE + 108 if r == 2 else (W - (n * kw + (n - 1) * gap)) // 2
            for c, ch in enumerate(row):
                label = ch.upper() if (self.shift and not self.symbols) else ch
                key((x0 + c * (kw + gap), y, kw, kh), label, (lambda ch=ch: self.type(ch)), "k" + ch)
            if r == 2:
                if not self.symbols:
                    key((EDGE, y, 100, kh), "Shift", self._toggle_shift, "shift" if not self.shift else "shift-on", size=24)
                end = x0 + n * (kw + gap)
                key((end, y, W - EDGE - end, kh), "Delete", self.back, "del", size=24)
            y += kh + 16
        key((EDGE, y, 140, 126), "abc" if self.symbols else "123", self._toggle_symbols, "sym", size=32)
        key((EDGE + 156, y, W - 2 * EDGE - 156 - 196, 126), "space", (lambda: self.type(" ")), "space", size=32)
        key((W - EDGE - 180, y, 180, 126), "Done", lambda: self.finish(True), "done", dark=True)

    def _toggle_shift(self):
        self.shift = not self.shift

    def _toggle_symbols(self):
        self.symbols = not self.symbols
