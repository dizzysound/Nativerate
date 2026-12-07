## Summary
A 96 kHz/24-bit Apple Music stream (Age of Anxiety I) played **whole at 44.1 kHz**, resampled by Music. The engine decided on a decoder line 12 s older than the track's Playing, from the previous track, and logged no `library:` line, so the track wasn't held as a stream. When the track's own `96000 Hz 24-bit (lossless)` lines came 0.35 s later, no upgrade followed. This is like #121, which 0.21 fixed for a different trigger. Seen 1 of 1 on a dev build of 0.21 plus the #123–#125 fixes (bad75e7). The track was played by persistent ID right after the previous stream ended, following seeks in that previous stream.

## Log
```
[ 31.770] decoder: 44100.0 Hz 16-bit (lossless)          (previous track, Down In It)
[ 43.934] playerInfo: Playing Age of Anxiety I
[ 43.975] new track Age of Anxiety I (Music's rate for the track): decoder 44100.0 Hz lossless (seen 12.170 s before Playing), DAC 44100 Hz
[ 44.323] decoder: 96000.0 Hz 24-bit (lossless)
[ 47.149] source depth from the samples: neither 16 nor 24 bit (… 89027 of 89088 samples …)
```

## Expected
A decoder line from well before the track's Playing isn't the track's own. The track should be held like a stream, or treated as unverified, and its own lossless 96k line should decide the rate or upgrade to it.
