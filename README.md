# static-sim-cam

A command-line camera for the iOS Simulator, built for CI and AI agents.

The iOS Simulator has no camera. `static-sim-cam` gives simulator apps one,
showing **still images, test patterns and generated barcodes only**. It never
touches a host camera, video, or screen, and CI checks that on every build
(`make privacy`).

> **Status: early, working.** Unmodified AVFoundation apps on iOS 27
> simulators see back and front cameras. They get video frames (BGRA, 420f,
> 420v), a live preview, barcode metadata, and still photos. Verified by
> `make e2e`; see [What apps get](#what-apps-get) and
> [`docs/design.md`](docs/design.md).

## How it works

```
static-sim-cam set qr:hello            static-sim-cam launch <bundle-id>
        │                                       │  SIMCTL_CHILD_DYLD_INSERT_LIBRARIES
        ▼                                       ▼
~/Library/Application Support/       ┌─ simulator app ────────────────────┐
  static-sim-cam/devices/<UDID>/     │ libStaticSimCam.dylib              │
    config.json  ──── reads, ──────▶ │  renders frame once (same renderer │
    assets/           hot-reloads    │  as `static-sim-cam render`)       │
                                     │  fakes AVCaptureDevice / Session / │
                                     │  outputs / preview layer           │
                                     └────────────────────────────────────┘
```

There is no daemon and no frame pump. The CLI writes a small JSON file and exits.
The injected dylib renders the static frame itself and reloads it when the
file changes.

## What apps get

| AVFoundation API | Behaviour |
|---|---|
| `AVCaptureDevice` discovery | Back and front wide-angle cameras ("Static Sim Cam (Back/Front)"), via `default(for:)`, `default(_:for:position:)`, `DiscoverySession` and `deviceWithUniqueID:` |
| `AVCaptureSession` | Virtual: inputs and outputs are tracked, `isRunning`, KVO and start/stop notifications behave normally, and the native capture graph is never built |
| `AVCaptureVideoDataOutput` | 30 fps sample buffers in the requested format: BGRA, 420f (the default) or 420v. Late frames are dropped when `alwaysDiscardsLateVideoFrames` is set |
| `AVCaptureVideoPreviewLayer` | Shows the frame and honours `videoGravity`. Coordinate conversions and `transformedMetadataObject(for:)` work |
| `AVCaptureMetadataOutput` | Generated codes are reported with their exact payload and position. Codes inside images are found with Vision, falling back to Core Image for QR. `rectOfInterest` is respected |
| `AVCapturePhotoOutput` | Full delegate sequence, ending in a JPEG of the current frame |

Frames are delivered **upright and unrotated, exactly as configured**.
Connection rotation and mirroring requests are recorded and reported back, but
they don't change the pixels. To test a portrait app, use a portrait frame
(`--width 1440 --height 1920`).

Not supported: audio, movie recording (`AVCaptureMovieFileOutput`),
`UIImagePickerController` camera UI, depth, RAW, multi-cam.

## Usage

```sh
static-sim-cam set pattern:grid                 # orientation grid (default)
static-sim-cam set pattern:bars                 # colour bars
static-sim-cam set solid:#FF8800
static-sim-cam set image:./receipt.jpg --fit fill
static-sim-cam set qr:"https://example.com"     # also code128: pdf417: aztec:
static-sim-cam set image:./selfie.png --position front

static-sim-cam render qr:hello -o preview.png   # exactly what the app will see
static-sim-cam launch com.example.app --grant-camera   # inject into one launch
static-sim-cam arm      # inject into every app on the simulator (XCUITest, Maestro)
static-sim-cam disarm
static-sim-cam status --json
static-sim-cam doctor
static-sim-cam reset
```

- `--device booted|<udid>|<name>` selects the simulator. `booted` requires
  exactly one booted simulator. Config is per simulator, so parallel CI shards
  don't interfere.
- `--json` prints a single JSON object on stdout, errors included
  (`{"error": {"code", "message", "exitCode"}}`).
- Exit codes are stable: `64` bad argument, `65` device not found or ambiguous,
  `66` dylib missing, `70` simctl failure, `74` I/O.
- The orientation grid has red, green, blue and yellow corners (TL, TR, BL, BR)
  and a `TOP` label, so screenshot tests can assert rotation and mirroring.

Dylib logs:
`xcrun simctl spawn booted log stream --predicate 'subsystem == "static-sim-cam"'`

## Building

Requires Xcode 26+ and, for the fixture app, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
make build      # build/bin/static-sim-cam + build/lib/static-sim-cam/libStaticSimCam.dylib
make test       # unit tests
make privacy    # assert the CLI cannot access host cameras
make e2e UDID=<booted-simulator-udid>
```

## Layout

| Path | What |
|---|---|
| `Sources/SSCRender` | ObjC config parser and frame renderer, shared by the CLI and the dylib |
| `Sources/StaticSimCamCore` | Swift: config model, simctl, device store, env merging |
| `Sources/static-sim-cam` | CLI (swift-argument-parser) |
| `Injected/` | Simulator dylib: loader, frame store, AVFoundation hooks |
| `Fixtures/FixtureApp` | Plain AVFoundation app used by e2e tests |
| `Scripts/` | Privacy check, e2e smoke test |

## License

MIT
