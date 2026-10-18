"""vcsk (census only, NH_MT2_CG): would a view_from() cache keyed on opacity alone, or holding K positions, hit more often?
Policy A keys on nh_vis_epoch (the shipped VCS); policy B on an epoch bumped only when dig_point/fill_point change the opacity
arrays or vision_reset rebuilds them. Each keeps an MRU list of 64 (position, epoch) keys per env; hits at depth < K count for K."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/vision.c'; t = p.read_text()
def rep(old, new):
    global t
    assert t.count(old) == 1, old[:70]; t = t.replace(old, new)
rep('''#include <stdlib.h> /* calloc */''', '''#include <stdlib.h> /* calloc */
#ifdef NH_MT2_CG
static struct nh_vcsk { void *k; unsigned op; int n[2]; unsigned long long mru[2][64]; } nh_vcsk_tab[512];
static unsigned long long nh_vcsk_hist[2][65], nh_vcsk_bumps, nh_vcsk_noop;
static struct nh_vcsk *nh_vcsk_get(void)
{
    unsigned h = (unsigned) ((((unsigned long long) (size_t) nh_cur) * 0x9E3779B97F4A7C15ULL) >> 55);
    while (nh_vcsk_tab[h].k && nh_vcsk_tab[h].k != (void *) nh_cur) h = (h + 1) & 511;
    nh_vcsk_tab[h].k = (void *) nh_cur;
    return &nh_vcsk_tab[h];
}
static void nh_vcsk_bump(int changed) { nh_vcsk_get()->op++; nh_vcsk_bumps++; nh_vcsk_noop += !changed; }
static void nh_vcsk_event(unsigned vepoch)
{
    struct nh_vcsk *s = nh_vcsk_get();
    int pol, i, d;
    for (pol = 0; pol < 2; pol++) {
        unsigned long long key = (unsigned long long) u.ux | ((unsigned long long) u.uy << 8)
                                 | ((unsigned long long) (pol ? s->op : vepoch) << 16);
        for (d = -1, i = 0; i < s->n[pol]; i++) if (s->mru[pol][i] == key) { d = i; break; }
        nh_vcsk_hist[pol][d < 0 ? 64 : d]++;
        if (d < 0) { d = s->n[pol] < 64 ? s->n[pol]++ : 63; }
        for (i = d; i > 0; i--) s->mru[pol][i] = s->mru[pol][i - 1];
        s->mru[pol][0] = key;
    }
}
__attribute__((destructor)) static void nh_vcsk_report(void)
{
    static const int K[] = { 1, 2, 4, 8, 16, 32, 64 };
    int pol, k, i;
    for (pol = 0; pol < 2; pol++) {
        unsigned long long tot = 0, hit;
        for (i = 0; i <= 64; i++) tot += nh_vcsk_hist[pol][i];
        fprintf(stderr, "VCSK policy %c events %llu", pol ? 'B' : 'A', tot);
        for (k = 0; k < 7; k++) { for (hit = 0, i = 0; i < K[k]; i++) hit += nh_vcsk_hist[pol][i]; fprintf(stderr, " K%d=%llu", K[k], hit); }
        fprintf(stderr, "\\n");
    }
    fprintf(stderr, "VCSK opacity bumps %llu (no-op %llu)\\n", nh_vcsk_bumps, nh_vcsk_noop);
}
#endif''')
rep('''    nh_vis_epoch++; /* vision input: opacity */
    int i;

    if (viz_clear[row][col])
        return; /* already done */
''', '''    nh_vis_epoch++; /* vision input: opacity */
    int i;

#ifdef NH_MT2_CG
    nh_vcsk_bump(!viz_clear[row][col]);
#endif
    if (viz_clear[row][col])
        return; /* already done */
''')
rep('''    nh_vis_epoch++; /* vision input: opacity */
    int i;

    if (!viz_clear[row][col])
        return;
''', '''    nh_vis_epoch++; /* vision input: opacity */
    int i;

#ifdef NH_MT2_CG
    nh_vcsk_bump(viz_clear[row][col]);
#endif
    if (!viz_clear[row][col])
        return;
''')
rep('''    nh_vis_epoch++; /* vision input: whole level */''', '''    nh_vis_epoch++; /* vision input: whole level */
#ifdef NH_MT2_CG
    nh_vcsk_bump(1);
#endif''')
rep('''            if (nh_vcs_valid && nh_vcs_x == u.ux && nh_vcs_y == u.uy && nh_vcs_epoch == nh_vis_epoch) {''', '''#ifdef NH_MT2_CG
            nh_vcsk_event(nh_vis_epoch);
#endif
            if (nh_vcs_valid && nh_vcs_x == u.ux && nh_vcs_y == u.uy && nh_vcs_epoch == nh_vis_epoch) {''')
p.write_text(t)
print('vcsk applied')
