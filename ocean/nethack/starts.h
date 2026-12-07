// Episode starts from positions in the game, by segment. In [env], starts weighs the segments, e.g. "new:0.5 astral:0.5"
// (new: an ordinary new game). starts_dir holds each segment's <segment>.train.tsv and <segment>.heldout.tsv, one start per line:
// name TAB character (role-race-align-gender) TAB spec, a PufferHack ph_build file (a path relative to the list). Each spec is
// built once per process, in a game of its own seeded from its name, and its saved game kept; a reset starts a game as that
// character, loads the saved game and reseeds it from the episode seed. starts_dropout = 1 (the default) then thins a training
// start's kit afresh at every reset: a keep fraction f ~ U(0,1) and the item draws come from the episode seed, and PufferHack's
// kitkeep keeps each carried item with probability f (a container while anything in it stays; the Amulet, Bell, Candelabrum and
// Book always). starts_heldout = 1 plays the held-out lists in order instead, every start and then every start again, each with
// the kit its spec gives (evaluations: thinned kits come as their own lists).
#include <pthread.h>

typedef struct {
    char name[64];
    const char* options_file; // the character's game options
    char* spec;               // the ph_build text, until built
    void* game;               // the saved game
    size_t len;
} NhStart;
typedef struct { char name[32]; double weight; NhStart* starts; int n; } NhSegment;
#define NH_SEGMENTS_MAX 16
static NhSegment nh_segs[NH_SEGMENTS_MAX];
static int nh_nsegs, nh_nstarts, nh_starts_heldout, nh_starts_dropout;
static double nh_new_weight, nh_weight_sum;
static long nh_enum_next; // held-out: the next start to play

static uint64_t nh_mix64(uint64_t z) {
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}
static char* nh_read_file(const char* path) {
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char* s = (char*)malloc((size_t)n + 1);
    s[fread(s, 1, (size_t)n, f)] = 0;
    fclose(f);
    return s;
}

// build a start: a game of its own (in a fresh game directory, so no env's record reads into it), the spec applied, the game
// saved. Seeded as PufferHack-Data's build_ckpts seeds the library: from the number in the name, which a start's kit tiers and
// draws share, so they share one game (the dungeon, the object appearances, the clock). Builds run one at a time: each
// character's options are parsed once here, before resets run concurrently
static int nethack_build_start(NhStart* st, const ph_config* cfg) {
    ph_config c = *cfg;
    unsigned long core = strtoul(st->name + strcspn(st->name, "0123456789"), NULL, 10) + 1;
    c.var_dir = NULL;
    c.options_file = st->options_file;
    c.seed_core = core, c.seed_disp = core + 7, c.seeded_clock = 1, c.clock_seed = core * 2654435761UL;
    ph_obs o;
    memset(&o, 0, sizeof o);
    char err[256] = "no game started";
    ph_game* g = ph_start(&o, &c);
    st->game = g && ph_build(g, &o, st->spec, err, sizeof err) == 0 ? ph_ckpt_save(g, &st->len) : NULL;
    if (!st->game) fprintf(stderr, "starts: %s did not build: %s\n", st->name, err);
    if (g) ph_end(g);
    free(st->spec);
    st->spec = NULL;
    return st->game != NULL;
}

