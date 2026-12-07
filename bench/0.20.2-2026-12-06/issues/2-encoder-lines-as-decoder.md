## Summary
Music's **AAC encoder** writes the same `Input format:` log line as its decoders. The engine reads every such line as a lossy *decoder* line: `decoder: 44100.0 Hz (lossy)`. These lines belong to no playing track. They show up in bursts, about 1–2 per second, even while only lossless WAVs play, and even with Music stopped. They feed the next-track lookahead and the lossy inference.

## Environment
Nativerate 0.20.2 (build 17), also 0.20; Mac17,8, macOS 27.2.1, Music with Sync Library. Bench of 2026-12-06.

## Evidence
- The raw lines from Music (`logs/music-encoder-lines.txt`):
  ```
  Music[42555] [com.apple.coreaudio:ac] ACMP4AACBaseEncoder.cpp:311 (0x77afceca40) Input format:  2 ch,  44100 Hz, Float32, interleaved
  ```
- The engine's own parser on that line, `SourceInference.swift` at 0dbed51 (`tools/parse-probe.swift`): `DecoderInputFormat(rate: 44100.0, bits: nil, lossless: false)`.
- On this Mac, encoder lines appeared only in the 13:00 and 16:00 hours on 2026-12-06: 20 and 32 lines, both right after the bench imported WAV files into Music. Presumably that's Sync Library preparing uploads (not confirmed).

## Effects seen or traced
1. **Seen (0.20 bench, engineF):** two lossy 44.1k encoder lines while a 176.4k WAV played led to `next track needs 44100 Hz; … arming the boundary latch`, but the next track was 96 kHz.
2. **Traced:** `newestDecoderLossy` takes the newest line. An off-grid track with no decoder line of its own is then labeled `lossy (no decoder line of its own, the decoder it reused is lossy …)` instead of "changed by Music".
3. **Traced:** an encoder line at the playing track's rate inside its own-line window triggers `the track's own decoder is lossy`, so the menu shows **lossy** for a lossless track.

## Expected
Only decoder lines count. Filter on the logging component (`*Decoder.cpp`, not `*Encoder.cpp`), or reject `Float32, interleaved` inputs, which no decoder logs. Add a regression test for the encoder line next to the existing `#98` `DecoderInputFormat` tests.
