# per-symbol share of cycles and mispredicts from a perf script dump (event, ip, sym+off, dso, period)
import sys, re, collections
C = collections.defaultdict(lambda: [0, 0]); tot = [0, 0]
for l in open(sys.argv[1], errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(.+?)\s+\((\S+)\)\s*$', l)
    if not m: continue
    per, ev, sym, dso = int(m.group(1)), m.group(2), m.group(3), m.group(4)
    k = 0 if 'cycles' in ev else 1 if 'misp' in ev else None
    if k is None: continue
    s = re.sub(r'\+0x[0-9a-f]+$', '', sym)
    C[(s, dso.split('/')[-1])][k] += per; tot[k] += per
print(f'{"symbol":48s} {"dso":16s} {"cycles%":>8s} {"misp%":>7s}')
for (s, d), v in sorted(C.items(), key=lambda kv: -kv[1][0])[:60]:
    print(f'{s[:48]:48s} {d[:16]:16s} {100*v[0]/max(tot[0],1):8.2f} {100*v[1]/max(tot[1],1):7.2f}')
