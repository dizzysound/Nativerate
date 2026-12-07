> **Correction (2026-12-06):** the premise of this draft is wrong. Music's raw log shows the track was a 24-bit ALAC stream and the engine labeled it correctly; see #125 (retitled) and REPORT.md.

## Summary
A lossy track started while the engine was stepped aside was never labeled lossy. The take-back path decided the rate from Music's catalog rate and logged no source decision. Music's only decoder lines for the track were `44100.0 Hz (lossy)`, three of them. The depth check then found the samples off every grid and blamed Music's settings ("Music changes them (volume, Sound Check, EQ)"), with "Music's log said 24 bit". The previous track was a 24-bit WAV, so that 24 bit looks carried over. Seen 1 of 1. This is the opposite of the "lossy on lossless" reports: here a lossy track reads as lossless.

## Environment
Nativerate 0.21 (build 18, commit 607c08a); Mac17,8, macOS 27.2.1; Neumann MT 48. Bench of 2026-12-06. The track, "Been Undone (Bright-Side Mix)", was played by the listener from outside the library (AppleScript can't find it in library playlist 1), after the engine had stepped aside for 60 s of idle.

## Log (`logs/engineP-raw.log`)
```
[525.134] playback began while stepped aside ((current track)); taking the output back
[525.908] decoder: 44100.0 Hz (lossy)
[526.886] resume: track changed during take-back -> Been Undone (Bright-Side Mix); pausing and evaluating landed track
[526.962] decoder: 44100.0 Hz (lossy)
[527.152] resume: Been Undone (Bright-Side Mix) at 44100 Hz (Music's rate for the track); decoder log stream running, started 214 s ago, last line 0 s ago
[527.160] switch 16: Been Undone (Bright-Side Mix) needs 44100 Hz (DAC 48000); not latched: cut at the play position; …
[530.556]   rewound to 0.001 (was 0.616, played ~0.048 s), play; switch 16 done 3.403 s after the request
[530.565] decoder: 44100.0 Hz (lossy)
[535.653] source depth: no window on the 24-bit grid within 5 s of the lossless decoder; measuring anyway
[536.671] source depth from the samples: neither 16 nor 24 bit (… (76697 of 89088 samples): Music changes them (volume, Sound Check, EQ) or the source is float); Music's log said 24 bit
```
- There's no `library:` line and no `new track …: decoder … lossy` line, as the normal new-track path logs.
- `source depth: … within 5 s of the lossless decoder` means the engine was waiting on a lossless line, which this track never had.
- The menu label then shows the depth from `publishedDepth` (apparently 24 bit) instead of "lossy", and the Bit-perfect check would blame Music's settings.

## Likely cause (traced from the log only; the code path is not traced)
`resumeFromIdle`'s new-track branch takes `musicTrackRate(name:)` when Music answers, and skips the own-line check. The track's own lossy decoder lines (525.908 and 526.962, both after its Playing at 525.134) never reach `setSource(lossy:)`. The source state (`sourceKnown`, `logBits`, `upgradedToLossless`) seems to be left over from the previous track.

## Expected
The take-back's new-track branch should make the same source decision as `handleInfo`'s new-track path: look up the library source, use the track's own decoder lines, and label it lossy when they're lossy. Reset the source state before measuring the new track.
