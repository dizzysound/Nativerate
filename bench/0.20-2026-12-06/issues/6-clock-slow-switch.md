## Summary
On the Neumann MT 48, rate changes take one of two speeds: about 0.6 or 1.4 s, or about **2.1 s**. Of 11 uncontested 2.1 s changes, 6 started the clock follower from a DAC scalar **0.3–0.8% off** (0.991675–0.996618) and needed **13.7–15.7 s** to lock; 3 started mildly off (0.999487–0.999744, lock 7.9–9.1 s); 2 started clean. Fast changes start at 0.99996–1.00009 and lock in 3.5–4.8 s. During one such window, **two runs of digital silence (168 and 456 samples, 3.8 + 10.3 ms)** appeared mid-track, already present in what the engine read from the virtual device (upstream of the engine). The dropout was observed **once**. It did not recur in 8 further recorded switches, one of which had a 0.995737 start. The slow-lock pattern recurred 6 times in 11.

## Data (engine log, bench of 2026-12-06)
| switch | DAC ready | first scalar | lock after |
|---|---|---|---|
| 48 k → 88.2 k (switch 3) | 2.104 s | 0.991675 | 15.7 s |
| 96 k → 176.4 k (switch 5) | 2.094 s | 0.996618 | 13.9 s |
| 192 k → 88.2 k (switch 18) | 2.095 s | 0.995628 | 14.0 s |
| 96 k → 176.4 k (switch 24) | 2.095 s | 0.993910 | 14.9 s |
| 48 k → 44.1 k (recorded run 1, switch 2) | 2.101 s | 0.993228 | 15.1 s |
| 192 k → 88.2 k (recorded run 2, switch 4) | 2.086 s | 0.995737 | 13.7 s |
| 192 k → 88.2 k (switch 30) | 2.089 s | 0.999744 | 7.9 s |
| 48 k → 44.1 k (recorded run 2, switch 2) | 2.124 s | 0.999598 | 8.6 s |
| 96 k → 176.4 k (recorded run 2, switch 7) | 2.092 s | 0.999487 | 9.1 s |
| fast switches (0.58–1.37 s ready) | | 0.99996–1.00009 | 3.5–4.8 s |

Started clean despite a 2.1 s ready: 44.1 k → 192 k (switch 21, 2.104 s, 0.999998) and 44.1 k → 192 k (recorded run 2, switch 3, 2.114 s, 1.000022).

## The dropout
Recorded run 1 (`RendererDebugRecord`), 48 → 44.1 kHz, 1 kHz continuous test tone. 1.55 s after Music resumed (input frame 1,406,808), `in.f32` has zero runs of 168 and 456 samples with tone on both sides, and `out.f32` carries them through to the DAC with hard steps at the edges (both channels). The clock log shows 0 overruns and 0 underruns for the run. The only engine actions nearby were the start of clock following at scalar 0.993228 (36.510) and `virtual device latency -> 3920 frames` (36.515). The same latency change after the previous switch (scalar 0.999995) caused no gap, which argues against latency alone.

## Questions
- Is the first post-switch DAC scalar measured before the MT 48's timestamps settle (it reports ready at ~2.1 s)? Seeding the follower with that sample steers the virtual device clock (`'LSrs'`) up to 0.8% off for ~15 s while Music is playing to it.
- Could a large `'LSrs'` step at the start of following make Music's IO (or the plug-in's loopback) skip a few ms? A recorded run with more slow switches would tell.

## Environment
Nativerate 0.20 (15), driver 1.3.0 (11), macOS 27.2.1, Mac17,8, Neumann MT 48 (USB). Unchanged in 0.20.1.
