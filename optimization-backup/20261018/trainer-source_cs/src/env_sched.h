// env_sched.h — cache-affine rollout scheduler: per-game ownership, lazy active set, borrow-when-idle.
// Measured in the replay harness (experiments/nethack-scheduler-20261012): +11% env SPS over the shared pool at a 350 us inference
// round trip and +6% at 800 us with 2048 agents on 24 cores; no gain below ~40 agents per worker (the pool stays there).
// Every game has an owner worker. A worker steps its own ready games, activating a parked one only when none of its active games is
// ready (so the hot set grows just enough to cover the inference latency), and otherwise steps one tick of another worker's ready
// game (the owner keeps it). Workers never sleep. Inference slot threads pop ready observations from a global ring in windows.
#pragma once
#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <immintrin.h>

typedef struct { int owner; int t; int active; double sent; double t_pop, t_back, w_ring, w_fwd, w_ready, w_step, t_done; } ESAgent; /* w_*: per-segment waits (PUF_SCHED_TRACE) */
typedef struct { int* items; int* tq; double* times; int head, tail, cap, count; volatile int lock; unsigned char* ready; unsigned char* rel; int rh; volatile long tail_seq, head_seq, rh_seq; } ESRing; /* rh: oldest popped position not yet released (staging); *_seq: lock-free staging (PUF_SCHED_LF) */

static inline void es_lock(volatile int* l) { while (__atomic_exchange_n(l, 1, __ATOMIC_ACQUIRE)) _mm_pause(); }
static inline void es_unlock(volatile int* l) { __atomic_store_n(l, 0, __ATOMIC_RELEASE); }
static inline double es_now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec * 1e-9; }

static void es_ring_init(ESRing* r, int cap, int timed) {
    r->items = (int*)calloc(cap, sizeof(int)); r->tq = (int*)calloc(cap, sizeof(int)); r->times = timed ? (double*)calloc(cap, sizeof(double)) : NULL;
    r->head = r->tail = r->count = 0; r->cap = cap; r->lock = 0; r->ready = (unsigned char*)calloc(cap, 1); r->rel = (unsigned char*)calloc(cap, 1); r->rh = 0;
}
static inline void es_push(ESRing* r, int x, double now) {
    es_lock(&r->lock);
    r->items[r->tail] = x; if (r->times) r->times[r->tail] = now;
    r->tail = (r->tail + 1) % r->cap; r->count++;
    es_unlock(&r->lock);
}
static inline void es_push_t(ESRing* r, int x, int t, double now) { /* ready rings: t is fixed while queued, kept inline for es_pop_min */
    es_lock(&r->lock);
    r->items[r->tail] = x; r->tq[r->tail] = t; if (r->times) r->times[r->tail] = now;
    r->tail = (r->tail + 1) % r->cap; r->count++;
    es_unlock(&r->lock);
}
static inline int es_pop_front_below(ESRing* r, int tmin, int* x) {
    if (!__atomic_load_n(&r->count, __ATOMIC_RELAXED)) return 0;
    es_lock(&r->lock);
    int ok = r->count > 0 && r->tq[r->head] < tmin;
    if (ok) { *x = r->items[r->head]; r->head = (r->head + 1) % r->cap; r->count--; }
    es_unlock(&r->lock);
    return ok;
}
static inline int es_pop_front(ESRing* r, int* x) {
    if (!__atomic_load_n(&r->count, __ATOMIC_RELAXED)) return 0;
    es_lock(&r->lock);
    int ok = r->count > 0;
    if (ok) { *x = r->items[r->head]; r->head = (r->head + 1) % r->cap; r->count--; }
    es_unlock(&r->lock);
    return ok;
}
static inline int es_pop_back(ESRing* r, int* x) {
    if (!__atomic_load_n(&r->count, __ATOMIC_RELAXED)) return 0;
    es_lock(&r->lock);
    int ok = r->count > 0;
    if (ok) { r->tail = (r->tail + r->cap - 1) % r->cap; *x = r->items[r->tail]; r->count--; }
    es_unlock(&r->lock);
    return ok;
}

/* least-progress-first: take the queued game with the fewest steps this segment (games in a ready queue are not being stepped) */
static inline int es_pop_min(ESRing* r, const ESAgent* ag, int* x) {
    if (!__atomic_load_n(&r->count, __ATOMIC_RELAXED)) return 0;
    es_lock(&r->lock);
    int ok = r->count > 0;
    if (ok) {
        int best = r->head, bt = r->tq[r->head];
        for (int i = 1; i < r->count; i++) { int pos = (r->head + i) % r->cap, t = r->tq[pos]; if (t < bt) { bt = t; best = pos; } }
        int tmp = r->items[best]; r->items[best] = r->items[r->head]; r->items[r->head] = tmp; r->tq[best] = r->tq[r->head]; r->tq[r->head] = bt;
        *x = r->items[r->head]; r->head = (r->head + 1) % r->cap; r->count--;
    }
    es_unlock(&r->lock);
    return ok;
}

