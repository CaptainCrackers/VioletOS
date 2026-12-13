#!/usr/bin/env python3
"""Export exact Studio resting frames from VioletOS's browser-rendered coverage.
No renderer, network or third-party Python library required. Run after Studio art changes.
"""
import pathlib
import struct
import zlib

ROOT = pathlib.Path(__file__).resolve().parents[3]


def export(source, destination):
    data = pathlib.Path(source).read_bytes()
    assert data[:4] == b"MKP2"
    count = struct.unpack_from("<H", data, 4)[0]
    at = 6
    destination = pathlib.Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    paths = []
    for _ in range(count):
        length = data[at]
        name = data[at + 1:at + 1 + length].decode()
        at += length + 1
        side, x, y, width, height, frames, kept = struct.unpack_from("<HhhHHHH", data, at)
        at += 14
        first = struct.unpack_from("<H", data, at)[0]
        at += frames * 2
        length = struct.unpack_from("<I", data, at)[0]
        at += 4
        pixels = zlib.decompress(data[at:at + length], -15)
        at += length
        assert len(pixels) == width * height * kept
        frame = pixels[first * width * height:(first + 1) * width * height]
        rows = []
        for row in range(side):
            line = bytearray(side * 4)
            for col in range(side):
                if 0 <= row - y < height and 0 <= col - x < width:
                    line[col * 4 + 3] = frame[(row - y) * width + col - x]
            rows.append(b"\0" + bytes(line))
        def chunk(kind, value):
            return struct.pack(">I", len(value)) + kind + value + struct.pack(">I", zlib.crc32(kind + value))
        png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 6, 0, 0, 0))
        png += chunk(b"IDAT", zlib.compress(b"".join(rows), 9)) + chunk(b"IEND", b"")
        path = destination / f"whats-new-{name}.png"
        path.write_bytes(png)
        paths.append(path)
    return paths


def export_fonts(source, destination):
    """Run only when refreshing the checked-in art. Requires fontTools."""
    from fontTools.ttLib import TTFont

    # The three static OS cuts all identify themselves as Inter-Regular.
    # Give Core Text distinct process-local names without modifying any glyphs.
    for style in ("Light", "Regular", "Medium"):
        filename = f"Inter-{style}.ttf"
        font = TTFont(source / filename, recalcTimestamp=False)
        names = {1: "Violet Inter", 2: style, 3: f"VioletInter-{style}",
                 4: f"Violet Inter {style}", 6: f"VioletInter-{style}"}
        for record in font["name"].names:
            if record.nameID in names:
                record.string = names[record.nameID].encode(record.getEncoding())
        font.save(destination / filename)


if __name__ == "__main__":
    paths = export(ROOT / "apps/lib/violet/marks/pixels-96.bin", ROOT / "companion/mac/VioletAgent/WhatsNewArt")
    print(f"Exported {len(paths)} Studio pictures")
    export_fonts(ROOT / "apps/lib/violet/fonts/faceplate", ROOT / "companion/mac/VioletAgent/Fonts")
