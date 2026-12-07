import re,sys
def run(path):
    out={};order=[];cur=None
    for l in open(path):
        m=re.search(r'playerInfo: Playing (.+)$',l.rstrip())
        if m:
            cur=m.group(1)
            if cur not in out: out[cur]={'v':[], 'dac':None};order.append(cur)
        if cur is None: continue
        m=re.search(r'new track .*: decoder ([\d.]+) Hz',l)
        if m: out[cur]['dac']=int(float(m.group(1)))
        m=re.search(r'lossless decoder at ([\d.]+) Hz after',l)
        if m: out[cur]['dac']=int(float(m.group(1)))
        m=re.search(r'source depth from the samples: (.+?) \(',l)
        if m: out[cur]['v'].append(m.group(1))
    return out,order
new,order=run('engine-streams.log')
old,_=run(sys.argv[1])
for n in order:
    o=old.get(n,{})
    print(f"{n[:45]:45} new {new[n]['dac']} {new[n]['v']}  prior {o.get('dac')} {o.get('v')}")
