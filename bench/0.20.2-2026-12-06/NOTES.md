# Nativerate 0.20.2 bench, 2026-12-06 (Mac17,8 M5 Pro, macOS 27.2.1, Neumann MT 48)
Installed: /Applications/Nativerate.app 0.20.2 (17), LSGitCommit 0dbed51 (= v0.20.2 tag, not dirty); driver 1.3.0 (11) unchanged since 0.20 (no HALPlugin diff 970607e..0dbed51).
Release zip not downloaded; the installed copy is identified by its LSGitCommit only.

## Static (src = detached worktree at 0dbed51)
- scripts/tests/run.sh: rc 0 (unit-tests.txt)
- typecheck/check.sh: rc 0, Build complete (typecheck.txt)
- HALPlugin/build.sh: rc 0, 0 warnings (hal-build.txt). Driver unchanged, so ASan/TSan harness runs not repeated.

## Findings
1. NEW (traced from logs 1/1, not reproduced on demand in 3 tries): first launch of 0.20.2 at 16:10:03 left the engine idle.
   Driver log: old 0.20 app pid 98282 clients removed 16:10:02.448 (unclean exit: no "engine stopped", ownsOutput set);
   16:10:05.645 "no client for 3 s ... device withdrawn" (LS_BlinkDevice, 2 s); engine log 16:10:05.866 (1.956 s)
   "microphone permission granted" -> "virtual device not found" -> "setup failed; engine idle until it is turned off";
   device back 16:10:07.85 (new object id 174, was 162). Engine came up at 16:14:00 only when toggled.
   setUp() looks once (findDevice) and never retries. Repro tries: kill -9 + open at +3.4/+1.6/+3.2 s all missed:
   a relaunch with permission already granted waits ~5 s before setup when recovering (or launches in 0.2 s and attaches
   inside the 3 s grace). The update path (new ad-hoc copy -> Microphone prompt) is what put setup inside the window.
2. NEW (code-confirmed + log-observed): stray "decoder: 44100/48000 Hz (lossy)" lines are Music's AAC ENCODER
   (ACMP4AACBaseEncoder.cpp:311 "Input format: 2 ch, 44100 Hz, Float32, interleaved"). DecoderInputFormat.parse takes any
   "Input format:" line; probe with the real SourceInference.swift: encoder line -> (44100, nil, lossless: false).
   Encoder lines today only at 13:xx and 16:2x, right after bench WAV imports (Sync Library upload, presumably).
   Effects: (a) false "next track needs 44100 Hz; arming the boundary latch" (0.20 engineF 136.9 s, next track was 96k);
   (b) newestDecoderLossy -> off-grid track labeled "lossy (... the decoder it reused is lossy)";
   (c) "the track's own decoder is lossy" if one lands at the track's rate inside its window -> menu shows lossy.
   Chris reports "sometimes the bit depth indicates lossy when it's clearly not". Mechanism (c)/(b) fits; whether his
   sightings coincide with encoder activity is unknown: unified log keeps these lines < 1 day, and the 0.20 engine log
   of 13:29-16:09 was rotated out by my relaunches (only 3 logs kept). MY ERROR: copy logs before every relaunch.
3. 0.20 false-lossy verdicts on WAVs (engineA/C2/C3) were all on tracks playing at the wrong rate (resampled):
   samples really altered, but labeled "lossy" not "resampled". Clean runs (A2, P2) gave 16/24 bit correctly.
4. Music `add` in a per-file loop silently dropped 8 of 16 files twice (different ones each time, distinct audio).
   Not Nativerate. Driver now imports in one add and checks the playlist count before playing.

## Fix verification so far
- #114: new-track decisions say "(Music's rate for the track; file header 16-bit/24-bit)" for WAVs (P1, P2).
- P1 + P2: 15 rate switches, all "latched at the old track's end", all rewound to 0.001, 2.1-3.8 s.
- #116: P1 switch 4 (88.2k, DAC ready 2.09 s): "ignoring transient DAC scalar 0.995914"; no lock in the 12 s track;
  no zero runs in p1.out.f32 inside that track. P1 switch 7 (2.08 s): 0.999532 followed, locked 8.6 s. P2: all locks 3.5-10.1 s.
- p1: the only same-rate change (Chris's track -> s_44100_16_a, a new play command) out gap 21392 vs in gap 13235
  frames: +8157 (185 ms). Pre-latch stall suspected; natural same-rate boundaries to be measured in P3.
5. 16:38:04 relaunch (recorder p3): "DAC was still running for another client ... not taking the DAC ... setup failed;
   engine idle until it is turned off". Other client = REAPER (pid 38554, started 16:35:27, by Chris), MT 48 IO
   context 3077 + recording client report. Correct refusal by design; NOT a defect. Engine does not retry when the
   other client stops (stays idle until toggled) - observation only. P3 aborted: Music played to the DAC directly
   (no Nativerate) so its driver output (tracks "left after 7-8 s", position 0.0) is void.
   Debug-recorder defaults removed 16:41. Live tests paused until the MT 48 is free.
## Still to run (live)
- C1/C1b (#111 burst while engaged), C2 (#112 burst while stepped aside), R (take-back of the same track must continue)
- P3 (natural same-rate boundaries: pre-latch stall), A (one play per file), lifecycle quit/relaunch, soak/resources
- #113: P1/P2 were all "latched at the old track's end" (file-header path gives a decision early); not-latched cases
  now rarer; measure in whichever runs produce them.
