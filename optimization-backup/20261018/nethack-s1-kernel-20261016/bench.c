/* S1a offline bench, slice 1: movement window + selection of the fast move, from recorded inputs (kt16.bin).
   ref = transcription of the v2.4a engine code; k1 = kernel. Both are checked against the recorded outputs and draws, then timed. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <x86intrin.h>
#include "nh_ktrace.h"
#define D_BROKEN 1
#define D_CLOSED 4
#define D_LOCKED 8
#define MTSZ 4

struct out { int cnt, chi, nix, niy, mm, nd; };
static const struct nh_kt_rec *cur; static int dk, bad_draw;
static inline int rn2s(int n)
{
    if (dk >= cur->ndraws || dk >= NH_KT_MAXDRAW || cur->drawn[dk] != n) { bad_draw = 1; dk++; return 0; }
    return cur->drawr[dk++];
}
static inline unsigned nb(unsigned l, unsigned m, unsigned r, int y)
{
    return ((((l << 1) >> y) & 7U) | ((((m << 1) >> y) & 7U) << 3) | ((((r << 1) >> y) & 7U) << 6)) & 0x1efU;
}
static inline unsigned long long nb2(unsigned long long l, unsigned long long m, unsigned long long r, int y)
{
    const unsigned long long k = 7ULL | (7ULL << 32);
    return ((((l << 1) >> y) & k) | ((((m << 1) >> y) & k) << 3) | ((((r << 1) >> y) & k) << 6)) & (0x1efULL | (0x1efULL << 32));
}
static inline unsigned posbit(int x, int y, int px, int py)
{
    unsigned dx = (unsigned) (px - x + 1), dy = (unsigned) (py - y + 1), in = (dx < 3U) & (dy < 3U);
    return (1U << ((3U * dx + dy) & 31U)) & (0U - in);
}
static inline int d2(int a, int b, int c, int d) { return (a - c) * (a - c) + (b - d) * (b - d); }
static inline int dmin(int a, int b, int c, int d) { int x = abs(a - c), y = abs(b - d); return x > y ? x : y; }

/* ---------------- ref: the v2.4a engine statements, in the engine's order ---------------- */
static int ref(const struct nh_kt_rec *r, struct out *o)
{
    int omx = r->omx, omy = r->omy, gx = r->gx, gy = r->gy, appr = r->appr, f = r->kflags;
    unsigned bad, door_n, origin_door, cand, nh_red = 0;
    int cnt, chi = -1, nix = omx, niy = omy, mmoved = 0, chcnt = 0, plain;
    unsigned char cb[9];
    {
        unsigned long long p0, p1, p2, bd;
        memcpy(&p0, &r->col[0][2], 8); memcpy(&p1, &r->col[1][2], 8); memcpy(&p2, &r->col[2][2], 8);
        bd = nb2(p0, p1, p2, omy); bad = (unsigned) bd; door_n = (unsigned) (bd >> 32);
        origin_door = (r->col[1][3] >> omy) & 1U;
        plain = !bad && !((((r->ospecial & ~r->col[1][3]) | r->ogas) >> omy) & 1U) && !(f & KT_TEMPLE) && !(f & KT_SOKOBAN)
                && dmin(omx, omy, r->ux, r->uy) > 1 && dmin(omx, omy, r->mux, r->muy) > 1;
    }
    if (!plain) return 0;
    {
        unsigned long long p0, p1, p2, nw;
        memcpy(&p0, &r->col[0][0], 8); memcpy(&p1, &r->col[1][0], 8); memcpy(&p2, &r->col[2][0], 8);
        nw = nb2(p0, p1, p2, omy);
        unsigned nonrock_n = (unsigned) nw, occ = (unsigned) (nw >> 32);
        cand = nonrock_n & ~occ;
        if (cand & door_n) {
            unsigned dbits = cand & door_n;
            if (!(f & KT_AMORPHOUS) && !(f & KT_DOORBUSTER)) {
                while (dbits) {
                    int b = __builtin_ctz(dbits), dm;
                    dbits &= dbits - 1;
                    dm = r->rmf[b];
                    if (dm & D_LOCKED) { if (!(f & KT_CANUNLOCK)) { cand &= ~(1U << b); continue; } }
                    if ((dm & D_CLOSED) && !(f & KT_CANOPEN)) cand &= ~(1U << b);
                }
            }
        }
        cand &= (f & KT_NODIAG) ? 0x0aaU : 0x1ffU;
        if ((cand & 0x145U) & ((0U - origin_door) | door_n)) {
            unsigned dbits = cand & 0x145U;
            int rogue = (f & KT_ROGUE) != 0, odm = origin_door ? (r->rmf[4] & ~D_BROKEN) : 0;
            while (dbits) {
                int b = __builtin_ctz(dbits), isdoor = (door_n >> b) & 1U;
                dbits &= dbits - 1;
                if (odm || (isdoor && (r->rmf[b] & ~D_BROKEN)) || ((origin_door || isdoor) && rogue)) cand &= ~(1U << b);
            }
        }
        if (cand & 0x145U) {
            unsigned R = ~nonrock_n & 0xAAU, O = occ & 0xAAU;
            unsigned sq = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
            unsigned wn = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
            if ((cand & sq) && (f & KT_CANTSQUEEZE)) cand &= ~sq;
            wn &= cand;
            while (wn) {
                int b = __builtin_ctz(wn);
                wn &= wn - 1;
                if ((r->wc >> (b == 0 ? 0 : b == 2 ? 1 : b == 6 ? 2 : 3)) & 1) cand &= ~(1U << b);
            }
        }
        if (appr != 0 && !(appr == 1 && !(f & KT_PEACEFUL) && (f & KT_SHORTSIGHTED) && d2(omx, omy, gx, gy) > ((f & KT_COULDSEE) ? 144 : 36))) {
            nh_red = cand; cnt = __builtin_popcount(cand);
        } else {
            cnt = 0;
            while (cand) { int b = __builtin_ctz(cand); cand &= cand - 1; cb[cnt++] = (unsigned char) b; }
        }
    }
    {
        int i, j, jcnt = cnt - 1 < MTSZ ? cnt - 1 : MTSZ, nidist;
        unsigned trackmask = 0; unsigned char jm[10] = { 0 };
        for (j = 0; j < MTSZ; j++) {
            unsigned pb = posbit(omx, omy, r->mtrack[2 * j], r->mtrack[2 * j + 1]) & (0U - (unsigned) (j < jcnt));
            trackmask |= pb; jm[__builtin_ctz(pb | 0x200U)] |= (unsigned char) (1U << j);
        }
        nidist = d2(nix, niy, gx, gy);
        if (!(f & KT_PEACEFUL) && (f & KT_SHORTSIGHTED) && nidist > ((f & KT_COULDSEE) ? 144 : 36) && appr == 1) appr = 0;
        if (nh_red) {
            unsigned th = nh_red & trackmask, skip = 0, v;
            while (th) {
                int b = __builtin_ctz(th); unsigned hits = jm[b];
                th &= th - 1;
                while (hits) { j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { skip |= 1U << b; break; } }
            }
            v = nh_red & ~skip;
            if (v) {
                int best = -1, bd = 0;
                for (unsigned c = v; c; c &= c - 1) {
                    int b = __builtin_ctz(c), nd = d2(omx - 1 + b / 3, omy - 1 + b % 3, gx, gy);
                    if (best < 0 || (appr > 0 ? nd < bd : nd >= bd)) { best = b; bd = nd; }
                }
                nix = omx - 1 + best / 3; niy = omy - 1 + best % 3; chi = __builtin_popcount(nh_red & ((1U << best) - 1U)); mmoved = 1;
            }
        } else
            for (i = 0; i < cnt; i++) {
                int b = cb[i], nx = omx - 1 + b / 3, ny = omy - 1 + b % 3, ndist, nearer, take, m;
                if (appr != 0 && (trackmask & (1U << b))) {
                    unsigned hits = jm[b]; int sk = 0;
                    while (hits) { j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { sk = 1; break; } }
                    if (sk) continue;
                }
                ndist = d2(nx, ny, gx, gy); nearer = ndist < nidist;
                take = appr ? ((nearer != (appr < 0)) | !mmoved) : (!rn2s(++chcnt) | !mmoved);
                m = -take;
                nix = (nx & m) | (nix & ~m); niy = (ny & m) | (niy & ~m); nidist = (ndist & m) | (nidist & ~m); chi = (i & m) | (chi & ~m);
                mmoved |= take;
            }
    }
    o->cnt = cnt; o->chi = chi; o->nix = nix; o->niy = niy; o->mm = mmoved;
    return 1;
}

