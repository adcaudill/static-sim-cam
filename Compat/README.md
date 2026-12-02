# Third-party camera library compatibility

Minimal apps built on popular camera libraries. Each one is run against the
virtual camera to check that the library sees a working camera. Nothing in
these apps knows about static-sim-cam.

| Library | Version | Camera found | Barcode scan | Photo | Notes |
|---|---|---|---|---|---|
| [expo-camera](apps/expo-camera) | 58.0 (Expo SDK 58) | ✅ | ✅ QR | ✅ | Crops photos to the preview's aspect (as on hardware) |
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

A check listed in an app's `known-issues` file (none currently) is reported (⚠) but doesn't
fail the run. If a listed check starts passing, the run says so, so the entry
can be removed.

CI (`.github/workflows/compat.yml`) runs nightly, but only when something
relevant changed on `main` in the last day. It also runs on PRs that touch
`Compat/`, but only for the pushes that actually change it, and on demand.

Dependabot sends one grouped PR per app each month for minor and patch
updates. Major upgrades (a new Expo SDK) are left for a deliberate
`npx expo install --fix`.

## Notes

### `minimatch` override

Both apps override `minimatch` to a patched 11.x
([GHSA-g3hv-75wg-m249](https://github.com/advisories/GHSA-g3hv-75wg-m249),
[GHSA-c859-jr93-m5j4](https://github.com/advisories/GHSA-c859-jr93-m5j4)). Expo SDK 58 pulls in 10.x through `@expo/fingerprint`,
and no fixed 10.x exists. The 11.x API used there is unchanged. Remove the
override once Expo depends on a fixed version.

### VisionCamera `orientationSource`

VisionCamera 5's `<Camera>` defaults to `orientationSource="device"`, which
needs an accelerometer. The simulator has none, so VisionCamera throws and the
app crashes as soon as a camera exists. Without static-sim-cam it never gets
that far, because no camera exists. In simulator builds, use
`orientationSource="interface"`.
