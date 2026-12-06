## Summary
At a natural (playlist) boundary that the latch did not catch ("not latched: cut at the play position"), the DAC can play the **next track's opening, resampled by Music to the old rate**, before the switch. Then the track restarts from 0.001 s at its own rate. The listener hears a short false start. Observed once in 8 recorded switches: **93 ms** at the 88.2 → 176.4 kHz boundary.

## Environment
Nativerate 0.20 (15), driver 1.3.0 (11), macOS 27.2.1, Mac17,8, Neumann MT 48. Unchanged in 0.20.1.

## How it was measured
The engine's own debug recorder (`RendererDebugRecord`) recorded a playlist of 15 s continuous 1 kHz tone files (no silence padding) at 44.1/48/192/88.2/176.4/96 kHz. Since every file is 1 kHz, zero crossings per sample identify each file's native rate: 10 per 441 samples at 88.2 k, 5 at 176.4 k.

Switch 5 (`long_176400_24 needs 176400 Hz (DAC 88200); not latched: cut at the play position; boundary reached 0.099 s … played ~0.586 s`). In `out.f32` (what went to the DAC):
- The 88.2 k track played in full: 1,322,895 of 1,323,000 frames.
- Then Music's 8,801-frame inter-track gap.
- Then **8,191 frames of 1 kHz at 88.2 k spacing** (zc ≈ 10) before the switch silence. The new file's own samples would give zc ≈ 5, so these frames are the 176.4 k track resampled by Music to the device's 88.2 kHz.
- After the switch: zc 5, the track at its own rate from 0.001 s.

`in.f32` has the same gap followed by 56,831 frames of the resampled track (Music played ~0.59 s before the pause).

## Likely cause (traced from code)
`switchRate` uses `retroGap()` only for a gap that "B hasn't played yet". Here B had already played past Music's gap when the switch was decided (~0.1 s after Playing), so `retro` is nil and the marker becomes `ring.readPos`. What B played past the gap was the new track at the old rate.

## Not affected
The 7 other recorded switches were clean: latched at the old track's end ×2, latched at the gap after the fact ×3, and 2 more not latched with no new-track audio before the cut. In an earlier recording, both track tails at a not-latched and a latched boundary reached the DAC intact (to within 10 ms).

## Expected
When B has already played past the boundary gap, cut at that gap anyway, so the new track's opening doesn't go out at the wrong rate. Or mute B from the gap onward. The rewind replays it at the right rate either way.
