#!/usr/bin/env python3
"""0.20.2 bench signals: 12 s of -40 dBFS sine to the last sample (no padding) at f0 = 1000 + 100 x tag index + rate mod 7 Hz (distinct audio per file: Music drops duplicates on add), the last 1 s at 2 x f0
(marks the tail), so a truncated tail or a wrong-rate start shows in the recorder. usage: make_sig.py outdir"""
import math, os, struct, sys, wave
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
SPEC = ["44100_16_a", "44100_16_b", "44100_16_c", "44100_16_d", "44100_24_a", "48000_24_a", "48000_24_b", "48000_24_c",
        "88200_24_a", "88200_24_b", "96000_24_a", "96000_24_b", "96000_24_c", "96000_24_d", "176400_24_a", "192000_24_a"]
for s in SPEC:
    rate, bits, tag = s.split("_"); rate = int(rate); bits = int(bits); f0 = 1000 + 100 * "abcd".index(tag) + rate % 7
    full = (1 << (bits - 1)) - 1; amp = full * 10 ** (-40 / 20); n = rate * 12; tail = rate
    frames = bytearray()
    for i in range(n):
        v = round(amp * math.sin(2 * math.pi * (f0 if i < n - tail else 2 * f0) * i / rate))
        b = struct.pack("<i", v)[:bits // 8]
        frames += b + b
    with wave.open(os.path.join(out, f"u_{s}.wav"), "wb") as w:
        w.setnchannels(2); w.setsampwidth(bits // 8); w.setframerate(rate); w.writeframes(bytes(frames))
    print(s)
