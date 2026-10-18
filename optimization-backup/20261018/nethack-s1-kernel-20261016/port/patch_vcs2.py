"""vcs2: the could-see cache keeps 15 earlier hero positions besides the last one. view_from() output is a pure function of the
hero position and the opacity arrays (viz_clear, left_ptrs, right_ptrs; written only by dig_point, fill_point and vision_reset,
each of which bumps nh_vis_epoch, monotonic per context). Its bytes are 0 or COULD_SEE after get_unused_cs() zeroed the array,
so an entry is a 1680-bit map plus the row bounds. Leaving a position moves its byte entry into the bitmap entries (least
recently used one evicted); finding the new position there swaps it back instead of running view_from()."""
import sys
from pathlib import Path
s = Path(sys.argv[1])
def edit(rel, old, new):
    p = s / rel; t = p.read_text(); assert t.count(old) == 1, (rel, old[:70]); p.write_text(t.replace(old, new))
edit('include/nh_ctx_gen.h', '''int g_nh_vcs_x, g_nh_vcs_y, g_nh_vcs_valid; unsigned g_nh_vcs_epoch; /* v2.3e */''',
     '''int g_nh_vcs_x, g_nh_vcs_y, g_nh_vcs_valid; unsigned g_nh_vcs_epoch; /* v2.3e */
    unsigned long long g_nh_vcs2_key[15]; unsigned g_nh_vcs2_age[15], g_nh_vcs2_clock; unsigned char g_nh_vcs2_bits[15][ROWNO * COLNO / 8]; char g_nh_vcs2_rmin[15][ROWNO], g_nh_vcs2_rmax[15][ROWNO]; /* vcs2 */''')
