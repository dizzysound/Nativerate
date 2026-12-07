import time, os
exec(open(os.path.expanduser("~/Work/2026-12-06-nativerate-fixes/data/r2/repro2.py")).read().split("which, tries =")[0])
def st(tag):
    p=probe(); print(f"{tag}: {p['name'][:20]} {p['state']} {p['pos']:.1f}")
music(f'play user playlist "{PL}"'); time.sleep(8); st("playlist +8s")
music("next track"); time.sleep(8); st("1 next +8s")
music("next track"); time.sleep(8); st("2 next +8s")
music(f'play user playlist "{PL}"'); time.sleep(8); st("playlist again +8s")
music("next track"); time.sleep(.4); music("next track"); time.sleep(8); st("2 quick nexts +8s")
music("pause")
