# Nativerate 0.21.1 on a second Mac, 2026-12-07

MacBookPro18,3, macOS 27.2.1 (26B131), SIP on, RME Babyface Pro (USB). The released 0.21.1 (build 19, a29364e), driver 1.4.0 (build 12). All earlier 0.21 benches ran on one Mac17,8 with a Neumann MT 48.

Driver: `tools/bench.py`, run over SSH against the Mac's own Music library (Apple Music streams and local files; nothing was imported). It samples Music's state and the DAC's nominal rate about every 1.4 s. Logs: `logs/`; `engine-exclusive.log` is the one engine log covering every Exclusive Mode phase. No DAC output was recorded, so rate results are the DAC's nominal rate and the engine log.

## Verdict
Exclusive Mode and Standard mode work on this Mac and DAC. Three defects were found: the driver installer (#132, fixed, PR #133 merged), a skipped-to stream's own decoder line being discarded (fix in PR #136), and a stream playing at Music's wrong catalog rate (#135, open).

## Driver installer (#132)
0.21 dropped the `killall coreaudiod` fallback, and SIP refuses `launchctl kickstart` for coreaudiod, so installing the driver here ended in an error with the new files in place and coreaudiod not restarted. `sudo killall coreaudiod` cleared it. PR #133's installer has not been run through the administrator prompt.

## Exclusive Mode
| Check | Result |
|---|---|
| 15 Apple Music streams, 25 s each | each ended playing with the DAC at the track's rate (`exclusive-1.out`) |
| Seeks in two streams | no depth verdict changed |
| 12 local files at natural track ends (jump to 8 s before each end) | 8 played, in an order other than the playlist's (see Shuffle); 96 kHz files were not among them |
| Resume after 80 s idle | 2 of 2 resumed |
| Rapid `next`, local files only | 8 of 8 ended playing |
| Rapid `next`, streams only | 8 of 8 ended playing |
| Rapid `next`, local and streams mixed | 12 of 16 ended playing |
| Same mixed bursts, Nativerate quit | 7 of 16 ended playing |
| Switches over the whole log | 82 logged done; no "paused again", unconfirmed pause or 4 s held latch |

Playing 32 kHz and 22.05 kHz files left the DAC at 44.1 kHz: the virtual device offers 44.1 kHz and up.

**Rapid `next` leaving Music paused** happened more often with Nativerate quit (9 of 16) than running (4 of 16), which supports the earlier reading that Music does this itself, now on a second Mac and library. The two runs had the same playlist and `next` timing but not the same track order. With Nativerate running, one of the four pauses came with no engine action; in the other three Music posted "Paused" within 150 ms of a stream's "Playing", and the engine logged that it stays paused.

**Depth verdicts:** 101, of which 17 were on neither grid. 15 were 32 or 22.05 kHz files, which Music resamples. The other 2 (Remember, O Thou Man; Sweetwater Stride) were measured while the gate held the output for the track's decoder line; each was remeasured on the 16 or 24 bit grid after the switch.

**Underruns:** the counter went from 0 to 2912 frames once, between 10:09:16 and 10:09:46, around a take-back (DAC released at 48 kHz, then a 96 kHz stream). Five repeats of that sequence added none (`takeback.out`). Cause unknown.

## Standard mode (PR #131)
| Check | Result |
|---|---|
| 15 streams, default settings | DAC at the track's rate for all, switching up and down |
| 12 local files, default settings | switched for the first 96 kHz Apple Lossless file; the MP3 and AAC files that followed left it at 96 kHz |
| 12 local files, "Detect local files" on | all switched (22.05 kHz to 32 kHz, the nearest the DAC has) |

The second row is how the code works: Standard mode reads Apple Lossless decoder lines, and other local formats need "Detect local files" (off by default).

## Items not shown live before
- **3902877, label follows a late lossless line:** seen once, on this Mac before the bench (08:50:16, release app): `a late lossless line at 44100 Hz: the label follows it; playback is left alone`, then a 16 bit verdict. That log is not included.
- **3902877, mid-track decoder line leaves playback alone:** logged repeatedly (Music preparing the next track); nothing was held.
- **3902877, lossy label after a lossy rendition:** not seen.
- **The 3 s window:** in single plays a stream's own line came at most 1.58 s after Playing. An earlier version of this report said two lines in rapid `next` rounds came 3.16 s and 3.40 s late. That was wrong: the unified log shows each stream's own line arrived 1.2 to 1.4 s **before** the Playing the engine acted on. The engine discarded it as the previous track's and held the track; the "late" line followed the engine's own pause. See PR #136.
- **The 10 s wait for lossless audio:** at most 3.5 s here.

## Live run of the skip fix (533e646, PR #136)
48 rapid-skip rounds and 15 single streams, Developer ID build, same Mac and DAC. Raw logs of this run are not included.
- The new rule applied 23 times, none to a stream at the wrong rate.
- 90 switches completed; no "paused again", unconfirmed pause or 4 s held latch; no underruns.
- 11 skip rounds ended paused. 3 waits for a decoder line ran out (not analyzed).
- Two rounds ended at 44.1 kHz on 48 and 96 kHz streams, through a path the fix does not change (#135).

## Open
- #135: wrong catalog rate and the stream's own line before Playing.
- PR #133's installer has not been run live.
- PR #136 is not merged.
- The one underrun event above.
- A depth verdict can be taken while the gate holds the output; it corrected itself both times.
- One switch logged `played ~-0.475 s`: a switch queued behind an interrupted one reuses the earlier pause time. The rewind still went to 0.001 (read from the code; log text only).
- Not testable on this DAC: hardware mute (the engine emulates it). Its physical format is float32, so integer output is presumably untestable too (inferred). Integer mode, DAC capture and sleep/wake were not run.

## Bench side effects
- Music was driven for about an hour. Two temporary playlists were created and deleted.
- Shuffle read off before the bench and on afterward; the driver never set it, and why it changed is unknown. It was set back to off.
- Nativerate was relaunched in Standard mode twice and left in Exclusive Mode, with `PreferLocalFileDetection` removed again.
- One stream in the list (a downloaded subscription track with no file on disk) hung `play` for about 30 s and was dropped from later phases.
