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
extern unsigned nle_glyph_take_rows(void); // map rows rewritten since the previous call
extern int nle_path_drain(nle_ctx_t*, short*, int);
extern long nle_shop_price(nle_ctx_t*);
extern int nle_terrain_underfoot(nle_ctx_t*);
extern int nle_inside_shop(nle_ctx_t*);
extern int nle_in_getpos(nle_ctx_t*); // getpos waits for a key: 1 a position is required, 2 ESC aborts
extern int nle_container_at(nle_ctx_t*);
extern int nle_food_underfoot(nle_ctx_t*);
extern int nle_discoveries(nle_ctx_t*);
extern int nle_peaceful_at(nle_ctx_t*, int, int);
extern void nle_weight(nle_ctx_t*, int*, int*);
extern int nle_spells(nle_ctx_t*, short*, signed char*, signed char*, int*, int);
extern int nle_cast_blocked(nle_ctx_t*);
extern long nle_moves_used(nle_ctx_t*); // the moves the hero has spent (PufferHack d39f3fe)
extern int nle_known_props(nle_ctx_t*); // NH_KPROPS: the 32 property bits the player knows
extern int nle_type_known(nle_ctx_t*, int); // an identified type's appearance slot (the discoveries list), -1
extern void nle_end(nle_ctx_t*);
extern void nle_identity(nle_ctx_t*, int*, int*, int*, int*);
extern int nle_app_token(nle_ctx_t*, int, int); // NH_APPTOK: the model's token for the object at a map cell
extern int nle_hole_underfoot(nle_ctx_t*); // NH_ACTFIX: a seen trap door or hole underfoot
#ifdef __cplusplus
}
#endif

#include "netlib.h"

#define OBS_SIZE NETHACK_OBS_SIZE
#define NUM_ATNS (NETHACK_ACT_SPELL + 1)
#define ACT_SIZES {NETHACK_NUM_ACTIONS, \
    NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, \
    NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, \
    NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, NETHACK_INV_SLOTS, \
    NETHACK_INV_SLOTS, NETHACK_NUM_DIRS, NETHACK_NUM_DIRS, NETHACK_NUM_DIRS, \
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
#include "deduce.h"


// init

// demo-only obs planes; NULL in training (fills skipped)
static unsigned char* nethack_color_sink;
static unsigned char* nethack_invstr_sink;
static unsigned char* nethack_tty_chars_sink;
static signed char* nethack_tty_colors_sink;
static unsigned char* nethack_tty_cursor_sink;
static const char* nethack_options_override; // demo-only; NULL = default options

static int nethack_want_chars; // renderers/demo bind the char grid; training leaves it unfilled
#include "obs_delta.h"
// glyphs live in the agent's observation slot (the engine writes the grid where
// the trainer reads it); re-bound when the slot moves, carrying the current grid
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
    if (env->obs_bound != base) nh_od_moved(env);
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

void init(Nethack* env) {
    env->seed = 0xCAFEBEEFUL + (unsigned long)env->rng; // rng = env index
    // nle_start deferred to first puf_reset
    nethack_init_settings(env);
}

