// Static data for the NetHack env: glyph and layout constants, the action
// space and verb table, engine options, and the telemetry structs.
#pragma once

// object tables

// object-type -> armor slot (ARM_SUIT=0..ARM_SHIRT=6, -1 = not armor), indexed
// by otyp = glyph - NH_GLYPH_OBJ_OFF; generated from the engine's objects[]
#define NH_NUM_OBJECTS 453
#define NH_GLYPH_OBJ_OFF 1906

// glyphs

#define NETHACK_PAD_GLYPH 5976

// NH_APPTOK: an unidentified object of a shuffled-appearance type is shown to the model as its own token,
// NETHACK_APP_BASE + the index of the appearance it wears (helmets, cloaks, gloves, boots, rings, amulets, potions, scrolls,
// spellbooks, wands: the engine's obj_shuffle_range groups, in that order), never as the id of an identified type; a wand's
// engrave-test tag rides the discovered-type channel as NETHACK_APP_BASE + NETHACK_APP_N + tag - 1
#define NETHACK_APP_BASE 5977
#define NETHACK_APP_N 189
#define NETHACK_TAG_N 4 // + 4: a type the hero named after a use that did not identify it ("tried")
static const short nh_app_lo[10] = {78, 125, 136, 143, 150, 178, 272, 298, 340, 383};
static const short nh_app_cnt[10] = {4, 4, 4, 7, 28, 9, 25, 41, 40, 27};
static inline int nethack_app_index(int otyp) {
    for (int k = 0, base = 0; k < 10; base += nh_app_cnt[k++])
        if (otyp >= nh_app_lo[k] && otyp < nh_app_lo[k] + nh_app_cnt[k]) return base + otyp - nh_app_lo[k];
    return -1;
}

// corpse glyphs: [GLYPH_BODY_OFF, +NUMMONS), display.h
#define NETHACK_GLYPH_BODY_OFF 1144
#define NETHACK_NUMMONS 381

// object glyphs [GLYPH_OBJ_OFF, GLYPH_CMAP_OFF); underfoot objects win over terrain
#define NETHACK_GLYPH_OBJ_LO 1906
#define NETHACK_GLYPH_OBJ_HI 2359

// cmap wall glyphs S_vwall..S_trwall; S_stone excluded (= "unexplored")
#define NETHACK_WALL_GLYPH_LO 2360
#define NETHACK_WALL_GLYPH_HI 2370

// stair/ladder/altar cmap glyphs: GLYPH_CMAP_OFF(2359) + S_upstair(23)..
#define NETHACK_GLYPH_UPSTAIR 2382
#define NETHACK_GLYPH_DNSTAIR 2383
#define NETHACK_GLYPH_UPLADDER 2384
#define NETHACK_GLYPH_DNLADDER 2385
#define NETHACK_GLYPH_ALTAR 2386

// obs layout: glyphs | blstats | extra | inventory | item state | discovered | message

#define NH_ROWS 21
#define NH_COLS 79
#define NH_GRID (NH_ROWS * NH_COLS)

// encoder views (GPU-side): egocentric crop + 5x5 patches over the grid
#define NETHACK_CROP 9
#define NETHACK_CROP_GRID (NETHACK_CROP * NETHACK_CROP)

#define NETHACK_NUM_OCLASSES 18 // MAXOCLASSES; inv_oclasses pads with 18
#define NETHACK_OFF_GLYPHS 0
#define NETHACK_OFF_BLSTATS (NH_GRID * 2)

// extra ints: [0] engraving, [1] prev_action, [2..] per-class inv counts,
// in-shop bit + affordability percent, spell block (known count + 8 quads of
// id/level/fail%/retention turns; know 0 = forgotten, the re-read cue),
// encumbrance percent (unclipped past 100) + raw carry capacity
#define NETHACK_SPELL_SLOTS 8
#define NETHACK_OFF_EXTRA (NETHACK_OFF_BLSTATS + PH_BLSTATS_SIZE * 4)
// intrinsics (NH_KPROPS): ph_known_props' 32 bits the player knows (resistances, telepathy, see invisible, speed; extrinsics
// with an identified source too) -- 7% of deaths were poison instadeath at full HP with no persistent resistance input
#define NETHACK_EXTRA_INTS (2 + NETHACK_NUM_OCLASSES + 2 + 1 + 4 * NETHACK_SPELL_SLOTS + 2 + 13 + 5 + 2 + 1)
#define NETHACK_EXTRA_ROLEOH (2 + NETHACK_NUM_OCLASSES + 2 + 1 + 4 * NETHACK_SPELL_SLOTS + 2)
#define NETHACK_EXTRA_INTRINS (NETHACK_EXTRA_ROLEOH + 20)
#define NETHACK_EXTRA_SHOP (2 + NETHACK_NUM_OCLASSES)
#define NETHACK_EXTRA_SPELL (NETHACK_EXTRA_SHOP + 2)
#define NETHACK_EXTRA_WEIGHT (NETHACK_EXTRA_SPELL + 1 + 4 * NETHACK_SPELL_SLOTS)

