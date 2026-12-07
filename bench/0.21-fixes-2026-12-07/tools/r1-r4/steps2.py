import time, os
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
music('play user playlist "NR R2 (temporary)"'); time.sleep(6)
p=probe(); print("start", p['name'], p['state'])
for k in range(6):
    music("next track"); time.sleep(6); p=probe(); print(f"next {k+1}: {p['name'][:28]:28} {p['state']} {p['pos']:.1f}")
music("pause")
