# per-event, per-symbol sample weight from `perf script -F event,ip,sym,dso,period`
import sys, re, collections
tot = collections.defaultdict(lambda: collections.Counter())
for l in open(sys.argv[1], errors='replace'):
    m = re.match(r'\s*(\d+)\s+(\S+):\s+[0-9a-f]+\s+(.+?)\s+\((.*)\)\s*$', l)
    if not m: continue
    per, ev, sym, dso = int(m.group(1)), m.group(2), m.group(3), m.group(4)
    if 'libnethack' not in dso and 'replay_sched' not in dso: sym = sym + ' [' + dso.split('/')[-1] + ']'
    tot[ev][re.sub(r'\.(lto_priv|constprop|isra|part|cold)\.\d+', '', sym)] += per
import json; json.dump({e: dict(c) for e, c in tot.items()}, open(sys.argv[2], 'w'))
for e, c in tot.items():
    T = sum(c.values()); print(f'== {e} total {T:.3e}')
    for s, v in c.most_common(int(sys.argv[3]) if len(sys.argv) > 3 else 18): print(f'   {100 * v / T:5.1f}%  {s[:70]}')