typedef struct EnvSched EnvSched;
typedef struct { EnvSched* s; int id; } ESWorker;
struct EnvSched {
    int workers, agents, horizon, pin;
    ESAgent* agent;
    ESRing* ready_active;   // per worker: own games whose actions are back and that are in the active set
    ESRing* ready_parked;   // per worker: own games whose actions are back but not yet active this segment
    int* active_count;
    ESRing infer;           // global: games whose observation is ready for inference (timed)
    pthread_mutex_t infer_mu; pthread_cond_t infer_cv; int infer_waiters;  // slot threads can sleep until the first push into an empty ring
    volatile long done_count;
    double seg_t0; int trace; long seg_no; int lpf, lf; double spin_s;
    double *t_busy, *t_stage, *t_idle;  /* per worker, per segment (PUF_SCHED_TRACE): stepping, staging hook, no work found (scan + pause) */
    double *t_own, *t_bor, *t_lockw, *t_idle_tail; long *n_own, *n_bor; /* own vs borrowed step time, push lock spin, idle once 90% of games are done */
    volatile int running, stop;
    void (*step)(void*, int); void* ctx;
    void (*before_step)(void*, int, int); // optional hook (recorded-action replay): (ctx, agent, t)
    void (*prefetch)(void*, int); // optional (PUF_SCHED_PREFETCH_GAME): pull a game's state toward this core before it is stepped
    void (*stage)(void*, int, int); // optional (contiguous staging): copy the agent's observation to its inference ring position (ctx, agent, pos)
    int (*stage_size)(void*, int);              // optional (delta staging): build the agent's record in thread-local scratch, return its bytes
    void (*stage_put)(void*, int, long, int);   // (ctx, pos, byte offset, bytes): copy that record into the byte arena
    long a_cap, a_tail; long* a_off; int* a_len; // byte arena parallel to the inference ring: records of consecutive positions are contiguous
    pthread_t* threads; ESWorker* args;
    long *steps_own, *steps_borrow, *activations; double *busy, *idle; long *steps_own_w, *steps_borrow_w, *borrowed_from_w; double* busy_w;
    int* inrot; double* inrot_sum;  /* own games active and not yet done this segment; summed per step for the mean hot set */
    void (*push_hook)(void*, int, double);
    double lag_k, dur_est; long* n_crit; double* t_idle_bin; /* PUF_SCHED_TRACE: idle per tenth of the expected segment */ /* PUF_SCHED_LAG_K: deadline guard for the LIFO borrow, see es_pop_critical */
    int* cluster; int cluster_pref;  /* L2 cluster of each worker's core (P-cores private, E-cores 4 per cluster) */
    double *rt_ewma, *step_ewma; int* cap; double hot_k; int hot_cap_fixed; long* parked_back;
    double borrow_delay; double* idle_start; /* PUF_SCHED_BORROW_US: a worker idles this long before borrowing another core's game */
};

static __thread double es_tls_lockw; /* PUF_SCHED_TRACE: this thread's spin time to get a staging reservation */
/* Contiguous staging: reserve the ring position, copy the observation there outside the lock, then mark it ready. */
static inline void es_push_infer(EnvSched* s, int a, double now) {
    if (s->push_hook) { s->push_hook(s->ctx, a, now); return; } /* PUF_PINFER: per-game mailbox read by the persistent kernel */
    ESRing* r = &s->infer;
    if (s->stage_size) {
        int sz = s->stage_size(s->ctx, a);
        double lw0 = s->trace ? es_now() : 0;
        for (;;) { /* a popped record stays reserved until its forward has read it (es_infer_release) */
            es_lock(&r->lock);
            int occ = (r->tail - r->rh + r->cap) % r->cap;
            long afree = occ ? (s->a_off[r->rh] - s->a_tail + s->a_cap) % s->a_cap : s->a_cap;
            if (occ < r->cap - 1 && sz < afree) break;
            es_unlock(&r->lock); for (int i = 0; i < 16; i++) _mm_pause();
        }
        if (s->trace) es_tls_lockw += es_now() - lw0;
        int pos = r->tail; long off = s->a_tail; r->items[pos] = a; r->times[pos] = now; r->tail = (pos + 1) % r->cap; r->count++;
        s->a_off[pos] = off; s->a_len[pos] = sz; s->a_tail = (off + sz) % s->a_cap;
        es_unlock(&r->lock);
        s->stage_put(s->ctx, pos, off, sz);
        __atomic_store_n(&r->ready[pos], 1, __ATOMIC_RELEASE);
        return;
    }
    if (!s->stage) { es_push(r, a, now); return; }
    if (s->lf) { /* lock-free reservation: workers never take the ring lock; a row is reused only after es_release_lf */
        double lw0 = s->trace ? es_now() : 0;
        long seq = __atomic_fetch_add(&r->tail_seq, 1, __ATOMIC_ACQ_REL);
        while (seq - __atomic_load_n(&r->rh_seq, __ATOMIC_ACQUIRE) >= r->cap - 1) _mm_pause();
        if (s->trace) es_tls_lockw += es_now() - lw0;
        int pos = (int)(seq % r->cap);
        r->items[pos] = a; r->times[pos] = now;
        s->stage(s->ctx, a, pos);
        __atomic_store_n(&r->ready[pos], 1, __ATOMIC_RELEASE);
        return;
    }
    double lw0 = s->trace ? es_now() : 0;
    for (;;) { /* a popped staging row stays reserved until its forward has read it (es_infer_release) */
        es_lock(&r->lock);
        if ((r->tail - r->rh + r->cap) % r->cap < r->cap - 1) break;
        es_unlock(&r->lock); for (int i = 0; i < 16; i++) _mm_pause();
    }
    if (s->trace) es_tls_lockw += es_now() - lw0;
    int pos = r->tail; r->items[pos] = a; r->times[pos] = now; r->tail = (pos + 1) % r->cap; r->count++;
    es_unlock(&r->lock);
    s->stage(s->ctx, a, pos);
    __atomic_store_n(&r->ready[pos], 1, __ATOMIC_RELEASE);
}

