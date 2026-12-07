#!/usr/bin/env python3
"""Randomized torture of Nativerate through Music. After each round: pause intent, current track, DAC rate,
position, playback advancing, and the engine log's new lines are checked. usage: torture.py SEED MINUTES [profile]
"""
import json, os, random, re, subprocess, sys, time, datetime

HOME = os.path.expanduser("~")
OUT = HOME + "/Work/2026-12-06-nativerate-fixes/data/torture"
FORMATS = HOME + "/Work/2026-12-06-nativerate-0.20.2-bench/formats"
SIG = HOME + "/Work/2026-12-06-nativerate-0.20.2-bench/sig2"
LOG = HOME + "/Library/Logs/Nativerate-ExclusiveMode.log"
PL = "NR Torture (temporary)"
IDS = [l.strip() for l in open(HOME + "/Work/2026-12-06-nativerate-fixbench/tools/stream-ids.txt") if l.strip()]
# (name, rate, depth, duration) in stream-ids order; rate and depth from the clean bench of 3031369
STREAMS = [("Age of Anxiety I", 96000, 24, 327), ("Trade Winds", 44100, 24, 160), ("Independence Day", 96000, 24, 192),
           ("Flowers of Neptune 6", 96000, 24, 270), ("Retrieval", 44100, 16, 407), ("Lady Nina (2017 Remastered Version)", 44100, 16, 350),
           ("Cure for Pain", 44100, 16, 194), ("Down In It", 44100, 16, 226), ("A Story Never Told", 48000, 24, 431),
           ("Father, Son (Daniel Lanois & Richard Chappell Mix)", 48000, 24, 278), ("One Slip (Remix 2019)", 48000, 24, 310),
           ("Kid A", 44100, 16, 284), ("Sweetwater Stride", 44100, 24, 41), ("PERSONAL SHOPPER (Nile Rodgers Remix)", 44100, 16, 370),
           ("The Revealing Science of God, Pt. 3 (Remix)", 44100, 16, 197), ("Remember, O Thou Man", 44100, 16, 245)]
FILES = ["u_44100_16_a", "u_96000_24_a", "u_48000_24_a", "u_192000_24_a", "u_88200_24_a", "u_176400_24_a", "u_44100_24_a"]


def osa(script, timeout=25):
    try:
        r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return "ERR timeout"
    return r.stdout.strip() if r.returncode == 0 else "ERR " + r.stderr.strip()


def music(cmd):
    return osa('tell application "Music" to ' + cmd)


def now():
    return datetime.datetime.now().strftime("%H:%M:%S.%f")[:12]


def build_playlist():
    """Streams in stream-ids order with a local file after every second one, so natural advances cross rates."""
    tracks, files = [], list(FILES)
    for i, (n, r, d, dur) in enumerate(STREAMS):
        tracks.append(dict(name=n, rate=r, depth=d, dur=dur, pid=IDS[i]))
        if i % 2 == 1 and files:
            f = files.pop(0)
            _, rate, bits, _ = f.split("_")
            tracks.append(dict(name=f, rate=int(rate), depth=int(bits), dur=None, pid=None))
    lines = ['tell application "Music"',
             f'if exists user playlist "{PL}" then delete user playlist "{PL}"',
             f'set p to make new user playlist with properties {{name:"{PL}"}}']
    for t in tracks:
        who = f'persistent ID is "{t["pid"]}"' if t["pid"] else f'name is "{t["name"]}"'
        lines.append(f"duplicate (first track of library playlist 1 whose {who}) to p")
    lines.append('set out to ""')
    lines.append('repeat with t in tracks of p')
    lines.append('set out to out & (name of t) & "|" & (duration of t as string) & linefeed')
    lines.append('end repeat')
    lines.append("return out")
    lines.append("end tell")
    out = osa("\n".join(lines), timeout=90)
    got = [l.split("|") for l in out.splitlines() if l]
    assert [g[0] for g in got] == [t["name"] for t in tracks], out
    for t, g in zip(tracks, got):
        t["dur"] = float(g[1])
    return tracks


