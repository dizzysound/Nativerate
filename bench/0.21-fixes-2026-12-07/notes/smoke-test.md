## Smoke test results (2026-12-07, Executor, macOS 27.2.1, MT 48)

Build: PR #128 head 3902877, dev bundle id, `NOTARY_PROFILE=nativerate`. Notarization accepted (13e5f0cd-bf7c-4c8f-988b-9e9adc460b78), stapled, `spctl` reports Notarized Developer ID. Hardened runtime on for the app, `MediaRemoteAdapter.framework` and the driver; entitlements are the two expected. Logs are in `smoketest/logs/`.

| Check | Result |
|---|---|
| Launch, MediaRemote adapter helper | Pass: helper ran and delivered track titles |
| Microphone permission | Pass: asked once, then granted (I clicked nothing) |
| Music control (pause, rewind, play) | Pass |
| Decoder-line reading | Pass |
| Exclusive Mode rate switches | Pass: 96 to 44.1, to 96, to 44.1 kHz |
| Sample depth on the second and third tracks | Pass: 24-bit and 16-bit grids. The first track read off-grid while Music's volume was 25 |
| Quit and restore default output | Pass (2 re-restores) |
| Standard mode rate switches | **Fail, but also with hardened runtime off** |

**Standard mode finding.** In three runs on local ALAC files, the DAC changed rate once after launch and then stayed there, so the next track at the other rate played unswitched. The third run was the control: the same app re-signed with the same certificate and without hardened runtime. So hardened runtime is not the cause. I did not find the cause, and did not check streamed tracks, the installed 0.21 (607c08a) or 0.20.2. Two runs logged "same track already switched to higher rate; skipping downgrade", which does not explain the run where an upward switch failed.

**Not tested:** driver install and removal (needs your password; installed driver already matched, build 12), log export, the Bit-perfect check window, Launch at Login, the user script, first open of a downloaded (quarantined) copy, another Mac, the release bundle id, and whether grants survive an update.

**State afterward:** release 0.21 relaunched and took the MT 48; Music paused at volume 100, but its current track is no longer the bench test file; dev build settings restored to Exclusive Mode. I set Music's volume to 25 for the first run, but Exclusive Mode returned it to 100, so most of that run played at full level.

