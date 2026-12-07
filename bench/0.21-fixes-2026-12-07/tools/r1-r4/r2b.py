"""Rapid `next` on a playlist without the u_44100_16_a -> Independence Day step (Music pauses there by itself)."""
import time, os, sys, random
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
PL2 = "NR R2 (temporary)"
names = [t for t in TRACKS if t["pid"]]
lines = ['tell application "Music"', f'if exists user playlist "{PL2}" then delete user playlist "{PL2}"',
         f'set p to make new user playlist with properties {{name:"{PL2}"}}']
lines += [f'duplicate track {IX[t["name"]]+1} of user playlist "{PL}" to p' for t in names]
lines += ["end tell"]
print(osa("\n".join(lines), 90))
R = random.Random(11); bad = 0
for k in range(int(sys.argv[1])):
    music(f'play user playlist "{PL2}"'); time.sleep(7)
    log = Log()
    gaps = [round(R.uniform(.1, 1.8), 2) for _ in range(8)]
    for w in gaps: music("next track"); time.sleep(w)
    time.sleep(14)
    p = probe(); r = dac_rate(); want = TRACKS[IX[p["name"]]]["rate"]
    print(f"R2s {k}: {p['name'][:22]:22} {p['state']} pos {p['pos']:.1f} DAC {r} want {want} gaps {gaps}", flush=True)
music("pause")
