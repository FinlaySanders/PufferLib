// The keystroke dialogue with NetHack: prompt predicates and auto-dismissal,
// plus the per-verb key sequences. Included by nethack.h after the struct.
#pragma once

// helpers

// demo-only: sees the topline after every engine step (macros overwrite it
// many times per RL step); NULL in training
static void (*nethack_msg_tap)(Nethack* env);

// stock getpos waits for a key: answer with the headless engine's choice, the hero's square ('@' then '.') or ESC where ESC
// aborts; the 16th answer in one action is ESC either way (every caller leaves on ESC; #wizsmell asks again after each pick)
#define NETHACK_GETPOS_ANSWERS 16
__attribute__((cold, noinline)) static void nethack_answer_getpos(Nethack* env) {
    if (env->gp_len != env->stats.length) env->gp_len = env->stats.length, env->gp_n = 0;
    for (int s; env->gp_n < NETHACK_GETPOS_ANSWERS && !env->obs.done && (s = nle_in_getpos(env->ctx)); ) {
        int esc = s != 1 || env->gp_n == NETHACK_GETPOS_ANSWERS - 1;
        env->gp_n++;
        env->obs.action = esc ? 27 : '@';
        env->ctx = nle_step(env->ctx, &env->obs);
        env->eng_n++;
        if (!esc && !env->obs.done && nle_in_getpos(env->ctx) == 1) {
            env->obs.action = '.';
            env->ctx = nle_step(env->ctx, &env->obs);
            env->eng_n++;
        }
        if (nethack_msg_tap) nethack_msg_tap(env);
    }
}

static void nethack_kn_scan(Nethack* env);

static void nethack_engine_step(Nethack* env) {
    env->ctx = nle_step(env->ctx, &env->obs);
    env->eng_n++;
    if (env->engid_app >= 0 || env->engid_pre) nethack_kn_scan(env);
    if (nethack_msg_tap) nethack_msg_tap(env);
    if (nle_in_getpos && !env->obs.done && nle_in_getpos(env->ctx)) nethack_answer_getpos(env);
}

static void nethack_send_key(Nethack* env, int key) {
    env->obs.action = key;
    nethack_engine_step(env);
}

// message ends with '?': single-key prompts NLE doesn't expose via misc[]
static int nethack_msg_is_prompt(const Nethack* env) {
    const unsigned char* m = env->message;
    if (!m[0]) return 0;
    int e = (int)strnlen((const char*)m, NLE_MESSAGE_SIZE);
    while (e > 0 && m[e-1] == ' ') e--;
    return e > 0 && m[e-1] == '?';
}

// a topline needle: a 2..31-byte literal as a 32-byte zero-padded array (one vector load; the padding ends it)
#define NH_ND(s) (__extension__({ static_assert(sizeof(s) >= 3 && sizeof(s) <= 32, "a needle of 2..31 bytes");          \
                                  static const char nh_nd_[32] __attribute__((aligned(32))) = s; nh_nd_; }))
// strstr on the topline (NUL-terminated, or all NLE_MESSAGE_SIZE bytes) for a padded needle nd of len bytes: the first and last
// bytes compared at 32 start positions a step, a candidate confirmed by one vector compare of its len bytes
#ifdef __AVX2__
static int nethack_msg_has(const Nethack* env, const char* nd, size_t len) {
    static_assert(offsetof(Nethack, message) + NLE_MESSAGE_SIZE + 64 <= sizeof(Nethack), "shifted topline loads stay in Env");
    const unsigned char* m = env->message;
    const __m256i nv = _mm256_load_si256((const __m256i*)nd), z = _mm256_setzero_si256();
    const __m256i f = _mm256_broadcastb_epi8(_mm256_castsi256_si128(nv)), l = _mm256_set1_epi8(nd[len - 1]);
    const uint32_t need = (1u << len) - 1u; // len < 32
    for (size_t i = 0; i < NLE_MESSAGE_SIZE; i += 32) {
        __m256i a = _mm256_loadu_si256((const __m256i*)(m + i)), b = _mm256_loadu_si256((const __m256i*)(m + i + len - 1));
        uint32_t zm = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(a, z));
        size_t end = zm ? i + (size_t)__builtin_ctz(zm) : NLE_MESSAGE_SIZE; // the topline ends here or later
        for (uint32_t c = (uint32_t)_mm256_movemask_epi8(_mm256_and_si256(_mm256_cmpeq_epi8(a, f), _mm256_cmpeq_epi8(b, l))); c; c &= c - 1) {
            size_t p = i + (size_t)__builtin_ctz(c);
            if (p + len > end) break;
            const uint32_t eq = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_loadu_si256((const __m256i*)(m + p)), nv));
            if (!(~eq & need)) return 1;
        }
        if (zm) return 0;
    }
    return 0;
}
static inline size_t nh_nd_len(const char* nd) {
    return (size_t)__builtin_ctz((uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_load_si256((const __m256i*)nd), _mm256_setzero_si256())));
}
#else
static int nethack_msg_has(const Nethack* env, const char* nd, size_t len) {
    (void)len;
    if (memchr(env->message, 0, NLE_MESSAGE_SIZE)) return strstr((const char*) env->message, nd) != NULL;
    char buf[NLE_MESSAGE_SIZE + 1];
    memcpy(buf, env->message, NLE_MESSAGE_SIZE);
    buf[NLE_MESSAGE_SIZE] = '\0';
    return strstr(buf, nd) != NULL;
}
static inline size_t nh_nd_len(const char* nd) { return strlen(nd); }
#endif
#define nethack_msg_contains(env, needle) nethack_msg_has((env), NH_ND(needle), sizeof(needle) - 1)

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

