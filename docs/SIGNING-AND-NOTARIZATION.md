# Code Signing & Apple Notarization Guide

With an Apple Developer Program membership, Nativerate and `LSOutput.driver` can be signed with **Developer ID** certificates, hardened with Apple's **Hardened Runtime**, and **notarized + stapled** so macOS Gatekeeper accepts them cleanly on any Mac.

## What Developer ID Signing Unlocks
1. **No Gatekeeper workaround:** users open `Nativerate.app` without right-click › Open or `xattr -dr com.apple.quarantine` (macOS may still ask them to confirm opening a downloaded app).
2. **Persistent macOS privacy (TCC) grants:** Microphone (virtual device loopback) and Automation (Music) permissions survive app updates because the designated requirement is anchored to your Team ID + bundle identifier rather than an ad-hoc CDHash. Users moving from an ad-hoc build are asked once more.
3. **Seamless `SMAppService.mainApp` Launch-at-Login:** macOS displays your Developer ID name cleanly in System Settings › General › Login Items.
4. **Optional signed driver `.pkg`:** `LSOutput.driver` ships inside `Nativerate.app`. With a Developer ID Installer certificate it can also be built as a standalone notarized package (`LSOutput-<driver-version>.pkg`); releases do not currently include one.

---

## One-Time Setup (~5 minutes)

### 1. Install Developer ID Certificates in Your Keychain
From your Apple Developer account you need the first certificate; the second is only for the standalone driver package:
- **Developer ID Application** — signs `Nativerate.app`, embedded `MediaRemoteAdapter.framework`, `LSOutput.driver`, and `.dmg` images.
- **Developer ID Installer** (optional) — signs standalone `LSOutput-<version>.pkg` installer packages.

Create/download them in **Xcode › Settings › Accounts › [Your Apple ID] › Manage Certificates… › `+`** (or on [developer.apple.com/account/resources/certificates](https://developer.apple.com/account/resources/certificates)).

Verify they are installed:
```bash
security find-identity -v -p basic | grep "Developer ID"
```
You should see the ones you installed:
- `"Developer ID Application: Your Name (TEAMID1234)"`
- `"Developer ID Installer: Your Name (TEAMID1234)"`

### 2. Store Notarization Credentials in Keychain
1. Create an **App-Specific Password** at [account.apple.com](https://account.apple.com) (Sign-In and Security › App-Specific Passwords).
2. Store it once in your macOS keychain under a profile name of your choice. The examples here use `nativerate-notary`; any name works if you pass the same one as `NOTARY_PROFILE`:
```bash
xcrun notarytool store-credentials "nativerate-notary" \
  --apple-id "you@example.com" \
  --team-id "YOUR_10_CHAR_TEAM_ID" \
  --password "xxxx-xxxx-xxxx-xxxx"
```

### 3. (Optional) Update `DEVELOPMENT_TEAM` in Xcode
Update `DEVELOPMENT_TEAM` in `Nativerate.xcodeproj/project.pbxproj` (under both Debug and Release configurations for the `Nativerate` target) to your 10-character Team ID so interactive Xcode builds sign automatically. The CLI release scripts also extract your Team ID automatically from your installed `Developer ID Application` certificate.

---

## Building a Signed & Notarized Release

### Full Release (`.dmg` + `.zip`, plus the driver `.pkg` with an Installer certificate)
```bash
NOTARY_PROFILE="nativerate-notary" ./scripts/release.sh
```
This runs:
1. Pure-logic tests (`./scripts/tests/run.sh`) and HAL driver ASan/UBSan + ThreadSanitizer checks (`./HALPlugin/test_sanitizers.sh`).
2. Universal (`arm64` + `x86_64`) Xcode Release build of `Nativerate.app` with Hardened Runtime enabled.
3. Inside-out Developer ID signing with secure timestamps (`--options runtime --timestamp`) for `LSOutput.driver`, `MediaRemoteAdapter.framework`, and `Nativerate.app` (using `Nativerate/Nativerate.entitlements`).
4. Apple notarization (`xcrun notarytool submit --wait`), stapling (`xcrun stapler staple`), and Gatekeeper verification (`spctl --assess`).
5. Output in `dist/v<version>/`: `Nativerate-<version>.dmg` (signed, notarized, stapled), `Nativerate-<version>.zip` (the notarized and stapled app plus a `README.txt`) and, only if a Developer ID Installer certificate is found, `LSOutput-<driver-version>.pkg` (otherwise the script says it is skipping it).

Without `NOTARY_PROFILE` the script still signs but skips notarization and stapling; don't publish that output. `SKIP_TESTS=1` and `SKIP_PKG=1` skip those steps.

### Release notes: "Tested on" line

Every GitHub release's notes carry one line that names the macOS version the release build was tested on:

```
Tested on macOS <X.Y.Z> (<Month YYYY>): <what was run, for example "bench pass, issue numbers">.
```

Rules:

- Name only a macOS version on which this release build, or the build it was cut from, was actually run. Get it from `sw_vers -productVersion` on that Mac. Do not copy the line from the last release.
- If a release was not run on any Mac, write `Tested on: not tested on a Mac before release.` Do not leave the line out.
- List other macOS versions only when they were also run.
- Say what was run. Do not describe sound quality.
- After you publish, update the README badge (under the title) to the version in the release note, in the same commit as the version bump. If the release says `not tested on a Mac before release`, do not copy an older version into the README as if it applied. Either keep the last verified version and name its build (for example `27.2.1, build 0.21.2`), or remove the badge until a version is verified.

### After Publishing: Bump the Homebrew Cask
Once the GitHub release `v<version>` is published with its `.dmg`, update the cask in the tap repo (`dizzysound/homebrew-tap`, file `Casks/nativerate.rb`):
```bash
./scripts/bump_cask.sh <version> ../homebrew-tap &&   # downloads the DMG, writes version and sha256
  git -C ../homebrew-tap commit -m "nativerate <version>" -- Casks/nativerate.rb &&
  git -C ../homebrew-tap push
```
`packaging/homebrew/nativerate.rb` is the reference copy of the cask. Keep it in step with the tap.

### App `.zip` Only (written to `~/Desktop`)
```bash
RELEASE=1 NOTARY_PROFILE="nativerate-notary" ./scripts/typecheck/make_xcode_dev_app.sh
```

### Standalone HAL Driver `.pkg` Only
With `NOTARY_PROFILE` set, this needs both certificates and stops with an error without them.
```bash
NOTARY_PROFILE="nativerate-notary" ./scripts/make_driver_pkg.sh
```

---

## Entitlements & Hardened Runtime Notes
`Nativerate/Nativerate.entitlements` requests only the two entitlements required under Hardened Runtime:
- `com.apple.security.automation.apple-events` — direct timed AppleEvents (`AESendMessage`) to `com.apple.Music`.
- `com.apple.security.device.audio-input` — reading loopback input from `LSOutput.driver`.

Library validation remains **enabled** (no `disable-library-validation` exception is needed because `MediaRemoteAdapter.framework` is embedded and re-signed under the same Team ID, and `/usr/bin/perl` runs as a separate system process).
