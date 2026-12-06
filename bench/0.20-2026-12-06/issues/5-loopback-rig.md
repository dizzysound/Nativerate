## Summary
On macOS 27.2.1, `scripts/loopback/run_all.sh` reports **every case as `FAIL playback`** even though Music plays each file. A second problem: its rate-priming step stops Music in the middle of Nativerate's switch, which skews the switch it then measures.

## 1. `play (POSIX file …)` inside `tell application "Music"` errors -1728
```
osascript - "$F" <<'APPLESCRIPT'
on run argv
  tell application "Music" to play (POSIX file (item 1 of argv))
end run
APPLESCRIPT
→ execution error: Music got an error: Can't get POSIX file "…/ref_44100_16.wav". (-1728)   rc=1
```
Yet `player state` is `playing` 3 s later, and the engine logs the track. `play()` returns 1, so all 12 cases fail. Coercing outside the `tell` works with rc=0:
```
osascript -e 'set f to POSIX file "…"' -e 'tell application "Music" to play f'
```
(The same in-`tell` coercion appears in the prime step.)

## 2. The prime step stops Music mid-switch
`run_case` plays the file, waits for `recorder --wait-rate` (returns as soon as the DAC reaches the rate), then calls `stop_music` right away. The DAC reaches the rate *during* Nativerate's switch, before its rewind and play. In the bench run that gave `position unreadable (not rewound)` on 4 of 6 switches and one `Music was paused by the listener` on the switch being primed. Uncontested switches on the same machine were all clean (rewound to 0.001).

Suggested: after `--wait-rate`, wait for the engine's `switch N done` (or for Music to be `playing` again) before `stop_music`.

## Environment
macOS 27.2.1 (Music on macOS 27.2.1), Neumann MT 48, `FORMAT_ONLY=1 DEV="MT 48" OUT_DEV="MT 48"`.