// parse a getobj bracket list ("[b-d f or ?*]") into cand[]; returns count
static int nethack_parse_candidates(const Nethack* env, char* cand, int cap) {
    const unsigned char* m = env->message;
    size_t len = strnlen((const char*)m, NLE_MESSAGE_SIZE);
    const unsigned char* br = (const unsigned char*)memchr(m, '[', len);
    int i = br ? (int)(br - m) : (int)len; // the first '[' before the end
    int n = 0;
    for (i++; i < NLE_MESSAGE_SIZE && m[i] && n < cap; i++) {
        unsigned char c = m[i];
        if (n == 0 && (c == '-' || c == ' ' || c == '$')) continue; // leading "- " (allownone) / "$" (gold)
        if (c == '-' && i + 1 < NLE_MESSAGE_SIZE) { // compactified run
            for (char x = cand[n-1] + 1; x <= (char)m[i+1] && n < cap; x++)
                cand[n++] = x;
            i++;
            continue;
        }
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) cand[n++] = (char)c;
        else break; // ' ' before "or ?*", ']', '#', ...: end of the letter list
    }
    return n;
}

// prompts

// dismiss passive prompts (welcome, --More--, getline) until the game is back
// at the main command prompt
// a wish ("For what do you wish?"): the first entry of a fixed list not wished for yet this episode and not already
// carried (identified items); the last entry repeats
static const char* const nh_wish_text[] = {"blessed +2 gray dragon scale mail", "blessed amulet of life saving",
    "blessed +2 shield of reflection", "blessed +2 speed boots", "blessed ring of levitation", "blessed wand of digging",
    "3 blessed potions of full healing"};
static const short nh_wish_have[][4] = { // otyps that make the entry unnecessary
    {82, 127, 0} /* gray dragon scale mail, cloak of magic resistance */, {179, 0} /* amulet of life saving */,
    {83, 135, 185} /* silver dragon scale mail, shield of reflection, amulet of reflection */, {143, 0} /* speed boots */,
    {160, 149, 0} /* ring, boots of levitation */, {400, 0} /* wand of digging */, {0}};