// inventory: 55 slot glyphs (slot heads index these), then 8 gated int8
// state fields per slot [buc, spe, quan, ero1, ero2, flags, typeknown, rsvd],
// then discovered-type glyphs (true otyp once dknown && oc_name_known, else pad)
#define NETHACK_INV_SLOTS PH_INVENTORY_SIZE
#define NETHACK_OFF_INV (NETHACK_OFF_EXTRA + NETHACK_EXTRA_INTS * 4)
#define NETHACK_OFF_INVST (NETHACK_OFF_INV + NETHACK_INV_SLOTS * 2)
#define NETHACK_OFF_INVTRUE (NETHACK_OFF_INVST + NETHACK_INV_SLOTS * PH_INV_STATE_FIELDS)

// raw topline chars, null-padded; must match NH_MSG_LEN in ocean/nethack/nethack.cu
#define NETHACK_OFF_MSG (NETHACK_OFF_INVTRUE + NETHACK_INV_SLOTS * 2)
#define NETHACK_MSG_LEN 128
#define NETHACK_GLYPH_CMAP_OFF 2359
// typed K-nearest token lists: remembered floor objects (u16 item-row+1 per cell, 0 = none seen; kept while occluded by a
// monster, cleared when the bare floor is shown) and visible monsters
#define NETHACK_GLYPH_PET_OFF 381
#define NETHACK_GLYPH_DET_OFF 762
#define NETHACK_GLYPH_BODY_HI (NETHACK_GLYPH_BODY_OFF + NETHACK_NUMMONS)
// item rows: objects (1906..2358) -> 1..453, bodies (1144..1524) -> 454..834
#ifndef NETHACK_V3_K
#define NETHACK_V3_K 16 // nearest-token cap per typed list (K=32 arm: -DNETHACK_V3_K=32)
#endif
#define NETHACK_V3_MONF 8  // species u16 | dx i8 | dy i8 | flags u8 | diff u8 | speed u8 | pad
#define NETHACK_V3_ITEMF 8 // itemrow u16 | dx i8 | dy i8 | oclass u8 | flags u8 | pad | pad
// lean token block (NH_TOK_OBS): the two typed K-nearest lists WITHOUT the
// dense memory planes (obs H2D dominates rollout; the planes are 5KB/step).
// terr_mem/obj_mem stay env-internal so item tokens keep occlusion memory.
#define NETHACK_OFF_TOKM (NETHACK_OFF_MSG + NETHACK_MSG_LEN)
#define NETHACK_OFF_TOKI (NETHACK_OFF_TOKM + NETHACK_V3_K * NETHACK_V3_MONF)
#define NETHACK_OBS_SIZE (NETHACK_OFF_MSG + NETHACK_MSG_LEN \
                          + NETHACK_V3_K * (NETHACK_V3_MONF + NETHACK_V3_ITEMF))

// engine state

#define NETHACK_PATH_MAX 128 // engine records up to 128 hero tiles/step
#define NETHACK_INTERNAL_KILLER_MLEV 10 // killer monster level, death only

#define NETHACK_MAX_EPISODE_STEPS 100000
#define NETHACK_AUTODISMISS_MAX 64 // cap on prompt-dismiss keystrokes per step
#define NETHACK_MAX_DEPTH 64 // scout bitmaps: max distinct (dnum, dlevel) floors per episode

// hunger states (hack.h): SATIATED 0, NOT_HUNGRY 1, HUNGRY 2, WEAK 3, FAINTING 4
#define NETHACK_HUNGER_WEAK 3

// ph_obs.misc[] prompt-state flags
enum { NETHACK_MISC_YN = 0, NETHACK_MISC_GETLIN = 1, NETHACK_MISC_XWAIT = 2 };

// actions

