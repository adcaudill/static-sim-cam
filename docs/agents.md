# Using static-sim-cam from an agent or CI script

A guide for AI agents and automation that drive the iOS Simulator. It covers
the reliable sequence of commands, the JSON contract, and what to do when an
app doesn't see the camera. (Working *on* this repo? See
[`AGENTS.md`](../AGENTS.md).)

## Rules of thumb

- **Always pass `--device <udid>`.** `booted`, the default, fails with exit 65
  once more than one simulator is booted.
- **Always pass `--json`** and branch on the exit code, not on message text.
- **Pick the injection that matches how the app is launched** (see the
  table below). Most "no camera" failures come from launching the app without
  injection.
- **Use `--grant-camera`** on `launch`, or the permission prompt blocks
  automation.
- **The camera source can be changed while the app runs.** `set` takes effect
  within about half a second, so there's no need to relaunch.

## Typical session

```sh
UDID=$(xcrun simctl list devices booted --json | python3 -c \
  'import json,sys; print(next(d["udid"] for r in json.load(sys.stdin)["devices"].values() for d in r))')

static-sim-cam doctor --json                         # exit 0 = ready
static-sim-cam set qr:"https://example.com/item/42" --device "$UDID" --json
static-sim-cam launch com.example.app --grant-camera --device "$UDID" --json
# ... drive the app, then check what it shows:
xcrun simctl io "$UDID" screenshot /tmp/screen.png

static-sim-cam set image:./fixtures/receipt.jpg --device "$UDID" --json   # live switch
```

To see exactly what the app's camera will see without a simulator, render
the frame:

```sh
static-sim-cam render qr:hello -o /tmp/frame.png --json
static-sim-cam render -o /tmp/frame.png --device "$UDID"   # the device's current source
```

## Sources

| Spec | Use for |
|---|---|
| `qr:<text>`, `code128:<text>`, `pdf417:<text>`, `aztec:<text>` | Barcode scanning. The app's metadata output reports the exact payload and position |
| `image:<path>` | Documents, receipts, faces, scenes. Use `--fit fill` (crop, default) or `--fit fit` (letterbox). Codes inside the image are detected too |
| `pattern:grid` | Orientation checks: red/green/blue/yellow corners (top-left, top-right, bottom-left, bottom-right) and a `TOP` label. This is the default |
| `pattern:bars` | Colour bars |
| `solid:#RRGGBB` | Pixel-exact colour assertions |

- `--position front` sets the front camera's source. The front camera uses
  the back camera's source until one is set.
- Frames default to 1920x1440 (landscape, like the hardware sensor). For a
  portrait-only app, use `--width 1440 --height 1920` so the preview isn't
  cropped to a landscape-shaped strip.
- Images are copied into the state directory, so the original file can be
  deleted after `set`.

## Camera settings

`set` without a source changes only these (they apply to apps launched afterwards):

| Option | Effect |
|---|---|
| `--lenses ultrawide,wide,tele` | Adds ultra wide and telephoto back cameras plus the virtual device for the set (`.builtInTripleCamera`, `.builtInDualWideCamera` or `.builtInDualCamera`), for lens-switching and zoom UI. `--lenses wide` restores the single camera |
| `--photo-metadata iphone` | Photos carry iPhone-like EXIF: `DateTimeOriginal`/`OffsetTimeOriginal`, camera and lens model, exposure, an Apple MakerNote. `iphone-location` adds a fixed GPS block (37.3349 N, 122.0090 W); `minimal` (default) has none of this |
| `--photo-metadata-file <json>` | Exact ImageIO properties merged over the profile, e.g. `{"{Exif}": {"DateTimeOriginal": "2026:01:02 03:04:05"}}`, for tests that assert values |

Zoom (`videoZoomFactor`) is stored and read back, but frames aren't cropped.

## Which injection to use

