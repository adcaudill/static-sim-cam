#!/bin/bash
# Builds a third-party-library compatibility app (Compat/apps/<name>) and checks
# it works with the virtual camera on a booted simulator.
#
# Each app is an Expo project with generated native code: only package.json,
# the lockfile, app.json and App.tsx are committed; `expo prebuild` creates
# ios/ at build time. The app writes what it observed to Documents/status.json:
#   ready  camera reported ready      code   "<type>:<payload>" last scanned
#   photo  "<w>x<h>" of a captured photo  error  any library error
#
# A check named in the app's `known-issues` file (one key per line: ready,
# code, photo, photo-orientation, error; `#` comments allowed) is reported but does not fail the
# run; if it starts passing, the run says so, so the entry can be removed.
#
# Usage: Compat/run.sh <app> build              build only (no simulator needed)
#        Compat/run.sh <app> test <udid>        run the last build
#        Compat/run.sh <app> <udid>             both
# Requires: Node, CocoaPods, `make build` (the CLI and dylib), Xcode.
set -euo pipefail

usage() { echo "usage: $0 <app> build | test <simulator-udid> | <simulator-udid>"; exit 64; }
APP="${1:-}"; [ -n "$APP" ] || usage
case "${2:-}" in
    build) DO_BUILD=1; DO_TEST=0; UDID="" ;;
    test)  DO_BUILD=0; DO_TEST=1; UDID="${3:-}"; [ -n "$UDID" ] || usage ;;
    "")    usage ;;
    *)     DO_BUILD=1; DO_TEST=1; UDID="$2" ;;
esac
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$ROOT/Compat/apps/$APP"
BIN="$ROOT/build/bin/static-sim-cam"
DERIVED="$ROOT/build/compat/$APP"
WORK="$(mktemp -d)"
export STATIC_SIM_CAM_HOME="$WORK/state"
[ -d "$DIR" ] || { echo "no such compat app: $APP"; exit 64; }
[ -x "$BIN" ] || { echo "missing $BIN; run 'make build' first"; exit 66; }

BUNDLE="$(plutil -extract expo.ios.bundleIdentifier raw -o - "$DIR/app.json")"
trap 'xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

step() { echo "==> $*"; }

# --- Build ------------------------------------------------------------------------
cd "$DIR"
if [ "$DO_BUILD" = 1 ]; then
    step "$APP: npm ci"
    npm ci --no-audit --no-fund --loglevel=error

    step "$APP: expo prebuild (ios)"
    CI=1 npx expo prebuild --platform ios --clean >"$WORK/prebuild.log" 2>&1 \
        || { tail -30 "$WORK/prebuild.log"; exit 1; }

    WORKSPACE="$(ls -d ios/*.xcworkspace | head -1)"
    SCHEME="$(basename "$WORKSPACE" .xcworkspace)"
    step "$APP: xcodebuild $SCHEME (Release, $(uname -m))"
    xcodebuild -workspace "$WORKSPACE" -scheme "$SCHEME" -configuration Release \
        -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$DERIVED" ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=NO \
        CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO -quiet build \
        >"$WORK/xcodebuild.log" 2>&1 || { grep -E "error:" "$WORK/xcodebuild.log" | head -20; exit 1; }
fi
[ "$DO_TEST" = 1 ] || exit 0
APP_PATH="$(ls -d "$DERIVED"/Build/Products/Release-iphonesimulator/*.app 2>/dev/null | head -1)"
[ -n "$APP_PATH" ] || { echo "no build of $APP; run '$0 $APP build' first"; exit 66; }

# --- Run ----------------------------------------------------------------------------
step "$APP: run with the virtual camera"
xcrun simctl install "$UDID" "$APP_PATH"
"$BIN" set qr:compat-"$APP" --device "$UDID" --width 1440 --height 1920 >/dev/null
xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
STATUS="$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data)/Documents/status.json"
rm -f "$STATUS"
"$BIN" launch "$BUNDLE" --device "$UDID" --grant-camera >/dev/null

field() { plutil -extract "$1" raw -o - "$STATUS" 2>/dev/null || echo ""; }
known() { [ -f "$DIR/known-issues" ] && sed 's/#.*//' "$DIR/known-issues" | grep -qx "[[:space:]]*$1[[:space:]]*"; }
failures=0
check() {  # check <description> <key> <expected|~prefix> [timeout]
    local what="$1" key="$2" want="$3" deadline=$((SECONDS + ${4:-30})) got=""
    while [ $SECONDS -lt $deadline ]; do
        got="$(field "$key")"
        if [ "${want:0:1}" = "~" ]; then [[ "$got" == ${want:1}* ]] && break
        else [ "$got" = "$want" ] && break; fi
        sleep 0.5
    done
    if [ "${want:0:1}" = "~" ] && [[ "$got" == ${want:1}* ]] || [ "$got" = "$want" ]; then
        if known "$key"; then echo "✓ $APP: $what (listed in known-issues but now passes; remove it)"
        else echo "✓ $APP: $what"; fi
    elif known "$key"; then
        echo "⚠ $APP: $what: known issue (wanted '$want', got '$got')"
    else
        echo "✗ $APP: $what (wanted '$want', got '$got')"
        failures=$((failures + 1))
    fi
}

check "camera becomes ready" ready true 45
check "QR code scanned" code "~qr:compat-$APP"
# The frame is portrait (1440x1920) and so is the app's UI, so the photo must be
# portrait. Libraries may crop to the preview's aspect (expo-camera does, on
# real devices too), so only the orientation is asserted, not exact dimensions.
photo=""; deadline=$((SECONDS + 30))
while [ $SECONDS -lt $deadline ]; do
    photo="$(field photo)"; [[ "$photo" =~ ^[0-9]+x[0-9]+$ ]] && break; sleep 0.5
done
if ! [[ "$photo" =~ ^([0-9]+)x([0-9]+)$ ]]; then
    if known photo; then echo "⚠ $APP: photo captured: known issue (got '$photo')"
    else echo "✗ $APP: photo captured (got '$photo')"; failures=$((failures + 1)); fi
else
    echo "✓ $APP: photo captured ($photo)"
    if [ "${BASH_REMATCH[2]}" -gt "${BASH_REMATCH[1]}" ]; then
        if known photo-orientation; then echo "✓ $APP: photo is portrait ($photo) (listed in known-issues but now passes; remove it)"
        else echo "✓ $APP: photo is portrait ($photo)"; fi
    elif known photo-orientation; then
        echo "⚠ $APP: photo is portrait: known issue (got $photo)"
    else
        echo "✗ $APP: photo is portrait (got $photo)"; failures=$((failures + 1))
    fi
fi
error="$(field error)"
if [ -n "$error" ]; then
    if known error; then echo "⚠ $APP: known issue: library reported an error: $error"
    else echo "✗ $APP: library reported an error: $error"; failures=$((failures + 1)); fi
fi

if [ "$failures" -ne 0 ]; then
    echo "--- status.json"; cat "$STATUS" 2>/dev/null; echo
    echo "--- dylib log"
    xcrun simctl spawn "$UDID" log show --last 2m --style compact \
        --predicate 'subsystem == "static-sim-cam"' 2>/dev/null | tail -15
    exit 1
fi
