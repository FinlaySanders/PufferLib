// NetHack env, obs layout mirrored by ocean/nethack/nethack.cu
// One env per agent, each owning an nle_ctx_t and a private vardir on tmpfs.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <assert.h>
#include <math.h>
#include <sys/stat.h>
#include <time.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <dirent.h>
#include <signal.h>
#include <pthread.h>
#ifdef __AVX2__
#include <immintrin.h>
#endif
#include "fs.h"
typedef unsigned char obs_t;
#include "pufferenv.h"

// nletypes.h, not nle.h: nle.h's `settings` macro would rewrite env->settings
#include "nletypes.h"
#define NH_DNUM_PLANES 7 // the Elemental Planes
#define NH_OTYP_AMULET_OF_YENDOR 188 // onames.h (3.6.6 and 3.6.7)

#ifdef __cplusplus
extern "C" {
#endif
extern nle_ctx_t* nle_start(nle_obs*, FILE*, nle_settings*);
extern nle_ctx_t* nle_step(nle_ctx_t*, nle_obs*);
extern nle_ctx_t* nle_obs_refresh(nle_ctx_t*, nle_obs*);
extern unsigned nle_glyph_take_rows(void) __attribute__((weak)); // map rows rewritten since the previous call; engines without it: every row
extern int nle_path_drain(nle_ctx_t*, short*, int);
extern long nle_shop_price(nle_ctx_t*);
extern int nle_terrain_underfoot(nle_ctx_t*);
extern int nle_inside_shop(nle_ctx_t*);
extern int nle_in_getpos(nle_ctx_t*) __attribute__((weak)); // getpos waits for a key: 1 a position is required, 2 ESC aborts; engines without it never wait
extern int nle_container_at(nle_ctx_t*);
extern int nle_food_underfoot(nle_ctx_t*);
extern int nle_discoveries(nle_ctx_t*);
extern int nle_peaceful_at(nle_ctx_t*, int, int);
extern int nle_lnc_bits(nle_ctx_t*);
extern void nle_weight(nle_ctx_t*, int*, int*);
extern int nle_spells(nle_ctx_t*, short*, signed char*, signed char*, int*, int);
extern int nle_cast_blocked(nle_ctx_t*);
extern int nle_intrinsics(nle_ctx_t*);
extern long nle_moves_used(nle_ctx_t*); // the moves the hero has spent (PufferHack d39f3fe)
extern int nle_known_props(nle_ctx_t*) __attribute__((weak)); // NH_KPROPS: the 32 property bits the player knows
extern int nle_type_known(nle_ctx_t*, int) __attribute__((weak)); // an identified type's appearance slot (the discoveries list), -1
extern void nle_end(nle_ctx_t*);
extern void nle_identity(nle_ctx_t*, int*, int*, int*, int*);
extern int nle_app_token(nle_ctx_t*, int, int) __attribute__((weak));
extern int nle_hole_underfoot(nle_ctx_t*) __attribute__((weak)); // NH_ACTFIX: a seen trap door or hole underfoot // NH_APPTOK: the model's token for the object at a map cell
#ifdef __cplusplus
}
#endif

#include "netlib.h"

#define OBS_SIZE NETHACK_OBS_SIZE
#define NUM_ATNS (NETHACK_ACT_SPELL + 1)
#define NH_TARGET_SIZE NETHACK_INV_SLOTS,
#define ACT_SIZES {NETHACK_NUM_ACTIONS, \
    NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, \
    NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, \
    NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, \
    NH_TARGET_SIZE NETHACK_NUM_DIRS, NETHACK_NUM_DIRS, NETHACK_NUM_DIRS, \
    NETHACK_NUM_DIRS, NETHACK_NUM_DIRS, NETHACK_NUM_DIRS, \
    NETHACK_SPELL_SLOTS}

typedef Env Nethack;
struct Env {
    // hot: the lines one step touches, in one run: the trainer row pointers and the engine handle, the engine-written block,
    // the per-step scalars, the token planes, then Stats (its every-step counters first). The object memory, reset-time,
    // render-only and rarely used state trail at the end
    Agent agents[1];
    unsigned char* action_mask;
    nle_ctx_t* ctx;
    int pending_reset; // NLE's coroutine must reset on a stepping thread
    int role_idx, race_idx, gend_idx; // multi-role identity (read back)
    int target_slot; // NH_TARGET: this step's TARGET head slot
    int ach_lev; // NH_ACH_LEV: an identified ring of levitation has been held this episode (paid once)
    int paid_depth; // NH_READY: the depth progress paid so far (capped by readiness)
    int ev_verbs[NETHACK_NUM_ACTIONS], ev_altd[3], ev_x0, ev_y0, ev_x, ev_y, ev_d0, ev_dn, ev_dl; long ev_t0, ev_epid; // NH_START_EPLOG: per-episode Astral diagnostics
    nle_obs obs;

    // NLE-written buffers. glyphs points into the agent's observation slot
    // when one is bound (the engine fills the grid in place, no copy) and at
    // glyphs_local otherwise; obs_bound is the slot it was bound to.
    short* glyphs;
    const unsigned char* obs_bound;
    long blstats[NLE_BLSTATS_SIZE];
    unsigned char message[NLE_MESSAGE_SIZE];
    int misc[NLE_MISC_SIZE];
    int internal[NLE_INTERNAL_SIZE];
    short inv_glyphs[NLE_INVENTORY_SIZE];
    short inv_true[NLE_INVENTORY_SIZE];
    unsigned char inv_letters[NLE_INVENTORY_SIZE];
    unsigned char inv_oclasses[NLE_INVENTORY_SIZE];
    short spell_ids[8];
    signed char spell_levs[8], spell_fails[8];
    int spell_knows[8]; // retention turns, 0 = forgotten (slot-faithful)
    long stall_prev_turn; // stall watchdog: last seen game turn
    int stall_ctr; // consecutive same-turn steps
    int n_spells;

    // action masks: handless-form belief, zero-time refusal count (the refusals themselves are cold)
    int cant_hold; long cant_hold_t;
    unsigned eng_n, ch_key; int ch_cls; // engine steps; message class cached per step
    int prev_dir;
    int rf_n; // refused actions remembered since the hero last spent a move

    // reward-delta trackers
    int prev_action;
    int enh_ready;
    long prev_score;
    long prev_exp;
    long prev_gold;
    long start_gold;
    long prev_time;
    int prev_depth;
    unsigned prev_floor; // dnum << 8 | dlevel at last reward; guards path attribution
    unsigned terr_floor; // dnum<<8|dlevel the object memory belongs to

    // reward coefs
    float gold_coef;
    float score_coef; // in-game score delta per step (0 = off)
    float exp_coef;
    float descent_coef;
    float floor_coef;
    float xp_coef;
    float scout_coef;
    float death_penalty;
    float mask_search20; // 1 removes SEARCH20 from the action space
    float mask_run; // 1 removes RUN from the action space
    float multi_role; // 1 = random role/race/gender/align per reset (challenge protocol)

    uint64_t tok_mon[(NH_GRID + 63) / 64], tok_item[(NH_GRID + 63) / 64]; // monster / remembered-object cells
    unsigned warn_rows; // rows that may hold a warning glyph (a superset), so the ray scan only loads candidate cells
    uint32_t tok_mon_nz, tok_item_nz; // nonzero words of tok_mon / tok_item, so the token lists read only occupied words
    long tok_hero; // hero cell those planes assumed
    Stats stats; // every-step counters first; the per-level visited map trails off
    unsigned short obj_mem[NH_GRID]; // v3: remembered floor object (item row+1; 0 none)

    // cold: trainer setup, reset-time, zero-time refusal memory, episode log, render-only and no-slot backings
    int num_agents;
    int tag;
    int boundary_reached;
    unsigned int rng; // required by vecenv.h
    unsigned long seed; // advanced each reset
    int disc0; // discoveries count at reset (episode delta = types learned)
    unsigned long long engid_tested; // letters engrave-tested this episode
    unsigned wish_done; // wish-list entries wished for this episode
    // the agent's identifications, deduced in the env from what a player sees (the engine reports stock knowledge only):
    // appearance index -> the type deduced (0 none); an open engrave-test candidate set (1 sleep or death, 2 teleportation,
    // cancellation or make invisible, 3 the same or cold), the inventory's name-tag byte; per episode
    short kn_otyp[NETHACK_APP_N];
    unsigned char kn_tag[NETHACK_APP_N];
    int kn_open; // appearances with a candidate set still open
    int engid_app; unsigned engid_tells; // an engrave-test in progress: the wand's appearance index (-1 none), the tells seen
    int engid_pre, engid_dust; // the dust step before it, and whether it wrote (then no burned engraving is under the wand)
    int wish_otyp, wish_letter, wish_ttl; // the last wish: its type, the letter the game gave it, steps left to find it
    int rf_verb[32], rf_slot[32], rf_dir[32]; long rf_at; // each one's verb, item or spell (-1 none), direction (-1 none); the move count they belong to
    int gp_len, gp_n; // getpos answers in the action whose stats.length is gp_len
    signed char inv_state[NLE_INVENTORY_SIZE * NLE_INV_STATE_FIELDS]; // item-state backing when no observation slot is bound
    Log log;
    unsigned char chars[NH_GRID]; // render only: bound when a renderer asks
    short glyphs_local[NH_GRID]; // glyph backing when no observation slot is bound
    nle_settings settings;
    char vardir[1024];
};

#include "macros.h"


// init

// demo-only obs planes; NULL in training (fills skipped)
static unsigned char* nethack_color_sink;
static unsigned char* nethack_invstr_sink;
static unsigned char* nethack_tty_chars_sink;
static signed char* nethack_tty_colors_sink;
static unsigned char* nethack_tty_cursor_sink;
static const char* nethack_options_override; // demo-only; NULL = default options

static int nethack_want_chars; // renderers/demo bind the char grid; training leaves it unfilled
// glyphs live in the agent's observation slot (the engine writes the grid where
// the trainer reads it); re-bound when the slot moves, carrying the current grid
/* source-built observation deltas (NH_SRC_SLOTS records + NH_SRC_DELTA=2): per agent row, what changed since the stager's last record.
   Map: the rows the engine flags as rewritten. Tail sections + mask: a snapshot taken at the first pack after the last record, compared
   by the stager. Rows whose snapshot was lost, rebound rows and untracked rows are sent whole. */
#define NH_OD_LO (NETHACK_OFF_BLSTATS / 32 * 32) /* the snapshot starts at the 32-B block holding the first tail byte */
#define NH_OD_TAIL (NETHACK_OBS_SIZE - NH_OD_LO)
typedef struct { unsigned packs; unsigned char full; } __attribute__((aligned(64))) NhOdAgent; /* one line per agent: borrowed steps share none */
static unsigned char* g_od_base; static long g_od_mask; static NhOdAgent* g_od_ag;
static __thread struct { int row, valid; unsigned rows; unsigned char snap[NH_OD_TAIL] __attribute__((aligned(32))), msnap[1024] __attribute__((aligned(32))); } g_od;
static inline int nh_od_row(const Nethack* env) {
    return g_od_base ? (int)(((const unsigned char*)env->agents[0].observations - g_od_base) / NETHACK_OBS_SIZE) : -1;
}
static void nethack_bind_glyphs(Nethack* env) {
    const unsigned char* base = env->agents[0].observations;
    short* target = (base && ((((uintptr_t)base + NETHACK_OFF_GLYPHS) & 1) == 0))
                    ? (short*)(base + NETHACK_OFF_GLYPHS) : env->glyphs_local;
    if (env->glyphs && env->glyphs != target) memcpy(target, env->glyphs, NH_GRID * sizeof(short));
    env->glyphs = target;
    env->obs.glyphs = target;
    // the item state lives in the row's section too (the engine rewrites the slots it changes in place); the bytes move with it
    signed char* ist = base ? (signed char*)(base + NETHACK_OFF_INVST) : env->inv_state;
    if (env->obs.inv_state && env->obs.inv_state != ist) memmove(ist, env->obs.inv_state, sizeof(env->inv_state));
    env->obs.inv_state = ist;
    if (env->obs_bound != base) { int a = nh_od_row(env); if (a >= 0) g_od_ag[a].full = 1; } /* the row moved: send it whole */
    env->obs_bound = base;
}
static void nethack_bind_obs(Nethack* env) {
    nle_obs* o = &env->obs;
    signed char* ist = o->inv_state; // kept: bind_glyphs carries the bytes only when the section moves
    memset(o, 0, sizeof(*o));
    o->inv_state = ist;
    o->colors = nethack_color_sink;
    o->inv_strs = nethack_invstr_sink;
    o->tty_chars = nethack_tty_chars_sink;
    o->tty_colors = nethack_tty_colors_sink;
    o->tty_cursor = nethack_tty_cursor_sink;
    nethack_bind_glyphs(env);
    o->blstats = env->blstats;
    o->chars = nethack_want_chars ? env->chars : NULL;
    o->message = env->message;
    o->misc = env->misc;
    o->internal = env->internal;
    o->inv_glyphs = env->inv_glyphs;
    o->inv_true_glyphs = env->inv_true;
    o->inv_letters = env->inv_letters;
    o->inv_oclasses = env->inv_oclasses;
    o->partial = 1;
}

static void nethack_init_settings(Nethack* env) {
    memset(&env->settings, 0, sizeof(env->settings));
    const char* source = getenv("NETHACKDIR");
    if (source == NULL) source = "./vendor/pufferhack/build/dat";

    if (nethack_make_vardir(source, env->vardir, sizeof(env->vardir)) != 0) {
        fprintf(stderr, "nethack: failed to create vardir from source=%s\n", source);
        strncpy(env->settings.hackdir, source, sizeof(env->settings.hackdir) - 1);
    } else {
        strncpy(env->settings.hackdir, env->vardir, sizeof(env->settings.hackdir) - 1);
    }
    env->settings.spawn_monsters = 1;
    env->settings.underfoot_glyphs = 1; // underfoot shows objects
    snprintf(env->settings.options, sizeof(env->settings.options), "@%s",
             nethack_rc_path(nethack_options_override ? nethack_options_override
                 : nethack_want_chars ? NETHACK_DEFAULT_OPTIONS : NETHACK_TRAIN_DEFAULT_OPTIONS));
    env->settings.fix_moon_phase = true; // moon phase from seed
    const char* ver = getenv("NETHACK_VERSION"); // 367: NetHack 3.6.7 as NLE 1.3.0 plays it (default 3.6.6)
    env->settings.version = ver && !strcmp(ver, "367") ? 367 : 0;
    const char* skip_logs = getenv("NLE_SKIP_GAMELOGS"); // nothing reads the log files unless asked for (recorders)
    env->settings.skip_gamelogs = skip_logs ? (*skip_logs && *skip_logs != '0') : (!nethack_options_override && !nethack_want_chars);
}

// an inventory slot whose discovered type is glyph G
static int nethack_holds_true(const Nethack* env, int g) {
    for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++) if (env->inv_true[i] == g) return 1;
    return 0;
}

void init(Nethack* env) {
    if (!nle_type_known) { fprintf(stderr, "nethack: the engine has no nle_type_known (install PufferHack 434db90 or later)\n"); abort(); }
    if (!nle_known_props) { fprintf(stderr, "NH_KPROPS: the engine has no nle_known_props (install PufferHack da1f261 or later)\n"); abort(); }
    env->seed = 0xCAFEBEEFUL + (unsigned long)env->rng; // rng = env index
    // opt into consumed-head gating (env_head_consume_map below); =0 still disables
    setenv("PUFFER_HEAD_GATING", "1", 0);
    // nle_start deferred to first puf_reset
    nethack_init_settings(env);
}

// masking