// action space: verb head (31) + 13 item-slot heads (55) + 6 per-verb
// direction heads (8 each: MOVE RUN KICK THROW ZAP APPLY) + spell-slot head (8)
// NH_ACTFIX (the action-audit fixes): ZAPDOWN zaps a wand at '>', APPLYDOWN (apply a digging tool at '>') takes the pad's
// place, APPLY digs in the chosen direction, EAT eats the chosen item, rays are masked only toward peacefuls, horns fire,
// DOWN plunges through a seen trap door or hole, WIELD and THROW take any item, APPLY anything the engine applies, and
// ZAPSELF / CASTSELF aim a wand or a spell at '.'
#define NETHACK_NUM_ACTIONS 31 // + a pad verb: the 13th slot head would leave the mask odd
#define NETHACK_NUM_DIRS 8
#define NETHACK_DIR_HEADS 6
// NH_TARGET: a 13th slot head, TARGET (12): the second item READ hands the engine (the item an identify menu picks
// first, the item a charging scroll charges)
#define NETHACK_SLOT_HEADS 13
#define NETHACK_TARGET_HEAD 12
#define NETHACK_ACT_DIR0 (1 + NETHACK_SLOT_HEADS) // actions[] index of the first dir head
#define NETHACK_ACT_SPELL (NETHACK_ACT_DIR0 + NETHACK_DIR_HEADS) // actions[] index of the spell-slot head

static const int NETHACK_DIR_KEYS[NETHACK_NUM_DIRS] =
    {'k','j','h','l','y','u','b','n'}; // N S W E NW NE SW SE
static const int NETHACK_DIR_DX[NETHACK_NUM_DIRS] = { 0, 0,-1, 1,-1, 1,-1, 1};
static const int NETHACK_DIR_DY[NETHACK_NUM_DIRS] = {-1, 1, 0, 0,-1,-1, 1, 1};

enum {
    NETHACK_ACT_MOVE = 0,
    NETHACK_ACT_RUN = 1,
    NETHACK_ACT_DOWN = 2,
    NETHACK_ACT_UP = 3,
    NETHACK_ACT_KICK = 4,
    NETHACK_ACT_SEARCH = 5,
    NETHACK_ACT_ELBERETH = 6,
    NETHACK_ACT_WEAR = 7,
    NETHACK_ACT_EAT = 8,
    NETHACK_ACT_QUAFF = 9,
    NETHACK_ACT_PRAY = 10,
    NETHACK_ACT_THROW = 11,
    NETHACK_ACT_ZAP = 12,
    NETHACK_ACT_SEARCH20 = 13, // count-prefixed search: ~20 turns of rest
    NETHACK_ACT_PICKUP = 14, // no slot: grab the pile underfoot (beyond autopickup)
    NETHACK_ACT_TAKEOFF = 15,
    NETHACK_ACT_PUTON = 16,
    NETHACK_ACT_REMOVE = 17,
    NETHACK_ACT_WIELD = 18,
    NETHACK_ACT_APPLY = 19,
    NETHACK_ACT_READ = 20,
    NETHACK_ACT_DROP = 21,
    NETHACK_ACT_ALTAR_ID = 22, // bulk BUC-identify on an altar
    NETHACK_ACT_TIP = 23, // empty a floor container (chest/box) underfoot
    NETHACK_ACT_ENGRAVE_ID = 24, // engrave-test the first unidentified wand
    NETHACK_ACT_CAST = 25, // cast a known spell (fail% is in the obs)
    NETHACK_ACT_ZAPDOWN = 26, // zap a wand straight down (ZAP's item head picks it)
    NETHACK_ACT_APPLYDOWN = 27, // apply a digging tool straight down (the first one carried)
    NETHACK_ACT_PAD = 30, // never legal
    NETHACK_ACT_ZAPSELF = 28, // zap a wand at yourself (ZAP's item head picks it)
    NETHACK_ACT_CASTSELF = 29, // cast a spell at yourself (CAST's spell head picks it)
};

#define NH_IS_CAST(v) ((v) == NETHACK_ACT_CAST || (v) == NETHACK_ACT_CASTSELF)

// dir-head index (0..NETHACK_DIR_HEADS-1) for verbs that take a direction
static inline int nethack_dir_head(int verb) {
    if (verb == NETHACK_ACT_CAST) return 4; // ZAP's dir head + its hostile-ray mask
    switch (verb) {
        case NETHACK_ACT_MOVE: return 0;
        case NETHACK_ACT_RUN: return 1;
        case NETHACK_ACT_KICK: return 2;
        case NETHACK_ACT_THROW: return 3;
        case NETHACK_ACT_ZAP: return 4;
        case NETHACK_ACT_APPLY: return 5;
    }
    return -1;
}

