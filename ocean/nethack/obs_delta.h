// Observation deltas for the trainer's record transport (NH_SRC_SLOTS with NH_SRC_DELTA=2, read by sched_src_delta in
// src/pufferl.cu): per agent row, what changed since the trainer's last record. Map: the rows the engine rewrote. The rest of
// the row and the mask: a snapshot taken at the first step after a record, compared by the trainer. Rows whose snapshot was
// lost, and rows that moved, are sent whole. Inactive (g_od_base NULL) without records.
#define NH_OD_LO (NETHACK_OFF_BLSTATS / 32 * 32) // the snapshot starts at the 32-byte block holding the first byte after the map
#define NH_OD_TAIL (NETHACK_OBS_SIZE - NH_OD_LO)
typedef struct { unsigned packs; unsigned char full; } __attribute__((aligned(64))) NhOdAgent; // one cache line per agent
static unsigned char* g_od_base; static long g_od_mask; static NhOdAgent* g_od_ag;
static __thread struct { int row, valid; unsigned rows; unsigned char snap[NH_OD_TAIL], msnap[1024]; } g_od;

static inline int nh_od_row(const Nethack* env) {
    return g_od_base ? (int)(((const unsigned char*)env->agents[0].observations - g_od_base) / NETHACK_OBS_SIZE) : -1;
}
// step entry: the first step after a record snapshots the row before the engine rewrites it
static void nh_od_begin(Nethack* env) {
    int a = nh_od_row(env);
    if (a < 0) return;
    if (g_od_ag[a].packs++ == 0) {
        if (g_od.valid && g_od.row != a && g_od_ag[g_od.row].packs) g_od_ag[g_od.row].full = 1;
        g_od.row = a; g_od.valid = 1; g_od.rows = 0;
        memcpy(g_od.snap, (const unsigned char*)env->agents[0].observations + NH_OD_LO, NH_OD_TAIL);
        memcpy(g_od.msnap, env->agents[0].action_mask, g_od_mask);
    } else if (!(g_od.valid && g_od.row == a)) g_od_ag[a].full = 1;
}
// every pack: the map rows the engine rewrote since the last pack (all of them on a new level)
static void nh_od_rows(Nethack* env, int new_level) {
    unsigned rows = nle_glyph_take_rows();
    int a = nh_od_row(env);
    if (a >= 0 && g_od.valid && g_od.row == a) g_od.rows |= new_level ? ~0u : rows;
}
// the agent's row moved: send it whole
static void nh_od_moved(Nethack* env) {
    int a = nh_od_row(env);
    if (a >= 0) g_od_ag[a].full = 1;
}
