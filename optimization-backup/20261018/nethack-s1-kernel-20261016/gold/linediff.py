# per-line instruction deltas between two gold profiles, lines matched by source text (monmove.c)
import json, sys, collections
K = '/puffertank/experiments/nethack-s1-kernel-20261016/gold'; N = '/puffertank/experiments/nethack-engine-lines-20261014/engines'
def load(t):
    J = json.load(open(f'{K}/{t}/score.json')); src = open(f'{N}/gold_{t}/source/src/monmove.c').read().split('\n'); out = collections.Counter()
    for k, v in J['lines_ins'].items():
        ln, cal = k.split('|'); out[(src[int(ln) - 1].strip()[:110], cal)] += v
    return out
A, B = load(sys.argv[1]), load(sys.argv[2])
rows = sorted(set(A) | set(B), key=lambda k: -abs(B.get(k, 0) - A.get(k, 0)))
for k in rows[:int(sys.argv[3]) if len(sys.argv) > 3 else 30]:
    print(f'{A.get(k, 0):7.1f} -> {B.get(k, 0):7.1f} ({B.get(k, 0) - A.get(k, 0):+6.1f})  {("-> " + k[1]) if k[1] else "":26s} {k[0]}')
