"""Revert v2.3b (window table decode + fixed-width selection): -4.5% plain, 2/2 reps (11K extra instructions/step > mispredicts saved)."""
from pathlib import Path
p = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source/src/monmove.c'); t = p.read_text()
a = t.index('/* v2.3b: decode of a 9-bit neighbourhood mask'); b = t.index('#ifndef SQSRCHRADIUS\n', a); t = t[:a] + t[b:]
a = t.index('#ifdef NH_MT2_TRACE\n        cnt = 0;\n        while (cand) {\n'); m = t.index('        for (chi = cnt; chi < 9; chi++) { poss[chi].x = omx; poss[chi].y = omy; cbit[chi] = 4; }\n#else\n', a)
e = t.index('#endif\n', t.index('/* v2.3b: table decode, fixed width */', m)) + len('#endif\n')
t = t[:a] + t[a + len('#ifdef NH_MT2_TRACE\n'):m] + t[e:]
old = '        for (chi = cnt; chi < 9; chi++) { poss[chi].x = omx; poss[chi].y = omy; cbit[chi] = 4; } /* v2.3b: defined slots for the scan */\n'
assert t.count(old) == 1; t = t.replace(old, '')
a = t.index('        if (appr != 0) { /* v2.3b: track draws first'); b = t.index('        } else\n        for (i = 0; i < cnt; i++) {\n', a)
t = t[:a] + t[b + len('        } else\n'):]
assert 'v2.3b' not in t
p.write_text(t); print('v2.3b reverted')
