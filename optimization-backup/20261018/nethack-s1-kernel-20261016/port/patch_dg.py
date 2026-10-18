"""dg: dochugw() dispatches eligible monsters straight to dochug_fast(); the original body becomes dochug_slow() (out of line),
so a fast move no longer enters dochug() (a large function since mb2 left it out of line: its prologue and call per fast move).
dochug() keeps the same test for its other caller (shk.c). The test is the same pure predicate, evaluated once per turn."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
p = s / 'src/monmove.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('static int FDECL(dochug_fast, (struct monst *));', 'static int FDECL(dochug_fast, (struct monst *));\nstatic int FDECL(dochug_slow, (struct monst *)); /* dg */')
rep('    int rd = dochug(mtmp);\n#ifdef NH_MT2_TRACE', '''#ifdef NH_MT2_TRACE
    int rd = dochug(mtmp);
#else
    int rd = (nh_mt2_fast && mt2_eligible(mtmp)) ? dochug_fast(mtmp) : dochug_slow(mtmp); /* dg */
#endif
#ifdef NH_MT2_TRACE''')
rep('''{
    register struct permonst *mdat;
    register int tmp = 0;
    int inrange, nearby, scared;

    /*  Pre-movement adjustments
     */

    mdat = mtmp->data;

#ifdef NH_MT2_TRACE
    nh_mt2_trace_elig = mt2_eligible(mtmp);
    nh_mt2_trace_rng0 = nle_rng_state(0)->n;
    if (nh_mt2_fast && nh_mt2_trace_elig)
        return dochug_fast(mtmp);
#else
    if (nh_mt2_fast && mt2_eligible(mtmp))
        return dochug_fast(mtmp);
#endif
''', '''{
#ifdef NH_MT2_TRACE
    nh_mt2_trace_elig = mt2_eligible(mtmp);
    nh_mt2_trace_rng0 = nle_rng_state(0)->n;
    if (nh_mt2_fast && nh_mt2_trace_elig)
        return dochug_fast(mtmp);
#else
    if (nh_mt2_fast && mt2_eligible(mtmp))
        return dochug_fast(mtmp);
#endif
    return dochug_slow(mtmp);
}

/* dg: the original body, for monsters the fast path refuses */
static int __attribute__((noinline))
dochug_slow(mtmp)
register struct monst *mtmp;
{
    register struct permonst *mdat;
    register int tmp = 0;
    int inrange, nearby, scared;

    /*  Pre-movement adjustments
     */

    mdat = mtmp->data;

''')
p.write_text(t)
print('dg applied')
