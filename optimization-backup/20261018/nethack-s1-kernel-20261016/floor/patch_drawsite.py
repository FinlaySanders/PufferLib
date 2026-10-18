"""drawsite (analysis builds only, -DNH_DRAWSITE): every rn2()/rnd() call in the monster files is counted by call site with the
sum of 1/n over its draws. A binary branch on a fresh uniform draw of n outcomes splits them a : n-a with 1 <= a <= n-1, so no
predictor beats min(a, n-a)/n >= 1/n misses per evaluation: the per-site sums bound the unavoidable misses of every site that
branches on its draw. Same calls in the same order: the RNG sequence and every hash are unchanged."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
FILES = ['monmove.c', 'mon.c', 'dogmove.c', 'dog.c', 'muse.c', 'mthrowu.c', 'mhitu.c', 'wizard.c', 'worm.c', 'priest.c', 'steal.c']
for i, f in enumerate(FILES):
    p = s / 'src' / f; t = p.read_text()
    anchor = '#include "hack.h"\n'
    assert t.count(anchor) >= 1, f
    k = t.index(anchor) + len(anchor)
    t = t[:k] + f'''#ifdef NH_DRAWSITE
extern int nh_rn2_site(int, int, int), nh_rnd_site(int, int, int);
#define rn2(x) nh_rn2_site((x), {i}, __LINE__)
#define rnd(x) nh_rnd_site((x), {i}, __LINE__)
#endif
''' + t[k:]
    p.write_text(t)
p = s / 'src/rnd.c'; t = p.read_text()
t += '''
#ifdef NH_DRAWSITE
#include <stdio.h>
static unsigned long long nh_ds_cnt[16][8192];
static double nh_ds_inv[16][8192];
int nh_rn2_site(int x, int f, int l) { int r = rn2(x); nh_ds_cnt[f][l & 8191]++; if (x >= 2) nh_ds_inv[f][l & 8191] += 1.0 / x; return r; }
int nh_rnd_site(int x, int f, int l) { int r = rnd(x); nh_ds_cnt[f][l & 8191]++; if (x >= 2) nh_ds_inv[f][l & 8191] += 1.0 / x; return r; }
__attribute__((destructor)) static void nh_ds_dump(void) {
    const char *p = getenv("NH_DS_OUT"); FILE *o; int f, l;
    if (!p || !(o = fopen(p, "w"))) return;
    for (f = 0; f < 16; f++) for (l = 0; l < 8192; l++) if (nh_ds_cnt[f][l]) fprintf(o, "%d %d %llu %.6f\\n", f, l, nh_ds_cnt[f][l], nh_ds_inv[f][l]);
    fclose(o);
}
#endif
'''
p.write_text(t)
print('drawsite applied to', len(FILES), 'files')