static inline void es_step_agent(EnvSched* s, int w, int a, int borrowed) {
    s->idle_start[w] = 0;
    ESAgent* g = &s->agent[a];
    double t0 = es_now();
    if (s->trace && g->t_back > 0) g->w_ready += t0 - g->t_back;
    if (s->before_step) s->before_step(s->ctx, a, g->t);
    if (s->prefetch) { /* this worker's next own ready game warms up while this step runs; a stale peek only prefetches the wrong game */
        ESRing* q = &s->ready_active[w];
        if (__atomic_load_n(&q->count, __ATOMIC_RELAXED) > 0) { int nx = q->items[__atomic_load_n(&q->head, __ATOMIC_RELAXED) % q->cap]; if (nx >= 0 && nx < s->agents) s->prefetch(s->ctx, nx); }
    }
    s->step(s->ctx, a);
    if (s->spin_s > 0) { double te = es_now() + s->spin_s; while (es_now() < te) _mm_pause(); } /* PUF_SCHED_STEP_SPIN_US: prices step cost */
    double dt = es_now() - t0; s->busy[w] += dt; s->busy_w[w] += dt; s->step_ewma[w] = s->step_ewma[w] > 0 ? 0.98 * s->step_ewma[w] + 0.02 * dt : dt;
    if (borrowed) { s->steps_borrow[w]++; s->steps_borrow_w[w]++; s->borrowed_from_w[g->owner]++; } else { s->steps_own[w]++; s->steps_own_w[w]++; }
    if (s->trace) g->w_step += dt;
    if (s->trace) { s->t_busy[w] += dt; if (borrowed) { s->t_bor[w] += dt; s->n_bor[w]++; } else { s->t_own[w] += dt; s->n_own[w]++; } }
    int t = ++g->t;
    s->inrot_sum[w] += s->inrot[g->owner];
    if (t >= s->horizon) { g->t_done = es_now(); if (g->active) __atomic_fetch_sub(&s->inrot[g->owner], 1, __ATOMIC_RELAXED); __atomic_fetch_add(&s->done_count, 1, __ATOMIC_ACQ_REL); }
    else { double now = es_now(); g->sent = now; int was_empty = __atomic_load_n(&s->infer.count, __ATOMIC_RELAXED) == 0; es_push_infer(s, a, now); if (s->trace) { s->t_stage[w] += es_now() - now; s->t_lockw[w] += es_tls_lockw; es_tls_lockw = 0; }
           if (was_empty && __atomic_load_n(&s->infer_waiters, __ATOMIC_RELAXED)) { pthread_mutex_lock(&s->infer_mu); pthread_cond_broadcast(&s->infer_cv); pthread_mutex_unlock(&s->infer_mu); } }
}

