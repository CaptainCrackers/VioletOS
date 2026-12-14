"""Rasterize the type and the pictures of Studio's system prompts for Display (it has no font engine).

Usage: python3 tools/build_faceplate_prompt.py   (writes system/compositor/faceplate-prompt.alpha;
ui.rs `prompt_type` reads it).

Faceplate os/looks.css `.sy-ask` (9 December), in Inter as the reference sets it (handoff/screens/
owner-ask-*, owner-pair): the question 17/22, why it asks 14/20 (and the band's time and "System"
in the same type, the time's figures tabular), the keys 15/20, all at weight 400; a pairing's
figures 50/52 at weight 300 (`.sy-code`: the rounded face there, Inter Light here, as the
applications set Studio's figures; its own figures, as the reference shows them: "482" 90.31 wide
and "913" 81.98, not tabular). Only what is needed: ASCII, ’ and · for the question and why,
the letters of the keys' words for the keys, the figures for the figures. Kerning (GPOS `kern`)
for the 400 weight, as the browser applies it, in font units.

Each glyph is cut to its ink, its coverage taken at 16 levels and written as runs (a byte: the run
less one in the high four bits, the level in the low four), row after row. The glyph outlines are
read and filled as tools/build_faceplate_band.py does (the same nonzero fill, 16 samples a pixel
down, exact across).

The applications' pictures that ask on the phone (the image's apps whose manifests ask for
something the Sentinel asks the user about: Compass and Maps ask for where you are) and the
Bluetooth rune of a pairing: the rough marker set's picture at rest (9 Dec: frame 0 as Chrome draws it
from the design's art.js at 64, its torn edge and all: system/compositor/prompt-pictures.mkp, made by
tools/render_marks.mjs), as 8-bit coverage.

Atlas (all little endian):
  b"FPP2", u8 faces, u8 pictures, u16 kern pairs, u32 kern_at, u32 pictures_at
  per face (16 bytes): u8 size (device px), u8 line (device px), u8 baseline (device px under the
      line box's top, as Chrome puts it), u8 glyphs, u32 directory_at, u32 runs_at, u16 upm, u8
      kerned, u8 0
  per glyph (12 bytes, by code): u8 code, u8 w, u8 h, i8 x (the ink's left from the pen), i8 y (the
      ink's top from the baseline), u8 0, u16 advance (1/16 device px), u32 its runs (from runs_at)
  kern: u8 left code, u8 right code, i16 font units; sorted by (left, right)
  pictures: u8 name length, name, i16 x, i16 y (the coverage's top left from the picture's box, device
      px), u16 w, u16 h, then the w x h coverage row by row in runs: a byte t; t & 0x80: (t & 0x3f) + 1
      pixels of 255 if t & 0x40 else 0; else t + 1 pixels whose values follow
Codes: ASCII as it is, 0x92 ’, 0xb7 ·, and 0x80..0x89 the tabular figures 0 to 9.
"""
from pathlib import Path
import math
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from build_faceplate_band import Font, flatten, fill, blink_baseline  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SCALE = 2
FONTS = ROOT / "apps/lib/violet/fonts/faceplate"
TEXT = [chr(c) for c in range(0x20, 0x7f)] + ["’", "·"]
KEYS = sorted(set("Allow" "Don’t allow" "Pair" "Cancel" "Share" "Keep" "Not now"))
CODE = {"’": 0x92, "·": 0xb7}
PICTURES = ("compass", "maps", "bluetooth")
# the card's picture (os/looks.css `.sy-ask fp-dots`, size lg: 64), device px
PICTURE_SIDE = 128


def code_of(c):
    return CODE.get(c, ord(c))


def glyph(font, g, size, baseline_frac=0.0):
    """Glyph `g` at `size` device px, cut to its ink: (x, y from the baseline, w, h, coverage)."""
    s = size / font.upm
    polys = [[(x * s, -y * s) for x, y in flatten(c)] for c in font.contours(g)]
    pts = [p for poly in polys for p in poly]
    if not pts:
        return 0, 0, 0, 0, []
    x0, x1 = math.floor(min(p[0] for p in pts)) - 1, math.ceil(max(p[0] for p in pts)) + 1
    y0, y1 = math.floor(min(p[1] for p in pts)) - 1, math.ceil(max(p[1] for p in pts)) + 1
    cov = fill([[(x - x0, y - y0) for x, y in poly] for poly in polys], x1 - x0, y1 - y0)
    levels = [[min(15, round(v * 15)) for v in row] for row in cov]
    # trim to what is inked
    rows = [i for i, r in enumerate(levels) if any(r)]
    cols = [j for j in range(x1 - x0) if any(r[j] for r in levels)]
    if not rows:
        return 0, 0, 0, 0, []
    levels = [r[cols[0]:cols[-1] + 1] for r in levels[rows[0]:rows[-1] + 1]]
    return x0 + cols[0], y0 + rows[0], len(levels[0]), len(levels), levels


def runs(levels):
    out, flat = bytearray(), [v for r in levels for v in r]
    i = 0
    while i < len(flat):
        v, n = flat[i], 1
        while i + n < len(flat) and flat[i + n] == v and n < 16:
            n += 1
        out.append((n - 1) << 4 | v)
        i += n
    return bytes(out)


