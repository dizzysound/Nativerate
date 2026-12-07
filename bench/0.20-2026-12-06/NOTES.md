# Nativerate 0.20 bench, 2026-12-06 (Mac17,8 M5 Pro, macOS 27.2.1, Neumann MT 48)
Installed: /Applications/Nativerate.app 0.20 (15), commit 970607e-dirty; driver 1.3.0 (11), identical to bundled.

## Passed
- scripts/tests/run.sh: all passed
- typecheck/check.sh: clean, no warnings
- HAL driver build: 0 warnings; harness 130/130 fresh + installed; ASan+UBSan 130/130 0 reports
- TSan: 4 reports; 3 in harness globals, 1 clock-snapshot ring (LS_Publish/ReadClockSnapshot) = generation-guarded, TSan can't model (not a bug, not reproduced)

## Findings so far
1. Rig: run_all.sh `play (POSIX file (item 1 of argv))` inside tell Music -> -1728 rc=1 on macOS 27.2.1 though Music plays -> every case "FAIL playback". Reproduced manually. Fix: build POSIX file outside the tell.
2. Rig: prime step stops Music as soon as DAC hits rate = mid-switch; confounds switch (position unreadable / "paused by listener").
3. Integer Mode depth comes only from Music decoder line (setWantBits(bits/logBits)); WAV on 27.2.1 logs none -> Integer Mode never engages, though fileStats.sourceBits and grid verdict know depth. MT 48 is 32-bit int only, so not observable here. TRACED, NOT REPRODUCED on hardware.
4. RESOLVED: clean run A (switches 15-25): 12/12 DAC rate correct, 11/11 rewound to 0.001, switch 2.08-3.74 s, DAC ready 0.59-2.10 s. Earlier 5.8 s = contested switches.
5. Driver v1 confounded (treated mid-switch pause as track end). Clean switch 8: 2.86 s, rewound to 0.001.
6. Resources 12:55-13:05 (pid 51887 only; later pgrep rows were my own shells, sampler bug): app CPU avg 0.4 max 4.6%, RSS 62.8->70.5 MB (max 81.4), fds 50 steady, no crash reports. coreaudiod avg 8.1% max 78.8% CPU (spikes during switches). Redo soak pinned to pids.
7. Scenario B (natural playlist boundaries): 10/10 tracks in order, 7 switches rewound 0.001, 3 same-rate pass-through. All "not latched" (no next-track lookahead: Music 27.2.1 logs no decoder lines for WAV).
8. DISPROVED: "not latched drops old track tail". VRecorder (RendererDebugRecord) out.f32: 44.1k tail 26019/26460 frames, 48k tail 28665/28800 = intact within 10 ms window.
9. CANDIDATE: dropout 168 + 456 zero samples, 1.55 s after resume of tail_44100_16 (48->44.1, DAC ready 2.1 s). Present in in.f32 too (upstream of engine). 0 under/overruns. Coincides with clock follower starting at DAC scalar 0.993228 (lock 15.1 s). Pattern: most 2.1 s MT48 switches start at 0.9917-0.9966 and lock 14-16 s; fast ones ~0.99999, 3.6 s. Latency-change hypothesis weakened (same change after switch 1, no gap).
   Recorder on: defaults RendererDebugRecord / RendererDebugRecordSeconds on com.dizzysound.Nativerate -- REMOVE AT END + relaunch.
10. Music `add` silently dropped tail_96000_24 from the playlist (Music-side).
11. Clean quit/relaunch: DAC re-hogged, ready 0.5 s.
12. d2 long run (8 switches, 15 s continuous 1 kHz): all rewound; latch modes: old-track-end x2, gap-after-fact x3, not latched x3. No mid-track dropouts (168/456 event did NOT recur, incl. bad-scalar switch 4 0.995737/13.7 s).
13. CONFIRMED (once, 1/8): switch 5 88.2->176.4 not latched: out.f32 has Music's 8801-frame inter-track gap then 8191 frames (93 ms) of the NEW track resampled by Music to 88.2k (zc 10 vs native zc 5) before the switch silence; old track had played in full (1322895/1323000). Wrong-rate false start, then rewind. retroGap ignores gaps B already played -> cut at play position.
14. CONFIRMED 2/2: burst of plays while engine stepped aside (idle release) -> take-back "resume" path: waits 2 s (sample rate) + 2 s (decoder), final track plays ~2.3 s at old rate (resampled by Music), then switch rewinds only to 2.347/2.348 s (not 0), labeled with the burst's first track name.
15. CONFIRMED 2/2: burst while engaged -> engine switches for the first burst track; final track never gets a decision: ref_96000_16 played full 10 s at DAC 48000 (run 1) / 192000 by hardware read (run 2). Grid check then calls it "neither 16 nor 24 bit ... lossy".
16. Integer Mode corroboration: resume path logs "Integer Mode: 24-bit asked for" from file header; new-track path never logs Integer Mode for WAV (40+ tracks).