/* ---------------- k1: the same decision, restructured ---------------- */
static const unsigned char k_wcbit[4] = { 0, 2, 6, 8 };
static int k1(const struct nh_kt_rec *r, struct out *o)
{
    const int omx = r->omx, omy = r->omy, gx = r->gx, gy = r->gy, f = r->kflags;
    unsigned long long q0, q1, q2, w0, w1, w2, bd, nw;
    unsigned bad, door_n, nonrock_n, occ, cand, origin_door;
    memcpy(&q0, &r->col[0][0], 8); memcpy(&w0, &r->col[0][2], 8);
    memcpy(&q1, &r->col[1][0], 8); memcpy(&w1, &r->col[1][2], 8);
    memcpy(&q2, &r->col[2][0], 8); memcpy(&w2, &r->col[2][2], 8);
    bd = nb2(w0, w1, w2, omy); nw = nb2(q0, q1, q2, omy);
    bad = (unsigned) bd; door_n = (unsigned) (bd >> 32); nonrock_n = (unsigned) nw; occ = (unsigned) (nw >> 32);
    origin_door = (r->col[1][3] >> omy) & 1U;
    {
        int ax = abs(omx - r->ux), ay = abs(omy - r->uy), bx = abs(omx - r->mux), by = abs(omy - r->muy);
        unsigned noplain = bad | ((((r->ospecial & ~r->col[1][3]) | r->ogas) >> omy) & 1U) | (f & (KT_TEMPLE | KT_SOKOBAN))
                           | ((ax | ay) <= 1 || (ax <= 1 && ay <= 1)) | (bx <= 1 && by <= 1);
        if (noplain) return 0;
    }
    cand = nonrock_n & ~occ;
    if (__builtin_expect(cand & door_n, 0) && !(f & (KT_AMORPHOUS | KT_DOORBUSTER))) {
        unsigned dbits = cand & door_n;
        while (dbits) {
            int b = __builtin_ctz(dbits), dm = r->rmf[b];
            dbits &= dbits - 1;
            if ((dm & D_LOCKED) ? !(f & KT_CANUNLOCK) : ((dm & D_CLOSED) && !(f & KT_CANOPEN))) cand &= ~(1U << b);
        }
    }
    cand &= (f & KT_NODIAG) ? 0x0aaU : 0x1ffU;
    if (__builtin_expect((cand & 0x145U) & ((0U - origin_door) | door_n), 0)) {
        unsigned dbits = cand & 0x145U;
        int rogue = (f & KT_ROGUE) != 0, odm = origin_door ? (r->rmf[4] & ~D_BROKEN) : 0;
        while (dbits) {
            int b = __builtin_ctz(dbits), isdoor = (door_n >> b) & 1U;
            dbits &= dbits - 1;
            if (odm || (isdoor && (r->rmf[b] & ~D_BROKEN)) || ((origin_door || isdoor) && rogue)) cand &= ~(1U << b);
        }
    }
    {
        unsigned R = ~nonrock_n & 0xAAU, O = occ & 0xAAU, wc = r->wc;
        unsigned sq = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
        unsigned wn = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
        unsigned wcm = (wc & 1U) | ((wc & 2U) << 1) | ((wc & 4U) << 4) | ((wc & 8U) << 5); /* worm_cross results on bits 0,2,6,8 */
        cand &= ~(sq & (0U - (unsigned) ((f & KT_CANTSQUEEZE) != 0)));
        cand &= ~(wn & wcm);
    }
    {
        int cnt = __builtin_popcount(cand), appr = r->appr, chi = -1, nix = omx, niy = omy, mm = 0;
        int far = !(f & KT_PEACEFUL) && (f & KT_SHORTSIGHTED) && ((omx - gx) * (omx - gx) + (omy - gy) * (omy - gy)) > ((f & KT_COULDSEE) ? 144 : 36);
        if (appr == 1 && far) appr = 0;
        if (appr) {
            int jcnt = cnt - 1 < MTSZ ? cnt - 1 : MTSZ, j;
            unsigned trackmask = 0, skip = 0, v, th;
            unsigned char jm[10] = { 0 };
            for (j = 0; j < MTSZ; j++) {
                unsigned pb = posbit(omx, omy, r->mtrack[2 * j], r->mtrack[2 * j + 1]) & (0U - (unsigned) (j < jcnt));
                trackmask |= pb; jm[__builtin_ctz(pb | 0x200U)] |= (unsigned char) (1U << j);
            }
            th = cand & trackmask;
            while (th) {
                int b = __builtin_ctz(th); unsigned hits = jm[b];
                th &= th - 1;
                while (hits) { j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { skip |= 1U << b; break; } }
            }
            v = cand & ~skip;
            if (v) {
                /* dist2 of the nine cells: dx in -1..1 (x-major), dy in -1..1; first minimum / last maximum over v */
                int ex = omx - 1 - gx, ey = omy - 1 - gy, best = 0, bdv = appr > 0 ? 0x7fffffff : -1, b;
                for (b = 0; b < 9; b++) {
                    int x = ex + b / 3, y = ey + b % 3, nd = x * x + y * y, in = (v >> b) & 1;
                    int t = in & (appr > 0 ? nd < bdv : nd >= bdv);
                    best = t ? b : best; bdv = t ? nd : bdv;
                }
                nix = omx - 1 + best / 3; niy = omy - 1 + best % 3; chi = __builtin_popcount(cand & ((1U << best) - 1U)); mm = 1;
            }
        } else if (cnt) {
            int k = 0, best = 0; unsigned c;
            for (c = cand; c; c &= c - 1) { int b = __builtin_ctz(c); k++; if (!rn2s(k)) best = b; }
            nix = omx - 1 + best / 3; niy = omy - 1 + best % 3; chi = __builtin_popcount(cand & ((1U << best) - 1U)); mm = 1;
        }
        o->cnt = cnt; o->chi = chi; o->nix = nix; o->niy = niy; o->mm = mm;
    }
    return 1;
}


