# Code Signing & Apple Notarization Guide

With an Apple Developer Program membership, Nativerate and `LSOutput.driver` can be signed with **Developer ID** certificates, hardened with Apple's **Hardened Runtime**, and **notarized + stapled** so macOS Gatekeeper accepts them cleanly on any Mac.

## What Developer ID Signing Unlocks
1. **Zero Gatekeeper warnings:** Users open `Nativerate.app` directly without right-click › Open or `xattr -dr com.apple.quarantine`.
2. **Persistent macOS privacy (TCC) grants:** Microphone (virtual device loopback) and Automation (Music) permissions survive app updates because the designated requirement is anchored to your Team ID + bundle identifier rather than an ad-hoc CDHash.
3. **Seamless `SMAppService.mainApp` Launch-at-Login:** macOS displays your Developer ID name cleanly in System Settings › General › Login Items.
4. **Signed & notarized HAL driver `.pkg`:** `LSOutput.driver` can be distributed either bundled inside `Nativerate.app` or as a standalone notarized macOS Installer package (`LSOutput-<version>.pkg`).

---

## One-Time Setup (~5 minutes)

### 1. Install Developer ID Certificates in Your Keychain
You need two certificates from your Apple Developer account:
- **Developer ID Application** — signs `Nativerate.app`, embedded `MediaRemoteAdapter.framework`, `LSOutput.driver`, and `.dmg` images.
- **Developer ID Installer** — signs standalone `LSOutput-<version>.pkg` installer packages.

Create/download both in **Xcode › Settings › Accounts › [Your Apple ID] › Manage Certificates… › `+`** (or on [developer.apple.com/account/resources/certificates](https://developer.apple.com/account/resources/certificates)).

Verify they are installed:
```bash
security find-identity -v -p basic | grep "Developer ID"
```
You should see both:
- `"Developer ID Application: Your Name (TEAMID1234)"`
- `"Developer ID Installer: Your Name (TEAMID1234)"`

### 2. Store Notarization Credentials in Keychain
1. Create an **App-Specific Password** at [account.apple.com](https://account.apple.com) (Sign-In and Security › App-Specific Passwords).
2. Store it once in your macOS keychain under profile name `nativerate-notary`:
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

### Full Release (`.dmg` + `.zip` + standalone driver `.pkg`)
```bash
NOTARY_PROFILE="nativerate-notary" ./scripts/release.sh
```
This runs:
1. Pure-logic tests (`./scripts/tests/run.sh`) and HAL driver ASan/UBSan + ThreadSanitizer checks (`./HALPlugin/test_sanitizers.sh`).
2. Universal (`arm64` + `x86_64`) Xcode Release build of `Nativerate.app` with Hardened Runtime enabled.
3. Inside-out Developer ID signing with secure timestamps (`--options runtime --timestamp`) for `LSOutput.driver`, `MediaRemoteAdapter.framework`, and `Nativerate.app` (using `Nativerate/Nativerate.entitlements`).
4. Apple notarization (`xcrun notarytool submit --wait`), stapling (`xcrun stapler staple`), and Gatekeeper verification (`spctl --assess`).
5. Signed, notarized, and stapled `dist/v<version>/Nativerate-<version>.dmg`, `Nativerate-<version>.zip`, and `LSOutput-<driver-version>.pkg`.

### App `.zip` Only (for Quick Bench Testing)
```bash
RELEASE=1 NOTARY_PROFILE="nativerate-notary" ./scripts/typecheck/make_xcode_dev_app.sh
```

### Standalone HAL Driver `.pkg` Only
```bash
NOTARY_PROFILE="nativerate-notary" ./scripts/make_driver_pkg.sh
```

---

## Entitlements & Hardened Runtime Notes
`Nativerate/Nativerate.entitlements` requests only the two entitlements required under Hardened Runtime:
- `com.apple.security.automation.apple-events` — direct timed AppleEvents (`AESendMessage`) to `com.apple.Music`.
- `com.apple.security.device.audio-input` — reading loopback input from `LSOutput.driver`.

Library validation remains **enabled** (no `disable-library-validation` exception is needed because `MediaRemoteAdapter.framework` is embedded and re-signed under the same Team ID, and `/usr/bin/perl` runs as a separate system process).
