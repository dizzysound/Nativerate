## Summary
Two Apple Music streams got a "neither 16 nor 24 bit" depth verdict in 0.21, and it stuck for the rest of the track. Both measured correctly (24 bit and 16 bit) in the 0.20.2 bench of the same streams. The menu label kept Music's depth, so it never read "lossy". But the source is "known lossless", so `offGrid` was set, and the Bit-perfect check would report "Samples aren't bit-exact before the DAC" with Music's volume at 100 and EQ off. Seen 2 of 16 streams.

## Environment
Nativerate 0.21 (build 18); Mac17,8, macOS 27.2.1; Neumann MT 48; the same 16 Apple Music streams as the 0.20.2 bench, about 25 s each. Bench of 2026-12-06.

## Seen (`logs/engineS-raw.log`)
**Age of Anxiety I** (96 kHz, 24 bit; 0.20.2 measured 24 bit):
```
[268.910] new track Age of Anxiety I: decoder 96000.0 Hz lossless …, DAC 88200 Hz -> switch to 96000
[271.429]   rewound to 0.001 (was 0.071, played ~0.980 s), play; switch 13 done …
[271.480] decoder: 48000.0 Hz (lossy)
[271.480] decoder: 96000.0 Hz (lossless)
[271.481] decoder: 48000.0 Hz (lossy)
[271.482] decoder: 96000.0 Hz (lossless)
[273.533] source depth from the samples: neither 16 nor 24 bit (… (99279 of 99328 samples): Music changes them (volume, Sound Check, EQ) or the source is float); Music's log said 24 bit
```
After the rewind, Music opened its AAC decoder again, then the ALAC one. Nearly every sample in the measured window was off both grids, which fits about a second of AAC audio after the seek. If so, the samples really weren't bit-exact for that second. But the verdict then held for the whole track, and the stated cause ("Music changes them") is wrong.

**Down In It** (44.1 kHz, 16 bit; 0.20.2 measured 16 bit):
```
[444.166] new track Down In It (Music's rate for the track; no decoder line at it yet): decoder 44100.0 Hz lossless …
[444.479] decoder: 44100.0 Hz (lossless)
[446.276] source depth from the samples: neither 16 nor 24 bit (… (1421 of 90438 samples): Music changes them …); Music's log said 16 bit
```
1.6% of samples off the grid, in the window where Music created the track's own decoder 0.3 s in. That looks like a short transient, not a level change.

## Likely cause (traced, not reproduced on demand)
- The verdict only ever moves up (16 → 24 → neither). One window with a transient settles the track for good.
- A "clean" window excludes Music's player notices (`lastInfoAt`) and routines, but not decoder lines. A decoder created mid-track, or a seek that reopens the AAC decoder first, lands inside a measured window.

## Expected
- Treat a window that contains a new decoder line like one that contains a notice: don't measure it.
- After a seek on a stream, start measuring only once the lossless decoder line follows, as `gridAwaitClean` already does after an upgrade.
- Consider letting a lone off-grid window be outvoted by later clean windows, instead of fixing the verdict at "neither".