/* ---------------- k2: common cases first (no candidate 21%, one candidate 21%), lazy track hits, vector min/max ---------------- */
static const short k_dx[8] __attribute__((aligned(16))) = { 0, 0, 0, 1, 1, 2, 2, 2 };
static const short k_dy[8] __attribute__((aligned(16))) = { 0, 1, 2, 0, 2, 0, 1, 2 };
static const unsigned char k_bit[8] = { 0, 1, 2, 3, 5, 6, 7, 8 };
static inline __m128i hmin16(__m128i x)
{
    x = _mm_min_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(1, 0, 3, 2)));
    x = _mm_min_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(2, 3, 0, 1)));
    return _mm_min_epi16(x, _mm_shufflehi_epi16(_mm_shufflelo_epi16(x, _MM_SHUFFLE(2, 3, 0, 1)), _MM_SHUFFLE(2, 3, 0, 1)));
}
static inline __m128i hmax16(__m128i x)
{
    x = _mm_max_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(1, 0, 3, 2)));
    x = _mm_max_epi16(x, _mm_shuffle_epi32(x, _MM_SHUFFLE(2, 3, 0, 1)));
    return _mm_max_epi16(x, _mm_shufflehi_epi16(_mm_shufflelo_epi16(x, _MM_SHUFFLE(2, 3, 0, 1)), _MM_SHUFFLE(2, 3, 0, 1)));
}
static int k2(const struct nh_kt_rec *r, struct out *o)
{
    const int omx = r->omx, omy = r->omy, f = r->kflags;
    unsigned long long q0, q1, q2, w0, w1, w2, bd, nw;
    unsigned door_n, nonrock_n, occ, cand, origin_door;
    int cnt, best;
    memcpy(&q0, &r->col[0][0], 8); memcpy(&w0, &r->col[0][2], 8);
    memcpy(&q1, &r->col[1][0], 8); memcpy(&w1, &r->col[1][2], 8);
    memcpy(&q2, &r->col[2][0], 8); memcpy(&w2, &r->col[2][2], 8);
    bd = nb2(w0, w1, w2, omy);
    origin_door = (r->col[1][3] >> omy) & 1U;
    {
        int ax = abs(omx - r->ux), ay = abs(omy - r->uy), bx = abs(omx - r->mux), by = abs(omy - r->muy);
        if ((unsigned) bd | ((((r->ospecial & ~r->col[1][3]) | r->ogas) >> omy) & 1U) | (f & (KT_TEMPLE | KT_SOKOBAN))
            | (ax <= 1 && ay <= 1) | (bx <= 1 && by <= 1))
            return 0;
    }
    door_n = (unsigned) (bd >> 32);
    nw = nb2(q0, q1, q2, omy); nonrock_n = (unsigned) nw; occ = (unsigned) (nw >> 32);
    cand = nonrock_n & ~occ;
    if (cand & door_n) {
        if (!(f & (KT_AMORPHOUS | KT_DOORBUSTER))) {
            unsigned dbits = cand & door_n;
            while (dbits) {
                int b = __builtin_ctz(dbits), dm = r->rmf[b];
                dbits &= dbits - 1;
                if ((dm & D_LOCKED) ? !(f & KT_CANUNLOCK) : ((dm & D_CLOSED) && !(f & KT_CANOPEN))) cand &= ~(1U << b);
            }
        }
    }
    if (f & KT_NODIAG) cand &= 0x0aaU;
    if ((cand & 0x145U) & ((0U - origin_door) | door_n)) {
        unsigned dbits = cand & 0x145U;
        int rogue = (f & KT_ROGUE) != 0, odm = origin_door ? (r->rmf[4] & ~D_BROKEN) : 0;
        while (dbits) {
            int b = __builtin_ctz(dbits), isdoor = (door_n >> b) & 1U;
            dbits &= dbits - 1;
            if (odm || (isdoor && (r->rmf[b] & ~D_BROKEN)) || ((origin_door || isdoor) && rogue)) cand &= ~(1U << b);
        }
    }
    if (__builtin_expect((f & KT_CANTSQUEEZE) | r->wc, 0)) {
        unsigned R = ~nonrock_n & 0xAAU, O = occ & 0xAAU, wc = r->wc;
        unsigned sq = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
        unsigned wn = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
        unsigned wcm = (wc & 1U) | ((wc & 2U) << 1) | ((wc & 4U) << 4) | ((wc & 8U) << 5);
        if (f & KT_CANTSQUEEZE) cand &= ~sq;
        cand &= ~(wn & wcm);
    }
    o->cnt = cnt = __builtin_popcount(cand);
    if (!cand) { o->chi = -1; o->nix = omx; o->niy = omy; o->mm = 0; return 1; }
    {
        int appr = r->appr;
        if (__builtin_expect(f & KT_SHORTSIGHTED, 0) && appr == 1 && !(f & KT_PEACEFUL)
            && (omx - r->gx) * (omx - r->gx) + (omy - r->gy) * (omy - r->gy) > ((f & KT_COULDSEE) ? 144 : 36))
            appr = 0;
        if (!appr) { /* reservoir: one draw per candidate */
            int k = 0; unsigned c;
            best = 0;
            for (c = cand; c; c &= c - 1) { int b = __builtin_ctz(c); k++; if (!rn2s(k)) best = b; }
        } else {
            unsigned v = cand;
            if (cnt > 1) { /* track entries j < min(4, cnt - 1) */
                int jcnt = cnt - 1 < MTSZ ? cnt - 1 : MTSZ, j;
                unsigned pb[MTSZ], tm = 0, th;
                for (j = 0; j < MTSZ; j++) { pb[j] = posbit(omx, omy, r->mtrack[2 * j], r->mtrack[2 * j + 1]) & (0U - (unsigned) (j < jcnt)); tm |= pb[j]; }
                th = cand & tm;
                while (th) {
                    unsigned bb = th & (0U - th), hits = (pb[0] == bb) | ((pb[1] == bb) << 1) | ((pb[2] == bb) << 2) | ((pb[3] == bb) << 3);
                    th &= th - 1;
                    while (hits) { j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { v &= ~bb; break; } }
                }
                if (!v) { o->chi = -1; o->nix = omx; o->niy = omy; o->mm = 0; return 1; }
            }
            if (!(v & (v - 1))) best = __builtin_ctz(v);
            else {
                __m128i X = _mm_add_epi16(_mm_set1_epi16((short) (omx - 1 - r->gx)), _mm_load_si128((const __m128i *) k_dx));
                __m128i Y = _mm_add_epi16(_mm_set1_epi16((short) (omy - 1 - r->gy)), _mm_load_si128((const __m128i *) k_dy));
                __m128i Dd = _mm_add_epi16(_mm_mullo_epi16(X, X), _mm_mullo_epi16(Y, Y));
                __m128i LB = _mm_set_epi16(128, 64, 32, 16, 8, 4, 2, 1);
                unsigned lm = (v & 0xFU) | ((v >> 1) & 0xF0U);
                __m128i VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                int l;
                if (appr > 0) {
                    __m128i K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                    l = __builtin_ctz((unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, hmin16(K1)))) >> 1;
                } else {
                    __m128i K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                    l = (31 - __builtin_clz((unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, hmax16(K2))))) >> 1;
                }
                best = k_bit[l];
            }
        }
    }
    o->nix = omx - 1 + best / 3; o->niy = omy - 1 + best % 3; o->chi = __builtin_popcount(cand & ((1U << best) - 1U)); o->mm = 1;
    return 1;
}