class Log:
    def __init__(self):
        st = os.stat(LOG)
        self.ino, self.pos = st.st_ino, st.st_size

    def new(self):
        out = ""
        st = os.stat(LOG)
        if st.st_ino != self.ino:
            old = LOG.replace(".log", ".1.log")
            if os.path.exists(old) and os.stat(old).st_ino == self.ino:
                with open(old, errors="replace") as f:
                    f.seek(self.pos)
                    out += f.read()
            self.ino, self.pos = st.st_ino, 0
        with open(LOG, errors="replace") as f:
            f.seek(self.pos)
            out += f.read()
            self.pos = f.tell()
        return [l for l in out.splitlines() if "other apps meter" not in l and "music only:" not in l]


def dac_rate():
    out = subprocess.run([FORMATS, "MT 48"], capture_output=True, text=True).stdout.split()
    for i, w in enumerate(out):
        if w == "current:":
            return int(float(out[i + 1]))
    return None


def probe():
    r = osa('''tell application "Music"
try
return (player state as string) & "|" & (name of current track) & "|" & (player position as string)
on error
return (player state as string) & "||0"
end try
end tell''')
    p = r.split("|")
    if len(p) != 3:
        return dict(state="ERR", name=r, pos=0.0)
    return dict(state=p[0], name=p[1], pos=float(p[2].replace(",", ".") or 0))


