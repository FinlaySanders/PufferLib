"""NH_MT2_KTRACE: capture, for every fast move, the movement-window and selection inputs (column words, cell door flags, the lazily
computed predicates evaluated eagerly: can_unlock, cant_squeeze, worm_cross; mtrack; goal; flags) and outputs (plain, cnt, chi, new
position, moved) plus every rn2 consumed by the selection. Pure reads only: the traced game is the untraced game."""
import sys, shutil
from pathlib import Path
s = Path(sys.argv[1]); K = Path('/puffertank/experiments/nethack-s1-kernel-20261016')
shutil.copy2(K / 'nh_ktrace.h', s / 'include/nh_ktrace.h')
p = s / 'src/rnd.c'; t = p.read_text()
old = '''    int r = (int) (isaac64_next_uint64(nle_rng_state(CORE)) % x);
#endif
'''
assert t.count(old) == 1
t = t.replace(old, old + '''#ifdef NH_MT2_KTRACE
    {
        extern int nh_kt_cap, nh_kt_ncap;
        extern unsigned short nh_kt_capn[], nh_kt_capr[];
        if (nh_kt_cap) {
            if (nh_kt_ncap < 16) { nh_kt_capn[nh_kt_ncap] = (unsigned short) x; nh_kt_capr[nh_kt_ncap] = (unsigned short) r; }
            nh_kt_ncap++;
        }
    }
#endif
''')
p.write_text(t)
p = s / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def one(old, new):
    global fm
    assert fm.count(old) == 1, (fm.count(old), old[:80]); fm = fm.replace(old, new)
one('''    /* can_tunnel: excluded */
    nix = omx;
    niy = omy;
''', '''    /* can_tunnel: excluded */
#ifdef NH_MT2_KTRACE
    {
        int k, b;
        memset(&nh_kt_r, 0, sizeof nh_kt_r);
        nh_kt_r.omx = omx; nh_kt_r.omy = omy; nh_kt_r.gx = gx; nh_kt_r.gy = gy; nh_kt_r.ux = u.ux; nh_kt_r.uy = u.uy;
        nh_kt_r.mux = mtmp->mux; nh_kt_r.muy = mtmp->muy; nh_kt_r.appr = (signed char) appr; nh_kt_r.serial = (unsigned char) nh_ctx_serial;
        for (k = 0; k < 3; k++) {
            nh_kt_r.col[k][0] = cols[k].nonrock; nh_kt_r.col[k][1] = cols[k].occupied; nh_kt_r.col[k][2] = cols[k].bad; nh_kt_r.col[k][3] = cols[k].door;
        }
        nh_kt_r.ospecial = cols[1].special; nh_kt_r.ogas = cols[1].gas;
        for (b = 0; b < 9; b++) {
            int x = omx - 1 + b / 3, y = omy - 1 + b % 3;
            nh_kt_r.rmf[b] = isok(x, y) ? (unsigned char) NH_TILE(x, y).rmflags : 0;
            if ((b == 0 || b == 2 || b == 6 || b == 8) && isok(x, y) && worm_cross(omx, omy, x, y))
                nh_kt_r.wc |= (unsigned char) (1U << (b == 0 ? 0 : b == 2 ? 1 : b == 6 ? 2 : 3));
        }
        for (k = 0; k < MTSZ; k++) { nh_kt_r.mtrack[2 * k] = (unsigned char) mtmp->mtrack[k].x; nh_kt_r.mtrack[2 * k + 1] = (unsigned char) mtmp->mtrack[k].y; }
        nh_kt_r.kflags = (mtmp->mpeaceful ? KT_PEACEFUL : 0) | (level.lflags.shortsighted ? KT_SHORTSIGHTED : 0) | (couldsee(omx, omy) ? KT_COULDSEE : 0)
            | (level.lflags.has_temple ? KT_TEMPLE : 0) | (Sokoban ? KT_SOKOBAN : 0) | (Is_rogue_level(&u.uz) ? KT_ROGUE : 0)
            | (can_open ? KT_CANOPEN : 0) | (doorbuster ? KT_DOORBUSTER : 0) | ((spw & SPW_AMORPHOUS) ? KT_AMORPHOUS : 0)
            | ((spw & SPW_NODIAG) ? KT_NODIAG : 0) | ((can_open && monhaskey(mtmp, TRUE)) ? KT_CANUNLOCK : 0)
            | (cant_squeeze_thru(mtmp) ? KT_CANTSQUEEZE : 0) | (nh_mt2_s7 ? KT_S7 : 0);
    }
#endif
    nix = omx;
    niy = omy;
''')
one('''        chcnt = 0;
''', '''        chcnt = 0;
#ifdef NH_MT2_KTRACE
        nh_kt_cap = 1; nh_kt_ncap = 0;
#endif
''')
one('''    MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);
''', '''    MT2_TRACE(mtmp, omx, omy, gx, gy, appr, cnt, poss, info, chi, nix, niy, mmoved);
#ifdef NH_MT2_KTRACE
    nh_kt_cap = 0;
    {
        int k;
        static FILE *ktf; static int ktf_tried; static long ktn, ktevery = 1;
        if (!ktf_tried) { const char *e = getenv("NH_MT2_KTRACE"), *v = getenv("NH_MT2_KTRACE_EVERY"); ktf_tried = 1; if (e) ktf = fopen(e, "wb"); if (v) ktevery = atol(v); }
        nh_kt_r.plain = (signed char) plain; nh_kt_r.cnt = (signed char) cnt; nh_kt_r.chi = (signed char) chi;
        nh_kt_r.nix = (unsigned char) nix; nh_kt_r.niy = (unsigned char) niy; nh_kt_r.mmoved = (unsigned char) mmoved;
        nh_kt_r.ndraws = (unsigned char) (nh_kt_ncap > 255 ? 255 : nh_kt_ncap);
        for (k = 0; k < nh_kt_ncap && k < NH_KT_MAXDRAW; k++) { nh_kt_r.drawn[k] = nh_kt_capn[k]; nh_kt_r.drawr[k] = nh_kt_capr[k]; }
        if (ktf && ktn++ % ktevery == 0) fwrite(&nh_kt_r, sizeof nh_kt_r, 1, ktf);
    }
#endif
''')
t = t[:a] + fm + t[b:]
old = '''static int
m_move_fast(mtmp)'''
assert t.count(old) == 1
t = t.replace(old, '''#ifdef NH_MT2_KTRACE
#include "nh_ktrace.h"
int nh_kt_cap, nh_kt_ncap;
unsigned short nh_kt_capn[NH_KT_MAXDRAW], nh_kt_capr[NH_KT_MAXDRAW];
static struct nh_kt_rec nh_kt_r;
#endif
''' + old)
p.write_text(t)
print('ktrace applied')