static const short nh_wish_otyp[] = {82, 179, 135, 143, 160, 400, 290}; // the type each entry asks for (onames.h)
static int nethack_answer_wish(Nethack* env) {
    // "Call a ...:" after a use that did not identify the type: name it, as a player records a tried appearance
    if (!env->obs.done && env->misc[NETHACK_MISC_GETLIN] && nethack_msg_contains(env, "Call a")) {
        for (const char* c = "tried"; *c && !env->obs.done && env->misc[NETHACK_MISC_GETLIN]; c++) nethack_send_key(env, (unsigned char)*c);
        if (!env->obs.done && env->misc[NETHACK_MISC_GETLIN]) nethack_send_key(env, '\r');
        return 1;
    }
    if (env->obs.done || !env->misc[NETHACK_MISC_GETLIN] || !nethack_msg_contains(env, "For what do you wish")) return 0;
    int k = 0, last = (int)(sizeof nh_wish_text / sizeof *nh_wish_text) - 1;
    for (; k < last; k++) {
        int have = (env->wish_done >> k) & 1;
        for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i] && !have; i++)
            for (int j = 0; j < 4 && nh_wish_have[k][j] && !have; j++) have = env->inv_true[i] == NH_GLYPH_OBJ_OFF + nh_wish_have[k][j];
        if (!have) break;
    }
    for (const char* c = nh_wish_text[k]; *c && !env->obs.done && env->misc[NETHACK_MISC_GETLIN]; c++) nethack_send_key(env, (unsigned char)*c);
    if (!env->obs.done && env->misc[NETHACK_MISC_GETLIN]) nethack_send_key(env, '\r');
    env->wish_done |= 1u << k;
    // the agent knows what it named: the item is the one the wish's own message lists ("x - ..."), found at the next pack
    const char* m = (const char*)env->message;
    env->wish_otyp = nh_wish_otyp[k], env->wish_letter = 0, env->wish_ttl = 0;
    if (!env->obs.done && ((m[0] >= 'a' && m[0] <= 'z') || (m[0] >= 'A' && m[0] <= 'Z')) && m[1] == ' ' && m[2] == '-' && m[3] == ' ')
        env->wish_letter = m[0], env->wish_ttl = 4;
    env->stats.wishes++;
    return 1;
}

static void nethack_drain_prompts(Nethack* env) {
    for (int i = 0; i < NETHACK_AUTODISMISS_MAX && !env->obs.done; i++) {
        if (nethack_answer_wish(env)) continue;
        // skill-advance notice can flash by mid-drain; flag the pending auto-claim
        if (nethack_msg_contains(env, "more confident in your")) env->enh_ready = 1;
        int yn = env->misc[NETHACK_MISC_YN];
        if (!yn && !env->misc[NETHACK_MISC_GETLIN] && !env->misc[NETHACK_MISC_XWAIT]) break;
        // alternate return/ESC: getpos-class pickers eat '\r' silently and
        // only ESC exits them (the t-frozen wedge class)
        env->obs.action = yn ? 27 : (i & 1 ? 27 : '\r');
        nethack_engine_step(env);
    }
}

// Answer sub-prompts the agent can't: yn prompts commit 'y' EXCEPT the
// no-return climb (ends the game as ESCAPED) and peaceful-attack confirms
// (hostilizes Minetown); those and everything else get ESC. Returns 1 if a
// sub-prompt fired (the illegal_penalty condition).
static int nethack_handle_prompts(Nethack* env) {
    if (nethack_answer_wish(env)) { nethack_drain_prompts(env); return 0; }
    // direction prompts stay live — the agent's next key answers them
    if (env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "n what direction"))
        return 0;
    // the pray confirm is a deliberate action's own prompt: commit, no penalty
    int praying = env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "to pray");
    // ring PUTON asks "Which ring-finger, Right or Left?" ('y' is invalid and
    // aborts): the action's own prompt — answer 'r', no penalty
    int ringq = env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "ight or Left");
    int illegal = !praying && !ringq && (env->misc[NETHACK_MISC_YN] || env->misc[NETHACK_MISC_GETLIN]
               || nethack_msg_is_prompt(env));
    if (!illegal && !praying && !ringq) {
        if (env->misc[NETHACK_MISC_XWAIT]) nethack_drain_prompts(env);
        return 0;
    }
    for (int i = 0; i < NETHACK_AUTODISMISS_MAX && !env->obs.done; i++) {
        if (nethack_answer_wish(env)) continue;
        if (nethack_msg_contains(env, "more confident in your")) env->enh_ready = 1;
        int yn = env->misc[NETHACK_MISC_YN];
        if (!yn && !env->misc[NETHACK_MISC_GETLIN] && !env->misc[NETHACK_MISC_XWAIT]
            && !nethack_msg_is_prompt(env)) break;
        int ring = yn && nethack_msg_contains(env, "ight or Left");
        // commit 'y' ONLY to rendered y/n choices ("[yn"): getobj also polls
        // through yn_function but wants a LETTER — auto-'y' loops forever
        int commit = yn && nethack_msg_contains(env, "[yn")
                        && !nethack_msg_contains(env, "no return")
                        && !nethack_msg_contains(env, "eally attack");
        // shopkeeper's "<Shk> offers N gold pieces for your X.  Sell it?" is
        // ynaq-rendered, so commit already accepts it — count the conversion
        if (commit && nethack_msg_contains(env, "gold piece")
                   && nethack_msg_contains(env, "Sell"))
            env->stats.sells++;
        // a known-cursed wielded weapon holds the right hand: the ring goes on the left
        int left = 0;
        for (int j = 0; ring && j < NETHACK_INV_SLOTS && env->inv_letters[j]; j++)
            left |= (env->obs.inv_state[j * NLE_INV_STATE_FIELDS + 5] & 2) && env->obs.inv_state[j * NLE_INV_STATE_FIELDS + 0] == 1;
        env->obs.action = ring ? (left ? 'l' : 'r') : (commit ? 'y' : 27);
        nethack_engine_step(env);
    }
    if (illegal) env->stats.illegal_actions++;
    return illegal;
}

