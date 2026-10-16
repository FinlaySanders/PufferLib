"""elig: the eligibility status test as one masked compare over the 32-byte window that holds every status byte (AVX2: one
load/and/xor/test; SSE2: two), and the species word indexed by mnum. Exact: the window masks are the probed per-byte masks
(bytes outside every probed field are masked out), so the result equals the 8-byte word loop's; mnum == data - mons for every
monster (set_mon_data and the restore/revive writers set both), checked by the CG oracle MT2_MNUM_MISMATCH."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
def one(old, new):
    global t
    assert t.count(old) == 1, (t.count(old), old[:90]); t = t.replace(old, new)
one('#include <emmintrin.h>\n', '#include <emmintrin.h>\n#ifdef __AVX2__\n#include <immintrin.h>\n#endif\n')
one('struct nh_mt2_ew { int n; unsigned off[8]; unsigned long long mask[8], want[8]; };',
    'struct nh_mt2_ew { int n, vec; unsigned off[8], base; unsigned long long mask[8], want[8];\n'
    '                   unsigned char vm[32] __attribute__((aligned(32))), vw[32] __attribute__((aligned(32))); }; /* elig: vector window */')
one('''    __atomic_store_n(&nh_mt2_ew_ready, 1, __ATOMIC_RELEASE);
}''', '''    { /* elig: every masked byte inside one 32-byte window -> the vector test */
        int lo = -1, hi = -1;
        for (off = 0; off < sizeof(struct monst); off++)
            if (mb[off]) { if (lo < 0) lo = (int) off; hi = (int) off; }
        if (lo >= 0 && hi - lo < 32 && sizeof(struct monst) >= 32) {
            unsigned base = (unsigned) lo + 32 <= sizeof(struct monst) ? (unsigned) lo : (unsigned) (sizeof(struct monst) - 32);
            memcpy(nh_mt2_ew.vm, mb + base, 32); memcpy(nh_mt2_ew.vw, wb + base, 32);
            nh_mt2_ew.base = base; nh_mt2_ew.vec = 1;
        }
    }
    __atomic_store_n(&nh_mt2_ew_ready, 1, __ATOMIC_RELEASE);
}''')
one('''    if (!__atomic_load_n(&nh_mt2_ew_ready, __ATOMIC_ACQUIRE)) pthread_once(&nh_mt2_ew_once, nh_mt2_ew_init);
    {
        unsigned long long bad = 0; /* v2.3d: every word, no early exit */''', '''    if (!__atomic_load_n(&nh_mt2_ew_ready, __ATOMIC_ACQUIRE)) pthread_once(&nh_mt2_ew_once, nh_mt2_ew_init);
    if (nh_mt2_ew.vec) { /* elig */
        const unsigned char *w = b + nh_mt2_ew.base;
#ifdef __AVX2__
        __m256i x = _mm256_xor_si256(_mm256_and_si256(_mm256_loadu_si256((const __m256i *) w), _mm256_load_si256((const __m256i *) nh_mt2_ew.vm)),
                                     _mm256_load_si256((const __m256i *) nh_mt2_ew.vw));
        return _mm256_testz_si256(x, x);
#else
        __m128i x0 = _mm_xor_si128(_mm_and_si128(_mm_loadu_si128((const __m128i *) w), _mm_load_si128((const __m128i *) nh_mt2_ew.vm)),
                                   _mm_load_si128((const __m128i *) nh_mt2_ew.vw));
        __m128i x1 = _mm_xor_si128(_mm_and_si128(_mm_loadu_si128((const __m128i *) (w + 16)), _mm_load_si128((const __m128i *) (nh_mt2_ew.vm + 16))),
                                   _mm_load_si128((const __m128i *) (nh_mt2_ew.vw + 16)));
        return _mm_movemask_epi8(_mm_cmpeq_epi8(_mm_or_si128(x0, x1), _mm_setzero_si128())) == 0xFFFF;
#endif
    }
    {
        unsigned long long bad = 0; /* v2.3d: every word, no early exit */''')
one('return mt2_status_ok(m) & (m != u.ustuck) & !(nh_spw[m->data - mons] & SPW_MT2_NOFAST) & !mt2_hero_bad()',
    'return mt2_status_ok(m) & (m != u.ustuck) & !(nh_spw[m->mnum] & SPW_MT2_NOFAST) & !mt2_hero_bad() /* elig: mnum */')
one('''    int slow = mt2_eligible_slow(m), fast = mt2_eligible_fast(m); /* census build: the original chain stays the authority */''',
    '''    int slow = mt2_eligible_slow(m), fast = mt2_eligible_fast(m); /* census build: the original chain stays the authority */
    if (m->mnum != (short) (m->data - mons)) fprintf(stderr, "MT2_MNUM_MISMATCH id%u mnum %d data %d\\n", m->m_id, m->mnum, (int) (m->data - mons));''')
a = t.index('\nm_move_fast(mtmp)\n')
old = '    unsigned long long spw = nh_spw[ptr - mons];\n'
assert t[a:].count(old) >= 1 and t[a:a + 2000].count(old) == 1
t = t[:a] + t[a:].replace(old, '    unsigned long long spw = nh_spw[mtmp->mnum]; /* elig: mnum */\n', 1)
p.write_text(t); print('elig applied')
