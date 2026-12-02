# Changelog

All notable changes are recorded here. Versions follow
[Semantic Versioning](https://semver.org/). Until 1.0, minor versions may
change the CLI's behaviour; exit codes and `--json` fields stay backward
compatible.

## Unreleased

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