#define NETHACK_CANT_HOLD_TURNS 100
// 1 = the engine refused for want of hands, 2 = back to a handed form, 0 = neither (every refusal contains "n't ", every return starts "You ")
#define NH_AT(s, r, lit) ((r) >= sizeof(lit) - 1 && !memcmp((s), lit, sizeof(lit) - 1))
static int nethack_cant_hold_class(const char* m) {
    size_t n = strlen(m);
    if (n < 14) return 0;
    for (const char* p = m + 3; (p = (const char*) memchr(p, '\'', n - (size_t)(p - m))) != NULL; p++) {
        if (p[-1] != 'n' || p[1] != 't' || p[2] != ' ') continue;
        const char* s = p + 3; size_t r = n - (size_t)(s - m);
        if (p[-3] == 'c' && p[-2] == 'a' && (NH_AT(s, r, "even hold anything") || NH_AT(s, r, "throw or shoot without hands")
            || NH_AT(s, r, "wear any armor in your current form"))) return 1;
        if (p[-3] == 'D' && p[-2] == 'o' && (NH_AT(s, r, "be ridiculous") || NH_AT(s, r, "even bother"))) return 1;
    }
    for (const char* p = m; (p = (const char*) memchr(p, 'Y', n - (size_t)(p - m))) != NULL; p++) {
        if (p[1] != 'o' || p[2] != 'u' || p[3] != ' ') continue;
        const char* s = p + 4; size_t r = n - (size_t)(s - m);
        if (NH_AT(s, r, "return to ") || NH_AT(s, r, "turn into ") || NH_AT(s, r, "break out of your cocoon")) return 2;
    }
    return 0;
}
static void nethack_track_cant_hold(Nethack* env) { // handless polymorph: the engine refuses WIELD/THROW/WEAR/ENGRAVE for free
    if (env->cant_hold && env->blstats[NLE_BL_TIME] - env->cant_hold_t > NETHACK_CANT_HOLD_TURNS) env->cant_hold = 0;
    if (env->ch_key != env->eng_n) { env->ch_key = env->eng_n; env->ch_cls = nethack_cant_hold_class((const char*) env->message); }
    if (env->ch_cls == 1) { env->cant_hold = 1; env->cant_hold_t = env->blstats[NLE_BL_TIME]; }
    else if (env->ch_cls == 2) env->cant_hold = 0;
}
static int __attribute__((unused)) nethack_slot_usable(const Nethack* env, const Verb* verb, int i) {
    if (env->cant_hold && (verb == &NETHACK_VERBS[NETHACK_ACT_WIELD] || verb == &NETHACK_VERBS[NETHACK_ACT_THROW]
                           || verb == &NETHACK_VERBS[NETHACK_ACT_WEAR])) return 0;
    if (!(verb->item_classes & (1u << env->inv_oclasses[i]))) return 0;
    // APPLY on a container (box/bag) is a silent zero-turn no-op: the macro
    // drives no put-in/take-out menus, so it is an absorbing spam loop, not a
    // choice. Bag of tricks (spawns monsters, costs a turn) stays legal.
    if (verb == &NETHACK_VERBS[NETHACK_ACT_APPLY]) {
        int a = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
        if (a >= 189 /* LARGE_BOX */ && a <= 194 /* BAG_OF_HOLDING */) return 0;
    }
    // READ hygiene: blind reads refuse for free, and re-reading a still-fresh
    // book is a multi-turn re-study furnace; low-retention refresh stays legal
    if (verb->item_classes == ((1u << 9) | (1u << 10))) {
        if (env->blstats[NLE_BL_CONDITION] & 0x20L) return 0;
        if (env->inv_oclasses[i] == 10
            && env->inv_true[i] != NETHACK_PAD_GLYPH) {
            // only the discoveries channel names the spell (glyphs are shuffled
            // appearances), exactly when the agent could know it
            int otyp = env->inv_true[i] - NH_GLYPH_OBJ_OFF;
            for (int j = 0; j < NETHACK_SPELL_SLOTS; j++)
                if (env->spell_ids[j] == otyp && env->spell_knows[j] > 2000)
                    return 0;
        }
    }
    // WIELD while welded (known-cursed wield) refuses for free: the caller skips the whole verb when any
    // slot is welded (same predicate), so no per-slot rescan is needed here
    // TAKEOFF/REMOVE of known-cursed gear refuses for free; first attempt on
    // unknown BUC consumes a move and reveals, so it stays legal
    if ((verb == &NETHACK_VERBS[NETHACK_ACT_TAKEOFF]
         || verb == &NETHACK_VERBS[NETHACK_ACT_REMOVE])
        && env->obs.inv_state[i * NLE_INV_STATE_FIELDS + 0] == 1)
        return 0;
    int worn = env->obs.inv_state[i * NLE_INV_STATE_FIELDS + 5] & 1;
    if (verb->wornreq == WORN_ONLY) return worn;
    if (verb->wornreq == UNWORN_ONLY) {
        if (worn) return 0;
        // WEAR: mirror the engine's layering rules and known-cursed same-slot
        // swaps (56% of measured prompt aborts)
        if (verb->item_classes == (1u << 3)) {
            int gn = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
            int cat = (gn >= 0 && gn < NH_NUM_OBJECTS) ? nh_obj_armcat[gn] : -1;
            if (cat >= 0) {
                for (int j = 0; j < NETHACK_INV_SLOTS && env->inv_letters[j]; j++) {
                    if (!(env->obs.inv_state[j * NLE_INV_STATE_FIELDS + 5] & 1)) continue;
                    int gj = env->inv_glyphs[j] - NH_GLYPH_OBJ_OFF;
                    int cj = (gj >= 0 && gj < NH_NUM_OBJECTS) ? nh_obj_armcat[gj] : -1;
                    if ((cat == 0 || cat == 6) && (cj == 5 || (cat == 6 && cj == 0))) return 0;
                    if (cj == cat
                        && env->obs.inv_state[j * NLE_INV_STATE_FIELDS + 0] == 1) return 0;
                }
            }
        }
        return 1;
    }
    return 1;
}

// visible HOSTILE target (monster/detected/warning glyph) on the ray within
// 8 tiles. A peaceful in the line blocks the shot: ranged attacks have no
// "really attack?" prompt, so aiming at (or through) a watchman starts a war
// ray (dx, dy)'s first monster within 8: 0 none, 1 hostile, 2 peaceful (nethack_ray_target is 1 for hostile)
static int nethack_ray_first(Nethack* env, int dx, int dy) {
    long hx = env->blstats[NLE_BL_X], hy = env->blstats[NLE_BL_Y];
    for (int k = 1; k <= 8; k++) {
        long x = hx + dx * k, y = hy + dy * k;
        if (x < 0 || x >= NH_COLS || y < 0 || y >= NH_ROWS) return 0;
        long c = y * NH_COLS + x;
        if (!((env->tok_mon[c >> 6] >> (c & 63)) & 1) && !((env->warn_rows >> y) & 1)) continue;
        int gl = env->glyphs[c];
        if ((gl >= 0 && gl < NETHACK_NUMMONS) || (gl >= 762 && gl < 1144) || (gl >= 5589 && gl < 5595))
            return nle_peaceful_at(env->ctx, (int)x + 1, (int)y) ? 2 : 1;
    }
    return 0;
}
static int nethack_ray_target(Nethack* env, int dx, int dy) {
    long hx = env->blstats[NLE_BL_X], hy = env->blstats[NLE_BL_Y];
    for (int k = 1; k <= 8; k++) {
        long x = hx + dx * k, y = hy + dy * k;
        if (x < 0 || x >= NH_COLS || y < 0 || y >= NH_ROWS) return 0;
        long c = y * NH_COLS + x;
        if (!((env->tok_mon[c >> 6] >> (c & 63)) & 1) && !((env->warn_rows >> y) & 1)) continue; // no monster glyph, no warning in the row
        int gl = env->glyphs[c];
        if ((gl >= 0 && gl < NETHACK_NUMMONS)
            || (gl >= 762 && gl < 1144)
            || (gl >= 5589 && gl < 5595))
            return !nle_peaceful_at(env->ctx, (int)x + 1, (int)y);
    }
    return 0;
}
static int nethack_ray_box_empty(const Nethack* env) { // no ray candidate within 8 cells of the hero: every ray_target is 0
    long hx = env->blstats[NLE_BL_X], hy = env->blstats[NLE_BL_Y];
    if (hx < 0 || hx >= NH_COLS || hy < 0 || hy >= NH_ROWS) return 0;
    long y0 = hy > 8 ? hy - 8 : 0, y1 = hy + 8 < NH_ROWS - 1 ? hy + 8 : NH_ROWS - 1;
    long x0 = hx > 8 ? hx - 8 : 0, x1 = hx + 8 < NH_COLS - 1 ? hx + 8 : NH_COLS - 1;
    if (env->warn_rows & ((2u << y1) - (1u << y0))) return 0;
    if (!env->tok_mon_nz) return 1; // no monster cell anywhere
    uint64_t m = (1ull << (x1 - x0 + 1)) - 1, any = 0;
    for (long y = y0; y <= y1; y++) {
        long c = y * NH_COLS + x0, w = c >> 6, b = c & 63;
        uint64_t hi = w + 1 < (NH_GRID + 63) / 64 ? env->tok_mon[w + 1] : 0;
        any |= ((env->tok_mon[w] >> b) | ((hi << 1) << (63 - b))) & m; // bits c .. c + 16
    }
    return any == 0;
}

#ifdef __AVX2__
// per-slot masks over the first 32 * halves slots (2: all of them): classes (cut to pre_m), wands, cursed / worn / wielded state (the
// first 4 * nq slots)
// (state field 0 = BUC, 1 cursed; field 5 bit 0 worn = word bit 40, bit 1 wielded = bit 41), armour and container glyph ranges
static inline __attribute__((always_inline)) void nh_slot_masks(const Nethack* env, const int halves, const int nq, __m256i o0, __m256i o1,
        uint64_t pre_m, uint64_t let_m, unsigned long long* class_m, unsigned long long* wand, unsigned long long* cursed,
        unsigned long long* worn, unsigned long long* wep, unsigned long long* arm, unsigned long long* cont) {
#pragma GCC unroll 32
    for (int c = 0; c < NETHACK_NUM_OCLASSES; c++) {
        uint64_t eq = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(o0, _mm256_set1_epi8((char)c)));
        if (halves > 1) eq |= (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(o1, _mm256_set1_epi8((char)c))) << 32;
        class_m[c] = pre_m & eq;
        if (c == 11) *wand = eq & let_m;
    }
    const __m256i lo8 = _mm256_set1_epi64x(0xff), one = _mm256_set1_epi64x(1);
    unsigned long long cu = 0, wo = 0, wi = 0;
    for (int q = 0; q < nq; q++) { // the state words of the lettered slots, four at a time
        __m256i v = _mm256_loadu_si256((const __m256i*)(env->obs.inv_state + 32 * q));
        cu |= (unsigned long long)_mm256_movemask_pd(_mm256_castsi256_pd(_mm256_cmpeq_epi64(_mm256_and_si256(v, lo8), one))) << (4 * q);
        wo |= (unsigned long long)_mm256_movemask_pd(_mm256_castsi256_pd(_mm256_slli_epi64(v, 23))) << (4 * q);
        wi |= (unsigned long long)_mm256_movemask_pd(_mm256_castsi256_pd(_mm256_slli_epi64(v, 22))) << (4 * q);
    }
    *cursed = cu, *worn = wo, *wep = wi;
    const __m256i a_lo = _mm256_set1_epi16(NH_GLYPH_OBJ_OFF + 70), a_hi = _mm256_set1_epi16(NH_GLYPH_OBJ_OFF + 150); // armour otyps 71..149
    const __m256i c_lo = _mm256_set1_epi16(NH_GLYPH_OBJ_OFF + 188), c_hi = _mm256_set1_epi16(NH_GLYPH_OBJ_OFF + 195); // LARGE_BOX .. BAG_OF_HOLDING
    __m256i ar[4], co[4];
    for (int q = 0; q < 2 * halves; q++) {
        __m256i g = _mm256_loadu_si256((const __m256i*)(env->inv_glyphs + 16 * q));
        ar[q] = _mm256_and_si256(_mm256_cmpgt_epi16(g, a_lo), _mm256_cmpgt_epi16(a_hi, g));
        co[q] = _mm256_and_si256(_mm256_cmpgt_epi16(g, c_lo), _mm256_cmpgt_epi16(c_hi, g));
    }
#define NH_CELLS32(a, b) ((uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_permute4x64_epi64(_mm256_packs_epi16((a), (b)), 0xD8)))
    *arm = NH_CELLS32(ar[0], ar[1]), *cont = NH_CELLS32(co[0], co[1]);
    if (halves > 1) *arm |= NH_CELLS32(ar[2], ar[3]) << 32, *cont |= NH_CELLS32(co[2], co[3]) << 32;
#undef NH_CELLS32
}
#endif
// item slot heads before the per-step ray filter (bit i = slot i): per-slot facts as bitmasks in one walk, the
// verb x class union unrolled over the constant verb table, the WEAR layering rule as per-category slot masks
static void nethack_item_cands(const Nethack* env, unsigned long long* cand_out, unsigned long long* wand_out) { // cand_out by slot head; wand_out: lettered wand slots
    unsigned long long class_m[NETHACK_NUM_OCLASSES + 1] = {0}, catm[8] = {0}; // class_m[18], catm[0]: not counted
    unsigned long long worn_a = 0, cursed_a = 0, cont_m = 0, wep_cursed = 0;
    unsigned int worn_cats = 0, worn_cursed_cats = 0; // worn armour categories over every lettered slot (the WEAR layering rule)
#ifdef __AVX2__
    // every per-slot fact from whole-vector compares: letters and classes as bytes, the 8-byte state words four slots at a
    // time, container / armour glyph ranges as 16-bit lanes; armour categories looked up only for the few armour glyphs.
    // Loads run up to 18 bytes past an array into the next Env field (lanes >= 55 masked off).
    static_assert(offsetof(Nethack, inv_true) == offsetof(Nethack, inv_glyphs) + sizeof(((Nethack*)0)->inv_glyphs)
                   && offsetof(Nethack, inv_oclasses) + 64 <= sizeof(Nethack)
                   && offsetof(Nethack, inv_state) + 14 * 32 <= sizeof(Nethack) && NETHACK_OFF_INVST + 14 * 32 <= NETHACK_OBS_SIZE,
                   "slot vector loads stay in Env and in the observation row");
    const unsigned long long slot_m = (1ULL << NETHACK_INV_SLOTS) - 1;
    const __m256i z = _mm256_setzero_si256();
    const __m256i l0 = _mm256_loadu_si256((const __m256i*)env->inv_letters), l1 = _mm256_loadu_si256((const __m256i*)(env->inv_letters + 32));
    uint64_t zero_m = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(l0, z)) | (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(l1, z)) << 32;
    int m = __builtin_ctzll(zero_m | ~slot_m); // lettered slots
    const __m256i o0 = _mm256_loadu_si256((const __m256i*)env->inv_oclasses), o1 = _mm256_loadu_si256((const __m256i*)(env->inv_oclasses + 32));
    const __m256i top = _mm256_set1_epi8(NETHACK_NUM_OCLASSES - 1);
    uint64_t ok = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_min_epu8(o0, top), o0))
                | (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_min_epu8(o1, top), o1)) << 32;
    int inv_n = __builtin_ctzll(~ok | 1ULL << m); // the class-ordered prefix (padded tail stops it)
    unsigned long long pre_m = (1ULL << inv_n) - 1, let_m = (1ULL << m) - 1, wep_a = 0, arm_m = 0;
    // every mask below is cut to the lettered prefix, so an inventory within the first 32 slots reads half the vectors
    // the state masks are read only for the lettered slots (every use is cut to them)
    if (m > 32) nh_slot_masks(env, 2, (m + 3) >> 2, o0, o1, pre_m, let_m, class_m, wand_out, &cursed_a, &worn_a, &wep_a, &arm_m, &cont_m);
    else nh_slot_masks(env, 1, (m + 3) >> 2, o0, o1, pre_m, let_m, class_m, wand_out, &cursed_a, &worn_a, &wep_a, &arm_m, &cont_m);
    cursed_a &= let_m, worn_a &= let_m, wep_cursed = cursed_a & wep_a & let_m;
    arm_m &= let_m;
    for (unsigned long long c = arm_m; c; c &= c - 1) {
        int i = __builtin_ctzll(c), k = nh_obj_armcat[env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF]; // 0..6 over the armour range
        unsigned w = (unsigned)(worn_a >> i) & 1u;
        catm[k + 1] |= 1ULL << i;
        worn_cats |= w << k;
        worn_cursed_cats |= (w & (unsigned)(cursed_a >> i)) << k;
    }
#else
    int m = 0; // lettered slots
    while (m < NETHACK_INV_SLOTS && env->inv_letters[m]) m++;
    int inv_n = 0; // the class-ordered prefix (padded tail stops it)
    while (inv_n < m && env->inv_oclasses[inv_n] < NETHACK_NUM_OCLASSES) inv_n++;
    for (int i = 0; i < m; i++) {
        unsigned long long bit = 1ULL << i;
        uint64_t st; memcpy(&st, env->obs.inv_state + i * NLE_INV_STATE_FIELDS, 8);
        unsigned s0 = (unsigned)(st & 0xff), s5 = (unsigned)(st >> 40) & 0xff;
        unsigned long long cur = (unsigned long long)(s0 == 1) << i;
        worn_a |= (unsigned long long)(s5 & 1) << i;
        cursed_a |= cur;
        wep_cursed |= cur & ((unsigned long long)((s5 >> 1) & 1) << i);
        class_m[i < inv_n ? env->inv_oclasses[i] : NETHACK_NUM_OCLASSES] |= bit;
        int gn = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
        catm[(unsigned)gn < NH_NUM_OBJECTS ? nh_obj_armcat[gn] + 1 : 0] |= bit;
        cont_m |= (unsigned long long)((unsigned)(gn - 189) <= 194 - 189) << i; // LARGE_BOX .. BAG_OF_HOLDING
    }
    *wand_out = 0;
    for (int i = 0; i < m; i++) *wand_out |= (unsigned long long)(env->inv_oclasses[i] == 11) << i;
    for (int k = 0; k < 7; k++) {
        worn_cats |= (unsigned)((catm[k + 1] & worn_a) != 0) << k;
        worn_cursed_cats |= (unsigned)((catm[k + 1] & worn_a & cursed_a) != 0) << k;
    }
