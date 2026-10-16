"""v2.3c = branch program item A: candidate selection as a SIMD reduction (plain window, appr != 0, non-trace builds).
Original: candidates = window bits in ctz order; on-track candidates (appr != 0) draw rn2(4 * (cnt - j)) per matching track entry and
are skipped on the first nonzero draw; the take rule draws nothing for appr != 0, the first remaining candidate is always taken
(mmoved is 0 here) and later ones replace it when strictly nearer (appr 1) or not nearer (appr -1). So the result is the first minimum
(appr 1) or the last maximum (appr -1) of dist2 over the remaining candidates, and the draws are the on-track loop alone, in the same
order. Here: draws first over on-track bits, then dist2 for the 8 neighbour lanes in one vector, first-min and last-max lanes by
in-register reductions, a cmov picks by appr; chi = rank of the chosen bit among all window candidates (info[chi] = 0 as before).
The shortsighted appr 1 -> 0 test is evaluated (pure) before choosing the path; appr 0, non-plain windows and trace builds keep the
original loop. CG builds recompute the original rule from the same skip set on every reduction (SEL_ORACLE)."""
from pathlib import Path
src = Path('/puffertank/experiments/nethack-monster-turn-plan-20261014/engines/mt2/source')
p = src / 'src/monmove.c'; t = p.read_text()
def one(old, new):
    global t
    assert t.count(old) == 1, (t.count(old), old[:100]); t = t.replace(old, new)
one('#ifndef SQSRCHRADIUS\n', '''/* v2.3c: selection reduction helpers; lanes = window bits 0-3, 5-8 (bit 4 is the monster's own cell) */
static const short nh_sel_dx[8] __attribute__((aligned(16))) = { 0, 0, 0, 1, 1, 2, 2, 2 };
static const short nh_sel_dy[8] __attribute__((aligned(16))) = { 0, 1, 2, 0, 2, 0, 1, 2 };
static const unsigned char nh_sel_bit[8] = { 0, 1, 2, 3, 5, 6, 7, 8 };
static inline __m128i
nh_hmin16(__m128i x)
{
    x = _mm_min_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(1, 0, 3, 2)));
    x = _mm_min_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(2, 3, 0, 1)));
    return _mm_min_epi16(x, _mm_shufflehi_epi16(_mm_shufflelo_epi16(x, _MM_SHUFFLE(2, 3, 0, 1)), _MM_SHUFFLE(2, 3, 0, 1)));
}
static inline __m128i
nh_hmax16(__m128i x)
{
    x = _mm_max_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(1, 0, 3, 2)));
    x = _mm_max_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(2, 3, 0, 1)));
    return _mm_max_epi16(x, _mm_shufflehi_epi16(_mm_shufflelo_epi16(x, _MM_SHUFFLE(2, 3, 0, 1)), _MM_SHUFFLE(2, 3, 0, 1)));
}
#ifndef SQSRCHRADIUS
''')
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def fone(old, new):
    global fm
    assert fm.count(old) == 1, (fm.count(old), old[:100]); fm = fm.replace(old, new)
fone('    coord poss[9];\n', '    coord poss[9];\n    unsigned int nh_red = 0; /* v2.3c: window bits handled by the selection reduction */\n')
s0 = fm.index('        cnt = 0;\n        while (cand) {\n'); s1 = fm.index('        flag = ALLOW_U;\n', s0)
fm = fm[:s0] + '''#ifndef NH_MT2_TRACE
        if (appr != 0 && !(cand & 0x10U)
            && !(appr == 1 && !mtmp->mpeaceful && level.lflags.shortsighted && dist2(omx, omy, gx, gy) > (couldsee(omx, omy) ? 144 : 36))) {
            nh_red = cand; /* v2.3c: no candidate list; the choice is a reduction over these bits */
            cnt = __builtin_popcount(cand);
        } else
#endif
        {
''' + fm[s0:s1] + '        }\n' + fm[s1:]
l0 = fm.index('        for (i = 0; i < cnt; i++) {\n            nx = poss[i].x;\n')
red = '''        if (nh_red) { /* v2.3c: on-track draws in candidate order, then first-min / last-max of dist2 over the rest */
            unsigned int th = nh_red & trackmask, skip = 0, v, lm, e1, e2;
            int b, l1, l2, l;
            while (th) {
                unsigned int hits = 0;
                b = __builtin_ctz(th);
                th &= th - 1;
                nx = omx - 1 + b / 3;
                ny = omy - 1 + b % 3;
                mtrk = &mtmp->mtrack[0];
                for (j = 0; j < MTSZ; j++)
                    hits |= (unsigned int) ((j < jcnt) & (nx == mtrk[j].x) & (ny == mtrk[j].y)) << j;
                while (hits) {
                    j = __builtin_ctz(hits);
                    hits &= hits - 1;
                    if (rn2(4 * (cnt - j))) {
                        skip |= 1U << b;
                        break;
                    }
                }
            }
            v = nh_red & ~skip;
            if (v) {
                __m128i X = _mm_add_epi16(_mm_set1_epi16((short) (omx - 1 - gx)), _mm_load_si128((const __m128i *) nh_sel_dx));
                __m128i Y = _mm_add_epi16(_mm_set1_epi16((short) (omy - 1 - gy)), _mm_load_si128((const __m128i *) nh_sel_dy));
                __m128i D = _mm_add_epi16(_mm_mullo_epi16(X, X), _mm_mullo_epi16(Y, Y));
                __m128i LB = _mm_set_epi16(128, 64, 32, 16, 8, 4, 2, 1), VM, K1, K2;
                lm = (v & 0xFU) | ((v >> 1) & 0xF0U);
                VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                K1 = _mm_or_si128(_mm_and_si128(VM, D), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                K2 = _mm_or_si128(_mm_and_si128(VM, D), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                e1 = (unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, nh_hmin16(K1)));
                e2 = (unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, nh_hmax16(K2)));
                l1 = __builtin_ctz(e1) >> 1;
                l2 = (31 - __builtin_clz(e2)) >> 1;
                l = appr > 0 ? l1 : l2;
                b = nh_sel_bit[l];
                nix = (xchar) (omx - 1 + b / 3);
                niy = (xchar) (omy - 1 + b % 3);
                chi = __builtin_popcount(nh_red & ((1U << b) - 1U));
                info[chi] = 0L; /* a plain window sets no info bits (see the candidate list) */
                mmoved = 1;
            }
#ifdef NH_MT2_CG
            {
                unsigned int c = nh_red; int ri = 0, rmm = 0, rchi = -1, rnix = omx, rniy = omy, rnid = dist2(omx, omy, gx, gy);
                while (c) {
                    int bb = __builtin_ctz(c), x = omx - 1 + bb / 3, y = omy - 1 + bb % 3;
                    c &= c - 1;
                    if (!((skip >> bb) & 1U)) {
                        int nd = dist2(x, y, gx, gy), nr = nd < rnid;
                        if ((nr != (appr < 0)) | !rmm) { rnix = x; rniy = y; rnid = nd; rchi = ri; rmm = 1; }
                    }
                    ri++;
                }
                if (rnix != nix || rniy != niy || rchi != chi || rmm != mmoved)
                    fprintf(stderr, "SEL_ORACLE appr %d cand %x skip %x red %d,%d chi %d mm %d ref %d,%d chi %d mm %d\\n", appr, nh_red, skip, nix, niy, chi, mmoved, rnix, rniy, rchi, rmm);
            }
#endif
        } else
'''
fm = fm[:l0] + red + fm[l0:]
t = t[:a] + fm + t[b:]
p.write_text(t); print('v2.3c applied')