static void* es_worker(void* arg) {
    ESWorker* me = (ESWorker*)arg; EnvSched* s = me->s; int w = me->id;
    if (s->pin) {
        int cpu = -1;
        int np = s->workers - 16; /* 17..23 workers: workers - 16 P-cores + all E-cores, leaving whole P-cores to slot threads */
        if (s->workers == 24 || (np >= 1 && np < 8)) cpu = w < np ? 2 * w : 16 + w - np; /* one per physical core: P 0,2,.., E 16..31 */
        else if (s->workers == 32) cpu = w;
        if (cpu >= 0) { cpu_set_t cs; CPU_ZERO(&cs); CPU_SET(cpu, &cs); sched_setaffinity(0, sizeof cs, &cs); }
    }
    for (;;) {
        if (__atomic_load_n(&s->stop, __ATOMIC_ACQUIRE)) return NULL;
        if (!__atomic_load_n(&s->running, __ATOMIC_ACQUIRE)) { for (int i = 0; i < 64; i++) _mm_pause(); continue; }
        double lt0 = s->trace ? es_now() : 0;
        int a;
        if (s->lpf ? es_pop_min(&s->ready_active[w], s->agent, &a) : es_pop_front(&s->ready_active[w], &a)) { es_step_agent(s, w, a, 0); continue; }
        if (__atomic_load_n(&s->inrot[w], __ATOMIC_RELAXED) < s->cap[w] && (s->lpf ? es_pop_min(&s->ready_parked[w], s->agent, &a) : es_pop_front(&s->ready_parked[w], &a))) { s->agent[a].active = 1; s->active_count[w]++; s->activations[w]++; __atomic_fetch_add(&s->inrot[w], 1, __ATOMIC_RELAXED); es_step_agent(s, w, a, 0); continue; }
        if (s->borrow_delay > 0) { /* stay idle up to borrow_delay before borrowing: a borrowed game is a cold game for this core */
            double now = es_now(); if (s->idle_start[w] == 0) s->idle_start[w] = now;
            if (now - s->idle_start[w] < s->borrow_delay) { for (int i = 0; i < 32; i++) _mm_pause(); s->idle[w] += es_now() - now; continue; }
        }
        if (s->lag_k > 0 && s->dur_est > 0 && s->rt_ewma[w] > 0) {
            /* LIFO borrowing (below) keeps steps warm but starves the front of each parked queue; a game whose remaining steps at
               lag_k round trips each no longer fit before the expected segment end is taken first, stalest queue front first */
            double rem = s->dur_est - (es_now() - s->seg_t0); int tmin = s->horizon - (int)(rem / (s->lag_k * s->rt_ewma[w]));
            if (tmin > 0) {
                int u_best = -1, t_best = tmin;
                for (int u = 0; u < s->workers; u++) { ESRing* r = &s->ready_parked[u];
                    if (__atomic_load_n(&r->count, __ATOMIC_RELAXED) && r->tq[r->head] < t_best) { t_best = r->tq[r->head]; u_best = u; } }
                if (u_best >= 0 && es_pop_front_below(&s->ready_parked[u_best], tmin, &a)) { s->n_crit[w]++; es_step_agent(s, w, a, u_best != w); continue; }
            }
        }
        /* borrow one tick of the busiest other worker's ready game; prefer a worker whose core shares my L2 (E-core clusters of 4) */
        int v = -1, most = 0;
        if (s->cluster_pref) for (int u = 0; u < s->workers; u++) {
            if (u == w || s->cluster[u] != s->cluster[w]) continue;
            int c = __atomic_load_n(&s->ready_parked[u].count, __ATOMIC_RELAXED) + __atomic_load_n(&s->ready_active[u].count, __ATOMIC_RELAXED);
            if (c > most) { most = c; v = u; }
        }
        if (v < 0) for (int u = 0; u < s->workers; u++) {
            if (u == w) continue;
            int c = __atomic_load_n(&s->ready_parked[u].count, __ATOMIC_RELAXED) + __atomic_load_n(&s->ready_active[u].count, __ATOMIC_RELAXED);
            if (c > most) { most = c; v = u; }
        }
        if (v >= 0 && (s->lpf ? (es_pop_min(&s->ready_parked[v], s->agent, &a) || es_pop_min(&s->ready_active[v], s->agent, &a))
                              : (es_pop_back(&s->ready_parked[v], &a) || es_pop_back(&s->ready_active[v], &a)))) { es_step_agent(s, w, a, 1); continue; }
        double t0 = es_now(); for (int i = 0; i < 32; i++) _mm_pause(); s->idle[w] += es_now() - t0;
        if (s->trace) { double di = es_now() - lt0; s->t_idle[w] += di; if (__atomic_load_n(&s->done_count, __ATOMIC_RELAXED) * 10 >= (long)s->agents * 9) s->t_idle_tail[w] += di;
            if (s->dur_est > 0) { int b = (int)(10 * (es_now() - s->seg_t0) / s->dur_est); b = b < 0 ? 0 : b > 9 ? 9 : b; s->t_idle_bin[10 * w + b] += di; } }
    }
}

