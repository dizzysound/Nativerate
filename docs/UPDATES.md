# In-app updates

Nativerate updates itself with [Sparkle 2](https://sparkle-project.org). The menu shows
**Install update: Nativerate X…** when a newer release exists. Choosing it opens Sparkle's window,
which downloads the release zip, checks its signature, replaces the app, and relaunches it.
The driver update (Settings > Exclusive Mode driver) is separate and unchanged.

How it fits together:

- `UpdateCheck.swift` still asks GitHub once a day whether a newer release exists (Settings >
  General > Check for updates turns this off). Sparkle's own scheduled checks are off.
- The app reads the feed `https://github.com/dizzysound/Nativerate/releases/latest/download/appcast.xml`,
  an asset of the newest release.
- Every update zip is signed with an EdDSA key. The app carries the public half (`SUPublicEDKey`,
  from the build setting `SPARKLE_PUBLIC_ED_KEY`). Sparkle refuses an update whose signature does not match.
  Without the key the menu item opens the release page instead.

## One-time setup (owner)

1. Make the key pair on the release Mac. The private key goes into the login keychain; it never
   leaves that Mac and never goes into the repo:
   `generate_keys` (in Sparkle's `bin` folder; Xcode keeps a copy under
   `SourcePackages/artifacts/sparkle/Sparkle/bin` in DerivedData after the first build).
   It prints the public key. Run `generate_keys -x sparkle-private.key` to export a backup, store
   it in a password manager, and delete the file.
2. Put the public key in `SPARKLE_PUBLIC_ED_KEY` in the project build settings (both configurations).
   A public key is not secret.

## Each release

`SPARKLE_PUBLIC_ED_KEY=<public key> NOTARY_PROFILE=... ./scripts/release.sh` builds the zip and writes
`appcast.xml` next to it (`scripts/make_appcast.sh`). Upload **both** `Nativerate-<version>.zip` and
`appcast.xml` to the GitHub release `v<version>`. `CFBundleVersion` (the build number) must grow with
every release: Sparkle compares it, not the marketing version.
