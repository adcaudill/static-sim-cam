#!/bin/bash
# Privacy invariant: the macOS CLI must never be able to touch a host camera.
# Fails if the binary links a capture framework, references capture classes,
# or carries a camera entitlement / usage string.
#
# (The simulator dylib links AVFoundation by design — it *implements* a fake
# camera inside the simulator — so it is not checked here.)
set -euo pipefail

BIN="${1:-build/bin/static-sim-cam}"
fail=0

if otool -L "$BIN" | grep -Eq 'AVFoundation|CoreMediaIO|AVKit|ScreenCaptureKit'; then
    echo "✗ $BIN links a capture framework:"; otool -L "$BIN" | grep -E 'AVFoundation|CoreMediaIO|AVKit|ScreenCaptureKit'
    fail=1
fi

if nm -u "$BIN" 2>/dev/null | grep -Eq 'AVCapture|CMIO|SCStream'; then
    echo "✗ $BIN references capture symbols:"; nm -u "$BIN" | grep -E 'AVCapture|CMIO|SCStream'
    fail=1
fi

if codesign -d --entitlements - "$BIN" 2>/dev/null | grep -q 'device.camera'; then
    echo "✗ $BIN has a camera entitlement"
    fail=1
fi

if strings "$BIN" | grep -q 'NSCameraUsageDescription'; then
    echo "✗ $BIN contains NSCameraUsageDescription"
    fail=1
fi

[ "$fail" -eq 0 ] && echo "✓ $BIN cannot access host cameras"
exit "$fail"
