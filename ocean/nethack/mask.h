// The action mask: which verbs, items, directions and spells the agent may pick this step, from what the game shows and
// what it refused for free.

#define NETHACK_CANT_HOLD_TURNS 100
// the message's class: 1 the engine refused for want of hands, 2 back to a handed form, 0 neither
static int nethack_cant_hold_class(const char* m) {
    static const char* refused[] = {"can't even hold anything", "can't throw or shoot without hands",
                                    "can't wear any armor in your current form", "Don't be ridiculous", "Don't even bother"};
    static const char* handed[] = {"You return to ", "You turn into ", "You break out of your cocoon"};
    for (int k = 0; k < 5; k++) if (strstr(m, refused[k])) return 1;
    for (int k = 0; k < 3; k++) if (strstr(m, handed[k])) return 2;
    return 0;
}
static void nethack_track_cant_hold(Nethack* env) { // handless polymorph: the engine refuses WIELD/THROW/WEAR/ENGRAVE for free
    if (env->cant_hold && env->blstats[PH_BL_TIME] - env->cant_hold_t > NETHACK_CANT_HOLD_TURNS) env->cant_hold = 0;
    if (env->ch_key != env->eng_n) { env->ch_key = env->eng_n; env->ch_cls = nethack_cant_hold_class((const char*) env->message); }
    if (env->ch_cls == 1) { env->cant_hold = 1; env->cant_hold_t = env->blstats[PH_BL_TIME]; }
    else if (env->ch_cls == 2) env->cant_hold = 0;
}
// ray (dx, dy)'s first monster (monster/detected/warning glyph) within 8: 0 none, 1 hostile, 2 peaceful. A peaceful in the line
// blocks the shot: ranged attacks have no "really attack?" prompt, so aiming at (or through) a watchman starts a war
static int nethack_ray_first(Nethack* env, int dx, int dy) {
    long hx = env->blstats[PH_BL_X], hy = env->blstats[PH_BL_Y];
    for (int k = 1; k <= 8; k++) {
        long x = hx + dx * k, y = hy + dy * k;
        if (x < 0 || x >= NH_COLS || y < 0 || y >= NH_ROWS) return 0;
        long c = y * NH_COLS + x;
        int gl = env->glyphs[c];
        if ((gl >= 0 && gl < NETHACK_NUMMONS) || (gl >= 762 && gl < 1144) || (gl >= 5589 && gl < 5595))
            return ph_peaceful_at(env->ctx, (int)x + 1, (int)y) ? 2 : 1;
    }
    return 0;
}

