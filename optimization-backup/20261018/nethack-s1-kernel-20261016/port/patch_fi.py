"""fi: dochug() forced inline into dochugw() (the shape the k4cfl build chose by itself). The body becomes an always_inline
dochug_body(); dochug() stays as an out-of-line wrapper for its other callers (shk.c). Tests whether the PGO inlining decision
that flipped between builds (k4cfl inlined, k4/mb2/mb3 did not) matters for speed."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:60]; t = t.replace(old, new)
rep('#ifdef NH_MT2_CG\nNH_CYC_WRAP(int, dochugw,', 'static inline __attribute__((always_inline)) int dochug_body(struct monst *); /* fi */\n#ifdef NH_MT2_CG\nNH_CYC_WRAP(int, dochugw,')
rep('    int rd = dochug(mtmp);', '    int rd = dochug_body(mtmp);')
rep('int\ndochug(mtmp)\nregister struct monst *mtmp;\n{', 'int\ndochug(mtmp)\nregister struct monst *mtmp;\n{\n    return dochug_body(mtmp);\n}\n\nstatic inline __attribute__((always_inline)) int\ndochug_body(register struct monst *mtmp)\n{')
p.write_text(t)
print('fi applied')
