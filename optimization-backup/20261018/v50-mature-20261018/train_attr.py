# Per-kernel-name GPU time per epoch (top 25) from an nsys sqlite, both trainers side by side.
import sqlite3, sys, collections
def load(path, ep):
    db = sqlite3.connect(path); names = dict(db.execute('select id, value from StringIds'))
    c = collections.Counter(); n = collections.Counter()
    for s, e, k in db.execute('select start, end, shortName from CUPTI_ACTIVITY_KIND_KERNEL'):
        nm = names.get(k, '?')[:40]; c[nm] += (e - s) / 1e6 / ep; n[nm] += 1 / ep
    return c, n
a, an = load(sys.argv[1], float(sys.argv[2])); b, bn = load(sys.argv[3], float(sys.argv[4]))
print(f'total kernel ms/epoch: 5.0+pk {sum(a.values()):.0f} | ours {sum(b.values()):.0f}')
keys = sorted(set(a) | set(b), key=lambda k: -(a[k] + b[k]))[:25]
for k in keys: print(f'  {k:40s} 5.0+pk {a[k]:7.1f} ms ({an[k]:7.0f}/ep)   ours {b[k]:7.1f} ms ({bn[k]:7.0f}/ep)')