static EnvSched* es_create(int workers, int agents, int horizon, void (*step)(void*, int), void* ctx, int pin) {
    EnvSched* s = (EnvSched*)calloc(1, sizeof(EnvSched));
    s->workers = workers; s->agents = agents; s->horizon = horizon; s->step = step; s->ctx = ctx; s->pin = pin;
    s->agent = (ESAgent*)calloc(agents, sizeof(ESAgent));
    { /* weighted ownership: P-core workers (0..7 when pinned 24) take PWEIGHT x the games of an E-core worker */
      double pw = getenv("PUF_SCHED_PWEIGHT") ? atof(getenv("PUF_SCHED_PWEIGHT")) : 1.0; double wt[256], sum = 0; int given[256];
      int npw = workers - 16; if (!(npw >= 1 && npw <= 8)) npw = 0;
      for (int w = 0; w < workers; w++) { wt[w] = (pin && npw && w < npw) ? pw : 1.0; sum += wt[w]; given[w] = 0; }
      for (int a = 0; a < agents; a++) { int best = 0; double br = 1e30; for (int w = 0; w < workers; w++) { double r = (given[w] + 1) / (wt[w] * agents / sum); if (r < br) { br = r; best = w; } } s->agent[a].owner = best; given[best]++; }
      if (pw != 1.0) fprintf(stderr, "SCHED ownership: P-core workers own %d games each, E-core workers %d\n", given[0], given[workers - 1]); }
    s->ready_active = (ESRing*)calloc(workers, sizeof(ESRing)); s->ready_parked = (ESRing*)calloc(workers, sizeof(ESRing));
    for (int w = 0; w < workers; w++) { es_ring_init(&s->ready_active[w], agents + 1, 0); es_ring_init(&s->ready_parked[w], agents + 1, 0); }
    es_ring_init(&s->infer, 2 * agents + 1, 1); /* staging slack: popped rows stay reserved until released */ pthread_mutex_init(&s->infer_mu, NULL); pthread_cond_init(&s->infer_cv, NULL); s->infer_waiters = 0;
    s->active_count = (int*)calloc(workers, sizeof(int));
    s->steps_own = (long*)calloc(workers, sizeof(long)); s->steps_borrow = (long*)calloc(workers, sizeof(long)); s->activations = (long*)calloc(workers, sizeof(long));
    s->busy = (double*)calloc(workers, sizeof(double)); s->idle = (double*)calloc(workers, sizeof(double));
    s->steps_own_w = (long*)calloc(workers, sizeof(long)); s->steps_borrow_w = (long*)calloc(workers, sizeof(long)); s->busy_w = (double*)calloc(workers, sizeof(double)); s->borrowed_from_w = (long*)calloc(workers, sizeof(long));
    s->inrot = (int*)calloc(workers, sizeof(int)); s->inrot_sum = (double*)calloc(workers, sizeof(double));
    s->cluster = (int*)calloc(workers, sizeof(int)); s->cluster_pref = getenv("PUF_SCHED_CLUSTER") ? atoi(getenv("PUF_SCHED_CLUSTER")) : 0;
    for (int w = 0; w < workers; w++) { int np_ = workers - 16; int cpu = (pin && (workers == 24 || (np_ >= 1 && np_ < 8))) ? (w < np_ ? 2 * w : 16 + w - np_) : w; s->cluster[w] = cpu < 16 ? cpu : 100 + (cpu - 16) / 4; } /* i9-14900K: P-cores private L2, E-cores 16-19, 20-23, 24-27, 28-31 share one each */
    s->rt_ewma = (double*)calloc(workers, sizeof(double)); s->step_ewma = (double*)calloc(workers, sizeof(double)); s->cap = (int*)calloc(workers, sizeof(int)); s->parked_back = (long*)calloc(workers, sizeof(long));
    s->hot_k = getenv("PUF_SCHED_HOT_K") ? atof(getenv("PUF_SCHED_HOT_K")) : 1.25;
    s->borrow_delay = getenv("PUF_SCHED_BORROW_US") ? atof(getenv("PUF_SCHED_BORROW_US")) * 1e-6 : 0.0; s->idle_start = (double*)calloc(workers, sizeof(double));
    s->hot_cap_fixed = getenv("PUF_SCHED_HOT_CAP") ? atoi(getenv("PUF_SCHED_HOT_CAP")) : 0;
    for (int w = 0; w < workers; w++) s->cap[w] = s->hot_cap_fixed ? s->hot_cap_fixed : 1 << 30; /* unknown until the first round trips are measured */
    s->done_count = agents; s->running = 0; s->stop = 0;
    s->lpf = getenv("PUF_SCHED_LPF") ? atoi(getenv("PUF_SCHED_LPF")) : 0;
    s->spin_s = getenv("PUF_SCHED_STEP_SPIN_US") ? atof(getenv("PUF_SCHED_STEP_SPIN_US")) * 1e-6 : 0;
    s->lf = getenv("PUF_SCHED_LF") ? atoi(getenv("PUF_SCHED_LF")) : 0;
    s->lag_k = getenv("PUF_SCHED_LAG_K") ? atof(getenv("PUF_SCHED_LAG_K")) : 0; s->dur_est = 0; s->n_crit = (long*)calloc(workers, sizeof(long));
    s->t_idle_bin = (double*)calloc(10 * workers, sizeof(double));
    s->t_busy = (double*)calloc(workers, sizeof(double)); s->t_stage = (double*)calloc(workers, sizeof(double)); s->t_idle = (double*)calloc(workers, sizeof(double));
    s->t_own = (double*)calloc(workers, sizeof(double)); s->t_bor = (double*)calloc(workers, sizeof(double)); s->t_lockw = (double*)calloc(workers, sizeof(double));
    s->t_idle_tail = (double*)calloc(workers, sizeof(double)); s->n_own = (long*)calloc(workers, sizeof(long)); s->n_bor = (long*)calloc(workers, sizeof(long));
    s->threads = (pthread_t*)calloc(workers, sizeof(pthread_t)); s->args = (ESWorker*)calloc(workers, sizeof(ESWorker));
    for (int w = 0; w < workers; w++) { s->args[w].s = s; s->args[w].id = w; pthread_create(&s->threads[w], NULL, es_worker, &s->args[w]); }
    return s;
}

