# Third-party camera library compatibility

Minimal apps built on popular camera libraries. Each one is run against the
virtual camera to check that the library sees a working camera. Nothing in
these apps knows about static-sim-cam.

| Library | Version | Camera found | Barcode scan | Photo | Notes |
|---|---|---|---|---|---|
| [expo-camera](apps/expo-camera) | 58.0 (Expo SDK 58) | ✅ | ✅ QR | ⚠️ captured, wrong orientation | [Orientation](#photo-orientation-expo-camera) |
| [react-native-vision-camera](apps/vision-camera) | 5.2 | ✅ | ✅ QR | ✅ | Needs `orientationSource="interface"` ([why](#visioncamera-orientationsource)) |

Last verified on iOS 27.2 (Xcode 27.2). Not yet covered: Flutter `camera`,
Google ML Kit.

## Running

```sh
make build
make compat UDID=<booted simulator udid>                 # all apps
Compat/run.sh vision-camera <udid>                       # one app
Compat/run.sh vision-camera build                        # build only
Compat/run.sh vision-camera test <udid>                  # run the last build
```

Requires Node and CocoaPods (`brew install cocoapods`). Each app is an Expo
project with generated native code. Only `package.json`, the lockfile,
`app.json` and `App.tsx` are committed; `expo prebuild` generates `ios/` at
build time. Builds are Release builds, so no Metro server is needed.

The app writes what it observed to `Documents/status.json`, and `run.sh`
checks that the camera becomes ready, the configured QR code is scanned, and a
photo is captured in portrait orientation.

A check listed in an app's `known-issues` file is reported (⚠) but doesn't
fail the run. If a listed check starts passing, the run says so, so the entry
can be removed.

CI (`.github/workflows/compat.yml`) runs nightly, but only when something
relevant changed on `main` in the last day. It also runs on PRs that touch
`Compat/`, and on demand.

## Known issues

### Photo orientation (expo-camera)

Real iPhone cameras capture landscape sensor pixels and record how to rotate
them separately (EXIF orientation for photos, the connection's rotation for
video). expo-camera relies on that: in portrait it crops the raw pixels to the
preview's aspect *as if they were landscape*. static-sim-cam delivers the frame
upright, so a portrait app gets a landscape strip (1440×664 from a 1440×1920
frame).

The fix is to emulate the sensor convention: deliver photo pixels in sensor
orientation with the matching EXIF tag, so the photo still looks exactly like
the configured frame once displayed. Undecided; see `docs/design.md`.

### VisionCamera `orientationSource`

VisionCamera 5's `<Camera>` defaults to `orientationSource="device"`, which
needs an accelerometer. The simulator has none, so VisionCamera throws and the
app crashes as soon as a camera exists. Without static-sim-cam it never gets
that far, because no camera exists. In simulator builds, use
`orientationSource="interface"`.
