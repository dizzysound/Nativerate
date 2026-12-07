import time, os
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
def st(tag):
    p=probe(); print(f"{tag}: {p['name'][:20]:20} {p['state']} {p['pos']:.1f}")
def trk(n): return f'play track {IX[n]+1} of user playlist "{PL}"'
play("Independence Day"); time.sleep(8); st("direct play Independence Day")
for src in ["u_44100_16_a","Trade Winds","Age of Anxiety I"]:
    music(f'play user playlist "{PL}"'); time.sleep(3)
    for k in range(IX[src]): music("next track"); time.sleep(3)
    st(f" at {src}")
    music("next track"); time.sleep(8); st(f"next after {src}")
music("pause")
