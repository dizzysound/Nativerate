import sys, array
def gaps(path, ch, minrun=16):
    a = array.array('f'); a.frombytes(open(path,'rb').read()); L = a[0::ch]
    hits=[]; zr=0
    for i in range(1,len(L)):
        if L[i]==0.0: zr+=1; continue
        if zr>=minrun:
            s=i-zr; b=max(abs(x) for x in L[max(0,s-2000):s]) if s>0 else 0; af=max(abs(x) for x in L[i:i+2000])
            if b>1e-3 and af>1e-3: hits.append((s,zr))
        zr=0
    return len(L), hits
for p, ch in ((sys.argv[1]+'.in.f32', 2), (sys.argv[1]+'.out.f32', 2)):
    n, h = gaps(p, ch); print(p.split('/')[-1], 'frames', n, 'mid-tone zero runs >=16:', h)
