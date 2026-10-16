"""Packer PA + PC for any nethack.h of the C2 lineage (trainer header, harness header, headers_p): usage apply_pk_generic.py <nethack.h>.
PA: ray_target's monster/detected/warning glyph test as one OR of unsigned range compares (same predicate, no short-circuit branches).
PC: an item-slot row (zeroed by the memset just before) is filled from the 64-bit candidate mask with SSE2 stores (same bytes)."""
import sys
from pathlib import Path
p = Path(sys.argv[1]); t = p.read_text()
def one(old, new):
    global t
    assert t.count(old) == 1, (p, t.count(old), old[:80]); t = t.replace(old, new)
one('''        if ((gl >= 0 && gl < NETHACK_NUMMONS)
            || (gl >= 762 && gl < 1144)
            || (gl >= 5589 && gl < 5595))
            return''', '''        if (((unsigned)gl < (unsigned)NETHACK_NUMMONS) | ((unsigned)(gl - 762) < 382u) | ((unsigned)(gl - 5589) < 6u)) // PA: one test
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
p.write_text(t); print('PA+PC applied to', p)
