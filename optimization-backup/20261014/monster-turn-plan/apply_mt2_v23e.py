"""v2.3e = vision item 1: reuse the could-see scan. view_from(u.uy, u.ux, ..., range 0, no func) writes only COULD_SEE bytes into a
work area that get_unused_cs() has just zeroed (rows min/max reset to COLNO-1 / 0), plus the row min/max arrays; its result depends on
the hero position and viz_clear (and the left/right pointer arrays derived from it), and every change to those bumps nh_vis_epoch
(vision_reset, block_point, unblock_point; lit/typ writers bump it too, which only makes reuse rarer). The normal-sight branch keeps a
per-env copy of the last scan (bytes + row bounds) with its key (ux, uy, epoch); an equal key copies it instead of scanning. The
recursion globals view_from sets are read only inside view_from's own helpers. CG builds also run the scan into scratch and compare
(VCS_ORACLE) and report hits/misses at exit."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
def rep(p, old, new, count=1):
    t = (src / p).read_text()
    assert t.count(old) == count, (p, t.count(old), old[:100]); (src / p).write_text(t.replace(old, new))
rep('include/nh_ctx_gen.h', '    unsigned g_nh_vis_epoch, g_nh_vis_last_epoch; int g_nh_vis_last_valid; unsigned long long g_nh_vis_last_fp; /* vision_recalc() skip state */\n',
    '    unsigned g_nh_vis_epoch, g_nh_vis_last_epoch; int g_nh_vis_last_valid; unsigned long long g_nh_vis_last_fp; /* vision_recalc() skip state */\n'
    '    char g_nh_vcs[ROWNO * COLNO], g_nh_vcs_rmin[ROWNO], g_nh_vcs_rmax[ROWNO]; int g_nh_vcs_x, g_nh_vcs_y, g_nh_vcs_valid; unsigned g_nh_vcs_epoch; /* v2.3e */\n')
rep('include/nh_ctx_gen.h', '#define nh_vis_epoch (nh_cur->g_nh_vis_epoch)\n',
    '#define nh_vis_epoch (nh_cur->g_nh_vis_epoch)\n#define nh_vcs (nh_cur->g_nh_vcs)\n#define nh_vcs_rmin (nh_cur->g_nh_vcs_rmin)\n#define nh_vcs_rmax (nh_cur->g_nh_vcs_rmax)\n'
    '#define nh_vcs_x (nh_cur->g_nh_vcs_x)\n#define nh_vcs_y (nh_cur->g_nh_vcs_y)\n#define nh_vcs_valid (nh_cur->g_nh_vcs_valid)\n#define nh_vcs_epoch (nh_cur->g_nh_vcs_epoch)\n')
old = '''        } else
            { unsigned long long nh_t1_ = __builtin_ia32_rdtsc();
            view_from(u.uy, u.ux, next_array, next_rmin, next_rmax, 0,
                      (void FDECL((*), (int, int, genericptr_t))) 0,
                      (genericptr_t) 0);
#ifdef NH_MT2_CG
            nh_cyc_viewfrom += __builtin_ia32_rdtsc() - nh_t1_;'''
new = '''        } else
            { unsigned long long nh_t1_ = __builtin_ia32_rdtsc();
            if (nh_vcs_valid && nh_vcs_x == u.ux && nh_vcs_y == u.uy && nh_vcs_epoch == nh_vis_epoch) {
                /* v2.3e: same hero position and vision inputs as the last scan: its could-see bytes and row bounds */
                memcpy(next_array[0], nh_vcs, ROWNO * COLNO);
                memcpy(next_rmin, nh_vcs_rmin, ROWNO);
                memcpy(next_rmax, nh_vcs_rmax, ROWNO);
#ifdef NH_MT2_CG
                nh_vcs_hits++;
                {
                    static char sc[ROWNO][COLNO], smin[ROWNO], smax[ROWNO]; static char *sr[ROWNO]; int r2;
                    for (r2 = 0; r2 < ROWNO; r2++) { sr[r2] = sc[r2]; smin[r2] = COLNO - 1; smax[r2] = 0; }
                    memset(sc, 0, sizeof sc);
                    view_from(u.uy, u.ux, sr, smin, smax, 0, (void FDECL((*), (int, int, genericptr_t))) 0, (genericptr_t) 0);
                    if (memcmp(sc, next_array[0], ROWNO * COLNO) || memcmp(smin, next_rmin, ROWNO) || memcmp(smax, next_rmax, ROWNO))
                        fprintf(stderr, "VCS_ORACLE mismatch at %d,%d epoch %u\\n", u.ux, u.uy, nh_vis_epoch);
                }
#endif
            } else {
                view_from(u.uy, u.ux, next_array, next_rmin, next_rmax, 0,
                          (void FDECL((*), (int, int, genericptr_t))) 0,
                          (genericptr_t) 0);
                memcpy(nh_vcs, next_array[0], ROWNO * COLNO);
                memcpy(nh_vcs_rmin, next_rmin, ROWNO);
                memcpy(nh_vcs_rmax, next_rmax, ROWNO);
                nh_vcs_x = u.ux;
                nh_vcs_y = u.uy;
                nh_vcs_epoch = nh_vis_epoch;
                nh_vcs_valid = 1;
#ifdef NH_MT2_CG
                nh_vcs_miss++;
#endif
            }
#ifdef NH_MT2_CG
            nh_cyc_viewfrom += __builtin_ia32_rdtsc() - nh_t1_;'''
rep('src/vision.c', old, new)
rep('src/vision.c', '#ifdef NH_MT2_CG\nunsigned long long nh_vis_c[8], nh_vis_comp_viol[8];\n',
    '#ifdef NH_MT2_CG\nunsigned long long nh_vis_c[8], nh_vis_comp_viol[8];\nstatic unsigned long long nh_vcs_hits, nh_vcs_miss;\n'
    '__attribute__((destructor)) static void nh_vcs_report(void) { if (nh_vcs_hits + nh_vcs_miss) fprintf(stderr, "VCS hits %llu misses %llu\\n", nh_vcs_hits, nh_vcs_miss); }\n')
print('v2.3e applied')
