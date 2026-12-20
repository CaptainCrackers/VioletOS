#!/usr/bin/env bash
# Build an isolated local Dev Preview of Violet Agent.app with the self-contained
# VioletOS emulator bundled, plus a release-style compressed DMG and ZIP for
# size measurement and clean-host verification.
#
# Usage:
#   companion/mac/scripts/build_dev_preview_app.sh \
#     [--image-dir /path/to/build/sel4/qemu-aarch64] \
#     [--toolchain-cache /path/to/build/toolchain/staged] [--no-toolchain] \
#     [--out-dir /path/to/build/preview-mac] \
#     [--sign-identity <sha1|->] [--skip-dmg] [--dmg-format ULFO|UDZO]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$MAC_DIR/../.." && pwd)"

OUT_DIR="${VIOLET_PREVIEW_DIR:-$REPO_ROOT/build/preview-mac}"
DERIVED_DATA="${VIOLET_PREVIEW_DERIVED_DATA:-$REPO_ROOT/build/preview-mac-derived}"
SPM_PACKAGES="${VIOLET_SPM_PACKAGES:-$REPO_ROOT/build/spm-packages}"
XCODE_CAS="${VIOLET_XCODE_CAS:-$REPO_ROOT/build/xcode-cas}"
# Xcode resolves both the framework and license relative to this checkout.
SPARKLE_STAGE="$REPO_ROOT/build/sparkle"
SPARKLE_CACHE="${VIOLET_SPARKLE_STAGE:-$SPARKLE_STAGE}"
CLI_ARCHIVES="${VIOLET_CLI_ARCHIVES:-$REPO_ROOT/build/cli-archives}"
SHIELD_STAGE="${VIOLET_SHIELD_STAGE:-$REPO_ROOT/build/shield}"
EMULATOR_CACHE="${VIOLET_EMULATOR_CACHE:-$REPO_ROOT/build/emulator-cache}"
EMULATOR_IMAGE_DIR="${VIOLET_EMULATOR_IMAGE_DIR:-$REPO_ROOT/build/sel4/qemu-aarch64}"
BUNDLE_TOOLCHAIN="${VIOLET_BUNDLE_TOOLCHAIN:-1}"
TOOLCHAIN_CACHE="${VIOLET_TOOLCHAIN_CACHE:-$REPO_ROOT/build/toolchain/staged}"
SPARKLE_PUBLIC_ED_KEY="${VIOLET_SPARKLE_PUBLIC_ED_KEY:-V7WLxh8CtcT3P/8WCpCcBxxtrWmK/6rLcwagxslgPcg=}"
SIGN_IDENTITY="${VIOLET_PREVIEW_SIGN_IDENTITY:-6E1739CEBD219E54CDA4421ABE2496ADBBA3A4FF}"
SWIFT_COMP_MODE="${VIOLET_SWIFT_COMPILATION_MODE:-incremental}"
SWIFT_NUM_THREADS="${VIOLET_SWIFT_NUM_THREADS:-8}"
ENABLE_XCODE_CAS="${VIOLET_ENABLE_XCODE_CAS:-1}"
DMG_FORMAT="${VIOLET_DMG_FORMAT:-ULFO}"
PREVIEW_APP_NAME="Violet Agent Preview.app"
PREVIEW_BUNDLE_ID="com.immortal.violet.agent.preview"
PREVIEW_PROFILE="DevPreview"
SKIP_DMG=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --image-dir) EMULATOR_IMAGE_DIR="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --sign-identity) SIGN_IDENTITY="$2"; shift 2 ;;
    --skip-dmg) SKIP_DMG=1; shift ;;
    --dmg-format) DMG_FORMAT="$2"; shift 2 ;;
    --toolchain-cache) TOOLCHAIN_CACHE="$2"; shift 2 ;;
    --no-toolchain) BUNDLE_TOOLCHAIN=0; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ ! -f "$EMULATOR_IMAGE_DIR/qemu64.json" ]]; then
  echo "ERROR: VioletOS emulator image not found at $EMULATOR_IMAGE_DIR/qemu64.json" >&2
  echo "Run 'make qemu-image' or pass --image-dir <path>" >&2
  exit 1
fi
if ! cpio -it < "$EMULATOR_IMAGE_DIR/initfs.cpio" 2>/dev/null | grep -qx "bin/python3"; then
  echo "ERROR: $EMULATOR_IMAGE_DIR/initfs.cpio has no bin/python3: the Preview phone could not run Python apps." >&2
  echo "Build Python first (VIOLET_ARCH=aarch64 python3 tools/build_python.py python), then make qemu-image." >&2
  exit 1
fi
if [[ "$BUNDLE_TOOLCHAIN" != "0" && ! -e "$TOOLCHAIN_CACHE" ]]; then
  echo "ERROR: Hermetic toolchain cache not found at $TOOLCHAIN_CACHE" >&2
  echo "Run '/usr/bin/python3 $SCRIPT_DIR/bundle_toolchain.py stage' or set VIOLET_TOOLCHAIN_CACHE (or pass VIOLET_BUNDLE_TOOLCHAIN=0 / --no-toolchain)" >&2
  exit 1
