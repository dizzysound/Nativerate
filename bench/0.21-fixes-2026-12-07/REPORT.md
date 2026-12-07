# Nativerate 0.21 fix benches, 2026-12-06 and 07

Mac17,8 (M5 Pro), macOS 27.2.1, Neumann MT 48. Ad-hoc "Nativerate Dev" builds of PR #128 (they report 0.21, build 18), then Developer ID builds for 0.21.1.

PR #128 fixes the defects from `../0.21-2026-12-06/` and those found while benching the fixes. It was merged as ac7cc59 (0.21.1, build 19). A Standard-mode defect found afterward was fixed in PR #131 (a29364e), and 0.21.1 was published from that commit.

Logs and driver output: `logs/`. Scripts: `tools/`. Texts of #126 and #127: `issues/`. Running notes: `notes/` (written during the work; where they differ from this report, go by the logs).

## Verdict
The reruns passed on this rig, but not every fix was shown live: for 3902877 and 528bd03/610e7c4 the triggering decoder line did not recur, e3fc5c8's reruns don't show its race window was reached, and 80be281/ce1fe48 change log output only. The last full bench (3902877) had no off-grid depth verdict, no unconfirmed pause and no new underrun. Three known limits stay open (the rest are under Still open): a decoder line can arrive after the 3 s window, the 10 s wait for lossless audio had about 2 s to spare, and the claim that rapid `next` pausing is Music's own behavior rests on one library and one Mac.

