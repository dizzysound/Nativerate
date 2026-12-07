# Nativerate 0.20.2 bench, 2026-12-06

Mac17,8 (M5 Pro), macOS 27.2.1, Neumann MT 48. Installed `/Applications/Nativerate.app` 0.20.2 (17), LSGitCommit 0dbed51 (the v0.20.2 tag, not dirty). Driver 1.3.0 (11), unchanged since 0.20.

Raw notes: `NOTES.md`. Logs and analysis output: `logs/`. Tools: `tools/`. Issue drafts: `issues/`.

## Verdict
The four 0.20 bench defects that shipped as fixes in 0.20.2 hold on this rig: #111 and #112 now pass every try, where 0.20 failed them all. The bench found four new defects. The most visible one for daily use is Apple Music streams: a stream can show "lossy" for a few seconds and switch rates twice, and one stream played whole at the wrong rate.

## Static checks (source at 0dbed51)
| Check | Result |
|---|---|
| `scripts/tests/run.sh` | rc 0 |
| `typecheck/check.sh` | rc 0 |
| `HALPlugin/build.sh` | rc 0, 0 warnings |
| ASan/TSan driver harness | not repeated: no driver change since 0.20 |

## Live runs
Runs use generated WAVs (`u_*`: a distinct tone per file, last 1 s at twice the pitch, 12 s, −40 dBFS) so the debug recorder's tone map shows which file and rate reached the DAC.

| Run | What it tests | Result |
|---|---|---|
| P1, P2 | 16-track mixed-rate playlist | 15 switches, all latched at the old track's end, all rewound to 0.001 s |
| P3 | natural same-rate boundaries | DAC content matched Music's within 68, 32 and 0 frames |
| C1, C1b | skip bursts while engaged (#111) | 4/4 landed at the right rate, from 0.001 s, no wrong-rate audio |
| C2 | skip burst after the 60 s step-aside (#112) | 2/2 landed at the right rate, from 0.001 s |
| R | pause 75 s, resume | continued at 2.395 s, not from the start |
| A | one play command per file | 12/12 right rates |
| S | 16 Apple Music streams, about 25 s each | 14 ended at the right rate with no lossy label (2 of them switched twice, upgrading from Music's 44.1k catalog rate); 1 showed lossy for 3.4 s and switched twice; 1 played at the wrong rate |
| Relaunch | quit and reopen | 3/3 clean, DAC ready in 0.51 s |

Across all runs: 64 switches. 55 rewound to 0.001 s, 1 resumed at 2.395 s (R, correct), 8 superseded by a newer skip. The only underruns (32832 frames) fell in the take-back window, inside silence; no audible gap.

Resources with the debug recorder off (A and S): CPU about 0.5% average, RSS 56–57 MB (max 115 MB), 42 file descriptors, flat. With the recorder on, RSS peaked at 1.0–1.6 GB from its own buffers.

## Fix verification
| Issue | Result |
|---|---|
| #111 skip burst while engaged | Fixed: 4/4 (0.20: 0/2) |
| #112 skip burst after step-aside | Fixed: 2/2. Cosmetic: one line read `u_44100_16_b at 88200 Hz (file header)`; some lines show negative `played ~-3.x s` |
| #113 pre-latch marker | No leak, tail intact, no wrong-rate audio. Every natural boundary latched at the old track's end, so the not-latched path wasn't exercised |
| #114 file-header depth | New tracks log `file header 16-bit/24-bit` and Integer Mode asks for that depth. The MT 48 is 32-bit only, so the depth change itself can't be seen here |
| #115 rig `music_play_file` | returns rc 0. Full loopback rig not run (no cable) |
| #116 clock-scalar policy | Transient guard fires as designed (`ignoring transient DAC scalar 0.99x`). Lock still takes 13.5–15.6 s after slow switches, same as 0.20. No dropouts in 3 recorded windows |

## New defects (drafts in `issues/`, not filed)
1. **Engine stays idle after an update** (`1-launch-device-withdrawn.md`). The driver withdraws the device for 2 s after the old renderer dies; the new copy looked once, inside that window, and never retried. Traced 1/1, not reproduced in 3 tries.
2. **Music's AAC encoder lines read as lossy decoder lines** (`2-encoder-lines-as-decoder.md`). Code-confirmed with the shipped parser; can mislabel a lossless track "lossy" or arm the latch for a wrong rate.
3. **A stream played whole at the wrong rate** (`3-stream-wrong-rate.md`). No `library:` line for that track, so it was treated as local and Music's 44.1k catalog rate decided; its own 48k lines were taken as the previous track's. 1/16.
4. **Streams show "lossy" for a moment and switch twice** (`4-stream-lossy-label.md`). A lossy line decided the rate and label before the stream's ALAC line came. 1/16. A label stuck for a whole track was not reproduced; three ways it could stick are traced.

On the user report that the lossy label seems limited to streamed Apple Music: the bench agrees. Local WAVs labeled 16 or 24 bit in every clean run. In 0.20, local files got a "lossy" verdict only while playing at the wrong rate, a case 0.20.2 no longer produced. Issues 2 and 4 both point at streams or Music's own background encoding.

## Observations, not filed
- When another app (REAPER) holds the DAC, the engine correctly refuses it, but doesn't retry once that app lets go; it stays idle until Exclusive Mode is toggled.
- The underrun counter counts the take-back window, where the output is silent anyway.

## Bench side effects
- Test WAVs (`s_*`, `u_*`) and playlists named `Nativerate Bench 0.20.2 P …` were added to Music.
- My relaunches rotated out the 0.20 engine log that covered 13:29–16:09 of the user's own listening.
- Debug-recorder defaults were removed; Nativerate is running normally.
