# In-app updates

Nativerate updates itself with [Sparkle 2](https://sparkle-project.org). The menu shows
**Install update: Nativerate X…** when a newer release exists. Choosing it opens Sparkle's window,
which downloads the release zip, checks its signature, replaces the app, and relaunches it.
The driver update (Settings > Exclusive Mode driver) is separate and unchanged.

How it fits together:

- `UpdateCheck.swift` asks GitHub whether a newer release exists: at launch and then while the app
  stays open, at most once a day after a check that succeeded (a failed one is retried within the
  hour or at the next launch). Settings > General > Check for updates automatically turns this off;
  turning it on checks at once. Sparkle's own scheduled checks are off.
- While an update is available, the menu bar item carries a dot.
- **Check for updates…** in the menu checks at once, whatever the setting. It opens Sparkle's window,
  which says that an update exists, that the app is up to date, or that the check failed.
- The app reads the feed `https://github.com/dizzysound/Nativerate/releases/latest/download/appcast.xml`,
  an asset of the newest release.
- Every update zip is signed with an EdDSA key. The app carries the public half (`SUPublicEDKey`,
  from the build setting `SPARKLE_PUBLIC_ED_KEY`). Sparkle refuses an update whose signature does not match.
  Without the key **Install update** opens the release page instead, and **Check for updates…**
  answers in its own alert.

## Signing key

The key pair already exists. The public key (`SPARKLE_PUBLIC_ED_KEY` in the project build settings) is:

`5+DOHdpvGu4XFMnzeMMmegoCQeR9ZJp0dzwzdwlJ0PQ=`

A public key is not secret. The private key is a file on the release Mac (m5),
`~/.nativerate-sparkle/ed25519_private.key` (mode 600). It never goes into the repo. Sign with
`SPARKLE_KEY_FILE=~/.nativerate-sparkle/ed25519_private.key`. Back the file up in a password manager.
If it is lost, the public key must change, and installed apps cannot update to a build signed with a new key.

## Each release

`SPARKLE_PUBLIC_ED_KEY=<public key> NOTARY_PROFILE=... ./scripts/release.sh` builds the zip and writes
`appcast.xml` next to it (`scripts/make_appcast.sh`). Upload **both** `Nativerate-<version>.zip` and
`appcast.xml` to the GitHub release `v<version>`. `CFBundleVersion` (the build number) must grow with
every release: Sparkle compares it, not the marketing version.
