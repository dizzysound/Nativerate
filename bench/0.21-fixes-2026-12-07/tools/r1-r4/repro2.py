#!/usr/bin/env python3
"""Repros for the left-paused (R1, R2) and take-back wrong-rate (R3) findings. usage: repro2.py R1|R2|R3 [tries]
R3 needs RendererIdleSeconds 15 on the dev app."""
import sys, time, os, random, re
T = os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/torture/torture.py")
exec(compile(open(T).read().replace("\nmain()\n", "\n"), "torture.py", "exec"))
TRACKS = build_playlist()
IX = {t["name"]: i for i, t in enumerate(TRACKS)}
RNG = random.Random(5)

def play(name):
    music(f'play track {IX[name] + 1} of user playlist "{PL}"')

def show(tag, ok, lines):
    p = probe()
    print(f"{tag} {'PASS' if ok else 'FAIL'}: {p['name']} {p['state']} pos {p['pos']:.1f} DAC {dac_rate()}", flush=True)
    if not ok:
        for l in lines:
            if re.search(r"playerInfo|switch \d+|new track|resume|track changed|paused again|stays paused|lossless decoder|own decoder|decoder:", l):
                print("      " + l[:190])

# the bursts of rounds 7, 25 and 28: (track, wait after its play)
BURSTS = [[("Age of Anxiety I", .36), ("u_96000_24_a", .29), ("Kid A", .68)],
          [("Independence Day", .84), ("Lady Nina (2017 Remastered Version)", .94), ("Remember, O Thou Man", 1.68)],
          [("Independence Day", .43), ("Kid A", 1.22), ("u_88200_24_a", .59)]]

def r1(i):
    settle = RNG.choice(["A Story Never Told", "Cure for Pain"])
    play(settle); time.sleep(8)
    log = Log()
    b = BURSTS[i % 3]
    for n, w in b:
        play(n); time.sleep(max(0.05, w + RNG.uniform(-.25, .5)))
    time.sleep(14)
    p = probe(); lines = log.new()
    show(f"R1[{i%3}]", p["state"] == "playing" and p["name"] == b[-1][0] and dac_rate() == TRACKS[IX[b[-1][0]]]["rate"], lines)

def r2(i):
    music(f'play user playlist "{PL}"'); time.sleep(7)
    log = Log()
    for w in [.4, .57, 1.25, 1.05, 1.12, .11, 1.08, 1.84]:
        music("next track"); time.sleep(w)
    time.sleep(14)
    p = probe(); lines = log.new()
    show("R2", p["state"] == "playing", lines)

def r3(i):
    play("u_96000_24_a" if i % 2 else "u_88200_24_a"); time.sleep(6)
    music("pause"); time.sleep(20)
    log = Log()
    play("Lady Nina (2017 Remastered Version)")
    time.sleep([.35, .55, .75, .95][i % 4])
    play("Age of Anxiety I")
    time.sleep(16)
    p = probe(); lines = log.new()
    show("R3", p["state"] == "playing" and dac_rate() == 96000, lines)

which, tries = sys.argv[1], int(sys.argv[2])
music("set shuffle enabled to false")
for i in range(tries):
    {"R1": r1, "R2": r2, "R3": r3}[which](i)
music("pause")
