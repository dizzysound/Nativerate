#!/usr/bin/env python3
"""Standard mode with Apple Music streams: play each, read the DAC rate. The Nativerate dev app must be running."""
import os, re, subprocess, time

HOME = os.path.expanduser("~")
FORMATS = HOME + "/Work/2026-12-06-nativerate-0.20.2-bench/formats"
IDS = [l.strip() for l in open(HOME + "/Work/2026-12-06-nativerate-fixbench/tools/stream-ids.txt") if l.strip()]


def osa(script):
    return subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=30).stdout.strip()


# (index in stream-ids.txt, expected rate)
for index, want in [(6, 44100), (0, 96000), (7, 44100), (3, 96000)]:
    osa(f'tell application "Music" to play (first track of library playlist 1 whose persistent ID is "{IDS[index]}")')
    print(time.strftime("%H:%M:%S"), "play", index, flush=True)
    time.sleep(16)
    name = osa('tell application "Music" to get name of current track')
    out = subprocess.run([FORMATS, "MT 48"], capture_output=True, text=True).stdout
    print(f"{name}: want {want} got {re.search(r'current: ([0-9]+)', out).group(1)}", flush=True)
osa('tell application "Music" to pause')
