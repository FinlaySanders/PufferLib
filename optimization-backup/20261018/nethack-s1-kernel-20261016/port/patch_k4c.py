"""k4: the plain-window selection of the fast move as bench kernel 4 (bit-exact on 715,195 traced decisions incl. every draw):
early exits for no / one candidate, the four track entries in one SSE/AVX2 pass with per-candidate hits by one compare, the
selection reduction on the remaining bits, and no hero-distance test in the plain predicate (eligibility already requires
distmin > 1 and neither position changes before the window). Non-plain windows keep mfndpos and the original selection.
CG oracle K4_ORACLE: hero distance, track mask and hits against the scalar e1 loop, and the choice against the scalar reduction."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = t.index('\nm_move_fast(mtmp)\n'); b = t.index('\ndochug_fast(mtmp)\n'); fm = t[a:b]
def one(old, new):
    global fm
    assert fm.count(old) == 1, (fm.count(old), old[:90]); fm = fm.replace(old, new)
one('''    unsigned int nh_red = 0; /* v2.3c: window bits handled by the selection reduction */''',
    '''    unsigned int nh_red = 0; /* v2.3c: window bits handled by the selection reduction */
    int k4done = 0; /* k4: a plain window's selection already made */''')
one('''        plain = !bad && !((((cols[1].special & ~(cols[1].door & dmask)) | cols[1].gas) >> omy) & 1U) && !level.lflags.has_temple && !Sokoban
                && distmin(omx, omy, u.ux, u.uy) > 1 && distmin(omx, omy, mtmp->mux, mtmp->muy) > 1;''',
    '''        plain = !bad && !((((cols[1].special & ~(cols[1].door & dmask)) | cols[1].gas) >> omy) & 1U) && !level.lflags.has_temple && !Sokoban
                && distmin(omx, omy, mtmp->mux, mtmp->muy) > 1; /* k4: distmin to the hero > 1 since eligibility */
#ifdef NH_MT2_CG
        if (distmin(omx, omy, u.ux, u.uy) <= 1) fprintf(stderr, "K4_ORACLE hero adjacent at %d,%d\\n", omx, omy);
#endif''')
old_tail = '''#ifndef NH_MT2_TRACE
        if (appr != 0 && !(cand & 0x10U)
            && !(appr == 1 && !mtmp->mpeaceful && level.lflags.shortsighted && dist2(omx, omy, gx, gy) > (couldsee(omx, omy) ? 144 : 36))) {
            nh_red = cand; /* v2.3c: no candidate list; the choice is a reduction over these bits */
            cnt = __builtin_popcount(cand);
        } else
#endif
        {'''
new_tail = '''#ifndef NH_MT2_TRACE
        { /* k4 */
            int k4a = appr, best = -1;
            unsigned int v = cand;
            k4done = 1;
            cnt = __builtin_popcount(cand);
            if (level.lflags.shortsighted && k4a == 1 && !mtmp->mpeaceful && dist2(omx, omy, gx, gy) > (couldsee(omx, omy) ? 144 : 36))
                k4a = 0; /* k4c: the never-true level flag first (appr == 1 first mispredicted ~17 times per step) */
            if (cand && !k4a) { /* the original reservoir: one draw per candidate, in candidate order */
                unsigned int c;
                int k = 0;
                for (c = cand; c; c &= c - 1) { int bt = __builtin_ctz(c); k++; if (!rn2(k)) best = bt; }
            } else if (cand) {
                if (cnt > 1) { /* track entries j < min(MTSZ, cnt - 1); on-track candidates draw in candidate order, entries in order */
                    unsigned int th, tm;
#ifdef __AVX2__
                    unsigned long long mt;
                    __m128i D, in8, bits;
                    memcpy(&mt, &mtmp->mtrack[0], 8);
                    D = _mm_sub_epi8(_mm_cvtsi64_si128((long long) mt), _mm_set1_epi16((short) ((((omy - 1) & 0xff) << 8) | ((omx - 1) & 0xff))));
                    in8 = _mm_cmpeq_epi8(_mm_subs_epu8(D, _mm_set1_epi8(2)), _mm_setzero_si128());
                    bits = _mm_sllv_epi32(_mm_set1_epi32(1), _mm_cvtepu16_epi32(_mm_maddubs_epi16(D, _mm_set1_epi16(0x0103))));
                    bits = _mm_and_si128(bits, _mm_and_si128(_mm_cvtepi16_epi32(_mm_cmpeq_epi16(in8, _mm_set1_epi16(-1))),
                                                             _mm_load_si128((const __m128i *) nh_k4_lane[cnt - 1 < MTSZ ? cnt - 1 : MTSZ])));
                    {
                        __m128i t2 = _mm_or_si128(bits, _mm_shuffle_epi32(bits, _MM_SHUFFLE(1, 0, 3, 2)));
                        tm = (unsigned int) _mm_cvtsi128_si32(_mm_or_si128(t2, _mm_shuffle_epi32(t2, _MM_SHUFFLE(2, 3, 0, 1))));
                    }
#else
                    unsigned int pb[MTSZ];
                    int jj, jc = min(MTSZ, cnt - 1);
                    tm = 0;
                    for (jj = 0; jj < MTSZ; jj++) {
                        pb[jj] = nh_move_position_bit(omx, omy, mtmp->mtrack[jj].x, mtmp->mtrack[jj].y) & (0U - (unsigned int) (jj < jc));
                        tm |= pb[jj];
                    }
#endif
#ifdef NH_MT2_CG
                    {
                        unsigned int rtm = 0; int jj, jc = min(MTSZ, cnt - 1);
                        for (jj = 0; jj < jc; jj++) rtm |= nh_move_position_bit(omx, omy, mtmp->mtrack[jj].x, mtmp->mtrack[jj].y);
                        if (rtm != tm) fprintf(stderr, "K4_ORACLE track mask %x vs %x\\n", tm, rtm);
                    }
#endif
                    th = cand & tm;
                    while (th) {
                        unsigned int bb = th & (0U - th), hits;
#ifdef __AVX2__
                        hits = (unsigned int) _mm_movemask_ps(_mm_castsi128_ps(_mm_cmpeq_epi32(bits, _mm_set1_epi32((int) bb))));
#else
                        hits = (pb[0] == bb) | ((pb[1] == bb) << 1) | ((pb[2] == bb) << 2) | ((pb[3] == bb) << 3);
#endif
#ifdef NH_MT2_CG
                        {
                            unsigned int rh = 0; int jj, jc = min(MTSZ, cnt - 1);
                            for (jj = 0; jj < jc; jj++) rh |= (unsigned int) (nh_move_position_bit(omx, omy, mtmp->mtrack[jj].x, mtmp->mtrack[jj].y) == bb) << jj;
                            if (rh != hits) fprintf(stderr, "K4_ORACLE hits %x vs %x\\n", hits, rh);
                        }
#endif
                        th &= th - 1;
                        while (hits) {
                            int jh = __builtin_ctz(hits);
                            hits &= hits - 1;
                            if (rn2(4 * (cnt - jh))) { v &= ~bb; break; }
                        }
                    }
                }
                if (v & (v - 1)) { /* first minimum (approach) or last maximum (flee) of dist2 over the remaining bits */
                    __m128i X = _mm_add_epi16(_mm_set1_epi16((short) (omx - 1 - gx)), _mm_load_si128((const __m128i *) nh_sel_dx));
                    __m128i Y = _mm_add_epi16(_mm_set1_epi16((short) (omy - 1 - gy)), _mm_load_si128((const __m128i *) nh_sel_dy));
                    __m128i Dd = _mm_add_epi16(_mm_mullo_epi16(X, X), _mm_mullo_epi16(Y, Y));
                    __m128i LB = _mm_set_epi16(128, 64, 32, 16, 8, 4, 2, 1), VM;
                    unsigned int lm = (v & 0xFU) | ((v >> 1) & 0xF0U);
                    int l;
                    VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                    if (k4a > 0) {
                        __m128i K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                        l = __builtin_ctz((unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, nh_hmin16(K1)))) >> 1;
                    } else {
                        __m128i K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                        l = (31 - __builtin_clz((unsigned int) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, nh_hmax16(K2))))) >> 1;
                    }
                    best = nh_sel_bit[l];
                } else if (v)
                    best = __builtin_ctz(v);
#ifdef NH_MT2_CG
                {
                    unsigned int c = v; int rb = -1, rd = 0;
                    while (c) {
                        int bt = __builtin_ctz(c), nd = dist2(omx - 1 + bt / 3, omy - 1 + bt % 3, gx, gy);
                        c &= c - 1;
                        if (rb < 0 || (k4a > 0 ? nd < rd : nd >= rd)) { rb = bt; rd = nd; }
                    }
                    if (rb != best) fprintf(stderr, "K4_ORACLE choice %d vs %d (cand %x v %x appr %d)\\n", best, rb, cand, v, k4a);
                }
#endif
            }
            if (best >= 0) {
                nix = (xchar) (omx - 1 + best / 3);
                niy = (xchar) (omy - 1 + best % 3);
                chi = __builtin_popcount(cand & ((1U << best) - 1U));
                info[chi] = 0L;
                mmoved = 1;
            }
        }
        if (0)
#endif
        {'''
one(old_tail, new_tail)
one('''    {
        register int i, j, nx, ny, nearer;''', '''    if (!k4done) {
        register int i, j, nx, ny, nearer;''')
t = t[:a] + fm + t[b:]
old = '''static int
m_move_fast(mtmp)'''
assert t.count(old) == 1
t = t.replace(old, '''static const unsigned int nh_k4_lane[5][4] __attribute__((aligned(16))) = { /* k4: track entries j < min(MTSZ, cnt - 1) */
    { 0, 0, 0, 0 }, { ~0U, 0, 0, 0 }, { ~0U, ~0U, 0, 0 }, { ~0U, ~0U, ~0U, 0 }, { ~0U, ~0U, ~0U, ~0U } };
''' + old)
p.write_text(t)
print('k4c applied')
