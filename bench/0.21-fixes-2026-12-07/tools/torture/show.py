import json,re,sys
skip=r"clock:|lip sync|virtual device latency|other apps|DAC MT 48|hog |DAC format|B: DAC|start B|DAC ready|volume:|B writes|format listeners|clock lock|Integer Mode|virtual device ->|mixable|DAC probe|scalar reset|decoder log stream|source depth: Music"
want=[int(x) for x in sys.argv[2:]]
for l in open(sys.argv[1]):
    d=json.loads(l)
    if d["n"] not in want: continue
    print(f'== #{d["n"]} {d["kind"]} want={d["want"]} got={d["probe"]["name"]}/{d["probe"]["state"]}/{d["probe"]["pos"]:.1f} dac={d["dac"]}')
    for o in d["ops"]: print("  OP",o)
    prev=None
    for x in d["log"]:
        if re.search(skip,x) or re.search(r"\] \d+ Hz fill",x): continue
        k=x.split("] ",1)[-1]
        if k!=prev: print("    ",x[:210])
        prev=k
