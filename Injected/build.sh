#!/bin/bash
# Builds libStaticSimCam.dylib for the iOS Simulator (arm64 + x86_64).
#
# Compiles the shared renderer (Sources/SSCRender) together with the
# injection sources, so the simulator renders frames with exactly the code
# `static-sim-cam render` uses on the Mac.
#
# Usage: Injected/build.sh [output-dir]   (default: build/lib/static-sim-cam)
# Env:   ARCHS="arm64"                    to build a single slice
#        CODESIGN_IDENTITY="Developer ID Application: …"  (default: ad-hoc)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$ROOT/build/lib/static-sim-cam}"
OUT="$OUT_DIR/libStaticSimCam.dylib"
ARCHS="${ARCHS:-arm64 x86_64}"
MIN_IOS="${MIN_IOS:-17.0}"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$OUT_DIR"

SOURCES=(
    "$ROOT"/Sources/SSCRender/*.m
    "$ROOT"/Injected/Sources/*.m
)

slices=()
for arch in $ARCHS; do
    xcrun clang \
        -target "${arch}-apple-ios${MIN_IOS}-simulator" \
        -isysroot "$SDK" \
        -dynamiclib \
        -fobjc-arc \
        -O2 -Wall -Wextra -Wno-unused-parameter -Werror \
        `# The fakes implement deprecated AVFoundation API on purpose (apps still` \
        `# call it), and which symbols are deprecated varies by SDK. Keep the` \
        `# warnings visible, but don't fail the build on them.` \
        -Wno-error=deprecated-declarations \
        -I "$ROOT/Sources/SSCRender/include" \
        -I "$ROOT/Injected/Sources" \
        -framework Foundation -framework UIKit -framework AVFoundation \
        -framework CoreMedia -framework CoreVideo -framework CoreGraphics \
        -framework CoreImage -framework CoreText -framework ImageIO \
        -framework QuartzCore -framework Vision -framework CoreML -framework Accelerate \
        -install_name "@rpath/libStaticSimCam.dylib" \
        -Wl,-headerpad_max_install_names \
        -o "$TMP/libStaticSimCam.$arch.dylib" \
        "${SOURCES[@]}"
    slices+=("$TMP/libStaticSimCam.$arch.dylib")
done

xcrun lipo -create "${slices[@]}" -output "$OUT"

# The simulator's dyld accepts ad-hoc signatures; release builds sign with
# the project's Developer ID so the shipped dylib's provenance is checkable.
codesign --force --timestamp=none --sign "${CODESIGN_IDENTITY:--}" "$OUT"

echo "$OUT"
