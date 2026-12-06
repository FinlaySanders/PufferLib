// The agent's identifications: what the env deduces about object types from what a player sees (the engine reports stock
// knowledge only). An engrave-test reads a wand's tells from the messages: a tell only one wand type gives identifies it, a
// shared one opens a candidate set that elimination closes. A wish identifies the appearance its item arrives as. The
// observation carries the result: the discovered-type channel, the type-known and name-tag bytes, the item tokens.

// what the agent learns from messages, as a player would: the engrave-test tells while one is in progress (stock
// engrave.c's messages)
enum { NH_TELL_STRIKE = 1, NH_TELL_SLOW = 2, NH_TELL_SPEED = 4, NH_TELL_MISSILE = 8, NH_TELL_COLD = 16, NH_TELL_POLY = 32,
       NH_TELL_SLEEPDEATH = 64, NH_TELL_VANISH = 128 };
static void nethack_kn_scan(Nethack* env) {
    if (env->engid_pre && nethack_msg_contains(env, "with your fingertip"))
        env->engid_dust = 1; // "You write in the dust with your fingertip.": the engraving under the wand is dust
    if (env->engid_app >= 0) {
        if (nethack_msg_contains(env, "unsuccessfully fights your")) env->engid_tells |= NH_TELL_STRIKE;
        if (nethack_msg_contains(env, " slow down!") && nethack_msg_contains(env, "bugs on the")) env->engid_tells |= NH_TELL_SLOW;
        if (nethack_msg_contains(env, " speed up!") && nethack_msg_contains(env, "bugs on the")) env->engid_tells |= NH_TELL_SPEED;
        if (nethack_msg_contains(env, "riddled by bullet holes")) env->engid_tells |= NH_TELL_MISSILE;
        if (nethack_msg_contains(env, "ice cubes drop from the wand")) env->engid_tells |= NH_TELL_COLD;
        if (nethack_msg_contains(env, "engraving now reads")) env->engid_tells |= NH_TELL_POLY;
        if (nethack_msg_contains(env, " stop moving!") && nethack_msg_contains(env, "bugs on the")) env->engid_tells |= NH_TELL_SLEEPDEATH;
        if (nethack_msg_contains(env, " vanishes!") && nethack_msg_contains(env, "engraving on the")) env->engid_tells |= NH_TELL_VANISH;
    }
}

// the agent's identifications (kn_*): what the env deduces from messages, as a player would; the engine keeps stock knowledge
static void nethack_kn_learn(Nethack* env, int a, int otyp) {
    if (env->kn_otyp[a]) return;
    env->kn_otyp[a] = (short)otyp;
    if (env->kn_tag[a]) env->kn_tag[a] = 0, env->kn_open--;
}
// the engrave-test candidate sets (stock engrave.c): 1 "The bugs on the floor stop moving!", 2 "The engraving ... vanishes!" over
// the dust Elbereth just written, 3 the same over anything else (a burned engraving: cold vanishes it too, and its ice cubes do
// not show when the writing then stops short)
static const short nh_engid_sets[3][5] = {{404, 405, 0} /* sleep, death */,
                                          {396, 395, 390, 0} /* teleportation, cancellation, make invisible */,
                                          {396, 395, 390, 403, 0} /* ... or cold */};
