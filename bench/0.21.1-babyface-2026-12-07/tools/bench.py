#!/usr/bin/env python3
"""Music driver for the pastor MacBook bench, 2026-12-07. Run on that Mac: bench.py PHASE...
Phases: streams seek local idle burst_local burst_streams std_local cleanup
Every line is wall-clock stamped; a sampler thread records Music's state and the DAC rate each second."""
import datetime, os, random, subprocess, sys, threading, time

RATES = os.path.expanduser("~/Work/2026-12-07-nativerate-pastor-bench/rates")
STREAMS = """54E956695602B3D2 710ED1BDED8D2F2D 056434419D8F744E A89FEDBA400A59C7 937722EC126BB97E
3BAD9B7CB24C1537 735C09728F5445A9 5EBA6AEE69FF88C6 7129CA1961CF4CE9 1B52884E08B543D9 444D49D6678EB566
DD16BFF101459C44 9EAF57490CD25ACB 5200783CC7E34CE4 CB15A92B2165445B""".split()
# 406C2182D41D8D72 (Flowers of Neptune 6) left out: downloaded subscription track with no file; play hangs
# local files: 96k ALAC, 44.1k MP3, 48k MP3, 32k AAC, 22.05k MP3 (no noise or tone files)
LOCAL = """7D2C3F4CD1329BA5 746D4F711DA8BE93 3B8060770FE19130 A8C1A7700F6512BC 1DA889411C9D7DC7 D640817D12E2BA53
A556377CC6AE7D4A 65DCE7D347274320 182F2F709F1CAF36 6235EFA204E00EBA 76EF5C075D0064B2 D6C722BB76FCED72""".split()
PL_LOCAL, PL_STREAMS = "zz-nativerate-bench-local", "zz-nativerate-bench-streams"
lock = threading.Lock()

def say(*a):
    with lock:
        print(datetime.datetime.now().strftime("%H:%M:%S.%f")[:12], *a, flush=True)

def osa(script, quiet=False):
    p = subprocess.run(["osascript", "-e", "with timeout of 40 seconds", "-e", script, "-e", "end timeout"],
                       capture_output=True, text=True)
    if p.returncode and not quiet:
        say("OSA ERROR", p.stderr.strip(), "::", script[:80])
    return p.stdout.strip()

def music(cmd, quiet=False):
    return osa('tell application "Music" to ' + cmd, quiet)

def state():
    return osa('''tell application "Music"
try
set t to current track
return (player state as string) & "|" & (name of t) & "|" & ((round ((player position) * 10)) / 10 as string) & "|" & (sample rate of t as string)
on error
return (player state as string) & "|||"
end try
end tell''', True)

def dac():
    for l in subprocess.run([RATES], capture_output=True, text=True).stdout.splitlines():
        if l.startswith("Babyface"):
            return l.split("now ")[1].split(", rates")[0]
    return "?"

def sampler(stop):
    while not stop.is_set():
        say("S", state(), "| dac", dac())
        stop.wait(1.0)

def track(i):
    return f'(first track of library playlist 1 whose persistent ID is "{i}")'

def playlist(name, ids):
    music(f'delete (every user playlist whose name is "{name}")', True)
    music(f'make new user playlist with properties {{name:"{name}"}}')
    for i in ids:
        music(f'duplicate {track(i)} to user playlist "{name}"')
    say("playlist", name, "has", music(f'count of tracks of user playlist "{name}"'), "of", len(ids))

def streams():
    for i in STREAMS:
        say("PLAY stream", i)
        music("play " + track(i))
        time.sleep(25)
    music("pause")

def seek():
    for i in (STREAMS[6], STREAMS[0]):
        say("PLAY seek-test", i)
        music("play " + track(i))
        time.sleep(15)
        for pos in (60, 120):
            say("SEEK", pos)
            music(f"set player position to {pos}")
            time.sleep(12)
    music("pause")

def local(label=PL_LOCAL):
    """Natural track boundaries: 14 s of each track, then jump to 8 s before its end."""
    playlist(PL_LOCAL, LOCAL)
    say("PLAY playlist")
    music(f'play user playlist "{PL_LOCAL}"')
    for n in range(len(LOCAL)):
        time.sleep(14)
        name = state().split("|")[1:2]
        say("TRACK", n + 1, name, "jump near end")
        music("set player position to ((duration of current track) - 8)")
        t0 = time.time()
        while n + 1 < len(LOCAL) and time.time() - t0 < 25 and state().split("|")[1:2] == name:
            time.sleep(0.5)
    time.sleep(12)
    music("pause")

def idle():
    playlist(PL_LOCAL, LOCAL)
    for first in (STREAMS[2], LOCAL[0]):
        say("PLAY before idle", first)
        music("play " + track(first))
        time.sleep(20)
        music("pause")
        say("PAUSED, idle 80 s at", state())
        time.sleep(80)
        say("RESUME")
        music("play")
        time.sleep(15)
    music("pause")

def bursts(name, ids, rounds):
    random.seed(1207)
    playlist(name, ids)
    for r in range(1, rounds + 1):
        say("ROUND", r, name)
        music(f'play user playlist "{name}"')
        time.sleep(8)
        for _ in range(random.randint(2, 7)):
            say("NEXT")
            music("next track")
            time.sleep(random.choice((0.05, 0.2, 0.5, 1.0, 2.0)))
        time.sleep(15)
        say("RESULT round", r, state(), "| dac", dac())
    music("pause")

def burst_local():
    bursts(PL_LOCAL, LOCAL, 8)

def burst_streams():
    bursts(PL_STREAMS, STREAMS, 8)

def std_local():
    playlist(PL_LOCAL, LOCAL)
    for i in LOCAL:
        say("PLAY local", i)
        music("play " + track(i))
        time.sleep(10)
        say("RESULT", i, state(), "| dac", dac())
    music("pause")

def burst_mixed():
    ids = [x for pair in zip(LOCAL, STREAMS) for x in pair]
    bursts(PL_LOCAL, ids, 16)

def takeback():
    """Underrun repro: DAC released at 48 kHz, then a 96 kHz stream starts."""
    for r in range(1, 6):
        say("ROUND", r, "takeback")
        music("play " + track(LOCAL[2]))  # 48 kHz MP3
        time.sleep(15)
        music("pause")
        time.sleep(70)
        say("START 96k stream")
        music("play " + track(STREAMS[2]))  # Independence Day, 96 kHz
        time.sleep(35)
        music("pause")
        time.sleep(3)

def cleanup():
    music("stop")
    for n in (PL_LOCAL, PL_STREAMS):
        music(f'delete (every user playlist whose name is "{n}")', True)
        say("playlist", n, "left:", music(f'count of (every user playlist whose name is "{n}")'))

stop = threading.Event()
th = threading.Thread(target=sampler, args=(stop,), daemon=True)
th.start()
try:
    for phase in sys.argv[1:]:
        say("=== PHASE", phase)
        globals()[phase]()
        say("=== END", phase)
        time.sleep(3)
finally:
    stop.set()
    th.join(5)
