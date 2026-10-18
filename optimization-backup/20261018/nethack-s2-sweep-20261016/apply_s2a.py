"""s2a, packer sweep 1 on the box header (headers_audit lineage), each change exact by construction:
R1 the THROW and ZAP ray rows are the same function of map, hero and peaceful flags: computed once, copied to the second row.
CH nethack_track_cant_hold: the five refusal patterns contain "n't ", the three recovery patterns "You "; one search for each
   gates its group (same outcome, fewer searches).
DR the typed-plane row update (bare floor clears the object memory, object/corpse glyphs set it, monster-class glyphs mark the
   cell, the remembered-object bit read after the update) eight cells at a time with SSE2; the last chunk of a 79-cell row
   overlaps the one before it, which is safe because the update is idempotent."""
import sys
from pathlib import Path
p = Path(sys.argv[1]); t = p.read_text()
def one(old, new):
    global t
    assert t.count(old) == 1, (t.count(old), old[:80]); t = t.replace(old, new)
one('''    static const int ray_verbs[2] = {NETHACK_ACT_THROW, NETHACK_ACT_ZAP};
    for (int v = 0; v < 2; v++) {
        unsigned char* vdirs = dirs + nethack_dir_head(ray_verbs[v]) * NETHACK_NUM_DIRS;
        int any = 0;
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            vdirs[d] = nethack_ray_target(env, NETHACK_DIR_DX[d], NETHACK_DIR_DY[d]);
            any |= vdirs[d];
        }
        if (!any) memset(vdirs, 1, NETHACK_NUM_DIRS);
    }''', '''    { // R1: one ray pass for both ray verbs
        unsigned char* tdirs = dirs + nethack_dir_head(NETHACK_ACT_THROW) * NETHACK_NUM_DIRS;
        unsigned char* zdirs = dirs + nethack_dir_head(NETHACK_ACT_ZAP) * NETHACK_NUM_DIRS;
        int any = 0;
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            tdirs[d] = nethack_ray_target(env, NETHACK_DIR_DX[d], NETHACK_DIR_DY[d]);
            any |= tdirs[d];
        }
        if (!any) memset(tdirs, 1, NETHACK_NUM_DIRS);
        if (zdirs != tdirs) memcpy(zdirs, tdirs, NETHACK_NUM_DIRS);
    }''')
one('''    if (strstr(m, "can't even hold anything") || strstr(m, "Don't be ridiculous") || strstr(m, "can't throw or shoot without hands")
        || strstr(m, "Don't even bother") || strstr(m, "can't wear any armor in your current form")) { env->cant_hold = 1; env->cant_hold_t = env->blstats[NLE_BL_TIME]; }
    else if (strstr(m, "You return to ") || strstr(m, "You turn into ") || strstr(m, "You break out of your cocoon")) env->cant_hold = 0;''',
'''    int ap = strstr(m, "n't ") != NULL, yo = strstr(m, "You ") != NULL; // CH: group gates
    if (ap && (strstr(m, "can't even hold anything") || strstr(m, "Don't be ridiculous") || strstr(m, "can't throw or shoot without hands")
        || strstr(m, "Don't even bother") || strstr(m, "can't wear any armor in your current form"))) { env->cant_hold = 1; env->cant_hold_t = env->blstats[NLE_BL_TIME]; }
    else if (yo && (strstr(m, "You return to ") || strstr(m, "You turn into ") || strstr(m, "You break out of your cocoon"))) env->cant_hold = 0;''')
one('''            unsigned long long mlo = 0, mhi = 0, ilo = 0, ihi = 0;
            for (int col = 0; col < NH_COLS; col++) {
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
            }''', '''            unsigned long long mlo = 0, mhi = 0, ilo = 0, ihi = 0;
            const short* grow = env->glyphs + row * NH_COLS;
            unsigned short* orow = env->obj_mem + row * NH_COLS;
            for (int c0 = 0; c0 < NH_COLS; c0 = c0 + 8 <= NH_COLS - 8 ? c0 + 8 : (c0 == NH_COLS - 8 ? NH_COLS : NH_COLS - 8)) { // DR
                __m128i g = _mm_loadu_si128((const __m128i*)(grow + c0)), o = _mm_loadu_si128((const __m128i*)(orow + c0));
                __m128i cm = _mm_and_si128(_mm_cmpgt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_CMAP_OFF - 1)), _mm_cmplt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_CMAP_OFF + 96)));
                __m128i ob = _mm_and_si128(_mm_cmpgt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_OBJ_LO - 1)), _mm_cmplt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_OBJ_HI)));
                __m128i bd = _mm_and_si128(_mm_cmpgt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_BODY_OFF - 1)), _mm_cmplt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_BODY_HI)));
                __m128i mn = _mm_and_si128(_mm_cmpgt_epi16(g, _mm_set1_epi16(-1)), _mm_cmplt_epi16(g, _mm_set1_epi16(NETHACK_GLYPH_BODY_OFF)));
                __m128i nw = _mm_or_si128(_mm_andnot_si128(_mm_or_si128(_mm_or_si128(cm, ob), bd), o),
                                          _mm_or_si128(_mm_and_si128(ob, _mm_add_epi16(g, _mm_set1_epi16(1 - NETHACK_GLYPH_OBJ_LO))),
                                                       _mm_and_si128(bd, _mm_add_epi16(g, _mm_set1_epi16(454 - NETHACK_GLYPH_BODY_OFF)))));
                _mm_storeu_si128((__m128i*)(orow + c0), nw);
                unsigned long long mb = (unsigned)_mm_movemask_epi8(_mm_packs_epi16(mn, _mm_setzero_si128())) & 0xFFu;
                unsigned long long ib = ~(unsigned)_mm_movemask_epi8(_mm_packs_epi16(_mm_cmpeq_epi16(nw, _mm_setzero_si128()), _mm_setzero_si128())) & 0xFFu;
                if (c0 < 64) { mlo |= mb << c0; ilo |= ib << c0; if (c0 > 56) { mhi |= mb >> (64 - c0); ihi |= ib >> (64 - c0); } }
                else { mhi |= mb << (c0 - 64); ihi |= ib << (c0 - 64); }
            }''')
one('static void nethack_pack_obs(Nethack* env) {\n', '#include <emmintrin.h>\nstatic void nethack_pack_obs(Nethack* env) {\n')
p.write_text(t)
print('s2a applied (R1 CH DR)')
