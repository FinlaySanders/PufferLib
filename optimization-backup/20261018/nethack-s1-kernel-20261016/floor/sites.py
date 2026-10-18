# per-site draws and sum(1/n) per agent step in the mature window (run m minus run w), with the source line of each site
import sys, collections
K = '/puffertank/experiments/nethack-s1-kernel-20261016/floor'; SRC = '/puffertank/experiments/nethack-engine-lines-20261014/engines/drawsite/source/src'
FILES = ['monmove.c', 'mon.c', 'dogmove.c', 'dog.c', 'muse.c', 'mthrowu.c', 'mhitu.c', 'wizard.c', 'worm.c', 'priest.c', 'steal.c']
def load(p):
    d = {}
    for l in open(p):
        f, ln, c, s = l.split(); d[(int(f), int(ln))] = (int(c), float(s))
    return d
W, M = load(f'{K}/ds_w.txt'), load(f'{K}/ds_m.txt'); steps = 16 * 512
src = {i: open(f'{SRC}/{f}', errors='replace').read().split('\n') for i, f in enumerate(FILES)}
rows = []
for k, (c, s) in M.items():
    cw, sw = W.get(k, (0, 0.0)); dc, ds = (c - cw) / steps, (s - sw) / steps
    if dc > 0: rows.append((ds, dc, k))
rows.sort(reverse=True)
tc = sum(r[1] for r in rows); ts = sum(r[0] for r in rows)
print(f'monster-file draws per agent step {tc:.1f}; sum(1/n) per step {ts:.1f} (an upper bound on the floor: value draws count too)')
for ds, dc, (f, ln) in rows[:int(sys.argv[1]) if len(sys.argv) > 1 else 40]:
    print(f'{ds:6.2f} {dc:6.2f}  {FILES[f]}:{ln:<5d} {src[f][ln - 1].strip()[:110]}')
