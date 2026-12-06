// The observation row (layout in netlib.h): map glyphs, blstats, extra ints, inventory, item state, discovered types, monster
// and item tokens, topline. Built after every step and reset; it ends by computing the action mask.

// NH_APPTOK: the model's item row for the remembered object row ROW at map CELL (y * NH_COLS + x, x = column - 1): an unidentified
// shuffled type shown there now becomes 835 + its appearance index; anything else, or an occluded cell, keeps ROW
static int nethack_item_row(Nethack* env, int cell, int row) {
    if (row < 1 || row > NETHACK_GLYPH_OBJ_HI - NETHACK_GLYPH_OBJ_LO) return row;
    int t = ph_app_token(env->ctx, cell % NH_COLS + 1, cell / NH_COLS);
    if (t >= NETHACK_APP_BASE && t < NETHACK_APP_BASE + NETHACK_APP_N) {
        if (env->kn_otyp[t - NETHACK_APP_BASE]) return env->kn_otyp[t - NETHACK_APP_BASE] + 1; // the agent's identification
        return 835 + (t - NETHACK_APP_BASE);
    }
    if (t >= NETHACK_GLYPH_OBJ_LO && t < NETHACK_GLYPH_OBJ_HI) return t - NETHACK_GLYPH_OBJ_LO + 1;
    return row;
}

