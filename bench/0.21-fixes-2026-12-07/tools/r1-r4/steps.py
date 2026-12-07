import time, os, sys
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
gap=float(sys.argv[1])
music(f'play user playlist "{PL}"'); time.sleep(8)
for k in range(8):
    music("next track"); t=time.time(); out=[]
    for s in range(int(gap*2)):
        time.sleep(0.5); p=probe(); out.append(f"{p['state'][:2]} {p['pos']:.1f}")
    print(f"next {k+1}: {p['name'][:22]:22} {' | '.join(out)}")
music("pause")