static void nethack_answer_direction(Nethack* env, int key) {
    if (!env->obs.done && env->misc[NETHACK_MISC_YN]
        && nethack_msg_contains(env, "n what direction"))
        nethack_send_key(env, key);
}

// the first carried digging tool (pick-axe, dwarvish mattock), -1 none
static int nethack_digger_slot(const Nethack* env) {
    for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) {
        int ot = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
        if (ot == 234 /* PICK_AXE */ || ot == 50 /* DWARVISH_MATTOCK */) return i;
    }
    return -1;
}

// after an apply: clear --More--s (wielding a digging tool first prints one), confirm a wand break and say yes to "Improvise?", so a digging
// tool's or a frost or fire horn's direction prompt is up for nethack_answer_direction
static void nethack_apply_dialogue(Nethack* env) {
    for (int i = 0; i < 4 && !env->obs.done; i++) {
        if (env->misc[NETHACK_MISC_XWAIT]) nethack_send_key(env, '\r');
        else if (env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "Improvise")) nethack_send_key(env, 'y');
        else if (env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "want to break")) nethack_send_key(env, 'y');
        else break;
    }
}

// selection menus (pickup pile, identify) yield inside xwaitforspace: answer
// select-all + RET; on a plain --More-- the '.' just bells and RET dismisses
static void nethack_answer_menu(Nethack* env) {
    for (int r = 0; r < 2 && !env->obs.done && env->misc[NETHACK_MISC_XWAIT]; r++) {
        env->obs.action = '.';
        nethack_engine_step(env);
        if (env->obs.done || !env->misc[NETHACK_MISC_XWAIT]) break;
        env->obs.action = '\r';
        nethack_engine_step(env);
    }
}

// verbs

// item-verb flow: press the command, walk the engine's prompts, choose the
// slot's letter at the getobj gate (ESC + bad_pick if the engine refuses it);
// returns 1 on a successful use. gate / floor: NH_ND needles (floor may be NULL)
static int nethack_item_use(Nethack* env, int cmd, const char* gate,
                            const char* floor, int slot, long* stat, int* bad_pick) {
    nethack_send_key(env, cmd);
    for (int i = 0; i < NETHACK_AUTODISMISS_MAX && !env->obs.done; i++) {
        if (env->misc[NETHACK_MISC_XWAIT]) env->obs.action = ' ';
        else if (env->misc[NETHACK_MISC_YN] && floor && nethack_msg_has(env, floor, nh_nd_len(floor))) {
            // quaff: decline fountain/sink offers so the potion prompt follows;
            // eat: accept floor food except the cockatrice family
            int chose_food = 0;
            if (cmd == 'q' || chose_food || nethack_msg_contains(env, "atrice")) env->obs.action = 'n';
            else {
                env->stats.floor_eats++;
                nethack_send_key(env, 'y');
                if (stat) (*stat)++;
                return 1;
            }
        }
        else if (env->misc[NETHACK_MISC_YN] && nethack_msg_has(env, gate, nh_nd_len(gate))) {
            char cand[52];
            int n = nethack_parse_candidates(env, cand, (int)sizeof(cand));
            char want = (char)env->inv_letters[slot];
            int ok = cmd == 'w' || cmd == 't'; // any item: the suggested letters are only the weapons
            for (int j = 0; j < n; j++) {
                if (cand[j] != want) continue;
                ok = 1;
                break;
            }
            nethack_send_key(env, ok ? want : 27);
            if (!ok) {
                if (bad_pick) *bad_pick = 1;
                return 0;
            }
            if (stat) (*stat)++;
            return 1;
        }
        else return 0;
        nethack_engine_step(env);
    }
    return 0;
}