class Torture:
    def __init__(self, seed, tracks, rec):
        self.r, self.tracks, self.rec = random.Random(seed), tracks, rec
        self.ops, self.idx, self.paused, self.queue = [], 0, False, False
        self.anchor_pos, self.anchor_t = 0.0, time.time()

    def op(self, what, cmd=None):
        res = music(cmd) if cmd else ""
        self.ops.append(f"{now()} {what}" + (f" -> {res}" if res.startswith("ERR") else ""))

    def expected_pos(self):
        return self.anchor_pos if self.paused else self.anchor_pos + time.time() - self.anchor_t

    def sleep(self, a, b):
        s = self.r.uniform(a, b)
        self.ops.append(f"{now()} wait {s:.2f}")
        time.sleep(s)

    # --- primitives
    def play(self, i=None):
        i = self.r.randrange(len(self.tracks)) if i is None else i
        self.idx, self.paused, self.anchor_pos, self.anchor_t = i, False, 0.0, time.time()
        self.queue = False  # "play track N" gives Music no queue: no next, no natural advance
        self.op(f"play #{i} {self.tracks[i]['name']} ({self.tracks[i]['rate']})", f'play track {i + 1} of user playlist "{PL}"')

    def pause(self):
        # as a listener can: only a Music that is audibly playing shows a pause button (a pause sent while the
        # engine holds Music paused changes nothing and posts no notice)
        p = probe()
        for _ in range(40):
            time.sleep(0.15)
            q = probe()
            if p["state"] == q["state"] == "playing" and q["pos"] > p["pos"]:
                p = q
                break
            p = q
        self.anchor_pos, self.paused = p["pos"], True
        self.op(f"pause at {p['pos']:.2f} (state was {p['state']})", "pause")

    def resume(self):
        self.paused, self.anchor_t = False, time.time()
        self.op("play (resume)", "play")

    def seek(self, to=None):
        t = self.tracks[self.idx]
        to = self.r.uniform(0, max(1, t["dur"] - 45)) if to is None else to
        self.anchor_pos, self.anchor_t = to, time.time()
        self.op(f"seek {to:.1f}", f"set player position to {to:.2f}")

    def play_list(self):
        self.idx, self.paused, self.anchor_pos, self.anchor_t, self.queue = 0, False, 0.0, time.time(), True
        self.op(f"play playlist -> {self.tracks[0]['name']}", f'play user playlist "{PL}"')
        self.sleep(5, 8)
        for _ in range(self.r.randrange(0, 12)):
            self.next()
            self.sleep(0.3, 1.5)

    def next(self):
        if self.idx + 1 >= len(self.tracks):
            return self.play(0)
        self.idx += 1
        self.paused, self.anchor_pos, self.anchor_t = False, 0.0, time.time()
        self.op(f"next -> {self.tracks[self.idx]['name']}", "next track")

    def previous(self):
        if self.idx == 0:
            return self.play()
        self.idx -= 1
        self.paused, self.anchor_pos, self.anchor_t = False, 0.0, time.time()
        # "back track" restarts the track when past its start; "previous track" always goes back
        self.op(f"previous -> {self.tracks[self.idx]['name']}", "previous track")

    # --- rounds
    def r_play(self):
        self.play()

    def r_burst(self):
        for _ in range(self.r.randint(2, 6)):
            self.play()
            self.sleep(0.05, 1.8)

    def r_skips(self):
        if self.paused or not self.queue:
            self.play_list()
        for _ in range(self.r.randint(2, 5)):
            self.next() if self.r.random() < 0.7 else self.previous()
            self.sleep(0.1, 2.5)

    def r_seek_during_start(self):
        self.play()
        self.sleep(0.1, 6)
        self.seek()

    def r_seek_storm(self):
        if self.paused:
            self.resume()
        for _ in range(self.r.randint(2, 6)):
            self.seek()
            self.sleep(0.1, 2)

    def r_pause_during_start(self):
        self.play()
        self.sleep(0.05, 4.5)
        self.pause()

    def r_toggle_during_start(self):
        self.play()
        self.sleep(0.05, 3)
        self.pause()
        self.sleep(0.05, 1.5)
        self.resume()

    def r_toggle_storm(self):
        if self.paused:
            self.resume()
        for _ in range(self.r.randint(2, 5)):
            self.pause()
            self.sleep(0.05, 0.8)
            self.resume()
            self.sleep(0.05, 0.8)

    def r_idle_resume(self):
        if self.paused:
            self.resume()
            self.sleep(3, 6)
        self.pause()
        self.sleep(self.idle + 3, self.idle + 8)
        self.resume()

    def r_idle_then_play(self):
        self.pause()
        self.sleep(self.idle - 1, self.idle + 5)  # also right around the release itself
        self.play()

    def r_boundary(self):
        """Seek near the end and let Music advance on its own, sometimes with a poke at the boundary."""
        if self.paused or not self.queue or self.idx + 1 >= len(self.tracks):
            self.play_list()
        self.sleep(8, 10)
        t = self.tracks[self.idx]
        tail = self.r.uniform(9, 16)
        self.seek(t["dur"] - tail)
        poke = self.r.choice([None, None, "pause", "next"])
        if poke:
            self.sleep(tail - 1.5, tail + 1)
            if poke == "pause":
                self.pause()
                self.sleep(0.2, 2)
                self.resume()
            else:
                self.play()
            self.poked = True
        else:
            time.sleep(tail + 2)
            self.idx += 1
            self.anchor_pos, self.anchor_t = 2.0, time.time()
            self.ops.append(f"{now()} natural advance expected -> {self.tracks[self.idx]['name']}")
            self.poked = False


PROFILES = {
    "mixed": dict(r_play=3, r_burst=3, r_skips=3, r_seek_during_start=3, r_seek_storm=2, r_pause_during_start=3,
                  r_toggle_during_start=3, r_toggle_storm=2, r_idle_resume=2, r_idle_then_play=2, r_boundary=3),
    "idle": dict(r_idle_resume=3, r_idle_then_play=3, r_play=1),
    "boundary": dict(r_boundary=1),
    "intent": dict(r_pause_during_start=3, r_toggle_during_start=3, r_toggle_storm=2),
}


