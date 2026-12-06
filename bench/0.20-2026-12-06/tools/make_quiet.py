#!/usr/bin/env python3
"""Quiet FORMAT_ONLY signals: 0.5 s silence | 9 s -50 dBFS 1 kHz sine | 0.5 s silence."""
import math, os, sys
import wavio
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
for bits in (16, 24):
    for rate in (44100, 48000, 88200, 96000, 176400, 192000):
        full = (1 << (bits - 1)) - 1
        amp = full * 10 ** (-50 / 20)
        sil = [(0, 0)] * (rate // 2)
        tone = [(round(amp * math.sin(2 * math.pi * 1000 * i / rate)),) * 2 for i in range(rate * 9)]
        wavio.write(os.path.join(out, f"ref_{rate}_{bits}.wav"), rate, bits, sil + tone + sil)
