import json,re,sys
for l in open(sys.argv[1]):
    d=json.loads(l)
    flags=[f for f in d["flags"] if not (f.startswith("LOG") and re.search(r"not latched|not steady",f) )]
    if flags:
        print(f'#{d["n"]} {d["kind"]} want={d["want"]} got={d["probe"]["name"]}/{d["probe"]["state"]}/{d["probe"]["pos"]:.1f} dac={d["dac"]}')
        for f in flags: print("     ",f[:230])