def check(T, p, lines, p2, dac):
    flags = []
    t = T.tracks[T.idx]
    if t["pid"] is None and not T.paused and T.expected_pos() > t["dur"] - 1 and (p["state"] == "stopped" or p["name"] != t["name"]):
        return [f"LOG {l[:260]}" for l in lines if re.search(r"NOT confirmed|latched 4 s|\bfailed\b|NOT ready|NOT reached", l)]
    want_state = "paused" if T.paused else "playing"
    if p["state"] != want_state:
        flags.append(f"INTENT state {p['state']}, want {want_state}")
    if p["name"] != t["name"]:
        flags.append(f"TRACK '{p['name']}', want '{t['name']}'")
    elif not T.paused:
        if dac != t["rate"]:
            flags.append(f"RATE DAC {dac}, want {t['rate']}")
        exp = T.expected_pos()
        if p["pos"] > exp + 2:
            flags.append(f"POS ahead: {p['pos']:.1f}, expected <= {exp:.1f}")
        if p["pos"] < exp - 12:
            flags.append(f"POS behind: {p['pos']:.1f}, expected about {exp:.1f}")
        if p2["name"] == p["name"] and p2["pos"] - p["pos"] < 0.8:
            flags.append(f"STALL pos {p['pos']:.2f} -> {p2['pos']:.2f} in 2 s")
    # the verdicts logged after the final track's last new Playing
    last = 0
    for i, l in enumerate(lines):
        if re.search(r"new track " + re.escape(t["name"]) + r"[ :(]", l):
            last = i
    if p["name"] == t["name"]:
        for l in lines[last:]:
            m = re.search(r"source depth from the samples: (neither|\d+) ", l)
            if m and (m.group(1) == "neither" or int(m.group(1)) != t["depth"] or "rounded in the playback path" in l):
                flags.append("VERDICT " + l[:260])
    for l in lines:
        if re.search(r"NOT confirmed|latched 4 s|\bfailed\b|timed out|not responding|stalled|gave up|NOT ready|NOT reached", l):
            flags.append("LOG " + l[:260])
    return flags


def main():
    seed, minutes = int(sys.argv[1]), float(sys.argv[2])
    profile = sys.argv[3] if len(sys.argv) > 3 else "mixed"
    idle = float(subprocess.run(["defaults", "read", "com.dizzysound.Nativerate.dev", "RendererIdleSeconds"],
                                capture_output=True, text=True).stdout.strip() or 60)
    tracks = build_playlist()
    print("shuffle", music("get shuffle enabled"), "repeat", music("get song repeat"), flush=True)
    music("set shuffle enabled to false")
    music("set song repeat to off")
    rec = open(f"{OUT}/rounds-{profile}-{seed}.jsonl", "w")
    T = Torture(seed, tracks, rec)
    T.idle = idle
    log = Log()
    weights = PROFILES[profile]
    names, w = list(weights), list(weights.values())
    end, n = time.time() + minutes * 60, 0
    T.play()
    while time.time() < end:
        n += 1
        T.ops, T.poked = [], False
        kind = T.r.choices(names, w)[0]
        getattr(T, kind)()
        if kind == "r_boundary" and T.poked:
            # a poke at the boundary: which track plays then is timing's choice, so take Music's word
            time.sleep(15)
            cur = probe()["name"]
            hit = [i for i, t in enumerate(tracks) if t["name"] == cur]
            if hit and T.ops and "play #" not in " ".join(T.ops):
                T.idx = hit[0]
                T.anchor_pos, T.anchor_t = probe()["pos"], time.time()
        settle = 18
        time.sleep(min(settle, 3) if T.paused else settle)
        if T.paused:
            time.sleep(4)
        p = probe()
        dac = dac_rate()
        time.sleep(2)
        p2 = probe()
        lines = log.new()
        flags = check(T, p, lines, p2, dac)
        rec.write(json.dumps(dict(n=n, kind=kind, ops=T.ops, probe=p, probe2=p2, dac=dac, want=tracks[T.idx]["name"],
                                  paused=T.paused, flags=flags, log=lines)) + "\n")
        rec.flush()
        print(f"{now()} round {n} {kind}: {'ok' if not flags else flags}", flush=True)
        # resynchronize after a failure so one defect isn't counted in every later round
        if any(f.startswith(("INTENT", "TRACK", "STALL")) for f in flags):
            T.play()
        elif not T.paused:
            T.anchor_pos, T.anchor_t = p2["pos"], time.time()
    music("pause")
    print(f"TORTURE DONE: {n} rounds")


main()
