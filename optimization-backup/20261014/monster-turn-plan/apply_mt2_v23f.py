"""v2.3f = vision item 2: the Bresenham step in the compiled clear-path macros (MACRO_CPATH, q1..q4_path) without the err >= 0
branch: m = -(err >= 0); the coordinate moves by m and err loses (dys or dxs) & m -- the same arithmetic, so the same cells are
tested in the same order and every path gives the same result."""
import re
from pathlib import Path
p = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source/src/vision.c'); t = p.read_text()
a = t.index('#ifdef MACRO_CPATH /* quadrant calls are macros */'); b = t.index('#else /* !MACRO_CPATH', a)
blk = t[a:b]
pat = re.compile(r'if \(err >= 0\) \{(\s*\\\n)\s*(x|y)(\+\+|--);(\s*\\\n)\s*err -= (dys|dxs);(\s*\\\n)\s*\}')
def sub(m):
    v, op, d = m.group(2), m.group(3), m.group(5)
    mv = f'{v} -= nh_m_;' if op == '++' else f'{v} += nh_m_;'
    return f'{{ int nh_m_ = -(err >= 0); {mv} err -= {d} & nh_m_; }} /* v2.3f */'
blk2, n = pat.subn(sub, blk)
assert n == 8, n
t = t[:a] + blk2 + t[b:]
p.write_text(t); print('v2.3f applied', n, 'steps')