fi

echo "Staging pinned Sparkle 2 framework..."
/usr/bin/python3 "$SCRIPT_DIR/sparkle_framework.py" stage "$SPARKLE_STAGE" --cache-dir "$SPARKLE_CACHE" --fetch --tools

XCODEGEN="${XCODEGEN:-}"
if [[ -z "$XCODEGEN" ]]; then
  if command -v xcodegen >/dev/null 2>&1; then
    XCODEGEN="$(command -v xcodegen)"
  elif [[ -x "$REPO_ROOT/build/xcodegen/xcodegen/bin/xcodegen" ]]; then
    XCODEGEN="$REPO_ROOT/build/xcodegen/xcodegen/bin/xcodegen"
  elif [[ -x "/Users/bigdaddy/.gemini/antigravity/scratch/VioletOS/build/xcodegen/xcodegen/bin/xcodegen" ]]; then
    XCODEGEN="/Users/bigdaddy/.gemini/antigravity/scratch/VioletOS/build/xcodegen/xcodegen/bin/xcodegen"
  fi
fi

XG_ARGS=(--mac-dir "$MAC_DIR")
if [[ -n "$XCODEGEN" ]]; then
  XG_ARGS+=(--xcodegen "$XCODEGEN")
fi
/usr/bin/python3 "$SCRIPT_DIR/assemble_release_app.py" xcodegen "${XG_ARGS[@]}"

XCODEBUILD_EXTRA=()
if [[ -f "$MAC_DIR/Package.resolved" ]]; then
  XCODEBUILD_EXTRA+=(-onlyUsePackageVersionsFromResolvedFile)
fi
if [[ "$ENABLE_XCODE_CAS" = "1" ]]; then
  mkdir -p "$XCODE_CAS"
  XCODEBUILD_EXTRA+=("COMPILATION_CACHE_CAS_PATH=$XCODE_CAS" "COMPILATION_CACHE_ENABLE_CACHING=YES")
fi
if [[ "$SWIFT_COMP_MODE" = "wholemodule" && "$SWIFT_NUM_THREADS" -gt 0 ]]; then
  XCODEBUILD_EXTRA+=("OTHER_SWIFT_FLAGS=\$(inherited) -num-threads $SWIFT_NUM_THREADS")
fi

echo "Building VioletAgent (Release, arm64, $SWIFT_COMP_MODE) for local Dev Preview..."
VIOLET_SKIP_XCODE_BUNDLE_SCRIPTS=1 xcodebuild \
  -project "$MAC_DIR/VioletAgent.xcodeproj" \
  -scheme VioletAgent \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$DERIVED_DATA" \
  -clonedSourcePackagesDirPath "$SPM_PACKAGES" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  SWIFT_COMPILATION_MODE="$SWIFT_COMP_MODE" \
  CODE_SIGNING_ALLOWED=NO \
  ${XCODEBUILD_EXTRA[@]+"${XCODEBUILD_EXTRA[@]}"} \
  build

BUILT_APP="$DERIVED_DATA/Build/Products/Release/Violet Agent.app"
if [[ ! -d "$BUILT_APP" ]]; then
  echo "ERROR: Built app not found at $BUILT_APP" >&2
  exit 1
fi

TOOLCHAIN_ARGS=()
if [[ "$BUNDLE_TOOLCHAIN" != "0" ]]; then
  TOOLCHAIN_ARGS=(--toolchain-cache "$TOOLCHAIN_CACHE")
else
  TOOLCHAIN_ARGS=(--no-toolchain)
fi

OUT_APP="$OUT_DIR/$PREVIEW_APP_NAME"
echo "Assembling & signing $PREVIEW_APP_NAME ($SIGN_IDENTITY)..."
/usr/bin/python3 "$SCRIPT_DIR/assemble_release_app.py" assemble \
  --built-app "$BUILT_APP" \
  --out-app "$OUT_APP" \
  --repo-root "$REPO_ROOT" \
  --sparkle-stage "$SPARKLE_STAGE" --cache-dir "$SPARKLE_CACHE" \
  --public-ed-key "$SPARKLE_PUBLIC_ED_KEY" \
  --cli-archives "$CLI_ARCHIVES" \
  --shield-stage "$SHIELD_STAGE" \
  --emulator-cache "$EMULATOR_CACHE" \
  --emulator-image-dir "$EMULATOR_IMAGE_DIR" \
  "${TOOLCHAIN_ARGS[@]}" \
  --fetch \
  --sign-identity "$SIGN_IDENTITY" \
  --entitlements "$MAC_DIR/VioletAgent/VioletAgent.entitlements" \
  --preview-bundle-id "$PREVIEW_BUNDLE_ID" \
  --preview-display-name "Violet Agent Preview" \
  --preview-profile "$PREVIEW_PROFILE"

