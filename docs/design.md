# Design

## Goals

- A CLI-first, scriptable camera for the iOS Simulator, aimed at CI and AI agents.
- Static sources only: still images, test patterns, generated barcodes.
  No video, no host camera, no screen capture. This is enforced, not just
  promised (`Scripts/check-no-capture.sh`).
- No daemon, no GUI, no system extension, no app changes.
- Deterministic frames, so screenshot and pixel assertions are stable.

## Prior art (reviewed Nov 2026)

| Project | Mechanism | Notes |
|---|---|---|
| tddworks/baguette `Injected/VirtualCamera` | `DYLD_INSERT_LIBRARIES` + AVFoundation swizzling; frames via mmap `/tmp/SimCam.bgra` | Vendored from `asc-pro/SimCam`, which now returns 404. Webcam-oriented: 1280px cap, frames go stale after ~1 s, so stills are re-written at 30 fps. |
| kaarl77/mock-my-cam | Unmodified copy of baguette's dylib + menu-bar app | Unsigned. |
| dautovri/SimulatorCamera | CMIO system extension, plus an injected dylib | Its README says CMIO doesn't reach iOS 26.5/27 simulators, so it injects too. |
| huyhunhngc/simulator-camera | Loader dylib → framework, user apps only; shm in `/Users/Shared` | CLI requires the GUI app running. Documents the Xcode-Run `DYLD_INSERT_LIBRARIES` override. |
| mkemalgokce/fauxcam | Injected dylib + Unix socket; LLDB stop-hook mode | CLI and app released separately. |

Every working approach injects a dylib and fakes the **entire** capture graph
at the public AVFoundation boundary, because iOS 26+ simulators expose no
`AVCaptureDevice` at all. This was confirmed here on iOS 27.2 with
`Fixtures/FixtureApp`.

## Architecture

**Config contract.** `devices/<UDID>/config.json` under the state directory.
The format is versioned with `schemaVersion`. `SSCConfig` (ObjC) is the single
validator; the Swift side round-trips through it before writing. The path is
passed to the dylib in `STATIC_SIM_CAM_CONFIG`, because inside the simulator
`HOME` is the simulator's container.

**Shared renderer.** `Sources/SSCRender` is compiled into both the macOS CLI
(SwiftPM) and the simulator dylib (`Injected/build.sh`). That means
`static-sim-cam render` matches what the app receives pixel for pixel, and
rendering is unit-tested on macOS.

**Injection.**
- `launch`: `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES` for one process. This is the
  most explicit option.
- `arm`: `launchctl setenv` inside the simulator, merged with any existing
  value (other tools may inject too). It is lost when the simulator shuts down.
  The dylib activates only in `/Containers/Bundle/Application/` executables
  and not in `.appex` extensions; `STATIC_SIM_CAM_FORCE=1` overrides this.
  It reaches `simctl launch` and home-screen launches, **but not apps launched
  by XCUITest** (verified on iOS 27.2): under `arm` the dylib loads into
  neither the app nor the test runner, with or without Main Thread Checker.
- XCUITest: `env --xctest` emits `TEST_RUNNER_STATIC_SIM_CAM_DYLIB` and
  `TEST_RUNNER_STATIC_SIM_CAM_CONFIG`. `xcodebuild` strips the prefix and hands
  them to the runner, and the `XCUIApplication.injectStaticSimCam()` helper
  copies them into `launchEnvironment` (appending to any existing
  `DYLD_INSERT_LIBRARIES`). The dylib path deliberately travels under a
  non-`DYLD_` name: a `TEST_RUNNER_DYLD_INSERT_LIBRARIES` would inject into
  the runner itself and replace XCTest's own value.

**Hot reload.** The dylib polls the config's mtime every 0.5 s. This survives
the CLI's atomic rename and a config that is created after launch. On a change
it re-renders and posts `SSCFrameStoreDidChangeNotification`.

**Failure visibility.** If a configured source can't render (for example, a
deleted image), the frame is solid magenta, and the error goes to the unified
log under subsystem `static-sim-cam`.

## Capture hooks

`Injected/Sources/`:

| File | Role |
|---|---|
| `SSCFakes.m` | Fake `AVCaptureDevice` (back/front), format, frame-rate range, input, connection and metadata objects. They are subclasses allocated without `-init`, and `-dealloc` is routed to `NSObject` |
| `SSCCaptureHooks.m` | Device discovery, inputs, the virtual session, video-data and metadata outputs, the 30 fps delivery timer, and the preview layer |
| `SSCPhotoOutput.m` | `AVCapturePhotoOutput`: fake `AVCapturePhoto` and resolved settings, full delegate sequence |
| `SSCFrameStore.m` | Renders frames and caches the per-format buffers and detected codes |

Design rules, learned from the prior art and confirmed on iOS 27.2:

- **Every session is virtual.** Adding a real output to a source-less native
  session blocks for seconds while it waits for a graph that never starts
  (baguette documents a ~9 s stall). Inputs, outputs and running state live in
  `SSCSessionState`, and `beginConfiguration`/`commitConfiguration` are
  no-ops.
- **Never run a native initialiser with a fake.** `AVCaptureDeviceInput`
  returns a fake input for a fake device, and the preview layer is initialised
  with a nil session and then attached virtually.
- **Fake connections answer `sourceDevice`** (private), because AVFoundation
  reads it when configuring outputs.
- **Static frames make derived data cheap.** YCbCr conversions (vImage
  Rec.709, no colour management, so RGB round-trips) and barcode detection
  run once per config change.
