# Information floor for the movement window's draw-dependent branches, from kt16.bin (every 8th fast move, 16 mature games).
# Each draw in the selection is rn2(n) followed by a branch on (result == 0): reservoir pick (!rn2(k)) or track rejection
# (rn2(4*(cnt-j)) != 0). A fresh uniform draw makes that branch's outcome independent of all history, so no predictor beats
# min(p, 1 - p) = 1/n misses per evaluation (n >= 2). Sum per decision = the floor for these branches.
import numpy as np, sys
K = '/puffertank/experiments/nethack-s1-kernel-20261016'
dt = np.dtype([('pos', 'u1', 8), ('appr', 'i1'), ('plain', 'i1'), ('cnt', 'i1'), ('chi', 'i1'), ('nix', 'u1'), ('niy', 'u1'),
               ('mmoved', 'u1'), ('ndraws', 'u1'), ('kflags', '<u2'), ('wc', 'u1'), ('serial', 'u1'), ('col', '<u4', 12),
               ('ospecial', '<u4'), ('ogas', '<u4'), ('rmf', 'u1', 9), ('mtrack', 'u1', 8), ('pad', 'u1', 3),
               ('drawn', '<u2', 16), ('drawr', '<u2', 16)])
assert dt.itemsize == 160
R = np.fromfile(f'{K}/kt16.bin', dtype=dt)
nd = R['ndraws'].astype(int); n = R['drawn'].astype(float); used = np.arange(16)[None, :] < nd[:, None]
inv = np.where(used & (n >= 2), 1.0 / np.maximum(n, 1), 0.0)
floor = inv.sum(1)
fast_per_step = float(sys.argv[1]) if len(sys.argv) > 1 else 115.4
print(f'records {len(R)}, draws per fast move {nd.mean():.3f}, of which n>=2 {(used & (n >= 2)).sum() / len(R):.3f}')
print(f'floor per fast move {floor.mean():.4f} -> per agent step {floor.mean() * fast_per_step:.1f} (at {fast_per_step} fast moves/step)')
for a in (-1, 0, 1):
    s = R['appr'] == a
    print(f'  appr {a:+d}: {s.mean() * 100:5.1f}% of fast moves, floor {floor[s].mean():.4f} per fast move, draws {nd[s].mean():.2f}')
