"""e1: track mask with a fixed 4-entry loop (no data-dependent exit) and per-window-bit track-entry masks, so an on-track candidate's
matching entries are read (jm[b]) instead of recomputed against all four entries. Exact: hits(b) = {j < jcnt : mtrack[j] == cell(b)}
= {j < jcnt : position_bit(mtrack[j]) == bit b}; entries j >= jcnt contribute nothing (masked)."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def one(old, new):
    global fm
    assert fm.count(old) == 1, (fm.count(old), old[:80]); fm = fm.replace(old, new)
one('''        jcnt = min(MTSZ, cnt - 1);
        trackmask = 0;
        for (j = 0; j < jcnt; j++)
            trackmask |= nh_move_position_bit(omx, omy, mtmp->mtrack[j].x, mtmp->mtrack[j].y);
''', '''        unsigned char nh_jm[10] = { 0 }; /* e1: window bit -> mask of matching track entries (slot 9 collects non-matches) */
        jcnt = min(MTSZ, cnt - 1);
        trackmask = 0;
        for (j = 0; j < MTSZ; j++) { /* e1: fixed trip count; entries j >= jcnt are masked out */
            unsigned int pb = nh_move_position_bit(omx, omy, mtmp->mtrack[j].x, mtmp->mtrack[j].y) & (0U - (unsigned int) (j < jcnt));
            trackmask |= pb;
            nh_jm[__builtin_ctz(pb | 0x200U)] |= (unsigned char) (1U << j);
        }
''')
one('''                unsigned int hits = 0;
                b = __builtin_ctz(th);
                th &= th - 1;
                nx = omx - 1 + b / 3;
                ny = omy - 1 + b % 3;
                mtrk = &mtmp->mtrack[0];
                for (j = 0; j < MTSZ; j++)
                    hits |= (unsigned int) ((j < jcnt) & (nx == mtrk[j].x) & (ny == mtrk[j].y)) << j;
''', '''                unsigned int hits;
                b = __builtin_ctz(th);
                th &= th - 1;
                hits = nh_jm[b]; /* e1: the entries whose cell is this candidate's */
''')
one('''            if (appr != 0 && (trackmask & (1U << cbit[i]))) {
                unsigned int hits = 0;
                mtrk = &mtmp->mtrack[0];
                for (j = 0; j < MTSZ; j++)
                    hits |= (unsigned int) ((j < jcnt) & (nx == mtrk[j].x) & (ny == mtrk[j].y)) << j;
''', '''            if (appr != 0 && (trackmask & (1U << cbit[i]))) {
                unsigned int hits = nh_jm[cbit[i]]; /* e1 */
''')
t = t[:a] + fm + t[b:]
p.write_text(t); print('e1 applied')
