# Per-line joint table for the fast monster turn: callgrind self + callee instructions per fast move, perf cycles and mispredicts
# (share of the whole step), attributed to the outermost monmove.c frame; lines grouped into named blocks
import collections, re, subprocess, sys
A = '/puffertank/experiments/nethack-headroom-20261015'
SRC = '/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source/src/monmove.c'
LIB = '/puffertank/experiments/nethack-engine-lines-20261014/engines/mt2pgo_g/build/libnethack.so'
NF = 3782548  # m_move_fast calls in the callgrind window
src = open(SRC).read().split('\n')
# callgrind per line
lines = open(f'{A}/mt_cg_monmove.txt', errors='replace').read().split('\n')
sec = False; ln = None; SELF = collections.Counter(); CALL = collections.Counter(); CALLEES = collections.defaultdict(list)
for l in lines:
    if re.match(r'-- (User|Auto)-annotated source:', l): sec = l.rstrip().endswith('src/monmove.c'); ln = None; continue
    if not sec: continue
    m = re.match(r'-- line (\d+) -+', l)
    if m: ln = int(m.group(1)); continue
    if ln is None: continue
    m = re.match(r'\s*([\d,]+|\.)\s+(\(\s*[\d.]+%\))?\s{1,2}(.*)$', l)
    if not m: continue
    txt = m.group(3); v = 0 if m.group(1) == '.' else int(m.group(1).replace(',', ''))
    if txt.startswith('=>'):
        CALL[ln - 1] += v
        mm = re.search(r':(\w+)', txt); CALLEES[ln - 1].append((v, mm.group(1) if mm else txt[3:40]))
        continue
    SELF[ln] += v; ln += 1
# perf per line (outermost monmove.c frame)
nm = {}
for l in subprocess.run(['nm', LIB], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3: nm[p[2]] = int(p[0], 16)
W = {'c': collections.Counter(), 'm': collections.Counter()}; T = collections.Counter()
for l in open(f'{A}/mt_br.script.txt', errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+?)\+0x([0-9a-f]+)', l)
    if not m: continue
    k = 'c' if 'cycles' in m.group(2) else 'm' if 'br_misp' in m.group(2) else None
    if not k: continue
    T[k] += int(m.group(1))
    if m.group(3) in nm: W[k][nm[m.group(3)] + int(m.group(4), 16)] += int(m.group(1))
addrs = sorted(set(W['c']) | set(W['m']))
out = subprocess.run(['addr2line', '-e', LIB, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
mline = {}; cur = None; frames = []
def flush():
    if cur is not None:
        ml = [f for f in frames if '/src/monmove.c:' in f]
        mline[cur] = int(ml[-1].split('monmove.c:')[1].split()[0]) if ml else None
for line in out:
    if line.startswith('0x'): flush(); cur = int(line, 16); frames = []
    else: frames.append(line)
flush()
PC = collections.Counter(); PM = collections.Counter()
for a in addrs:
    n = mline.get(a)
    if n: PC[n] += W['c'][a]; PM[n] += W['m'][a]
lo, hi = int(sys.argv[1]), int(sys.argv[2])
print(f"{'line':>5} {'self/mv':>7} {'call/mv':>7} {'cyc%':>5} {'misp%':>5} | source  [callees]")
for n in range(lo, hi + 1):
    s, c, pc, pm = SELF[n] / NF, CALL[n] / NF, 100 * PC[n] / T['c'], 100 * PM[n] / T['m']
    if s + c >= 1.5 or pc >= 0.15 or pm >= 0.15:
        ce = ', '.join(f'{nm2}' for _, nm2 in sorted(CALLEES[n], reverse=True)[:2])
        print(f'{n:5d} {s:7.1f} {c:7.1f} {pc:5.2f} {pm:5.2f} | {src[n-1].strip()[:78]}' + (f'  [{ce}]' if ce else ''))