// a message only one wand type gives identifies the type; a shared one opens its candidate set
static void nethack_engid_conclude(Nethack* env, int a) {
    unsigned t = env->engid_tells;
    int ot = (t & NH_TELL_COLD) ? 403 : (t & NH_TELL_STRIKE) ? 389 : (t & NH_TELL_SLOW) ? 391 : (t & NH_TELL_SPEED) ? 392
           : (t & NH_TELL_MISSILE) ? 401 : (t & NH_TELL_POLY) ? 394 : 0;
    if (ot) { nethack_kn_learn(env, a, ot); return; }
    int set = (t & NH_TELL_SLEEPDEATH) ? 1 : (t & NH_TELL_VANISH) ? (env->engid_dust ? 2 : 3) : 0;
    if (set && !env->kn_otyp[a] && !env->kn_tag[a]) env->kn_tag[a] = (unsigned char)set, env->kn_open++;
}
// where the agent knows type otyp to be: the appearance index the game identified it at (the discoveries list shows it), else
// the one the agent deduced, else -1
static int nethack_kn_where(Nethack* env, int otyp) {
    int s = nle_type_known(env->ctx, otyp);
    if (s >= 0) return nethack_app_index(s);
    for (int a = 0; a < NETHACK_APP_N; a++) if (env->kn_otyp[a] == otyp) return a;
    return -1;
}
// the appearance's class block (nh_app_lo/nh_app_cnt): a wish's letter must hold the wished class
static int nethack_app_block(int a) {
    for (int k = 0, base = 0; k < 10; base += nh_app_cnt[k++]) if (a < base + nh_app_cnt[k]) return k;
    return -1;
}
// once per pack, before masks and tokens: the wish's item, candidate sets closed by elimination, and the inventory overlay (the
// identified-type channel and the type-known and name-tag bytes); the engine rewrites a slot only when it changes, so this runs
// every pack
static void nethack_kn_overlay(Nethack* env) {
    if (env->wish_ttl > 0) {
        int wa = nethack_app_index(env->wish_otyp);
        for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) {
            if (env->inv_letters[i] != env->wish_letter) continue;
            int gl = env->inv_glyphs[i];
            int a = gl >= NETHACK_GLYPH_OBJ_LO && gl < NETHACK_GLYPH_OBJ_HI ? nethack_app_index(gl - NETHACK_GLYPH_OBJ_LO) : -1;
            if (a >= 0 && wa >= 0 && nethack_app_block(a) == nethack_app_block(wa) && env->inv_true[i] == NETHACK_PAD_GLYPH)
                nethack_kn_learn(env, a, env->wish_otyp);
            break;
        }
        env->wish_ttl = 0;
    }
    // a candidate known to be this appearance is its type; one known elsewhere is out; the last one left is the type
    for (int a = 0; env->kn_open > 0 && a < NETHACK_APP_N; a++) {
        if (!env->kn_tag[a] || env->kn_otyp[a]) continue;
        const short* c = nh_engid_sets[env->kn_tag[a] - 1];
        int left = 0, last = 0, here = 0;
        for (int j = 0; c[j] && !here; j++) {
            int w = nethack_kn_where(env, c[j]);
            if (w == a) here = c[j];
            else if (w < 0) left++, last = c[j];
        }
        if (here) nethack_kn_learn(env, a, here);
        else if (left == 1) nethack_kn_learn(env, a, last);
    }
    for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) {
        int gl = env->inv_glyphs[i];
        if (gl < NETHACK_GLYPH_OBJ_LO || gl >= NETHACK_GLYPH_OBJ_HI) continue;
        int a = nethack_app_index(gl - NETHACK_GLYPH_OBJ_LO);
        if (a < 0) continue;
        signed char* st = env->obs.inv_state + i * NLE_INV_STATE_FIELDS;
        // the slot keeps the overlay until the engine re-exports it, which may rewrite the state bytes alone
        if (env->kn_otyp[a] && (env->inv_true[i] == NETHACK_PAD_GLYPH || env->inv_true[i] == NH_GLYPH_OBJ_OFF + env->kn_otyp[a]))
            env->inv_true[i] = (short)(NH_GLYPH_OBJ_OFF + env->kn_otyp[a]), st[6] = 1, st[7] = 0;
        else if (!env->kn_otyp[a] && env->kn_tag[a] && env->inv_true[i] == NETHACK_PAD_GLYPH) st[7] = (signed char)env->kn_tag[a];
    }
}

// engrave-test the first unidentified wand: Elbereth in the dust first (the shared tells "vanishes" and "now reads" act on
// an engraving), then E + the wand writing Elbereth again (fire, lightning and digging burn or cut it for good, and the game
// identifies them). The env reads the other tells (nethack_engid_conclude).
static void nethack_do_engrave_id(Nethack* env) {
    int slot = -1;
    for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) {
        if (env->inv_oclasses[i] != 11
            || env->obs.inv_state[i * NLE_INV_STATE_FIELDS + 6] != 0) continue;
        int lb = nethack_letter_bit(env->inv_letters[i]);
        if (lb >= 0 && (env->engid_tested & (1ULL << lb))) continue;
        slot = i;
        break;
    }
    if (slot < 0) return;
    int let = env->inv_letters[slot], lb = nethack_letter_bit(let), gl = env->inv_glyphs[slot];
    int a = gl >= NETHACK_GLYPH_OBJ_LO && gl < NETHACK_GLYPH_OBJ_HI ? nethack_app_index(gl - NETHACK_GLYPH_OBJ_LO) : -1;
    if (lb >= 0) env->engid_tested |= 1ULL << lb;
    env->engid_pre = 1, env->engid_dust = 0;
    if (!nethack_engrave_with(env, '-')) { env->engid_pre = 0; return; }
    nethack_engrave_text(env, "Elbereth\r");
    env->engid_pre = 0;
    if (env->obs.done || env->misc[NETHACK_MISC_YN] || env->misc[NETHACK_MISC_GETLIN] || env->misc[NETHACK_MISC_XWAIT]) return;
    env->engid_app = a, env->engid_tells = 0;
    if (nethack_engrave_with(env, let)) nethack_engrave_text(env, "Elbereth\r");
    nethack_drain_prompts(env); // the tells behind a --More-- (a burned engraving's cold: ice cubes, then the vanishing)
    env->engid_app = -1;
    if (a >= 0) nethack_engid_conclude(env, a);
}

static void nethack_kn_reset(Nethack* env) {
    env->engid_tested = 0;
    memset(env->kn_otyp, 0, sizeof env->kn_otyp);
    memset(env->kn_tag, 0, sizeof env->kn_tag);
    env->kn_open = 0, env->engid_app = -1, env->engid_tells = 0, env->wish_ttl = 0, env->engid_pre = env->engid_dust = 0;
}
