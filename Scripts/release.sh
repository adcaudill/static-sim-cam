#!/bin/bash
# Builds, signs, notarizes and packages a release.
#
# Usage: Scripts/release.sh <version>        e.g. 0.1.0 (no leading "v")
#
# Produces build/dist/static-sim-cam-<version>-macos.tar.gz (+ .sha256):
#   static-sim-cam-<version>/bin/static-sim-cam                     (arm64 + x86_64)
#   static-sim-cam-<version>/lib/static-sim-cam/libStaticSimCam.dylib (iOS Simulator)
#   static-sim-cam-<version>/LICENSE, README.md
#
# Env:
#   SIGN_IDENTITY      codesign identity (default: "Developer ID Application",
#                      which must match exactly one identity in the keychains)
#   EXPECTED_TEAM_ID   if set, fail unless the signature carries this team ID
#   NOTARY_KEY_PATH    App Store Connect API key (.p8) for notarytool
#   NOTARY_KEY_ID      its key ID
#   NOTARY_ISSUER_ID   its issuer ID
#   NOTARIZE=0         sign but skip notarization (local dry runs)
set -euo pipefail

# stdout carries only the tarball path (CI captures it). Everything else,
# including build tools that log to stdout, goes to stderr.
exec 3>&1 1>&2

VERSION="${1:?usage: $0 <version>}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] \
    || { echo "error: '$VERSION' is not a semantic version (no leading v)" >&2; exit 64; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
NOTARIZE="${NOTARIZE:-1}"
if [ "$NOTARIZE" != 0 ]; then
    : "${NOTARY_KEY_PATH:?set NOTARY_KEY_PATH (or NOTARIZE=0)}"
    : "${NOTARY_KEY_ID:?set NOTARY_KEY_ID}"
    : "${NOTARY_ISSUER_ID:?set NOTARY_ISSUER_ID}"
fi

NAME="static-sim-cam-$VERSION"
DIST="$ROOT/build/dist"
STAGE="$DIST/$NAME"
TARBALL="$DIST/$NAME-macos.tar.gz"
VERSION_FILE="Sources/static-sim-cam/Version.swift"
TMP="$(mktemp -d)"

# Stamp the version for this build only; the committed file stays "-dev".
cp "$VERSION_FILE" "$TMP/Version.swift"
trap 'cp "$TMP/Version.swift" "$ROOT/$VERSION_FILE"; rm -rf "$TMP"' EXIT
sed -i '' "s/^let staticSimCamVersion = .*/let staticSimCamVersion = \"$VERSION\"/" "$VERSION_FILE"
grep -q "\"$VERSION\"" "$VERSION_FILE" || { echo "error: failed to stamp $VERSION_FILE" >&2; exit 70; }

rm -rf "$STAGE" "$TARBALL" "$TARBALL.sha256"
mkdir -p "$STAGE/bin" "$STAGE/lib/static-sim-cam"

echo "==> Building CLI (universal)" >&2
SWIFT_ARGS=(-c release --arch arm64 --arch x86_64 --product static-sim-cam)
swift build "${SWIFT_ARGS[@]}"
cp "$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)/static-sim-cam" "$STAGE/bin/"

echo "==> Building simulator dylib" >&2
ARCHS="arm64 x86_64" Injected/build.sh "$STAGE/lib/static-sim-cam" >/dev/null
cp LICENSE README.md "$STAGE/"

echo "==> Checks" >&2
for f in "$STAGE/bin/static-sim-cam" "$STAGE/lib/static-sim-cam/libStaticSimCam.dylib"; do
    archs="$(lipo -archs "$f")"
    [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] \
        || { echo "error: $f has archs '$archs', expected arm64 + x86_64" >&2; exit 70; }
done
Scripts/check-no-capture.sh "$STAGE/bin/static-sim-cam"
# Installed the usual way (a bin/ symlink on PATH, run from elsewhere), the
# CLI must still find the dylib in its own prefix.
mkdir -p "$TMP/path"
ln -s "$STAGE/bin/static-sim-cam" "$TMP/path/static-sim-cam"
(cd / && env -u STATIC_SIM_CAM_DYLIB PATH="$TMP/path:$PATH" static-sim-cam doctor --json) \
    | python3 -I -c 'import json,sys; c={x["name"]:x for x in json.load(sys.stdin)["checks"]}["dylib"]; print(c["detail"], file=sys.stderr); sys.exit(0 if c["ok"] else 1)' \
    || { echo "error: installed CLI can't find its dylib" >&2; exit 70; }
reported="$("$STAGE/bin/static-sim-cam" --version)"
[ "$reported" = "$VERSION" ] || { echo "error: binary reports '$reported', expected '$VERSION'" >&2; exit 70; }

echo "==> Signing with \"$SIGN_IDENTITY\"" >&2
# Hardened runtime + secure timestamp: both required for notarization.
for f in "$STAGE/bin/static-sim-cam" "$STAGE/lib/static-sim-cam/libStaticSimCam.dylib"; do
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$f"
    codesign --verify --strict --verbose=2 "$f"
    team="$(codesign -dv "$f" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
    if [ -n "${EXPECTED_TEAM_ID:-}" ] && [ "$team" != "$EXPECTED_TEAM_ID" ]; then
        echo "error: $f signed by team '$team', expected '$EXPECTED_TEAM_ID'" >&2; exit 70
    fi
    echo "signed $(basename "$f") (team $team)" >&2
done
# The signed binary still has to run (hardened runtime, no entitlements).
"$STAGE/bin/static-sim-cam" --version >/dev/null

if [ "$NOTARIZE" != 0 ]; then
    echo "==> Notarizing" >&2
    # notarytool takes a zip; the tarball itself can't be submitted. Neither a
    # bare binary nor a dylib can be stapled, so Gatekeeper looks the ticket
    # up online on first run.
    ditto -c -k --keepParent "$STAGE" "$TMP/$NAME.zip"
    NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
    xcrun notarytool submit "$TMP/$NAME.zip" "${NOTARY_AUTH[@]}" --wait --timeout 30m \
        --output-format json > "$TMP/submit.json" || true
    id="$(plutil -extract id raw -o - "$TMP/submit.json" 2>/dev/null || true)"
    status="$(plutil -extract status raw -o - "$TMP/submit.json" 2>/dev/null || true)"
    echo "submission ${id:-?}: ${status:-unknown}" >&2
    if [ -n "$id" ]; then
        xcrun notarytool log "$id" "${NOTARY_AUTH[@]}" >&2 || true
    else
        cat "$TMP/submit.json" >&2
    fi
    [ "$status" = "Accepted" ] || { echo "error: notarization did not succeed" >&2; exit 70; }
fi

echo "==> Packaging" >&2
COPYFILE_DISABLE=1 tar -C "$DIST" -czf "$TARBALL" "$NAME"
(cd "$DIST" && shasum -a 256 "$(basename "$TARBALL")" > "$(basename "$TARBALL").sha256")
cat "$TARBALL.sha256"
echo "$TARBALL" >&3
