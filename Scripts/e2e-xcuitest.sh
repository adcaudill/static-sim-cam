#!/bin/bash
# Verifies the camera reaches an app launched by XCUITest under
# `xcodebuild test`, using the documented flow:
#
#   eval "$(static-sim-cam env --xctest | sed 's/^/export /')"
#   xcodebuild test ...          # UI test calls app.injectStaticSimCam()
#
# The UI test (Fixtures/FixtureApp/UITests/CameraUITests) asserts the app
# discovers "Static Sim Cam (Back)", receives frames and decodes a QR code.
#
# Note: `static-sim-cam arm` does NOT reach XCUIApplication launches (their
# environment does not inherit the simulator's launchd environment), which is
# why this flow injects per launch.
#
# Usage: Scripts/e2e-xcuitest.sh <simulator-udid>
# Requires: make build fixture
set -euo pipefail

UDID="${1:?usage: $0 <simulator-udid>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/build/bin/static-sim-cam"
BUNDLE=dev.staticsimcam.Fixture
WORK="$(mktemp -d)"
export STATIC_SIM_CAM_HOME="$WORK/state"
trap 'rm -rf "$WORK"' EXIT

xcrun simctl privacy "$UDID" grant camera "$BUNDLE" >/dev/null 2>&1 || true
"$BIN" set qr:from-xcuitest --device "$UDID" >/dev/null

eval "$("$BIN" env --xctest --device "$UDID" | sed 's/^/export /')"
export TEST_RUNNER_SSC_EXPECT_CODE="org.iso.QRCode:from-xcuitest"

run_test() {
    xcodebuild test-without-building \
        -project "$ROOT/Fixtures/FixtureApp/Fixture.xcodeproj" -scheme Fixture \
        -destination "id=$UDID" -derivedDataPath "$ROOT/build/fixture-dd" \
        -only-testing:FixtureUITests/CameraUITests/testAppSeesVirtualCamera >"$WORK/xcodebuild.log" 2>&1
}

diagnose() {
    grep -E "error:|expected label" "$WORK/xcodebuild.log" | head -8 | sed 's/^/    /'
    echo "    --- injection variables as seen by the test runner"
    grep -h "SSC-DIAG" "$WORK/xcodebuild.log" | head -3 | sed 's/^/    /'
    echo "    --- processes the dylib loaded into (last 3 minutes)"
    xcrun simctl spawn "$UDID" log show --last 3m --style compact \
        --predicate 'subsystem == "static-sim-cam" AND eventMessage CONTAINS "loaded into"' 2>/dev/null \
        | grep -v "^Timestamp" | tail -5 | sed 's/^/    /'
}

# Make sure no earlier (possibly uninjected) instance of the fixture is around.
xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true

if run_test; then
    echo "✓ XCUITest-launched app sees the virtual camera and decodes its QR code"
else
    # This has flaked once on a hosted runner (and never locally). Print what
    # would explain it, then retry once; a retry pass is reported as flaky.
    echo "⚠ XCUITest run failed; diagnostics follow, then one retry"
    diagnose
    xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
    if run_test; then
        echo "✓ XCUITest-launched app sees the virtual camera (FLAKY: passed on retry)"
    else
        echo "✗ XCUITest run failed twice"
        diagnose
        exit 1
    fi
fi
