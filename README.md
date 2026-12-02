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

## Install

Requires macOS with Xcode 26+ and an iOS 17+ simulator runtime.

With Homebrew:

```sh
brew install adcaudill/tap/static-sim-cam
static-sim-cam doctor
```

Or from a [release](https://github.com/adcaudill/static-sim-cam/releases)
tarball. Both install the same build, signed with the project's Developer ID
and notarized:

```sh
V=0.1.0
curl -fsSLO "https://github.com/adcaudill/static-sim-cam/releases/download/v$V/static-sim-cam-$V-macos.tar.gz"
shasum -a 256 static-sim-cam-$V-macos.tar.gz   # compare with the .sha256 on the release page
mkdir -p ~/.local/opt && tar -xzf static-sim-cam-$V-macos.tar.gz -C ~/.local/opt
ln -sf ~/.local/opt/static-sim-cam-$V/bin/static-sim-cam /usr/local/bin/static-sim-cam
static-sim-cam doctor
```

Keep `bin/` and `lib/` together: the CLI finds its simulator dylib at
`../lib/static-sim-cam/` relative to the real binary, and a symlink to it is fine.

From source: `make build && make install PREFIX=/usr/local`.

**For agents and CI scripts:** [`docs/agents.md`](docs/agents.md) covers the
command sequence, the JSON contract and troubleshooting.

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
| `AVCaptureDevice` discovery | Back and front wide-angle cameras ("Static Sim Cam (Back/Front)"), via `default(for:)`, `default(_:for:position:)`, `DiscoverySession` and `deviceWithUniqueID:`. With `set --lenses`, also ultra wide and telephoto cameras and the matching virtual device (triple, dual wide or dual) with `constituentDevices` and switch-over zoom factors |
| `AVCaptureDevice` zoom | `videoZoomFactor` is stored, clamped to the device's range and read back (KVO too); `rampToVideoZoomFactor(_:withRate:)` ramps it. On a virtual device the zoom picks the lens photos come from. Frames aren't cropped |
| `AVCaptureDevice.RotationCoordinator` | Follows the simulator: capture angle from the device orientation (portrait 90°), preview angle from the preview layer's interface orientation (0° without a layer in a window). KVO updates when the simulator rotates |
| `AVCaptureSession` | Virtual: inputs and outputs are tracked, `isRunning`, KVO and start/stop notifications behave normally, and the native capture graph is never built |
| `AVCaptureVideoDataOutput` | 30 fps sample buffers in the requested format: BGRA, 420f (the default) or 420v. Late frames are dropped when `alwaysDiscardsLateVideoFrames` is set |
| `AVCaptureVideoPreviewLayer` | Shows the frame and honours `videoGravity`. Coordinate conversions and `transformedMetadataObject(for:)` work |
| `AVCaptureMetadataOutput` | Generated codes are reported with their exact payload and position. Codes inside images are found with Vision, falling back to Core Image for QR. `rectOfInterest` is respected |
| `AVCapturePhotoOutput` | Full delegate sequence, ending in a JPEG of the current frame. Orientation is encoded as hardware does it: with a connection rotation set, pixels are in sensor orientation plus a matching EXIF tag, so the displayed photo is the configured frame. Metadata is minimal by default; `set --photo-metadata iphone` adds what an iPhone writes (capture time and offset, camera and lens, exposure, an Apple MakerNote; `iphone-location` adds GPS), and `--photo-metadata-file` merges exact values over it |

Video frames and the preview are delivered **upright and unrotated, exactly
as configured**. Connection rotation and mirroring requests are recorded and
reported back, but they don't change video pixels. Photos follow the hardware
encoding described above. To test a portrait app, use a portrait frame
(`--width 1440 --height 1920`).

Apps that wire sessions by hand (`addInputWithNoConnections`,
`AVCaptureConnection(inputPorts:output:)`, `addConnection`) are supported too:
camera inputs expose video and metadata-object ports.

Not supported: audio, movie recording (`AVCaptureMovieFileOutput`),
`UIImagePickerController` camera UI, depth, RAW, multi-cam.

**Camera libraries:** expo-camera and react-native-vision-camera are tested.
See [`Compat/README.md`](Compat/README.md) for results and known issues.

## Usage

```sh
static-sim-cam set pattern:grid                 # orientation grid (default)
static-sim-cam set pattern:bars                 # colour bars
static-sim-cam set solid:#FF8800
static-sim-cam set image:./receipt.jpg --fit fill
static-sim-cam set qr:"https://example.com"     # also code128: pdf417: aztec:
static-sim-cam set image:./selfie.png --position front
static-sim-cam set --lenses ultrawide,wide,tele         # adds a triple camera (wide = single camera again)
static-sim-cam set --photo-metadata iphone              # realistic EXIF; minimal | iphone | iphone-location

static-sim-cam render qr:hello -o preview.png   # exactly what the app will see
static-sim-cam launch com.example.app --grant-camera   # inject into one launch
static-sim-cam launch com.example.app --env KEY=VALUE -- -someFlag value   # plus env and app arguments
static-sim-cam arm      # inject into apps launched normally on the simulator (not XCUITest)
static-sim-cam disarm
static-sim-cam env      # the variables, for launchers this tool doesn't drive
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

### Which injection to use

| Launched by | Use |
|---|---|
| `xcrun simctl launch` (scripts, agents) | `static-sim-cam launch <bundle-id>`, or `arm` |
| Home-screen taps, other tools using `simctl launch` | `arm` (lasts until the simulator shuts down) |
| XCUITest (`XCUIApplication.launch()`) | `env --xctest` + the helper below. **`arm` does not reach these launches** |

### XCUITest

Apps launched by `XCUIApplication` don't inherit the simulator-wide
environment, so `arm` has no effect on them. Inject per launch instead:

1. Copy [`XCUIApplication+StaticSimCam.swift`](Fixtures/FixtureApp/UITests/XCUIApplication+StaticSimCam.swift)
   into your UI-test target, and call it before launching:

   ```swift
   let app = XCUIApplication()
   app.injectStaticSimCam()   // no-op when the variables aren't set
   app.launch()
   ```

2. Export the variables, then run the tests:

   ```sh
   static-sim-cam set qr:"https://example.com" --device "$UDID"
   eval "$(static-sim-cam env --xctest --device "$UDID" | sed 's/^/export /')"
   xcodebuild test -scheme MyApp -destination "id=$UDID"
   ```

`env --xctest` prints `TEST_RUNNER_`-prefixed variables. `xcodebuild` passes
them to the test runner, and the helper forwards them to the app. The source
can still be changed with `set` while the tests run.

## Building

Requires Xcode 26+ and, for the fixture app, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
make build      # build/bin/static-sim-cam + build/lib/static-sim-cam/libStaticSimCam.dylib
make test       # unit tests
make privacy    # assert the CLI cannot access host cameras
make e2e UDID=<booted-simulator-udid>
make e2e-xcuitest UDID=<booted-simulator-udid>
```

Releases are signed and notarized in CI; see [docs/releasing.md](docs/releasing.md).

## Layout

| Path | What |
|---|---|
| `Sources/SSCRender` | ObjC config parser and frame renderer, shared by the CLI and the dylib |
| `Sources/StaticSimCamCore` | Swift: config model, simctl, device store, env merging |
| `Sources/static-sim-cam` | CLI (swift-argument-parser) |
| `Injected/` | Simulator dylib: loader, frame store, AVFoundation hooks |
| `Fixtures/FixtureApp` | Plain AVFoundation app (and UI tests) used by e2e tests |
| `Compat/` | Third-party camera library apps and their runner |
| `Scripts/` | Privacy check, e2e tests, CI helpers, release build |
| `docs/` | Design notes, agent guide, release process |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md) and [`AGENTS.md`](AGENTS.md).
Security issues: [`SECURITY.md`](SECURITY.md).

## License

MIT
