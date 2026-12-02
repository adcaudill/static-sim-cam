# AGENTS.md

Guidance for coding agents (and humans) working on this repository. To
*use* static-sim-cam to drive a simulator, see
[`docs/agents.md`](docs/agents.md) instead.

## What this is

A CLI (`Sources/`) plus a dylib injected into iOS Simulator apps
(`Injected/`), which fakes AVFoundation's capture stack with static frames.
Design and rationale: [`docs/design.md`](docs/design.md).

## Hard rules

- **Static sources only.** No video, no host camera, no screen capture, no
  frame streaming from the Mac. `make privacy` (`Scripts/check-no-capture.sh`)
  fails the build if the CLI links capture APIs. Don't weaken it, and don't
  add features that cross this line.
- **Never build the native capture graph.** Every `AVCaptureSession` is
  virtual. iOS 26+ simulators have no capture devices, so anything that falls
  through to AVFoundation's real implementation breaks.
- **Keep the CLI contract stable.** Exit codes (64/65/66/70/74, and 1 for
  `doctor`), `error.code` strings, and `--json` emitting exactly one object
  are relied on by scripts and agents. Add fields; don't rename or remove them.
- **Config is versioned** (`schemaVersion`). `SSCConfig` (ObjC) is the only
  validator, and the Swift side round-trips through it.

## Commands

```sh
make build                 # CLI + fat dylib (build/bin, build/lib)
make test                  # unit tests (swift test), no simulator needed
make privacy               # the no-capture invariant
make fixture               # fixture app + UI tests (needs xcodegen)
make e2e UDID=<udid>       # ~40 checks against a booted simulator
make e2e-xcuitest UDID=<udid>
make compat UDID=<udid>    # expo-camera + VisionCamera apps (slow; needs Node, CocoaPods)
NOTARIZE=0 Scripts/release.sh 0.0.0-test   # signed release build (needs a Developer ID)
```

Before opening a PR that touches `Sources/` or `Injected/`: `make test
privacy` plus both e2e suites on a booted simulator. If you changed the
capture hooks, run `make compat` too.

## Where things go

| Change | Also update |
|---|---|
| New AVFoundation behaviour in the dylib | A fixture status field (`Fixtures/FixtureApp/Sources/FixtureApp.swift`), an e2e check (`Scripts/e2e-smoke.sh`), README "What apps get" |
| New CLI command or flag | `--help` text, README usage, `docs/agents.md` (and the JSON examples if output changes) |
| Rendering (patterns, codes) | `Sources/SSCRender`. It's compiled into both the CLI and the dylib, so `render` stays pixel-identical to the app's frames |
| New top-level directory needed by CI | **Both** path lists in `.github/workflows/ci.yml` (the trigger and the `changes` job) |
| Compat results | `Compat/README.md` table |

## Dylib conventions (`Injected/Sources`)

- Fakes (`SSCFakes.m`) are allocated without AVFoundation's initialisers, and
  their `-dealloc` is routed to `NSObject` (`SSCUseNSObjectDealloc`). When a
  hook replaces an object returned from `alloc`, discard the original with
  `SSCDiscardUninitialized`, or its real `-dealloc` crashes.
- Built with `-Werror` (deprecations excepted, since the fakes implement
  deprecated API on purpose). Minimum iOS 17.
- Log with `SSCLog` (subsystem `static-sim-cam`).
- Debug aids: `STATIC_SIM_CAM_FORCE=1` (inject anywhere),
  `STATIC_SIM_CAM_DISABLE=1`, `STATIC_SIM_CAM_DUMP_FRAME`.

## Gotchas (learned the hard way)

- **Build before booting a simulator** in CI. A booting, or freshly booted,
  simulator slows builds about 6x on hosted runners.
- **`arm` doesn't reach XCUITest launches.** XCUITest uses `env --xctest` and
  the `XCUIApplication` helper.
- **Vision on the simulator:** barcode request revisions 3+ return nothing,
  and the GPU path fails. The dylib pins to CPU, tries revisions newest-first,
  and falls back to Core Image for QR.
- **The simulator has no accelerometer.** Libraries that read device
  orientation from it (VisionCamera's default) crash or misbehave. That's an
  app-side setting, not something the dylib fakes.
- **YCbCr conversion** uses an explicit vImage Rec.709 matrix. Core Image
  colour-manages and shifts colours, which breaks pixel assertions.
- **GitHub PR path filters apply to the whole PR diff**, so
  `Scripts/ci-should-run.sh` checks what each push changed.
- `launchctl setenv` (used by `arm`) is lost when the simulator shuts down.

## CI

| Workflow | Runs |
|---|---|
| `ci.yml` | Pushes to main and PRs touching build/test paths: unit tests, release build, privacy, doctor; e2e + XCUITest on a simulator |
| `compat.yml` | Nightly, if relevant code changed, and on PRs touching `Compat/` |
| `release.yml` | `v*` tags (draft release) and manual dry runs. Approval-gated `release` environment; see [`docs/releasing.md`](docs/releasing.md) |

CI is slow (macOS runners, simulator boot), so batch changes into as few
pushes as practical.

## Commits

Imperative subject lines, optionally prefixed with the area (`CI:`,
`Compat:`, `Docs:`). Explain *why* in the body when it isn't obvious.
