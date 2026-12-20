#!/usr/bin/env bash
# Fast repeatable Release build of Violet Agent.app (arm64, macOS 15.0+, clean-Mac ready).
# Uses stamped xcodegen, pre-staged Sparkle/CLI/Shield/Emulator caches, and single-pass APFS assembly.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$MAC_DIR/../.." && pwd)"

DERIVED_DATA="${VIOLET_DERIVED_DATA:-$REPO_ROOT/build/release-mac-derived}"
SPM_PACKAGES="${VIOLET_SPM_PACKAGES:-$REPO_ROOT/build/spm-packages}"
XCODE_CAS="${VIOLET_XCODE_CAS:-$REPO_ROOT/build/xcode-cas}"
OUT_DIR="${VIOLET_RELEASE_DIR:-$REPO_ROOT/build/release-mac}"
OUT_APP="$OUT_DIR/Violet Agent.app"
# Xcode resolves both the framework and license relative to this checkout.
SPARKLE_STAGE="$REPO_ROOT/build/sparkle"
SPARKLE_CACHE="${VIOLET_SPARKLE_STAGE:-$SPARKLE_STAGE}"
CLI_ARCHIVES="${VIOLET_CLI_ARCHIVES:-$REPO_ROOT/build/cli-archives}"
SHIELD_STAGE="${VIOLET_SHIELD_STAGE:-$REPO_ROOT/build/shield}"
SPARKLE_PUBLIC_ED_KEY="${VIOLET_SPARKLE_PUBLIC_ED_KEY:-V7WLxh8CtcT3P/8WCpCcBxxtrWmK/6rLcwagxslgPcg=}"
SWIFT_COMP_MODE="${VIOLET_SWIFT_COMPILATION_MODE:-wholemodule}"
SWIFT_NUM_THREADS="${VIOLET_SWIFT_NUM_THREADS:-8}"
ENABLE_XCODE_CAS="${VIOLET_ENABLE_XCODE_CAS:-1}"
SIGN_IDENTITY="${VIOLET_STAGE_SIGN_IDENTITY:--}"
SKIP_CODESIGN="${VIOLET_STAGE_SKIP_CODESIGN:-0}"
FETCH_FLAG="${VIOLET_STAGE_FETCH:-1}"

STAGE_FETCH_ARG=""
ASM_FETCH_ARG=""
if [[ "$FETCH_FLAG" = "1" ]]; then
  STAGE_FETCH_ARG="--fetch"
  ASM_FETCH_ARG="--fetch"
fi

SOURCE_COMMIT="$(/usr/bin/python3 "$SCRIPT_DIR/mac_whats_new.py" source)"

echo "Staging pinned Sparkle 2 framework and tools..."
/usr/bin/python3 "$SCRIPT_DIR/sparkle_framework.py" stage "$SPARKLE_STAGE" --cache-dir "$SPARKLE_CACHE" $STAGE_FETCH_ARG --tools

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
if [[ "${VIOLET_ALLOW_PROVISIONING_UPDATES:-0}" = "1" ]]; then
  XCODEBUILD_EXTRA+=(-allowProvisioningUpdates)
fi
if [[ "$ENABLE_XCODE_CAS" = "1" ]]; then
  mkdir -p "$XCODE_CAS"
  XCODEBUILD_EXTRA+=("COMPILATION_CACHE_CAS_PATH=$XCODE_CAS" "COMPILATION_CACHE_ENABLE_CACHING=YES")
fi
if [[ "$SWIFT_COMP_MODE" = "wholemodule" && "$SWIFT_NUM_THREADS" -gt 0 ]]; then
  XCODEBUILD_EXTRA+=("OTHER_SWIFT_FLAGS=\$(inherited) -num-threads $SWIFT_NUM_THREADS")
fi

echo "Building VioletAgent (Release, arm64, SWIFT_COMPILATION_MODE=$SWIFT_COMP_MODE)..."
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

/usr/bin/python3 "$SCRIPT_DIR/mac_whats_new.py" stamp-build --app "$BUILT_APP" --source-commit "$SOURCE_COMMIT"

EMULATOR_CACHE="${VIOLET_EMULATOR_CACHE:-$REPO_ROOT/build/emulator-cache}"
EMULATOR_IMAGE_DIR="${VIOLET_EMULATOR_IMAGE_DIR:-$REPO_ROOT/build/sel4/qemu-aarch64}"
TOOLCHAIN_CACHE="${VIOLET_TOOLCHAIN_CACHE:-$REPO_ROOT/build/toolchain/staged}"

if ! cpio -it < "$EMULATOR_IMAGE_DIR/initfs.cpio" 2>/dev/null | grep -qx "bin/python3"; then
  echo "ERROR: $EMULATOR_IMAGE_DIR/initfs.cpio has no bin/python3: the Preview phone could not run Python apps." >&2
  echo "Build Python first (VIOLET_ARCH=aarch64 python3 tools/build_python.py python), then make qemu-image." >&2
  exit 1
fi

ASM_ARGS=(
  --built-app "$BUILT_APP"
  --out-app "$OUT_APP"
  --repo-root "$REPO_ROOT"
  --sparkle-stage "$SPARKLE_STAGE"
  --public-ed-key "$SPARKLE_PUBLIC_ED_KEY"
  --cli-archives "$CLI_ARCHIVES"
  --shield-stage "$SHIELD_STAGE"
  --sign-identity "$SIGN_IDENTITY"
)
if [[ -n "$ASM_FETCH_ARG" ]]; then
  ASM_ARGS+=("$ASM_FETCH_ARG")
fi
if [[ "${VIOLET_BUNDLE_EMULATOR:-1}" != "0" ]]; then
  ASM_ARGS+=(--emulator-cache "$EMULATOR_CACHE" --emulator-image-dir "$EMULATOR_IMAGE_DIR")
else
  ASM_ARGS+=(--no-emulator)
fi
if [[ "${VIOLET_BUNDLE_TOOLCHAIN:-1}" != "0" ]]; then
  ASM_ARGS+=(--toolchain-cache "$TOOLCHAIN_CACHE")
else
  ASM_ARGS+=(--no-toolchain)
fi
if [[ "$SKIP_CODESIGN" = "1" ]]; then
  ASM_ARGS+=(--skip-codesign)
fi

echo "Assembling clean Release app via single-pass APFS clone..."
/usr/bin/python3 "$SCRIPT_DIR/assemble_release_app.py" assemble "${ASM_ARGS[@]}"
# The build, the typecheck and the host tests all pass on an app that ends at launch: start it once.
/usr/bin/python3 "$SCRIPT_DIR/check_app_starts.py" "$OUT_APP"
echo "Staged clean Release app at: $OUT_APP"
