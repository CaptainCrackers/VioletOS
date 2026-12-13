"""Build the read-only RAM boot image for backing up the Fogona violetdata partition."""
import argparse
from pathlib import Path
import os
import subprocess
import re
import shlex
from build import REPO, find_rustc, pack_boot_v4

def build(out, *, reset_id=None, userdata_bytes=None, apply=False, check_storage=False, diagnose_id=None):
    if diagnose_id is not None and (not re.fullmatch(r"[a-f0-9]{16}", diagnose_id)
                                    or reset_id is not None or userdata_bytes is not None
                                    or apply or check_storage):
        raise ValueError("diagnosis requires a unique session ID and excludes all reset options")
    if check_storage and (apply or reset_id is None or userdata_bytes is not None):
        raise ValueError("storage checks require a session ID and cannot format storage")
    board = Path(__file__).resolve().parent
    usb = REPO / "spikes/fogona-wlan"
    out.mkdir(parents=True, exist_ok=True)
    ndk = Path(os.environ.get("ANDROID_NDK_HOME", Path.home() / "Library/Android/sdk/ndk/28.2.13676358"))
    cc = next(ndk.glob("toolchains/llvm/prebuilt/*/bin/clang"))
    arch = "aarch64-unknown-none"
    archive = out / "backup.a"
    cflags = ["-DFOGONA_BACKUP"]
    rustflags = []
    source = board / "backup.rs"
    if diagnose_id is not None:
        product = f'-DFOGONA_DIAGNOSE_PRODUCT="VioletOS Diagnose {diagnose_id}"'
        cflags.append(product)
        source = board / "diagnose.rs"
        rustflags.append("--cfg=fogona_diagnose")
    elif reset_id is not None:
        if not re.fullmatch(r"[a-f0-9]{16}", reset_id) or (not check_storage and (not userdata_bytes or userdata_bytes <= 0)):
            raise ValueError("expected a reset session ID and userdata size")
        product = f'-DFOGONA_RESET_PRODUCT="VioletOS Reset {reset_id}"'
        cflags.append(product)
        if check_storage:
            rustflags.append("--cfg=storage_check")
        if apply:
            rustflags.append("--cfg=reset_apply")
        source = board / "reset_image.rs"
        (out / "size.rs").write_text(str(userdata_bytes or 0) + "u64")
    if reset_id is not None or diagnose_id is not None:
        host, binary = ("diagnose_host.c", "diagnose-host") if diagnose_id else ("fogona_host.c", "reset-host")
        usb_flags = shlex.split(subprocess.check_output(
            ["pkg-config", "--cflags", "--libs", "libusb-1.0"], text=True))
        subprocess.run(["cc", "-O2", product, board / host, *usb_flags, "-o", out / binary], check=True)
    subprocess.run([find_rustc(arch), "--edition=2021", "--target", arch, "-O", "--cfg", "fogona_backup",
                    "-C", "relocation-model=pic", "-C", "panic=abort", "--crate-type=staticlib",
                    *rustflags, source, "-o", archive], check=True,
                    env=dict(os.environ, VIOLET_RESET_SIZE=str((out / "size.rs").resolve())))
    objects = []
    for src in [usb / "head.S", usb / "probe_usb.c", REPO / "platform/sel4/loader/strings.c"]:
        obj = out / (src.stem + ".o")
        subprocess.run([cc, "--target=aarch64-none-elf", "-mcpu=cortex-a53", "-mgeneral-regs-only",
                        "-mstrict-align", "-ffunction-sections", "-fdata-sections", "-ffreestanding",
                        "-fno-builtin", "-fno-stack-protector", "-fpie", "-fvisibility=hidden", "-O2",
                        *cflags, "-c", src, "-o", obj],check=True)
        objects.append(obj)
    elf = out / "backup.elf"
    base = ["--defsym=probe_base=0x40000000"] if diagnose_id else []
    subprocess.run([cc.with_name("ld.lld"), *base, "--gc-sections", "-z", "max-page-size=4096",
                    "-T",usb / "link.ld",*objects,archive,"-o",elf],check=True)
    image = out / "Image"
    subprocess.run([cc.with_name("llvm-objcopy"),"-O","binary",elf,image],check=True)
    pack_boot_v4(image.read_bytes(),out / "boot.img")

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("out", type=Path)
    parser.add_argument("--diagnose-id", help="read-only boot-chain audit session")
    parser.add_argument("--reset-id")
    parser.add_argument("--userdata-bytes", type=int)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("--check-storage", action="store_true", help="read and validate the daily storage map without writing")
    args = parser.parse_args()
    if (args.apply or args.userdata_bytes is not None) and args.reset_id is None:
        parser.error("--apply and --userdata-bytes require --reset-id")
    build(args.out, reset_id=args.reset_id, userdata_bytes=args.userdata_bytes, apply=args.apply, check_storage=args.check_storage, diagnose_id=args.diagnose_id)