## What was fixed
| Commit | Defect | How it was found |
|---|---|---|
| 80be281, ce1fe48 | #125: engine log dropped, then doubled, decoder lines | 0.21 bench; stream run on bad75e7 |
| 610e7c4 | #124: a stream's depth verdict stuck at "neither" | 0.21 bench |
| bad75e7 | #123: resume after idle skipped about 1.6 s | 0.21 bench |
| 528bd03 | #126: lossless stream labeled lossy by a later AAC line | stream run on bad75e7 |
| b9daacc | #127: 96 kHz stream played whole at 44.1 kHz on a 12 s old line | stream run on bad75e7 |
| 3031369 | #126, AAC-first case: 5 s wait for lossless audio ran out | stream run on ce1fe48 |
| 87300aa | A seek made during a new track's switch was rewound to the start | torture test (D5) |
| 7dc6308 | Take-back took its source from another track's decoder line | torture test (D2) |
| e3fc5c8 | A skipped track's upgrade ran first and left Music paused | torture test (D3) |
| 8c3e43d | Idle release dropped a pending upgrade; track resumed at 44.1 kHz | torture test (D1) |
| 9b5d113 | Music left paused after a burst of skips | second torture run (R1) |
| 7a7882c | A taken-back stream stayed at Music's wrong rate | second torture run (R3) |
| 3902877 | A late decoder line held the output for 4 s | full bench on 7a7882c |
| e7fb9da (PR #131) | Standard mode switched once, then stayed there | 0.21.1 smoke test |

## Static checks
As reported in PR #128 and the notes, `scripts/tests/run.sh` passed with 414 (3031369), 421 (8c3e43d), 430 (7a7882c) and 441 (3902877) tests, and `typecheck/check.sh` passed on 3031369, 7a7882c and 3902877. The run output for those builds was not saved.

## First fix builds (`logs/first-builds/`)
| Check | Before (0.21) | After |
|---|---|---|
| #123 resume after idle | 1 of 2 skipped about 1.6 s | 3 of 3 rewound to 0.1 s before the take-back position (bad75e7) |
| Missed pauses at switches, one play per file | "paused again" at 8 of 12 | 0 of 12 (bad75e7); no unconfirmed pause. "Paused again" still appears 5 times, in the skip-burst part |
| #127 Age of Anxiety I after a stale line | played at 44.1 kHz | `Music's rate stays unverified`, then its 96 kHz line 0.31 s later started the upgrade (ce1fe48) |
| "neither" verdicts in the seek and stream run, between fix builds | 2 on bad75e7: the #126 and #127 cases | 1 on ce1fe48: the AAC-first case of #126. No seek flipped a verdict (#124) |
| #125 Down In It decoder lines | 14 logged on bad75e7, after 80be281 doubled them (0.21 dropped lines instead) | 8 logged (unit-test replay, commit ce1fe48) |

The 0.21 figures are from `../0.21-2026-12-06/`. The DAC tone map for the resume run is `logs/first-builds/tones-cr-out.txt`.

The #126 AAC-first repro on 3031369 (`logs/full-bench/3031369/engine.log`, t=97): AAC line at 97.460, ALAC line at 97.721 (0.261 s later), first window on the 24-bit grid 7.9 s after the ALAC line, then 16 bit. The old 5 s wait would have run out.

## Torture test (`logs/torture/`, `tools/torture/`)
Randomized skips, bursts, seeks, pauses and idle releases: 46 rounds on 3031369 (the round flags include harness noise, so they aren't a defect count). The defects were traced, then given their own repros.

| Repro | Defect | Before, 3031369 | After, 8c3e43d |
|---|---|---|---|
| D1 | idle release drops the upgrade | 3 of 3 failed | 3 of 3 passed |
| D2 | take-back source from another line | 3 of 3 wrong (`source 96000 Hz lossless, 24 bit` for a 44.1k/16 WAV). The script printed PASS: its check missed this | 3 of 3 right (`44100 Hz, 16 bit (from file header)`) |
| D3, D3b | skipped track's upgrade runs first | D3 0 of 5 failed; D3b sweep 2 of 15 failed | D3b 15 of 15 passed, all marked "window not hit" |
| D5 | seek during a switch lost | 2 of 3 failed | 3 of 3 passed |
| D6 | wrong-rate stream first played while the DAC is released | 0 of 3 failed: not a defect | not rerun |

The D3 result is weaker than the others. The script's "window not hit" mark means no lossless upgrade and no stays-paused line appeared, which is also what the fix produces, so these runs don't show how often the race window was reached.

A second torture run (36 rounds, 8c3e43d) found Music left paused after bursts (rounds 7, 25, 28), a paused end after rapid skips (26), a take-back at the wrong rate (27) and a position ahead of the expected one (35, not examined).

## Left paused and wrong rate (`logs/r1-r4/`, `tools/r1-r4/`)
| Repro | Before, 8c3e43d | After, 7a7882c | On 3902877 |
|---|---|---|---|
| R1: bursts of skips leave Music paused (9b5d113) | 5 of 18 failed | 36 of 36 passed | 18 of 18 passed |
| R3: taken-back 96 kHz stream at 44.1 kHz (7a7882c) | 3 of 4 failed | 12 of 12 passed | 8 of 8 passed |
| Rapid `next` over streams only, ends playing at the right rate | 10 of 10 | 10 of 10 | 10 of 10 |

R2, rapid `next` leaving Music paused: on 8c3e43d, 3 of 6 failed. With Nativerate quit, 6 of 6 ended paused on the same playlist, and 8 of 8 in a variant with five random gaps (that variant's script wasn't kept). Over streams only, with Nativerate quit, 6 of 6 ended playing (at the DAC's unchanged 96 kHz, as expected with no engine). So nothing was changed in the engine.

## Late decoder line (3902877)
On 7a7882c, the first stream run of the full bench had one miss: A Story Never Told's own 48 kHz line came 3.002 s after its Playing (t=2302.481 to 2305.483 in `logs/full-bench/7a7882c/engine.log`), just past the 3 s window. The engine armed the boundary latch, latched on a quiet moment and released it 4 s later; the track stayed at 44.1 kHz and read "neither". The stream rerun was 16 of 16.

| Repro | Before, 7a7882c | After, 3902877 |
|---|---|---|
| R4: 48 kHz stream after a 44.1 kHz one | 12 of 12 passed (line 0.30 to 0.95 s after Playing): the late line did not recur | 9 of 9 passed |
| Output held 4 s with no new track | seen once, above | no `latched 4 s without a new track` line in the repros or the bench |

So the fix for the held output has unit tests and a clean log, but no live rerun of the late line itself. The two label changes in 3902877 were not exercised on the bench.

## Full-bench results (`logs/full-bench/`)
Each bench: seek test, 16 Apple Music streams, 16-track mixed-rate playlist, resume after 75 s idle.

| Build | Switches | Depth verdicts | Playlist | Resume rewound to | Underruns during the bench |
|---|---|---|---|---|---|
| 3031369 | 18 of 18 done | 34, 0 off-grid | 16 of 16 in order | 0.1 s before the pause point | 0 new |
| 8c3e43d | 18 of 18 done | 34, 0 off-grid | 16 of 16 in order | 0.1 s before | 0 new |
| 7a7882c | 19 of 19 done | 34, 1 off-grid (the late line) | 16 of 16 in order | 0.1 s before | 0 new |
| 7a7882c stream rerun | 6 of 6 done | 16, 0 off-grid | not run | not run | 0 new |
| 3902877 | 19 of 19 done | 34, 0 off-grid | 16 of 16 in order | 0.1 s before | 0 new |

No bench logged "paused again", an unconfirmed pause or "stays paused". Each resume's first pause was missed and sent again (`sent 2 times`). The underrun and overrun counters are cumulative since launch, so the figures are the change across each bench; overruns stayed 0. No DAC recording was made from 3031369 on.

## 0.21.1 smoke test (`logs/smoke-0.21.1/`, `notes/smoke-test.md`)
Dev bundle of 3902877, signed with a Developer ID, hardened runtime, notarized (13e5f0cd) and stapled.

| Check | Result |
|---|---|
| Launch, MediaRemote adapter helper, microphone permission | pass |
| Music control, decoder-line reading | pass |
| Exclusive Mode rate switches | pass: 3 switches (`dev-exclusive.log`) |
| Sample depth | pass on the 2nd and 3rd tracks (24 and 16 bit); the 1st read off-grid while Music's volume was 25 |
| Quit and restore the default output | pass, after 2 re-restores |
| Standard mode rate switches | **fail** |

**Standard mode.** In three runs on local ALAC files (per the report; two outputs were saved) the DAC changed rate once and then stayed there. The third run, the same app re-signed without hardened runtime (`control.out`), did the same, so hardened runtime was ruled out. At the time of the smoke test the cause was unknown. The per-track DAC readings from those runs are in the report only, not in a saved log.

**Cause, found later the same morning (PR #131).** `OutputDevices.apply` set the nominal rate and read it back at once. As recorded in `notes/release-0.21.1.md`, a probe (`tools/standard-mode/readback.swift`) read the old rate 4 of 4 times and the new one 0.13 s later, so a good switch was treated as failed and the switch back was skipped. The fix waits up to 3 s for the new rate. Reported after it: local ALAC 18 of 18 across default, bit depth detection and pause-while-switching (`logs/standard-mode/fix-run*.out`; the driver's DAC readings went to the terminal and weren't saved). On the same files 0.20.2 never switched: it read no decoder line (`0.20.2-run3.out`, `getAllStats []` throughout). Two streams listed as 96 kHz were decoded by Music at 48 kHz in Standard mode (`music-lines.log`); why is not known.

**Published build.** 0.21.1 from a29364e (zip and dmg notarized; IDs in `logs/smoke-0.21.1/notarization.txt`). The ac7cc59 build, made before the fix, was not published. As recorded after install: Gatekeeper accepted it, the microphone was asked once and kept across a relaunch, and a 96 kHz and a 44.1 kHz track switched. Not tested: the driver update prompt (the driver already matched) and first open of a downloaded copy.

## Still open
- **The 3 s window.** A stream's own line 3.002 s after Playing was too late. Seen once, not reproduced (R4, 21 tries across two builds). Since 3902877 the track should keep playing uncut at the previous rate (inference from the code and unit tests).
- **The 10 s wait.** Lossless audio arrived 7.9 s after the lossless line in the #126 repro. If Music plays AAC much longer, the track will read lossy.
- **Rapid `next`.** That the pausing is Music's own behavior is supported by the runs with Nativerate quit, on this library (uploaded WAVs next to streams) and this Mac. Why Music does it is not known.
- Not examined: round 35's position ahead in the second torture run; one "Paused" 2 ms after a user play in the first (round 33); jumps in the underrun counter during the first torture run; Music's position stuck at 0 once after quitting the dev app.
- A seek in a stream whose AAC line is at another rate than the track, outside the track's own-line window, isn't covered by either #124 rule (`notes/NOTES.md`; read from the code, not benched).

## Left out of this record
- The debug-recorder audio (`.f32`, about 2 GB for the first fix builds) and the per-cycle dumps (`*.cycles.txt`, 1.5 to 3.3 MB each). They stay in `~/Work/2026-12-06-nativerate-fixbench/vrec/`.
- Shorter snapshots of engine logs that a kept log already contains, and copies of the release app's everyday engine log.
- App builds, zips, dmgs and source checkouts.
- The scripts hard-code the bench Mac's `~/Work` paths; they're here as a record, not as a reusable rig.

## Bench side effects
- Music was driven for the runs, temporary playlists were added (the torture and R2 ones were deleted), and shuffle was set off.
- The dev default `RendererIdleSeconds` was set for the torture and R1 to R4 runs and removed afterward (per the notes).
- The release app was quit and relaunched around the dev-build runs.
