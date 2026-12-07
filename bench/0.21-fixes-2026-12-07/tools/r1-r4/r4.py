"""R4: a 48k stream after a 44.1k one; its own line can come after the 3 s window and it stays at 44.1k."""
import time, os, sys, re
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
def byid(n): music(f'play (first track of library playlist 1 whose persistent ID is "{TRACKS[IX[n]]["pid"]}")')
for i in range(int(sys.argv[1])):
    byid(["Down In It","Cure for Pain","Retrieval"][i%3]); time.sleep(12)
    log = Log()
    byid("A Story Never Told"); time.sleep(12)
    lines = log.new(); r = dac_rate()
    t = lambda l: float(re.match(r"\[\s*([\d.]+)\]", l).group(1))
    p = next((t(l) for l in lines if "playerInfo: Playing A Story" in l), None)
    d = next((t(l) for l in lines if p and t(l) > p and "decoder: 48000.0 Hz (lossless)" in l), None)
    print(f"R4 {'PASS' if r == 48000 else 'FAIL'}: DAC {r}, 48k line {('%.3f s after Playing' % (d-p)) if d else 'none'}", flush=True)
music("pause")