// same-slot armor swap: take off the worn piece first so upgrading is atomic
static void nethack_wear_takeoff_conflict(Nethack* env, int slot) {
    int gn = env->inv_glyphs[slot] - NH_GLYPH_OBJ_OFF;
    int cat_new = (gn >= 0 && gn < NH_NUM_OBJECTS) ? nh_obj_armcat[gn] : -1;
    if (cat_new < 0) return;
    for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) {
        if (!(env->obs.inv_state[i * NLE_INV_STATE_FIELDS + 5] & 1)) continue;
        int gi = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
        int cat_i = (gi >= 0 && gi < NH_NUM_OBJECTS) ? nh_obj_armcat[gi] : -1;
        if (cat_i == cat_new && i != slot) {
            nethack_item_use(env, 'T', NH_ND("take off"), NULL, i, NULL, NULL);
            return;
        }
    }
}

static void nethack_verb_wield(Nethack* env, int slot, int* bad_pick) {
    // re-selecting the wielded weapon unwields (keeps WIELD reversible)
    if (env->obs.inv_state[slot * NLE_INV_STATE_FIELDS + 5] & 2) {
        nethack_send_key(env, 'w');
        if (!env->obs.done && env->misc[NETHACK_MISC_YN]
            && nethack_msg_contains(env, "wield"))
            nethack_send_key(env, '-');
        env->stats.verb_uses[NETHACK_ACT_WIELD]++;
        return;
    }
    nethack_item_use(env, 'w', NH_ND("wield"), NULL, slot, &env->stats.verb_uses[NETHACK_ACT_WIELD], bad_pick);
}

// ride an engrave dialogue typing C: the dust --More-- raises xwait ALONGSIDE the getlin — clear it before typing; decline
// "add to current engraving?" so the fresh text replaces it; a wish (engrave-testing a wand of wishing) gets the list
static void nethack_engrave_text(Nethack* env, const char* c) {
    for (int i = 0; i < NETHACK_AUTODISMISS_MAX && !env->obs.done && *c; i++) {
        if (nethack_answer_wish(env)) continue;
        if (env->misc[NETHACK_MISC_XWAIT]) env->obs.action = ' ';
        else if (env->misc[NETHACK_MISC_YN]
                 && nethack_msg_contains(env, "current engraving")) env->obs.action = 'n';
        else if (env->misc[NETHACK_MISC_GETLIN]) env->obs.action = (unsigned char)*c++;
        else break;
        nethack_engine_step(env);
    }
}

// E, then the "write with" prompt's answer STYLUS; 0 when the prompt did not come
static int nethack_engrave_with(Nethack* env, int stylus) {
    env->obs.action = 'E';
    nethack_engine_step(env);
    if (env->obs.done || !env->misc[NETHACK_MISC_YN]
        || !nethack_msg_contains(env, "write with")) return 0;
    env->obs.action = stylus;
    nethack_engine_step(env);
    return 1;
}

// engrave Elbereth with a fingertip (E, '-', "Elbereth", RET) — the early
// game's strongest panic button; each stage gated on its expected prompt,
// aborts fall through to nethack_handle_prompts
static void nethack_do_elbereth(Nethack* env) {
    if (nethack_engrave_with(env, '-')) nethack_engrave_text(env, "Elbereth\r");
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
        {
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

// claim a banked skill advance the moment its notice appears (zero-turn,
// unconditionally good): #enhance, then 'a' = the first advanceable skill
static void nethack_auto_enhance(Nethack* env) {
    if (env->obs.done) return;
    if (nethack_msg_contains(env, "more confident in your")) env->enh_ready = 1;
    if (!env->enh_ready) return;
    env->enh_ready = 0;
    env->stats.enhances++;
    nethack_send_key(env, '#');
    // the extcmd prompt is NOT getlin-flagged: it renders "# " on the topline
    // and autocompletes; typing past the completion point is accepted
    if (!env->obs.done && nethack_msg_contains(env, "# ")) {
        for (const char* c = "enhance\r"; !env->obs.done && *c; c++)
            nethack_send_key(env, (unsigned char)*c);
        if (!env->obs.done && env->misc[NETHACK_MISC_XWAIT])
            nethack_send_key(env, 'a');
    }
    nethack_drain_prompts(env);
    if (!env->obs.done) nle_obs_refresh(env->ctx, &env->obs);
}
