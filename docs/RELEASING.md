# Releasing

How to turn the source into a signed, notarized `ImmichScreenSaver.saver` that other people can download from a GitHub release. These steps were used for 0.1.0: Apple accepted the notarization without issues, and Gatekeeper reports `Notarized Developer ID`.

Without these steps, a downloaded `.saver` is quarantined and Gatekeeper refuses it. Builds you make for yourself with `make install` need none of this.

## What you need

- Paid Apple Developer Program membership.
- A **Developer ID Application** certificate in your login keychain. Check with `security find-identity -v -p codesigning`; the identity reads like `Developer ID Application: Your Name (TEAMID)`.
- A notarytool keychain profile, created once:

  ```sh
  xcrun notarytool store-credentials "immich-saver-notary" \
      --apple-id "<apple id>" --team-id "<TEAMID>" --password "<app-specific password>"
  ```

  The app-specific password comes from appleid.apple.com. The profile name is yours to choose; it is only used below.
- Xcode command line tools and XcodeGen (`brew install xcodegen`).

## Signing settings in the project

`project.yml` currently signs **ad hoc**, so that anyone can build without a certificate:

```yaml
settings:
  base:
    CODE_SIGN_IDENTITY: "-"
    CODE_SIGN_STYLE: Manual
    DEVELOPMENT_TEAM: ""
```

For a release build, either change these in `project.yml` (then `make project`) or pass them on the `xcodebuild` command line as below, which leaves the file alone. What changes:

| Setting | Ad hoc (now) | Release |
|---|---|---|
| `CODE_SIGN_IDENTITY` | `-` | `Developer ID Application` (or the full identity name) |
| `DEVELOPMENT_TEAM` | empty | your team id |
| `ENABLE_HARDENED_RUNTIME` | not set | `YES` (notarization requires it) |
| `OTHER_CODE_SIGN_FLAGS` | not set | `--timestamp` (notarization requires a secure timestamp) |

Do not commit your team id or identity if you would rather keep them out of the repo; pass them on the command line instead.

## Steps

Set the version first: `CFBundleShortVersionString` and `CFBundleVersion` in `Saver/Info.plist`, and commit it. Then, from a clean checkout of the release tag:

```sh
VERSION=0.1.0                       # matches the tag, without the leading v
IDENTITY="Developer ID Application: Your Name (TEAMID)"   # or its SHA-1 hash, if two certificates share the name
TEAM="TEAMID"
PROFILE="immich-saver-notary"
OUT=build/release

make project

# 1. Archive the saver scheme. project.yml sets SKIP_INSTALL=YES, which leaves the archive without the
#    bundle, so override it; INSTALL_PATH decides the folder inside the archive's Products/.
xcodebuild archive \
    -project ImmichScreenSaver.xcodeproj -scheme ImmichScreenSaver -configuration Release \
    -archivePath "$OUT/ImmichScreenSaver.xcarchive" \
    SKIP_INSTALL=NO INSTALL_PATH=/ScreenSavers
#    The archive is signed ad hoc as in project.yml; step 2 signs it for real. (Passing CODE_SIGN_IDENTITY here
#    works too, but fails when two certificates share the name.)

SAVER="$OUT/ImmichScreenSaver.saver"
cp -R "$OUT/ImmichScreenSaver.xcarchive/Products/ScreenSavers/ImmichScreenSaver.saver" "$SAVER"

# 2. Sign with the hardened runtime and a secure timestamp (re-signing is harmless if Xcode already did it).
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SAVER"
codesign --verify --deep --strict --verbose=2 "$SAVER"

# 3. Zip for notarization. ditto keeps the bundle structure and metadata; plain zip does not.
ditto -c -k --keepParent "$SAVER" "$OUT/ImmichScreenSaver.zip"

# 4. Notarize and wait for the verdict.
xcrun notarytool submit "$OUT/ImmichScreenSaver.zip" --keychain-profile "$PROFILE" --wait
#    If it is not "Accepted", read the log with: xcrun notarytool log <submission id> --keychain-profile "$PROFILE"

# 5. Staple the ticket to the bundle, so it also verifies offline, then zip again (the first zip has no ticket).
xcrun stapler staple "$SAVER"
rm "$OUT/ImmichScreenSaver.zip"
ditto -c -k --keepParent "$SAVER" "$OUT/ImmichScreenSaver-$VERSION.zip"

# 6. Check what Gatekeeper will say.
spctl -a -vv -t install "$SAVER"
xcrun stapler validate "$SAVER"
```

`spctl -t install` should print `accepted` with `source=Notarized Developer ID`. `-t exec` rejects a `.saver` ("does not seem to be an app"), which is expected: it only assesses apps. The notarization log (`xcrun notarytool log <id> --keychain-profile "$PROFILE"`) should show `"issues": null`.

The release is universal (`arm64` and `x86_64`); check with `lipo -archs "$SAVER/Contents/MacOS/ImmichScreenSaver"`.

Test the stapled bundle on a Mac that did not build it: download the zip from somewhere (so it gets the quarantine flag), unzip, double-click the `.saver` or copy it to `~/Library/Screen Savers/`, and run the first-run steps from the README.

## Publish

1. Tag the commit: `git tag v$VERSION && git push origin v$VERSION`.
2. Create a GitHub release for the tag and attach `ImmichScreenSaver-$VERSION.zip`, for example:

   ```sh
   gh release create "v$VERSION" "$OUT/ImmichScreenSaver-$VERSION.zip" \
       --title "Immich Screen Saver $VERSION" --notes-file <notes.md>
   ```

3. In the notes: the macOS 26+ and Immich v3+ requirements, how to install (double-click the `.saver`, or copy it to `~/Library/Screen Savers/`), the HTTPS recommendation, and changes since the last release.

Never attach the `build/` directory, an unsigned bundle, or anything containing an API key or server address.
