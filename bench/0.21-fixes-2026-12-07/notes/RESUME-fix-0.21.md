# Resume: Nativerate 0.21 bench fixes (checkpoint 2026-12-06 ~20:15)
Branch fix/0.21-123-125 (worktree .claude/worktrees/sharp-einstein-0e21af; pushed, draft PR) on v0.21 607c08a:
80be281 #125 log lossless-after-lossy lines; 610e7c4 #124 skip grid windows near decoder lines, 10 s await after
lossy line; bad75e7 #123 resume from take-back position + confirmed pauses; 528bd03 #126 own lossless line wins
over later AAC re-setup; b9daacc #127 stale (>3 s) line leaves Music's rate unverified; ce1fe48 #125 quieter log.
Tests 413 ok; typecheck ok. Dev builds: $F/Nativerate-Dev-fix2.zip (ce1fe48), app in $F/app. Each ad-hoc build
re-asks Microphone/Automation (user must click Allow).

## Bench results on dev builds (MT 48, logs in ~/Work/2026-12-06-nativerate-fixbench/logs)
- #123: 3/3 resumes land 0.1 s before the pause point; DAC tone map gapless (vrec/cr). Missed pauses at switches 0/12
  (0.21: 8/12), 0 "paused again" outside bursts, 0 NOT confirmed.
- #124: 16-stream run: all verdicts 16/24 except the case below; seeks no longer flip verdicts.
- #127: Age of Anxiety I after a stale 44.1k line: "Music's rate stays unverified", upgraded to 96k in 0.31 s.
- Playlist P 16/16 in order; burst runs correct; no wrong-rate audio in recordings.

## OPEN (next step): #126 variant, engine-final.log t=261.4-268.6 (Down In It, played right after a seek test)
Stream decided at once on "Music's rate ... no decoder line at it yet" WITHOUT a gate hold although library: says
stream (why no hold? first suspect). First own line AAC -> "source marked lossy" (correct by the new rule), ALAC 0.4 s
later (262.168); lossy-start upgrade await is 5 s ("no window on the 24-bit grid within 5.3 s"), Music still on AAC,
verdict "lossy (it started on a lossy decoder)" -> lossless stream labeled lossy. Candidate root causes to verify:
(1) missing stream hold when a same-rate lossless line from the previous play exists; (2) lossy-start upgrade path
await 5 s vs #124's 10 s; (3) offGridIsLossy infers lossy from trackStartedLossy even after the track's own lossless
line. Root-cause first (systematic debugging), test-first fix, rebuild, re-run tools/driveSeek.sh + driveS.sh.
Then: release Nativerate restored at /Applications; regular defaults untouched.

## 2026-12-06 20:19 (session sharp-einstein, #126 variant)
Root cause: lossless-upgrade grid await was 5 s (VirtualDeviceEngine.swift:877); AAC rendition outlasted it. Fixed in
3031369 (SourceInference.lossyRenditionAwait = 10, used by the #124 line too). No hold on that play because the DAC
was already at Music's rate (neededRate(r) == nil, VirtualDeviceEngine.swift:1901): by design, left as is; no earlier
lossless line existed (first track after launch). offGridIsLossy unchanged (it only turned "neither" into "lossy").
Repro on the fix build (data/fix3/engine-seek.log t=97): AAC first, ALAC +0.26 s, grid 7.9 s after, 16 bit.
Full bench running: data/fix3/bench.sh (logs in data/fix3/). Build: Nativerate-Dev-fix3.zip.
DONE 20:33: bench clean (data/fix3/, compare script cmp.py). Pushed 3031369; PR #128 updated and ready for review (not
merged); #126 commented and closed. Release 0.21 relaunched. Watch: 7.9 s of the 10 s await used in the repro.

## 21:15 torture (data/torture/: torture.py, rounds-mixed-1.jsonl, show.py, summ.py). All pre-existing in 0.21.
Confirmed from traces: D1 stepAside drops pendingUpgrade (stream paused right after start resumes at wrong rate, #2);
D2 take-back marks lossy/bits from a line at another rate (#1); D3 pendingUpgrade of the skipped track applied after
"track changed during switch" before the deferred notice -> wrong rate, engine's pause read as listener's, Music left
paused (#35, loop ~line 874); D5 seek during a new-track switch rewound to 0 (#24). Unexplained once: #33 (Paused 2 ms
after a user play). Driver artifacts: pause sent while engine holds Music paused; next track has no queue.
21:45 repro.py before-fix on 3031369: D1 FAIL 3/3, D5 FAIL 2/2, D2 wrong source line 3/3, D6 disproven, D3 not yet
(sweeping with D3b). Fixes committed locally, NOT pushed: 87300aa (seek), 7dc6308 (take-back line), e3fc5c8 (skipped
track's upgrade), 8c3e43d (idle release keeps upgrade). Next: build fix4 (user clicks Allow), repro.py after,
torture.py (fix its pause()/next first), bench.sh, push, PR #128. Dev domain has RendererIdleSeconds=15 (delete after).
22:05 fix4 (8c3e43d) repros all PASS (repro-after.txt; D3 race hit twice, no stale upgrade). Running torture seed 2
(torture-mixed-2.txt, rounds-mixed-2.jsonl, summ.py) then data/fix4/bench.sh; RendererIdleSeconds deleted before bench.
After: push 4 commits, update PR #128, delete temp playlist "NR Torture (temporary)", quit dev, open release.

## 22:30 CHECKPOINT - start a fresh session here
Pushed through 8c3e43d (PR #128 updated, ready, NOT merged). Release 0.21 restored; dev RendererIdleSeconds deleted;
temp playlist deleted. Bench on 8c3e43d clean (data/fix4/). Tools: data/torture/{torture.py,repro.py,rounds-*.jsonl}
(torture.py/repro.py need: defaults write com.dizzysound.Nativerate.dev RendererIdleSeconds -float 15).
OPEN, from rounds-mixed-2.jsonl (engine-mixed-2.log):
 R1 #7/#25/#28 left paused after bursts: "track changed during switch" then a direct "playerInfo: Playing <new>" is
    handled (run loop pump() before the deferredTrackNotice block, ~VirtualDeviceEngine.swift:771) without
    alreadyPausedAt -> switch reads the engine's pause as the listener's. Hypothesis; reproduce first.
 R2 #26 left paused at 96k after 9 rapid `next` (gate hold + switch 99, Music posts Paused for later tracks).
 R3 #27 take-back new track used the previous track's 44.1k line for a 96k stream; no upgrade path in resumeFromIdle.
 Unexamined: #35 position ahead; run-1 #33 (Paused 2 ms after a user play, once); underrun counter jumps in run 1.
