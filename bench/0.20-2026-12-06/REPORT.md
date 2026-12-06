# Nativerate 0.20 bench: 2026-12-06

**Machine:** Mac17,8 (Apple M5 Pro), macOS 27.2.1 (26B131), Xcode 27.2. **DAC:** Neumann MT 48 (USB), which offers only 32-bit integer formats (mixable and non-mixable), 44.1–192 kHz, and has no settable output volume.
**Under test:** `/Applications/Nativerate.app` 0.20 (build 15), logged as commit `970607e-dirty`. Driver `LSOutput.driver` 1.3.0 (build 11), byte-identical to the copy bundled in the app. Exclusive Mode on, Integer Mode on.
**Code checked against:** `main` at `a44e526` (0.20.1). The only change since 0.20 is in `VirtualOutputPlugin.swift`, so every finding below applies to 0.20.1.

## Summary

The build, the static checks and the HAL plug-in are clean. Ordinary playback switching works: all 41 uncontested rate switches outside the burst tests (scenarios A, B, D, F, C's single skips and the soak) rewound to 0.001 s and played on at the new rate. Resource use is low and flat. The bench found **two reproduced defects in Exclusive Mode's handling of fast track changes**, one **wrong-rate false start** at a natural boundary (1 in 8), one **Integer Mode gap for local files** (traced in code, not observable on this DAC), a **broken loopback rig on macOS 27.2.1**, and a **slow, mis-seeded clock lock** after the MT 48's slower rate changes, with one 14 ms dropout seen inside that window.

| # | Finding | Evidence | Issue |
|---|---|---|---|
| 1 | Burst of plays while engaged: the final track never gets a rate decision and plays whole at the old rate, resampled | 2/2; DAC hardware read 192 kHz while a 96 kHz track played | #111 |
| 2 | Burst of plays while stepped aside: the landed track plays ~2.3 s at the old rate, then is rewound to ~2.35 s, not 0 | 2/2, identical | #112 |
| 3 | Not-latched natural boundary: 93 ms of the next track, resampled, reached the DAC before the switch | 1/8 switches, sample-level (debug recorder) | #113 |
| 4 | Integer Mode depth comes only from Music's decoder line; WAVs on 27.2.1 have none | traced; 40+ starts with no `Integer Mode:` line; resume path disagrees | #114 |
| 5 | Loopback rig: `play (POSIX file …)` inside `tell` errors -1728; priming stops Music mid-switch | reproduced manually | #115 |
| 6 | After ~2.1 s MT 48 switches, the clock follower often starts 0.3–0.8% off and locks in 14–16 s; one 168+456-sample dropout | slow lock 6 of 11; dropout 1× | #116 |

## Static and offline checks: all pass

| Check | Result |
|---|---|
| `scripts/tests/run.sh` (pure-logic tests) | all passed, 4.7 s |
| `scripts/typecheck/check.sh` (all app sources) | clean, no warnings |
| `HALPlugin/build.sh` | 0 warnings |
| HAL harness, fresh build | 130/130 |
| HAL harness, installed driver | 130/130 |
| HAL harness + driver under ASan+UBSan | 130/130, 0 reports (`detect_leaks` unsupported on macOS) |
| HAL harness + driver under TSan | 130/130, 4 reports: 3 on the harness's own non-atomic globals (`gRequestedChange`, `gLatencyNotified` …); 1 on the clock-snapshot ring (`LS_PublishClockSnapshot` / `LS_ReadClockSnapshot`), which a generation check guards and TSan cannot model. No driver defect shown. |
| Xcode release build (`RELEASE=1 make_xcode_dev_app.sh`), under playback load | BUILD SUCCEEDED, 24 s |

## Live playback (Music → Nativerate → MT 48)

Test signals were generated locally at −40 / −50 dBFS (1 kHz sine). The rig's full-scale noise files were not played, since no loopback was cabled and the noise would have gone to the monitors. The driver is `tools/drive.sh`.

**A. One play per file, each to the end (12 files, 6 rates × 16/24 bit):** 12/12 ended at the right DAC rate; 11/11 switches rewound to 0.001 and played. Switch time 2.08–3.74 s; DAC ready in 0.59–2.10 s.

**B. Natural boundaries (10-track playlist):** 10/10 played in order. 7 rate switches, all rewound to 0.001; 3 same-rate transitions passed through without a switch (one with a depth change). None was latched: Music 27.2.1 logs no decoder line for WAV, so there was no lookahead.

**D/F. Continuous-content playlists, recorded with the engine's debug recorder (`RendererDebugRecord`):** 2 + 8 switches, all rewound. Latch modes seen: old-track end ×2, gap after the fact ×4, not latched ×4. Track tails reached the DAC intact at both a latched and a not-latched boundary (within 10 ms). This disproves an early reading of the code that "not latched" truncates the old track. Finding 3 is the one exception measured.

**C. Rapid skips:** a mid-track skip (44.1 → 88.2) was correct. Bursts gave findings 1 and 2.

**Lifecycle:** a clean quit and relaunch re-hogged the DAC and was ready in 0.5 s (3 times). The idle release after 60 s and the take-back on play both work; the take-back's first switch is where finding 2 occurs. No crash reports for Nativerate, coreaudiod or Music.

**Not exercised:** sample-exact bit-perfect comparison (needs a digital loopback; the MT 48 has none cabled). Sleep/wake. Hot-unplugging the DAC. A DAC with 16/24-bit integer formats (needed to see Integer Mode change depth). Apple Music streams; all tests used local WAV files.

## Resources

| Window | Nativerate | coreaudiod |
|---|---|---|
| 12:55–13:05, two switching runs | CPU avg 0.4%, max 4.6%; RSS 62.8 → 70.5 MB (max 81.4); fds 50 steady | CPU avg 8.1%, max 78.8% (during switches) |
| 13:29–13:35, playback + Xcode build | CPU avg 0.4%, max 3.0%; RSS 114.8 → 60.2 MB; fds 42–44 | CPU avg 4.5%, max 12.1% |

The engine log had no underruns or overruns at any point (clock CSVs in `logs/`).

**Observation, not filed:** during the soak, the plug-in's other-apps counter `time delta max` jumped from 512 to 3,159,088 frames, and the other-apps feed read `fill 0 … dry 1x` once. That path carried only silence in this bench, and no user-visible effect was seen.

## Files

- `NOTES.md`: running notes, in order, including dead ends.
- `issues/`: the bodies filed as GitHub issues.
- `logs/`: engine log excerpts per scenario, resource samples, debug-recorder clock CSVs, driver outputs.
- `tools/`: the Music driver, signal generators, gap/tail analyzers, CoreAudio format reader, samplers.
- The debug-recorder audio (714 MB of `.f32`) stays on the bench Mac at `~/Work/2026-12-06-nativerate-bench/vrec/`.

## Side effects on the bench Mac

Music library: the test WAVs and four playlists named `Nativerate Bench …` were added. Music's paused track before the bench, "What Was I Made For?" (Enter Shikari) at 2:29, was replaced. The debug-recorder defaults were removed and Nativerate relaunched clean.