- **Barcode detection on the simulator:** the ML-based Vision revisions (3
  and later) run but return no results, while revisions 1–2 work. The
  detector tries revisions newest first. Generated codes skip detection
  entirely, since their payload and position are already known.

The fixture app (`Fixtures/FixtureApp`) is plain AVFoundation. It writes its
observations to `tmp/status.json`, and `Scripts/e2e-smoke.sh` asserts on
that file: device names, frame flow, exact centre colour per pixel format,
metadata for generated and detected codes, front camera, photo delegate
sequence and photo content.

### Manually wired sessions

Some apps (VisionCamera 5, multi-output apps) build the graph themselves:
`addInputWithNoConnections`, `addOutputWithNoConnections`, then
`AVCaptureConnection(inputPorts:output:)` or
`(inputPort:videoPreviewLayer:)` and `addConnection`. To support that:

- `SSCDeviceInput` exposes `SSCInputPort`s for video and metadata objects.
- The connection initialisers return an `SSCConnection` carrying those ports.
- `canAddConnection`/`addConnection`/`removeConnection` attach it to its
  output or preview layer.
- The `…WithNoConnections` variants no longer create automatic connections.

**Replaced allocations.** When an `-init` hook returns a fake instead of
`self`, ARC releases the original allocation, and AVFoundation's `-dealloc`
then runs on an object that was never initialised. For connections this
crashed. `SSCDiscardUninitialized` re-classes such objects to an ivar-less
subclass that deallocates through `NSObject`.

### Orientation model

Real cameras deliver landscape sensor pixels and express orientation
separately: connection rotation for video buffers, EXIF for photos. Libraries
written for hardware depend on that. expo-camera crops raw photo pixels to the
preview's aspect *as if they were landscape*, so upright pixels came out as a
landscape strip.

Decision (option B of three):

- **Photos** follow the hardware encoding. With the photo connection at
  `videoRotationAngle` 90/180/270, the pixels are the configured frame rotated
  back by that angle, the EXIF orientation is 6/3/8, and `photoDimensions` are
  the stored pixels. Anything that honours EXIF displays exactly the configured
  frame. With rotation 0 (the default), pixels are upright and tagged 1.
  `videoOrientation` is a view onto `videoRotationAngle`, as in AVFoundation.
- **Video frames and the preview** stay upright, exactly as configured.
  Rotation is recorded and reported but not applied to video pixels (option
  C, full emulation, was not chosen). Mirroring is recorded, not applied.

Verified by e2e (rotation 90 → sensor-orientation pixels, EXIF 6, and the grid's
red corner top-left once displayed) and by the compat apps: expo-camera now
returns a portrait photo cropped to the preview (884×1920 from 1440×1920, as a
device would), and VisionCamera reports raw `1920x1440` with orientation
`right`.

### CI

Three workflows. The first two stay off the macOS runners unless they're needed:

| Workflow | Runs when | Jobs |
|---|---|---|
| `ci.yml` | pushes to `main` and PRs touching `Sources`, `Tests`, `Injected`, `Fixtures`, `Scripts`, `Makefile`, `Package.*` or the workflow; manual | `build-test` (unit tests, fat build, privacy, doctor, unsigned release dry run) and `e2e` (smoke + XCUITest), in parallel |
| `compat.yml` | nightly if relevant files changed on `main` in the last 25 hours; PRs touching `Compat/` (except Markdown) or the workflow; manual | one job per compat app |
| `release.yml` | `v*` tags; manual dry run from `main` | build, sign, notarize, draft release, behind the approval-gated `release` environment ([releasing.md](releasing.md)) |

GitHub evaluates `pull_request` path filters against the *whole PR diff*, so
on their own they re-run everything on every push to a PR that once touched a
filtered path. Each workflow therefore starts with a cheap Ubuntu `changes`
job (`Scripts/ci-should-run.sh`). For pushes to an open PR it diffs the push
itself (`before..after`) and skips the macOS jobs if nothing relevant
changed, falling back to running after a force-push. Superseded PR runs are
cancelled; runs on `main` are not.

On hosted runners, build before booting the simulator
(`Scripts/ci-boot-simulator.sh`): a booting, and freshly booted, simulator
slows builds about 6x.

### Not yet covered

- `UIImagePickerController` camera UI.
- Zoom applied to pixels (a centre crop). The factor is stored and read
  back, and selects a virtual device's lens, but frames are unchanged.
- An HDR gain map in iPhone-profile photos. The MakerNote is a small
  representative subset.
- Rotating the simulator in e2e tests: there is no `simctl` command for it,
  so the RotationCoordinator's landscape angles are covered only by the
  mapping, not by a test.
- Applying connection rotation/mirroring to pixels. This is deliberately
  off: frames arrive as configured.
- `AVCaptureMultiCamSession`, depth, RAW, Live Photos, movie recording and
  audio.
- Flutter `camera` and ML Kit are untested (VisionCamera and expo-camera are
  covered by `Compat/`).

### Open questions

- Xcode's *Run* (⌘R) sets its own `DYLD_INSERT_LIBRARIES`, which overrides
  `arm` (per simulator-camera's docs; unverified here). Scheme-based setup
  using `static-sim-cam env` is untested.
- Maestro and other launchers are untested.
- Which iOS simulator runtimes to support. Plan a CI matrix of 2–3 runtimes,
  because private-API drift is the main maintenance cost.
- Homebrew tap. (Signing and notarization: [releasing.md](releasing.md).)
