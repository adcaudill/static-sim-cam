#!/bin/bash
# End-to-end test against a booted simulator, using the fixture app (plain
# AVFoundation, no knowledge of static-sim-cam). It asserts on the status the
# fixture writes to <data container>/tmp/status.json:
#   device name, frame delivery, centre pixel colour, pixel format, decoded code.
#
# Usage: Scripts/e2e-smoke.sh <simulator-udid>
# Requires: make build fixture
set -euo pipefail

UDID="${1:?usage: $0 <simulator-udid>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/build/bin/static-sim-cam"
APP="$ROOT/build/fixture-dd/Build/Products/Debug-iphonesimulator/Fixture.app"
BUNDLE=dev.staticsimcam.Fixture
WORK="$(mktemp -d)"
export STATIC_SIM_CAM_HOME="$WORK/state"
cleanup() {
    xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
    "$BIN" disarm --device "$UDID" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

failures=0
pass() { echo "✓ $*"; }
fail() { echo "✗ $*"; failures=$((failures + 1)); }

status_file() { echo "$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data)/tmp/status.json"; }
field() { plutil -extract "$1" raw -o - "$(status_file)" 2>/dev/null || echo ""; }

# wait_field <key> <expected> [timeout-seconds]
wait_field() {
    local key="$1" want="$2" deadline=$((SECONDS + ${3:-8})) got=""
    while [ $SECONDS -lt $deadline ]; do
        got="$(field "$key")"
        [ "$got" = "$want" ] && return 0
        sleep 0.25
    done
    echo "    $key: wanted '$want', got '$got'"
    return 1
}

# Colours within ±tol per channel (YCbCr round-trips are not bit-exact).
color_near() {
    local a="${1#\#}" b="${2#\#}" tol="${3:-3}" i
    [ ${#a} -eq 6 ] && [ ${#b} -eq 6 ] || return 1
    for i in 0 2 4; do
        local d=$(( 16#${a:$i:2} - 16#${b:$i:2} ))
        [ ${d#-} -le "$tol" ] || return 1
    done
}

wait_color() {
    local want="$1" deadline=$((SECONDS + 8)) got=""
    while [ $SECONDS -lt $deadline ]; do
        got="$(field center)"
        color_near "$got" "$want" && return 0
        sleep 0.25
    done
    echo "    center: wanted ~$want, got '$got'"
    return 1
}

launch() {  # launch [PIXEL_FORMAT] [CAPTURE_PHOTO] [POSITION] [WIRING] [PHOTO_ROTATION]  (FIXTURE_*)
    SIMCTL_CHILD_FIXTURE_PIXEL_FORMAT="${1:-}" SIMCTL_CHILD_FIXTURE_CAPTURE_PHOTO="${2:-}" \
    SIMCTL_CHILD_FIXTURE_POSITION="${3:-}" SIMCTL_CHILD_FIXTURE_WIRING="${4:-}" \
    SIMCTL_CHILD_FIXTURE_PHOTO_ROTATION="${5:-}" \
        "$BIN" launch "$BUNDLE" --device "$UDID" --grant-camera >/dev/null
    rm -f "$(status_file)"
}

# launch_env [KEY=VALUE ...] [-- app args]: launch through `launch --env` / `--`.
launch_env() {
    local args=()
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do args+=(--env "$1"); shift; done
    "$BIN" launch "$BUNDLE" --device "$UDID" --grant-camera ${args[@]+"${args[@]}"} "$@" >/dev/null
    rm -f "$(status_file)"
}

xcrun simctl install "$UDID" "$APP"

# --- BGRA ------------------------------------------------------------------
"$BIN" set solid:#3366CC --device "$UDID" --width 640 --height 480 >/dev/null
launch
wait_field device "Static Sim Cam (Back)" && pass "app discovers the virtual camera" || fail "device discovery"
wait_field running true && pass "session reports running" || fail "session running"
wait_color "#3366CC" && [ "$(field pixelFormat)" = "BGRA" ] \
    && pass "BGRA frames carry the configured colour" || fail "BGRA frame colour"
f1="$(field frames)"; sleep 1; f2="$(field frames)"
[ "${f2:-0}" -gt "${f1:-0}" ] && pass "frames keep arriving ($f1 → $f2)" || fail "frame delivery stalled"

# --- Rotation coordinator ------------------------------------------------------
# The simulator boots in portrait: capture 90°; preview 0° without a layer
# (as documented) and 90° for the app's preview layer.
wait_field rotationCapture 90 && [ "$(field rotationPreview)" = "0" ] \
    && pass "rotation coordinator: portrait capture angle 90°, no-layer preview 0°" \
    || fail "rotation coordinator: capture '$(field rotationCapture)', preview '$(field rotationPreview)'"
wait_field rotationPreviewLayer 90 && pass "rotation coordinator: preview layer angle 90°" \
    || fail "rotation coordinator: preview layer '$(field rotationPreviewLayer)'"

# --- Launch arguments and environment --------------------------------------------
launch_env FIXTURE_ECHO=hello -- -fixtureArg "two words"
wait_field launchArgs "-fixtureArg|two words" && pass "launch passes arguments after -- to the app" \
    || fail "launch arguments: '$(field launchArgs)'"
[ "$(field echoEnv)" = "hello" ] && [ "$(field device)" = "Static Sim Cam (Back)" ] \
    && pass "launch --env reaches the app, alongside the injection" || fail "launch --env: '$(field echoEnv)'"

# --- Zoom ---------------------------------------------------------------------------
launch_env FIXTURE_ZOOM=2.5
wait_field zoom 2.5 && pass "zoom factor is stored and read back" || fail "zoom readback"
launch_env FIXTURE_ZOOM=100
wait_field zoom 16.0 && pass "zoom factor is clamped to the device's range" || fail "zoom clamp"
launch_env FIXTURE_ZOOM_RAMP=4
wait_field zoom 4.0 && wait_field ramping false && [ "$(field zoomUpdates)" -gt 3 ] \
    && pass "zoom ramp reaches its target with KVO updates ($(field zoomUpdates))" || fail "zoom ramp"

# --- Live source changes + metadata -----------------------------------------
"$BIN" set qr:hello-e2e --device "$UDID" >/dev/null
wait_field code "org.iso.QRCode:hello-e2e" && pass "QR code delivered via metadata output" || fail "QR metadata"

"$BIN" set code128:ABC-123 --device "$UDID" >/dev/null
wait_field code "org.iso.Code128:ABC-123" && pass "Code 128 delivered via metadata output" || fail "Code 128 metadata"

"$BIN" render qr:from-an-image --width 600 --height 600 -o "$WORK/qr.png" >/dev/null
"$BIN" set "image:$WORK/qr.png" --fit fit --device "$UDID" >/dev/null
wait_field code "org.iso.QRCode:from-an-image" && pass "QR code detected in a user image" || fail "image QR detection"

"$BIN" render code128:IMG-128 --width 800 --height 400 -o "$WORK/c128.png" >/dev/null
"$BIN" set "image:$WORK/c128.png" --fit fit --device "$UDID" >/dev/null
wait_field code "org.iso.Code128:IMG-128" && pass "Code 128 detected in a user image" || fail "image Code 128 detection"

"$BIN" set pattern:grid --device "$UDID" >/dev/null
wait_field code "-" && pass "metadata stops when the code leaves the frame" || fail "stale metadata"

# --- YCbCr formats ------------------------------------------------------------
"$BIN" set solid:#3366CC --device "$UDID" >/dev/null
for fmt in 420f 420v; do
    launch "$fmt"
    wait_field pixelFormat "$fmt" && wait_color "#3366CC" \
        && pass "$fmt frames carry the configured colour" || fail "$fmt frame colour"
done

# --- Front camera ------------------------------------------------------------
"$BIN" set solid:#11AA55 --position front --device "$UDID" >/dev/null
launch "" "" front
wait_field device "Static Sim Cam (Front)" && wait_color "#11AA55" \
    && pass "front camera (discovery session) shows the front source" || fail "front camera"

# --- Manually wired session ------------------------------------------------------
# addInput/OutputWithNoConnections + AVCaptureConnection(inputPorts:output:) +
# addConnection, as VisionCamera 5 and multi-output apps do. Photo capture also
# goes through the manual photo connection.
"$BIN" set qr:manual-wiring --device "$UDID" --width 640 --height 480 >/dev/null
launch "" 1 "" manual
wait_field device "Static Sim Cam (Back)" && [ -z "$(field wiringError)" ] \
    && pass "manual wiring: connections built from the input's ports" \
    || fail "manual wiring: '$(field wiringError)'"
f1="$(field frames)"; sleep 1; f2="$(field frames)"
[ "${f2:-0}" -gt "${f1:-0}" ] && pass "manual wiring: video frames arrive" || fail "manual wiring: no frames"
wait_field code "org.iso.QRCode:manual-wiring" && pass "manual wiring: metadata via the metadata port" \
    || fail "manual wiring: metadata"
wait_field photoEvents "begin,will,did,processed,finished" && pass "manual wiring: photo capture" \
    || fail "manual wiring: photo capture"

# --- Photo capture ------------------------------------------------------------
"$BIN" set solid:#CC3366 --device "$UDID" --width 1200 --height 900 >/dev/null
launch "" 1
wait_field photoEvents "begin,will,did,processed,finished" \
    && pass "photo capture runs the full delegate sequence" || fail "photo delegate sequence"
photo="$(field photo)"
if [ "${photo%% *}" = "1200x900" ] && color_near "${photo##* }" "#CC3366" 4; then
    pass "photo is a JPEG of the configured frame ($photo)"
else
    fail "photo content: got '$photo'"
fi
[ "$(field photoRaw)" = "1200x900 exif 1" ] && pass "unrotated photo: upright pixels, EXIF 1" \
    || fail "unrotated photo: got '$(field photoRaw)'"
[ -z "$(field photoDateTimeOriginal)" ] && [ "$(field photoMakerNote)" = "false" ] \
    && pass "default photo metadata is minimal" || fail "default photo metadata"

# Portrait capture (rotation 90): pixels in sensor orientation + EXIF 6, so the
# displayed photo is exactly the configured frame. The grid's red corner must
# end up top-left once EXIF is applied.
"$BIN" set pattern:grid --device "$UDID" --width 640 --height 480 >/dev/null
launch "" 1 "" "" 90
wait_field photoRaw "480x640 exif 6" && pass "rotation 90: sensor-orientation pixels, EXIF 6" \
    || fail "rotation 90: raw '$(field photoRaw)'"
oriented="$(field photo)"; topleft="$(field photoTopLeft)"
if [ "${oriented%% *}" = "640x480" ] && color_near "$topleft" "#FF0000" 12; then
    pass "rotation 90: displayed photo matches the configured frame ($oriented, top-left $topleft)"
else
    fail "rotation 90: displayed '$oriented', top-left '$topleft'"
fi

# The same, with the angle taken from the rotation coordinator (as apps do).
launch_env FIXTURE_CAPTURE_PHOTO=1 FIXTURE_PHOTO_ROTATION=coordinator
wait_field photoRaw "480x640 exif 6" && pass "rotation coordinator angle gives a portrait photo (EXIF 6)" \
    || fail "coordinator photo: raw '$(field photoRaw)'"

# --- Realistic photo metadata ----------------------------------------------------
echo '{"{Exif}": {"LensModel": "e2e lens"}}' > "$WORK/meta.json"
"$BIN" set --photo-metadata iphone-location --photo-metadata-file "$WORK/meta.json" --device "$UDID" >/dev/null
launch_env FIXTURE_CAPTURE_PHOTO=1
wait_field photoMakerNote true && [ -n "$(field photoDateTimeOriginal)" ] && [ -n "$(field photoOffsetTimeOriginal)" ] \
    && pass "iphone metadata: capture time, offset and MakerNote" || fail "iphone metadata"
[ "$(field photoGPSLatitude)" = "37.3349" ] && [ "$(field photoLensModel)" = "e2e lens" ] \
    && pass "iphone-location metadata: GPS, with file overrides applied" \
    || fail "metadata GPS/overrides: lat '$(field photoGPSLatitude)', lens '$(field photoLensModel)'"
"$BIN" set --photo-metadata minimal --device "$UDID" >/dev/null

# --- Multi-lens devices -----------------------------------------------------------
launch_env FIXTURE_DEVICE_TYPE=triple
wait_field device "none (no AVCaptureDevice)" && pass "no triple camera unless lenses are configured" \
    || fail "unexpected triple camera: '$(field device)'"
"$BIN" set --lenses ultrawide,wide,tele --device "$UDID" >/dev/null
launch_env FIXTURE_DEVICE_TYPE=triple FIXTURE_ZOOM=6.5 FIXTURE_CAPTURE_PHOTO=1
wait_field device "Static Sim Cam (Back Triple)" && [ "$(field virtual)" = "true" ] \
    && [ "$(field switchOver)" = "2,6" ] && [ "$(field zoomRange)" = "1.0-32.0" ] \
    && pass "triple camera: virtual, switch-over at 2 and 6, zoom 1-32" \
    || fail "triple camera: $(field device) virtual=$(field virtual) switchOver=$(field switchOver) range=$(field zoomRange)"
[ "$(field constituents)" = "AVCaptureDeviceTypeBuiltInUltraWideCamera,AVCaptureDeviceTypeBuiltInWideAngleCamera,AVCaptureDeviceTypeBuiltInTelephotoCamera" ] \
    && pass "triple camera: ultra wide, wide and telephoto constituents" || fail "constituents: '$(field constituents)'"
wait_field photoSourceDeviceType AVCaptureDeviceTypeBuiltInTelephotoCamera \
    && pass "triple camera at 6.5x captures from the telephoto lens" || fail "photo source lens"
"$BIN" set --lenses wide --device "$UDID" >/dev/null

# --- Simulator-wide injection (arm) -----------------------------------------------
# A plain `simctl launch` with no SIMCTL_CHILD_ variables, as a tap on the home
# screen or another tool would launch the app.
"$BIN" set solid:#EE7711 --device "$UDID" --width 640 --height 480 >/dev/null
"$BIN" arm --device "$UDID" >/dev/null
xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
rm -f "$(status_file)"
xcrun simctl launch "$UDID" "$BUNDLE" >/dev/null
wait_field device "Static Sim Cam (Back)" && wait_color "#EE7711" \
    && pass "arm injects into a plain simctl launch" || fail "arm + plain launch"
"$BIN" disarm --device "$UDID" >/dev/null
xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
rm -f "$(status_file)"
xcrun simctl launch "$UDID" "$BUNDLE" >/dev/null
wait_field device "none (no AVCaptureDevice)" \
    && pass "disarm removes the injection" || fail "disarm"

echo
if [ "$failures" -eq 0 ]; then echo "all checks passed"; else echo "$failures check(s) failed"; exit 1; fi
