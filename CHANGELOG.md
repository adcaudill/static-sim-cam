# Changelog

All notable changes are recorded here. Versions follow
[Semantic Versioning](https://semver.org/). Until 1.0, minor versions may
change the CLI's behaviour; exit codes and `--json` fields stay backward
compatible.

## Unreleased

## 0.2.0 - 2026-12-03

Camera behaviour found missing when testing a real app.

- `launch` passes arguments after `--` to the app, and `--env KEY=VALUE`
  (repeatable) adds environment variables. A `DYLD_INSERT_LIBRARIES` given
  this way is merged with the camera's (#13).
- `AVCaptureDevice.RotationCoordinator` works with the fake cameras: angles
  follow the simulator's device and interface orientation, with KVO (#10).
- Zoom: `videoZoomFactor` is stored, clamped and read back, and
  `rampToVideoZoomFactor(_:withRate:)` ramps it (#11).
- `set --lenses ultrawide,wide,tele` adds ultra wide and telephoto cameras and
  the matching virtual device (triple, dual wide, dual), with constituent
  devices and switch-over zoom factors (#11).
- `set --photo-metadata iphone|iphone-location` writes realistic photo
  metadata (capture time and offset, camera and lens, exposure, MakerNote,
  optional GPS), and `--photo-metadata-file` merges exact values (#12).
- `set` can be run without a source to change only settings.

## 0.1.0 - 2026-12-01

First release.

- CLI: `set`, `render`, `launch`, `arm`, `disarm`, `env` (`--xctest`),
  `status`, `reset`, `doctor`, all with `--json` and stable exit codes.
- Sources: test patterns (grid, bars), solid colours, images (fill/fit), and
  generated QR, Code 128, PDF417 and Aztec codes.
- Simulator dylib faking AVFoundation capture: device discovery (back and
  front), sessions (including hand-wired connections), video data output
  (BGRA, 420f, 420v), preview layer, metadata output (barcodes) and photo
  output (hardware-style orientation encoding).
- XCUITest support through `env --xctest` and an `XCUIApplication` helper.
- Verified with expo-camera and react-native-vision-camera.
- Signed (Developer ID) and notarized release builds, installable with
  Homebrew (`brew install adcaudill/tap/static-sim-cam`).
