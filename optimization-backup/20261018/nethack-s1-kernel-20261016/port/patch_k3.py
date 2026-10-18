"""k3 (kernel round 3, entry chain): dochug() becomes a small wrapper (the fast-path eligibility test and dochug_fast()); the
original body moves to dochug_slow(), kept out of line, so a fast turn no longer pays the large function's prologue. Pure
refactor: same calls in the same order."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
head = '''int
dochug(mtmp)
register struct monst *mtmp;
{
    register struct permonst *mdat;
    register int tmp = 0;
    int inrange, nearby, scared;
'''
assert t.count(head) == 1
a = t.index(head); b = t.index('\n}\n', a) + 3
body = t[a:b]
gate = '''#ifdef NH_MT2_TRACE
    nh_mt2_trace_elig = mt2_eligible(mtmp);
    nh_mt2_trace_rng0 = nle_rng_state(0)->n;
    if (nh_mt2_fast && nh_mt2_trace_elig)
        return dochug_fast(mtmp);
#else
    if (nh_mt2_fast && mt2_eligible(mtmp))
        return dochug_fast(mtmp);
#endif
'''
assert body.count(gate) == 1
slow = body.replace(head, '''static int __attribute__((noinline))
dochug_slow(mtmp) /* k3: the original dochug() body after the fast-path test */
register struct monst *mtmp;
{
    register struct permonst *mdat;
    register int tmp = 0;
    int inrange, nearby, scared;
''').replace(gate, '')
wrapper = '''
int
dochug(mtmp)
register struct monst *mtmp;
{
''' + gate + '''    return dochug_slow(mtmp);
}
'''
t = t[:a] + slow + wrapper + t[b:]
p.write_text(t)
print('k3 applied')
