## Summary
When playback starts while the engine is **stepped aside** (DAC released after 60 s idle) and the listener skips through a few tracks, the take-back treats the landed track as a *resumed* one:
- It plays about **2.3 s at the old rate** (resampled by Music) while the engine waits 2 s for Music's sample rate and then another 2 s for a decoder line.
- The switch then **rewinds only by what it cut (to ~2.35 s), not to the start**.
- The log names the burst's *first* track.

Reproduced 2 of 2. This contradicts the README's "no track starts at the wrong rate".

## Environment
Nativerate 0.20 (15), driver 1.3.0 (11), macOS 27.2.1, Mac17,8, Neumann MT 48, local WAV files. Unchanged in 0.20.1.

## Reproduction
1. Exclusive Mode on, Music stopped until the log shows `Music idle 60 s: stepping aside`.
2. Five `play` commands 0.6 s apart: 96 k, 44.1 k, 192 k, 48 k, **176.4 k**.

Both runs:
```
[457.818] playback began while stepped aside (ref_96000_24); taking the output back
[461.315] new track ref_96000_24: Music gave no sample rate for it within 2.103 s; using the decoder lines
[463.318] resume: no decoder line within 2 s
[463.494] resume: ref_96000_24 at 176400 Hz (file header); …
[463.602] switch 12: ref_96000_24 needs 176400 Hz (DAC 88200); not latched: cut at the play position …
[465.523]   rewound to 2.348 (was 2.596, played ~0.148 s), play; switch 12 done 2.027 s after the request
```
Run 1 was identical: `rewound to 2.347 (was 2.578 …)`. Music was on `ref_176400_24` the whole time from 290.56 s.

## Expected
Once the take-back sees that Music's current track differs from the one that triggered it, or has started since the take-back began, treat it as a new track: rewind to the start, as `decide` does for a new track.

## Notes
The 2 + 2 s waits seem to be the window in which the wrong-rate audio plays. With no Music sample rate, the file header (already used here: "at 176400 Hz (file header)") could decide sooner for a local file.