/* ---------------- k3: k2 with unsigned-range distance tests, table track positions, table outputs ---------------- */
static const signed char k_offx[9] = { -1, -1, -1, 0, 0, 0, 1, 1, 1 }, k_offy[9] = { -1, 0, 1, -1, 0, 1, -1, 0, 1 };
static inline int k3(const struct nh_kt_rec *r, struct out *o)
{
    const int omx = r->omx, omy = r->omy, f = r->kflags;
    unsigned long long q0, q1, q2, w0, w1, w2, bd, nw;
    unsigned door_n, nonrock_n, occ, cand, origin_door;
    int cnt, best;
    memcpy(&q0, &r->col[0][0], 8); memcpy(&w0, &r->col[0][2], 8);
    memcpy(&q1, &r->col[1][0], 8); memcpy(&w1, &r->col[1][2], 8);
    memcpy(&q2, &r->col[2][0], 8); memcpy(&w2, &r->col[2][2], 8);
    bd = nb2(w0, w1, w2, omy);
    origin_door = (r->col[1][3] >> omy) & 1U;
    if ((unsigned) bd | ((((r->ospecial & ~r->col[1][3]) | r->ogas) >> omy) & 1U) | (f & (KT_TEMPLE | KT_SOKOBAN))
        | (((unsigned) (omx - r->ux + 1) <= 2U) & ((unsigned) (omy - r->uy + 1) <= 2U))
        | (((unsigned) (omx - r->mux + 1) <= 2U) & ((unsigned) (omy - r->muy + 1) <= 2U)))
        return 0;
    door_n = (unsigned) (bd >> 32);
    nw = nb2(q0, q1, q2, omy); nonrock_n = (unsigned) nw; occ = (unsigned) (nw >> 32);
    cand = nonrock_n & ~occ;
    if (cand & door_n) {
        if (!(f & (KT_AMORPHOUS | KT_DOORBUSTER))) {
            unsigned dbits = cand & door_n;
            while (dbits) {
                int b = __builtin_ctz(dbits), dm = r->rmf[b];
                dbits &= dbits - 1;
                if ((dm & D_LOCKED) ? !(f & KT_CANUNLOCK) : ((dm & D_CLOSED) && !(f & KT_CANOPEN))) cand &= ~(1U << b);
            }
        }
    }
    if (f & KT_NODIAG) cand &= 0x0aaU;
    if ((cand & 0x145U) & ((0U - origin_door) | door_n)) {
        unsigned dbits = cand & 0x145U;
        int rogue = (f & KT_ROGUE) != 0, odm = origin_door ? (r->rmf[4] & ~D_BROKEN) : 0;
        while (dbits) {
            int b = __builtin_ctz(dbits), isdoor = (door_n >> b) & 1U;
            dbits &= dbits - 1;
            if (odm || (isdoor && (r->rmf[b] & ~D_BROKEN)) || ((origin_door || isdoor) && rogue)) cand &= ~(1U << b);
        }
    }
    if (__builtin_expect((f & KT_CANTSQUEEZE) | r->wc, 0)) {
        unsigned R = ~nonrock_n & 0xAAU, O = occ & 0xAAU, wc = r->wc;
        unsigned sq = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
        unsigned wn = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
        unsigned wcm = (wc & 1U) | ((wc & 2U) << 1) | ((wc & 4U) << 4) | ((wc & 8U) << 5);
        if (f & KT_CANTSQUEEZE) cand &= ~sq;
        cand &= ~(wn & wcm);
    }
    o->cnt = cnt = __builtin_popcount(cand);
    if (!cand) { o->chi = -1; o->nix = omx; o->niy = omy; o->mm = 0; return 1; }
    {
        int appr = r->appr;
        if (__builtin_expect(f & KT_SHORTSIGHTED, 0) && appr == 1 && !(f & KT_PEACEFUL)
            && (omx - r->gx) * (omx - r->gx) + (omy - r->gy) * (omy - r->gy) > ((f & KT_COULDSEE) ? 144 : 36))
            appr = 0;
        if (!appr) {
            int k = 0; unsigned c;
            best = 0;
            for (c = cand; c; c &= c - 1) { int b = __builtin_ctz(c); k++; if (!rn2s(k)) best = b; }
        } else {
            unsigned v = cand;
            if (cnt > 1) {
                int jcnt = cnt - 1 < MTSZ ? cnt - 1 : MTSZ, j;
                unsigned pb[MTSZ], tm = 0, th;
                const int bx = omx - 1, by = omy - 1;
                for (j = 0; j < MTSZ; j++) {
                    unsigned dx = (unsigned) (r->mtrack[2 * j] - bx), dy = (unsigned) (r->mtrack[2 * j + 1] - by);
                    unsigned ok = (dx < 3U) & (dy < 3U) & (j < jcnt);
                    pb[j] = (1U << ((dx * 3 + dy) & 15)) & (0U - ok); tm |= pb[j];
                }
                th = cand & tm;
                while (th) {
                    unsigned bb = th & (0U - th), hits = (pb[0] == bb) | ((pb[1] == bb) << 1) | ((pb[2] == bb) << 2) | ((pb[3] == bb) << 3);
                    th &= th - 1;
                    while (hits) { j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { v &= ~bb; break; } }
                }
                if (!v) { o->chi = -1; o->nix = omx; o->niy = omy; o->mm = 0; return 1; }
            }
            if (!(v & (v - 1))) best = __builtin_ctz(v);
            else {
                __m128i X = _mm_add_epi16(_mm_set1_epi16((short) (omx - 1 - r->gx)), _mm_load_si128((const __m128i *) k_dx));
                __m128i Y = _mm_add_epi16(_mm_set1_epi16((short) (omy - 1 - r->gy)), _mm_load_si128((const __m128i *) k_dy));
                __m128i Dd = _mm_add_epi16(_mm_mullo_epi16(X, X), _mm_mullo_epi16(Y, Y));
                __m128i LB = _mm_set_epi16(128, 64, 32, 16, 8, 4, 2, 1);
                unsigned lm = (v & 0xFU) | ((v >> 1) & 0xF0U);
                __m128i VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                int l;
                if (appr > 0) {
                    __m128i K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                    l = __builtin_ctz((unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, hmin16(K1)))) >> 1;
                } else {
                    __m128i K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                    l = (31 - __builtin_clz((unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, hmax16(K2))))) >> 1;
                }
                best = k_bit[l];
            }
        }
    }
    o->nix = omx + k_offx[best]; o->niy = omy + k_offy[best]; o->chi = __builtin_popcount(cand & ((1U << best) - 1U)); o->mm = 1;
    return 1;
}
static int k3f(const struct nh_kt_rec *r, struct out *o) { return k3(r, o); }


