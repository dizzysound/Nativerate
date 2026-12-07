import time, os, random
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
R=random.Random(3)
for gaps in ([.4,.57,1.25,1.05,1.12,.11,1.08],[.4,.57,1.25,1.05,1.12,.11,1.08],[.4,.57,1.25,1.05],[.4,.57,1.25],[.4,.57,1.25,1.05,1.12,.11], [3,3,3,3,3,3,3,3]):
    music(f'play user playlist "{PL}"'); time.sleep(7)
    for w in gaps:
        music("next track"); time.sleep(w)
    out=[]
    for s in range(6):
        p = probe(); out.append(f"{p['name'][:14]}:{p['state']}:{p['pos']:.0f}"); time.sleep(2)
    print(len(gaps), "nexts:", " | ".join(out))
music("pause")
