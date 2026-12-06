import sys, struct, array
a = array.array('f'); a.frombytes(open(sys.argv[1],'rb').read())
ch = int(sys.argv[2]) if len(sys.argv) > 2 else 2
L = a[0::ch]
W = 441
runs = []  # (label, nwin)
def lab(blk):
    pk = max(abs(x) for x in blk)
    if pk < 1e-4: return 'sil'
    zc = sum(1 for i in range(1, len(blk)) if (blk[i-1] < 0) != (blk[i] < 0))
    return f'zc{zc}'
for i in range(0, len(L) - W, W):
    l = lab(L[i:i+W])
    if runs and runs[-1][0] == l: runs[-1][1] += 1
    else: runs.append([l, 1])
# merge tiny runs for readability
t = 0
for l, n in runs:
    if n >= 2 or l == 'sil': print(f"win {t:6d}..{t+n:6d} ({n*W} frames) {l}")
    t += n
