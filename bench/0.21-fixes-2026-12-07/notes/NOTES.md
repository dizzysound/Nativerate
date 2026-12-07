# Fixes for #123-#125 (branch fix/bench-0.21-123-125, worktree .claude/worktrees/bench-fixes-0.21, from 607c08a)

## Root causes (2026-12-06)
- #123 resume skip: resumeFromIdle sends pause once, stamps pausedAt before Music stops, waits 1 s, goes on.
  switchRate rewinds to pos - (pausedAt - tPlay + 0.05) - 0.1: time Music kept playing after a missed pause is never
  subtracted. Same formula in 0.20.2; 0.21's direct AppleEvent pause misses more often ("paused again": 0.21 A 8/12,
  C-R 5/6; 0.20.2 A 2/18). Whether Music drops or ignores the early pause: unproven (no OSStatus/state logged).
- #124 sticky off-grid: grid windows next to a decoder line (seek, decoder handover) are counted; one bad window
  sticks (rank only up). Seek experiment (vrec/seek, grid-seek-in.txt): every seek gives 1-2 windows of 74-90% on grid.
  Age of Anxiety after the engine's rewind: ~3.5 s of Music's AAC rendition (on neither grid) then 100% 24-bit;
  gridAwaitClean (5 s, armed before the rewind) expired 1 s before ALAC took over. Regression from #122 for the
  held-stream path (lossless line reaches decide() directly, no await). Down In It: decoder handover 0.3 s in.
  Also seen: Down In It 16 bit -> "24 bit near" after a seek (engine-seek.log 53.340).
- #125 (retitled): track was 24-bit ALAC (Music raw log), engine labeled it right; handleLine's log dedupe
  (rate same and < 0.5 s) hides a lossless line after a lossy one -> misleading logs.

## Implemented (2026-12-06, worktree sharp-einstein-0e21af, branch fix/0.21-123-125; not pushed)
- 80be281 #125, 610e7c4 #124, bad75e7 #123. Tests + typecheck pass; dev build: Nativerate-Dev-fix.zip.
- Open: a seek in a stream whose AAC line is at another rate than the track, outside the track's own-line window,
  is not counted as the playing track's line (can't be told from a next-track pre-roll), so neither #124 rule fires there.
