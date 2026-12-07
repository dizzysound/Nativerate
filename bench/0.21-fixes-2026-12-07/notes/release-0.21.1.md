# Nativerate 0.21.1 release record

2026-12-07, Executor, macOS 27.2.1, Neumann MT 48.

- PR #128 merged as ac7cc59 (0.21.1, build 19). `release.sh` with NOTARY_PROFILE=nativerate: zip and dmg in `dist/`, accepted. Notes drafted in RELEASE-NOTES.md. Not published.
- Standard mode (`stdtest/`, local ALAC Waiting/Backwoods Song 44.1 kHz, Skyfall 96 kHz, default settings):
  - 0.21.1 (Developer ID dev build): switched to 44.1 once, then stayed there for every later track.
  - 0.20.2 (Developer ID and ad-hoc dev builds): never read a decoder line (`getAllStats []`), never switched.
  - `stdtest/readback.swift`: nominal rate read back at once is still the old one (4 of 4), new after 0.13 s. So `OutputDevices.apply` treats a good switch as failed and keeps a stale `previousSampleRate`, which blocks the switch back. Fix not written yet.
- WAV test files log no decoder line in either version (not switched, expected with local file detection off).

## Fix (PR #131, open)

- `fix/standard-mode-readback`: `DACFormatPolicy.waitUntil`. Local ALAC 18/18 across default, bit depth and pause-while-switching runs. Streams match Music's decoder line (`stdtest/music-lines.log`: two "96 kHz" tracks decoded at 48 kHz).
- Merge was blocked by the auto mode classifier; waiting on Chris. `dist/` holds the pre-fix build from ac7cc59: do not publish it.

## Published

- 2026-12-07: PR #131 merged (a29364e); v0.21.1 published with zip and dmg from a29364e. `dist-prefix-ac7cc59/` is the superseded pre-fix build.
- notarytool profile reads fail while the screen is locked ("No Keychain password item found").
- Not tested on the published bundle: launching it, driver update prompt, first open of a downloaded copy.

- 2026-12-07: published 0.21.1 installed in /Applications (from dist zip, sha matches). Gatekeeper accepted; microphone asked once and persisted across relaunch; Skyfall 96 kHz and Waiting 44.1 kHz switched. No driver prompt (1.4.0 build 12 already installed). 0.21 copy kept in install/backup-0.21/.