// inventory letter -> bit index (a-z 0-25, A-Z 26-51), -1 for non-letters
static inline int nethack_letter_bit(int c) {
    if (c >= 'a' && c <= 'z') return c - 'a';
    if (c >= 'A' && c <= 'Z') return 26 + c - 'A';
    return -1;
}

// engine options

#define NETHACK_OPTIONS_PRE "autopickup,color,"
#define NETHACK_OPTIONS_POST \
    "mention_walls,nobones,nocmdassist,nolegacy,nosparkle," \
    "pickup_burden:unencumbered,pickup_types:$?!/," \
    "runmode:teleport,showexp,showscore,time,"
#define NETHACK_OPTIONS_TAIL NETHACK_OPTIONS_PRE "disclose:+i +a +v +g +c +o," NETHACK_OPTIONS_POST
// training (no char-grid viewer): no end-of-game disclosure windows or tombstone, built after the episode ends
#define NETHACK_TRAIN_TAIL NETHACK_OPTIONS_PRE "disclose:-i -a -v -g -c -o,!tombstone," NETHACK_OPTIONS_POST

// !status_updates skips the status renderer + recalc_mapseen (~25% of engine)
#define NETHACK_DEFAULT_OPTIONS "name:Agent-mon-hum-neu-mal," NETHACK_OPTIONS_TAIL "!status_updates"
#define NETHACK_TRAIN_DEFAULT_OPTIONS "name:Agent-mon-hum-neu-mal," NETHACK_TRAIN_TAIL "!status_updates"

// verb table

// slot-head legality per verb (masking + decode; execution is nethack_execute)
enum { WORN_ANY = 0, WORN_ONLY = 1, UNWORN_ONLY = 2 };

typedef struct {
    signed char head; // -1 direct verb, 0..11 = item slot head
    unsigned int item_classes;
    unsigned char wornreq;
} Verb;

// DROP excludes COIN: drop-gold was a parser-vetoed no-op exploit
static const Verb NETHACK_VERBS[NETHACK_NUM_ACTIONS] = {
    {-1} /* MOVE */,
    {-1} /* RUN */,
    {-1} /* DOWN */,
    {-1} /* UP */,
    {-1} /* KICK */,
    {-1} /* SEARCH */,
    {-1} /* ELBERETH */,
    {0, 1u<<3, UNWORN_ONLY} /* WEAR */,
    {1, 1u<<7, WORN_ANY} /* EAT */,
    {2, 1u<<8, WORN_ANY} /* QUAFF */,
    {-1} /* PRAY */,
    {3, 0x3EFFFu, WORN_ANY} /* THROW: anything but gold */,
    {4, 1u<<11, WORN_ANY} /* ZAP */,
    {-1} /* SEARCH20 */,
    {-1} /* PICKUP */,
    {5, 1u<<3, WORN_ONLY} /* TAKEOFF */,
    {6, (1u<<4)|(1u<<5), UNWORN_ONLY} /* PUTON */,
    {7, (1u<<4)|(1u<<5), WORN_ONLY} /* REMOVE */,
    {8, 0x3EFFFu, WORN_ANY} /* WIELD: anything but gold */,
    {9, (1u<<2)|(1u<<6)|(1u<<7)|(1u<<8)|(1u<<11), WORN_ANY} /* APPLY: tools, wands, some weapons, food and potions */,
    {10, (1u<<9)|(1u<<10), WORN_ANY} /* READ */,
    {11, 0x3EFFFu, UNWORN_ONLY} /* DROP */,
    {-1} /* ALTAR_ID */,
    {-1} /* TIP */,
    {-1} /* ENGRAVE_ID */,
    {-1} /* CAST */
    , {4, 1u<<11, WORN_ANY} /* ZAPDOWN: the zap head */
    , {-1} /* APPLYDOWN: the first digging tool carried */
    , {4, 1u<<11, WORN_ANY} /* ZAPSELF: the zap head */
    , {-1} /* CASTSELF: the spell head */
    , {-1} /* PAD */
};

