This fixed renderer is built from Leander's native Roadkill renderer at
Leanderlorenzo/Violet-Apps commit 82e76ea092c9324cebacf946555839c8533b20cc.
It adds a C main entry so the shipped builder can link editable game JavaScript
and QuickJS without running repository build scripts.

The included Cargo.lock pins the drawing dependencies. rebuild.py rebuilds the
archive offline with Rust 1.98.1 and the locked dependency registry. It includes
Rust's musl libunwind and remaps private source paths. Package renderer.a.gz and renderer.a.sha256 beside
the trusted build helper. The fixed compile recipe is tools/roadkill_build.py.