SCAN_ARGS=(--bundle-id "$PREVIEW_BUNDLE_ID" --arch arm64 --allow-guest-image-paths --json-out "$OUT_DIR/preview-scan.json")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  SCAN_ARGS+=(--verify-signed)
fi
/usr/bin/python3 "$SCRIPT_DIR/scan_macos_bundle.py" "$OUT_APP" "${SCAN_ARGS[@]}"

# The build, the typecheck and the host tests all pass on an app that ends at launch: start it once.
/usr/bin/python3 "$SCRIPT_DIR/check_app_starts.py" "$OUT_APP"

PLIST="$OUT_APP/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
ZIP_PATH="$OUT_DIR/Violet-Agent-Preview-${VERSION}-macos-arm64.zip"
DMG_PATH="$OUT_DIR/Violet-Agent-Preview-${VERSION}-macos-arm64.dmg"

rm -f "$ZIP_PATH" "$DMG_PATH"
echo "Creating fast ZIP archive: $ZIP_PATH"
(cd "$OUT_DIR" && zip -1 -r -q -y "$ZIP_PATH" "$PREVIEW_APP_NAME")

if [[ "$SKIP_DMG" -eq 0 ]]; then
  echo "Creating compressed $DMG_FORMAT DMG archive: $DMG_PATH"
  STAGE_DMG="$(mktemp -d /tmp/violet-preview-dmg-XXXXXX)"
  trap 'rm -rf "$STAGE_DMG"' EXIT
  cp -Rc "$OUT_APP" "$STAGE_DMG/$PREVIEW_APP_NAME"
  ln -s /Applications "$STAGE_DMG/Applications"
  EXTRA_IMG_ARGS=()
  if [[ "$DMG_FORMAT" = "UDZO" ]]; then
    EXTRA_IMG_ARGS=(-imagekey zlib-level=1)
  fi
  hdiutil create -volname "Violet Agent Preview" -srcfolder "$STAGE_DMG" -ov -format "$DMG_FORMAT" ${EXTRA_IMG_ARGS[@]+"${EXTRA_IMG_ARGS[@]}"} "$DMG_PATH" >/dev/null
  rm -rf "$STAGE_DMG"
  trap - EXIT
fi

echo ""
echo "=== Violet Agent Preview Build & Size Summary ==="
/usr/bin/python3 - "$OUT_APP" "$ZIP_PATH" "$DMG_PATH" "$DMG_FORMAT" <<'PY'
import sys
from pathlib import Path

app = Path(sys.argv[1])
zip_p = Path(sys.argv[2])
dmg_p = Path(sys.argv[3])
dmg_fmt = sys.argv[4]

def dir_bytes(p: Path) -> int:
    if not p.exists():
        return 0
    if p.is_file():
        return p.stat().st_size
    return sum(f.stat().st_size for f in p.rglob("*") if f.is_file() and not f.is_symlink())

def fmt(n: int) -> str:
    return f"{n / (1024 * 1024):.2f} MiB ({n:,} bytes)"

total_app = dir_bytes(app)
qemu_bin = dir_bytes(app / "Contents/Helpers/emulator/qemu-system-aarch64")
qemu_libs = dir_bytes(app / "Contents/Helpers/emulator/lib")
emu_image = dir_bytes(app / "Contents/Resources/Emulator/image")
emu_lic = dir_bytes(app / "Contents/Resources/Emulator/LICENSES")
emu_total = qemu_bin + qemu_libs + emu_image + emu_lic
tc_helpers = dir_bytes(app / "Contents/Helpers/toolchain")
tc_resources = dir_bytes(app / "Contents/Resources/toolchain")
tc_total = tc_helpers + tc_resources

print(f"Preview .app:            {app}")
print(f"Total .app uncompressed: {fmt(total_app)}")
print(f"  Emulator total:        {fmt(emu_total)}")
print(f"    qemu-system-aarch64: {fmt(qemu_bin)}")
print(f"    emulator dylibs:     {fmt(qemu_libs)}")
print(f"    VioletOS image:      {fmt(emu_image)}")
print(f"    emulator LICENSES:   {fmt(emu_lic)}")
print(f"  Toolchain total:       {fmt(tc_total)}")
print(f"    toolchain Mach-Os:   {fmt(tc_helpers)}")
print(f"    toolchain data:      {fmt(tc_resources)}")
print(f"  Non-emu/tc app:        {fmt(total_app - emu_total - tc_total)}")
if zip_p.is_file():
    print(f"Compressed .zip:         {fmt(zip_p.stat().st_size)}  ({zip_p.name})")
if dmg_p.is_file():
    print(f"Compressed .dmg ({dmg_fmt}):  {fmt(dmg_p.stat().st_size)}  ({dmg_p.name})")
PY
