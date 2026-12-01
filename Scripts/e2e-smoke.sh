#!/bin/bash
# End-to-end smoke test against a booted simulator:
#   CLI writes config → `launch` injects → dylib loads in the fixture app,
#   renders the configured frame, and hot-reloads on `set`.
#
# Usage: Scripts/e2e-smoke.sh <simulator-udid>
# Requires: make build fixture
#
# TODO(spike): once SSCCaptureHooks lands, also assert on the fixture's
# on-screen status (device name, frame count, centre colour, decoded code).
set -euo pipefail

UDID="${1:?usage: $0 <simulator-udid>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/build/bin/static-sim-cam"
APP="$ROOT/build/fixture-dd/Build/Products/Debug-iphonesimulator/Fixture.app"
BUNDLE=dev.staticsimcam.Fixture
WORK="$(mktemp -d)"
export STATIC_SIM_CAM_HOME="$WORK/state"
trap 'xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

wait_for() {  # wait_for <description> <command...>
    local what="$1"; shift
    for _ in $(seq 1 20); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
    echo "✗ timed out waiting for $what"; exit 1
}

width_is() { sips -g pixelWidth "$WORK/frame.png" 2>/dev/null | grep -q "pixelWidth: $1"; }

xcrun simctl install "$UDID" "$APP"
"$BIN" set pattern:grid --device "$UDID" --width 640 --height 480 >/dev/null

SIMCTL_CHILD_STATIC_SIM_CAM_DUMP_FRAME="$WORK/frame.png" \
    "$BIN" launch "$BUNDLE" --device "$UDID" --grant-camera >/dev/null
wait_for "initial frame from injected dylib" width_is 640
echo "✓ dylib loaded and rendered the configured frame"

"$BIN" set solid:#00FF00 --device "$UDID" --width 320 --height 240 >/dev/null
wait_for "hot reload after set" width_is 320
echo "✓ running app picked up a config change without relaunch"