def face(font, size, line, chars, digits=False, tabular=False):
    """One face: its directory and runs. `digits`: the tabular figures too, at 0x80..; `tabular`:
    its own figures are the tabular ones (`font-variant-numeric: tabular-nums`)."""
    tnum = font.feature_map("tnum")
    items = [(code_of(c), tnum.get(font.cmap[ord(c)], font.cmap[ord(c)]) if tabular else font.cmap[ord(c)]) for c in chars]
    if digits:
        items += [(0x80 + k, tnum[font.cmap[ord(str(k))]]) for k in range(10)]
    items.sort()
    base = blink_baseline(font, size, line, SCALE)
    dsize = size * SCALE
    directory, data = bytearray(), bytearray()
    for code, g in items:
        x, y, w, h, levels = glyph(font, g, dsize)
        adv = round(font.advance(g) * dsize / font.upm * 16)
        assert -128 <= x < 128 and -128 <= y < 128 and w < 256 and h < 256, (code, x, y, w, h)
        directory += struct.pack("<BBBbbBHI", code, w, h, x, y, 0, adv, len(data))
        data += runs(levels) if w else b""
    return dsize, line * SCALE, base, items, directory, data


def kerning(font, chars):
    gs = [(code_of(c), font.cmap[ord(c)]) for c in chars]
    out = []
    for a, ga in gs:
        for b, gb in gs:
            v = font.kern(ga, gb)
            if v:
                out.append((a, b, v))
    return sorted(out)


def runs8(cov):
    """8-bit coverage as runs: blank and full stretches as one byte, the rest as it is."""
    out, i, n = bytearray(), 0, len(cov)
    while i < n:
        v = cov[i]
        if v in (0, 255):
            k = 1
            while i + k < n and cov[i + k] == v and k < 64:
                k += 1
            out.append(0x80 | (0x40 if v else 0) | (k - 1))
            i += k
        else:
            k = 1
            while i + k < n and cov[i + k] not in (0, 255) and k < 128:
                k += 1
            out.append(k - 1)
            out += bytes(cov[i:i + k])
            i += k
    return bytes(out)


def pictures():
    import zlib
    d = (ROOT / "system/compositor/prompt-pictures.mkp").read_bytes()
    assert d[:4] == b"MKP2"
    n, p, out = struct.unpack_from("<H", d, 4)[0], 6, {}
    for _ in range(n):
        ln = d[p]
        name = d[p + 1:p + 1 + ln].decode()
        p += 1 + ln
        side, x, y, w, h, frames, kept = struct.unpack_from("<HhhHHHH", d, p)
        p += 14
        at = struct.unpack_from(f"<{frames}H", d, p)
        p += 2 * frames
        size = struct.unpack_from("<I", d, p)[0]
        if name in PICTURES:
            assert side == PICTURE_SIDE, f"{name}: {side}"
            cov = zlib.decompress(d[p + 4:p + 4 + size], -15)
            assert len(cov) == w * h * kept
            first = at[0] * w * h
            out[name] = struct.pack("<hhHH", x, y, w, h) + runs8(cov[first:first + w * h])
        p += 4 + size
    return [(name, out[name]) for name in PICTURES]


def main():
    regular = Font(FONTS / "Inter-Regular.ttf")
    light = Font(FONTS / "Inter-Light.ttf")
    faces = [
        face(regular, 17, 22, TEXT),            # 0 the question
        face(regular, 14, 20, TEXT, True),      # 1 why, and the band's time and "System"
        face(regular, 15, 20, KEYS),            # 2 the keys
        face(light, 50, 52, list("0123456789")),  # 3 a pairing's figures (proportional, as owner-pair sets them)
    ]
    kern = kerning(regular, TEXT)
    pics = pictures()
    head = 16 + 16 * len(faces)
    blobs, at = [], head
    dirs = []
    for size, line, base, items, directory, data in faces:
        dirs.append((size, line, base, len(items), at, at + len(directory)))
        blobs += [directory, data]
        at += len(directory) + len(data)
    kern_at = at
    kern_blob = b"".join(struct.pack("<BBh", a, b, v) for a, b, v in kern)
    pics_at = kern_at + len(kern_blob)
    pic_blob = b"".join(bytes((len(n),)) + n.encode() + body for n, body in pics)
    out = bytearray(b"FPP2" + struct.pack("<BBHII", len(faces), len(pics), len(kern), kern_at, pics_at))
    for i, (size, line, base, count, dir_at, runs_at) in enumerate(dirs):
        kerned = 1 if i < 3 else 0
        out += struct.pack("<BBBBIIHBB", size, line, base, count, dir_at, runs_at, regular.upm, kerned, 0)
    assert len(out) == head
    for b in blobs:
        out += b
    out += kern_blob + pic_blob
    for (size, line, base, count, _, _), (_, _, _, _, directory, data) in zip(dirs, faces):
        print(f"face {size}/{line}: baseline {base}, {count} glyphs, {len(directory) + len(data):,} bytes")
    print(f"kern: {len(kern)} pairs, {len(kern_blob):,} bytes; pictures {[n for n, _ in pics]}, {len(pic_blob):,} bytes")
    print(f"{len(out):,} bytes")
    (ROOT / "system/compositor/faceplate-prompt.alpha").write_bytes(bytes(out))


if __name__ == "__main__":
    main()