#include "mask.h"
#include "obs.h"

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
        char rcp[512];
        snprintf(env->settings.options, sizeof(env->settings.options), "@%s", nethack_rc_path_opts(rcp, sizeof(rcp), opts));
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
    env->prev_gold = 0; // clamped net gold
    env->prev_time = env->blstats[NLE_BL_TIME];
    env->prev_action = -1;
    short scratch[2 * NETHACK_PATH_MAX]; // discard boot-walk residue
    nle_path_drain(env->ctx, scratch, NETHACK_PATH_MAX);
    env->prev_floor = (unsigned)(env->blstats[NLE_BL_DNUM] << 8 | env->blstats[NLE_BL_DLEVEL]);
    env->disc0 = nle_discoveries(env->ctx);
    env->wish_done = 0;
    nethack_kn_reset(env);
    env->enh_ready = 0;
    env->gp_len = -1;
    env->cant_hold = 0; env->cant_hold_t = 0;
    env->rf_n = 0; env->prev_dir = -1;
    memset(&env->stats, 0, offsetof(Stats, visited)); // a scout-ledger row is zeroed when a floor claims it
    memset(env->obj_mem, 0, sizeof(env->obj_mem));
    env->terr_floor = 0xFFFFFFFFu;
    env->stats.max_depth = (int)env->blstats[NLE_BL_DEPTH];
    env->stats.max_xp = (int)env->blstats[NLE_BL_XP];
    env->stats.min_ac = (int)env->blstats[NLE_BL_AC];
    env->stats.last_ac = (int)env->blstats[NLE_BL_AC];
    memset(env->ev_verbs, 0, sizeof(env->ev_verbs));
    env->ev_altd[0] = env->ev_altd[1] = env->ev_altd[2] = 99;
    env->ev_x0 = env->ev_x = (int)env->blstats[NLE_BL_X]; env->ev_y0 = env->ev_y = (int)env->blstats[NLE_BL_Y];
    env->ev_t0 = env->blstats[NLE_BL_TIME];
    env->ev_d0 = (int)env->blstats[NLE_BL_DEPTH]; env->ev_dn = (int)env->blstats[NLE_BL_DNUM]; env->ev_dl = (int)env->blstats[NLE_BL_DLEVEL];
    { static long epn = 0; env->ev_epid = __atomic_add_fetch(&epn, 1, __ATOMIC_RELAXED); }
    env->stall_ctr = 0, env->stall_prev_turn = env->blstats[NLE_BL_TIME];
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

    // term order is the record run's summation order: exp gold floor descent xp
    // score scout. Float adds are order-sensitive; reordering breaks bit repro.
    float r = 0.0f;

    // exp, gains only
    long exp = env->blstats[NLE_BL_EXP];
    if (exp > env->prev_exp)
        r += env->exp_coef * (float)(exp - env->prev_exp);
    env->prev_exp = exp;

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

    // descent pays per max-depth delta
    if (depth > env->stats.max_depth) {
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
        nethack_item_use(env, 'W', "want to wear", NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_EAT:
        nethack_item_use(env, 'e', "want to eat", "here; eat", slot, &st->verb_uses[verb], bad_pick); // "eat it?" and "eat one?"
        break;
    case NETHACK_ACT_QUAFF:
        nethack_item_use(env, 'q', "want to drink", "rink from the", slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_THROW:
        if (nethack_item_use(env, 't', "want to throw", NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, dirkey);
        break;
    case NETHACK_ACT_ZAP:
        if (nethack_item_use(env, 'z', "want to zap", NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, dirkey);
        break;
    case NETHACK_ACT_ZAPDOWN:
        if (nethack_item_use(env, 'z', "want to zap", NULL, slot, &st->verb_uses[verb], bad_pick))
            nethack_answer_direction(env, '>');
        break;
    case NETHACK_ACT_TAKEOFF:
        nethack_item_use(env, 'T', "take off", NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_PUTON:
        nethack_item_use(env, 'P', "put on", NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_REMOVE:
        nethack_item_use(env, 'R', "remove", NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    case NETHACK_ACT_WIELD:
        nethack_verb_wield(env, slot, bad_pick);
        break;
    case NETHACK_ACT_APPLY:
        if (nethack_item_use(env, 'a', "apply", NULL, slot, &st->verb_uses[verb], bad_pick)) {
            // a digging tool digs the chosen way (APPLYDOWN digs down); an instrument improvises, and a frost or fire horn
            // then fires the chosen way
            nethack_apply_dialogue(env);
            nethack_answer_direction(env, dirkey);
        }
        break;
    case NETHACK_ACT_ZAPSELF:
        if (nethack_item_use(env, 'z', "want to zap", NULL, slot, &st->verb_uses[verb], bad_pick))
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
        if (ds >= 0 && nethack_item_use(env, 'a', "apply", NULL, ds, &st->verb_uses[verb], bad_pick)) {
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
        if (nethack_item_use(env, 'r', "read", NULL, slot, &st->verb_uses[verb], bad_pick)) {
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
                nethack_item_use(env, 0x80 | 'o', "sacrifice", NULL, am, NULL, NULL);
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
            nethack_item_use(env, 'd', "drop", NULL, i, NULL, NULL);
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
        nethack_item_use(env, 'd', "drop", NULL, slot, &st->verb_uses[verb], bad_pick);
        break;
    }
}

// compute_mask writes through this flat alias of agents[0].action_mask
static void nethack_sync_buffers(Nethack* env) {
    env->action_mask = env->agents[0].action_mask;
    if (env->agents[0].observations != env->obs_bound) nethack_bind_glyphs(env);
}

// stall watchdog: a key-eating modal (getpos-class) can freeze the game turn while swallowing every action; after 96 frozen
// steps, up to 8 ESCs (a harmless no-op at the main prompt)
static void nethack_stall_watchdog(Nethack* env) {
    long turn = env->blstats[NLE_BL_TIME];
    if (turn != env->stall_prev_turn || env->obs.done) {
        env->stall_ctr = 0;
        env->stall_prev_turn = turn;
    } else if (++env->stall_ctr == 96) {
        for (int k = 0; k < 8 && !env->obs.done; k++) nethack_send_key(env, 27);
        env->stall_ctr = 0;
    }
}

void puf_step(Nethack* env) {
    nethack_sync_buffers(env); // agent pointers are re-dealt between epochs
    nh_od_begin(env);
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
        nethack_stall_watchdog(env);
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

// Per-(verb,head) consumption map for PPO consumed-head gating (read by nethack_policy.cu). heads: [0]=verb, [1..13]=slot
// heads 0..12 (12 = TARGET), [14..19]=per-verb dir heads, [20]=spell-slot head (CAST). A head is "consumed" iff the sampled
// verb actually uses it.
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
