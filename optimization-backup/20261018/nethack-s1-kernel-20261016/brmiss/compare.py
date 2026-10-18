# branch misses per agent step by source line (innermost monmove.c frame), base vs k4 (-g twins), plus per-phase totals
import re, subprocess, collections, sys
K = '/puffertank/experiments/nethack-s1-kernel-20261016/brmiss'; N = '/puffertank/experiments/nethack-engine-lines-20261014/engines'
def sps(v):
    return float(re.findall(r'sps=([\d.]+)', open(f'{K}/run_{v}.log').read())[-1])
def analyze(v):
    lib = f'{N}/brg_{v}/build/libnethack.so'; src = open(f'{N}/brg_{v}/source/src/monmove.c').read().split('\n')
    nm = {}
    for l in subprocess.run(['nm', lib], capture_output=True, text=True).stdout.splitlines():
        p = l.split()
        if len(p) == 3: nm[p[2]] = int(p[0], 16)
    W = collections.Counter(); T = collections.Counter(); fn = collections.Counter()
    for l in open(f'{K}/br_{v}.script.txt', errors='replace'):
        m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+?)\+0x([0-9a-f]+)', l)
        if not m: continue
        k = 'c' if 'cycles' in m.group(2) else 'm' if 'br_misp' in m.group(2) else None
        if not k: continue
        T[k] += int(m.group(1))
        if k == 'm':
            fn[m.group(3)] += int(m.group(1))
            if m.group(3) in nm: W[nm[m.group(3)] + int(m.group(4), 16)] += int(m.group(1))
    addrs = sorted(W)
    out = subprocess.run(['addr2line', '-e', lib, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
    L = collections.Counter(); cur = None; fr = []
    def flush():
        if cur is None: return
        for f in fr:
            mm = re.search(r'/src/monmove\.c:(\d+)', f)
            if mm: L[int(mm.group(1))] += W[cur]; return
        L[0] += W[cur]
    for line in out:
        if line.startswith('0x'): flush(); cur = int(line, 16); fr = []
        else: fr.append(line)
    flush()
    steps = sps(v) * 45.0
    return {n: c / steps for n, c in L.items()}, src, T['m'] / steps, {f: c / steps for f, c in fn.items()}
res = {v: analyze(v) for v in ('base', 'k4')}
for v in ('base', 'k4'):
    L, src, tot, fn = res[v]
    print(f'== {v}: {tot:.0f} branch misses per step (sampled window); top functions: ' + ', '.join(f'{f} {c:.0f}' for f, c in sorted(fn.items(), key=lambda kv: -kv[1])[:8]))
    for n, c in sorted(L.items(), key=lambda kv: -kv[1])[:30]:
        if n: print(f'   {n:5d} {c:7.1f}  {src[n-1].strip()[:110]}')
