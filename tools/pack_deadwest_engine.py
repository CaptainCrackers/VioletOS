"""Pack only the prepared Rust source and generated headers for the Mac SDK.

Input: reviewed Dead-West-Violet-OS b632644837abbef1c7d8b14b8218bb6867b8c38b
build directory after native preparation. Never run game scripts during Mod.
"""
import gzip
import json
from pathlib import Path
import sys


def pack(build):
    actors = build / "source/build/actors"
    sources = {str(p.relative_to(actors)): p.read_text() for p in sorted(actors.rglob("*.rs"))}
    if "canvas.rs" not in sources or "src/web.rs" not in sources:
        raise ValueError("Missing prepared game engine")
    for name in ("bindings.h", "native.h", "names.h"):
        sources[name] = (build / name).read_text()
    output = Path(__file__).with_name("deadwest-engine.json.gz")
    output.write_bytes(gzip.compress(json.dumps(sources, sort_keys=True).encode(), mtime=0))


if __name__ == "__main__":
    pack(Path(sys.argv[1]))
