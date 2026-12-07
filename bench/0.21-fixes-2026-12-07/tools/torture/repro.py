#!/usr/bin/env python3
"""Deterministic repros of the torture findings; each prints PASS or FAIL. usage: repro.py D1|D2|D3|D5 [tries]
Needs the playlist torture.py builds and RendererIdleSeconds 15 on the dev app."""
import sys, time, importlib.util, os

here = os.path.dirname(os.path.abspath(__file__))
src = open(here + "/torture.py").read().replace("\nmain()\n", "\n")
exec(compile(src, "torture.py", "exec"))

TRACKS = build_playlist()
IX = {t["name"]: i for i, t in enumerate(TRACKS)}


def play(name):
    music(f'play track {IX[name] + 1} of user playlist "{PL}"')


def report(tag, ok, log, extra=""):
    p = probe()
    print(f"{tag} {'PASS' if ok(p, log) else 'FAIL'}: {p['name']} {p['state']} pos {p['pos']:.1f} DAC {dac_rate()} {extra}", flush=True)
    for l in log:
        if re.search(r"switch \d+|source |new track|resume:|stepping|stays paused|rewound|lossless decoder|own decoder", l) and "Music's settings" not in l:
            print("      " + l[:190])


def settle_on(name, secs=12):
    play(name)
    time.sleep(secs)


def d1():
    """A stream whose rate Music gets wrong, paused right after its start, resumed after the idle release."""
    settle_on("u_44100_16_a", 8)
    log = Log()
    play("One Slip (Remix 2019)")          # 48 kHz stream; Music says 44100, so no hold at a 44.1 kHz DAC
    for _ in range(40):                    # pause as soon as it is audibly playing
        p = probe()
        if p["name"].startswith("One Slip") and p["state"] == "playing":
            break
        time.sleep(0.02)
    music("pause")
    time.sleep(22)
    music("play")
    time.sleep(12)
    lines = log.new()
    report("D1", lambda p, l: dac_rate() == 48000 and not any("lossy (" in x for x in l), lines)


def d2():
    """Idle, then a 16-bit WAV while the last decoder lines are a 48 kHz stream's."""
    settle_on("One Slip (Remix 2019)", 8)
    music("pause")
    time.sleep(20)
    log = Log()
    play("Flowers of Neptune 6")           # taken back, then at once superseded by the file
    time.sleep(0.4)
    play("u_44100_16_a")
    time.sleep(7)
    lines = log.new()
    report("D2", lambda p, l: not any(re.search(r"source marked lossy|resume: new track u_44100_16_a: source (48000|96000)", x) for x in l if "u_44100_16_a" in x), lines)


def d3():
    """Skip away from a stream while its first switch runs, with its lossless line already in."""
    settle_on("A Story Never Told", 10)    # 48 kHz
    log = Log()
    play("Age of Anxiety I")               # 96 kHz stream Music reports as 44100: switch, then upgrade
    time.sleep(0.45)
    play("Down In It")                     # 44.1 kHz
    time.sleep(20)
    lines = log.new()
    report("D3", lambda p, l: p["state"] == "playing" and p["name"] == "Down In It" and dac_rate() == 44100, lines)


def d5():
    """Seek right after starting a track at another rate."""
    settle_on("A Story Never Told", 10)
    log = Log()
    play("Retrieval")
    time.sleep(1.0)
    music("set player position to 90")
    time.sleep(10)
    lines = log.new()
    report("D5", lambda p, l: p["pos"] > 85, lines)


def d6():
    """A stream whose rate Music gets wrong, first played while the DAC is released."""
    settle_on("u_44100_16_a", 8)
    music("pause")
    time.sleep(20)
    log = Log()
    play("One Slip (Remix 2019)")
    time.sleep(18)
    lines = log.new()
    report("D6", lambda p, l: dac_rate() == 48000 and not any("lossy (" in x for x in l), lines)


def d3b():
    """#35's sequence: skip to Age while another switch runs, then away again during Age's short restart switch."""
    global ATTEMPT
    ATTEMPT += 1
    t1 = [2.9, 3.1, 3.3, 3.5, 3.7][ATTEMPT % 5]
    t2 = [0.45, 0.65, 0.85][ATTEMPT % 3]
    settle_on("A Story Never Told", 9)
    log = Log()
    play("Cure for Pain")
    time.sleep(t1)
    play("Age of Anxiety I")
    time.sleep(t2)
    play("Down In It")
    time.sleep(16)
    lines = log.new()
    ok = lambda p, l: p["state"] == "playing" and p["name"] == "Down In It" and dac_rate() == 44100
    p = probe()
    good = ok(p, lines)
    hit = any("lossless upgrade" in x or "stays paused" in x for x in lines)
    if not good or hit:
        report(f"D3b t1={t1} t2={t2}", ok, lines)
    else:
        print(f"D3b t1={t1} t2={t2} PASS (window not hit)", flush=True)


ATTEMPT = 0
which, tries = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 3
music("set shuffle enabled to false")
for _ in range(tries):
    {"D1": d1, "D2": d2, "D3": d3, "D5": d5, "D6": d6, "D3b": d3b}[which]()
music("pause")
