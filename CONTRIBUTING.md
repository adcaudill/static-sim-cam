# Contributing

Thanks for helping. Bug reports, compatibility results for other camera
libraries, and fixes are all welcome.

## Scope

static-sim-cam serves **static** frames only: still images, test patterns
and generated barcodes. Changes that add video, a host camera, screen capture
or streaming frames from the Mac won't be accepted. That boundary is the
project's main privacy promise, and CI enforces it.

## Reporting a bug

Include:
- `static-sim-cam doctor --json` output (Xcode, runtime, dylib).
- How the app was launched (`launch`, `arm`, XCUITest, Xcode) and which
  camera API or library it uses.
- Dylib logs:
  `xcrun simctl spawn <udid> log stream --predicate 'subsystem == "static-sim-cam"'`

If an app sees no camera, first check [`docs/agents.md`](docs/agents.md#troubleshooting).
It's usually a launch that wasn't injected.

## Making changes

[`AGENTS.md`](AGENTS.md) has the build and test commands, conventions and
known gotchas. It's written for both people and coding agents. In short:

```sh
make test privacy
make e2e UDID=<booted-simulator-udid>
make e2e-xcuitest UDID=<booted-simulator-udid>
```

New AVFoundation behaviour needs an e2e check against the fixture app. Keep
the CLI's exit codes and `--json` output backward compatible.

By contributing, you agree that your contributions are licensed under the
project's MIT license.
