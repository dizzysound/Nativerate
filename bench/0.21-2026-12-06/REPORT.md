# Nativerate 0.21 bench, 2026-12-06

Mac17,8 (M5 Pro), macOS 27.2.1, Neumann MT 48. Installed `/Applications/Nativerate.app` 0.21 (18), LSGitCommit 607c08a (the v0.21 tag). Driver 1.4.0 (12), changed in this release.

0.21 replaces SimplyCoreAudio with a native Core Audio layer (#105), fixes driver data races (#106), retires the old process-tap renderer (#107), sends Music direct AppleEvents instead of running `osascript` (#108), and carries the fixes for #119–#122.

Logs and analysis output: `logs/`. Tools: `tools/`. Issue drafts: `issues/`. Same test signals and streams as the 0.20.2 bench.

## Verdict
All four 0.20.2 bench defects (#119–#122) are fixed on this rig, and every rate switch landed at the right rate with no wrong-rate audio at the DAC. New defects: resuming after idle can skip about 1.6 s of the track (#123); stream depth verdicts can stick at "not bit-exact" (#124); and the engine log hides a lossless decoder line that follows a lossy one (#125).

## Static checks (source at 607c08a)
| Check | Result |
|---|---|
| `scripts/tests/run.sh` | rc 0, all passed |
| `typecheck/check.sh` | rc 0 |
| `HALPlugin/build.sh` | rc 0, 0 warnings |
| `HALPlugin/test_sanitizers.sh` (ASan+UBSan, TSan) | rc 0, both passed |
| Parser probe, shipped `SourceInference.swift` | Music's AAC encoder line → rejected (0.20.2: 44.1k lossy). ALAC 96k/24 → lossless 24 bit. AAC decoder → lossy |

## Live runs
| Run | What it tests | Result |
|---|---|---|
| P | 16-track mixed-rate playlist, recorded | Music played it shuffled. 15 switches, all latched at the old track's end, rewound to 0.001, done in 1.87–3.55 s. DAC recording: all 16 tracks complete at their own rates, no foreign tones |
| C1, C1b | skip bursts while engaged (#111) | 2/2 landed at the right rate; only the winning track reached the DAC, complete |
| C2 | skip burst after the idle step-aside (#112) | Landed at 88.2k. Music started a track mid-switch; the engine paused it again within 0.41 s; no wrong-rate audio at the DAC |
| R | pause 75 s, resume | 1 of 2 skipped about 1.6 s (new defect 1); the other resumed 0.05 s before the pause point |
| A | one play per file | 12/12 right rates, done in 1.67–3.21 s |
| S | 16 Apple Music streams | 16/16 right rates; no lossy label; 2 extra "lossless upgrade" switches; 2 false "neither" verdicts (new defect 2) |
| Kill and relaunch | #119 blink window | 9 tries; one landed inside the blink and waited 2.2 s for the device, then came up (see below). The other 8 came up clean |

## Fix verification
| Issue | Result |
|---|---|
| #119 setup inside the driver blink | **Fixed.** Relaunched 3.0 s after a kill: setup started 34 ms after the driver withdrew the device, logged `virtual device not found; waiting up to 6 s`, saw it back after 2.222 s, DAC ready at 2.9 s |
| #120 encoder lines | **Fixed** at the parser and at the log predicate (`NOT … "Encoder.cpp"`). No stray lossy 44.1k line in any run |
| #121 stream with no library line | **Outcome fixed.** One Slip (Remix 2019) waited for its own line and played at 48k with no switch. Every stream logged its `library:` line this time, so the empty-lookup path itself wasn't exercised |
| #122 transient lossy label | **Fixed.** Age of Anxiety I logged `saw lossy decoder 48000 Hz while waiting for lossless line (keeping ? bit until timeout)` and switched once, to 96k. 0.20.2 showed "lossy" for 3.4 s and went 96k → 48k → 96k |

## New defects (filed as #123-#125; drafts in `issues/`)
1. **Resume after idle can skip about 1.6 s** (`1-resume-loses-audio.md`). The take-back's pause didn't stop Music, and the resume point came from Music's position after the take-back. Shown by Music's position and the DAC recording. 1 of 2. The same missed pause happened at 8 of 12 switches in the one-play-per-file run (0.20.2: 2 of 18), harmless there. (First published as 5 of 12: I had counted only the switches where Music's position read about 1 s.)
2. **Stream depth verdict sticks at "neither"** (`2-stream-off-grid-sticks.md`). Age of Anxiety I and Down In It, both clean in 0.20.2. The label stays Music's depth, but the Bit-perfect check would wrongly blame Music's settings. 2 of 16.

3. **Engine log hides a lossless line after a lossy one** (#125, retitled). **Correction:** this was first filed as "a lossy track never labeled lossy". Music's raw log shows "Been Undone (Bright-Side Mix)" was a 24-bit ALAC stream: each AAC line was followed 0.1–0.4 s later by an `alac … from 24-bit source` line at 44.1k. The engine used those lines and labeled the track correctly, but its log dedupe (same rate, under 0.5 s) never printed them, which misled me. The draft `3-takeback-ignores-lossy-line.md` is kept as filed; its premise is wrong.

## Observations, not filed
- On the #119 relaunch the engine first used the withdrawn device's stale ID: `virtual device 125 @ 0.0 Hz; scalar reset 560947818`, then `setup failed; waiting …`. It recovered on its own; only the log line is wrong.
- Still negative "played" values in the log, as in 0.20.2: `played ~-2.068 s`.
- Clock lock after slow switches still takes 14.7–16.7 s (#116 behavior, unchanged).
- Nativerate memory steady at about 92 MB (0.20.2: about 57 MB), flat through the stream run, so not a leak. CPU about 0.6% average, 43 file descriptors, unchanged.
- Launch at login (SMAppService, #108) wasn't tested.

## Bench side effects
- A playlist named `Nativerate Bench 0.21 P …` was added to Music; Music's shuffle was set off.
- Your playback was interrupted twice, and Nativerate was relaunched about 12 times; the engine logs before each relaunch were saved first.
- Debug-recorder defaults were removed; Nativerate is running normally.

## Follow-up: seek experiment for #124 (19:05)
`seek-experiment/`: Music's output recorded while seeking inside Age of Anxiety I (96k/24) and Down In It (44.1k/16), checked per 0.25 s window against both grids (`grid.swift`, `grid-seek-in.txt`). Every seek gives one or two windows at 74–90% on grid. After the engine rewound Age of Anxiety I, Music played its AAC rendition for about 3.5 s (on neither grid) before ALAC (100% on the 24-bit grid). Root-cause notes for #123–#125: `seek-experiment/NOTES.md`.