#endif
    unsigned long long inv_m = (1ULL << inv_n) - 1;
    unsigned long long worn_m = worn_a & inv_m, cursed_m = cursed_a & inv_m;
    cont_m &= inv_m;
    int welded = wep_cursed != 0;
    unsigned long long book_fresh_m = 0;
    for (unsigned long long c = class_m[10]; c; c &= c - 1) {
        int i = __builtin_ctzll(c);
        if (env->inv_true[i] == NETHACK_PAD_GLYPH) continue;
        int otyp = env->inv_true[i] - NH_GLYPH_OBJ_OFF;
        for (int j = 0; j < NETHACK_SPELL_SLOTS; j++)
            if (env->spell_ids[j] == otyp && env->spell_knows[j] > 2000) { book_fresh_m |= 1ULL << i; break; }
    }
    unsigned long long wear_blk = ((catm[1] | catm[7]) & (0ULL - ((worn_cats >> 5) & 1))) | (catm[7] & (0ULL - (worn_cats & 1)));
    for (unsigned c = worn_cursed_cats; c; c &= c - 1) wear_blk |= catm[__builtin_ctz(c) + 1];
    int blind = (env->blstats[NLE_BL_CONDITION] & 0x20L) != 0;
    // APPLY past the tools, as the engine offers them (apply.c getobj): a wand breaks (St 10), an axe, mattock or bullwhip
    // swings the chosen way, known oil lights, a cream pie or a eucalyptus leaf; pole-arms (a map position) and stones (a
    // second item) wait for those arguments
    unsigned long long apply_m = class_m[6] | (env->blstats[NLE_BL_STR125] >= 10 ? class_m[11] : 0);
    for (unsigned long long c = class_m[2] | class_m[7] | class_m[8]; c; c &= c - 1) {
        int i = __builtin_ctzll(c), ot = env->inv_glyphs[i] - NH_GLYPH_OBJ_OFF;
        int ok = ot == 27 || ot == 28 || ot == 50 || ot == 64 || ot == 251 || ot == 262 // AXE BATTLE_AXE DWARVISH_MATTOCK BULLWHIP EUCALYPTUS_LEAF CREAM_PIE
                 || env->inv_true[i] == NH_GLYPH_OBJ_OFF + 296; // POT_OIL, known
        apply_m |= (unsigned long long)ok << i;
    }
