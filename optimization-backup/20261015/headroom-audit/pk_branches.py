# packer branch census: per source line of the harness binary (packer header), precise mispredicts and conditional branches,
# plus the binary's share of all mispredicts and cycles
import collections, re, subprocess, sys
A = '/puffertank/experiments/nethack-headroom-20261015'
BIN = sys.argv[2] if len(sys.argv) > 2 else f'{A}/replay_pkcen'
TAG = sys.argv[1] if len(sys.argv) > 1 else 'pk_br'
nm = {}
for l in subprocess.run(['nm', BIN], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3: nm[p[2]] = int(p[0], 16)
W = {k: collections.Counter() for k in ('misp', 'cond', 'cyc')}; T = collections.Counter(); S = {k: collections.Counter() for k in W}
for l in open(f'{A}/{TAG}.script.txt', errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(\S+?)\+0x([0-9a-f]+)\s+\((\S+)\)', l)
    if not m: continue
    per, ev, sym, off, dso = int(m.group(1)), m.group(2), m.group(3), int(m.group(4), 16), m.group(5)
    k = 'misp' if 'br_misp' in ev else 'cond' if 'br_inst' in ev else 'cyc'
    T[k] += per; S[k][(dso.split('/')[-1], sym)] += per
    if dso == BIN and sym in nm: W[k][nm[sym] + off] += per
print('top symbols by mispredicts (share of all mispredicts | of all cycles)')
for (d, s), v in S['misp'].most_common(12): print(f"  {100*v/T['misp']:5.2f}% | {100*S['cyc'][(d,s)]/max(1,T['cyc']):5.2f}%  {d[:14]:14s} {s[:60]}")
addrs = sorted(set(W['misp']) | set(W['cond']) | set(W['cyc']))
out = subprocess.run(['addr2line', '-e', BIN, '-i', '-a'], input='\n'.join(hex(a) for a in addrs) + '\n', capture_output=True, text=True).stdout.splitlines()
loc = {}; cur = None
for line in out:
    if line.startswith('0x'): cur = int(line, 16); loc[cur] = None
    elif loc.get(cur) is None: loc[cur] = line.split(' (')[0]
L = {k: collections.Counter() for k in W}
for a in addrs:
    for k in W: L[k][loc[a]] += W[k][a]
print('\nharness-binary lines by mispredicts (share of ALL mispredicts, rate, share of ALL cycles)')
for key, v in L['misp'].most_common(int(sys.argv[3]) if len(sys.argv) > 3 else 30):
    f, n = key.rsplit(':', 1) if key and ':' in key else (key, '0')
    try: src = open(f).read().split('\n')[int(n) - 1].strip()[:88]
    except Exception: src = ''
    print(f"  {100*v/T['misp']:5.2f}% {v/max(1,L['cond'][key]):6.3f} {100*L['cyc'][key]/max(1,T['cyc']):5.2f}% {f.split('/')[-1]}:{n} | {src}")