// APPLY past the tools, as the engine offers them (apply.c getobj): a wand breaks (St 10), an axe, mattock or bullwhip swings
// the chosen way, known oil lights, a cream pie or a eucalyptus leaf; pole-arms (a map position) and stones (a second item)
// wait for those arguments. Containers are left to the env's own loot handling.
static int nethack_applicable(const Nethack* env, int i) {
    int cls = env->inv_oclasses[i], ot = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
    if (ot >= 189 && ot <= 194) return 0; // LARGE_BOX .. BAG_OF_HOLDING
    if (cls == 6) return 1;
    if (cls == 11) return env->blstats[PH_BL_STR125] >= 10;
    if (cls == 2 || cls == 7 || cls == 8) // AXE BATTLE_AXE DWARVISH_MATTOCK BULLWHIP EUCALYPTUS_LEAF CREAM_PIE, known POT_OIL
        return ot == 27 || ot == 28 || ot == 50 || ot == 64 || ot == 251 || ot == 262 || env->inv_true[i] == NH_GLYPH_OBJ_OFF + 296;
    return 0;
}
// a spellbook whose spell the hero still knows well (retention above 2000): reading it again is wasted
static int nethack_book_fresh(const Nethack* env, int i) {
    if (env->inv_oclasses[i] != 10 || env->inv_true[i] == NETHACK_PAD_GLYPH) return 0;
    for (int j = 0; j < NETHACK_SPELL_SLOTS; j++)
        if (env->spell_ids[j] == env->inv_true[i] - NH_GLYPH_OBJ_OFF && env->spell_knows[j] > 2000) return 1;
    return 0;
}
// the item slots each verb may take (bit i = slot i), before the per-step ray filter; wand_out: the wand slots
static void nethack_item_cands(const Nethack* env, unsigned long long* cand_out, unsigned long long* wand_out) {
    int m = 0, inv_n = 0; // the lettered slots, and their class-ordered prefix (a padded tail ends it)
    while (m < NETHACK_INV_SLOTS && env->inv_letters[m]) m++;
    while (inv_n < m && env->inv_oclasses[inv_n] < NETHACK_NUM_OCLASSES) inv_n++;
    // worn armour categories, those held by a known-cursed piece, and a welded weapon (cursed and wielded)
    unsigned worn_cats = 0, cursed_cats = 0;
    int welded = 0;
    *wand_out = 0;
    for (int i = 0; i < m; i++) {
        const signed char* st = env->obs.inv_state + i * PH_INV_STATE_FIELDS;
        int cat = ph_obj_armor_category(env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF);
        if ((st[5] & 1) && cat >= 0) worn_cats |= 1u << cat, cursed_cats |= (unsigned)(st[0] == 1) << cat;
        if (st[0] == 1 && (st[5] & 2)) welded = 1;
        if (env->inv_oclasses[i] == 11) *wand_out |= 1ULL << i;
    }
    int blind = (env->blstats[PH_BL_CONDITION] & 0x20L) != 0;
    for (int a = 0; a < NETHACK_NUM_ACTIONS; a++) {
        const Verb* verb = &NETHACK_VERBS[a];
        if (verb->head < 0) continue; // direct verb, no item argument
        int read = verb->item_classes == ((1u << 9) | (1u << 10)), wear = verb->item_classes == (1u << 3);
        unsigned long long cand = 0;
        if ((a == NETHACK_ACT_WIELD && welded) || (read && blind)
            || (env->cant_hold && (a == NETHACK_ACT_WIELD || a == NETHACK_ACT_THROW || a == NETHACK_ACT_WEAR))) {
            cand_out[verb->head] = 0;
            continue;
        }
        for (int i = 0; i < inv_n; i++) {
            const signed char* st = env->obs.inv_state + i * PH_INV_STATE_FIELDS;
            int worn = st[5] & 1, cursed = st[0] == 1, cat = ph_obj_armor_category(env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF);
            if (!(verb->item_classes >> env->inv_oclasses[i] & 1)) continue;
            if (a == NETHACK_ACT_APPLY && !nethack_applicable(env, i)) continue;
            if ((a == NETHACK_ACT_WIELD || a == NETHACK_ACT_THROW) && worn) continue; // worn armour and accessories refuse
            if (a == NETHACK_ACT_THROW && cursed && (st[5] & 2)) continue; // so does a welded weapon
            if (read && nethack_book_fresh(env, i)) continue;
            if ((a == NETHACK_ACT_TAKEOFF || a == NETHACK_ACT_REMOVE) && cursed) continue;
            if (verb->wornreq == WORN_ONLY && !worn) continue;
            if (verb->wornreq == UNWORN_ONLY && worn) continue;
            // WEAR layering: no suit or shirt under a cloak, no shirt under a suit, no swap into a known-cursed piece's slot
            if (verb->wornreq == UNWORN_ONLY && wear && cat >= 0
                && (((cat == 0 || cat == 6) && (worn_cats >> 5 & 1)) || (cat == 6 && (worn_cats & 1)) || (cursed_cats >> cat & 1))) continue;
            cand |= 1ULL << i;
        }
        cand_out[verb->head] = cand;
    }
}
static void nh_bits_to_bytes(unsigned char* dst, unsigned long long bits, int n) { // dst[k] = bit k of bits
    for (int k = 0; k < n; k++) dst[k] = (unsigned char)(bits >> k & 1);
}
// shop_price: the price of what lies underfoot, as the observation just packed it
static void nethack_compute_mask(Nethack* env, long shop_price) {
    nethack_track_cant_hold(env);
    unsigned char* mask = env->action_mask;
    memset(mask, 1, NETHACK_NUM_ACTIONS);
    // the per-step verb tests below store their byte (each verb's first write) instead of branching to a 0 store;
    // x != 0.0f (NaN included) is a nonzero float without its sign bit
    uint32_t s20, run;
    memcpy(&s20, &env->mask_search20, 4), memcpy(&run, &env->mask_run, 4);
    mask[NETHACK_ACT_SEARCH20] = (s20 << 1) == 0;
    mask[NETHACK_ACT_RUN] = (run << 1) == 0;
    mask[NETHACK_ACT_EAT] = env->blstats[PH_BL_HUNGER] != 0; // choke gate

    // underfoot
    long hero_x = env->blstats[PH_BL_X], hero_y = env->blstats[PH_BL_Y];
    int underfoot = (hero_x >= 0 && hero_x < NH_COLS && hero_y >= 0 && hero_y < NH_ROWS)
           ? env->glyphs[hero_y * NH_COLS + hero_x] : -1;
    int on_object = (underfoot >= NETHACK_GLYPH_OBJ_LO && underfoot < NETHACK_GLYPH_OBJ_HI);
    int on_corpse = (underfoot >= NETHACK_GLYPH_BODY_OFF
                     && underfoot < NETHACK_GLYPH_BODY_OFF + NETHACK_NUMMONS);

    // terrain, not the map glyph: an object on the tile occludes the stairs
    // (underfoot_glyphs shows the top item), which used to mask DOWN off and
    // strand the agent on a littered staircase
    int terrain = ph_terrain_underfoot(env->ctx);
    mask[NETHACK_ACT_DOWN] = (terrain == NETHACK_GLYPH_DNSTAIR) | (terrain == NETHACK_GLYPH_DNLADDER);
    mask[NETHACK_ACT_DOWN] |= (unsigned char)(ph_hole_underfoot(env->ctx) != 0); // '>' plunges through it
    mask[NETHACK_ACT_UP] = ((terrain == NETHACK_GLYPH_UPSTAIR) | (terrain == NETHACK_GLYPH_UPLADDER))
                           & (env->blstats[PH_BL_DEPTH] > 1); // declined exit
    mask[NETHACK_ACT_PICKUP] = (unsigned char)(on_object | on_corpse);
    mask[NETHACK_ACT_ALTAR_ID] = terrain == NETHACK_GLYPH_ALTAR;
    if (terrain == NETHACK_GLYPH_ALTAR && env->blstats[PH_BL_DNUM] == NH_DNUM_PLANES) env->stats.on_astral_altar = 1;
    // presence is public (the container renders); locked/empty is learnable
    mask[NETHACK_ACT_TIP] = ph_container_at(env->ctx) != 0;

    // engrave-test needs an unidentified wand not yet tested this episode:
    // one test prints all its information, re-testing just drains charges
    unsigned long long cands[NETHACK_SLOT_HEADS], wand_m; // by slot head
    nethack_item_cands(env, cands, &wand_m);
    int unid_wand = 0;
    for (; wand_m; wand_m &= wand_m - 1) {
        int i = __builtin_ctzll(wand_m);
        if (env->obs.inv_state[i * PH_INV_STATE_FIELDS + 6] != 0) continue;
        int lb = nethack_letter_bit(env->inv_letters[i]);
        if (lb >= 0 && (env->engid_tested & (1ULL << lb))) continue;
        unid_wand = 1;
        break;
    }

    // ELBERETH and ENGRAVE_ID: unengravable terrain (fountain/water/lava/air/cloud) and
    // levitating/engulfed both refuse for free; an engrave-test's tells must also be seen
    int tg = terrain - 2359;
    const uint64_t no_engr = 1ull << 31 | 1ull << 32 | 1ull << 34 | 1ull << 39 | 1ull << 40 | 1ull << 41; // tg 31 32 34 39 40 41
    mask[NETHACK_ACT_ELBERETH] = !((no_engr >> (tg & 63) & ((unsigned)tg < 64)) | (env->cant_hold != 0)
                                   | ((env->blstats[PH_BL_CONDITION] & 0x400L) != 0) | ((env->internal[6] & 4) != 0));
    mask[NETHACK_ACT_ENGRAVE_ID] = (unsigned char)(unid_wand & mask[NETHACK_ACT_ELBERETH] & ((env->blstats[PH_BL_CONDITION] & 0x20L) == 0));

    // spell-slot head: castable iff still known (retention > 0) and Pw covers
    // 5 * level; fail% is deliberately NOT masked (it's in the obs)
    unsigned char* sp = mask + NETHACK_NUM_ACTIONS + NETHACK_SLOT_HEADS * NETHACK_INV_SLOTS
                        + NETHACK_DIR_HEADS * NETHACK_NUM_DIRS;
    memset(sp, 0, NETHACK_SPELL_SLOTS);
    int castable = 0;
    for (int s = 0; s < env->n_spells && s < NETHACK_SPELL_SLOTS; s++) {
        if (env->spell_ids[s] > 0 && env->spell_knows[s] > 0
            && env->blstats[PH_BL_ENE] >= 5L * (long)env->spell_levs[s]) {
            sp[s] = 1;
            castable = 1;
        }
    }
    if (!castable) sp[0] = 1; // unconsumed head still needs a legal entry
    // CAST zero-turn refusal mirror (engine predicate: stun, chant, freehand,
    // too-weak, hunger): a free refusal never advances the clock, so the
    // blocking condition can never expire -- self-sealing wedge
    int cast_blocked = castable && ph_cast_blocked(env->ctx);
    if (!castable || env->blstats[PH_BL_HUNGER] >= 3 || cast_blocked) // public hunger band, not the exact counter
        mask[NETHACK_ACT_CAST] = 0;
    // shop goods we can't pay for: picking them up incurs a bill the agent
    // has no way to settle, so gate on affordability (price is quoted to the
    // player on arrival, so this is public information)
    if (shop_price > env->blstats[PH_BL_GOLD]) mask[NETHACK_ACT_PICKUP] = 0;

    // item slot heads. Exact shortcuts: the class set carried in inventory
    // decides at the predicate's first test, so a verb whose classes are all
    // absent has no usable slot without walking them; the WIELD weld scan
    // reads no per-slot state, so it runs once instead of once per slot.
    // no usable item: slot 0 stays legal (the bits cand | (cand == 0)) and the verb goes off, unless EAT has actual floor food
    // underfoot (any-object gating kept EAT legal on inedible piles -- refusal loop); unrolled over the verb table, no branch per head
    const int eat_h = NETHACK_VERBS[NETHACK_ACT_EAT].head;
    const int floor_food = (on_object || on_corpse) && !cands[eat_h] && ph_food_underfoot(env->ctx);
    for (int a = 0; a < NETHACK_NUM_ACTIONS; a++) {
        const int h = NETHACK_VERBS[a].head;
        if (h < 0) continue;
        unsigned long long cand = cands[h];
        nh_bits_to_bytes(mask + NETHACK_NUM_ACTIONS + h * NETHACK_INV_SLOTS, cand | (unsigned long long)(cand == 0), NETHACK_INV_SLOTS);
        if (a == NETHACK_ACT_EAT) mask[a] &= (unsigned char)((cand != 0) | floor_food); // the choke gate wrote it
        else mask[a] = (unsigned char)(cand != 0); // still the memset's 1
    }
    { // TARGET: any carried item but gold (the engine uses it where it fits: an unidentified item for identify, a
      // chargeable one for charging)
        unsigned long long tm = 0;
        for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) tm |= (unsigned long long)(env->inv_oclasses[i] != 12) << i;
        nh_bits_to_bytes(mask + NETHACK_NUM_ACTIONS + NETHACK_TARGET_HEAD * NETHACK_INV_SLOTS, tm | (unsigned long long)(tm == 0), NETHACK_INV_SLOTS);
    }
    mask[NETHACK_ACT_PAD] = 0;
    mask[NETHACK_ACT_APPLYDOWN] = (unsigned char)(nethack_digger_slot(env) >= 0 && !(env->blstats[PH_BL_CONDITION] & 0x400L));
    mask[NETHACK_ACT_CASTSELF] = mask[NETHACK_ACT_CAST];


    // per-verb dir rows: wall legality; THROW/ZAP use target rays (all-1 fallback)
    unsigned char* dirs = mask + NETHACK_NUM_ACTIONS + NETHACK_SLOT_HEADS * NETHACK_INV_SLOTS;
    int on_door = (tg >= 12 && tg <= 14);
    if (hero_x >= 1 && hero_x < NH_COLS - 1 && hero_y >= 1 && hero_y < NH_ROWS - 1) {
        // every neighbour in the map: the rows below as bit masks (bit d = direction d) over
        // one read of the eight neighbours; each adjacent monster's attitude asked once for MOVE and RUN
        const short* gc = env->glyphs + hero_y * NH_COLS + hero_x;
        unsigned wall = 0, mon = 0, door = 0, peace = 0;
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            int g = gc[NETHACK_DIR_DY[d] * NH_COLS + NETHACK_DIR_DX[d]];
            wall |= (unsigned)(g >= NETHACK_WALL_GLYPH_LO && g <= NETHACK_WALL_GLYPH_HI) << d;
            mon |= (unsigned)(g >= 0 && g < 381) << d;
            door |= (unsigned)(g >= 2371 && g <= 2373) << d;
        }
        unsigned legal = ~wall & 0xffu;
        if (!legal) legal = 0xffu;
        for (unsigned m = mon & legal; m; m &= m - 1) {
            int d = __builtin_ctz(m);
            if (ph_peaceful_at(env->ctx, (int)(hero_x + NETHACK_DIR_DX[d]) + 1, (int)(hero_y + NETHACK_DIR_DY[d]))) peace |= 1u << d;
        }
        unsigned mv = legal & ~((mon & peace) | (0xf0u & (on_door ? 0xffu : door))); // peaceful-adjacent and diagonal-door moves
        unsigned rn = legal & ~(mon & ~peace); // a run at an adjacent hostile
        unsigned rows[NETHACK_DIR_HEADS] = {mv ? mv : legal, rn ? rn : legal, legal, legal, legal, 0xffu}; // 5 APPLY: a digging tool digs into the wall
        for (int k = 0; k < NETHACK_DIR_HEADS; k++) nh_bits_to_bytes(dirs + k * NETHACK_NUM_DIRS, rows[k], NETHACK_NUM_DIRS);
    } else {
        memset(dirs, 1, NETHACK_NUM_DIRS);
        int legal_dirs = 0;
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            long col = hero_x + NETHACK_DIR_DX[d], row = hero_y + NETHACK_DIR_DY[d];
            if (row < 0 || row >= NH_ROWS || col < 0 || col >= NH_COLS) {
                dirs[d] = 0;
                continue;
            }
            int g = env->glyphs[row * NH_COLS + col];
            if (g >= NETHACK_WALL_GLYPH_LO && g <= NETHACK_WALL_GLYPH_HI) dirs[d] = 0;
            else legal_dirs++;
        }
        if (!legal_dirs) memset(dirs, 1, NETHACK_NUM_DIRS);
        for (int h = 1; h < NETHACK_DIR_HEADS; h++)
            memcpy(dirs + h * NETHACK_NUM_DIRS, dirs, NETHACK_NUM_DIRS);
        memset(dirs + 5 * NETHACK_NUM_DIRS, 1, NETHACK_NUM_DIRS); // APPLY: a digging tool digs into the wall

        // MOVE-head refinements: peaceful-adjacent and diagonal-door moves are void
        unsigned char keep[NETHACK_NUM_DIRS];
        memcpy(keep, dirs, NETHACK_NUM_DIRS);
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            if (!dirs[d]) continue;
            long col = hero_x + NETHACK_DIR_DX[d], row = hero_y + NETHACK_DIR_DY[d];
            if (row < 0 || row >= NH_ROWS || col < 0 || col >= NH_COLS) continue;
            int g = env->glyphs[row * NH_COLS + col];
            if (g >= 0 && g < 381
                && ph_peaceful_at(env->ctx, (int)col + 1, (int)row)) {
                dirs[d] = 0;
                continue;
            }
            if (d >= 4 && (on_door || (g >= 2371 && g <= 2373))) dirs[d] = 0;
        }
        int open_moves = 0;
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) open_moves |= dirs[d];
        if (!open_moves) memcpy(dirs, keep, NETHACK_NUM_DIRS); // cornered: restore

        // RUN head: a run aimed at an adjacent hostile is void with p=1.0;
        // directional only -- escape dirs stay
        unsigned char* rdirs = dirs + 1 * NETHACK_NUM_DIRS;
        unsigned char rkeep[NETHACK_NUM_DIRS];
        memcpy(rkeep, rdirs, NETHACK_NUM_DIRS);
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            if (!rdirs[d]) continue;
            long col = hero_x + NETHACK_DIR_DX[d], row = hero_y + NETHACK_DIR_DY[d];
            if (row < 0 || row >= NH_ROWS || col < 0 || col >= NH_COLS) continue;
            int g = env->glyphs[row * NH_COLS + col];
            if (g >= 0 && g < 381 && !ph_peaceful_at(env->ctx, (int)col + 1, (int)row))
                rdirs[d] = 0;
        }
        int open_runs = 0;
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) open_runs |= rdirs[d];
        if (!open_runs) memcpy(rdirs, rkeep, NETHACK_NUM_DIRS);
    }

    // THROW and ZAP aim by the same rule
    unsigned char* tdirs = dirs + nethack_dir_head(NETHACK_ACT_THROW) * NETHACK_NUM_DIRS;
    unsigned tbits = 0; // bit d: a hostile target on ray d
    unsigned pbits = 0; // bit d: ray d's first monster is peaceful (NH_ACTFIX: the only rays ZAP and CAST lose)
    for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
        int r = nethack_ray_first(env, NETHACK_DIR_DX[d], NETHACK_DIR_DY[d]);
        tbits |= (unsigned)(r == 1) << d, pbits |= (unsigned)(r == 2) << d;
    }
    nh_bits_to_bytes(tdirs, tbits ? tbits : 0xffu, NETHACK_NUM_DIRS); // no target: every direction
    unsigned zbits = 0xffu & ~pbits; // dig, freeze, open: any ray but a peaceful's
    nh_bits_to_bytes(dirs + nethack_dir_head(NETHACK_ACT_ZAP) * NETHACK_NUM_DIRS, zbits ? zbits : 0xffu, NETHACK_NUM_DIRS);

    // refused actions: an action the game refused (it spent no move) stays off until the hero spends a move. The item
    // verbs lose that item, the spells that spell, MOVE/RUN/KICK that direction, the rest the verb; a verb whose row empties
    // goes off with every verb that shares the row
    if (env->rf_n && ph_moves_used(env->ctx) == env->rf_at) {
        unsigned char* sp = mask + NETHACK_NUM_ACTIONS + NETHACK_SLOT_HEADS * NETHACK_INV_SLOTS + NETHACK_DIR_HEADS * NETHACK_NUM_DIRS;
        for (int k = 0; k < env->rf_n; k++) {
            int v = env->rf_verb[k], h = NETHACK_VERBS[v].head, dh = nethack_dir_head(v);
            int i = env->rf_slot[k] >= 0 ? env->rf_slot[k] : env->rf_dir[k];
            unsigned char* row = NULL;
            int n = 0;
            if (h >= 0 && env->rf_slot[k] >= 0) row = mask + NETHACK_NUM_ACTIONS + h * NETHACK_INV_SLOTS, n = NETHACK_INV_SLOTS;
            else if (NH_IS_CAST(v) && env->rf_slot[k] >= 0) row = sp, n = NETHACK_SPELL_SLOTS;
            else if (dh >= 0 && env->rf_dir[k] >= 0) row = dirs + dh * NETHACK_NUM_DIRS, n = NETHACK_NUM_DIRS;
            int left = 0;
            if (row) {
                row[i] = 0;
                for (int j = 0; j < n; j++) left += row[j];
            }
            if (left) continue;
            for (int a = 0; a < NETHACK_NUM_ACTIONS; a++)
                if (a == v || (row && (h >= 0 ? NETHACK_VERBS[a].head == h : NH_IS_CAST(v) ? NH_IS_CAST(a) : NETHACK_VERBS[a].head < 0 && !NH_IS_CAST(a) && nethack_dir_head(a) == dh)))
                    mask[a] = 0;
            if (row) row[0] = 1; // an unconsumed head still needs a legal entry
        }
        int any = 0;
        for (int v = 0; v < NETHACK_NUM_ACTIONS; v++) any += mask[v];
        if (!any) mask[NETHACK_ACT_SEARCH] = 1; // a search always spends a move
    }
}