#pragma GCC unroll 32
    for (int a = 0; a < NETHACK_NUM_ACTIONS; a++) {
        const Verb* verb = &NETHACK_VERBS[a];
        if (verb->head < 0) continue; // direct verb, no item argument
        unsigned long long cand = 0;
        if (__builtin_popcount(verb->item_classes & ((1u << NETHACK_NUM_OCLASSES) - 1u)) > NETHACK_NUM_OCLASSES / 2) {
            cand = inv_m; // most classes (DROP): every class-ordered slot minus the excluded classes' slots
#pragma GCC unroll 32
            for (int c = 0; c < NETHACK_NUM_OCLASSES; c++)
                if (!(verb->item_classes >> c & 1)) cand &= ~class_m[c];
        } else {
#pragma GCC unroll 32
            for (int c = 0; c < NETHACK_NUM_OCLASSES; c++)
                if (verb->item_classes >> c & 1) cand |= class_m[c];
        }
        if (a == NETHACK_ACT_WIELD && welded) cand = 0;
        if (env->cant_hold && (a == NETHACK_ACT_WIELD || a == NETHACK_ACT_THROW || a == NETHACK_ACT_WEAR)) cand = 0;
        if (a == NETHACK_ACT_APPLY) cand &= ~cont_m;
        if (a == NETHACK_ACT_WIELD || a == NETHACK_ACT_THROW) cand &= ~worn_m; // worn armour and accessories refuse
        if (a == NETHACK_ACT_THROW) cand &= ~wep_cursed; // so does a welded weapon
        if (a == NETHACK_ACT_APPLY) cand &= apply_m;
        if (verb->item_classes == ((1u << 9) | (1u << 10))) cand = blind ? 0 : cand & ~book_fresh_m;
        if (a == NETHACK_ACT_TAKEOFF || a == NETHACK_ACT_REMOVE) cand &= ~cursed_m;
        if (verb->wornreq == WORN_ONLY) cand &= worn_m;
        else if (verb->wornreq == UNWORN_ONLY) {
            cand &= ~worn_m;
            if (verb->item_classes == (1u << 3)) cand &= ~wear_blk; // suit/shirt under a cloak, shirt under a suit, known-cursed same-slot swap
        }
        cand_out[verb->head] = cand;
    }
}
// branch-free bit expansions: per-game data-dependent loop exits mispredict when a core rotates through many games
static uint64_t nh_bb_lut[256];
static uint64_t nh_row_m[NH_ROWS][4] __attribute__((aligned(32))); // per map row: the 79 ones at its bit offset base & 63, as words w .. w + 3 (base = 79 * row)
__attribute__((constructor)) static void nh_bit_luts(void) {
    for (int b = 0; b < 256; b++) { uint64_t v = 0;
        for (int i = 0; i < 8; i++) if (b >> i & 1) v |= 1ull << (8 * i);
        nh_bb_lut[b] = v; }
    for (int y = 0; y < NH_ROWS; y++) {
        const int s = (y * NH_COLS) & 63;
        nh_row_m[y][0] = ~0ull << s;
        nh_row_m[y][1] = s ? ~0ull >> (64 - s) | 0x7fffull << s : 0x7fffull;
        nh_row_m[y][2] = s ? 0x7fffull >> (64 - s) : 0;
    }
}
static inline void nh_bits_to_bytes(unsigned char* dst, unsigned long long bits, int n) { // dst[k] = bit k of bits, k < n (n >= 8)
#ifdef __AVX2__
    if (n == 55) { // the slot heads: bytes 0-31 and 23-54 (the overlap written twice, same values), each a byte shuffle of one
                   // broadcast, the byte's bit kept and clamped to 1
        const __m256i v = _mm256_set1_epi64x((long long)bits), one = _mm256_set1_epi8(1);
        const __m256i s0 = _mm256_setr_epi8(0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3);
        const __m256i s1 = _mm256_setr_epi8(2, 3, 3, 3, 3, 3, 3, 3, 3, 4, 4, 4, 4, 4, 4, 4, 4, 5, 5, 5, 5, 5, 5, 5, 5, 6, 6, 6, 6, 6, 6, 6);
        const __m256i m0 = _mm256_set1_epi64x((long long)0x8040201008040201ULL), m1 = _mm256_set1_epi64x((long long)0x4020100804020180ULL);
        _mm256_storeu_si256((__m256i*)dst, _mm256_min_epu8(_mm256_and_si256(_mm256_shuffle_epi8(v, s0), m0), one));
        _mm256_storeu_si256((__m256i*)(dst + 23), _mm256_min_epu8(_mm256_and_si256(_mm256_shuffle_epi8(v, s1), m1), one));
        return;
    }
#endif
    int j = 0;
    for (; j + 8 <= n; j += 8) { uint64_t v = nh_bb_lut[(bits >> j) & 0xff]; memcpy(dst + j, &v, 8); }
    if (j < n) { uint64_t v = nh_bb_lut[(bits >> (n - 8)) & 0xff]; memcpy(dst + n - 8, &v, 8); }
}
static inline int nh_bitset_cells(const uint64_t* words, uint32_t nz, int* out, int cap) { // set-bit indices in order (nz: nonzero words), the first cap; out[cap + 4]
    int n = 0;
    for (; nz; nz &= nz - 1) {
        int w = __builtin_ctz(nz), base = w * 64, p = n < cap ? n : cap;
        uint64_t b = words[w];
        n += __builtin_popcountll(b);
        // the first four set bits without a data-dependent exit (an emptied word writes past the count, into later
        // entries or the slack); denser words finish in the loop
#pragma GCC unroll 4
        for (int j = 0; j < 4; j++, b &= b - 1) out[p + j] = base + __builtin_ctzll(b | 1ull << 63);
        if (__builtin_expect(b != 0, 0)) // a word with more than four (rare): the rest one at a time
            for (p += 4; b && p < cap; b &= b - 1) out[p++] = base + __builtin_ctzll(b);
    }
    return n < cap ? n : cap;
}
// mon_cell: the tok_mon cells in order (nmon < 256: all of them); price: the shop price the observation asked for at engine step price_eng
static int nh_exp_max = -1; // NH_EXP_MAX=1: the exp term pays only above the episode's best
static void nethack_compute_mask(Nethack* env, const int* mon_cell, int nmon, long price, unsigned price_eng) {
    nethack_track_cant_hold(env);
    unsigned char* mask = env->action_mask;
    memset(mask, 1, NETHACK_NUM_ACTIONS);
    // the per-step verb tests below store their byte (each verb's first write) instead of branching to a 0 store;
    // x != 0.0f (NaN included) is a nonzero float without its sign bit
    uint32_t s20, run;
    memcpy(&s20, &env->mask_search20, 4), memcpy(&run, &env->mask_run, 4);
    mask[NETHACK_ACT_SEARCH20] = (s20 << 1) == 0;
    mask[NETHACK_ACT_RUN] = (run << 1) == 0;
    mask[NETHACK_ACT_EAT] = env->blstats[NLE_BL_HUNGER] != 0; // choke gate

    // underfoot
    long hero_x = env->blstats[NLE_BL_X], hero_y = env->blstats[NLE_BL_Y];
    int underfoot = (hero_x >= 0 && hero_x < NH_COLS && hero_y >= 0 && hero_y < NH_ROWS)
           ? env->glyphs[hero_y * NH_COLS + hero_x] : -1;
    int on_object = (underfoot >= NETHACK_GLYPH_OBJ_LO && underfoot < NETHACK_GLYPH_OBJ_HI);
    int on_corpse = (underfoot >= NETHACK_GLYPH_BODY_OFF
                     && underfoot < NETHACK_GLYPH_BODY_OFF + NETHACK_NUMMONS);

    // terrain, not the map glyph: an object on the tile occludes the stairs
    // (underfoot_glyphs shows the top item), which used to mask DOWN off and
    // strand the agent on a littered staircase
    int terrain = nle_terrain_underfoot(env->ctx);
    mask[NETHACK_ACT_DOWN] = (terrain == NETHACK_GLYPH_DNSTAIR) | (terrain == NETHACK_GLYPH_DNLADDER);
    if (nle_hole_underfoot) mask[NETHACK_ACT_DOWN] |= (unsigned char)(nle_hole_underfoot(env->ctx) != 0); // '>' plunges through it
    mask[NETHACK_ACT_UP] = ((terrain == NETHACK_GLYPH_UPSTAIR) | (terrain == NETHACK_GLYPH_UPLADDER))
                           & (env->blstats[NLE_BL_DEPTH] > 1); // declined exit
    mask[NETHACK_ACT_PICKUP] = (unsigned char)(on_object | on_corpse);
    mask[NETHACK_ACT_ALTAR_ID] = terrain == NETHACK_GLYPH_ALTAR;
    if (terrain == NETHACK_GLYPH_ALTAR && env->blstats[NLE_BL_DNUM] == NH_DNUM_PLANES) env->stats.on_astral_altar = 1;
    // presence is public (the container renders); locked/empty is learnable
    mask[NETHACK_ACT_TIP] = nle_container_at(env->ctx) != 0;

    // engrave-test needs an unidentified wand not yet tested this episode:
    // one test prints all its information, re-testing just drains charges
    unsigned long long cands[NETHACK_SLOT_HEADS], wand_m; // by slot head
    nethack_item_cands(env, cands, &wand_m);
    int unid_wand = 0;
    for (; wand_m; wand_m &= wand_m - 1) {
        int i = __builtin_ctzll(wand_m);
        if (env->obs.inv_state[i * NLE_INV_STATE_FIELDS + 6] != 0) continue;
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
                                   | ((env->blstats[NLE_BL_CONDITION] & 0x400L) != 0) | ((env->internal[6] & 4) != 0));
    mask[NETHACK_ACT_ENGRAVE_ID] = (unsigned char)(unid_wand & mask[NETHACK_ACT_ELBERETH] & ((env->blstats[NLE_BL_CONDITION] & 0x20L) == 0));

    // spell-slot head: castable iff still known (retention > 0) and Pw covers
    // 5 * level; fail% is deliberately NOT masked (it's in the obs)
    unsigned char* sp = mask + NETHACK_NUM_ACTIONS + NETHACK_SLOT_HEADS * NETHACK_INV_SLOTS
                        + NETHACK_DIR_HEADS * NETHACK_NUM_DIRS;
    memset(sp, 0, NETHACK_SPELL_SLOTS);
    int castable = 0;
    for (int s = 0; s < env->n_spells && s < NETHACK_SPELL_SLOTS; s++) {
        if (env->spell_ids[s] > 0 && env->spell_knows[s] > 0
            && env->blstats[NLE_BL_ENE] >= 5L * (long)env->spell_levs[s]) {
            sp[s] = 1;
            castable = 1;
        }
    }
    if (!castable) sp[0] = 1; // unconsumed head still needs a legal entry
    // CAST zero-turn refusal mirror (engine predicate: stun, chant, freehand,
    // too-weak, hunger): a free refusal never advances the clock, so the
    // blocking condition can never expire -- self-sealing wedge
    int cast_blocked = castable && nle_cast_blocked(env->ctx);
    if (!castable || env->blstats[NLE_BL_HUNGER] >= 3 || cast_blocked) // public hunger band, not the exact counter
        mask[NETHACK_ACT_CAST] = 0;
    // shop goods we can't pay for: picking them up incurs a bill the agent
    // has no way to settle, so gate on affordability (price is quoted to the
    // player on arrival, so this is public information)
    long shop_price = price_eng == env->eng_n ? price : nle_shop_price(env->ctx); // a pure query: reused unless the engine stepped since
    if (shop_price > env->blstats[NLE_BL_GOLD]) mask[NETHACK_ACT_PICKUP] = 0;

    // item slot heads. Exact shortcuts: the class set carried in inventory
    // decides at the predicate's first test, so a verb whose classes are all
    // absent has no usable slot without walking them; the WIELD weld scan
    // reads no per-slot state, so it runs once instead of once per slot.
    // no usable item: slot 0 stays legal (the bits cand | (cand == 0)) and the verb goes off, unless EAT has actual floor food
    // underfoot (any-object gating kept EAT legal on inedible piles -- refusal loop); unrolled over the verb table, no branch per head
    const int eat_h = NETHACK_VERBS[NETHACK_ACT_EAT].head;
    const int floor_food = (on_object || on_corpse) && !cands[eat_h] && nle_food_underfoot(env->ctx);
#pragma GCC unroll 32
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
    mask[NETHACK_ACT_APPLYDOWN] = (unsigned char)(nethack_digger_slot(env) >= 0 && !(env->blstats[NLE_BL_CONDITION] & 0x400L));
    mask[NETHACK_ACT_CASTSELF] = mask[NETHACK_ACT_CAST];


    // per-verb dir rows: wall legality; THROW/ZAP use target rays (all-1 fallback)
    unsigned char* dirs = mask + NETHACK_NUM_ACTIONS + NETHACK_SLOT_HEADS * NETHACK_INV_SLOTS;
    int on_door = (tg >= 12 && tg <= 14);
    if (hero_x >= 1 && hero_x < NH_COLS - 1 && hero_y >= 1 && hero_y < NH_ROWS - 1) {
        // every neighbour in the map: the rows below as bit masks (bit d = direction d) over
        // one read of the eight neighbours; each adjacent monster's attitude asked once for MOVE and RUN
        const short* gc = env->glyphs + hero_y * NH_COLS + hero_x;
        unsigned wall = 0, mon = 0, door = 0, peace = 0;
#ifdef __AVX2__
        { // the neighbours in direction order N S W E NW NE SW SE from the rows above and below (cells x-1 .. x+2; the last one
          // is unused and, below row 19, one cell past the grid, inside the observation or Env) and the hero's row, then the
          // three range tests on all eight
            static_assert(NETHACK_OFF_BLSTATS == NETHACK_OFF_GLYPHS + NH_GRID * 2
                          && offsetof(Nethack, glyphs_local) + sizeof(((Nethack*)0)->glyphs_local) + 2 <= sizeof(Nethack), "a cell past the grid is readable");
            uint64_t up, dn, row;
            memcpy(&up, gc - NH_COLS - 1, 8), memcpy(&dn, gc + NH_COLS - 1, 8), memcpy(&row, gc - 1, 8);
            __m128i ab = _mm_set_epi64x((long long)dn, (long long)up), c = _mm_cvtsi64_si128((long long)row);
            __m128i g = _mm_or_si128(_mm_shuffle_epi8(ab, _mm_setr_epi8(2, 3, 10, 11, -1, -1, -1, -1, 0, 1, 4, 5, 8, 9, 12, 13)),
                                     _mm_shuffle_epi8(c, _mm_setr_epi8(-1, -1, -1, -1, 0, 1, 4, 5, -1, -1, -1, -1, -1, -1, -1, -1)));
            __m128i lt_dr = _mm_cmpgt_epi16(_mm_set1_epi16(NETHACK_WALL_GLYPH_HI + 1), g); // g <= wall hi (2370), below the doors
            __m128i wl = _mm_and_si128(_mm_cmpgt_epi16(g, _mm_set1_epi16(NETHACK_WALL_GLYPH_LO - 1)), lt_dr);
            __m128i mn = _mm_and_si128(_mm_cmpgt_epi16(g, _mm_set1_epi16(-1)), _mm_cmpgt_epi16(_mm_set1_epi16(381), g));
            __m128i dr = _mm_andnot_si128(lt_dr, _mm_cmpgt_epi16(_mm_set1_epi16(2374), g));
            unsigned wm = (unsigned)_mm_movemask_epi8(_mm_packs_epi16(wl, mn));
            wall = wm & 0xffu, mon = wm >> 8, door = (unsigned)_mm_movemask_epi8(_mm_packs_epi16(dr, dr)) & 0xffu;
        }
#else
#pragma GCC unroll 8
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            int g = gc[NETHACK_DIR_DY[d] * NH_COLS + NETHACK_DIR_DX[d]];
            wall |= (unsigned)(g >= NETHACK_WALL_GLYPH_LO && g <= NETHACK_WALL_GLYPH_HI) << d;
            mon |= (unsigned)(g >= 0 && g < 381) << d;
            door |= (unsigned)(g >= 2371 && g <= 2373) << d;
        }
#endif
        unsigned legal = ~wall & 0xffu;
        if (!legal) legal = 0xffu;
        for (unsigned m = mon & legal; m; m &= m - 1) {
            int d = __builtin_ctz(m);
            if (nle_peaceful_at(env->ctx, (int)(hero_x + NETHACK_DIR_DX[d]) + 1, (int)(hero_y + NETHACK_DIR_DY[d]))) peace |= 1u << d;
        }
        unsigned mv = legal & ~((mon & peace) | (0xf0u & (on_door ? 0xffu : door))); // peaceful-adjacent and diagonal-door moves
        unsigned rn = legal & ~(mon & ~peace); // a run at an adjacent hostile
        uint64_t rows[NETHACK_DIR_HEADS] = {nh_bb_lut[mv ? mv : legal], nh_bb_lut[rn ? rn : legal], nh_bb_lut[legal], nh_bb_lut[legal], nh_bb_lut[legal], nh_bb_lut[legal]};
        rows[5] = nh_bb_lut[0xffu]; // APPLY: a digging tool digs into the wall
        memcpy(dirs, rows, sizeof rows);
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
                && nle_peaceful_at(env->ctx, (int)col + 1, (int)row)) {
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
            if (g >= 0 && g < 381 && !nle_peaceful_at(env->ctx, (int)col + 1, (int)row))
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
    long ry0 = hero_y > 8 ? hero_y - 8 : 0, ry1 = hero_y + 8 < NH_ROWS - 1 ? hero_y + 8 : NH_ROWS - 1;
    if (hero_x >= 0 && hero_x < NH_COLS && hero_y >= 0 && hero_y < NH_ROWS && nmon < 256
        && !(env->warn_rows & ((2u << ry1) - (1u << ry0)))) {
        // no warning row in reach: a ray's first target is its nearest monster cell holding a target glyph (the
        // ray cells before it lie in the map), so only the listed monster cells are visited
        static const signed char dir_of[9] = {4, 0, 5, 2, -1, 3, 6, 1, 7}; // (sign dy + 1) * 3 + sign dx + 1 -> d
        int bk[NETHACK_NUM_DIRS], bc[NETHACK_NUM_DIRS];
        unsigned have = 0; // rays with a target glyph within 8
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) bk[d] = 9, bc[d] = 0;
        for (int i = 0; i < nmon; i++) {
            int c = mon_cell[i], dx = c % NH_COLS - (int)hero_x, dy = c / NH_COLS - (int)hero_y;
            int ax = abs(dx), ay = abs(dy), k = ax > ay ? ax : ay;
            if (k == 0 || k > 8 || (ax && ay && ax != ay)) continue; // on no ray within 8
            int gl = env->glyphs[c];
            if (!((gl >= 0 && gl < NETHACK_NUMMONS) || (gl >= 762 && gl < 1144) || (gl >= 5589 && gl < 5595))) continue;
            int d = dir_of[((dy > 0) - (dy < 0) + 1) * 3 + (dx > 0) - (dx < 0) + 1];
            if (k < bk[d]) bk[d] = k, bc[d] = c, have |= 1u << d;
        }
        for (unsigned m = have; m; m &= m - 1) { // attitudes asked in direction order, only on the rays that have a target
            int d = __builtin_ctz(m);
            int pc = nle_peaceful_at(env->ctx, bc[d] % NH_COLS + 1, bc[d] / NH_COLS);
            tbits |= (unsigned)!pc << d, pbits |= (unsigned)(pc != 0) << d;
        }
    } else if (!nethack_ray_box_empty(env))
        for (int d = 0; d < NETHACK_NUM_DIRS; d++) {
            int r = nethack_ray_first(env, NETHACK_DIR_DX[d], NETHACK_DIR_DY[d]);
            tbits |= (unsigned)(r == 1) << d, pbits |= (unsigned)(r == 2) << d;
        }
    const uint64_t trow = nh_bb_lut[tbits ? tbits : 0xffu]; // no target: every direction
    memcpy(tdirs, &trow, 8);
    const uint64_t zrow = nh_bb_lut[(0xffu & ~pbits) ? (0xffu & ~pbits) : 0xffu]; // dig, freeze, open: any ray but a peaceful's
    memcpy(dirs + nethack_dir_head(NETHACK_ACT_ZAP) * NETHACK_NUM_DIRS, &zrow, 8);

    // refused actions: an action the game refused (it spent no move) stays off until the hero spends a move. The item
    // verbs lose that item, the spells that spell, MOVE/RUN/KICK that direction, the rest the verb; a verb whose row empties
    // goes off with every verb that shares the row
    if (env->rf_n && nle_moves_used(env->ctx) == env->rf_at) {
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

// observations

#ifdef __AVX2__
// words w .. w + 3 of a cell bitmap set to a row's bits there (d: the row shifted to bit base & 63; m: the same of all-ones; words the
// row misses are stored back unchanged, up to two past the plane's end), nz updated with those words' nonzero bits (past the end too)
static_assert(offsetof(Nethack, tok_item) == offsetof(Nethack, tok_mon) + sizeof(((Nethack*)0)->tok_mon)
              && offsetof(Nethack, tok_item) + sizeof(((Nethack*)0)->tok_item) + 16 <= offsetof(Nethack, tok_hero),
              "a row insert's words past tok_mon are tok_item's, past tok_item warn_rows and the nz words (written after the rows)");
static inline uint32_t nethack_put_row(uint64_t* map, uint32_t nz, int w, __m256i m, __m256i d) {
    const __m256i a = _mm256_or_si256(_mm256_andnot_si256(m, _mm256_loadu_si256((const __m256i*)(map + w))), d);
    _mm256_storeu_si256((__m256i*)(map + w), a);
    return (nz & ~(15u << w)) | (~(uint32_t)_mm256_movemask_pd(_mm256_castsi256_pd(_mm256_cmpeq_epi64(a, _mm256_setzero_si256()))) & 15u) << w;
}
// 32 cells from two 16-cell compare results, cell order kept
static inline uint32_t nethack_cells32(__m256i a, __m256i b) {
    return (uint32_t)_mm256_movemask_epi8(_mm256_permute4x64_epi64(_mm256_packs_epi16(a, b), 0xD8));
}
// the NH_TOK_CELL rule for the map rows in the mask rows, 16 cells at a time (the last vector overlaps; reclassifying a cell is idempotent).
// Range tests share their bounds (objects and the cmap glyphs after them form one run [OBJ_LO, CMAP_OFF + 96)); cell masks are packed
// two vectors at a time, the item cells as the complement of the empty ones
static void nethack_tok_rows(Nethack* env, unsigned rows, long hero_cell) {
    static_assert(NETHACK_GLYPH_OBJ_HI == NETHACK_GLYPH_CMAP_OFF && NETHACK_GLYPH_OBJ_LO > NETHACK_GLYPH_BODY_HI, "glyph runs in order");
    const short* gl = env->glyphs;
    unsigned short* om_p = env->obj_mem;
    const __m256i neg = _mm256_set1_epi16(-1), z = _mm256_setzero_si256();
    const __m256i bo0 = _mm256_set1_epi16(NETHACK_GLYPH_BODY_OFF - 1), bo1 = _mm256_set1_epi16(NETHACK_GLYPH_BODY_HI);
    const __m256i ob0 = _mm256_set1_epi16(NETHACK_GLYPH_OBJ_LO - 1), cm0 = _mm256_set1_epi16(NETHACK_GLYPH_CMAP_OFF - 1);
    const __m256i cm1 = _mm256_set1_epi16(NETHACK_GLYPH_CMAP_OFF + 96), bod = _mm256_set1_epi16(NETHACK_GLYPH_BODY_OFF - 454);
    const __m256i wa0 = _mm256_set1_epi16(5588), wa1 = _mm256_set1_epi16(5595);
    const unsigned all_rows = rows;
    uint32_t mnz = env->tok_mon_nz, inz = env->tok_item_nz;
    unsigned wr = env->warn_rows;
    for (; rows; rows &= rows - 1) {
        const int y = __builtin_ctz(rows), base = y * NH_COLS;
        __m256i wrn = z;
        uint32_t mb[3], eb[3]; // monster / empty-memory cells of vectors 0-1, 2-3 and the tail vector
        // the row's item bits before this pass (tok_item bit == obj_mem != 0): cells 0..63 and 64..78. A vector with no item bit
        // and no object or corpse glyph keeps its zeros, so its obj_mem cells are neither read nor written
        uint64_t olo, ohi;
        {
            const int s = base & 63;
            const uint64_t* t = env->tok_item + (base >> 6); // t[2] of the last row is past the plane (warn_rows, nz words): only its bits >= 20 are read
            const uint64_t t0 = t[0], t1 = t[1], t2 = t[2];
            olo = t0 >> s | (t1 << 1) << (63 - s), ohi = t1 >> s | (t2 << 1) << (63 - s);
        }
#define NH_TOK_VEC(k, mon, emp)                                                                                        \
        do {                                                                                                           \
            const int c = base + ((k) < 4 ? 16 * (k) : NH_COLS - 16);                                                  \
            __m256i g = _mm256_loadu_si256((const __m256i*)(gl + c)), om = z;                                         \
            __m256i gbo = _mm256_cmpgt_epi16(g, bo0), gcm = _mm256_cmpgt_epi16(g, cm0), gob = _mm256_cmpgt_epi16(g, ob0); \
            __m256i bdy = _mm256_and_si256(gbo, _mm256_cmpgt_epi16(bo1, g)), put = _mm256_or_si256(_mm256_andnot_si256(gcm, gob), bdy); \
            if (((k) < 4 ? olo >> (16 * ((k) & 3)) : olo >> 63 | ohi << 1) & 0xffffu || !_mm256_testz_si256(put, put)) { \
                om = _mm256_loadu_si256((const __m256i*)(om_p + c));                                                   \
                __m256i run = _mm256_and_si256(gob, _mm256_cmpgt_epi16(cm1, g)); /* object or cmap */                  \
                om = _mm256_blendv_epi8(om, _mm256_andnot_si256(gcm, _mm256_sub_epi16(g, ob0)), run); /* cmap: 0 */        \
                om = _mm256_blendv_epi8(om, _mm256_sub_epi16(g, bod), bdy);                                            \
                _mm256_storeu_si256((__m256i*)(om_p + c), om);                                                         \
            }                                                                                                          \
            mon = _mm256_andnot_si256(gbo, _mm256_cmpgt_epi16(g, neg)); /* monsters, pets and detected */              \
            wrn = _mm256_or_si256(wrn, _mm256_and_si256(_mm256_cmpgt_epi16(g, wa0), _mm256_cmpgt_epi16(wa1, g)));        \
            emp = _mm256_cmpeq_epi16(om, z);                                                                           \
        } while (0)
        {
            __m256i m0, m1, e0, e1;
            NH_TOK_VEC(0, m0, e0); NH_TOK_VEC(1, m1, e1);
            mb[0] = nethack_cells32(m0, m1), eb[0] = nethack_cells32(e0, e1);
            NH_TOK_VEC(2, m0, e0); NH_TOK_VEC(3, m1, e1);
            mb[1] = nethack_cells32(m0, m1), eb[1] = nethack_cells32(e0, e1);
            NH_TOK_VEC(4, m0, e0);
            mb[2] = nethack_cells32(m0, m0), eb[2] = nethack_cells32(e0, e0);
        }
#undef NH_TOK_VEC
        // cells 0..63 from vectors 0-3, cells 64..78 from the tail vector (its lanes 1..15)
        uint64_t mlo = mb[0] | (uint64_t)mb[1] << 32, ilo = ~(eb[0] | (uint64_t)eb[1] << 32);
        uint64_t mhi = (mb[2] & 0xffffu) >> 1, ihi = (~eb[2] & 0xffffu) >> 1;
        {
            const int w = base >> 6, s = base & 63;
            // both 79-bit rows shifted to bit s at once (lanes mlo mhi | ilo ihi; a count of 64 gives 0, so s = 0 needs no case), then
            // each plane as words w .. w + 3: its two shifted words, the bits shifted out of the second (zero unless s > 49), a zero;
            // the all-ones row from the table. No branch on whether the row reaches word w + 2
            const __m256i v = _mm256_setr_epi64x((long long)mlo, (long long)mhi, (long long)ilo, (long long)ihi), cs = _mm256_set1_epi64x(s);
            const __m256i l = _mm256_sllv_epi64(v, cs), r = _mm256_srlv_epi64(v, _mm256_sub_epi64(_mm256_set1_epi64x(64), cs));
            const __m256i d = _mm256_or_si256(l, _mm256_slli_si256(r, 8)), sp = _mm256_unpackhi_epi64(r, _mm256_setzero_si256());
            const __m256i m = _mm256_load_si256((const __m256i*)nh_row_m[y]);
            mnz = nethack_put_row(env->tok_mon, mnz, w, m, _mm256_permute2x128_si256(d, sp, 0x20));
            inz = nethack_put_row(env->tok_item, inz, w, m, _mm256_permute2x128_si256(d, sp, 0x31));
        }
        wr = (wr & ~(1u << y)) | (unsigned)!_mm256_testz_si256(wrn, wrn) << y;
    }
    if (hero_cell >= 0 && all_rows) { // the hero's own cell is no monster token: cleared once after the rows (a no-op when its row was kept)
        const long w = hero_cell >> 6;
        const uint64_t m = env->tok_mon[w] & ~(1ull << (hero_cell & 63));
        env->tok_mon[w] = m;
        mnz = (mnz & ~(1u << w)) | (uint32_t)(m != 0) << w;
    }
    const uint32_t nw = (1u << (NH_GRID + 63) / 64) - 1; // the words past a plane's end are no cells
    env->tok_mon_nz = mnz & nw, env->tok_item_nz = inz & nw, env->warn_rows = wr;
}
#endif

// order[r] = i for the n <= 32 entries ranked by (d[i], i): the stable distance order, by all-pairs key compares
// (no 0..80 bucket clear and prefix pass for the few tokens a step usually has). Keys d << 5 | i fit 16 bits (d <= 255):
// 16 to a vector, built whole from the distance bytes, INT16_MAX from n on (above every real key); one vector up to 16 entries
static inline void nh_rank_order32(const unsigned char* d, int n, short* order) {
#ifdef __AVX2__
    if (!n) return;
    int16_t key[32] __attribute__((aligned(32)));
    const __m256i io = _mm256_setr_epi16(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15), mx = _mm256_set1_epi16(INT16_MAX);
    const __m256i nn = _mm256_set1_epi16((short)n);
    __m256i k0 = _mm256_or_si256(_mm256_slli_epi16(_mm256_cvtepu8_epi16(_mm_loadu_si128((const __m128i*)d)), 5), io);
    k0 = _mm256_blendv_epi8(mx, k0, _mm256_cmpgt_epi16(nn, io));
    _mm256_store_si256((__m256i*)key, k0);
    if (n <= 16) {
        for (int i = 0; i < n; i++)
            order[__builtin_popcount(_mm256_movemask_epi8(_mm256_cmpgt_epi16(_mm256_set1_epi16(key[i]), k0))) >> 1] = (short)i;
        return;
    }
    const __m256i io1 = _mm256_add_epi16(io, _mm256_set1_epi16(16));
    __m256i k1 = _mm256_or_si256(_mm256_slli_epi16(_mm256_cvtepu8_epi16(_mm_loadu_si128((const __m128i*)(d + 16))), 5), io1);
    k1 = _mm256_blendv_epi8(mx, k1, _mm256_cmpgt_epi16(nn, io1));
    _mm256_store_si256((__m256i*)(key + 16), k1);
    for (int i = 0; i < n; i++) {
        __m256i b = _mm256_set1_epi16(key[i]);
        order[(__builtin_popcount(_mm256_movemask_epi8(_mm256_cmpgt_epi16(b, k0))) + __builtin_popcount(_mm256_movemask_epi8(_mm256_cmpgt_epi16(b, k1)))) >> 1] = (short)i;
    }
#else
    int32_t key[32];
    for (int i = 0; i < n; i++) key[i] = d[i] << 5 | i;
    for (int i = 0; i < n; i++) {
        int r = 0;
        for (int j = 0; j < n; j++) r += key[j] < key[i];
        order[r] = (short)i;
    }
#endif
}
#ifdef __AVX2__
// Chebyshev distance and offsets (dx byte | dy byte << 8) of n cells from a hero cell (hx, hy) in the map, 16 cells a step (whole
// steps written, lanes past n are scratch): y = c / 79 as a 16-bit multiply-high (exact for c < 1664), |dx| <= 78, |dy| <= 20
static inline void nh_cell_dist(const int* cell, int n, int hx, int hy, unsigned char* d, uint16_t* xy) {
    const __m256i mul = _mm256_set1_epi16((short)53093), cols = _mm256_set1_epi16(NH_COLS);
    const __m256i vhx = _mm256_set1_epi16((short)hx), vhy = _mm256_set1_epi16((short)hy);
    for (int i = 0; i < n; i += 16) {
        __m256i c = _mm256_permute4x64_epi64(_mm256_packs_epi32(_mm256_loadu_si256((const __m256i*)(cell + i)),
                                                                _mm256_loadu_si256((const __m256i*)(cell + i + 8))), 0xD8);
        __m256i y = _mm256_srli_epi16(_mm256_mulhi_epu16(c, mul), 6), x = _mm256_sub_epi16(c, _mm256_mullo_epi16(y, cols));
        __m256i ddx = _mm256_sub_epi16(x, vhx), ddy = _mm256_sub_epi16(y, vhy);
        __m256i dd = _mm256_max_epi16(_mm256_abs_epi16(ddx), _mm256_abs_epi16(ddy));
        _mm256_storeu_si256((__m256i*)(xy + i), _mm256_or_si256(_mm256_and_si256(ddx, _mm256_set1_epi16(0xff)), _mm256_slli_epi16(ddy, 8)));
        _mm_storeu_si128((__m128i*)(d + i), _mm256_castsi256_si128(_mm256_permute4x64_epi64(_mm256_packus_epi16(dd, dd), 0xD8)));
    }
}
#endif
// the first step after a record snapshots the row's tail and mask at step entry, before the engine rewrites the item state in place
static void nethack_od_begin(Nethack* env) {
    int od_a = nh_od_row(env);
    if (od_a < 0) return;
    if (g_od_ag[od_a].packs++ == 0) {
        if (g_od.valid && g_od.row != od_a && g_od_ag[g_od.row].packs) g_od_ag[g_od.row].full = 1;
        g_od.row = od_a; g_od.valid = 1; g_od.rows = 0;
        memcpy(g_od.snap, (const unsigned char*)env->agents[0].observations + NH_OD_LO, NH_OD_TAIL);
        memcpy(g_od.msnap, env->agents[0].action_mask, g_od_mask);
    } else if (!(g_od.valid && g_od.row == od_a)) g_od_ag[od_a].full = 1;
}
// after a stall burst the item state is the env's copy: the next step puts it back into the row section (after the snapshot, so
// the record carries any change) and the engine, seeing a new buffer, rewrites every slot there
static inline void nethack_inv_state_rebind(Nethack* env) {
    const unsigned char* base = env->agents[0].observations;
    if (__builtin_expect(env->obs.inv_state == env->inv_state, 0) && base) {
        signed char* ist = (signed char*)(base + NETHACK_OFF_INVST);
        memcpy(ist, env->inv_state, sizeof(env->inv_state));
        env->obs.inv_state = ist;
    }
}
// the model's item row for the remembered object row ROW at map CELL (y * NH_COLS + x, x = column - 1): an unidentified
// shuffled type shown there now becomes 835 + its appearance index; anything else, or an occluded cell, keeps ROW
static int nethack_item_row(Nethack* env, int cell, int row) {
    if (row < 1 || row > NETHACK_GLYPH_OBJ_HI - NETHACK_GLYPH_OBJ_LO || !nle_app_token) return row;
    int t = nle_app_token(env->ctx, cell % NH_COLS + 1, cell / NH_COLS);
    if (t >= NETHACK_APP_BASE && t < NETHACK_APP_BASE + NETHACK_APP_N) {
        if (env->kn_otyp[t - NETHACK_APP_BASE]) return env->kn_otyp[t - NETHACK_APP_BASE] + 1; // the agent's identification
        return 835 + (t - NETHACK_APP_BASE);
    }
    if (t >= NETHACK_GLYPH_OBJ_LO && t < NETHACK_GLYPH_OBJ_HI) return t - NETHACK_GLYPH_OBJ_LO + 1;
    return row;
}

static void nethack_pack_obs(Nethack* env) {
    nethack_kn_overlay(env);
    int od_a = nh_od_row(env);
    if ((short*)(((obs_t*)env->agents[0].observations) + NETHACK_OFF_GLYPHS) != env->glyphs)
        memcpy(((obs_t*)env->agents[0].observations) + NETHACK_OFF_GLYPHS, env->glyphs, NH_GRID * sizeof(short));
    static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "obs ints are little-endian bytes");
    { // low halves of the long blstats, four per AVX2 permute
        unsigned char* bo = ((unsigned char*)env->agents[0].observations) + NETHACK_OFF_BLSTATS;
        int i = 0;
#ifdef __AVX2__
        const __m256i lo = _mm256_setr_epi32(0, 2, 4, 6, 1, 3, 5, 7);
        for (; i + 4 <= NLE_BLSTATS_SIZE; i += 4)
            _mm_storeu_si128((__m128i*)(bo + 4 * i), _mm256_castsi256_si128(_mm256_permutevar8x32_epi32(_mm256_loadu_si256((const __m256i*)(env->blstats + i)), lo)));
#endif
        for (; i < NLE_BLSTATS_SIZE; i++) { int32_t v = (int32_t)env->blstats[i]; memcpy(bo + 4 * i, &v, 4); }
    }
    // every int is written below; only the class counts and the identity one-hots start from zero
    int32_t extra[NETHACK_EXTRA_INTS];
    memset(extra + 2, 0, (NETHACK_NUM_OCLASSES + 1) * sizeof(int32_t)); // the class counts and the shop int (the counts' spill slot)
    memset(extra + NETHACK_EXTRA_ROLEOH, 0, 20 * sizeof(int32_t));
    // engraving state 0/1/2 (bit 2 = engulfed, mask-only -- keep it out of obs)
    extra[0] = env->internal[6] & 3;
    extra[1] = env->prev_action;
#ifdef __AVX2__
    { // per-class counts over the slots before the first padded class, eight slots a step: the slots from it on count as class
      // NUM_OCLASSES, whose int is the shop flag's (written below)
        static_assert(2 + NETHACK_NUM_OCLASSES == NETHACK_EXTRA_SHOP, "the spill count lands on an int set later");
        const __m256i top = _mm256_set1_epi8(NETHACK_NUM_OCLASSES - 1), pad = _mm256_set1_epi8(NETHACK_NUM_OCLASSES);
        const __m256i o0 = _mm256_loadu_si256((const __m256i*)env->inv_oclasses), o1 = _mm256_loadu_si256((const __m256i*)(env->inv_oclasses + 32));
        uint64_t ok = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_min_epu8(o0, top), o0))
                    | (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(_mm256_min_epu8(o1, top), o1)) << 32;
        size_t n = (size_t)__builtin_ctzll(~ok | ~0ULL << NLE_INVENTORY_SIZE);
        const __m256i io = _mm256_setr_epi8(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28,
                                            29, 30, 31), nn = _mm256_set1_epi8((char)n);
        unsigned char cls[64] __attribute__((aligned(32)));
        _mm256_store_si256((__m256i*)cls, _mm256_blendv_epi8(pad, o0, _mm256_cmpgt_epi8(nn, io)));
        _mm256_store_si256((__m256i*)(cls + 32), _mm256_blendv_epi8(pad, o1, _mm256_cmpgt_epi8(nn, _mm256_add_epi8(io, _mm256_set1_epi8(32)))));
        for (size_t i = 0; i < n; i += 8)
