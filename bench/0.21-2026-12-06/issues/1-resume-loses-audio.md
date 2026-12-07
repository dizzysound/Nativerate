## Summary
Resuming a paused track after the 60 s idle step-aside can skip about 1.6 s of it. The take-back's pause didn't stop Music, so Music kept playing for 1.7 s while the engine took the DAC back. The engine then set the resume point from Music's position at that moment (5.613 s), not from where the listener paused (4.010 s). Both Music's position and the DAC recording show the gap. Seen in 1 of 2 tries. The same missed pause shows up at ordinary rate switches in 5 of 12 (0.20.2: 2 of 18), where it costs nothing because a new track restarts at 0.001.

## Environment
Nativerate 0.21 (build 18, commit 607c08a), driver 1.4.0 (12); Mac17,8 (M5 Pro), macOS 27.2.1; Neumann MT 48. Bench of 2026-12-06.

## Steps
`bench/0.21-2026-12-06/tools/drive2.sh R`: play a 12 s 96 kHz WAV, pause it at about 4 s, wait 75 s (the engine steps aside at 60 s), press play.

## Seen (`logs/engineC-R-raw.log`, recording `vrec/c`)
| Time (s) | Event |
|---|---|
| (drive) | Paused at Music position 4.010 |
| 276.487 | `playback began while stepped aside (u_96000_24_d); taking the output back` |
| 277.491 | `other apps: player stopped`: the `wait(1) { !self.playing }` after `scripts.pause()` ran its full second; Music was still playing |
| 278.212 | DAC ready |
| 278.283 | `Music playing during the switch; paused again` |
| 278.309 | `rewound to 5.613 (was 5.764, played ~0.051 s)` |

DAC tone map (`logs/tones-c-out.txt`): the track's 1300 Hz section is 11 s long. The DAC got 4.000 s before the pause and 5.350 s after, about 1.6 s short. In the second try (`driveR2.txt`) the pause took, the player stopped 0.1 s after the take-back began, and the track resumed at 6.753 after pausing at 6.806: correct.

0.20.2 did the same test correctly: paused at 2.536, resumed at 2.395.

## Likely cause (traced, not instrumented)
- `switchRate` computes the rewind as `pos - played - 0.1`, where `played` counts only from the switch request. On a resume, it doesn't know about time Music played before that.
- `resumeFromIdle` sends `scripts.pause()` once, waits up to 1 s for `!playing`, and goes on whether or not Music stopped.
- Hypothesis: 0.21's direct AppleEvent pause (`MusicAppleEvents.pause`) reaches Music before Music has finished its own play, and Music ignores it. 0.20.2's `osascript` pause arrived later. The rate of "paused again" at switches went from 2 of 18 (0.20.2) to 5 of 12 (0.21), which fits but doesn't prove it.

## Expected
- In `resumeFromIdle`, read Music's position when playback begins (or keep the position at the listener's pause), and rewind there, not to a position computed after the take-back.
- If `!playing` isn't reached within the wait, pause again and confirm, as `switchRate` already does with "paused again".
