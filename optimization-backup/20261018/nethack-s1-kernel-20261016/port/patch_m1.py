"""m1: three pure rewrites from the c7 gold profile. isok() and on_level() without short-circuit branches (0.31% / 0.33% of
step mispredicts); the per-turn timeout pre-scan (tm) ORs the intrinsic words into four accumulators, not one serial chain."""
import sys
from pathlib import Path
R = Path(sys.argv[1])
def edit(f, old, new, n=1):
    p = R / f; t = p.read_text(); assert t.count(old) == n, (f, old[:70], t.count(old)); p.write_text(t.replace(old, new))
edit('include/hack.h', '''    return x >= 1 && x <= COLNO - 1 && y >= 0 && y <= ROWNO - 1;''',
     '''    return ((unsigned) (x - 1) < (unsigned) (COLNO - 1)) & ((unsigned) y < (unsigned) ROWNO); /* m1 */''')
edit('src/dungeon.c', '''    return (boolean) (lev1->dnum == lev2->dnum
                      && lev1->dlevel == lev2->dlevel);''', '''    return (boolean) ((lev1->dnum == lev2->dnum) & (lev1->dlevel == lev2->dlevel)); /* m1 */''')
edit('src/timeout.c', '''    long tm_any = 0;
    for (upp = u.uprops; upp < u.uprops + SIZE(u.uprops); upp++) /* tm */
        tm_any |= upp->intrinsic;''', '''    long tm_any = 0, tm_b = 0, tm_c = 0, tm_d = 0;
    int tm_i, tm_n = (int) SIZE(u.uprops);
    for (tm_i = 0; tm_i + 4 <= tm_n; tm_i += 4) { /* tm, m1: four chains */
        tm_any |= u.uprops[tm_i].intrinsic; tm_b |= u.uprops[tm_i + 1].intrinsic;
        tm_c |= u.uprops[tm_i + 2].intrinsic; tm_d |= u.uprops[tm_i + 3].intrinsic;
    }
    for (; tm_i < tm_n; tm_i++)
        tm_any |= u.uprops[tm_i].intrinsic;
    tm_any |= tm_b | tm_c | tm_d;''')
print('m1 applied')
