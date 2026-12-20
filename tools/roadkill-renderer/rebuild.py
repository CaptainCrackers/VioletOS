"""Rebuild the shipped Roadkill renderer using Rust 1.98.1 and pinned Cargo.lock.
Usage: python3 rebuild.py RUST_TOOLCHAIN LLVM_AR OUTPUT_DIR
The local Cargo registry must already contain the locked dependencies.
"""
import os
from pathlib import Path
import subprocess
import sys
import shutil

def rebuild(rust, ar, output):
    rust, ar, output = (Path(p).resolve() for p in (rust, ar, output))
    source = Path(__file__).resolve().parent
    version = subprocess.check_output([str(rust/"bin/rustc"),"--version"],text=True)
    if not version.startswith("rustc 1.98.1 "):
        raise ValueError("Use Rust 1.98.1 for this pinned renderer")
    project=output/"source"
    project.mkdir(parents=True,exist_ok=True)
    for name in ["Cargo.toml","Cargo.lock","src/lib.rs"]:
        p=project/name;p.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(source/name,p)
    env=dict(os.environ,RUSTC=str(rust/"bin/rustc"),CARGO_TARGET_DIR=str(output/"target"),
             CARGO_BUILD_JOBS="1",RUSTFLAGS="--remap-path-prefix="+str(Path.home())+"=/build -C relocation-model=pic")
    subprocess.run([str(rust/"bin/cargo"),"build","--locked","--offline","--release","--target",
                    "aarch64-unknown-linux-musl","--manifest-path",str(project/"Cargo.toml")],env=env,check=True)
    lib=output/"target/aarch64-unknown-linux-musl/release/libviolet_roadkill_renderer.a"
    unwind=rust/"lib/rustlib/aarch64-unknown-linux-musl/lib/self-contained/libunwind.a"
    archive=output/"renderer.a"
    subprocess.run([str(ar),"-M"],input=f"CREATE {archive}\nADDLIB {lib}\nADDLIB {unwind}\nSAVE\nEND\n",text=True,check=True)
    if b"/Users/" in archive.read_bytes():
        raise ValueError("Renderer contains private build paths")
    import gzip, hashlib
    data = archive.read_bytes()
    archive.with_suffix(".a.gz").write_bytes(gzip.compress(data, compresslevel=9, mtime=0))
    archive.with_suffix(".a.sha256").write_text(hashlib.sha256(data).hexdigest()+"  renderer.a\n")
    return archive
if __name__=="__main__":
    print(rebuild(*sys.argv[1:]))
