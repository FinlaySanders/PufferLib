# callgrind file -> per function: self Ir, inclusive Ir (self + calls made), call count, mispredicts; steps normalisation
import re, sys, collections
path, steps = sys.argv[1], float(sys.argv[2])
names = {}; cur = None; callee = None; pending = None
self_c = collections.defaultdict(lambda: [0, 0]); incl_add = collections.defaultdict(lambda: [0, 0]); calls = collections.Counter()
events = []
def fname(s):
    m = re.match(r'\((\d+)\)(?: (.*))?', s)
    if not m: return s
    if m.group(2): names[m.group(1)] = m.group(2)
    return names.get(m.group(1), s)
for line in open(path, errors='replace'):
    line = line.rstrip('\n')
    if line.startswith('events:'): events = line.split()[1:]; ir = events.index('Ir'); bm = [events.index(e) for e in ('Bcm', 'Bim') if e in events]; continue
    if line.startswith('fn='): cur = fname(line[3:]); continue
    if line.startswith('cfn='): callee = fname(line[4:]); continue
    if line.startswith('calls='): pending = int(line[6:].split()[0]); continue
    if not line or not (line[0].isdigit() or line[0] in '+-*'): continue
    parts = line.split()[1:]
    vals = [int(x) for x in parts] + [0] * (len(events) - len(parts))
    c = [vals[ir], sum(vals[i] for i in bm)]
    if pending is not None:
        incl_add[cur][0] += c[0]; incl_add[cur][1] += c[1]; calls[callee] += pending; pending = None
    else:
        self_c[cur][0] += c[0]; self_c[cur][1] += c[1]
tot = sum(v[0] for v in self_c.values()); totm = sum(v[1] for v in self_c.values())
rows = []
for f in set(self_c) | set(incl_add):
    s = self_c[f]; inc = s[0] + incl_add[f][0]
    rows.append((inc, s[0], calls[f], s[1], f))
print(f'TOTAL Ir {tot/steps:.0f}/step  mispredicts {totm/steps:.0f}/step  (steps {steps:.0f})')
print(f"{'incl%':>6} {'self%':>6} {'calls/step':>10} {'Ir/call(incl)':>13} {'mispr/step(self)':>16}  function")
for inc, s, n, m, f in sorted(rows, key=lambda r: -r[1])[:int(sys.argv[3]) if len(sys.argv) > 3 else 70]:
    short = re.sub(r'\.lto_priv\.\d+|\.part\.\d+|\.constprop\.\d+|\'2', '', f.split(':')[-1] if ':' in f else f)[:60]
    print(f'{100*inc/tot:6.1f} {100*s/tot:6.1f} {n/steps:10.2f} {inc/max(n,1):13.0f} {m/steps:16.1f}  {short}')
