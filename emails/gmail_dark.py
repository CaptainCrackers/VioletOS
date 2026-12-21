#!/usr/bin/env python3
"""Keep the light-on-slate text light in the Gmail app's dark mode.

The Gmail app (iOS, and Android on some accounts) inverts every colour written in an email,
but not images. Our slate paper is an image, so the white text turned near-black on dark paper.

Fix (Rémi Parmentier's blend-mode method): each block of light text is wrapped in
  <span class="gs"><span class="gd"> ... </span></span>
with, in <style>, rules that only Gmail matches (it puts <u></u> before the .body element):
  u+.body .gs{background:#000;mix-blend-mode:screen}
  u+.body .gd{background:#000;mix-blend-mode:difference}
Gmail inverts those #000 backgrounds to white; difference then flips the inverted text back to
light, and screen drops the box so the paper shows through. Where nothing is inverted (Gmail
light, Apple Mail, Outlook, everything else) both layers blend black, which changes nothing.

Only text is wrapped, never images or the white buttons (Gmail turns those into dark buttons
with light text, which stays readable).

    python3 gmail_dark.py file.html [file.html ...]     # edits in place; running twice is safe
"""
import re, sys
from html.parser import HTMLParser
from pathlib import Path

CSS = "u+.body .gs{background:#000;mix-blend-mode:screen}\nu+.body .gd{background:#000;mix-blend-mode:difference}\n"
OPEN = '<span class="gs" style="display:block"><span class="gd" style="display:block">'
CLOSE = "</span></span>"
LIGHT = {"#ffffff", "#fff", "#e4e8e6", "#c9d0ce", "#aeb7b5", "#f4f6f5"}
BLOCKS = {"td", "p", "h1", "h2", "h3", "li", "div", "th"}
VOID = {"br", "img", "meta", "link", "hr", "input", "col", "wbr", "source"}


def color_of(attrs):
    st = dict(attrs).get("style") or ""
    m = re.findall(r"(?:^|;)\s*color\s*:\s*(#[0-9a-fA-F]{3,6})", st)
    return m[-1].lower() if m else None


class Finder(HTMLParser):
    def __init__(self, text):
        super().__init__(convert_charrefs=False)
        self.text = text
        self.lines = [0]
        for line in text.splitlines(keepends=True):
            self.lines.append(self.lines[-1] + len(line))
        self.stack = []  # dicts: tag, color, start_end, has_text, has_block_child, bad, pill, hidden, wrapped
        self.hits = []   # (insert_open_at, insert_close_at)

    def off(self):
        ln, col = self.getpos()
        return self.lines[ln - 1] + col

    def eff(self):
        for e in reversed(self.stack):
            if e["color"]:
                return e["color"]
        return None

    def flag(self, key):
        for e in self.stack:
            e[key] = True

    def handle_starttag(self, tag, attrs):
        start = self.off()
        end = start + len(self.get_starttag_text())
        a = dict(attrs)
        if tag in ("img", "table", "v:roundrect"):
            self.flag("bad")
        if tag in VOID:
            return
        if tag in BLOCKS and self.stack:
            self.stack[-1]["block_child"] = True
            for e in self.stack:
                e["block_desc"] = True
        st = (a.get("style") or "").replace(" ", "")
        pill = (a.get("bgcolor") or "").lower() == "#ffffff" or "background-color:#ffffff" in st
        hidden = "display:none" in st
        in_pill = pill or any(e["pill"] for e in self.stack)
        in_hidden = hidden or any(e["hidden"] for e in self.stack)
        mine = 'class="gs"' in self.get_starttag_text()
        if mine and self.stack:
            self.stack[-1]["has_gs"] = True  # its parent is already wrapped: leave it as is
        already = mine or any(e["gs"] for e in self.stack)
        self.stack.append(dict(tag=tag, color=color_of(attrs), end=end, text=False, block_child=False,
                               block_desc=False, bad=False, pill=in_pill, hidden=in_hidden, gs=already, has_gs=False))

    def handle_startendtag(self, tag, attrs):
        if tag in ("img",):
            self.flag("bad")

    def handle_endtag(self, tag):
        if tag in VOID or not self.stack:
            return
        # pop to the matching tag
        idx = max((i for i, e in enumerate(self.stack) if e["tag"] == tag), default=None)
        if idx is None:
            return
        pos = self.off()
        while len(self.stack) > idx:
            e = self.stack.pop()
            col = e["color"] or self.eff()
            if (e["tag"] in BLOCKS and e["text"] and not e["bad"] and not e["block_desc"] and not e["pill"]
                    and not e["hidden"] and not e["gs"] and not e["has_gs"] and col in LIGHT):
                self.hits.append((e["end"], pos))

    def handle_data(self, data):
        if data.replace("\xa0", " ").strip() and self.stack:
            for e in self.stack:
                e["text"] = True

    def handle_entityref(self, name):
        if name != "nbsp":  # a spacer cell holding &nbsp; is not text
            self.handle_data("x")

    def handle_charref(self, name):
        if name not in ("160", "xa0", "xA0"):
            self.handle_data("x")


def fix(path):
    t = Path(path).read_text()
    if "u+.body .gs{" not in t:
        t = t.replace("u+.body a{color:inherit;text-decoration:none}",
                      "u+.body a{color:inherit;text-decoration:none}\n" + CSS.rstrip("\n"), 1)
        assert "u+.body .gs{" in t, f"{path}: no style hook"
    f = Finder(t)
    f.feed(t)
    f.close()
    # a block holding text next to an unwrapped block child: report, do not guess
    for a, b in sorted(f.hits, reverse=True):
        t = t[:a] + OPEN + t[a:b] + CLOSE + t[b:]
    Path(path).write_text(t)
    return len(f.hits)


if __name__ == "__main__":
    for p in sys.argv[1:]:
        print(p, fix(p))
