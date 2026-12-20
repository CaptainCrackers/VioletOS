"""Build a private Roadkill JS copy with the shipped renderer and fixed C recipe."""
import gzip
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

def build(source, output, toolchain, renderer_lib=None):
    source, output, tc = (Path(p).resolve() for p in (source, output, toolchain))
    library = Path(renderer_lib).resolve() if renderer_lib else tc / "lib/roadkill-renderer.a"
    if renderer_lib:
        archive = library.with_suffix(".a.gz")
        raw = gzip.decompress(archive.read_bytes())
        if hashlib.sha256(raw).hexdigest() != archive.with_suffix(".sha256").read_text().split()[0]:
            raise ValueError("Corrupt Roadkill renderer")
        output.mkdir(parents=True, exist_ok=True)
        library = output / "renderer.a"
        library.write_bytes(raw)
    if not library.is_file():
        raise ValueError("This Violet SDK is missing the Roadkill renderer")
    names = ["platform-render.js", "game.js", "target-loop.js", "embed-target.c"]
    for name in names:
        p = source / name
        if p.is_symlink() or not p.is_file() or p.stat().st_size > 16 << 20:
            raise ValueError("Roadkill source must contain regular files")
    output.mkdir(parents=True, exist_ok=True)
    payload = b"".join((source / name).read_bytes() for name in names[:3])
    header = output / "embedded-target.h"
    header.write_text("static const unsigned char embedded[]={" + ",".join(map(str,payload)) +
                      ",0};\nstatic const unsigned int embedded_len=" + str(len(payload)) + ";\n")
    sysroot = tc / "sysroot/aarch64-unknown-linux-musl"
    flags = ["--target=aarch64-linux-musl", "--sysroot="+str(sysroot), "-O2", "-ffreestanding",
             "-fPIE", "-funsigned-char", "-fwrapv", "-D_GNU_SOURCE", '-DCONFIG_VERSION="2026-06-04"',
             "-I"+str(source/"compat"), "-I"+str(source/"quickjs"), "-I"+str(output),
             "-ffile-prefix-map="+str(source)+"=/src/roadkill"]
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    objects = []
    for p in [source/"quickjs"/(n+".c") for n in ["quickjs","dtoa","libregexp","libunicode","cutils"]] + [source/"embed-target.c"]:
        if p.is_symlink() or not p.is_file():
            raise ValueError("Roadkill C sources must be regular files")
        obj = output/(p.stem+".o")
        subprocess.run([str(tc/"bin/clang"), *flags, "-c", str(p), "-o", str(obj)],check=True,env=env)
        objects.append(str(obj))
    elf = output/"roadkill-aarch64.elf"
    subprocess.run([str(tc/"bin/clang"),"--target=aarch64-linux-musl","--sysroot="+str(sysroot),
                    "-fuse-ld=lld","-static-pie","-nostdlib","-Wl,--gc-sections","-s",str(sysroot/"lib/rcrt1.o"),
                    str(sysroot/"lib/crti.o"),str(sysroot/"relro-seal.o"),*objects,str(library),
                    "-lc","-lm","-lpthread","-ldl","-lrt","-lutil",str(sysroot/"lib/crtn.o"),
                    "-o",str(elf)],check=True,env=env)
    return elf

if __name__ == "__main__":
    artifact=build(*sys.argv[1:])
    print(json.dumps({"ok": True,"path": str(artifact),"bytes": artifact.stat().st_size,"arch":"aarch64"}))
