#!/usr/bin/env python3
"""Continuous-to-the-end files: 6 s -40 dBFS 1 kHz sine, last 0.6 s at 2 kHz, no silence padding."""
import math, os, sys
import wavio
out = sys.argv[1]; os.makedirs(out, exist_ok=True)
for rate, bits in ((44100, 16), (96000, 24), (48000, 24)):
    full = (1 << (bits - 1)) - 1; amp = full * 10 ** (-40 / 20); n = rate * 6; tail = int(rate * 0.6)
    fr = [(round(amp * math.sin(2 * math.pi * (1000 if i < n - tail else 2000) * i / rate)),) * 2 for i in range(n)]
    wavio.write(os.path.join(out, f"tail_{rate}_{bits}.wav"), rate, bits, fr)
