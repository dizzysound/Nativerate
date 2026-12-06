## Summary
In Exclusive Mode, when the listener starts several tracks in quick succession while the engine is holding the DAC, the engine switches for the **first** new track only. The track Music ends up on is never evaluated, so **it plays at the previous track's rate, resampled by Music**. The grid check then reports the lossless track as "neither 16 nor 24 bit … lossy". Reproduced 2 of 2.

## Environment
Nativerate 0.20 (build 15), driver 1.3.0 (11); Mac17,8 (M5 Pro), macOS 27.2.1; Neumann MT 48; local WAV files (Music lossless on, volume 100, EQ/Sound Check off). Bench of 2026-12-06. Code checked against `main` at a44e526 (0.20.1): no changes to `VirtualDeviceEngine.swift`.

## Reproduction
Engine engaged (DAC hogged), then 4 `play` commands to Music 0.6 s apart, each a file at a different rate:
- Run 1: 48 k → 192 k → 44.1 k → **96 k**. The engine switched for 48 k (switch 13). `ref_96000_16` then played its full 10 s (485.26 → 495.53) with **no "new track" line and no switch**; the clock relocked at 48 kHz.
- Run 2: 192 k → 48 k → 88.2 k → **96 k**. Switch 15 went to 192 k. While Music played `ref_96000_16`, the MT 48's `kAudioStreamPropertyPhysicalFormat` read **192000 Hz** at two points 4 s apart.

Both runs then logged `source depth from the samples: neither 16 nor 24 bit … lossy` for a 16-bit lossless WAV, consistent with Music resampling it to the device rate.

## Likely cause (traced from code, not instrumented)
`VirtualDeviceEngine.handleInfo` begins with `guard !inRoutine else { return } // our own pause/play`. `switchRate` → `wait()` keeps calling `pump()`, so every Music notice that arrives during a switch is consumed and dropped as the engine's own, including `Playing` for a different PersistentID. Nothing re-reads Music's current track when the routine ends, and `lastTrackID` still names the track the switch was for. (`noticeTap` records these notices, but only `StallPolicy.ListenerWatch` uses it, to decide pause/play.)

## Expected
A track change reported during a switch is not lost. Either compare the notice's PersistentID with `lastTrackID` and queue a decision, or re-read Music's current track (PersistentID + rate) when the routine ends and decide if it changed.

## Evidence
Run-1 engine log excerpt:
```
[477.841] switch 13: ref_48000_16 … needs 48000 Hz (DAC 176400); not latched … 
[485.103]   rewound to 0.001 …, play; switch 13 done 7.284 s after the request
[485.103] playerInfo: Playing ref_192000_24
[485.103] playerInfo: Playing ref_44100_24
[485.262] playerInfo: Playing ref_96000_16
[489.722] clock lock: … (48 kHz; no switch to 96000)
[487.806] source depth from the samples: neither 16 nor 24 bit (… 92244 of 92244 samples): lossy …
```