/* ---------------- k4: k3 + all four track entries at once (SSE/AVX2), hero-distance test dropped (eligibility implies it) ---------------- */
static const unsigned int k_lane[5][4] __attribute__((aligned(16))) = {
    { 0, 0, 0, 0 }, { ~0U, 0, 0, 0 }, { ~0U, ~0U, 0, 0 }, { ~0U, ~0U, ~0U, 0 }, { ~0U, ~0U, ~0U, ~0U } };
static unsigned char *grid; /* k5: per-record emulated 3x4 flag bytes */
static inline int kwin(const struct nh_kt_rec *r, struct out *o, int use_grid, size_t idx)
{
    const int omx = r->omx, omy = r->omy, f = r->kflags;
    unsigned door_n, nonrock_n, occ, cand, origin_door, bad;
    int cnt, best;
    if (!use_grid) {
        unsigned long long q0, q1, q2, w0, w1, w2, bd, nw;
        memcpy(&q0, &r->col[0][0], 8); memcpy(&w0, &r->col[0][2], 8);
        memcpy(&q1, &r->col[1][0], 8); memcpy(&w1, &r->col[1][2], 8);
        memcpy(&q2, &r->col[2][0], 8); memcpy(&w2, &r->col[2][2], 8);
        bd = nb2(w0, w1, w2, omy); bad = (unsigned) bd; door_n = (unsigned) (bd >> 32);
        origin_door = (r->col[1][3] >> omy) & 1U;
        if (bad | ((((r->ospecial & ~r->col[1][3]) | r->ogas) >> omy) & 1U) | (f & (KT_TEMPLE | KT_SOKOBAN))
            | (((unsigned) (omx - r->mux + 1) <= 2U) & ((unsigned) (omy - r->muy + 1) <= 2U)))
            return 0;
        nw = nb2(q0, q1, q2, omy); nonrock_n = (unsigned) nw; occ = (unsigned) (nw >> 32);
    } else {
        /* flag bytes of the 3x3 window (+1 row): bit0 nonrock, bit1 occupied, bit2 bad, bit3 door, bit4 origin special/gas */
        unsigned int c0, c1, c2;
        const unsigned char *g = grid + 12 * idx;
        memcpy(&c0, g, 4); memcpy(&c1, g + 4, 4); memcpy(&c2, g + 8, 4);
        __m128i v = _mm_set_epi32(0, (int) c2, (int) c1, (int) c0);
        unsigned m1 = (unsigned) _mm_movemask_epi8(_mm_slli_epi16(v, 7)), m2 = (unsigned) _mm_movemask_epi8(_mm_slli_epi16(v, 6));
        unsigned m3 = (unsigned) _mm_movemask_epi8(_mm_slli_epi16(v, 5)), m4 = (unsigned) _mm_movemask_epi8(_mm_slli_epi16(v, 4));
        nonrock_n = _pext_u32(m1, 0x777U) & 0x1efU; occ = _pext_u32(m2, 0x777U) & 0x1efU;
        bad = _pext_u32(m3, 0x777U) & 0x1efU; door_n = _pext_u32(m4, 0x777U) & 0x1efU;
        origin_door = (c1 >> 11) & 1U;
        if (bad | ((c1 >> 12) & 1U) | (f & (KT_TEMPLE | KT_SOKOBAN))
            | (((unsigned) (omx - r->mux + 1) <= 2U) & ((unsigned) (omy - r->muy + 1) <= 2U)))
            return 0;
    }
    cand = nonrock_n & ~occ;
    if (cand & door_n) {
        if (!(f & (KT_AMORPHOUS | KT_DOORBUSTER))) {
            unsigned dbits = cand & door_n;
            while (dbits) {
                int b = __builtin_ctz(dbits), dm = r->rmf[b];
                dbits &= dbits - 1;
                if ((dm & D_LOCKED) ? !(f & KT_CANUNLOCK) : ((dm & D_CLOSED) && !(f & KT_CANOPEN))) cand &= ~(1U << b);
            }
        }
    }
    cand &= (f & KT_NODIAG) ? 0x0aaU : 0x1ffU;
    if ((cand & 0x145U) & ((0U - origin_door) | door_n)) {
        unsigned dbits = cand & 0x145U;
        int rogue = (f & KT_ROGUE) != 0, odm = origin_door ? (r->rmf[4] & ~D_BROKEN) : 0;
        while (dbits) {
            int b = __builtin_ctz(dbits), isdoor = (door_n >> b) & 1U;
            dbits &= dbits - 1;
            if (odm || (isdoor && (r->rmf[b] & ~D_BROKEN)) || ((origin_door || isdoor) && rogue)) cand &= ~(1U << b);
        }
    }
    if (__builtin_expect((f & KT_CANTSQUEEZE) | r->wc, 0)) {
        unsigned R = ~nonrock_n & 0xAAU, O = occ & 0xAAU, wc = r->wc;
        unsigned sq = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
        unsigned wn = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
        unsigned wcm = (wc & 1U) | ((wc & 2U) << 1) | ((wc & 4U) << 4) | ((wc & 8U) << 5);
        if (f & KT_CANTSQUEEZE) cand &= ~sq;
        cand &= ~(wn & wcm);
    }
    o->cnt = cnt = __builtin_popcount(cand);
    if (!cand) { o->chi = -1; o->nix = omx; o->niy = omy; o->mm = 0; return 1; }
    {
        int appr = r->appr;
        if (__builtin_expect(f & KT_SHORTSIGHTED, 0) && appr == 1 && !(f & KT_PEACEFUL)
            && (omx - r->gx) * (omx - r->gx) + (omy - r->gy) * (omy - r->gy) > ((f & KT_COULDSEE) ? 144 : 36))
            appr = 0;
        if (!appr) {
            int k = 0; unsigned c;
            best = 0;
            for (c = cand; c; c &= c - 1) { int b = __builtin_ctz(c); k++; if (!rn2s(k)) best = b; }
        } else {
            unsigned v = cand;
            if (cnt > 1) {
                unsigned long long mt; unsigned tm, th;
                memcpy(&mt, r->mtrack, 8);
                __m128i D = _mm_sub_epi8(_mm_cvtsi64_si128((long long) mt), _mm_set1_epi16((short) (((omy - 1) << 8) | ((omx - 1) & 0xff))));
                __m128i in8 = _mm_cmpeq_epi8(_mm_subs_epu8(D, _mm_set1_epi8(2)), _mm_setzero_si128());
                __m128i in16 = _mm_cmpeq_epi16(in8, _mm_set1_epi16(-1));
                __m128i idx = _mm_maddubs_epi16(D, _mm_set1_epi16(0x0103));
                __m128i bits = _mm_sllv_epi32(_mm_set1_epi32(1), _mm_cvtepu16_epi32(idx));
                bits = _mm_and_si128(bits, _mm_and_si128(_mm_cvtepi16_epi32(in16), _mm_load_si128((const __m128i *) k_lane[cnt - 1 < MTSZ ? cnt - 1 : MTSZ])));
                {
                    __m128i t2 = _mm_or_si128(bits, _mm_shuffle_epi32(bits, _MM_SHUFFLE(1, 0, 3, 2)));
                    tm = (unsigned) _mm_cvtsi128_si32(_mm_or_si128(t2, _mm_shuffle_epi32(t2, _MM_SHUFFLE(2, 3, 0, 1))));
                }
                th = cand & tm;
                while (th) {
                    unsigned bb = th & (0U - th), hits = (unsigned) _mm_movemask_ps(_mm_castsi128_ps(_mm_cmpeq_epi32(bits, _mm_set1_epi32((int) bb))));
                    th &= th - 1;
                    while (hits) { int j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { v &= ~bb; break; } }
                }
                if (!v) { o->chi = -1; o->nix = omx; o->niy = omy; o->mm = 0; return 1; }
            }
            if (!(v & (v - 1))) best = __builtin_ctz(v);
            else {
                __m128i X = _mm_add_epi16(_mm_set1_epi16((short) (omx - 1 - r->gx)), _mm_load_si128((const __m128i *) k_dx));
                __m128i Y = _mm_add_epi16(_mm_set1_epi16((short) (omy - 1 - r->gy)), _mm_load_si128((const __m128i *) k_dy));
                __m128i Dd = _mm_add_epi16(_mm_mullo_epi16(X, X), _mm_mullo_epi16(Y, Y));
                __m128i LB = _mm_set_epi16(128, 64, 32, 16, 8, 4, 2, 1);
                unsigned lm = (v & 0xFU) | ((v >> 1) & 0xF0U);
                __m128i VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                int l;
                if (appr > 0) {
                    __m128i K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                    l = __builtin_ctz((unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, hmin16(K1)))) >> 1;
                } else {
                    __m128i K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                    l = (31 - __builtin_clz((unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, hmax16(K2))))) >> 1;
                }
                best = k_bit[l];
            }
        }
    }
    o->nix = omx + k_offx[best]; o->niy = omy + k_offy[best]; o->chi = __builtin_popcount(cand & ((1U << best) - 1U)); o->mm = 1;
    return 1;
}
static size_t k_idx(const struct nh_kt_rec *r);
static int k4f(const struct nh_kt_rec *r, struct out *o) { return kwin(r, o, 0, 0); }
static int k5f(const struct nh_kt_rec *r, struct out *o) { return kwin(r, o, 1, k_idx(r)); }
static const struct nh_kt_rec *k_base;
static size_t k_idx(const struct nh_kt_rec *r) { return (size_t) (r - k_base); }
static void build_grid(const struct nh_kt_rec *R, size_t n)
{
    grid = calloc(n, 12); k_base = R;
    for (size_t i = 0; i < n; i++) {
        const struct nh_kt_rec *r = &R[i];
        for (int k = 0; k < 3; k++)
            for (int row = 0; row < 3; row++) {
                int y = r->omy - 1 + row; unsigned bit = (y >= 0 && y < 32) ? (1U << y) : 0;
                unsigned char b = (unsigned char) (((r->col[k][0] & bit) ? 1 : 0) | ((r->col[k][1] & bit) ? 2 : 0) | ((r->col[k][2] & bit) ? 4 : 0) | ((r->col[k][3] & bit) ? 8 : 0));
                if (k == 1 && row == 1) b |= (unsigned char) (((((r->ospecial & ~r->col[1][3]) | r->ogas) >> r->omy) & 1U) << 4);
                grid[12 * i + 4 * k + row] = b;
            }
    }
}


