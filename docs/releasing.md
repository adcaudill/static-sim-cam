# Releasing

Releases are built, signed with the project's Developer ID, notarized and
packaged by `.github/workflows/release.yml`, which runs `Scripts/release.sh`.

## Cutting a release

In one PR, move the `Unreleased` entries in `CHANGELOG.md` under the new
version, set `Sources/static-sim-cam/Version.swift` to `<version>-dev`, and
update the version in the README's install snippet. Merge that to `main`, then
tag it:

```sh
git tag -s v0.1.0 -m "static-sim-cam 0.1.0"
git push origin v0.1.0
```

1. The tag starts the Release workflow, which waits for approval in the
   `release` environment.
2. Once approved, it builds the CLI (arm64 + x86_64) and the simulator dylib,
   stamps the version, re-runs the privacy check, signs both with the hardened
   runtime and a secure timestamp, notarizes them and packages:

   ```
   static-sim-cam-0.1.0-macos.tar.gz (+ .sha256)
     static-sim-cam-0.1.0/bin/static-sim-cam
     static-sim-cam-0.1.0/lib/static-sim-cam/libStaticSimCam.dylib
     static-sim-cam-0.1.0/LICENSE, README.md
   ```

3. It creates a **draft** GitHub release with the tarball attached. A version
   with a suffix (`0.1.0-rc.1`) is marked as a pre-release. Review the draft,
   then publish it.
4. Homebrew: [adcaudill/homebrew-tap](https://github.com/adcaudill/homebrew-tap)
   checks for new releases daily (pre-releases excluded). It verifies the
   tarball against the `.sha256`, installs and tests the formula, checks the
   installed signatures, and opens a PR there to merge. To skip the wait, run
   its *Update formulae* workflow manually.

CI runs the same script on every relevant PR with ad-hoc signing and no
notarization (`SIGN_IDENTITY=- NOTARIZE=0`), so a broken release script shows
up before tagging. For a dry run of the whole pipeline without a release, run the workflow
manually from `main` (Actions → Release → Run workflow) with a version such
as `0.1.0-rc.1`. The tarball is kept as a workflow artifact.

## The `release` environment

| Setting | Value |
|---|---|
| Required reviewer | the maintainer (approval needed before the job starts) |
| Deployment refs | branch `main`, tags `v*` |
| `DEVELOPER_ID_P12_BASE64` | Developer ID Application certificate + private key (.p12, base64) |
| `DEVELOPER_ID_P12_PASSWORD` | its password |
| `NOTARY_KEY_P8` | App Store Connect API key (contents of `AuthKey_<id>.p8`) |
| `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` | that key's ID and issuer |

The workflow imports the identity into a throwaway keychain and deletes it,
and the API key, when the job ends. It also checks that the signatures carry
the expected team ID (`EXPECTED_TEAM_ID` in the workflow).

## Locally

With the Developer ID identity in your keychain:

```sh
EXPECTED_TEAM_ID=2QZH4ZXY32 \
NOTARY_KEY_PATH=~/path/AuthKey_XXXXXXXXXX.p8 NOTARY_KEY_ID=XXXXXXXXXX NOTARY_ISSUER_ID=<issuer> \
Scripts/release.sh 0.1.0-rc.1

NOTARIZE=0 Scripts/release.sh 0.1.0-rc.1      # sign only
```

## Notes

- Neither a bare executable nor a dylib can be stapled, so Gatekeeper fetches
  the notarization ticket online the first time the CLI runs. Homebrew
  installs aren't quarantined in the first place.
- The formula uses `preserve_rpath`. Without it, Homebrew rewrites the dylib's
  `@rpath` install name on install and re-signs it ad hoc, dropping the
  Developer ID signature. With it, installed files are byte-identical to the
  notarized ones.
- The dylib runs only inside iOS Simulator processes, which don't enforce
  Developer ID or library validation. It's signed so its provenance can be
  checked (`codesign -dv`), and a signed copy passes the e2e suites.
  Notarization only lists its x86_64 slice in the ticket.
- Development builds (`make build`) stay ad-hoc signed and report version
  `<version>-dev` from `Sources/static-sim-cam/Version.swift`. The release
  script stamps that file for the build and then restores it.