#pragma GCC unroll 8
            for (size_t j = 0; j < 8; j++) extra[2 + (size_t)cls[i + j]]++;
    }
#else
    for (int i = 0; i < NLE_INVENTORY_SIZE; i++) {
        int oc = env->inv_oclasses[i];
        if (oc >= NETHACK_NUM_OCLASSES) break; // padded tail
        extra[2 + oc]++;
    }
#endif

    // 8-slot spell channel with retention (know 0 = forgotten, the re-read cue)
    env->n_spells = nle_spells(env->ctx, env->spell_ids, env->spell_levs,
                                env->spell_fails, env->spell_knows,
                                NETHACK_SPELL_SLOTS);
    extra[NETHACK_EXTRA_SPELL] = env->n_spells;
#ifdef __AVX2__
    { // the 8 slots' (id, level, fail, retention) as one 8 x 4 transpose, unknown slots zero
        static_assert(NETHACK_SPELL_SLOTS == 8, "one vector of slots");
        __m256i id = _mm256_cvtepi16_epi32(_mm_loadu_si128((const __m128i*)env->spell_ids));
        __m256i lv = _mm256_cvtepi8_epi32(_mm_loadl_epi64((const __m128i*)env->spell_levs));
        __m256i fl = _mm256_cvtepi8_epi32(_mm_loadl_epi64((const __m128i*)env->spell_fails));
        __m256i kn = _mm256_loadu_si256((const __m256i*)env->spell_knows);
        __m256i known = _mm256_and_si256(_mm256_cmpgt_epi32(_mm256_set1_epi32(env->n_spells), _mm256_setr_epi32(0, 1, 2, 3, 4, 5, 6, 7)),
                                         _mm256_cmpgt_epi32(id, _mm256_setzero_si256()));
        id = _mm256_and_si256(id, known), lv = _mm256_and_si256(lv, known), fl = _mm256_and_si256(fl, known), kn = _mm256_and_si256(kn, known);
        __m256i a = _mm256_unpacklo_epi32(id, lv), b = _mm256_unpackhi_epi32(id, lv), c = _mm256_unpacklo_epi32(fl, kn), d = _mm256_unpackhi_epi32(fl, kn);
        __m256i s0 = _mm256_unpacklo_epi64(a, c), s1 = _mm256_unpackhi_epi64(a, c), s2 = _mm256_unpacklo_epi64(b, d), s3 = _mm256_unpackhi_epi64(b, d);
        int* q = extra + NETHACK_EXTRA_SPELL + 1; // slots 0,1 | 2,3 | 4,5 | 6,7
        _mm256_storeu_si256((__m256i*)q, _mm256_permute2x128_si256(s0, s1, 0x20));
        _mm256_storeu_si256((__m256i*)(q + 8), _mm256_permute2x128_si256(s2, s3, 0x20));
        _mm256_storeu_si256((__m256i*)(q + 16), _mm256_permute2x128_si256(s0, s1, 0x31));
        _mm256_storeu_si256((__m256i*)(q + 24), _mm256_permute2x128_si256(s2, s3, 0x31));
    }
#else
    for (int s = 0; s < NETHACK_SPELL_SLOTS; s++) {
        int* q = extra + NETHACK_EXTRA_SPELL + 1 + 4 * s;
        int known = s < env->n_spells && env->spell_ids[s] > 0;
        q[0] = known ? env->spell_ids[s] : 0;
        q[1] = known ? env->spell_levs[s] : 0;
        q[2] = known ? env->spell_fails[s] : 0;
        q[3] = known ? env->spell_knows[s] : 0;
    }
#endif

    extra[NETHACK_EXTRA_INTRINS] = nle_known_props(env->ctx);
    extra[NETHACK_EXTRA_ROLEOH + env->role_idx] = 1;
    extra[NETHACK_EXTRA_ROLEOH + 13 + env->race_idx] = 1;
    extra[NETHACK_EXTRA_ROLEOH + 18 + env->gend_idx] = 1;

    int wt, wcap;
    nle_weight(env->ctx, &wt, &wcap);
    if (wcap < 1) wcap = 1;
    extra[NETHACK_EXTRA_WEIGHT + 0] = (int)(100L * wt / wcap);
    extra[NETHACK_EXTRA_WEIGHT + 1] = wcap;

    // gold/price as a percent, capped at 100 (0 = no purchase available here)
    long price = nle_shop_price(env->ctx);
    const unsigned price_eng = env->eng_n;
    long gold = env->blstats[NLE_BL_GOLD];
    extra[NETHACK_EXTRA_SHOP] = nle_inside_shop(env->ctx);
    extra[NETHACK_EXTRA_SHOP + 1] = (price > 0)
        ? (int32_t)(gold >= price ? 100 : (gold * 100) / price) : 0;

    memcpy(((obs_t*)env->agents[0].observations) + NETHACK_OFF_EXTRA, extra, sizeof extra);
    // slot glyphs; NH_DISC_SWAP=1: discovered identity REPLACES the appearance
    // glyph (stable rep once known; the add-channel below goes silent)
    static int dsw = -1;
    if (dsw < 0) {
        const char* e = getenv("NH_DISC_SWAP");
        dsw = e && e[0] && e[0] != '0';
    }
    // slot glyphs and discovered-type glyphs (engine pads with NO_GLYPH == NETHACK_PAD_GLYPH), built in locals so the
    // loop vectorizes (byte stores into the obs alias every env field)
    const int swap = dsw;
    unsigned char ivb[2 * NETHACK_INV_SLOTS], itb[2 * NETHACK_INV_SLOTS];
    int i0 = 0;
#ifdef __AVX2__
    {
        const __m256i pad = _mm256_set1_epi16((short)NETHACK_PAD_GLYPH), ncls = _mm256_set1_epi16(NETHACK_NUM_OCLASSES);
        const __m256i sw = _mm256_set1_epi16(swap ? -1 : 0);
#pragma GCC unroll 4
        for (int k = 0; k < (NETHACK_INV_SLOTS + 15) / 16; k++) {
            int i = 16 * k + 16 <= NETHACK_INV_SLOTS ? 16 * k : NETHACK_INV_SLOTS - 16; // the tail vector overlaps (same slots, same values)
            __m256i has = _mm256_cmpgt_epi16(ncls, _mm256_cvtepu8_epi16(_mm_loadu_si128((const __m128i*)(env->inv_oclasses + i))));
            __m256i tg = _mm256_loadu_si256((const __m256i*)(env->inv_true + i));
            __m256i gl = _mm256_loadu_si256((const __m256i*)(env->inv_glyphs + i));
            __m256i use_t = _mm256_andnot_si256(_mm256_cmpeq_epi16(tg, pad), sw);
            _mm256_storeu_si256((__m256i*)(ivb + 2 * i), _mm256_blendv_epi8(pad, _mm256_blendv_epi8(gl, tg, use_t), has));
            _mm256_storeu_si256((__m256i*)(itb + 2 * i), _mm256_blendv_epi8(pad, tg, _mm256_andnot_si256(sw, has)));
        }
        i0 = NETHACK_INV_SLOTS;
    }
