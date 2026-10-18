"""bt: the k4 track draws without branches. With at least MTSZ values left in the core ISAAC64 buffer, the up to MTSZ
(candidate, track entry) hit pairs are ordered by (candidate bit, entry) and each draw is a load plus a conditional index
step; rn2(4k) != 0 is an exact divisibility test (low bits and an odd-inverse multiply). Otherwise the original loop.
CG builds run the original loop as the authority and report BT_ORACLE on any difference in the survivors or the index."""
import sys
from pathlib import Path
p = Path(sys.argv[1]) / 'src/monmove.c'; t = p.read_text()
a = 'static const unsigned int nh_k4_lane[5][4] __attribute__((aligned(16))) = {'
assert t.count(a) == 1
t = t.replace(a, '''static const struct { unsigned int s; unsigned long long inv, lim; } nh_bt_div[10] = { /* bt: x = 4k divides v <=> low s bits 0 and (v >> s) * inv <= lim */
    { 2, 1ULL, ~0ULL }, { 2, 1ULL, ~0ULL }, { 3, 1ULL, ~0ULL }, { 2, 0xaaaaaaaaaaaaaaabULL, 0x5555555555555555ULL },
    { 4, 1ULL, ~0ULL }, { 2, 0xcccccccccccccccdULL, 0x3333333333333333ULL }, { 3, 0xaaaaaaaaaaaaaaabULL, 0x5555555555555555ULL },
    { 2, 0x6db6db6db6db6db7ULL, 0x2492492492492492ULL }, { 5, 1ULL, ~0ULL }, { 2, 0x8e38e38e38e38e39ULL, 0x1c71c71c71c71c71ULL } };
''' + a)
b = '''                    th = cand & tm;
                    while (th) {
'''
assert t.count(b) == 1
t = t.replace(b, '''                    th = cand & tm;
                    {
                    isaac64_ctx *bt_rs = &nh_cur->g_rnd_c_rng_state[0];
                    unsigned int bt_fast = bt_rs->n >= MTSZ, bt_v = v, bt_n = bt_rs->n;
                    if (bt_fast) { /* bt */
                        unsigned int L[4], K[4], ex = 0, k, n = bt_rs->n, lo, hi;
                        _mm_storeu_si128((__m128i *) L, bits);
                        for (k = 0; k < 4; k++) {
                            unsigned int hb = L[k] & cand, z = 0U - (unsigned int) (hb == 0);
                            K[k] = ((((unsigned int) _tzcnt_u32(hb) << 2) | k) & ~z) | (0xFFU & z);
                        }
#define BT_CX(i, j) (lo = K[i] < K[j] ? K[i] : K[j], hi = K[i] < K[j] ? K[j] : K[i], K[i] = lo, K[j] = hi)
                        BT_CX(0, 1); BT_CX(2, 3); BT_CX(0, 2); BT_CX(1, 3); BT_CX(1, 2);
#undef BT_CX
                        for (k = 0; k < 4; k++) {
                            unsigned int key = K[k], b = (key >> 2) & 15U, valid = (unsigned int) (key != 0xFFU), mv = 0U - valid;
                            unsigned int need = valid & ~(ex >> b) & 1U;
                            unsigned int x4 = (((unsigned int) cnt - (key & 3U)) & mv) | (1U & ~mv);
                            unsigned long long val = bt_rs->r[n - 1];
                            unsigned int nz = (unsigned int) ((val & ((1ULL << nh_bt_div[x4].s) - 1ULL)) != 0)
                                              | (unsigned int) (((val >> nh_bt_div[x4].s) * nh_bt_div[x4].inv) > nh_bt_div[x4].lim);
                            ex |= (need & nz) << b;
                            n -= need;
                        }
                        bt_v = v & ~ex; bt_n = n;
#ifndef NH_MT2_CG
                        bt_rs->n = n; v = bt_v; th = 0;
#endif
                    }
                    while (th) {
''')
c = '''                            if (rn2(4 * (cnt - jh))) { v &= ~bb; break; }
                        }
                    }
'''
assert t.count(c) == 1
t = t.replace(c, c + '''#ifdef NH_MT2_CG
                    if (bt_fast && (bt_v != v || bt_n != bt_rs->n))
                        fprintf(stderr, "BT_ORACLE v %x/%x n %u/%u cand %x cnt %d\\n", bt_v, v, bt_n, bt_rs->n, cand, cnt);
#endif
                    }
''')
p.write_text(t)
print('bt applied')
