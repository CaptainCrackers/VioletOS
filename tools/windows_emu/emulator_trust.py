"""Authenticate prepared emulator files to the Windows account that extracted them."""
import hashlib
import ctypes
import json
import os
from pathlib import Path
import stat
import tempfile

from windows_qemu import check_regular, dpapi, require_owner

SEAL = ".violet-provenance.dpapi"
QEMU_SHA = "43314f79211c787b33cbee2647fd7dadeb95d805643c34613279663177a1e64a"
# Tree hashes from fresh extractions of the pinned installer and MSI.
PINNED_TREES = {
    "qemu": "db8b483e1ddf617631993511c21b057a1438bda05d1c90ccdd99f19a08a8d2c3",
    "7zip": "7af605506d04ec0fc730ae7014db51403d9800ce1c276e4b17e3ae167035d70b",
}


def system_directory():
    buffer = ctypes.create_unicode_buffer(32768)
    if not 0 < ctypes.WinDLL("kernel32").GetSystemDirectoryW(buffer, len(buffer)) < len(buffer):
        raise OSError("Windows System32 directory unavailable")
    return Path(buffer.value)


def native_environment():
    # Native dependencies come from the verified executable directory or
    # Windows itself, never an unrelated user's PATH entry.
    return dict(os.environ, PATH=str(system_directory()))


def file_digest(path):
    check_regular(path)
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def tree_digest(root):
    for ancestor in root.absolute().parents:
        check_regular(ancestor, directory=True)
    check_regular(root, directory=True)
    require_owner(root)
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*"), key=lambda item: item.relative_to(root).as_posix()):
        info = path.lstat()
        if getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise ValueError(f"Reparse point in emulator artifacts: {path.name}")
        if path == root / SEAL:
            continue
        if stat.S_ISDIR(info.st_mode):
            continue
        check_regular(path)
        require_owner(path)
        name = path.relative_to(root).as_posix().encode("utf-8")
        digest.update(len(name).to_bytes(4, "little") + name + bytes.fromhex(file_digest(path)))
    return digest.hexdigest()


def write_protected(path, value):
    check_regular(path)
    require_owner(path)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(dpapi(json.dumps(value, sort_keys=True).encode(), True))
        except BaseException:
            stream.close()
            temporary.unlink(missing_ok=True)
            raise
    try:
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def read_protected(path):
    check_regular(path)
    require_owner(path)
    if path.stat().st_size > 1024 * 1024:
        raise ValueError("Emulator provenance record is too large")
    return json.loads(dpapi(path.read_bytes(), False))


def seal_tree(root, kind, source):
    tree = tree_digest(root)
    if kind in PINNED_TREES and tree != PINNED_TREES[kind]:
        raise ValueError(f"Extracted {kind} differs from pinned runtime files")
    write_protected(root / SEAL, {"kind": kind, "source": source, "tree": tree})


def verify_tree(root, kind, source=None):
    record = read_protected(root / SEAL)
    tree = tree_digest(root)
    if record.get("kind") != kind or (source is not None and record.get("source") != source) or record.get("tree") != tree or (kind in PINNED_TREES and tree != PINNED_TREES[kind]):
        raise ValueError(f"Prepared {kind} artifacts failed provenance verification; run prepare_emulator.py again")
    return record["source"]
