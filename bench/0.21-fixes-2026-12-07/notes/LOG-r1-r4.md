# R1/R2/R3 session (2026-12-07, branch fix/0.21-123-125 @ 8c3e43d); data in /Users/chrisgillespie/Work/2026-12-06-nativerate-fixes/data/r2
- 05:20 from engine-mixed-2.log (traced by reading, not yet reproduced):
  R1: "track changed during switch" then a direct "Playing <new>" handled by the loop's pump() before the deferred
  block, without alreadyPausedAt -> switch reads the engine's pause as the listener's.
  R3: take-back, Music says 44100 for a 96k stream; its 96k lossless line arrives but resumeFromIdle never sets
  musicRateUnverified, so no upgrade.
  R2: Music posted Paused itself ~0.1 s after a rapid next onto Independence Day; engine sends no pause there. Test with
  the engine off.
- 05:55 REPRODUCED on 8c3e43d (data/r2: repro2.py, *-before.txt, engine-*-before.log): R1 5/18 bursts, R3 3/4.
  R2 (rapid next) is Music itself: with Nativerate quit, `next` from an uploaded WAV (u_*) into a stream leaves Music
  paused (steps.py, steps2.py, direct.py; 100%); streams-only rapid next ends playing engine off 6/6, on 10/10.
  Note: after quitting the dev app Music's position stuck at 0 until Music was relaunched (once; unexamined).
- 06:06 R1 fix 9b5d113, R3 fix 7a7882c committed locally, NOT pushed; 430 tests, typecheck ok. Dev build fix5 launched,
  waiting for the user to click Allow (Microphone, then Music Automation). Release app quit, dev RendererIdleSeconds=15.
  Next: data/r2 repro2.py R1 18, R3 4, r2b.py 10 (after); data/fix4/bench.sh (copy to fix5); push; PR #128 text;
  delete playlists "NR Torture (temporary)", "NR R2 (temporary)"; delete RendererIdleSeconds; relaunch release app.
- 07:15 DONE. After (7a7882c): R1 36/36, R3 12/12, streams-only next 10/10; bench data/fix5 (stream run 1: A Story
  Never Told at 44.1k, own line 3.002 s after Playing = past the 3 s window; r4.py 12/12 pass; rerun 16/16).
  Pushed 7a7882c, PR #128 description updated. Release app relaunched, temp playlists deleted, dev default removed.
  Open: the 3 s late-line window; Music position stuck at 0 once after quitting the dev app.
- user: "just change the label, never interrupt playing audio". Found: the late 48k line armed the boundary latch and
  held output 4 s (fix5/engine-streams-run1.log t=2305.5-2309.5). Committed locally (not pushed, not run in app):
  latch waits for the new track's Playing; label follows lossy rendition / late lossless line. 441 tests, typecheck ok.
  Build Nativerate-Dev-fix6.zip. Next: swap to dev build (user Allow), check skips still latch at the gap, bench.
- DONE: 3902877 verified (data/fix6) and pushed, PR #128 updated, release app restored, temp playlists removed.
