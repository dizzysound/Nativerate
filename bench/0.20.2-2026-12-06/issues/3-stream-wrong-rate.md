## Summary
An Apple Music stream played **whole at the wrong rate**. Music reported 44.1 kHz for "One Slip (Remix 2019)" (Pink Floyd): Music's catalog rate for streams is the AAC version's. The engine switched the DAC 48k → 44.1k on that number. The stream's own decoder lines then all said **48000 Hz lossless**, and the engine never corrected the rate. Music resampled 48 → 44.1, and the grid check found the samples on neither grid. Seen 1 of 16 streams.

## Environment
Nativerate 0.20.2 (build 17); Mac17,8, macOS 27.2.1; Neumann MT 48; Apple Music subscription streams, each played by PersistentID for about 25 s. Bench of 2026-12-06.

## Log (`logs/engineS-raw.log`)
```
[239.827] new track Father, Son (…): decoder 48000.0 Hz lossless (seen -0.654 s before Playing), DAC 48000 Hz
[264.311] playerInfo: Playing One Slip (Remix 2019)
[264.407] new track One Slip (Remix 2019): the newest decoder line says 48000 Hz, Music says 44100 Hz for the track; Music's decides
[264.408] new track One Slip (Remix 2019) (Music's rate for the track; no decoder line at it yet): decoder 44100.0 Hz lossless …, DAC 48000 Hz -> switch to 44100
[264.608] decoder: 48000.0 Hz (lossless)
[264.799] switch 7: One Slip (Remix 2019) … needs 44100 Hz (DAC 48000) …
[266.052] decoder: 48000.0 Hz (lossless)
[268.507]   rewound to 0.001 …; switch 7 done 4.099 s after the request
[268.583] decoder: 48000.0 Hz (lossless)
[273.589] source depth from the samples: neither 16 nor 24 bit (… 46429 of 47104 samples): no decoder line of its own, so lossy or changed by Music
```
Every other stream in the run logged `library: Apple Music AAC audio file, subscription, no file on disk`, and then either held at the gate for its own line (`Music says 44100 Hz for a streamed track …; holding …`) or upgraded (`the stream's own decoder is lossless at 96000 Hz; Music said 44100 Hz`). One Slip logged **no `library:` line**.

## Likely cause (traced, not instrumented)
1. `librarySource(name:)` returns `(false, false, nil)` silently when `scripts.trackSource()` fails, or when its name doesn't match. The stream is then treated as a local track: it isn't held at the gate, and `musicRateUnverified` stays false, so Music's catalog rate decides.
2. The stream's 48k lossless lines matched the previous track's rate (Father, Son, also 48k), so they read as the previous decoder's. Nothing compared them with the 44.1k decision.

Why `trackSource()` failed here isn't known. Hypotheses: the script ran 0.1 s after Playing and still saw the previous track's name, or the AppleScript timed out.

## Expected
- An empty library result should not count as "local file". Log it, and treat a track with no file on disk as unverified, the way a stream is.
- A lossless decoder line at a rate other than the decided rate, inside the new track's window, should trigger the upgrade path. That holds even when the line's rate equals the previous track's.