/* Segment start: every game's observation (from its last step) needs a forward at t=0; nothing is active yet. */
static void es_segment_start(EnvSched* s) {
    assert(__atomic_load_n(&s->done_count, __ATOMIC_ACQUIRE) == s->agents);
    for (int w = 0; w < s->workers; w++) { assert(s->ready_active[w].count == 0 && s->ready_parked[w].count == 0); s->active_count[w] = 0; s->inrot[w] = 0; }
    assert(s->infer.count == 0);
    __atomic_store_n(&s->done_count, 0, __ATOMIC_RELEASE);
    double now = es_now();
    s->seg_t0 = now; s->trace = getenv("PUF_SCHED_TRACE") != NULL;
    for (int a = 0; a < s->agents; a++) { ESAgent* g = &s->agent[a]; g->t = 0; g->active = 0; g->sent = now; g->t_back = 0; g->w_ring = g->w_fwd = g->w_ready = g->w_step = 0; es_push_infer(s, a, now); }
    __atomic_store_n(&s->running, 1, __ATOMIC_RELEASE);
}
static int es_segment_done(EnvSched* s) { return __atomic_load_n(&s->done_count, __ATOMIC_ACQUIRE) == s->agents; }
static int es_cmp_d(const void* x, const void* y) { double a = *(const double*)x, b = *(const double*)y; return (a > b) - (a < b); }
static void es_segment_finish(EnvSched* s) {
    while (!es_segment_done(s)) { struct timespec ts = {0, 50000}; nanosleep(&ts, NULL); }
    { double d = es_now() - s->seg_t0; s->dur_est = s->dur_est > 0 ? 0.8 * s->dur_est + 0.2 * d : d; }
    __atomic_store_n(&s->running, 0, __ATOMIC_RELEASE);
    if (!s->trace) return;
    double end = es_now(), dur = end - s->seg_t0, r = 0, f = 0, q = 0, st = 0, tail = 0; int A = s->agents;
    double* fin = (double*)malloc(A * sizeof(double));
    for (int a = 0; a < A; a++) { ESAgent* g = &s->agent[a]; r += g->w_ring; f += g->w_fwd; q += g->w_ready; st += g->w_step; tail += end - g->t_done; fin[a] = g->t_done - s->seg_t0; }
    qsort(fin, A, sizeof(double), es_cmp_d);
    double wb = 0, ws = 0, wi = 0, wbP = 0, wiP = 0, wbE = 0, wiE = 0; int nP = 0, nE = 0;
    for (int w = 0; w < s->workers; w++) { wb += s->t_busy[w]; ws += s->t_stage[w]; wi += s->t_idle[w];
        if (s->pin && s->workers == 24 && w < 8) { wbP += s->t_busy[w]; wiP += s->t_idle[w]; nP++; } else { wbE += s->t_busy[w]; wiE += s->t_idle[w]; nE++; }
        s->t_busy[w] = s->t_stage[w] = s->t_idle[w] = 0; }
    { double to[2] = {0, 0}, tb[2] = {0, 0}, lw = 0, it = 0; long no[2] = {0, 0}, nb[2] = {0, 0}, ncr = 0;
      for (int w = 0; w < s->workers; w++) { ncr += s->n_crit[w]; s->n_crit[w] = 0; }
      { char ln[256]; int o = snprintf(ln, sizeof ln, "SCHED_IDLEBINS seg=%ld per_worker_ms", s->seg_no);
        for (int b = 0; b < 10; b++) { double v = 0; for (int w = 0; w < s->workers; w++) { v += s->t_idle_bin[10 * w + b]; s->t_idle_bin[10 * w + b] = 0; }
            o += snprintf(ln + o, sizeof ln - o, " %.1f", v / s->workers * 1e3); }
        fprintf(stderr, "%s\n", ln); }
      for (int w = 0; w < s->workers; w++) { int k = (s->pin && s->workers == 24 && w < 8) ? 0 : 1;
          to[k] += s->t_own[w]; tb[k] += s->t_bor[w]; no[k] += s->n_own[w]; nb[k] += s->n_bor[w]; lw += s->t_lockw[w]; it += s->t_idle_tail[w];
          s->t_own[w] = s->t_bor[w] = s->t_lockw[w] = s->t_idle_tail[w] = 0; s->n_own[w] = s->n_bor[w] = 0; }
      fprintf(stderr, "SCHED_STEPCOST seg=%ld P own %.1f us (%ld) borrowed %.1f us (%ld) | E own %.1f us (%ld) borrowed %.1f us (%ld) | per_worker_ms lockwait=%.1f idle_tail=%.1f crit=%ld\n",
          s->seg_no, no[0] ? 1e6 * to[0] / no[0] : 0.0, no[0], nb[0] ? 1e6 * tb[0] / nb[0] : 0.0, nb[0], no[1] ? 1e6 * to[1] / no[1] : 0.0, no[1], nb[1] ? 1e6 * tb[1] / nb[1] : 0.0, nb[1],
          lw / s->workers * 1e3, it / s->workers * 1e3, ncr); }
    fprintf(stderr, "SCHED_WORKERS seg=%ld dur_ms=%.1f per_worker_ms: step=%.1f stage=%.1f idle=%.1f other=%.1f | P step=%.1f idle=%.1f | E step=%.1f idle=%.1f\n",
        s->seg_no, dur * 1e3, wb / s->workers * 1e3, ws / s->workers * 1e3, wi / s->workers * 1e3, (dur - (wb + ws + wi) / s->workers) * 1e3,
        nP ? wbP / nP * 1e3 : 0.0, nP ? wiP / nP * 1e3 : 0.0, nE ? wbE / nE * 1e3 : 0.0, nE ? wiE / nE * 1e3 : 0.0);
    double per = 1e3 / A; /* ms per game per segment */
    fprintf(stderr, "SCHED_GAME seg=%ld dur_ms=%.1f per_game_ms: ring=%.1f fwd=%.1f ready=%.1f step=%.1f tail_idle=%.1f | finish_ms first=%.1f p10=%.1f median=%.1f p90=%.1f last=%.1f\n",
        s->seg_no++, dur * 1e3, r * per, f * per, q * per, st * per, tail * per, fin[0] * 1e3, fin[A / 10] * 1e3, fin[A / 2] * 1e3, fin[A * 9 / 10] * 1e3, fin[A - 1] * 1e3);
    free(fin);
}