static void nethack_starts_init(const char* mix, const char* dir, int heldout, int dropout, const ph_config* cfg) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static int done;
    pthread_mutex_lock(&mu);
    if (done++) { pthread_mutex_unlock(&mu); return; }
    nh_starts_heldout = heldout, nh_starts_dropout = dropout;
    char buf[512], *at = NULL;
    snprintf(buf, sizeof buf, "%s", mix);
    for (char* tok = strtok_r(buf, " ,", &at); tok; tok = strtok_r(NULL, " ,", &at)) {
        char* colon = strchr(tok, ':');
        double w = colon ? atof(colon + 1) : 1.0;
        if (colon) *colon = 0;
        if (w <= 0.0) continue;
        if (!strcmp(tok, "new")) { nh_new_weight = w; continue; }
        if (nh_nsegs == NH_SEGMENTS_MAX) { fprintf(stderr, "starts: more than %d segments\n", NH_SEGMENTS_MAX); exit(1); }
        NhSegment* sg = &nh_segs[nh_nsegs++];
        snprintf(sg->name, sizeof sg->name, "%s", tok);
        sg->weight = w;
        char list[1024], line[1024];
        snprintf(list, sizeof list, "%s/%s.%s.tsv", dir, tok, heldout ? "heldout" : "train");
        FILE* f = fopen(list, "r");
        if (!f) { fprintf(stderr, "starts: no list %s\n", list); exit(1); }
        int cap = 0;
        while (fgets(line, sizeof line, f)) {
            char* lat = NULL;
            char* name = strtok_r(line, "\t\n", &lat);
            char* character = strtok_r(NULL, "\t\n", &lat);
            char* spec = strtok_r(NULL, "\t\n", &lat);
            if (!name || !character || !spec || name[0] == '#') continue;
            char path[2048], opts[512];
            if (spec[0] == '/') snprintf(path, sizeof path, "%s", spec);
            else snprintf(path, sizeof path, "%s/%s", dir, spec);
            if (sg->n == cap) sg->starts = (NhStart*)realloc(sg->starts, sizeof(NhStart) * (size_t)(cap = cap ? 2 * cap : 256));
            NhStart* st = &sg->starts[sg->n];
            memset(st, 0, sizeof *st);
            snprintf(st->name, sizeof st->name, "%s", name);
            if (!(st->spec = nh_read_file(path))) { fprintf(stderr, "starts: no spec %s\n", path); exit(1); }
            snprintf(opts, sizeof opts, "name:Agent-%s," NETHACK_TRAIN_TAIL "!status_updates", character);
            if (!(st->options_file = ph_options_file(opts))) { fprintf(stderr, "starts: cannot write the options for %s\n", name); exit(1); }
            sg->n++;
        }
        fclose(f);
        int kept = 0;
        for (int i = 0; i < sg->n; i++) if (nethack_build_start(&sg->starts[i], cfg)) sg->starts[kept++] = sg->starts[i];
        fprintf(stderr, "starts: %s %s: %d of %d built\n", sg->name, heldout ? "held out" : "train", kept, sg->n);
        if (!kept) exit(1);
        sg->n = kept;
        nh_nstarts += kept;
        nh_weight_sum += w;
    }
    pthread_mutex_unlock(&mu);
}

// the episode's start (NULL: a new game); the held-out order also sets the episode seed, so one evaluation plays the same games
static NhStart* nethack_pick_start(Nethack* env) {
    env->ev_seg = -1, env->ev_start = -1;
    if (!nh_nsegs) return NULL;
    int s = 0;
    long k;
    if (nh_starts_heldout) {
        long i = __atomic_fetch_add(&nh_enum_next, 1, __ATOMIC_RELAXED);
        k = i % nh_nstarts;
        while (k >= nh_segs[s].n) k -= nh_segs[s++].n;
        env->seed = nh_mix64((uint64_t)i * 0x9E3779B97F4A7C15ull + 0x5EEDull);
    } else {
        double u = (double)(nh_mix64(env->seed) >> 11) * 0x1p-53 * (nh_new_weight + nh_weight_sum);
        if (u < nh_new_weight) return NULL;
        for (u -= nh_new_weight; s < nh_nsegs - 1 && u >= nh_segs[s].weight; s++) u -= nh_segs[s].weight;
        k = (long)((env->seed >> 33) % (unsigned long)nh_segs[s].n);
    }
    env->ev_seg = s, env->ev_start = (int)k;
    return &nh_segs[s].starts[k];
}

// after the game starts as the start's character: its saved game, reseeded from the episode seed
static void nethack_load_start(Nethack* env, const NhStart* st) {
    int r = ph_ckpt_load(env->ctx, st->game, st->len);
    if (r) { fprintf(stderr, "starts: %s did not load (%d)\n", st->name, r); exit(1); }
    ph_set_seed(env->ctx, env->seed, env->seed ^ 0x9E3779B97F4A7C15UL, 0, 0);
    ph_refresh(env->ctx, &env->obs);
    nethack_drain_prompts(env);
    env->ev_kitf = 1.0f;
    if (nh_starts_dropout && !nh_starts_heldout) {
        char spec[96], err[160];
        env->ev_kitf = (float)((double)(nh_mix64(env->seed ^ 0x4B17ull) >> 11) * 0x1p-53);
        snprintf(spec, sizeof spec, "pet keep\nkeep\nkitkeep %.6f %llu\n", env->ev_kitf, (unsigned long long)nh_mix64(env->seed ^ 0xD1B5ull));
        if (ph_build(env->ctx, &env->obs, spec, err, sizeof err) != 0) { fprintf(stderr, "starts: kitkeep: %s\n", err); exit(1); }
        ph_refresh(env->ctx, &env->obs);
        nethack_drain_prompts(env);
    }
}
static const char* nethack_seg_name(int s) { return s < 0 ? "new" : nh_segs[s].name; }
