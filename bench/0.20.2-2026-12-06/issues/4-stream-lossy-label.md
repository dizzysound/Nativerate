## Summary
User report: the menu's depth label sometimes says **lossy** for lossless playback, and seemingly only on streamed Apple Music. The bench reproduced one form of it: a stream that opens on Music's AAC decoder shows "lossy" until the ALAC line arrives, and costs an extra rate switch. A label that stays "lossy" for a whole track was **not** reproduced.

## Environment
Nativerate 0.20.2 (build 17); Mac17,8, macOS 27.2.1; Neumann MT 48; 16 Apple Music subscription streams. Bench of 2026-12-06.

## Seen (1 of 16 streams, `logs/engineS-raw.log`)
```
[ 12.792] playerInfo: Playing Age of Anxiety I
[ 13.021] new track Age of Anxiety I: Music says 44100 Hz for a streamed track …; holding at the gate … (3 s)
[ 13.818] decoder: 48000.0 Hz (lossy)
[ 13.822] new track Age of Anxiety I: decoder 48000.0 Hz lossy (seen -1.025 s before Playing), DAC 96000 Hz -> switch to 48000
[ 15.370] decoder: 96000.0 Hz (lossless)
[ 17.209] lossless decoder at 96000.0 Hz after a lossy start or Music's rate for a stream; switching again
[ 22.936] source depth from the samples: 24 bit …
```
- `RendererOutput.sourceText` returns "lossy" whenever `sourceLossy` is set, so the menu read "lossy" from 13.822 to 17.209 s.
- The DAC went 96k → 48k → 96k.
- No other stream in the run set the lossy flag: one lossy decoder line in 16 streams. Two more streams upgraded from Music's 44.1k catalog rate (to 96k and 48k) without a lossy line, and 15 of 16 ended with a 16- or 24-bit grid verdict. The 16th is in the wrong-rate issue.

## Ways the label can stick (traced, not reproduced)
- **Late lossless line:** `pendingUpgrade` is set only when the lossless line comes within 10 s of the lossy one (`lossyTrackAt`). A slower ALAC setup leaves the track "lossy" to its end.
- **Upgrade, then off-grid:** after an upgrade, `offGridIsLossy` returns lossy for any off-grid window while `trackStartedLossy` is set, if Music changes nothing.
- **Encoder lines:** a stray AAC-encoder line at the track's rate inside its window (see the encoder-lines issue).

## Asks
- While a stream is held for its own line, don't let a lossy line decide the rate or the label at once. Show "? bit" until the lossless line or the 3 s timeout.
- Log every `setSource(lossy: true)` with its reason, so a reported "lossy" can be traced from an exported log.