/* Slot thread: sleep until something is pushed into the empty inference ring, or until timeout_ns elapses. */
static void es_infer_wait(EnvSched* s, long timeout_ns) {
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_nsec += timeout_ns; while (ts.tv_nsec >= 1000000000L) { ts.tv_nsec -= 1000000000L; ts.tv_sec++; }
    pthread_mutex_lock(&s->infer_mu); __atomic_fetch_add(&s->infer_waiters, 1, __ATOMIC_RELAXED);
    if (__atomic_load_n(&s->infer.count, __ATOMIC_RELAXED) == 0) pthread_cond_timedwait(&s->infer_cv, &s->infer_mu, &ts);
    __atomic_fetch_sub(&s->infer_waiters, 1, __ATOMIC_RELAXED); pthread_mutex_unlock(&s->infer_mu);
}
/* Age of the oldest pending observation in seconds (negative if the ring is empty). */
static double es_infer_oldest_age(EnvSched* s) { ESRing* r = &s->infer; if (!__atomic_load_n(&r->count, __ATOMIC_RELAXED)) return -1; return es_now() - r->times[r->head]; }
/* Inference side: take up to max ready observations; when fewer than max are ready, take them all once the oldest has waited window_s. */
static int es_infer_pop(EnvSched* s, int* ids, int max, double window_s) {
    ESRing* r = &s->infer;
    int c = __atomic_load_n(&r->count, __ATOMIC_RELAXED);
    if (!c) return 0;
    if (c < max && es_now() - r->times[r->head] < window_s) return 0;
    es_lock(&r->lock);
    int n = r->count < max ? r->count : max;
    if (n < max && es_now() - r->times[r->head] < window_s) n = 0;
    for (int i = 0; i < n; i++) { ids[i] = r->items[r->head]; r->head = (r->head + 1) % r->cap; }
    r->count -= n;
    es_unlock(&r->lock);
    return n;
}
/* Contiguous staging: as es_infer_pop, but only the run of staged (ready) positions from the head; *first_pos = its ring position. */
static int es_infer_pop_staged(EnvSched* s, int* ids, int max, double window_s, int* first_pos) {
    ESRing* r = &s->infer;
    int c = __atomic_load_n(&r->count, __ATOMIC_RELAXED);
    if (!c) return 0;
    if (c < max && es_now() - r->times[r->head] < window_s) return 0;
    es_lock(&r->lock);
    int n = r->count < max ? r->count : max;
    if (n < max && es_now() - r->times[r->head] < window_s) n = 0;
    int k = 0;
    while (k < n && __atomic_load_n(&r->ready[(r->head + k) % r->cap], __ATOMIC_ACQUIRE)) k++;
    n = k; int h = r->head; *first_pos = h;
    r->head = (h + n) % r->cap; r->count -= n;
    es_unlock(&r->lock);
    /* outside the lock: positions [h, h + n) cannot be reused before these games return from this forward */
    double tp = s->trace ? es_now() : 0;
    for (int i = 0; i < n; i++) { int pos = (h + i) % r->cap; ids[i] = r->items[pos]; r->ready[pos] = 0;
        if (s->trace) { ESAgent* g = &s->agent[ids[i]]; g->t_pop = tp; g->w_ring += tp - g->sent; } }
    return n;
}
/* Lock-free staging (PUF_SCHED_LF): take the run of ready rows at the head; only slot threads take the ring lock. */
static int es_pop_lf_seq(EnvSched* s, int* ids, int max, double window_s, int* first_pos, long* first_seq) {
    ESRing* r = &s->infer;
    long h = __atomic_load_n(&r->head_seq, __ATOMIC_ACQUIRE); int cap = r->cap, hp = (int)(h % cap);
    if (!__atomic_load_n(&r->ready[hp], __ATOMIC_ACQUIRE)) return 0;
    int k = 0; while (k < max && __atomic_load_n(&r->ready[(h + k) % cap], __ATOMIC_ACQUIRE)) k++;
    if (k < max && es_now() - r->times[hp] < window_s) return 0;
    es_lock(&r->lock);
    h = r->head_seq; hp = (int)(h % cap);
    k = 0; while (k < max && __atomic_load_n(&r->ready[(h + k) % cap], __ATOMIC_ACQUIRE)) k++;
    if (!k || (k < max && es_now() - r->times[hp] < window_s)) { es_unlock(&r->lock); return 0; }
    __atomic_store_n(&r->head_seq, h + k, __ATOMIC_RELEASE); *first_pos = hp; *first_seq = h;
    es_unlock(&r->lock);
    double tp = s->trace ? es_now() : 0;
    for (int i = 0; i < k; i++) { int pos = (int)((h + i) % cap); ids[i] = r->items[pos]; r->ready[pos] = 0;
        if (s->trace) { ESAgent* g = &s->agent[ids[i]]; g->t_pop = tp; g->w_ring += tp - g->sent; } }
    return k;
}
static int es_pop_lf(EnvSched* s, int* ids, int max, double window_s, int* first_pos) { long q; return es_pop_lf_seq(s, ids, max, window_s, first_pos, &q); }
static void es_release_lf(EnvSched* s, int first, int n) {
    ESRing* r = &s->infer;
    es_lock(&r->lock);
    for (int i = 0; i < n; i++) r->rel[(first + i) % r->cap] = 1;
    long rh = r->rh_seq, hd = r->head_seq;
    while (rh < hd && r->rel[rh % r->cap]) { r->rel[rh % r->cap] = 0; rh++; }
    __atomic_store_n(&r->rh_seq, rh, __ATOMIC_RELEASE);
    es_unlock(&r->lock);
}
/* Staging: the forward that read ring positions [first, first + n) has completed; their rows / records may be reused. */
static void es_infer_release(EnvSched* s, int first, int n) {
    ESRing* r = &s->infer;
    es_lock(&r->lock);
    for (int i = 0; i < n; i++) r->rel[(first + i) % r->cap] = 1;
    while (r->rh != r->head && r->rel[r->rh]) { r->rel[r->rh] = 0; r->rh = (r->rh + 1) % r->cap; }
    es_unlock(&r->lock);
}
/* Pop whatever is in the inference ring now (up to max), ignoring the window; *first_time = push time of the first popped item. */
static int es_infer_pop_any(EnvSched* s, int* ids, int max, double* first_time) {
    ESRing* r = &s->infer;
    if (!__atomic_load_n(&r->count, __ATOMIC_RELAXED) || max <= 0) return 0;
    es_lock(&r->lock);
    int n = r->count < max ? r->count : max;
    if (n > 0) *first_time = r->times[r->head];
    for (int i = 0; i < n; i++) { ids[i] = r->items[r->head]; r->head = (r->head + 1) % r->cap; }
    r->count -= n;
    es_unlock(&r->lock);
    return n;
}
/* Actions for these games are back in the host action array: hand them to their owners. */
static void es_actions_back(EnvSched* s, const int* ids, int n) {
    double now = es_now();
    for (int i = 0; i < n; i++) {
        int a = ids[i]; ESAgent* g = &s->agent[a]; int w = g->owner;
        if (s->trace) { g->w_fwd += now - g->t_pop; g->t_back = now; }
        if (g->sent > 0 && g->t > 0) { double rt = now - g->sent; s->rt_ewma[w] = s->rt_ewma[w] > 0 ? 0.95 * s->rt_ewma[w] + 0.05 * rt : rt; } /* t==0 returns are the segment-start burst, not a steady round trip */
        if (!s->hot_cap_fixed && s->step_ewma[w] > 0 && s->rt_ewma[w] > 0) { int c = (int)(s->hot_k * s->rt_ewma[w] / s->step_ewma[w]) + 1; s->cap[w] = c < 2 ? 2 : c; }
        if (g->active && __atomic_load_n(&s->inrot[w], __ATOMIC_RELAXED) > s->cap[w]) { g->active = 0; __atomic_fetch_sub(&s->inrot[w], 1, __ATOMIC_RELAXED); s->parked_back[w]++; }
        es_push_t(g->active ? &s->ready_active[w] : &s->ready_parked[w], a, g->t, now);
    }
}
static void es_destroy(EnvSched* s) {
    __atomic_store_n(&s->stop, 1, __ATOMIC_RELEASE);
    for (int w = 0; w < s->workers; w++) pthread_join(s->threads[w], NULL);
}
static void es_print_stats(EnvSched* s, FILE* f, const char* tag) {
    long own = 0, bor = 0, act = 0, pb = 0; double busy = 0, idle = 0, bmin = 1e30, bmax = 0, rot = 0, rt = 0, se = 0; long capsum = 0;
    for (int w = 0; w < s->workers; w++) { own += s->steps_own[w]; bor += s->steps_borrow[w]; act += s->activations[w]; busy += s->busy[w]; idle += s->idle[w]; rot += s->inrot_sum[w]; pb += s->parked_back[w]; s->parked_back[w] = 0; rt += s->rt_ewma[w]; se += s->step_ewma[w]; capsum += s->cap[w] > 100000 ? 0 : s->cap[w]; if (s->busy[w] < bmin) bmin = s->busy[w]; if (s->busy[w] > bmax) bmax = s->busy[w]; s->steps_own[w] = s->steps_borrow[w] = s->activations[w] = 0; s->busy[w] = s->idle[w] = 0; s->inrot_sum[w] = 0; }
    { char line[512]; int o = snprintf(line, sizeof line, "SCHED_PCORES %s", tag); for (int w = 0; w < s->workers && w < 8; w++) { long n = s->steps_own_w[w] + s->steps_borrow_w[w]; o += snprintf(line + o, sizeof line - o, " w%d=%.1f", w, n ? 1e6 * s->busy_w[w] / n : 0.0); } fprintf(f, "%s\n", line); }
    { double pb_=0,pe_=0; long pn=0,en=0,pbor=0,ebor=0,pfrom=0,efrom=0; for (int w = 0; w < s->workers; w++) { long n = s->steps_own_w[w] + s->steps_borrow_w[w]; int isP = s->pin && s->workers == 24 && w < 8; if (isP) { pb_ += s->busy_w[w]; pn += n; pbor += s->steps_borrow_w[w]; pfrom += s->borrowed_from_w[w]; } else { pe_ += s->busy_w[w]; en += n; ebor += s->steps_borrow_w[w]; efrom += s->borrowed_from_w[w]; } s->steps_own_w[w] = s->steps_borrow_w[w] = 0; s->busy_w[w] = 0; s->borrowed_from_w[w] = 0; }
      fprintf(f, "SCHED_CORES %s P_us_per_step=%.1f E_us_per_step=%.1f P_steps=%ld E_steps=%ld P_borrows=%ld E_borrows=%ld taken_from_P=%ld taken_from_E=%ld\n", tag, pn ? 1e6 * pb_ / pn : 0.0, en ? 1e6 * pe_ / en : 0.0, pn, en, pbor, ebor, pfrom, efrom); }
    fprintf(f, "SCHED_STATS %s steps_own=%ld steps_borrow=%ld borrow_pct=%.1f activations=%ld parked_back=%ld cap_mean=%.1f rt_us=%.0f step_us=%.1f hot_set_mean=%.1f us_per_step=%.1f busy_mean=%.3f busy_min=%.3f busy_max=%.3f idle_mean=%.3f\n",
        tag, own, bor, 100.0 * bor / (double)(own + bor ? own + bor : 1), act, pb, capsum / (double)s->workers, 1e6 * rt / s->workers, 1e6 * se / s->workers, rot / (double)(own + bor ? own + bor : 1), 1e6 * busy / (double)(own + bor ? own + bor : 1), busy / s->workers, bmin, bmax, idle / s->workers);
}
