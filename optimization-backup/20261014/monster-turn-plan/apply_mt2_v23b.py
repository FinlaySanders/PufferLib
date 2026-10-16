"""v2.3b = branch program item 3 (B1/B3): plain-window candidates decoded from a 512-entry table (fixed width), and for appr != 0 the
selection takes the track draws first (only on-track candidates draw, in candidate order, stopping at the first nonzero draw exactly
as before) and then chooses with a fixed-width branch-free scan over 9 slots (slots >= cnt and skipped candidates cannot be taken).
Candidate order, draws and the choice are unchanged: for appr != 0 the take rule draws nothing, so moving the draws ahead of the takes
keeps the draw sequence. Slots past cnt hold the origin so the scan reads defined values. appr == 0 keeps the original loop."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
p = src / 'src/monmove.c'; t = p.read_text()
def one(old, new):
    global t
    assert t.count(old) == 1, (t.count(old), old[:100]); t = t.replace(old, new)
one('#ifndef SQSRCHRADIUS\n', '''/* v2.3b: decode of a 9-bit neighbourhood mask: count, bit positions (unused slots = 4, the origin), column/row offsets of a bit */
static unsigned char nh_win_cnt[512], nh_win_pos[512][9];
static const signed char nh_win_dx[9] = { 0, 0, 0, 1, 1, 1, 2, 2, 2 }, nh_win_dy[9] = { 0, 1, 2, 0, 1, 2, 0, 1, 2 };
static pthread_once_t nh_win_once = PTHREAD_ONCE_INIT;
static int nh_win_ready;
static void
nh_win_init(void)
{
    int m, b, n;
    for (m = 0; m < 512; m++) {
        for (n = b = 0; b < 9; b++)
            if ((m >> b) & 1) nh_win_pos[m][n++] = (unsigned char) b;
        nh_win_cnt[m] = (unsigned char) n;
        while (n < 9) nh_win_pos[m][n++] = 4;
    }
    __atomic_store_n(&nh_win_ready, 1, __ATOMIC_RELEASE);
}
#ifndef SQSRCHRADIUS
''')
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def fone(old, new):
    global fm
    assert fm.count(old) == 1, (fm.count(old), old[:100]); fm = fm.replace(old, new)
s0 = fm.index('        cnt = 0;\n        while (cand) {\n'); s1 = fm.index('        flag = ALLOW_U;\n', s0)
orig_mat = fm[s0:s1]
fm = fm[:s0] + '#ifdef NH_MT2_TRACE\n' + orig_mat + '''        for (chi = cnt; chi < 9; chi++) { poss[chi].x = omx; poss[chi].y = omy; cbit[chi] = 4; }
#else
        { /* v2.3b: table decode, fixed width */
            const unsigned char *pp;
            int s;
            if (!__atomic_load_n(&nh_win_ready, __ATOMIC_ACQUIRE)) pthread_once(&nh_win_once, nh_win_init);
            pp = nh_win_pos[cand];
            cnt = nh_win_cnt[cand];
            for (s = 0; s < 9; s++) {
                int bb = pp[s];
                poss[s].x = (xchar) (omx - 1 + nh_win_dx[bb]);
                poss[s].y = (xchar) (omy - 1 + nh_win_dy[bb]);
                cbit[s] = (unsigned char) bb;
                info[s] = 0L; /* no hero/image/monster cell in a plain window: only NOTONL could be set, and it is read by unicorns alone */
            }
        }
#endif
''' + fm[s1:]
fone('''        for (chi = 0; chi < cnt; chi++)
            cbit[chi] = 3 * (poss[chi].x - omx + 1) + (poss[chi].y - omy + 1);
''', '''        for (chi = 0; chi < cnt; chi++)
            cbit[chi] = 3 * (poss[chi].x - omx + 1) + (poss[chi].y - omy + 1);
        for (chi = cnt; chi < 9; chi++) { poss[chi].x = omx; poss[chi].y = omy; cbit[chi] = 4; } /* v2.3b: defined slots for the scan */
''')
l0 = fm.index('        for (i = 0; i < cnt; i++) {\n            nx = poss[i].x;\n'); l1 = fm.index(' nxti:\n            ;\n        }\n', l0) + len(' nxti:\n            ;\n        }\n')
orig_sel = fm[l0:l1]
new_sel = '''        if (appr != 0) { /* v2.3b: track draws first (they draw in candidate order; takes draw nothing), then a branch-free choice */
            unsigned int th = 0, skip = 0;
            for (i = 0; i < 9; i++)
                th |= (unsigned int) ((i < cnt) & ((trackmask >> cbit[i]) & 1U)) << i;
            while (th) {
                unsigned int hits = 0;
                i = __builtin_ctz(th);
                th &= th - 1;
                nx = poss[i].x;
                ny = poss[i].y;
                mtrk = &mtmp->mtrack[0];
                for (j = 0; j < MTSZ; j++)
                    hits |= (unsigned int) ((j < jcnt) & (nx == mtrk[j].x) & (ny == mtrk[j].y)) << j;
                while (hits) {
                    j = __builtin_ctz(hits);
                    hits &= hits - 1;
                    if (rn2(4 * (cnt - j))) {
                        skip |= 1U << i;
                        break;
                    }
                }
            }
            for (i = 0; i < 9; i++) {
                int take, m;
                nx = poss[i].x;
                ny = poss[i].y;
                ndist = dist2(nx, ny, gx, gy);
                nearer = (ndist < nidist);
                take = (i < cnt) & !((skip >> i) & 1U) & ((nearer != (appr < 0)) | !mmoved);
                m = -take;
                nix = (xchar) ((nx & m) | (nix & ~m));
                niy = (xchar) ((ny & m) | (niy & ~m));
                nidist = (ndist & m) | (nidist & ~m);
                chi = (i & m) | (chi & ~m);
                mmoved |= (schar) take;
            }
        } else
''' + orig_sel
fm = fm[:l0] + new_sel + fm[l1:]
t = t[:a] + fm + t[b:]
p.write_text(t); print('v2.3b applied')
