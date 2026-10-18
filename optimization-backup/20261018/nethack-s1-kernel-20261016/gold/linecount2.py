# execution count of every monmove.c line (innermost inlined frame) from a gold callgrind profile: per line, the largest
# per-instruction Ir (an instruction's Ir is its execution count). usage: linecount2.py <tag> <file.c> <regex on source text>...
import re, sys, subprocess, collections
K = '/puffertank/experiments/nethack-s1-kernel-20261016/gold'; N = '/puffertank/experiments/nethack-engine-lines-20261014/engines'
T = sys.argv[1]; pats = [re.compile(p) for p in sys.argv[3:]]
LIB = f'{N}/gold_{T}/build/libnethack.so'; F = sys.argv[2]; src = open(f'{N}/gold_{T}/source/src/{F}').read().split('\n')
cg = open(f'{K}/{T}/cg.out', errors='replace').read().split('\n')
obn = {}; cur_ob = None; last = 0; pend = False; ir = collections.Counter()
def pos(tok, last):
    if tok == '*': return last
    if tok[0] in '+-':
        v = int(tok[1:], 16) if tok[1:].startswith('0x') else int(tok[1:]); return last + v if tok[0] == '+' else last - v
    return int(tok, 16) if tok.startswith('0x') else int(tok)
for l in cg:
    if not l: continue
    m = re.match(r'^(ob|cob)=\((\d+)\)(?: (.*))?$', l)
    if m:
        if m.group(3): obn[m.group(2)] = m.group(3)
        if m.group(1) == 'ob': cur_ob = m.group(2)
        continue
    if l.startswith('calls='): pend = True; continue
    if l[0] in '0123456789+-*':
        p = l.split(); a = pos(p[0], last); last = a
        if pend: pend = False; continue
        if obn.get(cur_ob, '').endswith('libnethack.so') and len(p) >= 3: ir[a] = max(ir[a], int(p[2]))
addrs = sorted(ir)
out = subprocess.run(['addr2line', '-e', LIB, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
fr = {}; cur = None
for line in out:
    if line.startswith('0x'): cur = int(line, 16); fr[cur] = []
    else: fr[cur].append(line)
L = collections.Counter()
for a in addrs:
    for f in fr.get(a, []):
        m = re.search(r'/src/' + re.escape(F) + r':(\d+)', f)
        if m: L[int(m.group(1))] = max(L[int(m.group(1))], ir[a]); break
steps = 64 * 512
for ln in sorted(L):
    txt = src[ln - 1].strip()
    if any(p.search(txt) for p in pats): print(f'{L[ln] / steps:9.3f}/step  {ln:5d}  {txt[:110]}')