// wandb key per verb success counter (NULL = not logged)
static const char* NETHACK_VERB_STAT[NETHACK_NUM_ACTIONS] = {
    NULL /* MOVE */,
    "runs" /* RUN */,
    NULL /* DOWN */,
    NULL /* UP */,
    NULL /* KICK */,
    "searches" /* SEARCH */,
    "engraves" /* ELBERETH */,
    "wears" /* WEAR */,
    "eats" /* EAT */,
    "quaffs" /* QUAFF */,
    "prayers" /* PRAY */,
    "throws" /* THROW */,
    "zaps" /* ZAP */,
    "search20" /* SEARCH20 */,
    "pickups" /* PICKUP */,
    "takeoffs" /* TAKEOFF */,
    "putons" /* PUTON */,
    "removes" /* REMOVE */,
    "wields" /* WIELD */,
    "applies" /* APPLY */,
    NULL /* READ: exported as reads_scroll + reads_book */,
    "drops" /* DROP */,
    "altar_ids" /* ALTAR_ID */,
    "tips" /* TIP */,
    "engrave_ids" /* ENGRAVE_ID */,
    "casts" /* CAST */
    , "zapdowns" /* ZAPDOWN */
    , "applydowns" /* APPLYDOWN */
    , "zapselfs" /* ZAPSELF */
    , "castselfs" /* CASTSELF */
    , NULL /* PAD */
};

// telemetry

typedef struct Log {
    float perf;
    float verb_uses[NETHACK_NUM_ACTIONS]; // success counters, keys = NETHACK_VERB_STAT
    float score;
    float episode_return;
    float episode_length;
    float valid_moves; // steps that advanced NetHack's turn counter
    float illegal_actions; // steps that hit a sub-prompt we ESC'd
    float new_tiles;
    float max_depth; // deepest level reached (depth under-reports at death)
    float floors; // unique (dnum, dlevel) floors visited
    float depth_5, depth_10, depth_15; // fraction of episodes with max_depth >= N
    float mines_depth; // unique Gnomish Mines floors visited (0 = never entered)
    float sokoban_depth; // unique Sokoban floors visited (4 = reached the top)
    float enhances; // #enhance presses (skill advancement claims)
    float wishes; // wish prompts answered from the fixed list
    float floor_eats; // eats that accepted a floor "eat it?" offer
    float reads_scroll;
    float reads_book;
    float discoveries; // object types discovered this episode (oc_name_known delta)
    float sells; // shop sale offers accepted (deliberate drop in a shop)
    float buys; // shop pickups paid for
    float role_ix; // multi-role: sampled engine role index (mixing signature)
    float burdened_frac; // steps with encumbrance > Unencumbered
    float min_ac; // best (lowest) AC reached this episode
    float game_time; // NetHack turns survived
    float max_xp_level;
    float gold; // net gold on the last living obs (score's netgold term)
    float exp_points; // experience points on the last living obs (score's urexp term)
    // episode end reason (game_end_types in hack.h); other = traps/wrath/poison/...
    float death_combat;
    float death_starved;
    float death_other;
    float death_weak; // any death at Weak+ hunger (fainting included)
    float death_mon_level; // killer's monster level (vs max_xp_level = the mismatch)
    float death_ac; // AC on the last obs before death
    float truncated; // hit NETHACK_MAX_EPISODE_STEPS
    float ascended; // how_done ASCENDED (15)
    float astral_altar; // stood on an altar of the Astral Plane
    float offers; // #offer of the Amulet (the altar verb on the planes)
    float n;
} Log;

// per-episode stats; cleared with one memset per reset. The members every step reads or writes come first
typedef struct Stats {
    long valid_moves;
    long new_tiles;
    long burdened_steps;
    long illegal_actions;
    long last_gold; // gold on the last living obs (same teardown)
    long last_exp; // experience points on the last living obs
    int length;
    float ret;
    int min_ac;
    int last_ac; // AC on the last living obs (death-step blstats are torn down)
    int last_xlvl; // xp level on the last living obs
    int last_hp, last_hpmax; // vitals on the last living obs
    int last_hunger;
    int max_depth;
    int max_xp;
    int floors;
    // per-tile scout claim ledger, one bit per tile and one slot per (dnum, dlevel) floor
    int n_visited_floors;
    unsigned short visited_key[NETHACK_MAX_DEPTH]; // dnum << 8 | dlevel per slot
    unsigned long long floors_bits[16]; // dnum 0..15, bit dlevel-1
    long verb_uses[NETHACK_NUM_ACTIONS];
    long enhances;
    long wishes;
    long floor_eats;
    long reads_scroll;
    long reads_book;
    long sells;
    long buys;
    int on_astral_altar;
    int offers;
    int free_actions; // agent actions that spent no move (refused or cancelled)
    uint64_t visited[NETHACK_MAX_DEPTH][(NH_GRID + 63) / 64];
} Stats;

