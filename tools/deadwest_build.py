"""Offline Dead West build. Never execute build scripts from the imported project."""
import concurrent.futures
import gzip
import json
from pathlib import Path
import subprocess
import tempfile


def build(source, output, toolchain):
    source, output, tc = [Path(p).resolve() for p in (source, output, toolchain)]
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as scratch:
        return compile_game(source, output, tc, Path(scratch))


def compile_game(source, output, tc, tmp):
    target = "aarch64-unknown-linux-musl"
    sysroot = tc / "sysroot" / target
    lib = sysroot / "lib"
    clang = tc / "bin/clang"
    # Trusted generated Rust sources and C bindings from the matching SDK.
    with gzip.open(Path(__file__).with_name("deadwest-engine.json.gz"), "rt") as f:
        for name, text in json.load(f).items():
            dest = tmp / name
            if not dest.resolve().is_relative_to(tmp):
                raise ValueError("Invalid engine path")
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(text)
    media = []
    for symbol, name in [("script", "west.js"), ("timing", "timing.z"), ("audio", "bank.ul")]:
        path = source / "build" / name
        size = path.stat().st_size
        media.append(r'asm(".pushsection .rodata\n.balign 8\nraw_%s:\n.incbin \"build/%s\"\n.byte 0\n.popsection");' % (symbol, name))
        media.append("extern const unsigned char raw_%s[]; enum {len_%s=%d};" % (symbol, symbol, size))
    (tmp / "media.h").write_text("\n".join(media))
    rust = [tc / "bin/rustc", "--sysroot", tc, "--edition=2021", "--target", target,
            "-Copt-level=3", "-Crelocation-model=pic", "-Cpanic=abort", "-Ctarget-cpu=cortex-a53",
            "-Ccodegen-units=1", "-Adead_code", "-Aunused_imports", "--remap-path-prefix", str(tmp)+"=dead-west"]

    def engine():
        subprocess.run([*rust, "--crate-name", "violet", "--crate-type=rlib", "canvas.rs",
                        "-o", "libviolet.rlib"], cwd=tmp, check=True)
        subprocess.run([*rust, "--crate-name", "west", "--crate-type=staticlib", "-Clto=thin",
                        "--extern", "violet=libviolet.rlib", "src/web.rs", "-o", "libwest.a"], cwd=tmp, check=True)

    z = Path("vendor/zlib-1.3.1")
    q = Path("vendor/quickjs-2025-09-13")
    vg = Path("vendor/plutovg-1.2.0")
    inputs = [z / (n+".c") for n in "adler32 crc32 inflate inffast inftrees uncompr zutil compress deflate trees".split()]
    inputs += [q / (n+".c") for n in "quickjs dtoa cutils libregexp libunicode".split()]
    inputs += [vg / "source" / ("plutovg-"+n+".c") for n in
               "blend canvas font ft-math ft-raster ft-stroker matrix paint path rasterize surface".split()]
    inputs.append(Path("src/dead-west.c"))
    flags = [clang, "--target=aarch64-linux-musl", "--sysroot="+str(sysroot), "-isystem", sysroot/"include",
             "-mcpu=cortex-a53", "-mno-outline-atomics", "-fPIE", "-O3", "-ffunction-sections", "-fdata-sections",
             "-DNDEBUG", "-I"+str(tmp), "-Ibuild", "-Isrc", "-I"+str(z), "-I"+str(q), "-I"+str(vg/"include"),
             "-D_GNU_SOURCE", "-DPLUTOVG_BUILD_STATIC", "-D__STDC_NO_ATOMICS__=1",
             '-DCONFIG_VERSION="2025-09-13"', "-DCONFIG_BIGNUM", "-Wno-macro-redefined",
             "-Wno-unused-command-line-argument", "-ffile-prefix-map="+str(source)+"=dead-west"]

    def compile_one(path):
        obj = tmp / (path.stem+".o")
        subprocess.run([*flags, "-c", path, "-o", obj], cwd=source, check=True)
        return obj

    with concurrent.futures.ThreadPoolExecutor(5) as pool:
        renderer = pool.submit(engine)
        objects = list(pool.map(compile_one, inputs))
        renderer.result()
    elf = output / "dead-west-aarch64.elf"
    builtins = next(tc.glob("lib/clang/*/lib/linux/libclang_rt.builtins-aarch64.a"))
    subprocess.run([*flags, "-static-pie", "-nostdlib", "-Wl,--gc-sections,-z,text,-z,relro,-z,max-page-size=65536,-s",
                    "-fuse-ld=lld", "-B"+str(tc/"bin"), lib/"rcrt1.o", lib/"crti.o", sysroot/"relro-seal.o",
                    *objects, tmp/"libwest.a", tc/"lib/rustlib"/target/"lib/self-contained/libunwind.a",
                    "-L"+str(lib), "-lc", builtins, lib/"crtn.o", "-o", elf], cwd=source, check=True)
    return elf
