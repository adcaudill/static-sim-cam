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

**Hot reload.** The dylib polls the config's mtime every 0.5 s. This survives
the CLI's atomic rename and a config that is created after launch. On a change
it re-renders and posts `SSCFrameStoreDidChangeNotification`.

**Failure visibility.** If a configured source can't render (for example, a
deleted image), the frame is solid magenta, and the error goes to the unified
log under subsystem `static-sim-cam`.

## Next milestone: capture hooks (the spike)

See the ordered plan at the top of `Injected/Sources/SSCCaptureHooks.m`:
device discovery → input/session → video data output → preview layer →
metadata output → photo output → image picker. Each step ships with an e2e
assertion against the fixture app's status labels.

### Open questions

- Does a simulator-wide `arm` reach apps launched by XCUITest under
  `xcodebuild test`? Xcode's own *Run* overrides `DYLD_INSERT_LIBRARIES`
  (per simulator-camera's docs). Test-runner launches are unverified.
- Which iOS simulator runtimes to support. Plan a CI matrix of 2–3 runtimes,
  because private-API drift is the main maintenance cost.
- Signing and notarizing the release tarball (CLI + dylib) under the project's
  Developer ID; Homebrew tap.