#endif
    for (int i = i0; i < NETHACK_INV_SLOTS; i++) {
        int has = env->inv_oclasses[i] < NETHACK_NUM_OCLASSES;
        uint16_t tg = (uint16_t)env->inv_true[i];
        uint16_t g = has ? (swap && tg != NETHACK_PAD_GLYPH ? tg : (uint16_t)env->inv_glyphs[i]) : (uint16_t)NETHACK_PAD_GLYPH;
        uint16_t t = has && !swap ? tg : (uint16_t)NETHACK_PAD_GLYPH;
        ivb[2*i + 0] = (unsigned char)(g & 0xffu); ivb[2*i + 1] = (unsigned char)(g >> 8);
        itb[2*i + 0] = (unsigned char)(t & 0xffu); itb[2*i + 1] = (unsigned char)(t >> 8);
    }
    // a known type is its true glyph; an unknown shuffled type its appearance token; the discovered-type channel carries a
    // wand's engrave-test tag
    for (int i = 0; i < NETHACK_INV_SLOTS; i++) {
        if (env->inv_oclasses[i] >= NETHACK_NUM_OCLASSES) continue;
        int gl = env->inv_glyphs[i], tg = env->inv_true[i];
        if (gl < NETHACK_GLYPH_OBJ_LO || gl >= NETHACK_GLYPH_OBJ_HI) continue; // corpses and statues keep their species glyph
        int a = nethack_app_index(gl - NETHACK_GLYPH_OBJ_LO);
        int g = tg != NETHACK_PAD_GLYPH ? tg : a >= 0 ? NETHACK_APP_BASE + a : gl;
        int tag = env->obs.inv_state[i * NLE_INV_STATE_FIELDS + 7];
        int t = tag >= 1 && tag <= NETHACK_TAG_N ? NETHACK_APP_BASE + NETHACK_APP_N + tag - 1 : NETHACK_PAD_GLYPH;
        ivb[2 * i] = (unsigned char)(g & 0xff), ivb[2 * i + 1] = (unsigned char)(g >> 8);
        itb[2 * i] = (unsigned char)(t & 0xff), itb[2 * i + 1] = (unsigned char)(t >> 8);
    }
    memcpy(((obs_t*)env->agents[0].observations) + NETHACK_OFF_INV, ivb, sizeof ivb);
    // item state
    if ((signed char*)(((obs_t*)env->agents[0].observations) + NETHACK_OFF_INVST) != env->obs.inv_state)
        memcpy(((obs_t*)env->agents[0].observations) + NETHACK_OFF_INVST, env->obs.inv_state, sizeof(env->inv_state));
    memcpy(((obs_t*)env->agents[0].observations) + NETHACK_OFF_INVTRUE, itb, sizeof itb);
    // stall watchdog: a key-eating modal (getpos-class) can freeze the game
    // turn while swallowing every action; at 96 frozen steps fire an ESC burst
    // (ESC is a harmless no-op at the main prompt)
    long turn = env->blstats[NLE_BL_TIME];
    if (turn == env->stall_prev_turn && !env->obs.done) {
        if (++env->stall_ctr == 96) {
            // the row holds the item state as packed; a fill inside the burst goes to the env's copy, which the mask reads
            // (nethack_inv_state_rebind moves it back into the row at the next step)
            if (env->obs.inv_state != env->inv_state)
                memcpy(env->inv_state, env->obs.inv_state, sizeof(env->inv_state)), env->obs.inv_state = env->inv_state;
            for (int k = 0; k < 8 && !env->obs.done; k++) {
                env->obs.action = 27;
                nethack_engine_step(env);
            }
            env->stall_ctr = 0; // re-arm; recovery shows as turn advance
        }
    } else {
        env->stall_ctr = 0;
        env->stall_prev_turn = turn;
    }
    int mon_cell[256 + 8], nmon = 0; // monster cells in order (the first 256), shared with the ray targets
    { // typed level planes: floor-object memory, two token lists
        unsigned fl = (unsigned)((env->blstats[NLE_BL_DNUM] << 8) | env->blstats[NLE_BL_DLEVEL]);
        int full = fl != env->terr_floor;
        if (full) {
            memset(env->obj_mem, 0, sizeof(env->obj_mem));
            env->terr_floor = fl;
        }
        long hx = env->blstats[NLE_BL_X], hy = env->blstats[NLE_BL_Y];
        int it_cell[256 + 8], nit = 0; // cells with a remembered object, in cell order (first 256)
        long hero_cell = (hx >= 0 && hx < NH_COLS && hy >= 0 && hy < NH_ROWS) ? hy * NH_COLS + hx : -1;
        // a cell's object memory and token kind depend only on its glyph (and the hero cell), so only
        // rows the engine rewrote since the last pack, and the old and new hero cells, are reclassified
#define NH_TOK_CELL(cell)                                                                    \
        do {                                                                                 \
            int c_ = (cell), g = env->glyphs[c_];                                            \
            uint64_t bit = 1ull << (c_ & 63);                                                \
            if (g >= NETHACK_GLYPH_CMAP_OFF && g < NETHACK_GLYPH_CMAP_OFF + 96)              \
                env->obj_mem[c_] = 0; /* bare floor shown: no object here */                 \
            else if (g >= NETHACK_GLYPH_OBJ_LO && g < NETHACK_GLYPH_OBJ_HI)                  \
                env->obj_mem[c_] = (unsigned short)(g - NETHACK_GLYPH_OBJ_LO + 1);           \
            else if (g >= NETHACK_GLYPH_BODY_OFF && g < NETHACK_GLYPH_BODY_HI)               \
                env->obj_mem[c_] = (unsigned short)(g - NETHACK_GLYPH_BODY_OFF + 454);       \
            /* monsters, pets and detected alike; a monster on top keeps obj_mem as last seen */ \
            if (g >= 0 && g < NETHACK_GLYPH_BODY_OFF && c_ != hero_cell) env->tok_mon[c_ >> 6] |= bit; \
            else env->tok_mon[c_ >> 6] &= ~bit;                                              \
            if (g >= 5589 && g < 5595) env->warn_rows |= 1u << (c_ / NH_COLS);              \
            if (env->obj_mem[c_]) env->tok_item[c_ >> 6] |= bit;                             \
            else env->tok_item[c_ >> 6] &= ~bit;                                             \
            env->tok_mon_nz = (env->tok_mon_nz & ~(1u << (c_ >> 6))) | (uint32_t)(env->tok_mon[c_ >> 6] != 0) << (c_ >> 6);   \
            env->tok_item_nz = (env->tok_item_nz & ~(1u << (c_ >> 6))) | (uint32_t)(env->tok_item[c_ >> 6] != 0) << (c_ >> 6); \
        } while (0)
        if (full) {
            if (od_a >= 0 && g_od.valid && g_od.row == od_a) g_od.rows = ~0u;
            memset(env->tok_mon, 0, sizeof(env->tok_mon));
            env->warn_rows = 0;
            memset(env->tok_item, 0, sizeof(env->tok_item));
            env->tok_mon_nz = env->tok_item_nz = 0;
#ifdef __AVX2__
            nethack_tok_rows(env, (1u << NH_ROWS) - 1, hero_cell);
#else
            for (int cell = 0; cell < NH_GRID; cell++) NH_TOK_CELL(cell);
#endif
        } else {
            unsigned rows = nle_glyph_take_rows ? nle_glyph_take_rows() : ~0u;
            if (od_a >= 0 && g_od.valid && g_od.row == od_a) g_od.rows |= rows;
#ifdef __AVX2__
            nethack_tok_rows(env, rows & ((1u << NH_ROWS) - 1), hero_cell);
#else
            for (int y = 0; y < NH_ROWS; y++)
                if (rows & (1u << y)) {
                    env->warn_rows &= ~(1u << y);
                    for (int cell = y * NH_COLS; cell < (y + 1) * NH_COLS; cell++) NH_TOK_CELL(cell);
                }
#endif
            if (hero_cell != env->tok_hero) {
                if (env->tok_hero >= 0) NH_TOK_CELL(env->tok_hero);
                if (hero_cell >= 0) NH_TOK_CELL(hero_cell);
            }
        }
#undef NH_TOK_CELL
        env->tok_hero = hero_cell;
        nmon = nh_bitset_cells(env->tok_mon, env->tok_mon_nz, mon_cell, 256);
        nit = nh_bitset_cells(env->tok_item, env->tok_item_nz, it_cell, 256);
        // lean token block: lists only, memory planes stay env-internal
        unsigned char* mp = ((obs_t*)env->agents[0].observations) + NETHACK_OFF_TOKM;
        // monster tokens: K nearest by Chebyshev distance, ties in cell order. Like the item tokens below, a stable
        // order by distance (counting sort over the 0..79 distances) is exactly what repeated first-minimum selection
        // produced, in O(n) instead of O(K n).
        memset(mp, 0, NETHACK_V3_K * NETHACK_V3_MONF);
        unsigned char mn_d[256]; short mn_order[256]; int mn_cnt[82];
#ifdef __AVX2__
        uint16_t mn_xy[256]; // offset bytes, kept when the hero is in the map (they fit a byte there)
        if (hero_cell >= 0) nh_cell_dist(mon_cell, nmon, (int)hx, (int)hy, mn_d, mn_xy); // every d < 80
        else
#endif
        for (int i = 0; i < nmon; i++) {
            int dx = mon_cell[i] % NH_COLS - (int)hx, dy = mon_cell[i] / NH_COLS - (int)hy;
            int d = abs(dx) > abs(dy) ? abs(dx) : abs(dy);
            mn_d[i] = (unsigned char)(d > 80 ? 80 : d); // map coordinates keep d < 80; the clamp only guards the table
        }
        if (nmon <= 32) nh_rank_order32(mn_d, nmon, mn_order);
        else {
            memset(mn_cnt, 0, sizeof mn_cnt);
            for (int i = 0; i < nmon; i++) mn_cnt[mn_d[i] + 1]++;
            for (int d = 0; d <= 80; d++) mn_cnt[d + 1] += mn_cnt[d];
            for (int i = 0; i < nmon; i++) mn_order[mn_cnt[mn_d[i]]++] = (short)i;
        }
        for (int k = 0; k < NETHACK_V3_K && k < nmon; k++) {
            int best = mn_order[k];
            int cell = mon_cell[best], g = env->glyphs[cell];
            uint64_t xy;
#ifdef __AVX2__
            if (hero_cell >= 0) xy = mn_xy[best];
            else
#endif
            xy = (uint8_t)(cell % NH_COLS - (int)hx) | (uint64_t)(uint8_t)(cell / NH_COLS - (int)hy) << 8;
            int det = g >= NETHACK_GLYPH_DET_OFF;
            int pet = g >= NETHACK_GLYPH_PET_OFF && g < NETHACK_GLYPH_DET_OFF;
            int sp = g % NETHACK_NUMMONS; // mon/pet/detect ranges all stride NUMMONS
            int peace = pet || nle_peaceful_at(env->ctx, cell % NH_COLS + 1, cell / NH_COLS);
            // species u16 | dx | dy | flags | diff | speed | 0, one store
            uint64_t e = (uint64_t)(uint16_t)(sp + 1) | xy << 16
                       | (uint64_t)((peace ? 0 : 1) | (peace ? 2 : 0) | (det ? 4 : 0) | (pet ? 8 : 0)) << 32
                       | (uint64_t)(uint8_t)NH_MON_DIFF[sp] << 40 | (uint64_t)(uint8_t)NH_MON_SPEED[sp] << 48;
            memcpy(mp + k * NETHACK_V3_MONF, &e, 8);
        }
        // NH_APPTOK: the model's row for an object at CELL: an unidentified shuffled type's appearance token becomes row
        // 835 + its index (objects 1..453, bodies 454..834); occluded cells keep the remembered row
#define NH_ITEM_ROW(cell, row) nethack_item_row(env, (cell), (row))
        // item tokens from the object memory (includes remembered/occluded items).
        // K nearest by Chebyshev distance, ties in cell order: a stable order by
        // distance (counting sort) is exactly what repeated first-minimum
        // selection produced; falls back to selection if a distance overflows.
        unsigned char* ip = ((obs_t*)env->agents[0].observations) + NETHACK_OFF_TOKI;
        memset(ip, 0, NETHACK_V3_K * NETHACK_V3_ITEMF);
        unsigned char it_d[256]; short it_order[256]; int it_cnt[257]; int dmax = 0;
#ifdef __AVX2__
        uint16_t it_xy[256];
        if (hero_cell >= 0) nh_cell_dist(it_cell, nit, (int)hx, (int)hy, it_d, it_xy); // dmax < 80 (counted as 0)
        else
#endif
        for (int i = 0; i < nit; i++) {
            int dx = it_cell[i] % NH_COLS - (int)hx, dy = it_cell[i] / NH_COLS - (int)hy;
            int d = abs(dx) > abs(dy) ? abs(dx) : abs(dy);
            if (d > dmax) dmax = d;
            it_d[i] = (unsigned char)(d > 255 ? 255 : d);
        }
        int nord = 0;
        if (dmax <= 255 && nit <= 32) {
            nh_rank_order32(it_d, nit, it_order);
            nord = nit;
        } else if (dmax <= 255) {
            int dlim = dmax < 80 ? 80 : dmax; // map distances stay below 80: a fixed bound keeps the loop exit predictable
            memset(it_cnt, 0, sizeof(int) * (dlim + 2));
            for (int i = 0; i < nit; i++) it_cnt[it_d[i] + 1]++;
            for (int d = 0; d <= dlim; d++) it_cnt[d + 1] += it_cnt[d];
            for (int i = 0; i < nit; i++) it_order[it_cnt[it_d[i]]++] = (short)i;
            nord = nit;
        }
#ifdef __AVX2__
        if (hero_cell >= 0) { // ordered (nord == nit); the hero's own cell is the one at distance 0, so only the first can be it
            for (int k = 0; k < NETHACK_V3_K && k < nit; k++) {
                int best = it_order[k], row = NH_ITEM_ROW(it_cell[best], env->obj_mem[it_cell[best]]);
                uint64_t e = (uint64_t)(uint16_t)row | (uint64_t)it_xy[best] << 16 | (uint64_t)(row >= 454 && row < 835) << 41;
                memcpy(ip + k * NETHACK_V3_ITEMF, &e, 8);
            }
            if (nit && it_d[it_order[0]] == 0) ip[5] |= 1; // flag bit 40
        } else
#endif
        for (int k = 0; k < NETHACK_V3_K && k < nit; k++) {
            int best = -1;
            if (nord) best = it_order[k];
            else {
                int bd = 1 << 30;
                for (int i = 0; i < nit; i++) {
                    if (it_cell[i] < 0) continue;
                    int dx = it_cell[i] % NH_COLS - (int)hx, dy = it_cell[i] / NH_COLS - (int)hy;
                    int d = abs(dx) > abs(dy) ? abs(dx) : abs(dy);
                    if (d < bd) { bd = d; best = i; }
                }
            }
            if (best < 0) break;
            int cell = it_cell[best]; it_cell[best] = -1;
            int row = NH_ITEM_ROW(cell, env->obj_mem[cell]);
            int dx = cell % NH_COLS - (int)hx, dy = cell / NH_COLS - (int)hy;
            // item row u16 | dx | dy | 0 (oclass placeholder: the row encodes the type) | flags | 0 | 0, one store
            uint64_t e = (uint64_t)(uint16_t)row | (uint64_t)(uint8_t)dx << 16 | (uint64_t)(uint8_t)dy << 24
                       | (uint64_t)(((dx == 0 && dy == 0) ? 1 : 0) | (row >= 454 && row < 835 ? 2 : 0)) << 40;
            memcpy(ip + k * NETHACK_V3_ITEMF, &e, 8);
        }
    }
    // topline
    unsigned char* mv = ((obs_t*)env->agents[0].observations) + NETHACK_OFF_MSG;
#ifdef __AVX2__
    { // the first 128 bytes kept before the first NUL and zeroed from it: byte j kept iff j - 128 < len - 128 (signed bytes)
        static_assert(NETHACK_MSG_LEN == 128 && NLE_MESSAGE_SIZE >= NETHACK_MSG_LEN, "four topline vectors");
        const __m256i z = _mm256_setzero_si256();
        __m256i a0 = _mm256_loadu_si256((const __m256i*)env->message), a1 = _mm256_loadu_si256((const __m256i*)(env->message + 32));
        __m256i a2 = _mm256_loadu_si256((const __m256i*)(env->message + 64)), a3 = _mm256_loadu_si256((const __m256i*)(env->message + 96));
        uint64_t z0 = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(a0, z)) | (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(a1, z)) << 32;
        uint64_t z1 = (uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(a2, z)) | (uint64_t)(uint32_t)_mm256_movemask_epi8(_mm256_cmpeq_epi8(a3, z)) << 32;
        int mlen = z0 ? __builtin_ctzll(z0) : z1 ? 64 + __builtin_ctzll(z1) : NETHACK_MSG_LEN;
        const __m256i lim = _mm256_set1_epi8((char)(mlen - 128)), io = _mm256_setr_epi8(-128, -127, -126, -125, -124, -123, -122, -121,
            -120, -119, -118, -117, -116, -115, -114, -113, -112, -111, -110, -109, -108, -107, -106, -105, -104, -103, -102, -101, -100, -99, -98, -97);
        const __m256i s32 = _mm256_set1_epi8(32);
        __m256i i1 = _mm256_add_epi8(io, s32), i2 = _mm256_add_epi8(i1, s32), i3 = _mm256_add_epi8(i2, s32);
        _mm256_storeu_si256((__m256i*)mv, _mm256_and_si256(a0, _mm256_cmpgt_epi8(lim, io)));
        _mm256_storeu_si256((__m256i*)(mv + 32), _mm256_and_si256(a1, _mm256_cmpgt_epi8(lim, i1)));
        _mm256_storeu_si256((__m256i*)(mv + 64), _mm256_and_si256(a2, _mm256_cmpgt_epi8(lim, i2)));
        _mm256_storeu_si256((__m256i*)(mv + 96), _mm256_and_si256(a3, _mm256_cmpgt_epi8(lim, i3)));
    }
#else
    size_t mlen = strnlen((const char*)env->message, NETHACK_MSG_LEN);
    memcpy(mv, env->message, mlen);
    if (mlen < (size_t)NETHACK_MSG_LEN) memset(mv + mlen, 0, NETHACK_MSG_LEN - mlen);
#endif

    if (env->action_mask != NULL) nethack_compute_mask(env, mon_cell, nmon, price, price_eng);
}

// logging

static void nethack_add_log(Nethack* env, int how) { // how: nle how_done, -1 = truncated
    for (int v = 0; v < NETHACK_NUM_ACTIONS; v++)
        env->log.verb_uses[v] += (float)env->stats.verb_uses[v];
    // perf is normalized depth progress (Gehennom ~50); score stays raw BL_SCORE.
    env->log.perf += (float)env->stats.max_depth / 50.0f;
    env->log.score += (float)env->prev_score;
    env->log.valid_moves += (float)env->stats.valid_moves;
    env->log.illegal_actions += (float)env->stats.illegal_actions;
    env->log.new_tiles += (float)env->stats.new_tiles;
    env->log.max_depth += (float)env->stats.max_depth;
    env->log.floors += (float)env->stats.floors;
    env->log.depth_5 += env->stats.max_depth >= 5 ? 1.0f : 0.0f;
    env->log.depth_10 += env->stats.max_depth >= 10 ? 1.0f : 0.0f;
    env->log.depth_15 += env->stats.max_depth >= 15 ? 1.0f : 0.0f;
    env->log.mines_depth += (float)__builtin_popcountll(env->stats.floors_bits[2]);
    env->log.sokoban_depth += (float)__builtin_popcountll(env->stats.floors_bits[4]);
    env->log.enhances += (float)env->stats.enhances;
    env->log.wishes += (float)env->stats.wishes;
    env->log.floor_eats += (float)env->stats.floor_eats;
    env->log.reads_scroll += (float)env->stats.reads_scroll;
    env->log.reads_book += (float)env->stats.reads_book;
    env->log.sells += (float)env->stats.sells;
    env->log.ach_lev += (float)env->stats.ach_lev;
    env->log.buys += (float)env->stats.buys;
    env->log.role_ix += (float)env->role_idx;
    env->log.discoveries += (float)(nle_discoveries(env->ctx) - env->disc0);
    env->log.min_ac += (float)env->stats.min_ac;
    env->log.burdened_frac += env->stats.length > 0
        ? (float)env->stats.burdened_steps / (float)env->stats.length : 0.0f;
    env->log.game_time += (float)env->prev_time;
    env->log.max_xp_level += (float)env->stats.max_xp;
    env->log.gold += (float)(env->stats.last_gold - env->start_gold);
    env->log.exp_points += (float)env->stats.last_exp;
    env->log.episode_return += env->stats.ret;
    env->log.episode_length += env->stats.length;
    if (how == -1) env->log.truncated += 1.0f;
    else if (how == 0) env->log.death_combat += 1.0f;
    else if (how == 3) env->log.death_starved += 1.0f;
    else env->log.death_other += 1.0f;
    if (how >= 0 && env->stats.last_hunger >= NETHACK_HUNGER_WEAK)
        env->log.death_weak += 1.0f;
    if (how == 0)
        env->log.death_mon_level += (float)env->internal[NETHACK_INTERNAL_KILLER_MLEV];
    if (how >= 0) env->log.death_ac += (float)env->stats.last_ac;
    if (how == 15) env->log.ascended += 1.0f;
    static int eplog = -1;
    if (eplog < 0) eplog = getenv("NH_START_EPLOG") != NULL;
    if (eplog) // NH_START_EPLOG
    {
        char vb[NETHACK_NUM_ACTIONS * 8], *q = vb;
        for (int i = 0; i < NETHACK_NUM_ACTIONS; i++) q += sprintf(q, i ? ",%d" : "%d", env->ev_verbs[i]);
        fprintf(stderr, "ASTRAL_EP ep=%ld how=%d steps=%d turns=%ld altar=%d offers=%d hp=%d/%d xl=%d t0=%ld x0=%d y0=%d x1=%d y1=%d"
                " dl=%d dc=%d dr=%d verbs=%s killer=%d d0=%d dmax=%d dn1=%d dl1=%d ret=%.2f score=%ld role=%d free=%d\n", env->ev_epid, how, env->stats.length, (long)env->prev_time, env->stats.on_astral_altar,
                env->stats.offers, env->stats.last_hp, env->stats.last_hpmax, env->stats.last_xlvl, env->ev_t0, env->ev_x0,
                env->ev_y0, env->ev_x, env->ev_y, env->ev_altd[0], env->ev_altd[1], env->ev_altd[2], vb, env->internal[9], env->ev_d0, env->stats.max_depth, env->ev_dn, env->ev_dl, env->stats.ret, (long)env->prev_score, env->role_idx,
                env->stats.free_actions);
    }
    env->log.astral_altar += (float)env->stats.on_astral_altar;
    env->log.offers += (float)env->stats.offers;
    env->log.n += 1.0f;
}

