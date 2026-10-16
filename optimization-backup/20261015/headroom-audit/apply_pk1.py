"""Packer item (harness copy headers_pk = headers_p + these): PA ray_target range tests as one unsigned-compare OR; PB the dirty-row
glyph scan classifies with masks over disjoint glyph ranges (mon < 1144, body 1144-1524, obj 1906-2358, cmap 2359-2454) and stores
obj_mem unconditionally (same final value); PC item-slot rows expand the candidate mask with SSE2 (rows are zero before; same bytes)."""
from pathlib import Path
p = Path('/puffertank/experiments/nethack-headroom-20261015/headers_pk/source/ocean/nethack/nethack.h'); t = p.read_text()
def one(old, new):
    global t
    assert t.count(old) == 1, (t.count(old), old[:90]); t = t.replace(old, new)
one('''        int gl = env->glyphs[y * NH_COLS + x];
        if ((gl >= 0 && gl < NETHACK_NUMMONS)
            || (gl >= 762 && gl < 1144)
            || (gl >= 5589 && gl < 5595))
            return''', '''        int gl = env->glyphs[y * NH_COLS + x];
        if (((unsigned)gl < (unsigned)NETHACK_NUMMONS) | ((unsigned)(gl - 762) < 382u) | ((unsigned)(gl - 5589) < 6u)) // PA: one test
            return''')
one('''            for (int col = 0; col < NH_COLS; col++) {
                int cell = row * NH_COLS + col;
                int g = env->glyphs[cell];
                if (g >= NETHACK_GLYPH_CMAP_OFF && g < NETHACK_GLYPH_CMAP_OFF + 96) {
                    if (env->obj_mem[cell]) env->obj_mem[cell] = 0; // bare floor shown: no object here
                } else if (g >= NETHACK_GLYPH_OBJ_LO && g < NETHACK_GLYPH_OBJ_HI) {
                    unsigned short nv = (unsigned short)(g - NETHACK_GLYPH_OBJ_LO + 1);
                    if (env->obj_mem[cell] != nv) env->obj_mem[cell] = nv;
                } else if (g >= NETHACK_GLYPH_BODY_OFF && g < NETHACK_GLYPH_BODY_HI) {
                    unsigned short nv = (unsigned short)(g - NETHACK_GLYPH_BODY_OFF + 454);
                    if (env->obj_mem[cell] != nv) env->obj_mem[cell] = nv;
                } else if (g >= 0 && g < NETHACK_GLYPH_BODY_OFF) { // monsters, pets, detected and the hero
                    if (col < 64) mlo |= 1ull << col; else mhi |= 1ull << (col - 64);
                    // monster on top: obj_mem stays as last seen
                }
                if (env->obj_mem[cell]) { if (col < 64) ilo |= 1ull << col; else ihi |= 1ull << (col - 64); }
            }''', '''            for (int col = 0; col < NH_COLS; col++) { // PB: disjoint glyph ranges classified with masks, no per-cell branch
                int cell = row * NH_COLS + col;
                int g = env->glyphs[cell];
                unsigned int cm = 0u - ((unsigned)(g - NETHACK_GLYPH_CMAP_OFF) < 96u); // bare floor shown: no object here
                unsigned int ob = 0u - ((unsigned)(g - NETHACK_GLYPH_OBJ_LO) < (unsigned)(NETHACK_GLYPH_OBJ_HI - NETHACK_GLYPH_OBJ_LO));
                unsigned int bo = 0u - ((unsigned)(g - NETHACK_GLYPH_BODY_OFF) < (unsigned)(NETHACK_GLYPH_BODY_HI - NETHACK_GLYPH_BODY_OFF));
                unsigned long long mo = 0ull - (unsigned long long)((unsigned)g < (unsigned)NETHACK_GLYPH_BODY_OFF); // monsters, pets, detected, hero: obj_mem kept
                unsigned int nv = ((unsigned)(g - NETHACK_GLYPH_OBJ_LO + 1) & ob) | ((unsigned)(g - NETHACK_GLYPH_BODY_OFF + 454) & bo)
                                  | ((unsigned)env->obj_mem[cell] & ~(ob | bo | cm));
                env->obj_mem[cell] = (unsigned short)nv;
                unsigned long long b = 1ull << (col & 63), lo = 0ull - (unsigned long long)(col < 64), it = 0ull - (unsigned long long)(nv != 0);
                mlo |= b & lo & mo; mhi |= b & ~lo & mo;
                ilo |= b & lo & it; ihi |= b & ~lo & it;
            }''')
one('            for (unsigned long long c = cand; c; c &= c - 1) slots[__builtin_ctzll(c)] = 1;\n',
    '            nh_expand_bits(slots, cand, NETHACK_INV_SLOTS); // PC: rows are zero here; same bytes, no loop\n')
one('static void nethack_compute_mask(Nethack* env) {\n', '''#include <emmintrin.h>
// PC: dst[i] = (m >> i) & 1 for i < n (16 <= n <= 64), SSE2, overlapping tail store writes equal bytes
static inline void nh_expand_bits(unsigned char* dst, unsigned long long m, int n) {
    const __m128i sel = _mm_set_epi8(-128, 64, 32, 16, 8, 4, 2, 1, -128, 64, 32, 16, 8, 4, 2, 1), one = _mm_set1_epi8(1);
    int off = 0;
    for (;;) {
        unsigned int w = (unsigned int)(m >> off) & 0xFFFFu;
        __m128i v = _mm_unpacklo_epi64(_mm_set1_epi8((char)(w & 0xFFu)), _mm_set1_epi8((char)(w >> 8)));
        _mm_storeu_si128((__m128i*)(dst + off), _mm_and_si128(_mm_cmpeq_epi8(_mm_and_si128(v, sel), sel), one));
        if (off + 16 >= n) break;
        off = off + 32 <= n ? off + 16 : n - 16;
    }
}
static void nethack_compute_mask(Nethack* env) {
''')
p.write_text(t); print('packer PA+PB+PC applied')
