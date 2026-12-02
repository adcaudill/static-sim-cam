# Security policy

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub:
**Security → Report a vulnerability** on this repository
([direct link](https://github.com/adcaudill/static-sim-cam/security/advisories/new)).
Don't open a public issue.

Include the affected version (`static-sim-cam --version`), what you found,
and how to reproduce it. You'll get an acknowledgement, and a fix or
assessment, as soon as practical.

## Scope

In scope:
- The CLI and the injected dylib (`libStaticSimCam.dylib`).
- Release artefacts: a tarball whose signature doesn't verify, or that isn't
  signed by team `2QZH4ZXY32`, should be reported.
- Anything that lets the tool access a host camera, microphone, screen or
  video. This must never be possible (see `Scripts/check-no-capture.sh`).

Out of scope: the compat and fixture apps (test-only), and the fact that the
dylib is injected into simulator apps with `DYLD_INSERT_LIBRARIES`. That's how
the tool works, and it only ever runs in the iOS Simulator.

## Verifying a release

```sh
shasum -a 256 -c static-sim-cam-<version>-macos.tar.gz.sha256
codesign -dv --verbose=2 static-sim-cam-<version>/bin/static-sim-cam   # Authority=Developer ID Application …, TeamIdentifier=2QZH4ZXY32
codesign -dv --verbose=2 static-sim-cam-<version>/lib/static-sim-cam/libStaticSimCam.dylib
```