static inline void nh_put16(unsigned char* p, int v) { p[0] = (unsigned char)(v & 0xff), p[1] = (unsigned char)((v >> 8) & 0xff); }
// the nearest cell to the hero (Chebyshev distance, ties in cell order) in cells[0, n); taken cells become -1
static int nh_take_nearest(int* cells, int n, int hx, int hy) {
    int best = -1, bd = 1 << 30;
    for (int i = 0; i < n; i++) {
        if (cells[i] < 0) continue;
        int dx = abs(cells[i] % NH_COLS - hx), dy = abs(cells[i] / NH_COLS - hy), d = dx > dy ? dx : dy;
        if (d < bd) bd = d, best = i;
    }
    if (best < 0) return -1;
    int c = cells[best]; cells[best] = -1;
    return c;
}
static void nethack_pack_obs(Nethack* env) {
    unsigned char* o = (unsigned char*)env->agents[0].observations;
    nethack_kn_overlay(env);
    memcpy(o + NETHACK_OFF_GLYPHS, env->glyphs, NH_GRID * sizeof(short));
    static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "obs ints are little-endian bytes");
    for (int i = 0; i < PH_BLSTATS_SIZE; i++) { // the blstats as 32-bit ints
        int32_t v = (int32_t)env->blstats[i];
        memcpy(o + NETHACK_OFF_BLSTATS + 4 * i, &v, 4);
    }
    int32_t extra[NETHACK_EXTRA_INTS] = {0};
    // engraving state 0/1/2 (bit 2 = engulfed, mask-only -- keep it out of obs)
    extra[0] = env->internal[6] & 3;
    extra[1] = env->prev_action;
    for (int i = 0; i < PH_INVENTORY_SIZE; i++) {
        int oc = env->inv_oclasses[i];
        if (oc >= NETHACK_NUM_OCLASSES) break; // padded tail
        extra[2 + oc]++;
    }

    // 8-slot spell channel with retention (know 0 = forgotten, the re-read cue)
    env->n_spells = ph_spells(env->ctx, env->spell_ids, env->spell_levs,
                                env->spell_fails, env->spell_knows,
                                NETHACK_SPELL_SLOTS);
    extra[NETHACK_EXTRA_SPELL] = env->n_spells;
    for (int s = 0; s < NETHACK_SPELL_SLOTS; s++) {
        int* q = extra + NETHACK_EXTRA_SPELL + 1 + 4 * s;
        int known = s < env->n_spells && env->spell_ids[s] > 0;
        q[0] = known ? env->spell_ids[s] : 0;
        q[1] = known ? env->spell_levs[s] : 0;
        q[2] = known ? env->spell_fails[s] : 0;
        q[3] = known ? env->spell_knows[s] : 0;
    }

    extra[NETHACK_EXTRA_INTRINS] = ph_known_props(env->ctx);
    extra[NETHACK_EXTRA_ROLEOH + env->role_idx] = 1;
    extra[NETHACK_EXTRA_ROLEOH + 13 + env->race_idx] = 1;
    extra[NETHACK_EXTRA_ROLEOH + 18 + env->gend_idx] = 1;

    int wt, wcap;
    ph_weight(env->ctx, &wt, &wcap);
    if (wcap < 1) wcap = 1;
    extra[NETHACK_EXTRA_WEIGHT + 0] = (int)(100L * wt / wcap);
    extra[NETHACK_EXTRA_WEIGHT + 1] = wcap;

    // gold/price as a percent, capped at 100 (0 = no purchase available here)
    long price = ph_shop_price(env->ctx);
    long gold = env->blstats[PH_BL_GOLD];
    extra[NETHACK_EXTRA_SHOP] = ph_inside_shop(env->ctx);
    extra[NETHACK_EXTRA_SHOP + 1] = (price > 0)
        ? (int32_t)(gold >= price ? 100 : (gold * 100) / price) : 0;

    memcpy(o + NETHACK_OFF_EXTRA, extra, sizeof extra);
    // slot glyphs: a known type is its true glyph, an unknown shuffled type its appearance token, corpses and statues their
    // species glyph. The discovered-type channel carries the true glyph, or for an object glyph a wand's engrave-test tag
    unsigned char* inv = o + NETHACK_OFF_INV;
    unsigned char* itrue = o + NETHACK_OFF_INVTRUE;
    for (int i = 0; i < NETHACK_INV_SLOTS; i++) {
        int g = NETHACK_PAD_GLYPH, t = NETHACK_PAD_GLYPH;
        if (env->inv_oclasses[i] < NETHACK_NUM_OCLASSES) {
            g = env->inv_glyphs[i], t = env->inv_true[i];
            if (g >= NETHACK_GLYPH_OBJ_LO && g < NETHACK_GLYPH_OBJ_HI) {
                int a = nethack_app_index(g - NETHACK_GLYPH_OBJ_LO), tag = env->obs.inv_state[i * PH_INV_STATE_FIELDS + 7];
                g = t != NETHACK_PAD_GLYPH ? t : a >= 0 ? NETHACK_APP_BASE + a : g;
                t = tag >= 1 && tag <= NETHACK_TAG_N ? NETHACK_APP_BASE + NETHACK_APP_N + tag - 1 : NETHACK_PAD_GLYPH;
            }
        }
        nh_put16(inv + 2 * i, g), nh_put16(itrue + 2 * i, t);
    }
    memcpy(o + NETHACK_OFF_INVST, env->obs.inv_state, sizeof(env->inv_state)); // the item state, with the deduction overlay
    { // remembered floor objects, then the nearest monsters and objects as token lists
        unsigned fl = (unsigned)((env->blstats[PH_BL_DNUM] << 8) | env->blstats[PH_BL_DLEVEL]);
        if (fl != env->terr_floor) { memset(env->obj_mem, 0, sizeof(env->obj_mem)); env->terr_floor = fl; } // a new level
        int hx = (int)env->blstats[PH_BL_X], hy = (int)env->blstats[PH_BL_Y];
        int hero = hx >= 0 && hx < NH_COLS && hy >= 0 && hy < NH_ROWS ? hy * NH_COLS + hx : -1;
        int mon[256], nmon = 0, item[256], nitem = 0; // in cell order, the first 256 of each
        for (int c = 0; c < NH_GRID; c++) {
            int g = env->glyphs[c];
            if (g >= NETHACK_GLYPH_CMAP_OFF && g < NETHACK_GLYPH_CMAP_OFF + 96) env->obj_mem[c] = 0; // bare floor: nothing here
            else if (g >= NETHACK_GLYPH_OBJ_LO && g < NETHACK_GLYPH_OBJ_HI) env->obj_mem[c] = (unsigned short)(g - NETHACK_GLYPH_OBJ_LO + 1);
            else if (g >= NETHACK_GLYPH_BODY_OFF && g < NETHACK_GLYPH_BODY_HI) env->obj_mem[c] = (unsigned short)(g - NETHACK_GLYPH_BODY_OFF + 454);
            if (g >= 0 && g < NETHACK_GLYPH_BODY_OFF && c != hero && nmon < 256) mon[nmon++] = c; // monsters, pets, detected
            if (env->obj_mem[c] && nitem < 256) item[nitem++] = c; // a monster on top keeps the object as last seen
        }
        unsigned char* mp = o + NETHACK_OFF_TOKM;
        memset(mp, 0, NETHACK_V3_K * NETHACK_V3_MONF);
        for (int k = 0; k < NETHACK_V3_K; k++) { // nearest first by Chebyshev distance, ties in cell order
            int c = nh_take_nearest(mon, nmon, hx, hy);
            if (c < 0) break;
            int g = env->glyphs[c], sp = g % NETHACK_NUMMONS; // monster, pet and detected glyphs all stride NUMMONS
            int det = g >= NETHACK_GLYPH_DET_OFF, pet = g >= NETHACK_GLYPH_PET_OFF && !det;
            int peace = pet || ph_peaceful_at(env->ctx, c % NH_COLS + 1, c / NH_COLS);
            unsigned char* t = mp + k * NETHACK_V3_MONF;
            nh_put16(t, sp + 1);
            t[2] = (unsigned char)(c % NH_COLS - hx), t[3] = (unsigned char)(c / NH_COLS - hy);
            t[4] = (unsigned char)((peace ? 2 : 1) | (det ? 4 : 0) | (pet ? 8 : 0));
            int diff, speed;
            ph_mon_info(sp, &diff, &speed, NULL);
            t[5] = (unsigned char)diff, t[6] = (unsigned char)speed;
        }
        unsigned char* ip = o + NETHACK_OFF_TOKI;
        memset(ip, 0, NETHACK_V3_K * NETHACK_V3_ITEMF);
        for (int k = 0; k < NETHACK_V3_K; k++) {
            int c = nh_take_nearest(item, nitem, hx, hy);
            if (c < 0) break;
            int row = nethack_item_row(env, c, env->obj_mem[c]), dx = c % NH_COLS - hx, dy = c / NH_COLS - hy;
            unsigned char* t = ip + k * NETHACK_V3_ITEMF;
            nh_put16(t, row);
            t[2] = (unsigned char)dx, t[3] = (unsigned char)dy;
            t[5] = (unsigned char)((dx == 0 && dy == 0 ? 1 : 0) | (row >= 454 && row < 835 ? 2 : 0)); // underfoot, a body
        }
    }
    size_t n = strnlen((const char*)env->message, NETHACK_MSG_LEN); // the topline, zero-padded
    memcpy(o + NETHACK_OFF_MSG, env->message, n), memset(o + NETHACK_OFF_MSG + n, 0, NETHACK_MSG_LEN - n);

    if (env->action_mask != NULL) nethack_compute_mask(env, price);
}