| The app is launched by | Do this |
|---|---|
| You, via `simctl launch` | `static-sim-cam launch <bundle-id> --grant-camera --device <udid>`. Add `--env KEY=VALUE` (repeatable) for the app's environment and `-- <args>` for its launch arguments |
| Something else using `simctl launch`, or a tap on the home screen | `static-sim-cam arm --device <udid>` first. It lasts until the simulator shuts down; `disarm` undoes it |
| XCUITest (`XCUIApplication.launch()`) | `env --xctest` plus the Swift helper ([README](../README.md#xcuitest)). `arm` does **not** reach these launches |
| A launcher this tool doesn't know | `static-sim-cam env --device <udid>` prints the variables to set on the app's process |

`static-sim-cam status --json` shows each booted simulator's config and
whether it is armed.

## Output contract

With `--json`, every command prints exactly one JSON object on stdout. That
includes failures:

```json
{"error":{"code":"ambiguous_device","exitCode":65,"message":"multiple simulators are booted (…); pass --device <udid>"}}
```

| Exit | `error.code` | Meaning / what to do |
|---|---|---|
| 0 | | Success |
| 1 | | `doctor` only: a check failed (see `checks[].ok`) |
| 64 | `invalid_argument` | Bad source spec or option. Fix the arguments |
| 65 | `device_not_found`, `ambiguous_device` | Pass `--device <udid>` for a booted simulator |
| 66 | `dylib_not_found` | Broken install. Set `STATIC_SIM_CAM_DYLIB` or reinstall |
| 70 | `command_failed` | `simctl` failed (e.g. the app isn't installed). The message includes simctl's stderr |
| 74 | `io_error` | Unreadable image, unwritable state directory |

Example outputs:

```jsonc
// set
{"udid":"…","position":"back","config":{"schemaVersion":1,"width":1920,"height":1440,
 "sources":{"back":{"type":"code","symbology":"qr","payload":"hello"}}}}
// arm / disarm
{"udid":"…","armed":true,"dyldInsertLibraries":"/…/libStaticSimCam.dylib"}
// env
{"udid":"…","environment":{"DYLD_INSERT_LIBRARIES":"…","STATIC_SIM_CAM_CONFIG":"…"}}
// doctor
{"ok":true,"version":"0.2.0","checks":[{"name":"dylib","ok":true,"detail":"…"}, …]}
```

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| App says there's no camera | It was launched without injection: plain `simctl launch`, Xcode ⌘R, or XCUITest without the helper. Use the table above |
| Permission prompt appears | Launch with `--grant-camera`, or run `xcrun simctl privacy <udid> grant camera <bundle-id>` |
| `arm` stopped working | The simulator was restarted. `arm` again after each boot |
| Code in an `image:` isn't detected | Make the code larger or sharper in the image, or use a generated `qr:` source instead (always detected) |
| VisionCamera app crashes on start | Use `orientationSource="interface"`: the simulator has no accelerometer ([details](../Compat/README.md#visioncamera-orientationsource)) |
| Preview looks cropped | Frame aspect doesn't match the preview. Set `--width`/`--height` |
| Camera in an app extension | Extensions aren't injected by default; set `STATIC_SIM_CAM_FORCE=1` in their environment |

Logs from inside the app:

```sh
xcrun simctl spawn <udid> log stream --predicate 'subsystem == "static-sim-cam"'
```

## State and isolation

Config lives in `~/Library/Application Support/static-sim-cam/devices/<UDID>/`,
one directory per simulator, so parallel simulators don't interfere. Set
`STATIC_SIM_CAM_HOME` to use a different directory (e.g. one per CI job), and
use `reset --device <udid>` to return a simulator to the default grid.

## Limits

Still frames only: no video, no host camera, no audio, no movie recording,
no `UIImagePickerController` camera UI, no depth/RAW/multi-cam. Video frames
are delivered upright as configured; connection rotation only affects how
photos are encoded, and zoom doesn't crop frames.