static void nethack_do_reset(Nethack* env) {
    if (env->ctx != NULL) {
        nle_end(env->ctx);
        env->ctx = NULL;
    }

    nethack_bind_obs(env);
    env->obs.how_done = -2; // only really_done() sets it

    env->settings.true_glyphs = true; // discovered types render as true glyphs on the map

    // seed advance
    env->seed = env->seed * 6364136223846793005UL + 1442695040888963407UL;
    // engine-random character per reset; identity read back after start.
    // Demo NH_ROLE sets nethack_options_override; keep it across deaths.
    if (nethack_options_override) {
        snprintf(env->settings.options, sizeof(env->settings.options), "@%s",
                 nethack_rc_path(nethack_options_override));
    } else if (env->multi_role != 0.0f) {
        const char* opts = nethack_want_chars
            ? "name:Agent,role:random,race:random,gender:random,"
              "align:random," NETHACK_OPTIONS_TAIL "!status_updates"
            : "name:Agent,role:random,race:random,gender:random,"
              "align:random," NETHACK_TRAIN_TAIL "!status_updates";
        // the rc path is a function of the options text: hashed and formatted once per thread, the file checked every reset
        static __thread const char* rc_key;
        static __thread char rc_opt[520];
        static __thread size_t rc_len;
        if (rc_key != opts) {
            char rcp[512];
            rc_len = (size_t)snprintf(rc_opt, sizeof(rc_opt), "@%s", nethack_rc_path_opts(rcp, sizeof(rcp), opts));
            rc_key = opts;
        } else nethack_rc_ensure(rc_opt + 1, opts);
        memcpy(env->settings.options, rc_opt, rc_len + 1);
    }
    env->settings.initial_seeds.seeds[0] = env->seed;
    env->settings.initial_seeds.seeds[1] = env->seed ^ 0x9E3779B97F4A7C15UL;
    env->settings.initial_seeds.use_init_seeds = true;
    env->settings.time_seed = env->seed;
    env->settings.time_seed_is_set = true;
    env->ctx = nle_start(&env->obs, NULL, &env->settings);
    env->eng_n++;

    nethack_drain_prompts(env);
    {
        int r = 0, rc = 0, g = 0, a = 0;
        nle_identity(env->ctx, &r, &rc, &g, &a);
        env->role_idx = (r >= 0 && r < 13) ? r : 0;
        env->race_idx = (rc >= 0 && rc < 5) ? rc : 0;
        env->gend_idx = (g == 1) ? 1 : 0;
    }
    nle_obs_refresh(env->ctx, &env->obs); // full fill: prev_* seeds read blstats
    if (nethack_msg_tap) nethack_msg_tap(env); // welcome arrives pre-step

    env->prev_score = 0;
    env->prev_exp = env->blstats[NLE_BL_EXP];
    env->start_gold = env->blstats[NLE_BL_GOLD];
    env->ach_lev = nethack_holds_true(env, NH_GLYPH_OBJ_OFF + 160); // a kit's own ring is not an achievement
    env->paid_depth = (int)env->blstats[NLE_BL_DEPTH];
    env->prev_gold = 0; // clamped net gold
    env->prev_depth = (int)env->blstats[NLE_BL_DEPTH];
    env->prev_time = env->blstats[NLE_BL_TIME];
    env->prev_action = -1;
    short scratch[2 * NETHACK_PATH_MAX]; // discard boot-walk residue
    nle_path_drain(env->ctx, scratch, NETHACK_PATH_MAX);
    env->prev_floor = (unsigned)(env->blstats[NLE_BL_DNUM] << 8 | env->blstats[NLE_BL_DLEVEL]);
    env->disc0 = nle_discoveries(env->ctx);
    env->engid_tested = 0;
    env->wish_done = 0;
    memset(env->kn_otyp, 0, sizeof env->kn_otyp);
    memset(env->kn_tag, 0, sizeof env->kn_tag);
    env->kn_open = 0, env->engid_app = -1, env->engid_tells = 0, env->wish_ttl = 0, env->engid_pre = env->engid_dust = 0;
    env->enh_ready = 0;
    env->gp_len = -1;
    env->cant_hold = 0; env->cant_hold_t = 0;
    env->rf_n = 0; env->prev_dir = -1;
    memset(&env->stats, 0, offsetof(Stats, visited)); // a scout-ledger row is zeroed when a floor claims it
    memset(env->obj_mem, 0, sizeof(env->obj_mem));
    env->terr_floor = 0xFFFFFFFFu;
    env->stats.max_depth = env->prev_depth;
    env->stats.max_xp = (int)env->blstats[NLE_BL_XP];
    env->stats.min_ac = (int)env->blstats[NLE_BL_AC];
    env->stats.last_ac = (int)env->blstats[NLE_BL_AC];
    memset(env->ev_verbs, 0, sizeof(env->ev_verbs));
    env->ev_altd[0] = env->ev_altd[1] = env->ev_altd[2] = 99;
    env->ev_x0 = env->ev_x = (int)env->blstats[NLE_BL_X]; env->ev_y0 = env->ev_y = (int)env->blstats[NLE_BL_Y];
    env->ev_t0 = env->blstats[NLE_BL_TIME];
    env->ev_d0 = (int)env->blstats[NLE_BL_DEPTH]; env->ev_dn = (int)env->blstats[NLE_BL_DNUM]; env->ev_dl = (int)env->blstats[NLE_BL_DLEVEL];
    { static long epn = 0; env->ev_epid = __atomic_add_fetch(&epn, 1, __ATOMIC_RELAXED); }
    nethack_pack_obs(env);
}

void puf_reset(Nethack* env) {
    env->pending_reset = 1;
}

// reward

static void nethack_update_stats(Nethack* env) {
    if (env->blstats[NLE_BL_CAP] > 0) env->stats.burdened_steps++;
    env->stats.last_hunger = (int)env->blstats[NLE_BL_HUNGER];
    env->prev_score = env->blstats[NLE_BL_SCORE];
    env->prev_time = env->blstats[NLE_BL_TIME];
    env->prev_depth = (int)env->blstats[NLE_BL_DEPTH];
}

// First-visit scout claim, keyed by (dnum, dlevel): a tile pays once per
// episode, so revisiting cannot farm it.
static float nethack_tile_claim(Nethack* env, long dn, long dl, long px, long py) {
    if (px < 0 || px >= NH_COLS || py < 0 || py >= NH_ROWS) return 0.0f;
    if (dn < 0 || dn > 15 || dl < 1 || dl > 64) return 0.0f;
    unsigned short key = (unsigned short)(dn << 8 | dl);
    int d = -1;
    for (int i = 0; i < env->stats.n_visited_floors; i++) {
        if (env->stats.visited_key[i] != key) continue;
        d = i;
        break;
    }
    if (d < 0) {
        if (env->stats.n_visited_floors >= NETHACK_MAX_DEPTH) return 0.0f;
        d = env->stats.n_visited_floors++;
        env->stats.visited_key[d] = key;
        memset(env->stats.visited[d], 0, sizeof(env->stats.visited[d]));
    }
    int idx = (int)py * NH_COLS + (int)px;
    uint64_t* w = &env->stats.visited[d][idx >> 6], bit = 1ull << (idx & 63);
    if (*w & bit) return 0.0f;
    *w |= bit;
    return 1.0f;
}

static float nethack_reward(Nethack* env) {
    // death payout
    if (env->obs.done) return env->death_penalty;
    long score_before = env->prev_score; // update_stats overwrites prev_score below
    nethack_update_stats(env);

    int depth = (int)env->blstats[NLE_BL_DEPTH];

    // term order is the record run's summation order: exp gold descent xp
    // scout ac. Float adds are order-sensitive; reordering breaks bit repro.
    float r = 0.0f;

    // exp, gains only
    long exp = env->blstats[NLE_BL_EXP];
    // NH_EXP_MAX=1: pay only above the episode's best (a drained level earned back pays nothing)
    if (nh_exp_max < 0) { const char* e = getenv("NH_EXP_MAX"); nh_exp_max = e && e[0] == '1'; }
    if (exp > env->prev_exp)
        r += env->exp_coef * (float)(exp - env->prev_exp);
    if (!nh_exp_max || exp > env->prev_exp) env->prev_exp = exp;

    // gold, net of start
    long g = env->blstats[NLE_BL_GOLD] - env->start_gold;
    if (g < 0) g = 0;
    r += env->gold_coef * (float)(g - env->prev_gold);
    env->prev_gold = g;

    // floor: pays once per new unique (dnum, dlevel) floor entered (branches count)
    long dn = env->blstats[NLE_BL_DNUM], dl = env->blstats[NLE_BL_DLEVEL];
    if (dn >= 0 && dn < 16 && dl >= 1 && dl <= 64) {
        unsigned long long fb = 1ULL << (dl - 1);
        if (!(env->stats.floors_bits[dn] & fb)) {
            env->stats.floors_bits[dn] |= fb;
            env->stats.floors++;
            r += env->floor_coef;
        }
    }

    // NH_ACH_LEV=C (scaffold probe): C once per episode when an identified ring of levitation is first in the pack
    static float ach_lev_coef = -1.0f;
    if (ach_lev_coef < 0.0f) { const char* e = getenv("NH_ACH_LEV"); ach_lev_coef = e ? (float)atof(e) : 0.0f; }
    if (ach_lev_coef > 0.0f && !env->ach_lev && nethack_holds_true(env, NH_GLYPH_OBJ_OFF + 160)) { env->ach_lev = 1; r += ach_lev_coef; env->stats.ach_lev++; }

    // descent pays per max-depth delta
    // NH_READY=K (scaffold): descent pays only up to K x the experience level (progress = min(max depth, K * XL)), so a dive
    // past readiness pays once the hero has levelled up
    static float nh_ready = -1.0f;
    if (nh_ready < 0.0f) { const char* e = getenv("NH_READY"); nh_ready = e ? (float)atof(e) : 0.0f; }
    if (nh_ready > 0.0f) {
        if (depth > env->stats.max_depth) env->stats.max_depth = depth;
        int cap = (int)(nh_ready * (float)env->blstats[NLE_BL_XP]), prog = env->stats.max_depth < cap ? env->stats.max_depth : cap;
        if (prog > env->paid_depth) { r += env->descent_coef * (float)(prog - env->paid_depth); env->paid_depth = prog; }
    } else if (depth > env->stats.max_depth) {
        r += env->descent_coef * (float)(depth - env->stats.max_depth);
        env->stats.max_depth = depth;
    }

    // xp level, max only
    int xp = (int)env->blstats[NLE_BL_XP];
    if (xp > env->stats.max_xp) {
        r += env->xp_coef * (float)(xp - env->stats.max_xp);
        env->stats.max_xp = xp;
    }

    // in-game score delta (the eval metric itself); coef 0 adds exactly 0.0f
    r += env->score_coef * (float)(env->blstats[NLE_BL_SCORE] - score_before);

    // scout: pay every tile walked this step; a rush resolves many moves in
    // one nle_step, so drain the engine's path rather than crediting only
    // where the hero stopped. A mid-step level change (trapdoor, hole)
    // leaves path coords from the old floor -- skip those.
    unsigned floor = (unsigned)(dn << 8 | dl);
    short path[2 * NETHACK_PATH_MAX];
    int n = nle_path_drain(env->ctx, path, NETHACK_PATH_MAX);
    if (floor != env->prev_floor) n = 0;
    env->prev_floor = floor;

    float fresh = 0.0f;
    int touched = 0;
    for (int i = 0; i < n; i++) {
        float c = nethack_tile_claim(env, dn, dl, path[2 * i], path[2 * i + 1]);
        fresh += c;
        touched += (c > 0.0f);
    }
    // no usable path: non-move verbs or never left the tile
    if (!n) {
        float c = nethack_tile_claim(env, dn, dl,
                      env->blstats[NLE_BL_X], env->blstats[NLE_BL_Y]);
        fresh += c;
        touched += (c > 0.0f);
    }

    if (fresh > 0.0f) {
        r += env->scout_coef * fresh;
        env->stats.new_tiles += touched;
    }

    long ac = env->blstats[NLE_BL_AC];
    env->stats.last_ac = (int)ac;
    if ((int)ac < env->stats.min_ac) env->stats.min_ac = (int)ac;
    if (!env->obs.done) { // death-step blstats are torn down
        env->stats.last_gold = env->blstats[NLE_BL_GOLD];
        env->stats.last_exp = env->blstats[NLE_BL_EXP];
        env->stats.last_xlvl = (int)env->blstats[NLE_BL_XP];
        env->stats.last_hp = (int)env->blstats[NLE_BL_HP];
        env->stats.last_hpmax = (int)env->blstats[NLE_BL_HPMAX];
        env->stats.last_depth = (int)env->blstats[NLE_BL_DEPTH];
    }
    return r;
}

// stepping

