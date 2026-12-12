"""Recover the Chipone firmware from the XT2413-2 RETUS U1TFS34.100-35-14-1-21 factory ZIP."""
import argparse
import sys
from pathlib import Path
from zipfile import ZipFile


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
from fogona_firmware import SHA256, touch_path, validate_touch

DEST = touch_path()


def extract(factory_zip):
    import lz4.block

    # In this factory release the vendor EROFS file occupies blocks 0x66c7..0x66d9.
    # All 19 blocks are contiguous in one RAW extent of the Android sparse image.
    with ZipFile(factory_zip) as archive:
        member = archive.getinfo("super.img_sparsechunk.39")
        if member.CRC != 0x43e6754c or member.file_size != 134213720:
            raise ValueError("unexpected super.img_sparsechunk.39 for the -21 factory release")
        with archive.open(member) as stream:
            stream.seek(0x4656040)
            data = bytearray()
            for _ in range(18):
                block = stream.read(4096).lstrip(b"\0")  # EROFS zero padding
                data.extend(lz4.block.decompress(block, uncompressed_size=65536))
            remaining = 81076 - len(data)
            if not 0 < remaining <= 4096:
                raise ValueError("unexpected size of the compressed Chipone firmware blocks")
            data.extend(stream.read(remaining))  # the final block is uncompressed
    validate_touch(data)
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("factory_zip", type=Path)
    parser.add_argument("--out", type=Path, default=DEST)
    args = parser.parse_args()
    firmware = extract(args.factory_zip)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(firmware)
    print(f"{args.out}: {len(firmware)} bytes, SHA-256 {SHA256}")
