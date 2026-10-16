"""Packer item v2 (headers_pk2 = headers_p + PA + PC; PB dropped: +5.5K instructions/step for ~15 mispredicts): PA ray_target range tests as one unsigned-compare OR; PB the dirty-row
glyph scan classifies with masks over disjoint glyph ranges (mon < 1144, body 1144-1524, obj 1906-2358, cmap 2359-2454) and stores
obj_mem unconditionally (same final value); PC item-slot rows expand the candidate mask with SSE2 (rows are zero before; same bytes)."""
from pathlib import Path
p = Path('/puffertank/experiments/nethack-headroom-20261015/headers_pk2/source/ocean/nethack/nethack.h'); t = p.read_text()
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
