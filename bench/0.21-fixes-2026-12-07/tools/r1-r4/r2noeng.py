import time, os
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
print({t["name"]: t["dur"] for t in TRACKS[:10]})
for k in range(3):
    music(f'play user playlist "{PL}"'); time.sleep(7)
    for w in [.4, .57, 1.25, 1.05, 1.12, .11, 1.08, 1.84]:
        music("next track"); p = probe(); print(f"  after next: {p['name']} {p['state']} {p['pos']:.2f}"); time.sleep(w)
    for s in range(8):
        p = probe(); print(f"   +{2*s}s {p['name']} {p['state']} {p['pos']:.1f}"); time.sleep(2)
music("pause")