/* ---------------- k6: k4 without data-dependent early exits (the in-engine k4b) ---------------- */
static const unsigned char k6_row[10] = { 0, 0, 1, 2, 3, 4, 4, 4, 4, 4 };
static inline int k6(const struct nh_kt_rec *r, struct out *o)
{
    const int omx = r->omx, omy = r->omy, f = r->kflags;
    unsigned door_n, nonrock_n, occ, cand, origin_door, bad;
    int cnt, best = -1;
    {
        unsigned long long q0, q1, q2, w0, w1, w2, bd, nw;
        memcpy(&q0, &r->col[0][0], 8); memcpy(&w0, &r->col[0][2], 8);
        memcpy(&q1, &r->col[1][0], 8); memcpy(&w1, &r->col[1][2], 8);
        memcpy(&q2, &r->col[2][0], 8); memcpy(&w2, &r->col[2][2], 8);
        bd = nb2(w0, w1, w2, omy); bad = (unsigned) bd; door_n = (unsigned) (bd >> 32);
        origin_door = (r->col[1][3] >> omy) & 1U;
        if (bad | ((((r->ospecial & ~r->col[1][3]) | r->ogas) >> omy) & 1U) | (f & (KT_TEMPLE | KT_SOKOBAN))
            | (((unsigned) (omx - r->mux + 1) <= 2U) & ((unsigned) (omy - r->muy + 1) <= 2U)))
            return 0;
        nw = nb2(q0, q1, q2, omy); nonrock_n = (unsigned) nw; occ = (unsigned) (nw >> 32);
    }
    cand = nonrock_n & ~occ;
    if (cand & door_n) {
        if (!(f & (KT_AMORPHOUS | KT_DOORBUSTER))) {
            unsigned dbits = cand & door_n;
            while (dbits) {
                int b = __builtin_ctz(dbits), dm = r->rmf[b];
                dbits &= dbits - 1;
                if ((dm & D_LOCKED) ? !(f & KT_CANUNLOCK) : ((dm & D_CLOSED) && !(f & KT_CANOPEN))) cand &= ~(1U << b);
            }
        }
    }
    cand &= (f & KT_NODIAG) ? 0x0aaU : 0x1ffU;
    if ((cand & 0x145U) & ((0U - origin_door) | door_n)) {
        unsigned dbits = cand & 0x145U;
        int rogue = (f & KT_ROGUE) != 0, odm = origin_door ? (r->rmf[4] & ~D_BROKEN) : 0;
        while (dbits) {
            int b = __builtin_ctz(dbits), isdoor = (door_n >> b) & 1U;
            dbits &= dbits - 1;
            if (odm || (isdoor && (r->rmf[b] & ~D_BROKEN)) || ((origin_door || isdoor) && rogue)) cand &= ~(1U << b);
        }
    }
    if (__builtin_expect((f & KT_CANTSQUEEZE) | r->wc, 0)) {
        unsigned R = ~nonrock_n & 0xAAU, O = occ & 0xAAU, wc = r->wc;
        unsigned sq = (((R >> 1) & 0x41U) | ((R << 1) & 0x104U)) & (((R >> 3) & 0x5U) | ((R << 3) & 0x140U));
        unsigned wn = (((O >> 1) & 0x41U) | ((O << 1) & 0x104U)) & (((O >> 3) & 0x5U) | ((O << 3) & 0x140U));
        unsigned wcm = (wc & 1U) | ((wc & 2U) << 1) | ((wc & 4U) << 4) | ((wc & 8U) << 5);
        if (f & KT_CANTSQUEEZE) cand &= ~sq;
        cand &= ~(wn & wcm);
    }
    cnt = __builtin_popcount(cand);
    {
        int appr = r->appr;
        if (__builtin_expect(f & KT_SHORTSIGHTED, 0) && appr == 1 && !(f & KT_PEACEFUL)
            && (omx - r->gx) * (omx - r->gx) + (omy - r->gy) * (omy - r->gy) > ((f & KT_COULDSEE) ? 144 : 36))
            appr = 0;
        if (!appr) {
            int k = 0; unsigned c;
            for (c = cand; c; c &= c - 1) { int b = __builtin_ctz(c), rr = rn2s(++k); best = rr ? best : b; }
        } else {
            unsigned v = cand, tm, th;
            unsigned long long mt;
            memcpy(&mt, r->mtrack, 8);
            __m128i D = _mm_sub_epi8(_mm_cvtsi64_si128((long long) mt), _mm_set1_epi16((short) ((((omy - 1) & 0xff) << 8) | ((omx - 1) & 0xff))));
            __m128i in8 = _mm_cmpeq_epi8(_mm_subs_epu8(D, _mm_set1_epi8(2)), _mm_setzero_si128());
            __m128i bits = _mm_sllv_epi32(_mm_set1_epi32(1), _mm_cvtepu16_epi32(_mm_maddubs_epi16(D, _mm_set1_epi16(0x0103))));
            bits = _mm_and_si128(bits, _mm_and_si128(_mm_cvtepi16_epi32(_mm_cmpeq_epi16(in8, _mm_set1_epi16(-1))), _mm_load_si128((const __m128i *) k_lane[k6_row[cnt]])));
            {
                __m128i t2 = _mm_or_si128(bits, _mm_shuffle_epi32(bits, _MM_SHUFFLE(1, 0, 3, 2)));
                tm = (unsigned) _mm_cvtsi128_si32(_mm_or_si128(t2, _mm_shuffle_epi32(t2, _MM_SHUFFLE(2, 3, 0, 1))));
            }
            th = cand & tm;
            while (th) {
                unsigned bb = th & (0U - th), hits = (unsigned) _mm_movemask_ps(_mm_castsi128_ps(_mm_cmpeq_epi32(bits, _mm_set1_epi32((int) bb))));
                th &= th - 1;
                while (hits) { int j = __builtin_ctz(hits); hits &= hits - 1; if (rn2s(4 * (cnt - j))) { v &= ~bb; break; } }
            }
            {
                __m128i X = _mm_add_epi16(_mm_set1_epi16((short) (omx - 1 - r->gx)), _mm_load_si128((const __m128i *) k_dx));
                __m128i Y = _mm_add_epi16(_mm_set1_epi16((short) (omy - 1 - r->gy)), _mm_load_si128((const __m128i *) k_dy));
                __m128i Dd = _mm_add_epi16(_mm_mullo_epi16(X, X), _mm_mullo_epi16(Y, Y));
                __m128i LB = _mm_set_epi16(128, 64, 32, 16, 8, 4, 2, 1);
                unsigned lm = (v & 0xFU) | ((v >> 1) & 0xF0U), e1, e2;
                __m128i VM = _mm_cmpeq_epi16(_mm_and_si128(_mm_set1_epi16((short) lm), LB), LB);
                __m128i K1 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(0x7fff)));
                __m128i K2 = _mm_or_si128(_mm_and_si128(VM, Dd), _mm_andnot_si128(VM, _mm_set1_epi16(-1)));
                e1 = (unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K1, hmin16(K1)));
                e2 = (unsigned) _mm_movemask_epi8(_mm_cmpeq_epi16(K2, hmax16(K2)));
                int l1 = __builtin_ctz(e1 | 0x10000U) >> 1, l2 = (31 - __builtin_clz(e2 | 1U)) >> 1;
                best = v ? k_bit[(appr > 0 ? l1 : l2) & 7] : -1;
            }
        }
    }
    {
        int moved = best >= 0, bb = moved ? best : 4;
        o->cnt = cnt; o->nix = omx + k_offx[bb]; o->niy = omy + k_offy[bb];
        o->chi = moved ? __builtin_popcount(cand & ((1U << bb) - 1U)) : -1; o->mm = moved;
    }
    return 1;
}
static int k6f(const struct nh_kt_rec *r, struct out *o) { return k6(r, o); }
/* branch-history noise between decisions: data-dependent branches on a fixed pseudo-random stream */
static unsigned noise_state = 12345;
static int __attribute__((noinline)) noise(int n)
{
    int s = 0;
    for (int i = 0; i < n; i++) { noise_state = noise_state * 1103515245U + 12345U; if ((noise_state >> 16) & 1) s += i; else s ^= i; if ((noise_state >> 20) & 3) s++; }
    return s;
}

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + 1e-9 * t.tv_nsec; }
typedef int (*kfn)(const struct nh_kt_rec *, struct out *);
static long check(kfn fn, const char *name, struct nh_kt_rec *R, size_t n)
{
    long bad = 0, nplain = 0, shown = 0;
    for (size_t i = 0; i < n; i++) {
        struct out o = { 0 }; cur = &R[i]; dk = 0; bad_draw = 0;
        int pl = fn(&R[i], &o);
        if (pl != (R[i].plain != 0)) { if (shown++ < 5) fprintf(stderr, "%s rec %zu: plain %d vs %d\n", name, i, pl, R[i].plain); bad++; continue; }
        if (!pl) continue;
        nplain++;
        if (o.cnt != R[i].cnt || o.chi != R[i].chi || o.nix != R[i].nix || o.niy != R[i].niy || o.mm != R[i].mmoved || bad_draw || dk != R[i].ndraws) {
            if (shown++ < 5) fprintf(stderr, "%s rec %zu: cnt %d/%d chi %d/%d pos %d,%d/%d,%d mm %d/%d draws %d/%d bad %d appr %d\n", name, i, o.cnt, R[i].cnt,
                                     o.chi, R[i].chi, o.nix, o.niy, R[i].nix, R[i].niy, o.mm, R[i].mmoved, dk, R[i].ndraws, bad_draw, R[i].appr);
            bad++;
        }
    }
    printf("%-4s exactness: %zu records, %ld plain, %ld mismatches\n", name, n, nplain, bad);
    return bad;
}
static double timeit(kfn fn, struct nh_kt_rec *R, size_t n, int passes, long *sink)
{
    double best = 1e9;
    for (int p = 0; p < passes; p++) {
        long s = 0; double t0 = now(); unsigned long long c0 = __rdtsc();
        for (size_t i = 0; i < n; i++) { struct out o; cur = &R[i]; dk = 0; if (fn(&R[i], &o)) s += o.nix * 7 + o.niy + o.chi; }
        unsigned long long c1 = __rdtsc(); double t1 = now(); *sink += s;
        double ns = 1e9 * (t1 - t0) / n; if (ns < best) best = ns; (void) c0; (void) c1;
    }
    return best;
}
int main(int argc, char **argv)
{
    FILE *fp = fopen(argc > 1 ? argv[1] : "kt16.bin", "rb"); if (!fp) { perror("trace"); return 1; }
    fseek(fp, 0, SEEK_END); long sz = ftell(fp); fseek(fp, 0, SEEK_SET);
    size_t n = sz / sizeof(struct nh_kt_rec); struct nh_kt_rec *R = malloc(sz);
    if (fread(R, sizeof *R, n, fp) != n) { perror("read"); return 1; }
    printf("record size %zu, %zu records\n", sizeof(struct nh_kt_rec), n);
    build_grid(R, n);
    if (getenv("BENCH_CG")) { /* one pass of one implementation over the first 100K records, for callgrind */
        kfn fn = !strcmp(getenv("BENCH_CG"), "k1") ? k1 : !strcmp(getenv("BENCH_CG"), "k2") ? k2 : !strcmp(getenv("BENCH_CG"), "k3") ? k3f : !strcmp(getenv("BENCH_CG"), "k4") ? k4f : !strcmp(getenv("BENCH_CG"), "k5") ? k5f : ref; long s = 0; size_t m = n < 100000 ? n : 100000, np = 0;
        for (size_t i = 0; i < m; i++) { struct out o; cur = &R[i]; dk = 0; if (fn(&R[i], &o)) { s += o.nix; np++; } }
        printf("cg pass %s: %zu records, %zu plain, sink %ld\n", getenv("BENCH_CG"), m, np, s); return 0;
    }
    build_grid(R, n);
    long b1 = check(ref, "ref", R, n), b2 = check(k1, "k1", R, n), b3 = check(k2, "k2", R, n), b4 = check(k3f, "k3", R, n), b5 = check(k4f, "k4", R, n), b6 = check(k5f, "k5", R, n), b7 = check(k6f, "k6", R, n), sink = 0;
    double tr = timeit(ref, R, n, 7, &sink), tk = timeit(k1, R, n, 7, &sink), tk2 = timeit(k2, R, n, 7, &sink), tk3 = timeit(k3f, R, n, 7, &sink), tk4 = timeit(k4f, R, n, 7, &sink), tk5 = timeit(k5f, R, n, 7, &sink), te = 0;
    { /* empty loop: the record walk and stub reset alone */
        double best = 1e9; for (int p = 0; p < 7; p++) { long s = 0; double t0 = now(); for (size_t i = 0; i < n; i++) { cur = &R[i]; dk = 0; s += R[i].omx; } double t1 = now(); sink += s; double ns = 1e9 * (t1 - t0) / n; if (ns < best) best = ns; } te = best; }
    printf("ns per record (all records, best of 7): ref %.2f  k1 %.2f  k2 %.2f  k3 %.2f  k4 %.2f  k5 %.2f  loop-only %.2f   [sink %ld]\n", tr, tk, tk2, tk3, tk4, tk5, te, sink);
    { /* cache-resident: the first 4096 records (640 KB) many times */
        size_t m = n < 4096 ? n : 4096; double a = 1e9, b = 1e9, c = 1e9, dd = 1e9, e4 = 1e9, e5 = 1e9;
        for (int rep = 0; rep < 5; rep++) { double x = timeit(ref, R, m, 50, &sink), y = timeit(k1, R, m, 50, &sink), z = timeit(k2, R, m, 50, &sink), w = timeit(k3f, R, m, 50, &sink), w4 = timeit(k4f, R, m, 50, &sink), w5 = timeit(k5f, R, m, 50, &sink); if (x < a) a = x; if (y < b) b = y; if (z < c) c = z; if (w < dd) dd = w; if (w4 < e4) e4 = w4; if (w5 < e5) e5 = w5; }
        printf("ns per record (4096 cache-resident records): ref %.2f  k1 %.2f  k2 %.2f  k3 %.2f  k4 %.2f  k5 %.2f\n", a, b, c, dd, e4, e5);
    }
    {
        int nz = getenv("BENCH_NOISE") ? atoi(getenv("BENCH_NOISE")) : 120; size_t m = n < 200000 ? n : 200000;
        kfn fs[] = { ref, k3f, k4f, k6f }; const char *nmz[] = { "ref", "k3", "k4", "k6" }; double base = 1e9;
        for (int p = 0; p < 5; p++) { double t0 = now(); long s = 0; for (size_t i = 0; i < m; i++) s += noise(nz); double t1 = now(); sink += s; double x = 1e9 * (t1 - t0) / m; if (x < base) base = x; }
        printf("noisy (%d random branches between decisions, %zu records): noise-only %.2f ns;", nz, m, base);
        for (int k = 0; k < 4; k++) {
            double best = 1e9;
            for (int p = 0; p < 5; p++) { double t0 = now(); long s = 0; for (size_t i = 0; i < m; i++) { struct out o; s += noise(nz); cur = &R[i]; dk = 0; if (fs[k](&R[i], &o)) s += o.nix; } double t1 = now(); sink += s; double x = 1e9 * (t1 - t0) / m; if (x < best) best = x; }
            printf("  %s %.2f", nmz[k], best - base);
        }
        printf(" ns per decision\n");
    }
    if (getenv("BENCH_LOOP")) { long s2 = 0; double t0 = now(); while (now() - t0 < atof(getenv("BENCH_LOOP"))) { for (size_t i = 0; i < n; i++) { struct out o; cur = &R[i]; dk = 0; if ((getenv("BENCH_K1") ? k1 : ref)(&R[i], &o)) s2 += o.nix; } } sink += s2; }
    return (b1 || b2 || b3 || b4 || b5 || b6 || b7) ? 2 : 0;
}