static void nethack_execute(Nethack* env, int verb, int slot, int dirkey, int* bad_pick) {
    Stats* st = &env->stats;
    switch (verb) {
    case NETHACK_ACT_MOVE:
        nethack_send_key(env, dirkey);
        break;
    case NETHACK_ACT_RUN:
        st->verb_uses[verb]++;
        nethack_send_key(env, dirkey - 32); // uppercase = run
        break;
    case NETHACK_ACT_DOWN:
        nethack_send_key(env, '>');
        // the Valley's "Are you sure you want to enter?" sits behind a --More--, where the prompt drain would ESC it (= no)
        for (int i = 0; i < 4 && !env->obs.done; i++) {
            if (env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "want to enter")) { nethack_send_key(env, 'y'); break; }
            if (!env->misc[NETHACK_MISC_XWAIT]) break;
            nethack_send_key(env, '\r');
        }
        break;
    case NETHACK_ACT_UP:
        nethack_send_key(env, '<'); // also the first action after a reset, picked on the last game's final frame
        break;
    case NETHACK_ACT_KICK:
        nethack_send_key(env, 4); // ^D
        nethack_answer_direction(env, dirkey);
        break;
    case NETHACK_ACT_SEARCH:
        st->verb_uses[verb]++;
        nethack_send_key(env, 's');
        break;
    case NETHACK_ACT_ELBERETH:
        st->verb_uses[verb]++;
        nethack_do_elbereth(env);
        break;
    case NETHACK_ACT_SEARCH20:
        st->verb_uses[verb]++;
        nethack_send_key(env, '2');
        nethack_send_key(env, '0');
        nethack_send_key(env, 's');
        break;
    case NETHACK_ACT_PICKUP: {
        int purchase = nle_shop_price(env->ctx) > 0; // 0 = own/no-charge pile, nothing to pay
        st->verb_uses[verb]++;
        nethack_send_key(env, ',');
        nethack_answer_menu(env);
        // shop pickup bills you; settle it now (the mask guarantees we can)
        if (purchase && !env->obs.done) {
            nethack_send_key(env, 'p');
            st->buys++;
        }
        break;
    }
    case NETHACK_ACT_PRAY:
        st->verb_uses[verb]++;
        nethack_send_key(env, 0x80 | 'p');
        break;
    case NETHACK_ACT_WEAR:
        nethack_wear_takeoff_conflict(env, slot);
        nethack_item_use(env, 'W', NH_ND("want to wear"), NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_EAT:
        nethack_item_use(env, 'e', NH_ND("want to eat"), NH_ND("here; eat"), slot, &st->verb_uses[verb], bad_pick); // "eat it?" and "eat one?"
        break;
    case NETHACK_ACT_QUAFF:
        nethack_item_use(env, 'q', NH_ND("want to drink"), NH_ND("rink from the"), slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_THROW:
        if (nethack_item_use(env, 't', NH_ND("want to throw"), NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, dirkey);
        break;
    case NETHACK_ACT_ZAP:
        if (nethack_item_use(env, 'z', NH_ND("want to zap"), NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, dirkey);
        break;
    case NETHACK_ACT_ZAPDOWN:
        if (nethack_item_use(env, 'z', NH_ND("want to zap"), NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, '>');
        break;
    case NETHACK_ACT_TAKEOFF:
        nethack_item_use(env, 'T', NH_ND("take off"), NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_PUTON:
        nethack_item_use(env, 'P', NH_ND("put on"), NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_REMOVE:
        nethack_item_use(env, 'R', NH_ND("remove"), NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_WIELD:
        nethack_verb_wield(env, slot, bad_pick);
        break;
    case NETHACK_ACT_APPLY:
        if (nethack_item_use(env, 'a', NH_ND("apply"), NULL, slot, &st->verb_uses[verb], bad_pick)) {
            // a digging tool digs the chosen way (APPLYDOWN digs down); an instrument improvises, and a frost or fire horn
            // then fires the chosen way
            nethack_apply_dialogue(env);
            nethack_answer_direction(env, dirkey);
        }
        break;
    case NETHACK_ACT_ZAPSELF:
        if (nethack_item_use(env, 'z', NH_ND("want to zap"), NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, '.');
        break;
    case NETHACK_ACT_CASTSELF:
        st->verb_uses[verb]++;
        nethack_send_key(env, 'Z');
        if (!env->obs.done && env->misc[NETHACK_MISC_XWAIT]) {
            nethack_send_key(env, 'a' + (slot >= 0 && slot < NETHACK_SPELL_SLOTS ? slot : 0));
            nethack_answer_direction(env, '.');
        }
        break;
    case NETHACK_ACT_APPLYDOWN: {
        int ds = nethack_digger_slot(env);
        if (ds >= 0 && nethack_item_use(env, 'a', NH_ND("apply"), NULL, ds, &st->verb_uses[verb], bad_pick)) {
            nethack_apply_dialogue(env);
            nethack_answer_direction(env, '>');
        }
        break;
    }
    case NETHACK_ACT_READ: {
        int oc = env->inv_oclasses[slot];
        // the TARGET item: an identify menu picks it (its letter, then RET; a known one is not offered: all, as before), a
        // charging scroll charges it
        int tl = env->target_slot >= 0 && env->target_slot < NETHACK_INV_SLOTS ? env->inv_letters[env->target_slot] : 0;
        if (tl && env->inv_true[env->target_slot] != NETHACK_PAD_GLYPH) tl = 0;
        if (nethack_item_use(env, 'r', NH_ND("read"), NULL, slot, &st->verb_uses[verb], bad_pick)) {
            if (oc == 9) st->reads_scroll++;
            else if (oc == 10) st->reads_book++;
            if (tl && !env->obs.done && env->misc[NETHACK_MISC_XWAIT]) {
                nethack_send_key(env, tl);
                if (!env->obs.done && env->misc[NETHACK_MISC_XWAIT]) nethack_send_key(env, '\r');
            }
            nethack_answer_menu(env);
            for (int i = 0; i < 4 && !env->obs.done; i++) {
                if (env->misc[NETHACK_MISC_XWAIT]) nethack_send_key(env, '\r');
                else if (env->misc[NETHACK_MISC_YN] && nethack_msg_contains(env, "want to charge")) {
                    char cand[52];
                    int n = nethack_parse_candidates(env, cand, (int)sizeof(cand)), ok = 0;
                    for (int j = 0; j < n; j++) ok |= tl && cand[j] == tl;
                    nethack_send_key(env, ok ? tl : 27);
                    break;
                } else break;
            }
        }
        break;
    }
    case NETHACK_ACT_ALTAR_ID: {
        st->verb_uses[verb]++;
        if (env->blstats[NLE_BL_DNUM] == NH_DNUM_PLANES) {
            // on the planes the altar verb offers the Amulet (#offer, M-o): the policy has no offer action of its own
            int am = -1;
            for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i]; i++)
                if (env->inv_true[i] == NH_GLYPH_OBJ_OFF + NH_OTYP_AMULET_OF_YENDOR) am = i;
            if (am >= 0) {
                st->offers++;
                nethack_item_use(env, 0x80 | 'o', NH_ND("sacrifice"), NULL, am, NULL, NULL);
                nethack_drain_prompts(env);
                break;
            }
        }
        // each drop onto an altar flashes the item's curse state (sets bknown),
        // so dump everything still unknown and take it straight back
        for (int i = 0; i < NETHACK_INV_SLOTS && env->inv_letters[i] && !env->obs.done; i++) {
            if (env->inv_oclasses[i] >= NETHACK_NUM_OCLASSES) break;
            if (env->inv_oclasses[i] == 12) continue; // gold: no flash
            const signed char* st8 = &env->obs.inv_state[i * NLE_INV_STATE_FIELDS];
            if (st8[0] != 0 || (st8[5] & 1)) continue;  // BUC known, or worn
            nethack_item_use(env, 'd', NH_ND("drop"), NULL, i, NULL, NULL);
        }
        if (!env->obs.done) {
            nethack_send_key(env, ',');
            nethack_answer_menu(env);
        }
        break;
    }
    case NETHACK_ACT_TIP:
        // M('T') = #tip; the "tip it? [ynq]" prompt auto-commits, spillage
        // lands underfoot for PICKUP. Locked -> "It's locked." (kick first).
        st->verb_uses[verb]++;
        nethack_send_key(env, 0x80 | 'T');
        break;
    case NETHACK_ACT_ENGRAVE_ID:
        st->verb_uses[verb]++;
        nethack_do_engrave_id(env);
        break;
    case NETHACK_ACT_CAST: {
        // Z, then 'a' = first known spell; directional spells then prompt and
        // take the (ZAP-masked) direction, self-spells resolve immediately
        st->verb_uses[verb]++;
        nethack_send_key(env, 'Z');
        // proceed only if the spell chooser menu actually opened (xwait):
        // a zero-turn refusal (unmirrored rejectcasting case) leaves the
        // main prompt, where 'a' would open an apply prompt instead
        if (!env->obs.done && env->misc[NETHACK_MISC_XWAIT]) {
            nethack_send_key(env, 'a' + (slot >= 0 && slot < NETHACK_SPELL_SLOTS ? slot : 0));
            nethack_answer_direction(env, dirkey);
        }
        break;
    }
    case NETHACK_ACT_DROP:
        nethack_item_use(env, 'd', NH_ND("drop"), NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    }
}

// compute_mask writes through this flat alias of agents[0].action_mask
static void nethack_sync_buffers(Nethack* env) {
    env->action_mask = env->agents[0].action_mask;
    if (env->agents[0].observations != env->obs_bound) nethack_bind_glyphs(env);
}

void puf_step(Nethack* env) {
    nethack_sync_buffers(env); // agent pointers are re-dealt between epochs
    nethack_od_begin(env);
    nethack_inv_state_rebind(env);
    if (env->pending_reset) {
        // the actions were picked on the frame before this reset: return the new game's first frame instead of playing them
        env->pending_reset = 0;
        nethack_do_reset(env);
        env->agents[0].rewards[0] = 0.0f;
        env->agents[0].terminals[0] = 1.0f; // as an eager reset: the recurrent state from the stale frame is zeroed
        return;
    }

    int verb = (int)env->agents[0].actions[0];
    int head = NETHACK_VERBS[verb].head;
    int slot = (head >= 0) ? (int)env->agents[0].actions[1 + head] : 0;
    if (NH_IS_CAST(verb)) slot = (int)env->agents[0].actions[NETHACK_ACT_SPELL];
    env->target_slot = (int)env->agents[0].actions[1 + NETHACK_TARGET_HEAD];
    int dh = nethack_dir_head(verb);
    int dirkey = NETHACK_DIR_KEYS[dh >= 0 ? (int)env->agents[0].actions[NETHACK_ACT_DIR0 + dh] : 0];

    long time_before = env->blstats[NLE_BL_TIME];
    long hx0 = env->blstats[NLE_BL_X], hy0 = env->blstats[NLE_BL_Y], hd0 = env->blstats[NLE_BL_DEPTH];
    int bad_pick = 0;
    long moves0 = nle_moves_used(env->ctx);
    nethack_execute(env, verb, slot, dirkey, &bad_pick);

    env->prev_action = verb;
    env->prev_dir = dh >= 0 ? (int)env->agents[0].actions[NETHACK_ACT_DIR0 + dh] : -1;
    nethack_track_cant_hold(env); // before prompt handling blanks the message
    nethack_handle_prompts(env);
    if (!env->obs.done) nle_obs_refresh(env->ctx, &env->obs);
    // the action spent no move: the game refused it (exact, unlike the turn counter for a fast hero). Remember it so the mask
    // keeps it off until the hero spends a move; one the mask could not single out (refused again) takes its whole verb
    if (!env->obs.done && nle_moves_used(env->ctx) == moves0) {
        env->stats.free_actions++;
        if (env->rf_at != moves0) env->rf_n = 0, env->rf_at = moves0;
        int rs = head >= 0 || NH_IS_CAST(verb) ? slot : -1, rd = head < 0 && !NH_IS_CAST(verb) ? env->prev_dir : -1;
        for (int k = 0; k < env->rf_n; k++)
            if (env->rf_verb[k] == verb && env->rf_slot[k] == rs && env->rf_dir[k] == rd) rs = rd = -1;
        if (env->rf_n < 32) env->rf_verb[env->rf_n] = verb, env->rf_slot[env->rf_n] = rs, env->rf_dir[env->rf_n] = rd, env->rf_n++;
    }
    nethack_auto_enhance(env);

    if (bad_pick) env->stats.illegal_actions++;
    if (verb >= 0 && verb < NETHACK_NUM_ACTIONS) env->ev_verbs[verb]++;
    if (!env->obs.done) {
        env->ev_x = (int)env->blstats[NLE_BL_X], env->ev_y = (int)env->blstats[NLE_BL_Y];
        env->ev_dn = (int)env->blstats[NLE_BL_DNUM], env->ev_dl = (int)env->blstats[NLE_BL_DLEVEL];
    }
    if (!env->obs.done && env->blstats[NLE_BL_DNUM] == NH_DNUM_PLANES && env->blstats[NLE_BL_DEPTH] == -5) {
        static const int ax[3] = {10, 40, 70}, ay[3] = {10, 6, 10}; // the Astral Plane's three high altars
        int x = (int)env->blstats[NLE_BL_X], y = (int)env->blstats[NLE_BL_Y];
        for (int k = 0; k < 3; k++) {
            int d = abs(x - ax[k]) > abs(y - ay[k]) ? abs(x - ax[k]) : abs(y - ay[k]);
            if (d < env->ev_altd[k]) env->ev_altd[k] = d;
        }
    }
    if (env->blstats[NLE_BL_TIME] > time_before) env->stats.valid_moves++;
    env->stats.length++;

    float reward = nethack_reward(env);
    env->agents[0].rewards[0] = reward;
    env->stats.ret += reward;

    int done = env->obs.done || env->stats.length >= NETHACK_MAX_EPISODE_STEPS;
    env->agents[0].terminals[0] = done ? 1.0f : 0.0f; // truncation reported as terminal too
    if (done) {
        nethack_add_log(env, env->obs.done ? env->obs.how_done : -1);
        // eager same-thread reset: the terminal step returns the fresh obs
        nethack_do_reset(env);
    } else {
        nethack_pack_obs(env);
    }
}

void puf_close(Nethack* env) {
    if (env->ctx != NULL) {
        nle_end(env->ctx);
        env->ctx = NULL;
    }
    nethack_rm_vardir(env->vardir);
    env->vardir[0] = '\0';
}

void puf_render(Nethack* env) {
    if (!nethack_want_chars) { nethack_want_chars = 1; env->obs.chars = env->chars; } // grid fills from the next step
    printf("\x1b[H\x1b[2J");
    for (int r = 0; r < NH_ROWS; r++) {
        for (int c = 0; c < NH_COLS; c++) {
            unsigned char ch = env->chars[r * NH_COLS + c];
            putchar(ch ? ch : ' ');
        }
        putchar('\n');
    }
    printf("HP %ld/%ld  AC %ld  Dlvl %ld  Score %ld  T %ld\n",
           env->blstats[NLE_BL_HP], env->blstats[NLE_BL_HPMAX],
           env->blstats[NLE_BL_AC], env->blstats[NLE_BL_DEPTH],
           env->blstats[NLE_BL_SCORE], env->blstats[NLE_BL_TIME]);
    if (env->n_spells > 0)
        printf("Sp: id%d L%d fail%d%%  x%d\n", env->spell_ids[0],
               env->spell_levs[0], env->spell_fails[0], env->n_spells);
    printf("Msg: %.*s\n", NLE_MESSAGE_SIZE, env->message);
    fflush(stdout);
}

void puf_init(Env* env, Dict* kwargs) {
    env->num_agents = 1;
    env->agents[0].policy = 0;
    init(env);
    env->gold_coef = dict_get(kwargs, "gold_coef");
    env->score_coef = dict_get(kwargs, "score_coef");
    env->exp_coef = dict_get(kwargs, "exp_coef");
    env->descent_coef = dict_get(kwargs, "descent_coef");
    env->floor_coef = dict_get(kwargs, "floor_coef");
    env->scout_coef = dict_get(kwargs, "scout_coef");
    env->xp_coef = dict_get(kwargs, "xp_coef");
    env->death_penalty = dict_get(kwargs, "death_penalty");
    env->mask_search20 = dict_get(kwargs, "mask_search20");
    env->mask_run = dict_get(kwargs, "mask_run");
    env->multi_role = dict_get(kwargs, "multi_role");
}

// Export order: outcomes first (score/depth/reaches/deaths), then action
// stats, then per-step diagnostics. Dict insertion order is what the
// dashboard/CSV see.
void puf_log(Log* log, Dict* out) {
    dict_set(out, "perf", log->perf);
    dict_set(out, "score", log->score);
    dict_set(out, "episode_return", log->episode_return);
    dict_set(out, "episode_length", log->episode_length);
    dict_set(out, "max_depth", log->max_depth);
    dict_set(out, "min_ac", log->min_ac);
    dict_set(out, "depth_5", log->depth_5);
    dict_set(out, "depth_10", log->depth_10);
    dict_set(out, "depth_15", log->depth_15);
    dict_set(out, "mines_depth", log->mines_depth);
    dict_set(out, "sokoban_depth", log->sokoban_depth);
    dict_set(out, "sells", log->sells);
    dict_set(out, "ach_lev", log->ach_lev);
    dict_set(out, "buys", log->buys);
    dict_set(out, "role_ix", log->role_ix);
    dict_set(out, "discoveries", log->discoveries);
    dict_set(out, "death_combat", log->death_combat);
    dict_set(out, "death_weak", log->death_weak);
    dict_set(out, "death_starved", log->death_starved);
    dict_set(out, "death_other", log->death_other);
    dict_set(out, "death_mon_level", log->death_mon_level);
    dict_set(out, "death_ac", log->death_ac);
    for (int v = 0; v < NETHACK_NUM_ACTIONS; v++) {
        if (NETHACK_VERB_STAT[v])
            dict_set(out, NETHACK_VERB_STAT[v], log->verb_uses[v]);
    }
    dict_set(out, "valid_moves", log->valid_moves);
    dict_set(out, "illegal_actions", log->illegal_actions);
    dict_set(out, "new_tiles", log->new_tiles);
    dict_set(out, "enhances", log->enhances);
    dict_set(out, "wishes", log->wishes);
    dict_set(out, "floor_eats", log->floor_eats);
    dict_set(out, "reads_scroll", log->reads_scroll);
    dict_set(out, "reads_book", log->reads_book);
    dict_set(out, "burdened_frac", log->burdened_frac);
    dict_set(out, "game_time", log->game_time);
    dict_set(out, "max_xp_level", log->max_xp_level);
    dict_set(out, "gold", log->gold);
    dict_set(out, "exp_points", log->exp_points);
    dict_set(out, "floors", log->floors);
    dict_set(out, "truncated", log->truncated);
    dict_set(out, "ascended", log->ascended);
    dict_set(out, "astral_altar", log->astral_altar);
    dict_set(out, "offers", log->offers);
}

// Per-(verb,head) consumption map for PPO consumed-head gating (weak symbol
// read by src/algo.cu). heads: [0]=verb, [1..12]=slot heads 0..11,
// [13..18]=per-verb dir heads, [19]=spell-slot head (CAST); NH_TARGET puts the TARGET head at [13] and shifts the rest. A head is
// "consumed" iff the sampled verb actually uses it.
#define PUFFER_PROVIDES_HEAD_CONSUME_MAP 1
const signed char* env_head_consume_map(int* n_verbs, int* n_atns) {
    static signed char map[NETHACK_NUM_ACTIONS * NUM_ATNS];
    static int built = 0;
    if (!built) {
        memset(map, 0, sizeof(map));
        for (int v = 0; v < NETHACK_NUM_ACTIONS; v++) {
            signed char* row = map + v * NUM_ATNS;
            row[0] = 1; // verb head: always
            int sh = NETHACK_VERBS[v].head; // slot head 0..11 or -1
            if (sh >= 0) row[1 + sh] = 1;
            int dh = nethack_dir_head(v);
            if (dh >= 0) row[NETHACK_ACT_DIR0 + dh] = 1;
            if (NH_IS_CAST(v)) row[NETHACK_ACT_SPELL] = 1; // spell-slot head
            if (v == NETHACK_ACT_READ) row[1 + NETHACK_TARGET_HEAD] = 1; // READ's second item
        }
        built = 1;
    }
    *n_verbs = NETHACK_NUM_ACTIONS;
    *n_atns = NUM_ATNS;
    return map;
}
