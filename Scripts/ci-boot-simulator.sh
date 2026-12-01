#!/bin/bash
# Boots the newest available iPhone simulator and waits until it is ready.
# Prints its UDID on stdout (progress goes to stderr). Used by CI workflows.
#
# On hosted runners, call this AFTER building: a booting (and freshly booted)
# simulator saturates the machine, and builds started meanwhile run ~6x slower.
set -euo pipefail

UDID="$(xcrun simctl list devices available --json | python3 -I -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
print(next(d["udid"] for runtime in sorted(devices, reverse=True) if "iOS" in runtime
           for d in devices[runtime] if d["name"].startswith("iPhone")))')"

echo "booting $UDID" >&2
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b >&2
echo "$UDID"