edit('include/nh_ctx_gen.h', '''#define nh_vcs_epoch (nh_cur->g_nh_vcs_epoch)''', '''#define nh_vcs_epoch (nh_cur->g_nh_vcs_epoch)
#define nh_vcs2_key (nh_cur->g_nh_vcs2_key)
#define nh_vcs2_age (nh_cur->g_nh_vcs2_age)
#define nh_vcs2_clock (nh_cur->g_nh_vcs2_clock)
#define nh_vcs2_bits (nh_cur->g_nh_vcs2_bits)
#define nh_vcs2_rmin (nh_cur->g_nh_vcs2_rmin)
#define nh_vcs2_rmax (nh_cur->g_nh_vcs2_rmax)''')
edit('src/vision.c', '''/* hero-side and light-source inputs of vision_recalc(), folded into one word''', '''#include <immintrin.h>
/* vcs2: 1680 could-see bytes (0 or COULD_SEE) <-> 210 bytes of bits, row-major */
static void
nh_vcs2_pack(unsigned char *bits, const char *cs)
{
    int i;
#ifdef __AVX2__
    for (i = 0; i + 32 <= ROWNO * COLNO; i += 32) {
        unsigned int w = (unsigned int) _mm256_movemask_epi8(_mm256_cmpgt_epi8(_mm256_loadu_si256((const __m256i *) (cs + i)), _mm256_setzero_si256()));
        memcpy(bits + i / 8, &w, 4);
    }
#else
    i = 0;
#endif
    for (; i < ROWNO * COLNO; i += 8) {
        int k; unsigned int b = 0;
        for (k = 0; k < 8; k++) b |= (unsigned int) (cs[i + k] != 0) << k;
        bits[i / 8] = (unsigned char) b;
    }
}
static void
nh_vcs2_unpack(char *cs, const unsigned char *bits)
{
    int i;
#ifdef __AVX2__
    const __m256i spread = _mm256_setr_epi8(0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3);
    const __m256i sel = _mm256_set1_epi64x(0x8040201008040201LL), one = _mm256_set1_epi8(COULD_SEE);
    for (i = 0; i + 32 <= ROWNO * COLNO; i += 32) {
        unsigned int w;
        __m256i v;
        memcpy(&w, bits + i / 8, 4);
        v = _mm256_and_si256(_mm256_shuffle_epi8(_mm256_set1_epi32((int) w), spread), sel);
        _mm256_storeu_si256((__m256i *) (cs + i), _mm256_and_si256(_mm256_cmpeq_epi8(v, sel), one));
    }
#else
    i = 0;
#endif
    for (; i < ROWNO * COLNO; i++) cs[i] = (bits[i / 8] >> (i % 8)) & 1U ? COULD_SEE : 0;
}

/* hero-side and light-source inputs of vision_recalc(), folded into one word''')
edit('src/vision.c', '''            } else {
                view_from(u.uy, u.ux, next_array, next_rmin, next_rmax, 0,
                          (void FDECL((*), (int, int, genericptr_t))) 0,
                          (genericptr_t) 0);
                memcpy(nh_vcs, next_array[0], ROWNO * COLNO);''', '''            } else {
                unsigned long long k2 = (1ULL << 63) | ((unsigned long long) nh_vis_epoch << 16) | ((unsigned) u.uy << 8) | (unsigned) u.ux;
                unsigned int hit = 0;
                int vi, j;
                for (j = 0; j < 15; j++) hit |= (unsigned int) (nh_vcs2_key[j] == k2) << j;
                if (hit) { /* vcs2: an earlier position at this epoch */
                    vi = __builtin_ctz(hit);
                    nh_vcs2_unpack(next_array[0], nh_vcs2_bits[vi]);
                    memcpy(next_rmin, nh_vcs2_rmin[vi], ROWNO);
                    memcpy(next_rmax, nh_vcs2_rmax[vi], ROWNO);
#ifdef NH_MT2_CG
                    {
                        static char sc[ROWNO][COLNO], smin[ROWNO], smax[ROWNO]; static char *sr[ROWNO]; int r2;
                        for (r2 = 0; r2 < ROWNO; r2++) { sr[r2] = sc[r2]; smin[r2] = COLNO - 1; smax[r2] = 0; }
                        memset(sc, 0, sizeof sc);
                        view_from(u.uy, u.ux, sr, smin, smax, 0, (void FDECL((*), (int, int, genericptr_t))) 0, (genericptr_t) 0);
                        if (memcmp(sc, next_array[0], ROWNO * COLNO) || memcmp(smin, next_rmin, ROWNO) || memcmp(smax, next_rmax, ROWNO))
                            fprintf(stderr, "VCS2_ORACLE mismatch at %d,%d epoch %u\\n", u.ux, u.uy, nh_vis_epoch);
                    }
#endif
                } else {
                    unsigned int a = ~0U;
                    for (vi = 0, j = 0; j < 15; j++) if (nh_vcs2_age[j] < a) { a = nh_vcs2_age[j]; vi = j; } /* least recently used */
                    view_from(u.uy, u.ux, next_array, next_rmin, next_rmax, 0,
                              (void FDECL((*), (int, int, genericptr_t))) 0,
                              (genericptr_t) 0);
                }
                if (nh_vcs_valid && nh_vcs_epoch == nh_vis_epoch) { /* the position left behind takes slot vi */
                    nh_vcs2_pack(nh_vcs2_bits[vi], nh_vcs);
                    memcpy(nh_vcs2_rmin[vi], nh_vcs_rmin, ROWNO);
                    memcpy(nh_vcs2_rmax[vi], nh_vcs_rmax, ROWNO);
                    nh_vcs2_key[vi] = (1ULL << 63) | ((unsigned long long) nh_vcs_epoch << 16) | ((unsigned) nh_vcs_y << 8) | (unsigned) nh_vcs_x;
                    nh_vcs2_age[vi] = ++nh_vcs2_clock;
                } else if (hit)
                    nh_vcs2_key[vi] = 0;
                memcpy(nh_vcs, next_array[0], ROWNO * COLNO);''')
print('vcs2 applied')
