// CUDA
#include <cuda.h>
#include <cuda_runtime.h>
#include <cuda_bf16.h>
#include <cuda_profiler_api.h>
#include <cublas_v2.h>
#include <curand.h>
#include <curand_kernel.h>
#include <nccl.h>
#include <nvml.h>
#include <nvtx3/nvToolsExt.h>

// C standard
#include <cassert>
#include <cmath>
#include <cstdint>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// POSIX / threading
#include <dirent.h>
#include <fcntl.h>
#include <omp.h>
#include <pthread.h>
#ifdef PUF_ENV_POOL
#include "env_pool.h"
#include "env_sched.h"
#endif
#include <signal.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// Project
#include "ini.h"

#ifdef PRECISION_FLOAT
typedef float precision_t;
constexpr bool USE_BF16 = false;
constexpr cudaDataType_t CUBLAS_PRECISION = CUDA_R_32F;
constexpr cublasComputeType_t CUBLAS_COMPUTE = CUBLAS_COMPUTE_32F;
#define NCCL_PRECISION ncclFloat
#define to_float(x) (x)
#define from_float(x) (x)
#else
typedef __nv_bfloat16 precision_t;
constexpr bool USE_BF16 = true;
constexpr cudaDataType_t CUBLAS_PRECISION = CUDA_R_16BF;
constexpr cublasComputeType_t CUBLAS_COMPUTE = CUBLAS_COMPUTE_32F;
#define NCCL_PRECISION ncclBfloat16
#define to_float(x) __bfloat162float(x)
#define from_float(x) __float2bfloat16(x)
#endif

#define PUF_MAX_DIMS 8
#define BLOCK_SIZE 256
int grid_size(int N) {
    return (N + BLOCK_SIZE - 1) / BLOCK_SIZE;
}

// Compile vs a single env: -DENV_HEADER=ocean/<env>/<env>.h or .cu (--cu)
#include ENV_HEADER

typedef struct {
    float* data;
    int64_t shape[PUF_MAX_DIMS];
} Float;

typedef struct {
    unsigned char* data;
    int64_t shape[PUF_MAX_DIMS];
} Byte;

typedef struct {
    long* data;
    int64_t shape[PUF_MAX_DIMS];
} Long;

typedef struct {
    int* data;
    int64_t shape[PUF_MAX_DIMS];
} Int;

typedef struct {
    precision_t* data;
    int64_t shape[PUF_MAX_DIMS];
} Prec;

__host__ __device__ int ndim(int64_t* shape) {
    int n = 0;
    while (n < PUF_MAX_DIMS && shape[n] != 0) {
        n++;
    }
    return n;
}

__host__ __device__ int64_t numel(int64_t* shape) {
    int64_t n = 1;
    for (int i = 0; i < PUF_MAX_DIMS && shape[i] != 0; i++) {
        n *= shape[i];
    }
    return n;
}

int64_t batch_size(int64_t* shape) {
    int n = ndim(shape);
    int64_t b = 1;
    for (int i = 0; i < n - 2; i++) {
        b *= shape[i];
    }
    return b;
}

void squeeze_shape(int64_t* shape, int dim) {
    int n = ndim(shape);
    shape[dim] *= shape[dim + 1];
    for (int i = dim + 1; i < n - 1; i++) {
        shape[i] = shape[i + 1];
    }
    shape[n - 1] = 0;
}

Prec* puf_squeeze(Prec* t, int dim) {
    squeeze_shape(t->shape, dim);
    return t;
}

Float* puf_squeeze(Float* t, int dim) {
    squeeze_shape(t->shape, dim);
    return t;
}

Prec* puf_unsqueeze(Prec* t, int dim, int64_t d0, int64_t d1) {
    int n = ndim(t->shape);
    assert(n + 1 <= PUF_MAX_DIMS);
    assert(t->shape[dim] == d0 * d1);
    for (int i = n; i > dim; i--) {
        t->shape[i] = t->shape[i - 1];
    }
    t->shape[dim] = d0;
    t->shape[dim + 1] = d1;
    return t;
}

void puf_copy(Prec* dst, Prec* src, cudaStream_t stream) {
    assert(numel(dst->shape) == numel(src->shape) && "puf_copy: size mismatch");
    cudaMemcpyAsync(dst->data, src->data,
        numel(dst->shape) * sizeof(precision_t),
        cudaMemcpyDeviceToDevice, stream);
}

__global__ void cast(precision_t* dst,
        float* src, int n) {
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < n; idx += gridDim.x * blockDim.x) {
        dst[idx] = from_float(src[idx]);
    }
}

#ifdef PRECISION_FLOAT
// GPU envs fix obs as bf16; float train needs an explicit widen.
__global__ void cast(precision_t* dst,
        __nv_bfloat16* src, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = __bfloat162float(src[idx]);
    }
}
#else
// Identity overload so obs→rollout cast arm typechecks when obs_t is bf16.
__global__ void cast(precision_t* dst,
        precision_t* src, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = src[idx];
    }
}

__global__ void cast(float* dst,
        precision_t* src, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = to_float(src[idx]);
    }
}
#endif

__global__ void cast(precision_t* dst,
        unsigned char* src, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = from_float((float)src[idx]);
    }
}

__global__ void cast(unsigned char* dst,
        precision_t* src, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = to_float(src[idx]);
    }
}

// Fused rew+term cast
__global__ void cast_rew_term(
        precision_t* __restrict__ rew_dst, const float* __restrict__ rew_src,
        precision_t* __restrict__ term_dst, const float* __restrict__ term_src,
        int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        rew_dst[idx] = from_float(rew_src[idx]);
        term_dst[idx] = from_float(term_src[idx]);
    }
}

// Allocates large buffers (params/acts/grads) in contiguous memory.
struct AllocEntry {
    void** data_ptr;
    long* shape;
    int elem_size;
};

struct Allocator {
    AllocEntry* regs;
    int num_regs;
    void* mem;
    long total_elems;
    long total_bytes;
};

void _alloc_register(Allocator* alloc,
        void** data_ptr, long* shape, int elem_size) {
    alloc->regs = (AllocEntry*)realloc(alloc->regs,
        (alloc->num_regs + 1) * sizeof(AllocEntry));
    alloc->regs[alloc->num_regs++] = {data_ptr, shape, elem_size};
    long n = numel(shape);
    alloc->total_elems += n;
    alloc->total_bytes = (alloc->total_bytes + 15) & ~15;
    alloc->total_bytes += n * elem_size;
}
void alloc_register(Allocator* a, Prec* t) {
    _alloc_register(a, (void**)&t->data, t->shape, sizeof(precision_t));
}
void alloc_register(Allocator* a, Float* t) {
    _alloc_register(a, (void**)&t->data, t->shape, sizeof(float));
}
void alloc_register(Allocator* a, Long* t) {
    _alloc_register(a, (void**)&t->data, t->shape, sizeof(long));
}
void alloc_register(Allocator* a, Int* t) {
    _alloc_register(a, (void**)&t->data, t->shape, sizeof(int));
}

void alloc_create(Allocator* alloc) {
    assert(cudaMalloc(&alloc->mem, alloc->total_bytes) == cudaSuccess
        && "alloc_create: cudaMalloc failed");
    cudaMemset(alloc->mem, 0, alloc->total_bytes);
    long offset = 0;
    for (int i = 0; i < alloc->num_regs; i++) {
        offset = (offset + 15) & ~15;
        *alloc->regs[i].data_ptr = (char*)alloc->mem + offset;
        offset += numel(alloc->regs[i].shape) * alloc->regs[i].elem_size;
    }
}

// Deterministic block tree-reduce. smem layout: smem[c * nthreads + tid].
// Caller fills smem; tid 0 writes nchan results to out[0..nchan).
#ifndef PUF_BLOCK_REDUCE_SUM
#define PUF_BLOCK_REDUCE_SUM
__device__ __forceinline__ void block_reduce_sum(
        float* smem, float* out, int tid, int nthreads, int nchan) {
    __syncthreads();
    for (int s = nthreads / 2; s > 0; s >>= 1) {
        if (tid < s) {
            for (int c = 0; c < nchan; c++) {
                smem[c * nthreads + tid] += smem[c * nthreads + tid + s];
            }
        }
        __syncthreads();
    }
    if (tid == 0) {
        for (int c = 0; c < nchan; c++) {
            out[c] = smem[c * nthreads];
        }
    }
}
#endif

// Algo + sweeps only depend on basic tensor types and utilities
#include "algo.cu"
#include "protein.cu"

typedef struct {
    int horizon;
    int total_agents;
    int num_buffers;
    int hidden_size;
    int num_layers;
    float lr;
    float min_lr_ratio;
    bool anneal_lr;
    float momentum;
    int minibatch_size;
    float replay_ratio;
    long total_timesteps;
    float max_grad_norm;
    float clip_coef;
    float vf_clip_coef;
    float vf_coef;
    float ent_coef;
    float min_ent_coef_ratio;
    bool anneal_ent_coef;
    float gamma;
    float gae_lambda;
    bool vtrace;
    float vtrace_rho_clip;
    float vtrace_c_clip;
    bool async;
    bool reset_every_horizon;
    bool cudagraphs;
    bool profile;
    int rank;
    int world_size;
    int gpu_id;
    int num_threads;
    int seed;
} Hypers;

// Rank / device context for one process in a multi-GPU train job.
typedef struct {
    int rank;
    int world_size;
    int gpu_id;
    int artifact_owner;
    ncclUniqueId* nccl_id;
} TrainContext;

typedef struct ObsTensor {
    obs_t* data;
    int64_t shape[8];
} ObsTensor;

// Each rollout buffer manages a constant subset of environments
// Simulation + inference overlap across buffers
// Note: experimental async path adds an extra slot dimension.
struct RolloutBuf {
    Prec observations;  // (horizon, agents, input_size)
    Prec initial_states;
    Float actions;      // (horizon, agents, num_atns) float32: large discrete IDs
    Prec values;        // (horizon, agents)
    Prec logprobs;      // ...
    Prec rewards;
    Prec terminals;
    Prec action_mask;   // (horizon, agents, mask_size)
};

// Buffers are initialized as raw structs with only shape information.
// alloc_register stores the shape and data pointer.
// Memory is only allocated after all buffers are registered.
void register_rollout_buffers(RolloutBuf* bufs, Allocator* alloc,
        int T, int B, int input_size, int num_atns, int mask_size) {
    memset(bufs, 0, sizeof(*bufs));
#ifdef PUF_BYTE_OBS
    static_assert(sizeof(obs_t)==1 && sizeof(precision_t)==2,"byte observations require BF16 storage containers");
    assert(input_size%2==0);
    // Packed byte pairs: this field is bitwise storage, not BF16 numeric data.
    bufs->observations = {.shape = {T,B,input_size/2}};
#else
    bufs->observations = {.shape = {T, B, input_size}};
#endif
    bufs->actions      = {.shape = {T, B, num_atns}};
    bufs->values       = {.shape = {T, B}};
    bufs->logprobs     = {.shape = {T, B}};
    bufs->rewards      = {.shape = {T, B}};
    bufs->terminals    = {.shape = {T, B}};
    bufs->action_mask  = {.shape = {T, B, mask_size}};
    Prec* prec_fields[] = {
        &bufs->observations, &bufs->values, &bufs->logprobs,
        &bufs->rewards, &bufs->terminals, &bufs->action_mask,
    };
    for (int i = 0; i < (int)(sizeof(prec_fields) / sizeof(prec_fields[0])); i++) {
        alloc_register(alloc, prec_fields[i]);
    }
    alloc_register(alloc, &bufs->actions);
}

// Rank-2 or rank-3 time-major tensor. F==0 means rank-2 (zero-terminated shape);
// stride still multiplies by max(F, 1).
Prec puf_time_view(Prec p, int start_t, int T) {
    long B = p.shape[1];
    long F = p.shape[2];
    long stride_f = F > 1 ? F : 1;
    return {
        .data = p.data + (long)start_t * B * stride_f,
        .shape = {T, B, F},
    };
}

Float puf_time_view(Float p, int start_t, int T) {
    long B = p.shape[1];
    long F = p.shape[2];
    long stride_f = F > 1 ? F : 1;
    return {
        .data = p.data + (long)start_t * B * stride_f,
        .shape = {T, B, F},
    };
}

RolloutBuf rollout_time_view(RolloutBuf* base, int start_t, int T) {
    RolloutBuf view = *base;
    view.observations = puf_time_view(base->observations, start_t, T);
    view.actions      = puf_time_view(base->actions,      start_t, T);
    view.values       = puf_time_view(base->values,       start_t, T);
    view.logprobs     = puf_time_view(base->logprobs,     start_t, T);
    view.rewards      = puf_time_view(base->rewards,      start_t, T);
    view.terminals    = puf_time_view(base->terminals,    start_t, T);
    view.action_mask  = puf_time_view(base->action_mask,  start_t, T);
    return view;
}

// Env batch. Device IO is always PuffeRL.env (EnvBuf).
// CPU: host pins + workers. GPU: single-buffer device envs (no host pins).
#include "env_pages.h"

struct VecEnv {
    size_t env_mapping_bytes;
    Env* envs;  // CPU: host array. GPU: device base (batch).
    int size;
    int total_agents;
    int buffers;
    int agents_per_buf;
    int mask_size;
    int num_policies;
    int* policy_layout;
    // CPU pins / workers (unused on GPU)
    double* perf_completed;
    int cohort_size, cohort_steps, cohort_ticket, cohort_arrived;
    int cohort_ini_buffers, cohort_ini_steps;
    int cohort_active, *group_active;
    bool collector_sleep;
    bool finish_sleep;
    pthread_mutex_t cohort_mutex;
    pthread_cond_t cohort_cond;
    int* env_starts;
    int* env_counts;
    obs_t* observations;
    float* actions;
    float* rewards;
    float* terminals;
    unsigned char* action_mask;
    int* worker_state;
#ifdef PUF_ENV_POOL
    EnvPool* env_pool;
#endif
    // cache-affine scheduler path (PUF_SCHED=1): per-game ownership + windowed inference slots
    EnvSched* sched; int sched_on, sched_slots, sched_write_slot; long sched_segments; double sched_window;
    obs_t* stg_obs; unsigned char* stg_mask; /* PUF_SCHED_ZERO_COPY=3: one row per inference ring position */
    /* PUF_SCHED_ZERO_COPY=4 (delta): host shadow of what the device holds, pinned record arena, device rows, per-slot record buffers */
    unsigned char *dl_prev, *dl_arena, *dl_rows; long dl_arena_cap, dl_stride; int dl_obsp, dl_row, dl_nblk, dl_maxrec, dl_verify;
    unsigned char* dl_arena_dev; unsigned char** dl_dbuf; int **dl_doff, **dl_hoff; unsigned long long dl_bytes, dl_nrows; unsigned long long* dl_dbad; obs_t** dl_vobs; unsigned char** dl_vmask;
    pthread_t* sched_threads; obs_t** st_obs; float **st_rew, **st_term, **st_act; unsigned char** st_mask; int **st_idx, **st_tt, **d_idx, **d_tt;
    long *sched_forwards, *sched_rows; double* sched_fwd_sum; const unsigned char* replay[4]; size_t replay_size; long replay_skip;
    int sched_zero_copy; obs_t* dh_obs; float *dh_rew, *dh_term; unsigned char* dh_mask;  /* device pointers to the mapped host arrays */
    int shutdown;
    pthread_t* threads;
    float* accum;
    int num_workers;
    // GPU log reduce scratch (unused on CPU)
    float* log_scratch;
};

struct EnvBuf {
    ObsTensor obs;    // (total_agents, obs_size)
    Float actions;    // (total_agents, num_atns)
    Float rewards;    // (total_agents,)
    Float terminals;  // (total_agents,)
    Byte action_mask; // (total_agents, mask_size); always allocated
};

// Owned runnable policy instance. policies[0] is trainable; policies[i>0] are
// frozen opponents (selfplay/match). Frozen policies are rollout-only (no train
// acts/grads/muon) and may use a different arch via hist_policy_hidden_size /
// hist_policy_num_layers. Primary registers rollout acts into PuffeRL.activ_alloc
// (shared with train); frozen policies use their own activ_alloc.
typedef struct {
    bool frozen;
    Arch arch;
    Weights weights;
    Allocator params_alloc;
    Allocator activ_alloc;
    Prec param;
    Float master_weights;
    Prec* buffer_states;    // [num_buffers]
    Activations* buf_acts;  // [num_buffers]
} Policy;

// PROF_* accum; MODEL_*/H2D_* worker+GPU rollout events; TE_* train_impl events.
enum {
    PROF_ROLLOUT,
    PROF_MODEL,
    PROF_ENV,
    PROF_COPY,
    PROF_TRAIN_MISC,
    PROF_TRAIN_MODEL,
    NUM_PROF,
    MODEL_START = 0,
    MODEL_END,
    COPY_END,
    ENV_END = COPY_END,
    H2D_START,
    H2D_END,
    NUM_EV,
    EV_T = ENV_END + 1,
    TE_S = 0,
    TE_MID,
    TE_E,
    NUM_TE,
};

// Index must match PROF_* order above (first NUM_PROF names).
const char* PROF_NAMES[] = {
    "rollout",
    "eval_model",
    "eval_env",
    "eval_copy",
    "train_misc",
    "train_model",
};

// Index must match LossIdx 0..LOSS_N-1 in algo.cu (not LOSS_N counter).
const char* LOSS_NAMES[] = {
    "loss/policy",
    "loss/value",
    "loss/entropy",
    "loss/total",
    "loss/old_kl",
    "loss/kl",
    "loss/clipfrac",
    "importance",
};

typedef struct {
    unsigned long long* stamps;  // device [2 * NUM_TE]; globaltimer ns
#ifdef PUF_PHASE_PROFILE
    unsigned long long* phase_stamps;
#endif
    cudaEvent_t* rollout_ev;  // GPU [EV_T * horizon]; null on CPU
    float accum[NUM_PROF];
    int skip_rollout_time;
} Profile;

typedef struct PuffeRL {
    Policy* policies;        // [num_policies]; policies[0] trainable, rest frozen
    int num_policies;
    Weights actor_weights; // async rollout snapshot of policies[0]; unused when async=0
    Activations train_activs;
    Allocator weight_alloc;      // async actor weights
    Allocator grads_alloc;
    Allocator activ_alloc;       // train + primary rollout (shared)
    VecEnv* vec;
    Muon muon;
    int perf_frozen;
    Float perf_shadow_master;
    Prec perf_shadow_param;
    ncclComm_t nccl_comm;  // NCCL communicator for multi-GPU
    Hypers hypers;
    bool is_continuous;  // True if all action dimensions are continuous (size==1)
    RolloutBuf rollouts;
#ifdef PUF_REUSE_ROLLOUT
    RolloutBuf step_rollouts;
#endif
    RolloutBuf train_rollouts;  // Pre-allocated transposed copy for train_impl
    EnvBuf env;
    TrainGraph train_buf;
    Prec train_state;  // (L, A, H) carry in env order; graph reads with dest_off
    cudaGraphExec_t* rollout_graphs;  // CPU: [slots][horizon][num_buffers]
    cudaGraphExec_t gpu_rollout_graph[2];  // GPU: full net+env horizon per slot
    cudaGraphExec_t train_cudagraph[2];  // per async slot; src pointers differ
    cudaStream_t* streams;  // per-buffer raw CUDA streams
    cudaStream_t default_stream;  // main-thread stream (captured once at init)
    cudaStream_t train_stream;    // dedicated learner stream (always non-default)
    int* act_sizes;        // device ACT_SIZES (NUM_ATNS ints)
    float* losses;         // device loss accumulator (NUM_LOSSES)
    PPOBufs ppo_bufs; // Pre-allocated buffers for ppo_loss_fwd_bwd
    cudaAccessPolicyWindow actor_cache;
    Prec actor_param;      // async flat actor params
    long actor_param_version; // bumped at every rollout start (weights the rollout will use are fixed from here)
    Prec grad;
    long* rng_offset;      // device counters (num_buffers+1)
    Profile profile;
    nvmlDevice_t nvml_device;
    long epoch;
    long global_step;
    double start_time;
    double last_log_time;
    long last_log_step;
    int write_slot;
    int async_ready_slot;
    int async_write_slot;
    int async_num_slots;  // 2 when async (Cleanba), else 1
    bool async_boot;
    ulong seed;
    curandStatePhilox4_32_10_t** rng_states;  // per-buffer persistent RNG states [num_buffers]
    Prec sched_state; curandStatePhilox4_32_10_t* sched_rng;  // PUF_SCHED: per-agent recurrent state and sampler RNG
    char env_name[64];  // For policy arch rebuild at create.
} PuffeRL;

// Infer path: sample + forward, then vec workers.
static void profile_begin(const char* tag, bool enable) {
    if (enable) {
        nvtxRangePushA(tag);
    }
}

static void profile_end(bool enable) {
    if (enable) {
        nvtxRangePop();
    }
}

__global__ void rng_init(curandStatePhilox4_32_10_t* states, uint64_t seed, int n, int offset, int reference_agents) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        if (reference_agents > 0) {
            int global_agent = offset + idx;
            curand_init(seed + global_agent / reference_agents,
                        global_agent % reference_agents, 0, &states[idx]);
        } else curand_init(seed, idx, 0, &states[idx]);
    }
}

// Action logits and value share one row: [logits..., value]. logstd empty ⇒ discrete.
// Discrete: always-cache logsumexp + inverse-CDF; mask always present (all-ones if env has none).
// Continuous: ignores mask.
__global__ void sample_logits(
        Prec dec_out,              // (B, logits_dim + 1)
        Prec logstd,               // (1, od) continuous only; .data null if discrete
        int* act_sizes,            // (NUM_ATNS,)
        float* actions,            // (B, num_atns) float32 rollout store
        float* env_actions,        // (B, num_atns) env dispatch
        precision_t* logprobs,     // (B,)
        precision_t* value_out,    // (B,)
        curandStatePhilox4_32_10_t* rng_states,
        precision_t* action_mask,  // (B, A_total); always allocated
        int mask_stride) {
    int B = dec_out.shape[0];
    int fused_cols = dec_out.shape[1];
    int num_atns = NUM_ATNS;
    precision_t* logits = dec_out.data;
    bool is_continuous = logstd.data != NULL && numel(logstd.shape) > 0;
    precision_t* logstd_data = logstd.data;

    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B) {
        return;
    }

    curandStatePhilox4_32_10_t state = rng_states[idx];
    int logits_base = idx * fused_cols;
    float total_log_prob = 0.0f;

    if (is_continuous) {
        for (int h = 0; h < num_atns; h++) {
            float mean = safe_continuous_mean(logits, logits_base + h);
            float log_std = safe_continuous_logstd(logstd_data, h);
            float std = expf(log_std);
            float action = finite_or_clamp(
                mean + std * curand_normal(&state), -1.0e6f, 1.0e6f);
            // Preserve reduced-precision continuous semantics for logprob.
            precision_t stored_p = from_float(action);
            float stored = to_float(stored_p);
            float lp, ent;
            ppo_continuous_head(mean, log_std, stored, &lp, &ent);
            total_log_prob += lp;
            int aidx = idx * num_atns + h;
            actions[aidx] = stored;
            env_actions[aidx] = stored;
        }
    } else {
        int logits_offset = 0;
        int mask_base = idx * mask_stride;
        for (int h = 0; h < num_atns; h++) {
            int A = act_sizes[h];
            float cache[PPO_MAX_HEAD_A];
            float logsumexp = ppo_discrete_logsumexp(
                logits, logits_base, logits_offset, A, action_mask, mask_base, cache);
#ifdef PUFFER_NETHACK
            float inv_K = 0.0f;
            float eps = h == 0 ? nethack_verb_eps_load(
                action_mask + mask_base + logits_offset, A, &inv_K) : 0.0f;
#endif
            float rand_val = curand_uniform(&state);
            float cumsum = 0.0f;
            int sampled = A - 1;
            for (int a = 0; a < A; a++) {
#ifdef PUFFER_NETHACK
                if (eps > 0.0f) {
                    cumsum += nethack_verb_eps_mix(expf(cache[a] - logsumexp),
                        action_mask[mask_base + logits_offset + a], eps, inv_K);
                } else
#endif
                {
                    cumsum += expf(cache[a] - logsumexp);
                }
                if (rand_val < cumsum) {
                    sampled = a;
                    break;
                }
            }
            // CDF fall-through (float rounding) lands on A - 1, which may be
            // masked; snap to the last legal action. A legitimate A - 1 pick
            // is always legal, so the snap is an exact no-op for it.
            if (sampled == A - 1) {
                for (int a = A - 1; a >= 0; a--) {
                    if (to_float(action_mask[mask_base + logits_offset + a]) != 0.0f) {
                        sampled = a;
                        break;
                    }
                }
            }
            // Float32 preserves large categorical IDs that BF16 cannot represent.
            int aidx = idx * num_atns + h;
            float action = (float)sampled;
            actions[aidx] = action;
            env_actions[aidx] = action;
#ifdef PUFFER_NETHACK
            int verb = (int)actions[idx * num_atns];
            int used = nethack_head_used(verb, h);
            if (used) {
                if (eps > 0.0f) {
                    total_log_prob += logf((1.0f - eps)
                        * expf(cache[sampled] - logsumexp) + eps * inv_K);
                } else {
                    total_log_prob += cache[sampled] - logsumexp;
                }
            }
#else
            total_log_prob += cache[sampled] - logsumexp;
#endif
            logits_offset += A;
        }
    }

    logprobs[idx] = from_float(total_log_prob);
    value_out[idx] = logits[logits_base + fused_cols - 1];
    rng_states[idx] = state;
}

#include "nethack_sampler.cuh"

// Index into (L, agents, H): element-parallel over L*count*H.
// state_row is agent index within the state tensor's agent dim.
static __device__ long state_elem_idx(
        int layer, int agents_stride, int state_row, int h, int H) {
    return ((long)layer * agents_stride + state_row) * H + h;
}

// Copy buffer RNN state into rollout initial_states at t=0 (carry path).
// Trainable policy only; src agents are 0..count, dst at dst_start.
__global__ void snapshot_state(Prec dst, Prec src,
        int dst_start, int count) {
    int L = src.shape[0];
    int H = src.shape[2];
    int total = L * count * H;
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= total) {
        return;
    }
    int h = idx % H;
    int rel = (idx / H) % count;
    int layer = idx / (count * H);
    long src_i = state_elem_idx(layer, (int)src.shape[1], rel, h, H);
    long dst_i = state_elem_idx(layer, (int)dst.shape[1], dst_start + rel, h, H);
    dst.data[dst_i] = src.data[src_i];
}

// View slot of full (slots, L, A, H) as (L, A, H).
static Prec init_slot(Prec full, int slot) {
    int L = (int)full.shape[1];
    int A = (int)full.shape[2];
    int H = (int)full.shape[3];
    long stride = (long)L * A * H;
    return {.data = full.data + (long)slot * stride, .shape = {L, A, H}};
}

// Zero RNN state for agents that just terminated. Same grid as snapshot
// (L*count*H); non-terminal threads return after one terminal load.
__global__ void zero_term_state(Prec state, Float terminals,
        int state_start, int terminal_start, int count) {
    int L = state.shape[0];
    int H = state.shape[2];
    int total = L * count * H;
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < total; idx += gridDim.x * blockDim.x) {
    int h = idx % H;
    int rel = (idx / H) % count;
    int layer = idx / (count * H);
    if (terminals.data[terminal_start + rel] == 0.0f) {
        continue;
    }
    long i = state_elem_idx(layer, (int)state.shape[1], state_start + rel, h, H);
    state.data[i] = from_float(0.0f);
    }
}

// Select time t, then agents [start, start+count). Rank-2 has F==0 (zero-term shape);
// stride uses max(F, 1). Out shape {count, F} keeps ndim 1 when F==0.
Prec puf_slice(Prec p, int t, int start, int count) {
    long B = p.shape[1];
    long F = p.shape[2];
    long stride_f = F > 1 ? F : 1;
    return {
        .data = p.data + (long)(t * B + start) * stride_f,
        .shape = {count, F},
    };
}

Float puf_slice(Float p, int t, int start, int count) {
    long B = p.shape[1];
    long F = p.shape[2];
    long stride_f = F > 1 ? F : 1;
    return {
        .data = p.data + (long)(t * B + start) * stride_f,
        .shape = {count, F},
    };
}

static // Contention probes: PUF_INFER_DUMMY=<n> appends n trivial kernels to the forward graph,
// PUF_INFER_BURN=<blocks> appends one kernel holding <blocks> SMs for PUF_INFER_BURN_ITERS fma steps.
__device__ float g_infer_probe[64];
__global__ void infer_dummy_kernel() { if (threadIdx.x == 0) g_infer_probe[blockIdx.x & 63] += 1.f; }
__global__ void infer_burn_kernel(int iters) {
    float v = g_infer_probe[blockIdx.x & 63] + threadIdx.x;
    for (int i = 0; i < iters; i++) v = fmaf(v, 1.000001f, 0.5f);
    if (v == 12345.f) g_infer_probe[blockIdx.x & 63] = v;
}
static void infer_inject(cudaStream_t stream) {
    static thread_local int dummy = -1, burn = 0, iters = 50000, blocks = 1, threads = 32;
    if (dummy < 0) {
        blocks = getenv("PUF_INFER_DUMMY_BLOCKS") ? atoi(getenv("PUF_INFER_DUMMY_BLOCKS")) : 1;
        threads = getenv("PUF_INFER_DUMMY_THREADS") ? atoi(getenv("PUF_INFER_DUMMY_THREADS")) : 32;
        dummy = getenv("PUF_INFER_DUMMY") ? atoi(getenv("PUF_INFER_DUMMY")) : 0;
        burn = getenv("PUF_INFER_BURN") ? atoi(getenv("PUF_INFER_BURN")) : 0;
        iters = getenv("PUF_INFER_BURN_ITERS") ? atoi(getenv("PUF_INFER_BURN_ITERS")) : 50000;
    }
    for (int i = 0; i < dummy; i++) infer_dummy_kernel<<<blocks, threads, 0, stream>>>();
    if (burn > 0) infer_burn_kernel<<<burn, 256, 0, stream>>>(iters);
}

static thread_local int g_sched_skipdup = 0; /* scheduler path: the pre-kernel already zeroed terminal rows */
void pufferl_forward_step(PuffeRL* pufferl, int buf, int t,
        cudaStream_t stream) {
    int original_t=t;
    Hypers* hypers = &pufferl->hypers;
    int graph_slot = hypers->async ? pufferl->write_slot : 0;
    RolloutBuf rollouts = pufferl->rollouts;
    if (hypers->async) {
        rollouts = rollout_time_view(&pufferl->rollouts,
            pufferl->write_slot * hypers->horizon, hypers->horizon);
    }
#ifdef PUF_REUSE_ROLLOUT
    rollouts=pufferl->step_rollouts;t=0;
#endif
    EnvBuf* env = &pufferl->env;
    VecEnv* vec = pufferl->vec;
    int block_size = hypers->total_agents / hypers->num_buffers;
    int start = buf * block_size;
    int* layout = vec->policy_layout;

    // Copy observations, rewards, terminals from GPU env buffers to rollout buffer
    ObsTensor* obs_env = &env->obs;
    int n = block_size * obs_env->shape[1];
    Prec obs_dst = puf_slice(rollouts.observations, t, start, block_size);
#ifdef PUF_BYTE_OBS
    cudaMemcpyAsync(obs_dst.data,obs_env->data+(long)start*obs_env->shape[1],n,cudaMemcpyDeviceToDevice,stream);
#else
    // Env obs -> rollout: D2D if same type, else cast (float/uchar → precision_t).
    if (sizeof(obs_t) == sizeof(precision_t)) {
        cudaMemcpyAsync(obs_dst.data,
            obs_env->data + (long)start * obs_env->shape[1],
            n * sizeof(precision_t), cudaMemcpyDeviceToDevice, stream);
    } else {
        cast<<<nh_narrow_grid(grid_size(n), false), BLOCK_SIZE, 0, stream>>>(
            obs_dst.data, obs_env->data + (long)start * obs_env->shape[1], n);
    }

#endif

    Prec rew_dst = puf_slice(rollouts.rewards, t, start, block_size);
    Prec term_dst = puf_slice(rollouts.terminals, t, start, block_size);
    cast_rew_term<<<grid_size(block_size), BLOCK_SIZE, 0, stream>>>(
        rew_dst.data, env->rewards.data + start,
        term_dst.data, env->terminals.data + start, block_size);

    // Mask always allocated (env-written or synthetic all-ones). Continuous ignores it in sample.
    int mask_size = rollouts.action_mask.shape[2];
    int mask_stride = mask_size;
    Prec mask_slice = puf_slice(rollouts.action_mask, t, start, block_size);
    cast<<<nh_narrow_grid(grid_size(block_size * mask_size), false), BLOCK_SIZE, 0, stream>>>(
        mask_slice.data,
        env->action_mask.data + (long)start * mask_size,
        block_size * mask_size);

    // Per-policy forward: layout[b]..layout[b+1) within each buffer chunk.
    long act_cols = env->actions.shape[1];
    for (int b = 0; b < pufferl->num_policies; b++) {
        int off = layout[b];
        int n = layout[b + 1] - off;
        if (n == 0) {
            continue;
        }

        Policy* pol = &pufferl->policies[b];
        Weights* w = (!pol->frozen && hypers->async)
            ? &pufferl->actor_weights : &pol->weights;
        Activations* acts = &pol->buf_acts[buf];
        Prec* st = &pol->buffer_states[buf];

        int sub = start + off;
        Prec obs_b  = puf_slice(rollouts.observations, t, sub, n);
        Float act_b = puf_slice(rollouts.actions,      t, sub, n);
        Prec lp_b   = puf_slice(rollouts.logprobs,     t, sub, n);
        Prec val_b  = puf_slice(rollouts.values,       t, sub, n);
        Prec mask_b = puf_slice(rollouts.action_mask,  t, sub, n);

        // Per-policy state is compact (n agents); local index 0..n-1.
        int state_n = (int)st->shape[0] * n * (int)st->shape[2];
        if (!g_sched_skipdup) zero_term_state<<<nh_narrow_grid(grid_size(state_n), false), BLOCK_SIZE, 0, stream>>>(
            *st, env->terminals, 0, sub, n);

        // Carry path: snapshot trainable policy state into per-slot initial_states.
        if (!pol->frozen && t == 0 && rollouts.initial_states.data != NULL) {
            Prec slot_st = init_slot(rollouts.initial_states, graph_slot);
            snapshot_state<<<grid_size(state_n), BLOCK_SIZE, 0, stream>>>(
                slot_st, *st, sub, n);
        }

#ifdef PUFFER_NETHACK
        nh_refresh_tables = !nh_cache_tables_enabled || original_t==0;
#endif
        Prec dec = arch_forward(&pol->arch, *w, *acts, obs_b, *st, stream);
#ifdef PUFFER_NETHACK
        nh_refresh_tables = true;
#endif

        Prec p_logstd = {};
        DecoderWeights* dw = (DecoderWeights*)w->decoder;
        if (dw->continuous) {
            p_logstd = dw->logstd;
        }

        // Offset RNG by off so policies don't collide on per-buffer rng slots.
#ifdef PUF_HEAD_SAMPLER
#ifdef NH_HAVE_SAMPLER_PAR
        static int sampler_par = getenv("NH_SAMPLER_PAR") ? atoi(getenv("NH_SAMPLER_PAR")) : 0;
        if (sampler_par) sample_logits_heads_par<<<n, 32, 0, stream>>>(
            dec, p_logstd, pufferl->act_sizes,
            act_b.data, env->actions.data + (long)sub * act_cols,
            lp_b.data, val_b.data,
            pufferl->rng_states[buf] + off,
            mask_b.data, mask_stride, (g_row_valid && n == g_row_valid_rows) ? g_row_valid : (const int*)NULL);
        else
#endif
        sample_logits_heads<<<n, 32, 0, stream>>>(
#else
        sample_logits<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(
#endif
            dec, p_logstd, pufferl->act_sizes,
            act_b.data, env->actions.data + (long)sub * act_cols,
            lp_b.data, val_b.data,
            pufferl->rng_states[buf] + off,
            mask_b.data, mask_stride, (g_row_valid && n == g_row_valid_rows) ? g_row_valid : (const int*)NULL);
    }
    infer_inject(stream);
}

#ifdef PUF_REUSE_ROLLOUT
struct StepRecord { precision_t *obs,*mask,*lp,*val,*rew,*term;float* actions; };
__global__ void record_step(StepRecord dst,StepRecord src,int O,int M,int A,int B) {
    for(int i=blockIdx.x*blockDim.x+threadIdx.x;i<max(O,max(M,A));i+=gridDim.x*blockDim.x){
    if(i<O)dst.obs[i]=src.obs[i];
    if(i<M)dst.mask[i]=src.mask[i];
    if(i<A)dst.actions[i]=src.actions[i];
    if(i<B){dst.lp[i]=src.lp[i];dst.val[i]=src.val[i];dst.rew[i]=src.rew[i];dst.term[i]=src.term[i];}}
}
static StepRecord record_view(RolloutBuf& r,int t,int start,int n) {
    return {puf_slice(r.observations,t,start,n).data,puf_slice(r.action_mask,t,start,n).data,
        puf_slice(r.logprobs,t,start,n).data,puf_slice(r.values,t,start,n).data,
        puf_slice(r.rewards,t,start,n).data,puf_slice(r.terminals,t,start,n).data,
        puf_slice(r.actions,t,start,n).data};
}
static void record_rollout_step(PuffeRL* p,int buf,int t,cudaStream_t stream) {
    int B=p->hypers.total_agents/p->hypers.num_buffers,start=buf*B;
    int slot=p->hypers.async?p->write_slot:0;
    auto dst=record_view(p->rollouts,slot*p->hypers.horizon+t,start,B);
    auto src=record_view(p->step_rollouts,0,start,B);
    int O=B*p->step_rollouts.observations.shape[2],M=B*p->step_rollouts.action_mask.shape[2],A=B*p->step_rollouts.actions.shape[2];
    record_step<<<nh_narrow_grid(grid_size(max(O,max(M,A))), false),BLOCK_SIZE,0,stream>>>(dst,src,O,M,A,B);
}

// ===================== cache-affine scheduler path (PUF_SCHED=1) =====================
// Inference runs on "slots" (the per-buffer graph machinery, rows = whichever agents are ready); per-agent recurrent state and
// sampler RNG are gathered into the slot before the forward and scattered back after, so agent i always sees its own state and
// RNG stream regardless of which slot/row forwards it. Outputs are scattered to (time, agent) in the rollout buffer.
__global__ void sched_gather_state(Prec dst, Prec src, const int* idx, int R, int scratch) {
    int L = dst.shape[0], H = dst.shape[2], A = (int)src.shape[1]; long total = (long)L * R * H;
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < total; i += (long)gridDim.x * blockDim.x) {
        int h = i % H, r = (i / H) % R, layer = i / ((long)R * H); int a = idx[r]; if (a < 0) a = scratch;
        dst.data[state_elem_idx(layer, R, r, h, H)] = src.data[state_elem_idx(layer, A, a, h, H)];
    }
}
__global__ void sched_scatter_state(Prec dst, Prec src, const int* idx, int R) {
    int L = src.shape[0], H = src.shape[2], A = (int)dst.shape[1]; long total = (long)L * R * H;
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < total; i += (long)gridDim.x * blockDim.x) {
        int h = i % H, r = (i / H) % R, layer = i / ((long)R * H); int a = idx[r]; if (a < 0) continue;
        dst.data[state_elem_idx(layer, A, a, h, H)] = src.data[state_elem_idx(layer, R, r, h, H)];
    }
}
// Snapshot the (terminal-zeroed) state of rows at t==0 of their segment into initial_states[slot] (slot = tt / horizon).
__global__ void sched_snapshot_state(Prec full, Prec src, const int* idx, const int* tt, int R, int horizon) {
    int L = src.shape[0], H = src.shape[2], A = (int)full.shape[2]; long stride = (long)L * A * H; long total = (long)L * R * H;
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < total; i += (long)gridDim.x * blockDim.x) {
        int h = i % H, r = (i / H) % R, layer = i / ((long)R * H); int a = idx[r]; if (a < 0 || tt[r] % horizon) continue;
        full.data[(long)(tt[r] / horizon) * stride + state_elem_idx(layer, A, a, h, H)] = src.data[state_elem_idx(layer, R, r, h, H)];
    }
}
__global__ void sched_gather_rng(curandStatePhilox4_32_10_t* dst, const curandStatePhilox4_32_10_t* src, const int* idx, int R, int scratch) {
    int r = blockIdx.x * blockDim.x + threadIdx.x; if (r >= R) return; int a = idx[r]; if (a < 0) a = scratch; dst[r] = src[a];
}
__global__ void sched_scatter_rng(curandStatePhilox4_32_10_t* dst, const curandStatePhilox4_32_10_t* src, const int* idx, int R) {
    int r = blockIdx.x * blockDim.x + threadIdx.x; if (r >= R) return; int a = idx[r]; if (a < 0) return; dst[a] = src[r];
}
// Slot rows → rollouts[(tt[r], idx[r])]; tt is the absolute time row (write_slot*horizon + t). Padded rows (idx < 0) are skipped.
__global__ void sched_delta_apply(const unsigned char* buf, const int* off, unsigned char* rows, int row, int obsp, int obs_size, int mask,
                                  obs_t* obs_out, unsigned char* mask_out);
__global__ void sched_delta_check(const obs_t* a, const obs_t* b, const unsigned char* am, const unsigned char* bm, int n, int obs_size, int mask, unsigned long long* bad);
__global__ void sched_delta_apply_slots(const unsigned char* slots, long stride, int first, int cap, unsigned char* rows, int row, int obsp, int obs_size, int mask,
                                        obs_t* obs_out, unsigned char* mask_out);
__global__ void sched_record_scatter(StepRecord dst, StepRecord src, const int* idx, const int* tt, int R, int B, int Op, int Mp, int Ap) {
    int maxp = max(Op, max(Mp, Ap)); long total = (long)R * maxp;
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < total; i += (long)gridDim.x * blockDim.x) {
        int r = i / maxp, e = i % maxp; int a = idx[r]; if (a < 0) continue; long row = (long)tt[r] * B + a;
        if (e < Op) dst.obs[row * Op + e] = src.obs[(long)r * Op + e];
        if (e < Mp) dst.mask[row * Mp + e] = src.mask[(long)r * Mp + e];
        if (e < Ap) dst.actions[row * Ap + e] = src.actions[(long)r * Ap + e];
        if (e == 0) { dst.lp[row] = src.lp[r]; dst.val[row] = src.val[r]; dst.rew[row] = src.rew[r]; dst.term[row] = src.term[r]; }
    }
}
// Zero-copy gather: slot rows ← host (pinned, mapped) agent rows by index; padded rows get zero obs/rew/term and an all-ones mask.
__global__ void sched_gather_inputs(obs_t* d_obs, float* d_rew, float* d_term, unsigned char* d_mask,
        const obs_t* h_obs, const float* h_rew, const float* h_term, const unsigned char* h_mask, const int* idx, int R, int obs_size, int mask_size) {
    int r = blockIdx.x; int a = idx[r];
    const unsigned short* src = a >= 0 ? (const unsigned short*)(h_obs + (size_t)a * obs_size) : NULL; unsigned short* dst = (unsigned short*)(d_obs + (size_t)r * obs_size);
    int n2 = obs_size / 2; /* obs_size is even (checked at setup): 2-byte units halve the PCIe transactions of a byte gather */
    for (int i = threadIdx.x; i < n2; i += blockDim.x) dst[i] = src ? src[i] : (unsigned short)0;
    for (int i = threadIdx.x; i < mask_size; i += blockDim.x) d_mask[(size_t)r * mask_size + i] = a >= 0 ? h_mask[(size_t)a * mask_size + i] : 1;
    if (threadIdx.x == 0) { d_rew[r] = a >= 0 ? h_rew[a] : 0.f; d_term[r] = a >= 0 ? h_term[a] : 0.f; }
}
/* Folded housekeeping (PUF_SCHED_FOLD=1): one kernel gathers state + RNG, zeroes terminal rows and snapshots segment starts; one kernel
 * scatters state + RNG and records the step. Same element-wise operations as the seven kernels above, in dependency order per element. */
__global__ void sched_pre_kernel(Prec st, Prec full_state, Prec init_states, Float terminals, curandStatePhilox4_32_10_t* rng_dst,
        const curandStatePhilox4_32_10_t* rng_src, const int* idx, const int* tt, int R, int start, int horizon) {
    int L = st.shape[0], H = st.shape[2], A = (int)full_state.shape[1]; long total = (long)L * R * H;
    int Af = init_states.data ? (int)init_states.shape[2] : 0; long stride = (long)L * Af * H;
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < total; i += (long)gridDim.x * blockDim.x) {
        int h = i % H, r = (i / H) % R, layer = i / ((long)R * H); int a = idx[r];
        precision_t v = full_state.data[state_elem_idx(layer, A, a < 0 ? 0 : a, h, H)];
        if (terminals.data[start + r] != 0.0f) v = from_float(0.0f);
        st.data[state_elem_idx(layer, R, r, h, H)] = v;
        if (init_states.data && a >= 0 && tt[r] % horizon == 0)
            init_states.data[(long)(tt[r] / horizon) * stride + state_elem_idx(layer, Af, a, h, H)] = v;
        if (i < R) { int ar = idx[i]; rng_dst[i] = rng_src[ar < 0 ? 0 : ar]; }
    }
}
__global__ void sched_post_kernel(Prec full_state, Prec st, curandStatePhilox4_32_10_t* rng_dst, const curandStatePhilox4_32_10_t* rng_src,
        StepRecord dst, StepRecord src, const int* idx, const int* tt, int R, int B, int Op, int Mp, int Ap) {
    int L = st.shape[0], H = st.shape[2], A = (int)full_state.shape[1]; long nstate = (long)L * R * H;
    int maxp = max(Op, max(Mp, Ap)); long nrec = (long)R * maxp; long total = nstate > nrec ? nstate : nrec;
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < total; i += (long)gridDim.x * blockDim.x) {
        if (i < nstate) { int h = i % H, r = (i / H) % R, layer = i / ((long)R * H); int a = idx[r];
            if (a >= 0) full_state.data[state_elem_idx(layer, A, a, h, H)] = st.data[state_elem_idx(layer, R, r, h, H)]; }
        if (i < nrec) { int r = i / maxp, e = i % maxp; int a = idx[r];
            if (a >= 0) { long row = (long)tt[r] * B + a;
                if (e < Op) dst.obs[row * Op + e] = src.obs[(long)r * Op + e];
                if (e < Mp) dst.mask[row * Mp + e] = src.mask[(long)r * Mp + e];
                if (e < Ap) dst.actions[row * Ap + e] = src.actions[(long)r * Ap + e];
                if (e == 0) { dst.lp[row] = src.lp[r]; dst.val[row] = src.val[r]; dst.rew[row] = src.rew[r]; dst.term[row] = src.term[r]; } } }
        if (i < R) { int a = idx[i]; if (a >= 0) rng_dst[a] = rng_src[i]; }
    }
}
static int g_sched_fold = -1; static const char* g_sched_dump = getenv("PUF_SCHED_DUMP");
/* Mock forward (PUF_SCHED_MOCK_FORWARD=K): K dependent tiny kernels in place of the whole forward body. With recorded actions the forward's
 * outputs never reach the environments, so this measures how SPS, round trip and the hot cap respond to the kernel count alone. */
static int g_mock_k = 0, g_mock_iters = 64; static float* g_mock_buf[64];
__global__ void sched_mock_kernel(float* buf, int iters) {
    int i = threadIdx.x + blockIdx.x * blockDim.x; float v = buf[i];
    for (int k = 0; k < iters; k++) v = v * 0.999f + 0.001f;
    buf[i] = v;
}
/* PUF_SCHED_EARLY_ACT: the actions' D2H and an external event sit inside the slot graph right after the sampler, so the slot thread
   hands actions back while the scheduler's post kernel (state/rng/record scatter) still runs */
static int g_early_act = -1;
static cudaEvent_t g_act_ev[16];
static void sched_forward_body(PuffeRL* p, int s, cudaStream_t stream) {
    if (g_mock_k > 0) { for (int k = 0; k < g_mock_k; k++) sched_mock_kernel<<<128, 256, 0, stream>>>(g_mock_buf[s], g_mock_iters); return; }
    VecEnv* vec = p->vec; int R = vec->agents_per_buf, start = s * R, H = p->hypers.horizon;
    Policy* pol = &p->policies[0]; Prec* st = &pol->buffer_states[s];
    int state_n = (int)st->shape[0] * R * (int)st->shape[2];
    if (vec->sched_zero_copy == 1) {
        EnvBuf* e = &p->env;
        sched_gather_inputs<<<R, 256, 0, stream>>>(e->obs.data + (size_t)start * OBS_SIZE, e->rewards.data + start, e->terminals.data + start,
            e->action_mask.data + (size_t)start * vec->mask_size, vec->dh_obs, vec->dh_rew, vec->dh_term, vec->dh_mask, vec->d_idx[s], R, OBS_SIZE, vec->mask_size);
    }
    if (g_sched_fold < 0) g_sched_fold = getenv("PUF_SCHED_FOLD") ? atoi(getenv("PUF_SCHED_FOLD")) : 0;
    RolloutBuf& ro = p->rollouts;
    StepRecord dst = {ro.observations.data, ro.action_mask.data, ro.logprobs.data, ro.values.data, ro.rewards.data, ro.terminals.data, ro.actions.data};
    StepRecord src = record_view(p->step_rollouts, 0, start, R);
    int Op = p->step_rollouts.observations.shape[2], Mp = p->step_rollouts.action_mask.shape[2], Ap = p->step_rollouts.actions.shape[2];
    if (g_sched_fold) {
#ifdef PUFFER_NETHACK
        cudaStream_t pre_st = nh_pre_branch_begin(stream);
#else
        cudaStream_t pre_st = stream;
#endif
        sched_pre_kernel<<<grid_size(state_n), BLOCK_SIZE, 0, pre_st>>>(*st, p->sched_state, p->rollouts.initial_states, p->env.terminals,
            p->rng_states[s], p->sched_rng, vec->d_idx[s], vec->d_tt[s], R, start, H);
#ifdef PUFFER_NETHACK
        nh_pre_branch_end(stream, pre_st);
#endif
        g_row_valid = vec->d_idx[s]; g_row_valid_rows = R; pufferl_forward_step(p, s, 0, stream); g_row_valid = NULL;
        if (g_early_act > 0) {
            assert(cudaMemcpyAsync(vec->st_act[s], p->env.actions.data + (size_t)start * NUM_ATNS, (size_t)R * NUM_ATNS * sizeof(float), cudaMemcpyDeviceToHost, stream) == cudaSuccess);
            assert(cudaEventRecordWithFlags(g_act_ev[s], stream, cudaEventRecordExternal) == cudaSuccess);
        }
        long npost = max((long)state_n, (long)R * max(Op, max(Mp, Ap)));
        sched_post_kernel<<<grid_size(npost), BLOCK_SIZE, 0, stream>>>(p->sched_state, *st, p->sched_rng, p->rng_states[s], dst, src,
            vec->d_idx[s], vec->d_tt[s], R, p->hypers.total_agents, Op, Mp, Ap);
        return;
    }
    sched_gather_state<<<grid_size(state_n), BLOCK_SIZE, 0, stream>>>(*st, p->sched_state, vec->d_idx[s], R, 0);
    sched_gather_rng<<<grid_size(R), BLOCK_SIZE, 0, stream>>>(p->rng_states[s], p->sched_rng, vec->d_idx[s], R, 0);
    zero_term_state<<<grid_size(state_n), BLOCK_SIZE, 0, stream>>>(*st, p->env.terminals, 0, start, R);
    if (p->rollouts.initial_states.data)
        sched_snapshot_state<<<grid_size(state_n), BLOCK_SIZE, 0, stream>>>(p->rollouts.initial_states, *st, vec->d_idx[s], vec->d_tt[s], R, H);
    g_row_valid = vec->d_idx[s]; g_row_valid_rows = R; pufferl_forward_step(p, s, 0, stream); g_row_valid = NULL;
    sched_scatter_state<<<grid_size(state_n), BLOCK_SIZE, 0, stream>>>(p->sched_state, *st, vec->d_idx[s], R);
    sched_scatter_rng<<<grid_size(R), BLOCK_SIZE, 0, stream>>>(p->sched_rng, p->rng_states[s], vec->d_idx[s], R);
    sched_record_scatter<<<grid_size(R * max(Op, max(Mp, Ap))), BLOCK_SIZE, 0, stream>>>(dst, src, vec->d_idx[s], vec->d_tt[s], R, p->hypers.total_agents, Op, Mp, Ap);
}
#ifdef PUFFER_NETHACK
static void sched_env_prefetch(void* ctx, int a) { nle_prefetch(((PuffeRL*)ctx)->vec->envs[a].ctx); }
#endif
static void sched_env_step(void* ctx, int a) { PuffeRL* p = (PuffeRL*)ctx; VecEnv* vec = p->vec; vec->rewards[a] = 0; vec->terminals[a] = 0; puf_step(&vec->envs[a]); }
// Recorded-action replay (PUF_ACTION_REPLAY): agent a at its own step t takes frame (segments_done*horizon + t) of stream a / (agents/4), slot a % 128.
static void sched_before_step(void* ctx, int a, int t) {
    PuffeRL* p = (PuffeRL*)ctx; VecEnv* vec = p->vec; if (!vec->replay[0]) return;
    int stream = a / (vec->total_agents / 4), slot = a % 128;
    size_t frame = (size_t)vec->replay_skip + (size_t)(vec->sched_segments - 1) * p->hypers.horizon + t;
    size_t off = (frame * 128 + slot) * NUM_ATNS * sizeof(float);
    assert(off + NUM_ATNS * sizeof(float) <= vec->replay_size);
    memcpy(vec->actions + (size_t)a * NUM_ATNS, vec->replay[stream] + off, NUM_ATNS * sizeof(float));
}
/* WAITPKG: tpause parks this hardware thread until the TSC deadline (or a wakeup), giving the sibling the whole core; wake latency is microseconds.
 * ctrl bit0 = 1 selects the lighter C0.1 state. */
static inline __attribute__((target("waitpkg"))) void sched_tpause(unsigned long long cycles) {
    unsigned long long now = __builtin_ia32_rdtsc(); __builtin_ia32_tpause(1, now + cycles);
}
#include "pinfer.cuh"
static pthread_mutex_t g_pi_mu = PTHREAD_MUTEX_INITIALIZER;
typedef struct { PuffeRL* p; int slot; } SchedSlotArg;
/* PUF_SCHED_PREFETCH=N: slot threads that are waiting copy ready staging rows into a device mirror of the ring in runs of >= N rows (or
   once the oldest is PUF_SCHED_PREFETCH_US old), so closing a window only copies what is left; batches and bytes are unchanged */
static struct { int on, min_rows; double max_age; obs_t* d_obs; unsigned char* d_mask; long* done; long seq; cudaStream_t st; pthread_mutex_t mu;
    unsigned long long rows_stream, rows_pop; } g_pf;
static void pf_copy(VecEnv* vec, long a, long b, long mask, int cap, unsigned long long* count) {
    *count += (unsigned long long)(b - a);
    while (a < b) { int p0 = (int)(a % cap); long m = b - a < cap - p0 ? b - a : cap - p0;
        cudaMemcpyAsync(g_pf.d_obs + (size_t)p0 * OBS_SIZE, vec->stg_obs + (size_t)p0 * OBS_SIZE, (size_t)m * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, g_pf.st);
        cudaMemcpyAsync(g_pf.d_mask + (size_t)p0 * mask, vec->stg_mask + (size_t)p0 * mask, (size_t)m * mask, cudaMemcpyHostToDevice, g_pf.st);
        for (long i = 0; i < m; i++) g_pf.done[p0 + i] = a + i + 1;
        a += m; }
}
static void pf_stream(VecEnv* vec, EnvSched* es, long mask) {
    if (pthread_mutex_trylock(&g_pf.mu)) return;
    ESRing* r = &es->infer; int cap = r->cap;
    long h = __atomic_load_n(&r->head_seq, __ATOMIC_ACQUIRE), c = g_pf.seq > h ? g_pf.seq : h, f = c;
    while (f - h < cap - 1 && __atomic_load_n(&r->ready[f % cap], __ATOMIC_ACQUIRE)) f++;
    if (f - c >= g_pf.min_rows || (f > c && es_now() - r->times[c % cap] >= g_pf.max_age)) { pf_copy(vec, c, f, mask, cap, &g_pf.rows_stream); g_pf.seq = f; }
    pthread_mutex_unlock(&g_pf.mu);
}
__global__ void pf_ring_copy(unsigned short* dst, const unsigned short* src, long n1, long n2, long src_wrap) {
    long i = (long)blockIdx.x * blockDim.x + threadIdx.x, stride = (long)gridDim.x * blockDim.x;
    for (; i < n1 + n2; i += stride) dst[i] = i < n1 ? src[i] : src[src_wrap + i - n1];
}
/* PUF_SCHED_ZC_SMALL: the slot's rewards/terminals/row ids/steps read straight from pinned host memory by one kernel instead of four
   small H2D copies queued on the copy engine behind the observation streaming */
/* PUF_SCHED_ZC_POP: rows not yet streamed when the window closes are read from pinned staging by this kernel on the slot stream
   (no copy-engine queue); contiguous ring rows [p0, p0 + m) into the device mirror */
__global__ void pf_zc_rows(unsigned short* dobs, unsigned short* dmask, const unsigned short* hobs, const unsigned short* hmask, long p0, long m, long ob, long mb) {
    long n = m * ob, k = m * mb;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n + k; i += (long)gridDim.x * blockDim.x)
        if (i < n) dobs[p0 * ob + i] = hobs[p0 * ob + i]; else dmask[p0 * mb + i - n] = hmask[p0 * mb + i - n];
}
/* PUF_SCHED_ZC_ACT: the forward's valid action rows written straight into the pinned host buffer (no copy engine; n rows, not R) */
__global__ void sched_act_out(float* hact, const float* dact, int n) {
    for (int i = blockIdx.x * blockDim.x + threadIdx.x; i < n; i += gridDim.x * blockDim.x) hact[i] = dact[i];
}
__global__ void sched_small_in(float* rew, float* term, int* idx_d, int* tt_d, const float* hr, const float* ht, const int* hi, const int* htt, int R) {
    for (int i = blockIdx.x * blockDim.x + threadIdx.x; i < R; i += gridDim.x * blockDim.x) { rew[i] = hr[i]; term[i] = ht[i]; idx_d[i] = hi[i]; tt_d[i] = htt[i]; }
}
static bool fwd_poll_env_ok(void) { return getenv("PUF_SCHED_FWD_POLL") && atoi(getenv("PUF_SCHED_FWD_POLL")); }
static void* sched_slot_main(void* arg) {
    SchedSlotArg* a = (SchedSlotArg*)arg; PuffeRL* p = a->p; VecEnv* vec = p->vec; int s = a->slot;
    cudaSetDevice(p->hypers.gpu_id); cublas_init_handle();
    cudaStream_t stream = p->streams[s]; cublas_init_stream(stream);
#ifdef PUFFER_NETHACK
    nh_branch_streams_init(stream);
#endif
    cudaEvent_t pf_ev; cudaEventCreateWithFlags(&pf_ev, cudaEventDisableTiming);
    bool dup_h2d = getenv("PUF_SCHED_DUP_H2D") && atoi(getenv("PUF_SCHED_DUP_H2D")); obs_t* dup_obs = NULL; unsigned char* dup_mask = NULL;
    if (dup_h2d) { assert(cudaMalloc(&dup_obs, (size_t)vec->sched->infer.cap * OBS_SIZE * sizeof(obs_t)) == cudaSuccess); assert(cudaMalloc(&dup_mask, (size_t)vec->sched->infer.cap * vec->mask_size) == cudaSuccess); }
    if (getenv("NH_NO_SPLITK") && atoi(getenv("NH_NO_SPLITK"))) cublasSetWorkspace(cublas_handle(stream), NULL, 0); /* no split-K for this slot's plain GEMMs */
    if (const char* cpus = getenv("PUF_SCHED_SLOT_CPUS")) { int c = -1, i = 0; char buf[256]; snprintf(buf, sizeof buf, "%s", cpus); for (char* tok = strtok(buf, ","); tok; tok = strtok(NULL, ","), i++) if (i == s) c = atoi(tok); if (c >= 0) ep_pin_cpu(c); }
    else if (getenv("PUF_CPU_AFFINITY") && s < 8) ep_pin_cpu(2 * s + 1); /* P-core SMT siblings, like the pool's submitters */
    int R = vec->agents_per_buf, H = p->hypers.horizon; long mask = vec->mask_size; EnvSched* es = vec->sched;
    int zc_small = getenv("PUF_SCHED_ZC_SMALL") ? atoi(getenv("PUF_SCHED_ZC_SMALL")) : 0;
    float *zc_rew = NULL, *zc_term = NULL; int *zc_idx = NULL, *zc_tt = NULL;
    int zc_pop = getenv("PUF_SCHED_ZC_POP") ? atoi(getenv("PUF_SCHED_ZC_POP")) : 0;
    int zc_act = getenv("PUF_SCHED_ZC_ACT") ? atoi(getenv("PUF_SCHED_ZC_ACT")) : 0; float* zc_hact = NULL;
    if (g_early_act < 0) g_early_act = getenv("PUF_SCHED_EARLY_ACT") ? atoi(getenv("PUF_SCHED_EARLY_ACT")) : 0;
    if (g_early_act > 0) { assert(s < 16 && fwd_poll_env_ok() && getenv("PUF_SCHED_FOLD") && atoi(getenv("PUF_SCHED_FOLD")) && !zc_act); assert(cudaEventCreateWithFlags(&g_act_ev[s], cudaEventDisableTiming) == cudaSuccess); }
    if (zc_act) assert(cudaHostGetDevicePointer((void**)&zc_hact, vec->st_act[s], 0) == cudaSuccess);
    unsigned short *zc_hobs = NULL, *zc_hmask = NULL; long zc_runs[64][2]; int zc_nr = 0;
    if (zc_pop) {
        assert(vec->sched_zero_copy == 3 && "PUF_SCHED_ZC_POP needs PUF_SCHED_ZERO_COPY=3 and PUF_SCHED_PREFETCH");
        assert(cudaHostGetDevicePointer((void**)&zc_hobs, vec->stg_obs, 0) == cudaSuccess && cudaHostGetDevicePointer((void**)&zc_hmask, vec->stg_mask, 0) == cudaSuccess);
    }
    if (zc_small) {
        assert(vec->sched_zero_copy == 3 && "PUF_SCHED_ZC_SMALL needs PUF_SCHED_ZERO_COPY=3");
        assert(cudaHostGetDevicePointer((void**)&zc_rew, vec->st_rew[s], 0) == cudaSuccess && cudaHostGetDevicePointer((void**)&zc_term, vec->st_term[s], 0) == cudaSuccess);
        assert(cudaHostGetDevicePointer((void**)&zc_idx, vec->st_idx[s], 0) == cudaSuccess && cudaHostGetDevicePointer((void**)&zc_tt, vec->st_tt[s], 0) == cudaSuccess);
    }
    int tables_ext = getenv("PUF_SCHED_TABLES") ? atoi(getenv("PUF_SCHED_TABLES")) : 0; long table_epoch = -1;
    int stream_mode = getenv("PUF_SCHED_STREAM") ? atoi(getenv("PUF_SCHED_STREAM")) : 0;
    int stream_rows = getenv("PUF_SCHED_STREAM_ROWS") ? atoi(getenv("PUF_SCHED_STREAM_ROWS")) : 8;
    double stream_us = (getenv("PUF_SCHED_STREAM_US") ? atof(getenv("PUF_SCHED_STREAM_US")) : 25.0) * 1e-6;
    if (stream_mode) assert(vec->sched_zero_copy == 2 && "PUF_SCHED_STREAM needs the batched DMA gather (PUF_SCHED_ZERO_COPY=2)");
    int n_acc = 0, pend_from = 0, wslot_b = 0; double batch_t0 = 0, last_issue = 0;
    g_sched_skipdup = getenv("PUF_SCHED_SKIPDUP") ? atoi(getenv("PUF_SCHED_SKIPDUP")) : 0;
#ifdef PUFFER_NETHACK
    nh_tables_external = tables_ext != 0;
#endif
    if (getenv("PUF_SCHED_MOCK_FORWARD")) { g_mock_k = atoi(getenv("PUF_SCHED_MOCK_FORWARD")); if (getenv("PUF_SCHED_MOCK_ITERS")) g_mock_iters = atoi(getenv("PUF_SCHED_MOCK_ITERS"));
        if (g_mock_k > 0) { assert(cudaMalloc(&g_mock_buf[s], 128 * 256 * sizeof(float)) == cudaSuccess); cudaMemset(g_mock_buf[s], 0, 128 * 256 * sizeof(float)); } }
    int* idx = vec->st_idx[s]; int* tt = vec->st_tt[s]; obs_t* sobs = vec->st_obs[s]; float* srew = vec->st_rew[s]; float* sterm = vec->st_term[s];
    unsigned char* smask = vec->st_mask[s]; float* sact = vec->st_act[s]; EnvBuf* e = &p->env; int start = s * R;
    memset(sobs, 0, (size_t)R * OBS_SIZE * sizeof(obs_t)); memset(smask, 1, (size_t)R * mask);
    void** bdst = (void**)calloc(2 * R, sizeof(void*)); const void** bsrc = (const void**)calloc(2 * R, sizeof(void*)); size_t* bsz = (size_t*)calloc(2 * R, sizeof(size_t));
    struct cudaMemcpyAttributes battr; memset(&battr, 0, sizeof(battr)); battr.srcAccessOrder = cudaMemcpySrcAccessOrderStream;
    battr.srcLocHint.type = cudaMemLocationTypeHost; battr.dstLocHint.type = cudaMemLocationTypeDevice; battr.dstLocHint.id = p->hypers.gpu_id; battr.flags = cudaMemcpyFlagPreferOverlapWithCompute;
    cudaGraphExec_t graph = NULL; double fwd_ewma = 350e-6;
    int fwd_poll = getenv("PUF_SCHED_FWD_POLL") ? atoi(getenv("PUF_SCHED_FWD_POLL")) : 0; /* 1: poll an event with tpause instead of a blocking sync, 2: pause spin */
    cudaEvent_t fwd_ev; assert(cudaEventCreateWithFlags(&fwd_ev, cudaEventDisableTiming) == cudaSuccess);
    long sleep_ns = getenv("PUF_SCHED_SLOT_SLEEP_US") ? atol(getenv("PUF_SCHED_SLOT_SLEEP_US")) * 1000L : 0;
    int slot_wait_cv = getenv("PUF_SCHED_SLOT_WAIT") && !strcmp(getenv("PUF_SCHED_SLOT_WAIT"), "cv");
    int slot_wait_tpause = getenv("PUF_SCHED_SLOT_WAIT") && !strcmp(getenv("PUF_SCHED_SLOT_WAIT"), "tpause");
    unsigned long long slot_tpause_cycles = getenv("PUF_SCHED_TPAUSE_US") ? (unsigned long long)(atof(getenv("PUF_SCHED_TPAUSE_US")) * 3000.0) : 15000ULL; /* ~5 us at a 3 GHz TSC */
    double dl_s = getenv("PUF_SCHED_DELAY_US") ? atof(getenv("PUF_SCHED_DELAY_US")) * 1e-6 : 0; /* hold returned actions back: prices the round trip */
    enum { DLQ = 64 }; int* dl_ids = dl_s > 0 ? (int*)malloc((size_t)DLQ * R * sizeof(int)) : NULL; int dl_n[DLQ]; double dl_due[DLQ]; long dl_h = 0, dl_t = 0;
#define DL_FLUSH() while (dl_h != dl_t && es_now() >= dl_due[dl_h % DLQ]) { es_actions_back(es, dl_ids + (size_t)(dl_h % DLQ) * R, dl_n[dl_h % DLQ]); dl_h++; }
    for (;;) {
        if (__atomic_load_n(&vec->shutdown, __ATOMIC_SEQ_CST)) return NULL;
        DL_FLUSH();
        if (!__atomic_load_n(&es->running, __ATOMIC_ACQUIRE)) { struct timespec ts = {0, 50000}; nanosleep(&ts, NULL); continue; }
        int n, wslot, fpos = 0;
        if (stream_mode) {
            double window = vec->sched_window > 0 ? vec->sched_window : fwd_ewma; double first_t = 0;
            int k = es_infer_pop_any(es, idx + n_acc, R - n_acc, &first_t);
            if (k > 0) {
                if (n_acc == 0) { batch_t0 = first_t; wslot_b = vec->sched_write_slot; last_issue = es_now(); }
                for (int r = n_acc; r < n_acc + k; r++) { int g = idx[r]; tt[r] = wslot_b * H + es->agent[g].t; srew[r] = vec->rewards[g]; sterm[r] = vec->terminals[g];
                    bdst[2 * r] = e->obs.data + (size_t)(start + r) * OBS_SIZE; bsrc[2 * r] = vec->observations + (size_t)g * OBS_SIZE; bsz[2 * r] = (size_t)OBS_SIZE * sizeof(obs_t);
                    bdst[2 * r + 1] = e->action_mask.data + (size_t)(start + r) * mask; bsrc[2 * r + 1] = vec->action_mask + (size_t)g * mask; bsz[2 * r + 1] = (size_t)mask; }
                n_acc += k;
            }
            if (n_acc == 0) { for (int i = 0; i < 16; i++) _mm_pause(); continue; }
            double now = es_now(); int pend = n_acc - pend_from; int closing = (n_acc == R) || (now - batch_t0 >= window);
            if (pend > 0 && (pend >= stream_rows || now - last_issue >= stream_us || closing)) {
                size_t aidx = 0;
                assert(cudaMemcpyBatchAsync(bdst + 2 * pend_from, bsrc + 2 * pend_from, bsz + 2 * pend_from, (size_t)2 * pend, &battr, &aidx, 1, stream) == cudaSuccess && "cudaMemcpyBatchAsync failed");
                pend_from = n_acc; last_issue = now;
            }
            if (!closing) { for (int i = 0; i < 16; i++) _mm_pause(); continue; }
            n = n_acc; n_acc = 0; pend_from = 0; wslot = wslot_b;
            for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; srew[r] = 0; sterm[r] = 0; }
            cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
        } else {
        double window = vec->sched_window > 0 ? vec->sched_window : fwd_ewma;
        fpos = 0;
        long fseq = 0;
        n = ((vec->sched_zero_copy == 3 || vec->sched_zero_copy == 5) && es->lf) ? es_pop_lf_seq(es, idx, R, window, &fpos, &fseq)
          : vec->sched_zero_copy >= 3 ? es_infer_pop_staged(es, idx, R, window, &fpos) : es_infer_pop(es, idx, R, window);
        if (!n) {
            if (g_pf.on) pf_stream(vec, es, mask);
            if (slot_wait_cv) { /* sleep: on an empty ring until the first push (or 200 us); on a partial window until it closes */
                double age = es_infer_oldest_age(es);
                if (age < 0) es_infer_wait(es, 200000L);
                else { double rem = window - age; if (rem > 5e-6) { struct timespec ts = {0, (long)(rem * 1e9)}; nanosleep(&ts, NULL); } else for (int i = 0; i < 8; i++) _mm_pause(); }
            } else if (slot_wait_tpause) { sched_tpause(slot_tpause_cycles); }
            else if (sleep_ns) { struct timespec ts = {0, sleep_ns}; nanosleep(&ts, NULL); } else for (int i = 0; i < 16; i++) _mm_pause();
            continue; }
        wslot = vec->sched_write_slot;
        if (vec->sched_zero_copy == 5) {
            for (int r = 0; r < n; r++) { int g = idx[r]; tt[r] = wslot * H + es->agent[g].t; srew[r] = vec->rewards[g]; sterm[r] = vec->terminals[g]; }
            for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; srew[r] = 0; sterm[r] = 0; }
            sched_delta_apply_slots<<<n, 128, 0, stream>>>(vec->dl_arena_dev, vec->dl_stride, fpos, es->infer.cap, vec->dl_rows, vec->dl_row, vec->dl_obsp, OBS_SIZE, (int)mask,
                e->obs.data + (size_t)start * OBS_SIZE, e->action_mask.data + (size_t)start * mask);
            if (vec->dl_verify) {
                for (int r = 0; r < n; r++) { int g = idx[r];
                    bdst[2 * r] = vec->dl_vobs[s] + (size_t)r * OBS_SIZE; bsrc[2 * r] = vec->observations + (size_t)g * OBS_SIZE; bsz[2 * r] = (size_t)OBS_SIZE * sizeof(obs_t);
                    bdst[2 * r + 1] = vec->dl_vmask[s] + (size_t)r * mask; bsrc[2 * r + 1] = vec->action_mask + (size_t)g * mask; bsz[2 * r + 1] = (size_t)mask; }
                size_t aidx = 0;
                assert(cudaMemcpyBatchAsync(bdst, bsrc, bsz, (size_t)2 * n, &battr, &aidx, 1, stream) == cudaSuccess);
                sched_delta_check<<<n, 128, 0, stream>>>(e->obs.data + (size_t)start * OBS_SIZE, vec->dl_vobs[s], e->action_mask.data + (size_t)start * mask, vec->dl_vmask[s], n, OBS_SIZE, (int)mask, vec->dl_dbad);
            }
            cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
        } else if (vec->sched_zero_copy == 4) { /* delta staging: records of ring positions [fpos, fpos + n) are one contiguous arena range */
            for (int r = 0; r < n; r++) { int g = idx[r]; tt[r] = wslot * H + es->agent[g].t; srew[r] = vec->rewards[g]; sterm[r] = vec->terminals[g]; }
            for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; srew[r] = 0; sterm[r] = 0; }
            int cap = es->infer.cap, last = (fpos + n - 1) % cap; long acap = vec->dl_arena_cap, off0 = es->a_off[fpos];
            long total = (es->a_off[last] + es->a_len[last] - off0 + acap) % acap; if (total == 0) total = acap;
            int* hoff = vec->dl_hoff[s];
            for (int r = 0; r < n; r++) hoff[r] = (int)((es->a_off[(fpos + r) % cap] - off0 + acap) % acap);
            long t1 = total < acap - off0 ? total : acap - off0;
            cudaMemcpyAsync(vec->dl_dbuf[s], vec->dl_arena + off0, t1, cudaMemcpyHostToDevice, stream);
            if (total > t1) cudaMemcpyAsync(vec->dl_dbuf[s] + t1, vec->dl_arena, total - t1, cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(vec->dl_doff[s], hoff, n * sizeof(int), cudaMemcpyHostToDevice, stream);
            sched_delta_apply<<<n, 128, 0, stream>>>(vec->dl_dbuf[s], vec->dl_doff[s], vec->dl_rows, vec->dl_row, vec->dl_obsp, OBS_SIZE, (int)mask,
                e->obs.data + (size_t)start * OBS_SIZE, e->action_mask.data + (size_t)start * mask);
            __atomic_fetch_add(&vec->dl_bytes, (unsigned long long)total, __ATOMIC_RELAXED); __atomic_fetch_add(&vec->dl_nrows, (unsigned long long)n, __ATOMIC_RELAXED);
            if (vec->dl_verify) { /* full rows the scattered way into a side buffer, compared on the device */
                for (int r = 0; r < n; r++) { int g = idx[r];
                    bdst[2 * r] = vec->dl_vobs[s] + (size_t)r * OBS_SIZE; bsrc[2 * r] = vec->observations + (size_t)g * OBS_SIZE; bsz[2 * r] = (size_t)OBS_SIZE * sizeof(obs_t);
                    bdst[2 * r + 1] = vec->dl_vmask[s] + (size_t)r * mask; bsrc[2 * r + 1] = vec->action_mask + (size_t)g * mask; bsz[2 * r + 1] = (size_t)mask; }
                size_t aidx = 0;
                assert(cudaMemcpyBatchAsync(bdst, bsrc, bsz, (size_t)2 * n, &battr, &aidx, 1, stream) == cudaSuccess);
                sched_delta_check<<<n, 128, 0, stream>>>(e->obs.data + (size_t)start * OBS_SIZE, vec->dl_vobs[s], e->action_mask.data + (size_t)start * mask, vec->dl_vmask[s], n, OBS_SIZE, (int)mask, vec->dl_dbad);
            }
            cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
        } else if (vec->sched_zero_copy == 3) { /* contiguous staging: rows [fpos, fpos + n) of the ring, at most two copies */
            for (int r = 0; r < n; r++) { int g = idx[r]; tt[r] = wslot * H + es->agent[g].t; srew[r] = vec->rewards[g]; sterm[r] = vec->terminals[g]; }
            for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; srew[r] = 0; sterm[r] = 0; }
            int cap = es->infer.cap, n1 = n < cap - fpos ? n : cap - fpos;
            if (g_pf.on) { /* rows already streamed stay put; copy the rest, then gather ring -> slot on the device */
                pthread_mutex_lock(&g_pf.mu);
                long a = -1;
                zc_nr = 0;
                for (int i = 0; i <= n; i++) { long q = fseq + i; bool need = i < n && g_pf.done[q % cap] != q + 1;
                    if (need && a < 0) a = q;
                    else if (!need && a >= 0) {
                        if (zc_pop) { /* mark as copied; the kernel below reads them after the streamed copies */
                            g_pf.rows_pop += (unsigned long long)(q - a);
                            for (long u = a; u < q; u++) g_pf.done[u % cap] = u + 1;
                            for (long u = a; u < q;) { long p0 = u % cap, m = q - u < cap - p0 ? q - u : cap - p0; assert(zc_nr < 64); zc_runs[zc_nr][0] = p0; zc_runs[zc_nr][1] = m; zc_nr++; u += m; }
                        } else pf_copy(vec, a, q, mask, cap, &g_pf.rows_pop);
                        a = -1; } }
                if (fseq + n > g_pf.seq) g_pf.seq = fseq + n;
                cudaEventRecord(pf_ev, g_pf.st);
                pthread_mutex_unlock(&g_pf.mu);
                if (!zc_small) {
                cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
                cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
                }
                cudaStreamWaitEvent(stream, pf_ev, 0);
                long ob = OBS_SIZE * sizeof(obs_t) / 2, mb = mask / 2;
                for (int z = 0; z < zc_nr; z++) pf_zc_rows<<<64, 256, 0, stream>>>((unsigned short*)g_pf.d_obs, (unsigned short*)g_pf.d_mask, zc_hobs, zc_hmask, zc_runs[z][0], zc_runs[z][1], ob, mb);
                pf_ring_copy<<<160, 256, 0, stream>>>((unsigned short*)(e->obs.data + (size_t)start * OBS_SIZE), (const unsigned short*)(g_pf.d_obs + (size_t)fpos * OBS_SIZE), n1 * ob, (n - n1) * ob, -(long)fpos * ob);
                pf_ring_copy<<<40, 256, 0, stream>>>((unsigned short*)(e->action_mask.data + (size_t)start * mask), (const unsigned short*)(g_pf.d_mask + (size_t)fpos * mask), n1 * mb, (n - n1) * mb, -(long)fpos * mb);
            } else {
            cudaMemcpyAsync(e->obs.data + (size_t)start * OBS_SIZE, vec->stg_obs + (size_t)fpos * OBS_SIZE, (size_t)n1 * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(e->action_mask.data + (size_t)start * mask, vec->stg_mask + (size_t)fpos * mask, (size_t)n1 * mask, cudaMemcpyHostToDevice, stream);
            if (n > n1) {
                cudaMemcpyAsync(e->obs.data + (size_t)(start + n1) * OBS_SIZE, vec->stg_obs, (size_t)(n - n1) * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, stream);
                cudaMemcpyAsync(e->action_mask.data + (size_t)(start + n1) * mask, vec->stg_mask, (size_t)(n - n1) * mask, cudaMemcpyHostToDevice, stream);
            }
            if (dup_h2d) { /* PUF_SCHED_DUP_H2D: the same staging rows again into scratch, prices the input copy without changing data */
                cudaMemcpyAsync(dup_obs, vec->stg_obs + (size_t)fpos * OBS_SIZE, (size_t)n1 * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, stream);
                cudaMemcpyAsync(dup_mask, vec->stg_mask + (size_t)fpos * mask, (size_t)n1 * mask, cudaMemcpyHostToDevice, stream);
                if (n > n1) { cudaMemcpyAsync(dup_obs + (size_t)n1 * OBS_SIZE, vec->stg_obs, (size_t)(n - n1) * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, stream);
                    cudaMemcpyAsync(dup_mask + (size_t)n1 * mask, vec->stg_mask, (size_t)(n - n1) * mask, cudaMemcpyHostToDevice, stream); }
            }
            if (!zc_small) {
            cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
            }
            }
        } else if (vec->sched_zero_copy == 2) {
            for (int r = 0; r < n; r++) { int g = idx[r]; tt[r] = wslot * H + es->agent[g].t; srew[r] = vec->rewards[g]; sterm[r] = vec->terminals[g];
                bdst[2 * r] = e->obs.data + (size_t)(start + r) * OBS_SIZE; bsrc[2 * r] = vec->observations + (size_t)g * OBS_SIZE; bsz[2 * r] = (size_t)OBS_SIZE * sizeof(obs_t);
                bdst[2 * r + 1] = e->action_mask.data + (size_t)(start + r) * mask; bsrc[2 * r + 1] = vec->action_mask + (size_t)g * mask; bsz[2 * r + 1] = (size_t)mask; }
            for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; srew[r] = 0; sterm[r] = 0; }
            size_t aidx = 0;
            assert(cudaMemcpyBatchAsync(bdst, bsrc, bsz, (size_t)2 * n, &battr, &aidx, 1, stream) == cudaSuccess && "cudaMemcpyBatchAsync failed");
            cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
            cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
        } else if (vec->sched_zero_copy) {
            for (int r = 0; r < n; r++) tt[r] = wslot * H + es->agent[idx[r]].t;
            for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; }
        } else {
        for (int r = 0; r < n; r++) { int g = idx[r];
            memcpy(sobs + (size_t)r * OBS_SIZE, vec->observations + (size_t)g * OBS_SIZE, OBS_SIZE * sizeof(obs_t));
            srew[r] = vec->rewards[g]; sterm[r] = vec->terminals[g];
            memcpy(smask + (size_t)r * mask, vec->action_mask + (size_t)g * mask, mask);
            tt[r] = wslot * H + es->agent[g].t; }
        for (int r = n; r < R; r++) { idx[r] = -1; tt[r] = wslot * H; srew[r] = 0; sterm[r] = 0; }
        cudaMemcpyAsync(e->obs.data + (size_t)start * OBS_SIZE, sobs, (size_t)R * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, stream);
        cudaMemcpyAsync(e->rewards.data + start, srew, R * sizeof(float), cudaMemcpyHostToDevice, stream);
        cudaMemcpyAsync(e->terminals.data + start, sterm, R * sizeof(float), cudaMemcpyHostToDevice, stream);
        cudaMemcpyAsync(e->action_mask.data + (size_t)start * mask, smask, (size_t)R * mask, cudaMemcpyHostToDevice, stream);
        }
        }
        if (zc_small) sched_small_in<<<8, 128, 0, stream>>>(e->rewards.data + start, e->terminals.data + start, vec->d_idx[s], vec->d_tt[s], zc_rew, zc_term, zc_idx, zc_tt, R);
        else {
        cudaMemcpyAsync(vec->d_idx[s], idx, R * sizeof(int), cudaMemcpyHostToDevice, stream);
        cudaMemcpyAsync(vec->d_tt[s], tt, R * sizeof(int), cudaMemcpyHostToDevice, stream);
        }
        double f0 = es_now();
#ifdef PUFFER_NETHACK
        if (tables_ext && table_epoch != p->actor_param_version) { /* vocabulary tables depend only on the rollout's weights: once per rollout start, outside the graph */
            Policy* pol = &p->policies[0]; Weights* w = (!pol->frozen && p->hypers.async) ? &p->actor_weights : &pol->weights;
            nethack_encoder_refresh_tables(w->encoder, pol->buf_acts[s].encoder, stream); table_epoch = p->actor_param_version;
        }
#endif
        if (!graph) {
            assert(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal) == cudaSuccess);
            sched_forward_body(p, s, stream);
            cudaGraph_t g; assert(cudaStreamEndCapture(stream, &g) == cudaSuccess);
            if (getenv("PUF_SCHED_GRAPH_INFO")) { size_t nn = 0; cudaGraphGetNodes(g, NULL, &nn); fprintf(stderr, "SCHED_GRAPH slot=%d nodes=%zu\n", s, nn); }
            if (getenv("PUF_DL_PROBE")) {
                size_t nn = 0; cudaGraphGetNodes(g, NULL, &nn); cudaGraphNode_t* nodes = (cudaGraphNode_t*)malloc(nn * sizeof(cudaGraphNode_t)); cudaGraphGetNodes(g, nodes, &nn);
                int cnt[32] = {0}; for (size_t i = 0; i < nn; i++) { cudaGraphNodeType t; cudaGraphNodeGetType(nodes[i], &t); cnt[(int)t & 31]++; } free(nodes);
                cudaGraphExec_t dl; cudaError_t e = cudaGraphInstantiateWithFlags(&dl, g, cudaGraphInstantiateFlagDeviceLaunch);
                fprintf(stderr, "DL_PROBE slot=%d nodes=%zu kernel=%d memcpy=%d memset=%d host=%d evrec=%d evwait=%d alloc=%d free=%d empty=%d device_launch_instantiate=%s\n", s, nn,
                    cnt[cudaGraphNodeTypeKernel], cnt[cudaGraphNodeTypeMemcpy], cnt[cudaGraphNodeTypeMemset], cnt[cudaGraphNodeTypeHost], cnt[cudaGraphNodeTypeEventRecord],
                    cnt[cudaGraphNodeTypeWaitEvent], cnt[cudaGraphNodeTypeMemAlloc], cnt[cudaGraphNodeTypeMemFree], cnt[cudaGraphNodeTypeEmpty], cudaGetErrorString(e));
                if (e == cudaSuccess) { fprintf(stderr, "DL_PROBE slot=%d upload=%s\n", s, cudaGetErrorString(cudaGraphUpload(dl, stream))); cudaStreamSynchronize(stream); cudaGraphExecDestroy(dl); }
                cudaGetLastError();
                if (e != cudaSuccess && s == 0) for (size_t i = 0; i < nn; i++) { /* bisect: which single node blocks device launch */
                    cudaGraph_t c; cudaGraphClone(&c, g); size_t cn = nn; cudaGraphNode_t* cnodes = (cudaGraphNode_t*)malloc(nn * sizeof(cudaGraphNode_t)); cudaGraphGetNodes(c, cnodes, &cn);
                    cudaGraphNodeType t; cudaGraphNodeGetType(cnodes[i], &t); cudaGraphDestroyNode(cnodes[i]); free(cnodes);
                    cudaGraphExec_t x; cudaError_t ex = cudaGraphInstantiateWithFlags(&x, c, cudaGraphInstantiateFlagDeviceLaunch); cudaGetLastError();
                    if (ex == cudaSuccess) { fprintf(stderr, "DL_PROBE without node %zu (type %d) instantiates\n", i, (int)t); cudaGraphExecDestroy(x); }
                    cudaGraphDestroy(c);
                }
                if (s == 0) { cudaGraphNode_t* all = (cudaGraphNode_t*)malloc(nn * sizeof(cudaGraphNode_t)); size_t an = nn; cudaGraphGetNodes(g, all, &an);
                    for (size_t i = 0; i < an; i++) { cudaGraphNodeType t; cudaGraphNodeGetType(all[i], &t); if (t != cudaGraphNodeTypeMemcpy) continue;
                        cudaMemcpy3DParms mp = {}; cudaGraphMemcpyNodeGetParams(all[i], &mp); cudaPointerAttributes sa = {}, da = {};
                        cudaPointerGetAttributes(&sa, mp.srcPtr.ptr); cudaPointerGetAttributes(&da, mp.dstPtr.ptr); cudaGetLastError();
                        fprintf(stderr, "DL_PROBE memcpy node %zu kind=%d bytes=%zu src_type=%d dst_type=%d srcArray=%p dstArray=%p\n", i, (int)mp.kind, mp.extent.width, (int)sa.type, (int)da.type, (void*)mp.srcArray, (void*)mp.dstArray); }
                    free(all); }
            }
            assert(cudaGraphInstantiate(&graph, g, 0) == cudaSuccess); cudaGraphDestroy(g);
        }
        bool pi_test = g_pi.on && g_pi.test_every > 0 && n > 0 && vec->sched_forwards[s] % g_pi.test_every == 0;
        if (pi_test) pi_snapshot_kernel<<<64, 256, 0, stream>>>(g_pi.snap_st[s], g_pi.snap_rng[s], p->sched_state, p->sched_rng, vec->d_idx[s], n, R);
        assert(cudaGraphLaunch(graph, stream) == cudaSuccess && "sched graph launch failed");
        if (zc_act) sched_act_out<<<8, 256, 0, stream>>>(zc_hact, e->actions.data + (size_t)start * NUM_ATNS, n * NUM_ATNS);
        else if (g_early_act <= 0) cudaMemcpyAsync(sact, e->actions.data + (size_t)start * NUM_ATNS, (size_t)R * NUM_ATNS * sizeof(float), cudaMemcpyDeviceToHost, stream);
        if (fwd_poll) {
            cudaEvent_t wait_ev = g_early_act > 0 ? g_act_ev[s] : fwd_ev;
            if (g_early_act <= 0) assert(cudaEventRecord(fwd_ev, stream) == cudaSuccess);
            cudaError_t q; while ((q = cudaEventQuery(wait_ev)) == cudaErrorNotReady) { DL_FLUSH(); if (g_pf.on) pf_stream(vec, es, mask); if (fwd_poll == 1) sched_tpause(slot_tpause_cycles); else for (int i = 0; i < 16; i++) _mm_pause(); }
            assert(q == cudaSuccess);
        } else assert(cudaStreamSynchronize(stream) == cudaSuccess);
        if (pi_test) { /* shadow: recompute these rows with the persistent-kernel forward and compare every stage */
            pthread_mutex_lock(&g_pi_mu);
            Policy* pol = &p->policies[0]; Weights* w = (!pol->frozen && p->hypers.async) ? &p->actor_weights : &pol->weights;
            if (g_pi.packed_version != p->actor_param_version) { pi_pack_all(stream); g_pi.packed_version = p->actor_param_version; }
            NethackEncoderActivations* ea = (NethackEncoderActivations*)pol->buf_acts[s].encoder;
            PiWeights W = g_pi.W; W.e_eff = ea->e_eff.data; W.inv_T = ea->inv_T.data; W.invt_T = ea->invt_T.data;
            W.locc_lut = nh_locc_lut_dev; W.terrc_lut = nh_terrc_lut_dev; W.secband_lut = nh_secband_lut_dev; W.haz_lut = nh_haz_lut_dev;
            StepRecord rec = record_view(p->step_rollouts, 0, start, R);
            PiTest T; T.obs = (const unsigned char*)e->obs.data + (size_t)start * OBS_SIZE; T.mask = e->action_mask.data + (size_t)start * mask;
            T.rew = e->rewards.data + start; T.term = e->terminals.data + start; T.snap_st = g_pi.snap_st[s]; T.snap_rng = g_pi.snap_rng[s];
            T.idx = vec->d_idx[s]; T.n = n; T.R = R; T.ref_concat = ea->concat.data; T.ref_enc = ea->out.data;
            T.ref_gru = ((MinGRUActivations*)pol->buf_acts[s].network)->out.data; T.ref_dec = ((NethackDecoderActivations*)pol->buf_acts[s].decoder)->out.data;
            for (int l = 0; l < g_pi.W.L; l++) T.ref_comb[l] = ((MinGRUActivations*)pol->buf_acts[s].network)->combined[l].data;
            T.ref_lp = rec.lp; T.ref_val = rec.val; T.ref_act = rec.actions; T.ref_state = p->sched_state.data; T.A = p->hypers.total_agents; T.stats = g_pi.stats; T.zero_state = getenv("PUF_PINFER_ZEROSTATE") ? 1 : 0;
            (void)w;
            pinfer_test_kernel<<<g_pi.G, PI_NW * 32, 0, stream>>>(W, g_pi.B, T);
            assert(cudaStreamSynchronize(stream) == cudaSuccess && "pinfer test failed");
            static int pi_dumped = 0;
            if (getenv("PUF_PINFER_DUMP") && !pi_dumped && (getenv("PUF_PINFER_DUMP_BURST") ? (n == R && g_pi.tests > 50) : g_pi.tests == (getenv("PUF_PINFER_DUMP_AT") ? atol(getenv("PUF_PINFER_DUMP_AT")) : 3))) {
                pi_dumped = 1; /* one forward's minGRU inputs/outputs for offline checks */
                const char* dir = getenv("PUF_PINFER_DUMP"); char path[512]; int L = g_pi.W.L, H = g_pi.W.H;
                auto dump = [&](const char* name, const void* src, size_t bytes) { std::vector<char> h(bytes); cudaMemcpy(h.data(), src, bytes, cudaMemcpyDeviceToHost);
                    snprintf(path, sizeof path, "%s/%s.bin", dir, name); FILE* f = fopen(path, "wb"); fwrite(h.data(), 1, bytes, f); fclose(f); };
                dump("snap_st", g_pi.snap_st[s], (size_t)L * R * H * 2); dump("ref_enc", T.ref_enc, (size_t)n * H * 2); dump("term", T.term, (size_t)n * 4);
                for (int l = 0; l < L; l++) { char nm[32]; snprintf(nm, sizeof nm, "ref_comb%d", l); dump(nm, T.ref_comb[l], (size_t)n * 3 * H * 2);
                    snprintf(nm, sizeof nm, "w%d", l); dump(nm, ((MinGRUWeights*)w->network)->weights[l].data, (size_t)3 * H * H * 2); }
                dump("ref_gru", T.ref_gru, (size_t)n * H * 2);
                if (p->rollouts.initial_states.data) dump("init_states", p->rollouts.initial_states.data, (size_t)numel(p->rollouts.initial_states.shape) * 2);
                dump("tt", vec->d_tt[s], (size_t)n * 4);
                { char nm[64]; snprintf(nm, sizeof nm, "init_shape_%ld_%ld_%ld_%ld", (long)p->rollouts.initial_states.shape[0], (long)p->rollouts.initial_states.shape[1], (long)p->rollouts.initial_states.shape[2], (long)p->rollouts.initial_states.shape[3]); dump(nm, T.term, 4); } dump("ref_state_new", p->sched_state.data, (size_t)L * p->hypers.total_agents * H * 2);
                std::vector<int> hidx(n); cudaMemcpy(hidx.data(), vec->d_idx[s], n * 4, cudaMemcpyDeviceToHost);
                snprintf(path, sizeof path, "%s/meta.txt", dir); FILE* f = fopen(path, "w"); fprintf(f, "%d %d %d %d %d\n", n, R, L, H, p->hypers.total_agents);
                for (int i = 0; i < n; i++) fprintf(f, "%d\n", hidx[i]); fclose(f);
                fprintf(stderr, "PINFER_DUMP %s n=%d\n", dir, n);
            }
            if (++g_pi.tests % 64 == 0) pinfer_report(vec->sched_forwards[s]);
            pthread_mutex_unlock(&g_pi_mu);
        }
        if (g_sched_dump && vec->sched_forwards[s] < 64) { /* numerics probe: logprob/value of the first 64 forwards per slot */
            StepRecord sv = record_view(p->step_rollouts, 0, start, R);
            precision_t* hl = (precision_t*)malloc(2 * R * sizeof(precision_t));
            cudaMemcpy(hl, sv.lp, R * sizeof(precision_t), cudaMemcpyDeviceToHost); cudaMemcpy(hl + R, sv.val, R * sizeof(precision_t), cudaMemcpyDeviceToHost);
            char path[512]; snprintf(path, sizeof path, "%s.slot%d", g_sched_dump, s); FILE* df = fopen(path, "a");
            for (int r = 0; r < n; r++) fprintf(df, "%ld %d %d %d %.6g %.6g\n", vec->sched_forwards[s], r, idx[r], tt[r], (double)to_float(hl[r]), (double)to_float(hl[R + r]));
            fclose(df); free(hl);
        }
        double dt = es_now() - f0; fwd_ewma = 0.9 * fwd_ewma + 0.1 * dt; vec->sched_fwd_sum[s] += dt;
        for (int r = 0; r < n; r++) memcpy(vec->actions + (size_t)idx[r] * NUM_ATNS, sact + (size_t)r * NUM_ATNS, NUM_ATNS * sizeof(float));
        if ((vec->sched_zero_copy == 3 || vec->sched_zero_copy == 5) && es->lf) es_release_lf(es, fpos, n);
        else if (vec->sched_zero_copy >= 3) es_infer_release(es, fpos, n); /* this forward's staged rows / records have been read */
        if (dl_s > 0) { assert(dl_t - dl_h < DLQ); memcpy(dl_ids + (size_t)(dl_t % DLQ) * R, idx, n * sizeof(int)); dl_n[dl_t % DLQ] = n; dl_due[dl_t % DLQ] = es_now() + dl_s; dl_t++; }
        else es_actions_back(es, idx, n);
        vec->sched_forwards[s]++; vec->sched_rows[s] += n;
    }
}
#undef DL_FLUSH
static void env_restart(PuffeRL* p);
static int g_stage_nt; /* PUF_SCHED_STAGE_NT: staging rows are only read by DMA, so write them around the cache */
static inline void sched_nt_copy(void* dst, const void* src, size_t n) {
    unsigned char* d = (unsigned char*)dst; const unsigned char* s = (const unsigned char*)src;
    size_t h = (16 - ((uintptr_t)d & 15)) & 15; if (h > n) h = n;
    memcpy(d, s, h); d += h; s += h; n -= h;
    for (; n >= 16; n -= 16, d += 16, s += 16) _mm_stream_si128((__m128i*)d, _mm_loadu_si128((const __m128i*)s));
    memcpy(d, s, n);
}
static void sched_stage_row(void* ctx, int a, int pos) { /* worker, right after stepping agent a: its observation is hot in this core's cache */
    VecEnv* vec = ((PuffeRL*)ctx)->vec; long mask = vec->mask_size;
    if (g_stage_nt) {
        sched_nt_copy(vec->stg_obs + (size_t)pos * OBS_SIZE, vec->observations + (size_t)a * OBS_SIZE, OBS_SIZE * sizeof(obs_t));
        sched_nt_copy(vec->stg_mask + (size_t)pos * mask, vec->action_mask + (size_t)a * mask, mask);
        _mm_sfence(); /* streamed rows are visible before the ready flag */
        return;
    }
    memcpy(vec->stg_obs + (size_t)pos * OBS_SIZE, vec->observations + (size_t)a * OBS_SIZE, OBS_SIZE * sizeof(obs_t));
    memcpy(vec->stg_mask + (size_t)pos * mask, vec->action_mask + (size_t)a * mask, mask);
}
/* delta staging: the record of agent a = changed 32-byte blocks of [obs padded | mask padded] against the host shadow */
static __thread unsigned char *dl_tls_cur = NULL, *dl_tls_rec = NULL;
static int sched_delta_size(void* ctx, int a) {
    VecEnv* vec = ((PuffeRL*)ctx)->vec; long mask = vec->mask_size; int row = vec->dl_row, obsp = vec->dl_obsp;
    if (!dl_tls_cur) { dl_tls_cur = (unsigned char*)aligned_alloc(64, row); dl_tls_rec = (unsigned char*)aligned_alloc(64, vec->dl_maxrec); memset(dl_tls_cur, 0, row); }
    unsigned char* cur = dl_tls_cur; unsigned char* prev = vec->dl_prev + (size_t)a * row;
    memcpy(cur, vec->observations + (size_t)a * OBS_SIZE, OBS_SIZE * sizeof(obs_t));
    memcpy(cur + obsp, vec->action_mask + (size_t)a * mask, mask);
    unsigned char* e = dl_tls_rec + 8; int k = 0;
    for (int b = 0; b < vec->dl_nblk; b++) {
        const unsigned long long* c = (const unsigned long long*)(cur + 32 * b); unsigned long long* q = (unsigned long long*)(prev + 32 * b);
        if ((c[0] ^ q[0]) | (c[1] ^ q[1]) | (c[2] ^ q[2]) | (c[3] ^ q[3])) {
            *(unsigned int*)e = (unsigned int)b; memcpy(e + 4, c, 32); q[0] = c[0]; q[1] = c[1]; q[2] = c[2]; q[3] = c[3]; e += 36; k++;
        }
    }
    ((int*)dl_tls_rec)[0] = a; ((int*)dl_tls_rec)[1] = k;
    return 8 + 36 * k;
}
static void sched_delta_put(void* ctx, int pos, long off, int sz) {
    VecEnv* vec = ((PuffeRL*)ctx)->vec; long cap = vec->dl_arena_cap; long n1 = sz < cap - off ? sz : cap - off;
    memcpy(vec->dl_arena + off, dl_tls_rec, n1);
    if (sz > n1) memcpy(vec->dl_arena, dl_tls_rec + n1, sz - n1);
}
/* PUF_SCHED_ZERO_COPY=5: each inference ring position owns a fixed record slot in mapped pinned memory; the worker streams its
   delta record there and the apply kernel reads it over PCIe, so a forward copies nothing but the changed blocks */
static void sched_delta_stage_slot(void* ctx, int a, int pos) {
    VecEnv* vec = ((PuffeRL*)ctx)->vec; int sz = sched_delta_size(ctx, a);
    sched_nt_copy(vec->dl_arena + (size_t)pos * vec->dl_stride, dl_tls_rec, sz); _mm_sfence();
}
__global__ void sched_delta_apply_slots(const unsigned char* slots, long stride, int first, int cap, unsigned char* rows, int row, int obsp, int obs_size, int mask,
                                        obs_t* obs_out, unsigned char* mask_out) {
    int r = blockIdx.x; const unsigned char* rec = slots + (size_t)((first + r) % cap) * stride;
    __shared__ int hdr[2]; if (threadIdx.x < 2) hdr[threadIdx.x] = ((const volatile int*)rec)[threadIdx.x]; __syncthreads();
    int a = hdr[0], k = hdr[1];
    unsigned char* dst = rows + (size_t)a * row;
    for (int i = threadIdx.x; i < k * 9; i += blockDim.x) { /* one 36-byte entry = 9 words: block index, then 8 data words */
        int e = i / 9, w = i % 9; if (w == 0) continue;
        const unsigned char* ent = rec + 8 + 36 * e; int b = *(const volatile unsigned int*)ent;
        ((unsigned int*)(dst + 32 * b))[w - 1] = ((const volatile unsigned int*)(ent + 4))[w - 1];
    }
    __syncthreads();
    for (int i = threadIdx.x; i < obs_size; i += blockDim.x) obs_out[(size_t)r * obs_size + i] = dst[i];
    for (int i = threadIdx.x; i < mask; i += blockDim.x) mask_out[(size_t)r * mask + i] = dst[obsp + i];
}
__global__ void sched_delta_apply(const unsigned char* buf, const int* off, unsigned char* rows, int row, int obsp, int obs_size, int mask,
                                  obs_t* obs_out, unsigned char* mask_out) {
    int r = blockIdx.x; const unsigned char* rec = buf + off[r];
    int a = ((const int*)rec)[0], k = ((const int*)rec)[1];
    unsigned char* dst = rows + (size_t)a * row;
    for (int i = threadIdx.x; i < k * 8; i += blockDim.x) {
        const unsigned char* ent = rec + 8 + 36 * (i >> 3); int b = *(const unsigned int*)ent;
        ((unsigned int*)(dst + 32 * b))[i & 7] = ((const unsigned int*)(ent + 4))[i & 7];
    }
    __syncthreads();
    for (int i = threadIdx.x; i < obs_size; i += blockDim.x) obs_out[(size_t)r * obs_size + i] = dst[i];
    for (int i = threadIdx.x; i < mask; i += blockDim.x) mask_out[(size_t)r * mask + i] = dst[obsp + i];
}
__global__ void sched_delta_check(const obs_t* a, const obs_t* b, const unsigned char* am, const unsigned char* bm, int n, int obs_size, int mask, unsigned long long* bad) {
    int r = blockIdx.x; if (r >= n) return; __shared__ int diff; if (threadIdx.x == 0) diff = 0; __syncthreads();
    for (int i = threadIdx.x; i < obs_size; i += blockDim.x) if (a[(size_t)r * obs_size + i] != b[(size_t)r * obs_size + i]) diff = 1;
    for (int i = threadIdx.x; i < mask; i += blockDim.x) if (am[(size_t)r * mask + i] != bm[(size_t)r * mask + i]) diff = 1;
    __syncthreads(); if (threadIdx.x == 0 && diff) atomicAdd(bad, 1ULL);
}
/* PUF_SM_HOG=N: park an idle persistent block (max shared memory, 1024 threads) on N SMs for PUF_SM_HOG_S seconds, to measure what
   reserving SMs for a resident inference kernel costs training. Needs CUDA_MODULE_LOADING=EAGER. */
__global__ void sm_hog_kernel(unsigned long long ns) {
    extern __shared__ unsigned char hog_smem[]; unsigned long long t0; asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t0));
    if (threadIdx.x == 0) hog_smem[0] = 1;
    for (;;) { unsigned long long t; asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t)); if (t - t0 > ns) break; __nanosleep(2000); }
}
static void sm_hog_launch() {
    int n = getenv("PUF_SM_HOG") ? atoi(getenv("PUF_SM_HOG")) : 0; if (n <= 0) return;
    double s = getenv("PUF_SM_HOG_S") ? atof(getenv("PUF_SM_HOG_S")) : 150.0; int smem = 99 * 1024;
    cudaFuncSetAttribute(sm_hog_kernel, cudaFuncAttributeMaxDynamicSharedMemorySize, smem);
    int lo, hi; cudaDeviceGetStreamPriorityRange(&lo, &hi); cudaStream_t st; cudaStreamCreateWithPriority(&st, cudaStreamNonBlocking, hi);
    sm_hog_kernel<<<n, 1024, smem, st>>>((unsigned long long)(s * 1e9));
    fprintf(stderr, "SM_HOG blocks=%d seconds=%.0f launch=%s\n", n, s, cudaGetErrorString(cudaGetLastError()));
}
/* PUF_GREEN_SM=N: inference slot streams live in an N-SM green context; graphs captured on them stay on those SMs */
static CUgreenCtx g_green_rest, g_green_inf;
static void green_streams(cudaStream_t* streams, int n, int nsm, cudaAccessPolicyWindow win) {
    CUdevice dev; CUdevResource all, grp, rest; unsigned ng = 1; CUdevResourceDesc d, dr; CUgreenCtx gc;
    assert(cuCtxGetDevice(&dev) == CUDA_SUCCESS && cuDeviceGetDevResource(dev, &all, CU_DEV_RESOURCE_TYPE_SM) == CUDA_SUCCESS);
    assert(cuDevSmResourceSplitByCount(&grp, &ng, &all, &rest, 0, nsm) == CUDA_SUCCESS && ng == 1);
    assert(cuDevResourceGenerateDesc(&d, &grp, 1) == CUDA_SUCCESS && cuGreenCtxCreate(&gc, d, dev, CU_GREEN_CTX_DEFAULT_STREAM) == CUDA_SUCCESS);
    assert(cuDevResourceGenerateDesc(&dr, &rest, 1) == CUDA_SUCCESS && cuGreenCtxCreate(&g_green_rest, dr, dev, CU_GREEN_CTX_DEFAULT_STREAM) == CUDA_SUCCESS);
    g_green_inf = gc;
    int infer = getenv("PUF_GREEN_INFER") ? atoi(getenv("PUF_GREEN_INFER")) : 1; /* 0: inference keeps every SM; only the learner is confined */
    for (int i = 0; i < n && infer; i++) {
        int pri = 0; cudaStreamGetPriority(streams[i], &pri); cudaStreamDestroy(streams[i]);
        CUstream s; assert(cuGreenCtxStreamCreate(&s, gc, CU_STREAM_NON_BLOCKING, pri) == CUDA_SUCCESS); streams[i] = (cudaStream_t)s;
        if (win.num_bytes) { cudaStreamAttrValue a = {}; a.accessPolicyWindow = win; assert(cudaStreamSetAttribute(streams[i], cudaStreamAttributeAccessPolicyWindow, &a) == cudaSuccess); }
    }
    int pri = 0; cudaStreamGetPriority(streams[0], &pri);
    fprintf(stderr, "GREEN inference SMs=%u rest=%u streams=%d priority=%d\n", grp.sm.smCount, rest.sm.smCount, n, pri);
}
/* PUF_GREEN_TRAIN=1: learner streams move to the remaining SMs so training never occupies the inference partition */
static void green_train(PuffeRL* p) {
    cudaDeviceSynchronize(); CUstream s;
    assert(cuGreenCtxStreamCreate(&s, g_green_rest, CU_STREAM_NON_BLOCKING, 0) == CUDA_SUCCESS); p->train_stream = (cudaStream_t)s; cublas_init_stream(p->train_stream);
    assert(cuGreenCtxStreamCreate(&s, g_green_rest, CU_STREAM_NON_BLOCKING, 0) == CUDA_SUCCESS); g_dw_stream = (cudaStream_t)s; cublas_init_stream(g_dw_stream);
    fprintf(stderr, "GREEN train streams on the remaining SMs\n");
}
/* PUF_INTERFERE=spin|dram|l2|storm|storm96 with PUF_GREEN_SM: a synthetic co-runner on the remaining SMs, to find which shared
   resource slows the forward (compute only / DRAM bandwidth / L2 capacity / kernel dispatch) */
__device__ __forceinline__ unsigned long long itf_now() { unsigned long long t; asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t)); return t; }
__global__ void itf_spin(unsigned long long ns, float* sink) {
    float a = threadIdx.x, b = 1.0001f; unsigned long long t0 = itf_now();
    while (itf_now() - t0 < ns) for (int i = 0; i < 256; i++) a = a * b + 1e-7f;
    if (a == 12345.f) *sink = a;
}
__global__ void itf_dram(unsigned long long ns, float4* buf, long n) {
    long h = n / 2, i0 = (long)blockIdx.x * blockDim.x + threadIdx.x, st = (long)gridDim.x * blockDim.x; unsigned long long t0 = itf_now();
    while (itf_now() - t0 < ns) for (long i = i0; i < h; i += st) buf[h + i] = buf[i];
}
__global__ void itf_l2(unsigned long long ns, const unsigned* buf, long n, unsigned* sink) {
    unsigned x = blockIdx.x * 1024 + threadIdx.x + 1, acc = 0; unsigned long long t0 = itf_now();
    while (itf_now() - t0 < ns) for (int i = 0; i < 64; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; acc += __ldcg(buf + (x % (unsigned)n) / 32 * 32); }
    if (acc == 7u) *sink = acc;
}
__global__ void itf_tiny(int* c) { if (threadIdx.x == 0) atomicAdd(c, 1); }
__global__ void itf_small(float* buf, int iters) {
    float a = buf[blockIdx.x * blockDim.x + threadIdx.x];
    for (int i = 0; i < iters; i++) a = a * 1.0001f + 1e-7f;
    buf[blockIdx.x * blockDim.x + threadIdx.x] = a;
}
static void* itf_main(void* arg) {
    PuffeRL* p = (PuffeRL*)arg; const char* type = getenv("PUF_INTERFERE"); CUstream cs; cudaSetDevice(p->hypers.gpu_id);
    int in_train = getenv("PUF_INTERFERE_PHASE") && !strcmp(getenv("PUF_INTERFERE_PHASE"), "train"); /* train: on the inference SMs while the PPO update runs */
    CUgreenCtx home = in_train ? g_green_inf : g_green_rest;
    assert(cuGreenCtxStreamCreate(&cs, home, CU_STREAM_NON_BLOCKING, 0) == CUDA_SUCCESS); cudaStream_t st = (cudaStream_t)cs;
    int nsm = 0; CUdevResource r; assert(cuGreenCtxGetDevResource(home, &r, CU_DEV_RESOURCE_TYPE_SM) == CUDA_SUCCESS); nsm = r.sm.smCount;
    void* buf; size_t bytes = (size_t)1 << 30; assert(cudaMalloc(&buf, bytes) == cudaSuccess); cudaMemset(buf, 0, bytes); int* cnt; cudaMalloc(&cnt, 64);
    cudaGraphExec_t ge = NULL;
    if (!strcmp(type, "storm") || !strcmp(type, "storm96")) {
        cudaGraph_t g; assert(cudaStreamBeginCapture(st, cudaStreamCaptureModeThreadLocal) == cudaSuccess);
        for (int k = 0; k < 256; k++) { if (!strcmp(type, "storm")) itf_tiny<<<1, 32, 0, st>>>(cnt); else itf_small<<<nsm, 128, 0, st>>>((float*)buf, 2000); }
        assert(cudaStreamEndCapture(st, &g) == cudaSuccess); assert(cudaGraphInstantiate(&ge, g, 0) == cudaSuccess);
    }
    fprintf(stderr, "INTERFERE type=%s sms=%d phase=%s\n", type, nsm, in_train ? "train" : "rollout");
    unsigned long long ns = 500000ULL; long iters = 0;
    while (!__atomic_load_n(&p->vec->shutdown, __ATOMIC_SEQ_CST)) {
        EnvSched* es = p->vec->sched; /* only while a rollout segment runs, so the PPO update is untouched */
        int run = es && __atomic_load_n(&es->running, __ATOMIC_ACQUIRE);
        if (!es || run == in_train) { struct timespec ts = {0, 50000}; nanosleep(&ts, NULL); continue; }
        if (!strcmp(type, "spin")) itf_spin<<<nsm * 4, 256, 0, st>>>(ns, (float*)buf);
        else if (!strncmp(type, "dram", 4)) itf_dram<<<(type[4] ? atoi(type + 4) : nsm) * 4, 256, 0, st>>>(ns, (float4*)buf, (long)(bytes / sizeof(float4)));
        else if (!strcmp(type, "l2")) itf_l2<<<nsm * 4, 256, 0, st>>>(ns, (const unsigned*)buf, (long)((256L << 20) / sizeof(unsigned)), (unsigned*)cnt);
        else if (!strncmp(type, "l2fit", 5)) itf_l2<<<nsm * 4, 256, 0, st>>>(ns, (const unsigned*)buf, (long)(((long)(type[5] ? atoi(type + 5) : 32) << 20) / sizeof(unsigned)), (unsigned*)cnt);
        else cudaGraphLaunch(ge, st);
        if (cudaStreamSynchronize(st) != cudaSuccess) break;
        iters++;
    }
    fprintf(stderr, "INTERFERE done iters=%ld\n", iters);
    return NULL;
}
static void sched_setup(PuffeRL* p) {
    sm_hog_launch();
    if (getenv("PUF_INTERFERE")) { assert(g_green_rest && "PUF_INTERFERE needs PUF_GREEN_SM"); pthread_t t; pthread_create(&t, NULL, itf_main, p); pthread_detach(t); }
    VecEnv* vec = p->vec; Hypers* h = &p->hypers;
    assert(vec->size == vec->total_agents && "PUF_SCHED assumes one agent per env");
    assert(p->num_policies == 1 && "PUF_SCHED: single policy only");
    env_restart(p);
    int workers = getenv("PUF_POOL_WORKERS") ? atoi(getenv("PUF_POOL_WORKERS")) : 24;
    int pin = getenv("PUF_CPU_AFFINITY") ? atoi(getenv("PUF_CPU_AFFINITY")) : 0;
    vec->sched_slots = getenv("PUF_SCHED_SLOTS") ? atoi(getenv("PUF_SCHED_SLOTS")) : (vec->buffers < 4 ? vec->buffers : 4);
    assert(vec->sched_slots >= 1 && vec->sched_slots <= vec->buffers);
    vec->sched_window = getenv("PUF_SCHED_WINDOW_US") ? atof(getenv("PUF_SCHED_WINDOW_US")) * 1e-6 : 0.0;
    vec->sched_zero_copy = getenv("PUF_SCHED_ZERO_COPY") ? atoi(getenv("PUF_SCHED_ZERO_COPY")) : 1;
    if (vec->sched_zero_copy) {
        assert(OBS_SIZE % 2 == 0 && sizeof(obs_t) == 1 && "zero-copy gather copies 2-byte units");
        fprintf(stderr, "SCHED zero-copy gather: OBS_SIZE=%d mask=%d\n", (int)OBS_SIZE, vec->mask_size);
        assert(cudaHostGetDevicePointer((void**)&vec->dh_obs, vec->observations, 0) == cudaSuccess);
        assert(cudaHostGetDevicePointer((void**)&vec->dh_rew, vec->rewards, 0) == cudaSuccess);
        assert(cudaHostGetDevicePointer((void**)&vec->dh_term, vec->terminals, 0) == cudaSuccess);
        assert(cudaHostGetDevicePointer((void**)&vec->dh_mask, vec->action_mask, 0) == cudaSuccess);
    }
    int R = vec->agents_per_buf, A = vec->total_agents;
    Prec* st0 = &p->policies[0].buffer_states[0]; int L = (int)st0->shape[0], Hh = (int)st0->shape[2];
    p->sched_state = {.shape = {L, A, Hh}};
    assert(cudaMalloc((void**)&p->sched_state.data, (size_t)L * A * Hh * sizeof(precision_t)) == cudaSuccess);
    cudaMemset(p->sched_state.data, 0, (size_t)L * A * Hh * sizeof(precision_t));
    assert(cudaMalloc((void**)&p->sched_rng, (size_t)A * sizeof(curandStatePhilox4_32_10_t)) == cudaSuccess);
    int ref = getenv("PUF_BENCH_REFERENCE_AGENTS") ? atoi(getenv("PUF_BENCH_REFERENCE_AGENTS")) : 0;
    for (int i = 0; i < vec->buffers; i++)
        rng_init<<<grid_size(R), BLOCK_SIZE>>>(p->sched_rng + (size_t)i * R, p->seed + (ref ? 0 : i), R, i * R, ref); /* same per-agent streams as the pool's rng_states[i][row] */
    int S = vec->sched_slots; long mask = vec->mask_size;
    vec->st_obs = (obs_t**)calloc(S, sizeof(obs_t*)); vec->st_rew = (float**)calloc(S, sizeof(float*)); vec->st_term = (float**)calloc(S, sizeof(float*));
    vec->st_act = (float**)calloc(S, sizeof(float*)); vec->st_mask = (unsigned char**)calloc(S, sizeof(unsigned char*));
    vec->st_idx = (int**)calloc(S, sizeof(int*)); vec->st_tt = (int**)calloc(S, sizeof(int*)); vec->d_idx = (int**)calloc(S, sizeof(int*)); vec->d_tt = (int**)calloc(S, sizeof(int*));
    vec->sched_forwards = (long*)calloc(S, sizeof(long)); vec->sched_rows = (long*)calloc(S, sizeof(long)); vec->sched_fwd_sum = (double*)calloc(S, sizeof(double));
    for (int s = 0; s < S; s++) {
        assert(cudaHostAlloc((void**)&vec->st_obs[s], (size_t)R * OBS_SIZE * sizeof(obs_t), cudaHostAllocPortable) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->st_rew[s], R * sizeof(float), cudaHostAllocPortable) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->st_term[s], R * sizeof(float), cudaHostAllocPortable) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->st_act[s], (size_t)R * NUM_ATNS * sizeof(float), cudaHostAllocPortable) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->st_mask[s], (size_t)R * mask, cudaHostAllocPortable) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->st_idx[s], R * sizeof(int), cudaHostAllocPortable) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->st_tt[s], R * sizeof(int), cudaHostAllocPortable) == cudaSuccess);
        assert(cudaMalloc((void**)&vec->d_idx[s], R * sizeof(int)) == cudaSuccess);
        assert(cudaMalloc((void**)&vec->d_tt[s], R * sizeof(int)) == cudaSuccess);
    }
    if (const char* dir = getenv("PUF_ACTION_REPLAY")) {
        for (int b = 0; b < 4; b++) {
            char path[4096]; snprintf(path, sizeof(path), "%s/buf%d.bin", dir, b);
            int fd = open(path, O_RDONLY); assert(fd >= 0); struct stat st; assert(fstat(fd, &st) == 0);
            vec->replay_size = st.st_size;
            vec->replay[b] = (const unsigned char*)mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE | MAP_POPULATE, fd, 0);
            assert(vec->replay[b] != MAP_FAILED); close(fd);
        }
    }
    vec->sched = es_create(workers, A, h->horizon, sched_env_step, p, pin);
    if (vec->sched_zero_copy != 3 && vec->sched_zero_copy != 5) vec->sched->lf = 0; /* lock-free staging needs fixed per-position rows / slots */
    if (getenv("PUF_PINFER_TEST")) { Policy* pol = &p->policies[0]; pinfer_setup(p, (!pol->frozen && p->hypers.async) ? &p->actor_weights : &pol->weights, pol->buf_acts[0].encoder); }
    else if (getenv("PUF_PINFER") && atoi(getenv("PUF_PINFER"))) { Policy* pol = &p->policies[0]; pinfer_setup(p, (!pol->frozen && p->hypers.async) ? &p->actor_weights : &pol->weights, NULL); }
    if (vec->sched_zero_copy == 3) {
        unsigned stg_flags = cudaHostAllocPortable | (getenv("PUF_SCHED_STAGE_WC") && atoi(getenv("PUF_SCHED_STAGE_WC")) ? cudaHostAllocWriteCombined : 0); /* staging is only written by the CPU and read by DMA */
        int rc_ = vec->sched->infer.cap;
        assert(cudaHostAlloc((void**)&vec->stg_obs, (size_t)rc_ * OBS_SIZE * sizeof(obs_t), stg_flags) == cudaSuccess);
        assert(cudaHostAlloc((void**)&vec->stg_mask, (size_t)rc_ * mask, stg_flags) == cudaSuccess);
        vec->sched->stage = sched_stage_row; g_stage_nt = getenv("PUF_SCHED_STAGE_NT") ? atoi(getenv("PUF_SCHED_STAGE_NT")) : 0;
        if (getenv("PUF_SCHED_PREFETCH") && atoi(getenv("PUF_SCHED_PREFETCH")) > 0 && vec->sched->lf) {
            assert(mask % 2 == 0 && (OBS_SIZE * sizeof(obs_t)) % 2 == 0);
            g_pf.on = 1; g_pf.min_rows = atoi(getenv("PUF_SCHED_PREFETCH")); g_pf.max_age = getenv("PUF_SCHED_PREFETCH_US") ? atof(getenv("PUF_SCHED_PREFETCH_US")) * 1e-6 : 50e-6;
            assert(cudaMalloc((void**)&g_pf.d_obs, (size_t)rc_ * OBS_SIZE * sizeof(obs_t)) == cudaSuccess && cudaMalloc((void**)&g_pf.d_mask, (size_t)rc_ * mask) == cudaSuccess);
            g_pf.done = (long*)calloc(rc_, sizeof(long)); assert(cudaStreamCreateWithFlags(&g_pf.st, cudaStreamNonBlocking) == cudaSuccess); pthread_mutex_init(&g_pf.mu, NULL);
            fprintf(stderr, "SCHED prefetch: runs of >= %d rows or oldest >= %.0f us\n", g_pf.min_rows, g_pf.max_age * 1e6);
        }
        fprintf(stderr, "SCHED contiguous staging: %d ring rows x %d obs bytes%s%s\n", vec->sched->infer.cap, (int)OBS_SIZE, (stg_flags & cudaHostAllocWriteCombined) ? " (write-combined)" : "", g_stage_nt ? " (streaming stores)" : "");
    }
    if (vec->sched_zero_copy == 4 || vec->sched_zero_copy == 5) {
        EnvSched* es = vec->sched; int obsp = ((int)OBS_SIZE + 31) / 32 * 32, maskp = ((int)mask + 31) / 32 * 32;
        vec->dl_obsp = obsp; vec->dl_row = obsp + maskp; vec->dl_nblk = vec->dl_row / 32; vec->dl_maxrec = 8 + 36 * vec->dl_nblk;
        vec->dl_prev = (unsigned char*)aligned_alloc(64, (size_t)A * vec->dl_row); memset(vec->dl_prev, 0, (size_t)A * vec->dl_row);
        vec->dl_stride = ((long)vec->dl_maxrec + 63) / 64 * 64;
        vec->dl_arena_cap = (long)vec->sched->infer.cap * (vec->sched_zero_copy == 5 ? vec->dl_stride : vec->dl_maxrec);
        assert(cudaHostAlloc((void**)&vec->dl_arena, vec->dl_arena_cap, cudaHostAllocPortable | cudaHostAllocMapped) == cudaSuccess);
        assert(cudaMalloc((void**)&vec->dl_rows, (size_t)A * vec->dl_row) == cudaSuccess); cudaMemset(vec->dl_rows, 0, (size_t)A * vec->dl_row);
        vec->dl_dbuf = (unsigned char**)calloc(S, sizeof(void*)); vec->dl_doff = (int**)calloc(S, sizeof(int*)); vec->dl_hoff = (int**)calloc(S, sizeof(int*));
        vec->dl_vobs = (obs_t**)calloc(S, sizeof(void*)); vec->dl_vmask = (unsigned char**)calloc(S, sizeof(void*));
        vec->dl_verify = getenv("PUF_SCHED_DELTA_VERIFY") ? atoi(getenv("PUF_SCHED_DELTA_VERIFY")) : 0;
        assert(cudaMalloc((void**)&vec->dl_dbad, sizeof(unsigned long long)) == cudaSuccess); cudaMemset(vec->dl_dbad, 0, sizeof(unsigned long long));
        for (int s = 0; s < S; s++) {
            assert(cudaMalloc((void**)&vec->dl_dbuf[s], (size_t)R * vec->dl_maxrec) == cudaSuccess);
            assert(cudaMalloc((void**)&vec->dl_doff[s], R * sizeof(int)) == cudaSuccess);
            assert(cudaHostAlloc((void**)&vec->dl_hoff[s], R * sizeof(int), cudaHostAllocPortable) == cudaSuccess);
            if (vec->dl_verify) { assert(cudaMalloc((void**)&vec->dl_vobs[s], (size_t)R * OBS_SIZE) == cudaSuccess); assert(cudaMalloc((void**)&vec->dl_vmask[s], (size_t)R * mask) == cudaSuccess); }
        }
        es->a_cap = vec->dl_arena_cap; es->a_tail = 0; es->a_off = (long*)calloc(es->infer.cap, sizeof(long)); es->a_len = (int*)calloc(es->infer.cap, sizeof(int));
        if (vec->sched_zero_copy == 5) { es->stage = sched_delta_stage_slot; assert(cudaHostGetDevicePointer((void**)&vec->dl_arena_dev, vec->dl_arena, 0) == cudaSuccess); }
        else { es->stage_put = sched_delta_put; es->stage_size = sched_delta_size; }
        fprintf(stderr, "SCHED delta staging: row %d bytes (%d blocks of 32), max record %d, arena %ld bytes, verify %d\n", vec->dl_row, vec->dl_nblk, vec->dl_maxrec, vec->dl_arena_cap, vec->dl_verify);
    }
    vec->sched->before_step = vec->replay[0] ? sched_before_step : NULL;
#ifdef PUFFER_NETHACK
    if (getenv("PUF_SCHED_PREFETCH_GAME") && atoi(getenv("PUF_SCHED_PREFETCH_GAME"))) {
        assert(nle_prefetch && "PUF_SCHED_PREFETCH_GAME needs an engine exporting nle_prefetch");
        vec->sched->prefetch = sched_env_prefetch; fprintf(stderr, "SCHED prefetch: next own ready game's state before each step\n");
    }
#endif
    if (vec->replay[0] && getenv("PUF_REPLAY_SKIP")) { /* fast-forward every game through the first F recorded frames, env only, so measured epochs start mature */
        long F = atol(getenv("PUF_REPLAY_SKIP")); int A = vec->total_agents; double f0 = es_now();
        assert(((size_t)F * 128 + 127) * NUM_ATNS * sizeof(float) < vec->replay_size);
        #pragma omp parallel for schedule(dynamic, 4)
        for (int a = 0; a < A; a++) {
            int stream = a / (A / 4), slot = a % 128;
            for (long f = 0; f < F; f++) {
                memcpy(vec->actions + (size_t)a * NUM_ATNS, vec->replay[stream] + ((size_t)f * 128 + slot) * NUM_ATNS * sizeof(float), NUM_ATNS * sizeof(float));
                vec->rewards[a] = 0; vec->terminals[a] = 0; puf_step(&vec->envs[a]);
            }
        }
        vec->replay_skip = F;
        fprintf(stderr, "REPLAY_SKIP frames=%ld agents=%d seconds=%.1f\n", F, A, es_now() - f0);
    }
    vec->sched_threads = (pthread_t*)calloc(S, sizeof(pthread_t));
    SchedSlotArg* args = (SchedSlotArg*)calloc(S, sizeof(SchedSlotArg));
    if (g_pi.on && getenv("PUF_PINFER") && atoi(getenv("PUF_PINFER"))) pinfer_persist_setup(p); /* the persistent kernel replaces the slot threads */
    else for (int s = 0; s < S; s++) { args[s].p = p; args[s].slot = s; pthread_create(&vec->sched_threads[s], NULL, sched_slot_main, &args[s]); }
    if (pin) ep_pin_cpu(getenv("PUF_MAIN_CPU") ? atoi(getenv("PUF_MAIN_CPU")) : 9); /* the main thread shares a P-core with a worker: pick which */
    cudaDeviceSynchronize();
    fprintf(stderr, "SCHED enabled: workers=%d slots=%d rows=%d agents=%d window=%s pin=%d replay=%d zero_copy=%d\n", workers, S, R, A,
        vec->sched_window > 0 ? getenv("PUF_SCHED_WINDOW_US") : "forward-ewma", pin, vec->replay[0] != NULL, vec->sched_zero_copy);
}
static void sched_segment_begin(PuffeRL* p) { VecEnv* vec = p->vec; vec->sched_write_slot = p->write_slot; vec->sched_segments++;
    if (vec->sched->push_hook) pinfer_segment_begin(p);
    es_segment_start(vec->sched); }
static void sched_segment_end(PuffeRL* p, double t0) {
    VecEnv* vec = p->vec; es_segment_finish(vec->sched);
    if (g_early_act > 0) for (int s = 0; s < vec->sched_slots; s++) assert(cudaStreamSynchronize(p->streams[s]) == cudaSuccess); /* last post kernels (records) done before training */
    if (vec->sched->push_hook) { pinfer_segment_end(p);
        if (getenv("PUF_PINFER_PROF")) { unsigned long long pr[64]; cudaMemcpyFromSymbol(pr, g_pi_prof, sizeof pr); unsigned long long z[64] = {0}; cudaMemcpyToSymbol(g_pi_prof, z, sizeof z);
            double nb = pr[62] ? (double)pr[62] : 1.0; char line[2048]; int o = snprintf(line, sizeof line, "PINFER_PROF epoch=%ld batches=%llu rows/batch=%.1f us/batch:", (long)p->epoch, pr[62], pr[63] / nb);
            for (int k = 0; k < 43; k++) if (pr[k]) o += snprintf(line + o, sizeof line - o, " %d:%.1f", k, pr[k] / nb / 1e3);
            fprintf(stderr, "%s\n", line); } }
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); double now = ts.tv_sec + ts.tv_nsec * 1e-9;
    p->profile.accum[PROF_ROLLOUT] += (float)((now - t0) * 1000.0);
    if (getenv("PUF_SCHED_STATS") && p->epoch >= atoi(getenv("PUF_SCHED_STATS"))) {
        char tag[64]; snprintf(tag, sizeof(tag), "epoch=%ld", (long)p->epoch); es_print_stats(vec->sched, stderr, tag);
        long f = 0, rows = 0; double fs = 0; for (int s = 0; s < vec->sched_slots; s++) { f += vec->sched_forwards[s]; rows += vec->sched_rows[s]; fs += vec->sched_fwd_sum[s]; vec->sched_forwards[s] = vec->sched_rows[s] = 0; vec->sched_fwd_sum[s] = 0; }
        fprintf(stderr, "SCHED_INFER epoch=%ld forwards=%ld rows_per_forward=%.1f forward_us=%.0f\n", (long)p->epoch, f, f ? (double)rows / f : 0.0, f ? 1e6 * fs / f : 0.0);
        if (g_pf.on) { unsigned long long a = __atomic_exchange_n(&g_pf.rows_stream, 0ULL, __ATOMIC_RELAXED), b = __atomic_exchange_n(&g_pf.rows_pop, 0ULL, __ATOMIC_RELAXED);
            fprintf(stderr, "SCHED_PREFETCH epoch=%ld streamed=%llu at_pop=%llu streamed_frac=%.3f\n", (long)p->epoch, a, b, a + b ? (double)a / (a + b) : 0.0); }
        if (vec->sched_zero_copy == 4 || vec->sched_zero_copy == 5) {
            unsigned long long b = __atomic_exchange_n(&vec->dl_bytes, 0ULL, __ATOMIC_RELAXED), nr = __atomic_exchange_n(&vec->dl_nrows, 0ULL, __ATOMIC_RELAXED), bad = 0;
            if (vec->dl_verify) { cudaDeviceSynchronize(); cudaMemcpy(&bad, vec->dl_dbad, sizeof bad, cudaMemcpyDeviceToHost); }
            fprintf(stderr, "SCHED_DELTA epoch=%ld bytes_per_row=%.0f full_row=%d verify_bad_rows=%llu\n", (long)p->epoch, nr ? (double)b / nr : 0.0, vec->dl_row, bad);
        }
    }
}

static void snapshot_rollout_start(PuffeRL* p,int buf,cudaStream_t stream) {
    if(!p->rollouts.initial_states.data)return;
    int start=buf*(p->hypers.total_agents/p->hypers.num_buffers);
    int slot=p->hypers.async?p->write_slot:0;
    for(int b=0;b<p->num_policies;b++) {
        Policy* pol=&p->policies[b];if(pol->frozen)continue;
        int off=p->vec->policy_layout[b],n=p->vec->policy_layout[b+1]-off;if(!n)continue;
        Prec st=pol->buffer_states[buf];int count=st.shape[0]*n*st.shape[2];
        zero_term_state<<<nh_narrow_grid(grid_size(count), false),BLOCK_SIZE,0,stream>>>(st,p->env.terminals,0,start+off,n);
        snapshot_state<<<grid_size(count),BLOCK_SIZE,0,stream>>>(init_slot(p->rollouts.initial_states,slot),st,start+off,n);
    }
}
#endif


// Startup/capture-only experiment; no changes to model arithmetic or graph ordering.
static int actor_cache_graph(cudaGraph_t graph, cudaAccessPolicyWindow window) {
    if (!window.num_bytes) return 0;
    size_t count = 0;
    assert(cudaGraphGetNodes(graph, NULL, &count) == cudaSuccess);
    cudaGraphNode_t* nodes = (cudaGraphNode_t*)malloc(count * sizeof(cudaGraphNode_t));
    assert(nodes || !count);
    assert(cudaGraphGetNodes(graph, nodes, &count) == cudaSuccess);
    int kernels = 0;
    for (size_t i = 0; i < count; i++) {
        cudaGraphNodeType type;
        assert(cudaGraphNodeGetType(nodes[i], &type) == cudaSuccess);
        if (type == cudaGraphNodeTypeKernel) {
            cudaKernelNodeAttrValue attr = {};
            attr.accessPolicyWindow = window;
            assert(cudaGraphKernelNodeSetAttribute(nodes[i],
                cudaKernelNodeAttributeAccessPolicyWindow, &attr) == cudaSuccess);
            cudaKernelNodeAttrValue got = {};
            assert(cudaGraphKernelNodeGetAttribute(nodes[i],
                cudaKernelNodeAttributeAccessPolicyWindow, &got) == cudaSuccess);
            assert(got.accessPolicyWindow.base_ptr == window.base_ptr);
            assert(got.accessPolicyWindow.num_bytes == window.num_bytes);
            assert(got.accessPolicyWindow.hitRatio == window.hitRatio);
            assert(got.accessPolicyWindow.hitProp == window.hitProp);
            assert(got.accessPolicyWindow.missProp == window.missProp);
            kernels++;
        } else if (type == cudaGraphNodeTypeGraph) {
            cudaGraph_t child;
            assert(cudaGraphChildGraphNodeGetGraph(nodes[i], &child) == cudaSuccess);
            kernels += actor_cache_graph(child, window);
        }
    }
    free(nodes);
    return kernels;
}

void pufferl_forward(PuffeRL* pufferl, int buf, int t, cudaStream_t stream) {
    Hypers* hypers = &pufferl->hypers;
    static thread_local int copy_graph = -1;
    if (copy_graph < 0)
        copy_graph = getenv("PUF_COPY_GRAPH") ? atoi(getenv("PUF_COPY_GRAPH")) : 0;
    assert(copy_graph >= 0 && copy_graph <= 2);
    bool graph_download = copy_graph == 2 && PUF_BACKEND == PUF_CPU;
    // GPU rollout graphs the whole horizon; CPU still graphs one net step.
    bool step_graph = hypers->cudagraphs && pufferl->rollout_graphs != NULL;
    assert(!graph_download || step_graph);
    int graph_slot = hypers->async ? pufferl->write_slot : 0;
#ifdef PUF_REUSE_ROLLOUT
    int graph=(t==0?0:1)*hypers->num_buffers+buf;
    if(t==0)snapshot_rollout_start(pufferl,buf,stream);
#else
    int graph = (graph_slot * hypers->horizon + t) * hypers->num_buffers + buf;
#endif
    profile_begin("fused_rollout", hypers->profile);

    if (step_graph && pufferl->rollout_graphs[graph] != NULL) {
        assert(cudaGraphLaunch(
            pufferl->rollout_graphs[graph], stream) == cudaSuccess
            && "cudaGraphLaunch failed");
#ifdef PUF_REUSE_ROLLOUT
        record_rollout_step(pufferl,buf,t,stream);
#endif
        profile_end(hypers->profile);
        return;
    }

    if (step_graph) {
        assert(cudaStreamBeginCapture(
            stream, cudaStreamCaptureModeThreadLocal) == cudaSuccess
            && "cudaStreamBeginCapture failed");
    }
    pufferl_forward_step(pufferl, buf, t, stream);
    if (graph_download) {
        int n = pufferl->vec->agents_per_buf;
        int start = buf * n;
        assert(cudaMemcpyAsync(pufferl->vec->actions + (size_t)start * NUM_ATNS,
            pufferl->env.actions.data + (size_t)start * NUM_ATNS,
            (size_t)n * NUM_ATNS * sizeof(float), cudaMemcpyDeviceToHost, stream)
            == cudaSuccess);
    }
    if (step_graph) {
        cudaGraph_t _graph;
        assert(cudaStreamEndCapture(stream, &_graph) == cudaSuccess
                && "cudaStreamEndCapture failed");
        int cache_kernels = actor_cache_graph(_graph, pufferl->actor_cache);
        if (cache_kernels && t == 0 && graph_slot == 0)
            fprintf(stderr, "ACTOR_CACHE_GRAPH buffer=%d kernels=%d\n", buf, cache_kernels);
        assert(cudaGraphInstantiate(&pufferl->rollout_graphs[graph], _graph, 0)
                == cudaSuccess && "cudaGraphInstantiate failed");
        cudaGraphDestroy(_graph);
        assert(cudaGraphLaunch(pufferl->rollout_graphs[graph], stream) == cudaSuccess
                && "cudaGraphLaunch failed");
    }
#ifdef PUF_REUSE_ROLLOUT
    record_rollout_step(pufferl,buf,t,stream);
#endif
    profile_end(hypers->profile);
}

double wall_clock() {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

// Log is a flat float struct (host + device).
constexpr int LOG_NF = (int)(sizeof(Log) / sizeof(float));

// Shared host/device: fold Log into float acc; optionally clear the source.
__host__ __device__ static inline void log_accum(float* acc, Log* log, int clear) {
    if (log->n != 0.0f) {
        const float* el = (const float*)log;
        for (int j = 0; j < LOG_NF; j++) {
            acc[j] += el[j];
        }
    }
    if (clear) {
        float* el = (float*)log;
        for (int j = 0; j < LOG_NF; j++) {
            el[j] = 0.0f;
        }
    }
}

__global__ void log_reduce(Env* envs,
        float* out, int total_agents, int clear) {
    extern __shared__ float sh[];
    int tid = threadIdx.x;
    float local[LOG_NF] = {};
    for (int i = tid; i < total_agents / envs->num_agents; i += blockDim.x) {
        log_accum(local, &envs[i].log, clear);
    }
    for (int j = 0; j < LOG_NF; j++) {
        sh[j * blockDim.x + tid] = local[j];
    }
    block_reduce_sum(sh, out, tid, blockDim.x, LOG_NF);
}

static void env_log_sum(VecEnv* vec, Log* out, int clear) {
    if (PUF_BACKEND == PUF_GPU) {
        log_reduce<<<1, 256, LOG_NF * 256 * sizeof(float)>>>(
            vec->envs, vec->log_scratch, vec->total_agents, clear);
        cudaMemcpy(out, vec->log_scratch, sizeof(Log), cudaMemcpyDeviceToHost);
        return;
    }
    float* acc = (float*)out;
    for (int i = 0; i < vec->size; i++) {
        log_accum(acc, &vec->envs[i].log, clear);
    }
}

#if PUF_BACKEND != PUF_GPU
static void puf_bind_stream(cudaStream_t) {}
static Env* puf_vec_create(int, Dict*, obs_t*, float*, float*, float*) {
    return NULL;
}
#endif

static void env_setup(PuffeRL* p, VecEnv* vec, Dict* vk, Dict* ek) {
    if (PUF_BACKEND == PUF_GPU) {
        assert(vec->buffers == 1 && "GPU env: num_buffers must be 1");
        vec->envs = puf_vec_create(vec->total_agents, ek,
            p->env.obs.data, p->env.actions.data,
            p->env.rewards.data, p->env.terminals.data);
        cudaMalloc((void**)&vec->log_scratch, sizeof(Log));
        cudaMemset(vec->log_scratch, 0, sizeof(Log));
        vec->policy_layout[0] = 0;
        vec->policy_layout[1] = vec->agents_per_buf;
        return;
    }
    int total_agents = vec->total_agents;
    int num_buffers = vec->buffers;
    int apb = vec->agents_per_buf;
    vec->num_workers = dict_get(vk, "num_threads") / num_buffers;
    vec->cohort_ini_buffers = dict_get(vk, "cohort_buffers");
    vec->cohort_ini_steps = dict_get(vk, "cohort_steps");
    if (vec->num_workers < 1) {
        vec->num_workers = 1;
    }
    vec->env_starts = (int*)calloc(1, num_buffers * sizeof(int));
    vec->env_counts = (int*)calloc(1, num_buffers * sizeof(int));
    int num_envs = 0;
#ifdef MY_VEC_INIT
    vec->envs = my_vec_init(&num_envs, vec->env_starts,
        vec->env_counts, vk, ek);
#else
    int env_pages = getenv("PUF_ENV_PAGES") ? atoi(getenv("PUF_ENV_PAGES")) : 0;
    Env* envs = (Env*)puf_env_array_allocate(total_agents, sizeof(Env), env_pages, &vec->env_mapping_bytes);
    int agents_created = 0;
    while (agents_created < total_agents) {
        envs[num_envs].rng = getenv("PUF_BATCH_REPLAY")
            ? (num_envs / (total_agents / 4)) * 128 + (num_envs % (total_agents / 4)) % 128
            : num_envs;
        puf_init(&envs[num_envs], ek);
        agents_created += envs[num_envs].num_agents;
        num_envs++;
    }
    if (!vec->env_mapping_bytes) envs = (Env*)realloc(envs, num_envs * sizeof(Env));
    int buf = 0, buf_agents = 0;
    for (int i = 0; i < num_envs; i++) {
        buf_agents += envs[i].num_agents;
        vec->env_counts[buf]++;
        if (buf_agents >= apb && buf < num_buffers - 1) {
            buf++;
            vec->env_starts[buf] = i + 1;
            buf_agents = 0;
        }
    }
    vec->envs = envs;
#endif
    vec->size = num_envs;

    size_t obs_bytes = total_agents * OBS_SIZE * sizeof(obs_t);
    size_t mask_bytes = total_agents * vec->mask_size * sizeof(unsigned char);
    unsigned host_flags = cudaHostAllocPortable | cudaHostAllocMapped; /* mapped: the PUF_SCHED gather kernel reads these rows directly */
    cudaHostAlloc((void**)&vec->observations, obs_bytes, host_flags);
    cudaHostAlloc((void**)&vec->actions, total_agents * NUM_ATNS * sizeof(float), host_flags);
    cudaHostAlloc((void**)&vec->rewards, total_agents * sizeof(float), host_flags);
    cudaHostAlloc((void**)&vec->terminals, total_agents * sizeof(float), host_flags);
    cudaHostAlloc((void**)&vec->action_mask, mask_bytes, host_flags);
    memset(vec->action_mask, 1, mask_bytes);

    float frozen_pct = dict_get(vk, "hist_policy_percent");
    for (int buf = 0; buf < num_buffers; buf++) {
        int buf_start = buf * apb;
        int env_start = vec->env_starts[buf];
        int env_count = vec->env_counts[buf];
        int frozen_start = env_count;
        if (vec->num_policies > 1 && frozen_pct > 0.0f) {
            frozen_start = env_count - (int)(frozen_pct * env_count);
        }
        int* counts = (int*)calloc(vec->num_policies, sizeof(int));
        for (int e = 0; e < env_count; e++) {
            Env* eptr = &vec->envs[env_start + e];
            for (int s = 0; s < eptr->num_agents; s++) {
                int policy = e < frozen_start ? 0 : eptr->agents[s].policy;
                assert(policy >= 0 && policy < vec->num_policies);
                counts[policy]++;
            }
        }
        int offset = 0;
        for (int b = 0; b <= vec->num_policies; b++) {
            if (buf == 0) {
                vec->policy_layout[b] = offset;
            } else {
                assert(vec->policy_layout[b] == offset);
            }
            if (b < vec->num_policies) {
                offset += counts[b];
            }
        }
        assert(offset == apb);
        int* cursors = (int*)calloc(vec->num_policies, sizeof(int));
        for (int b = 0; b < vec->num_policies; b++) {
            cursors[b] = buf_start + vec->policy_layout[b];
        }
        for (int e = 0; e < env_count; e++) {
            Env* eptr = &vec->envs[env_start + e];
            int tag = 0;
            for (int s = 0; s < eptr->num_agents; s++) {
                int policy = e < frozen_start ? 0 : eptr->agents[s].policy;
                if (policy > tag) {
                    tag = policy;
                }
                int phys = cursors[policy]++;
                Agent* a = &eptr->agents[s];
                a->observations = vec->observations + (size_t)phys * OBS_SIZE;
                a->actions = vec->actions + (size_t)phys * NUM_ATNS;
                a->rewards = vec->rewards + phys;
                a->terminals = vec->terminals + phys;
                a->action_mask = vec->action_mask + (size_t)phys * vec->mask_size;
            }
            eptr->tag = tag;
            eptr->boundary_reached = 0;
        }
        free(cursors);
        free(counts);
    }
}

static void cpu_upload(PuffeRL* p, int start, int n, cudaStream_t stream) {
    VecEnv* v = p->vec;
    EnvBuf* e = &p->env;
    long mask = v->mask_size;
    cudaMemcpyAsync(e->obs.data + (size_t)start * OBS_SIZE,
        v->observations + (size_t)start * OBS_SIZE,
        n * OBS_SIZE * sizeof(obs_t), cudaMemcpyHostToDevice, stream);
    cudaMemcpyAsync(e->rewards.data + start, v->rewards + start,
        n * sizeof(float), cudaMemcpyHostToDevice, stream);
    cudaMemcpyAsync(e->terminals.data + start, v->terminals + start,
        n * sizeof(float), cudaMemcpyHostToDevice, stream);
    cudaMemcpyAsync(e->action_mask.data + (size_t)start * mask,
        v->action_mask + (size_t)start * mask,
        n * mask * sizeof(unsigned char), cudaMemcpyHostToDevice, stream);
}

// CPU worker handshake. Atomic on worker_state[]; calloc leaves BUF_STARTING.
enum {
    BUF_STARTING,
    BUF_WAITING,
    BUF_RUNNING,
};

typedef struct {
    PuffeRL* pufferl;
    int buf;
} VecThreadArg;

#ifdef PUF_ENV_POOL
static void pool_env_step(void* context, int i) { puf_step(&((Env*)context)[i]); }
#endif

static void* vec_thread_main(void* arg) {
    VecThreadArg* a = (VecThreadArg*)arg;
    PuffeRL* pufferl = a->pufferl;
    VecEnv* vec = pufferl->vec;
    int buf = a->buf;
#ifdef PUF_ENV_POOL
    if (getenv("PUF_CPU_AFFINITY") && vec->buffers == 4) {
        ep_pin_cpu(2*buf+1);
    }
#endif
    int* state = &vec->worker_state[buf];
    int horizon = pufferl->hypers.horizon;
    cudaSetDevice(pufferl->hypers.gpu_id);
    cublas_init_handle();
    int apb = vec->agents_per_buf;
    int agent_start = buf * apb;
    int env_start = vec->env_starts[buf];
    int env_count = vec->env_counts[buf];
    Env* envs = vec->envs;
    cudaStream_t stream = pufferl->streams[buf];
    cublas_init_stream(stream);
    cudaEvent_t ev[NUM_EV];
    for (int i = 0; i < NUM_EV; i++) {
        cudaEventCreate(&ev[i]);
    }
    float* my_accum = &vec->accum[buf * NUM_PROF];
    FILE* perf_record = NULL;
    const unsigned char* perf_replay = NULL;
    size_t perf_replay_size = 0, perf_replay_pos = 0;
    size_t perf_frame_bytes = (size_t)128 * NUM_ATNS * sizeof(float);
    assert(apb % 128 == 0 || 128 % apb == 0);
    if (const char* dir = getenv("PUF_ACTION_RECORD")) {
        char path[4096]; snprintf(path,sizeof(path),"%s/buf%d.bin",dir,buf);
        perf_record = fopen(path,"wb"); assert(perf_record);
    }
    if (const char* dir = getenv("PUF_ACTION_REPLAY")) {
        int teacher_buf = agent_start / (vec->total_agents / 4);
        char path[4096]; snprintf(path,sizeof(path),"%s/buf%d.bin",dir,teacher_buf);
        int fd=open(path,O_RDONLY); assert(fd>=0); struct stat st;assert(fstat(fd,&st)==0);
        perf_replay_size=st.st_size;
        perf_replay=(const unsigned char*)mmap(NULL,perf_replay_size,PROT_READ,MAP_PRIVATE|MAP_POPULATE,fd,0);
        assert(perf_replay!=MAP_FAILED);close(fd);
    }

    int copy_graph = getenv("PUF_COPY_GRAPH") ? atoi(getenv("PUF_COPY_GRAPH")) : 0;
    assert(copy_graph >= 0 && copy_graph <= 2);
    cudaGraphExec_t upload_graph = NULL;
    int timing_round=0;
    __atomic_store_n(state, BUF_WAITING, __ATOMIC_SEQ_CST);
    struct timespec t0, t1;
    float ms = 0.0f;
    while (true) {
        if (vec->collector_sleep) {
            pthread_mutex_lock(&vec->cohort_mutex);
            while (__atomic_load_n(state, __ATOMIC_SEQ_CST) != BUF_RUNNING &&
                    !__atomic_load_n(&vec->shutdown, __ATOMIC_SEQ_CST))
                pthread_cond_wait(&vec->cohort_cond, &vec->cohort_mutex);
            pthread_mutex_unlock(&vec->cohort_mutex);
        }
        while (__atomic_load_n(state, __ATOMIC_SEQ_CST) != BUF_RUNNING) {
            if (__atomic_load_n(&vec->shutdown, __ATOMIC_SEQ_CST)) {
                for (int i = 0; i < NUM_EV; i++) {
                    cudaEventDestroy(ev[i]);
                }
                if (upload_graph) cudaGraphExecDestroy(upload_graph);
                if(perf_record) fclose(perf_record);
                return NULL;
            }
        }
        if (__atomic_load_n(&vec->shutdown, __ATOMIC_SEQ_CST)) {
            if (upload_graph) cudaGraphExecDestroy(upload_graph);
            for (int i = 0; i < NUM_EV; i++) {
                cudaEventDestroy(ev[i]);
            }
            return NULL;
        }
        int h2d_pending = 0;
        int timing_stride = getenv("PUF_TIMING_STRIDE") ? atoi(getenv("PUF_TIMING_STRIDE")) : 1;
        assert(timing_stride > 0 && horizon % timing_stride == 0);
        int timing_phase = timing_round++ % timing_stride;
        float timing_scale = (float)timing_stride;
        for (int t = 0; t < horizon; t++) {
            if (vec->cohort_size && t % vec->cohort_steps == 0) {
                int ticket = (t / vec->cohort_steps) * (vec->buffers / vec->cohort_size)
                    + buf / vec->cohort_size;
                pthread_mutex_lock(&vec->cohort_mutex);
                while (vec->cohort_ticket != ticket)
                    pthread_cond_wait(&vec->cohort_cond, &vec->cohort_mutex);
                pthread_mutex_unlock(&vec->cohort_mutex);
            }
            bool timing_sample=t%timing_stride==timing_phase;
            nvtxRangePushA("rollout.gpu_submit");
            if(timing_sample) cudaEventRecord(ev[MODEL_START], stream);
            pufferl_forward(pufferl, buf, t, stream);
            if(timing_sample) cudaEventRecord(ev[MODEL_END], stream);
            if (copy_graph != 2) cudaMemcpyAsync(
                &vec->actions[agent_start * NUM_ATNS],
                &pufferl->env.actions.data[agent_start * NUM_ATNS],
                apb * NUM_ATNS * sizeof(float),
                cudaMemcpyDeviceToHost, stream);
            if(timing_sample) cudaEventRecord(ev[COPY_END], stream);
            nvtxRangePop();
            nvtxRangePushA("rollout.gpu_wait");
            cudaStreamSynchronize(stream);
            nvtxRangePop();
            if(timing_sample) {
                cudaEventElapsedTime(&ms, ev[MODEL_START], ev[MODEL_END]);
                my_accum[PROF_MODEL] += ms*timing_scale;
                cudaEventElapsedTime(&ms, ev[MODEL_END], ev[COPY_END]);
                my_accum[PROF_COPY] += ms*timing_scale;
            }
            if (h2d_pending) {
                cudaEventElapsedTime(&ms, ev[H2D_START], ev[H2D_END]);
                my_accum[PROF_COPY] += ms*timing_scale;
                h2d_pending = 0;
            }

            if (perf_record) assert(fwrite(&vec->actions[agent_start * NUM_ATNS],1,perf_frame_bytes,perf_record)==perf_frame_bytes);
            if (perf_replay && !getenv("PUF_LIVE_AFTER_WARM")) {
                assert(perf_replay_pos+perf_frame_bytes<=perf_replay_size);
                if (apb >= 128) for(int rep=0;rep<apb/128;rep++)
                    memcpy(&vec->actions[(agent_start+rep*128)*NUM_ATNS],perf_replay+perf_replay_pos,perf_frame_bytes);
                else /* sub-frame buffer: agent slot s keeps stream s mod 128, so trajectories match the 128-agent layout */
                    memcpy(&vec->actions[agent_start*NUM_ATNS],perf_replay+perf_replay_pos+(size_t)(agent_start%128)*NUM_ATNS*sizeof(float),(size_t)apb*NUM_ATNS*sizeof(float));
                perf_replay_pos+=perf_frame_bytes;
            }
            memset(&vec->rewards[agent_start], 0, apb * sizeof(float));
            memset(&vec->terminals[agent_start], 0, apb * sizeof(float));
            clock_gettime(CLOCK_MONOTONIC, &t0);
            nvtxRangePushA("rollout.env");
#ifdef PUF_ENV_POOL
            if (vec->cohort_active) {
                int g = vec->cohort_size ? buf / vec->cohort_size : 0;
                pthread_mutex_lock(&vec->cohort_mutex);
                while (vec->group_active[g] >= vec->cohort_active)
                    pthread_cond_wait(&vec->cohort_cond, &vec->cohort_mutex);
                vec->group_active[g]++;
                pthread_mutex_unlock(&vec->cohort_mutex);
            }
            ep_run(vec->env_pool, buf, env_start, env_count);
            if (vec->cohort_active) {
                int g = vec->cohort_size ? buf / vec->cohort_size : 0;
                pthread_mutex_lock(&vec->cohort_mutex);
                vec->group_active[g]--;
                pthread_cond_broadcast(&vec->cohort_cond);
                pthread_mutex_unlock(&vec->cohort_mutex);
            }
#elif defined(PUF_ENV_WS)
            {
                int nw = vec->num_workers;
                if (nw > 256) nw = 256;
                int next[256 * 16];
                int per = (env_count + nw - 1) / nw;
                for (int w = 0; w < nw; w++) next[w * 16] = env_start + w * per;
                #pragma omp parallel num_threads(nw)
                {
                    int worker = omp_get_thread_num();
                    for (int k = 0; k < nw; k++) {
                        int victim = (worker + k) % nw;
                        int end = env_start + (victim + 1) * per;
                        if (end > env_start + env_count) end = env_start + env_count;
                        for (;;) {
                            int i = __atomic_fetch_add(&next[victim * 16], 1, __ATOMIC_RELAXED);
                            if (i >= end) break;
                            puf_step(&envs[i]);
                        }
                    }
                }
            }
#else
            #pragma omp parallel for schedule(static) num_threads(vec->num_workers)
            for (int i = env_start; i < env_start + env_count; i++) {
                puf_step(&envs[i]);
            }
#endif
            nvtxRangePop();
            clock_gettime(CLOCK_MONOTONIC, &t1);
            my_accum[PROF_ENV] += (t1.tv_sec - t0.tv_sec) * 1000.0f
                + (t1.tv_nsec - t0.tv_nsec) / 1e6f;
            nvtxRangePushA("rollout.upload");
            if(timing_sample) cudaEventRecord(ev[H2D_START], stream);
            if (copy_graph) {
                if (!upload_graph) {
                    assert(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal)
                        == cudaSuccess);
                    cpu_upload(pufferl, agent_start, apb, stream);
                    cudaGraph_t graph;
                    assert(cudaStreamEndCapture(stream, &graph) == cudaSuccess);
                    assert(cudaGraphInstantiate(&upload_graph, graph, 0) == cudaSuccess);
                    assert(cudaGraphDestroy(graph) == cudaSuccess);
                }
                assert(cudaGraphLaunch(upload_graph, stream) == cudaSuccess);
            } else {
                cpu_upload(pufferl, agent_start, apb, stream);
            }
            if(timing_sample) cudaEventRecord(ev[H2D_END], stream);
            nvtxRangePop();
            h2d_pending = timing_sample;
            if (vec->cohort_size && (t + 1) % vec->cohort_steps == 0) {
                cudaStreamSynchronize(stream);
                pthread_mutex_lock(&vec->cohort_mutex);
                if (++vec->cohort_arrived == vec->cohort_size) {
                    vec->cohort_arrived = 0;
                    vec->cohort_ticket++;
                    pthread_cond_broadcast(&vec->cohort_cond);
                }
                pthread_mutex_unlock(&vec->cohort_mutex);
            }
        }
        cudaStreamSynchronize(stream);
        if (h2d_pending) {
            cudaEventElapsedTime(&ms, ev[H2D_START], ev[H2D_END]);
            my_accum[PROF_COPY] += ms*timing_scale;
        }
        vec->perf_completed[buf]=wall_clock();
        if (vec->finish_sleep) pthread_mutex_lock(&vec->cohort_mutex);
        __atomic_store_n(state, BUF_WAITING, __ATOMIC_SEQ_CST);
        if (vec->finish_sleep) {
            pthread_cond_broadcast(&vec->cohort_cond);
            pthread_mutex_unlock(&vec->cohort_mutex);
        }
    }
}

// Fresh episodes + zero RNN carry. Workers sit in BUF_WAITING between rollouts.
static void env_restart(PuffeRL* p) {
    VecEnv* vec = p->vec;
    if (PUF_BACKEND == PUF_GPU) {
        puf_reset(vec->envs);
    } else {
        #pragma omp parallel for schedule(static) num_threads(vec->num_workers)
        for (int i = 0; i < vec->size; i++) {
            puf_reset(&vec->envs[i]);
        }
        cpu_upload(p, 0, vec->total_agents, p->default_stream);
    }
    for (int b = 0; b < p->num_policies; b++) {
        for (int i = 0; i < vec->buffers; i++) {
            Prec* st = &p->policies[b].buffer_states[i];
            cudaMemset(st->data, 0, numel(st->shape) * sizeof(precision_t));
        }
    }
    cudaDeviceSynchronize();
}

static void env_start(PuffeRL* p) {
    VecEnv* vec = p->vec;
    if (PUF_BACKEND == PUF_GPU) {
        env_restart(p);
        return;
    }
    vec->perf_completed = (double*)calloc(vec->buffers, sizeof(double));
    vec->sched_on = getenv("PUF_SCHED") && atoi(getenv("PUF_SCHED"));
    if (vec->sched_on) { sched_setup(p); return; }
    vec->cohort_size = getenv("PUF_COHORT_BUFFERS") ? atoi(getenv("PUF_COHORT_BUFFERS")) : vec->cohort_ini_buffers;
    vec->cohort_steps = getenv("PUF_COHORT_STEPS") ? atoi(getenv("PUF_COHORT_STEPS")) : vec->cohort_ini_steps;
    if (vec->cohort_steps <= 0) vec->cohort_steps = p->hypers.horizon;
    vec->cohort_active = getenv("PUF_COHORT_ACTIVE") ? atoi(getenv("PUF_COHORT_ACTIVE")) : 0;
    vec->group_active = (int*)calloc(vec->buffers, sizeof(int));
    vec->collector_sleep = vec->cohort_size || getenv("PUF_COLLECTOR_SLEEP");
    vec->finish_sleep = getenv("PUF_FINISH_SLEEP") != NULL;
    assert(!vec->cohort_size || (vec->cohort_size > 0 &&
        vec->buffers % vec->cohort_size == 0 && vec->cohort_steps > 0 &&
        p->hypers.horizon % vec->cohort_steps == 0));
    pthread_mutex_init(&vec->cohort_mutex, NULL);
    pthread_cond_init(&vec->cohort_cond, NULL);
    vec->worker_state = (int*)calloc(1, vec->buffers * sizeof(int));
    vec->threads = (pthread_t*)calloc(1, vec->buffers * sizeof(pthread_t));
    VecThreadArg* args = (VecThreadArg*)calloc(1,
        vec->buffers * sizeof(VecThreadArg));
    vec->accum = (float*)calloc(1, vec->buffers * NUM_PROF * sizeof(float));
    env_restart(p);
#ifdef PUF_ENV_POOL
    int workers = vec->num_workers * vec->buffers - 12;
    const char* pool_workers = getenv("PUF_POOL_WORKERS");
    if (pool_workers) workers = atoi(pool_workers);
    if (workers < 1) workers = 1;
    vec->env_pool = ep_create(workers, vec->buffers, pool_env_step, vec->envs);
#endif
    for (int i = 0; i < vec->buffers; i++) {
        args[i].pufferl = p;
        args[i].buf = i;
        pthread_create(&vec->threads[i], NULL, vec_thread_main, &args[i]);
    }
    for (int i = 0; i < vec->buffers; i++) {
        int* state = &vec->worker_state[i];
        while (__atomic_load_n(state, __ATOMIC_SEQ_CST) != BUF_WAITING) {}
    }
#ifdef PUF_ENV_POOL
    if (getenv("PUF_CPU_AFFINITY")) ep_pin_cpu(9);
#endif
}

static void rollout_start(PuffeRL* p) {
    if (PUF_BACKEND == PUF_GPU) {
        cudaStream_t stream = p->streams[0];
        puf_bind_stream(stream);
        cudaEvent_t* ev = p->profile.rollout_ev;
        int slot = p->write_slot;
        bool first = p->hypers.cudagraphs && p->gpu_rollout_graph[slot] == NULL;
        p->profile.skip_rollout_time = first;
        if (p->hypers.cudagraphs && !first) {
            cudaEventRecord(ev[0], stream);
            cudaGraphLaunch(p->gpu_rollout_graph[slot], stream);
            cudaEventRecord(ev[1], stream);
            return;
        }
        double t_cap = 0;
        if (first) {
            t_cap = wall_clock();
            assert(cudaStreamBeginCapture(
                stream, cudaStreamCaptureModeThreadLocal) == cudaSuccess
                && "cudaStreamBeginCapture failed");
        }
        int H = p->hypers.horizon;
        for (int t = 0; t < H; t++) {
            int base = t * EV_T;
            cudaEventRecord(ev[base + MODEL_START], stream);
            pufferl_forward_step(p, 0, t, stream);
            cudaEventRecord(ev[base + MODEL_END], stream);
            puf_step(p->vec->envs);
            cudaEventRecord(ev[base + ENV_END], stream);
        }
        if (first) {
            cudaGraph_t graph;
            assert(cudaStreamEndCapture(stream, &graph) == cudaSuccess
                && "cudaStreamEndCapture failed");
            assert(cudaGraphInstantiate(
                &p->gpu_rollout_graph[slot], graph, 0)
                == cudaSuccess && "cudaGraphInstantiate failed");
            cudaGraphDestroy(graph);
            double dt = wall_clock() - t_cap;
            p->start_time += dt;
            p->last_log_time += dt;
            cudaGraphLaunch(p->gpu_rollout_graph[slot], stream);
        }
        return;
    }
    if (p->vec->sched_on) { sched_segment_begin(p); return; }
    pthread_mutex_lock(&p->vec->cohort_mutex);
    p->vec->cohort_ticket = p->vec->cohort_arrived = 0;
    for (int buf = 0; buf < p->vec->buffers; buf++) {
        int* state = &p->vec->worker_state[buf];
        __atomic_store_n(state, BUF_RUNNING, __ATOMIC_SEQ_CST);
    }
    pthread_cond_broadcast(&p->vec->cohort_cond);
    pthread_mutex_unlock(&p->vec->cohort_mutex);
}

void rollout_finish(PuffeRL* p, double t0) {
    if (PUF_BACKEND == PUF_GPU) {
        cudaStreamSynchronize(p->streams[0]);
        float model_ms = 0.0f, env_ms = 0.0f, ms;
        cudaEvent_t* ev = p->profile.rollout_ev;
        if (p->profile.skip_rollout_time) {
            p->profile.skip_rollout_time = 0;
            return;
        }
        if (p->hypers.cudagraphs && p->gpu_rollout_graph[p->write_slot] != NULL) {
            cudaEventElapsedTime(&ms, ev[0], ev[1]);
            p->profile.accum[PROF_ROLLOUT] += ms;
            return;
        }
        int H = p->hypers.horizon;
        for (int t = 0; t < H; t++) {
            int base = t * EV_T;
            cudaEventElapsedTime(&ms, ev[base + MODEL_START], ev[base + MODEL_END]);
            model_ms += ms;
            cudaEventElapsedTime(&ms, ev[base + MODEL_END], ev[base + ENV_END]);
            env_ms += ms;
        }
        p->profile.accum[PROF_MODEL] += model_ms;
        p->profile.accum[PROF_ENV] += env_ms;
        p->profile.accum[PROF_ROLLOUT] += model_ms + env_ms;
        return;
    }
    if (p->vec->sched_on) { sched_segment_end(p, t0); return; }
    if (p->vec->finish_sleep) pthread_mutex_lock(&p->vec->cohort_mutex);
    for (int buf = 0; buf < p->vec->buffers; buf++) {
        int* state = &p->vec->worker_state[buf];
        while (__atomic_load_n(state, __ATOMIC_SEQ_CST) != BUF_WAITING) {
            if (p->vec->finish_sleep)
                pthread_cond_wait(&p->vec->cohort_cond, &p->vec->cohort_mutex);
        }
    }
    if (p->vec->finish_sleep) pthread_mutex_unlock(&p->vec->cohort_mutex);
    float sec = (float)(wall_clock() - t0);
    p->profile.accum[PROF_ROLLOUT] += sec * 1000.0f;
    float eval_prof[NUM_PROF] = {0};
    for (int buf = 0; buf < p->vec->buffers; buf++) {
        float* src = &p->vec->accum[buf * NUM_PROF];
        if(getenv("PUF_ROLLOUT_DETAIL") && p->epoch>=64)
            fprintf(stderr,"ROLLOUT_DETAIL epoch=%ld buffer=%d complete_ms=%.6f model_ms=%.6f env_ms=%.6f copy_ms=%.6f\n",
                p->epoch,buf,1000*(p->vec->perf_completed[buf]-t0),src[PROF_MODEL],src[PROF_ENV],src[PROF_COPY]);
        for (int i = 0; i < NUM_PROF; i++) {
            eval_prof[i] += src[i];
        }
        memset(src, 0, NUM_PROF * sizeof(float));
#ifdef PUF_ENV_POOL
        if (p->vec->env_pool->timing) {
            EPTiming* timing = &p->vec->env_pool->timing[buf];
            if (p->epoch >= 64)
                fprintf(stderr, "POOL_TIMING epoch=%ld buffer=%d samples=%lu claim_wall_ms=%.6f tail_wall_ms=%.6f drain_wall_ms=%.6f claim_cpu_ms=%.6f tail_cpu_ms=%.6f drain_cpu_ms=%.6f\n",
                    p->epoch, buf, timing->samples, 1000*timing->claim_wall,
                    1000*timing->tail_wall, 1000*timing->drain_wall,
                    1000*timing->claim_cpu, 1000*timing->tail_cpu, 1000*timing->drain_cpu);
            memset(timing, 0, sizeof(*timing));
        }
#endif
    }
#ifdef PUF_ENV_POOL
    if (p->vec->env_pool->worker_stats && p->epoch >= p->vec->env_pool->worker_stats) {
        EnvPool* ep = p->vec->env_pool;
        for (int w = 0; w < ep->workers; w++) {
            long st = ep->worker_steps[w]; double b = ep->worker_busy[w];
            fprintf(stderr, "POOL_WORKER epoch=%ld id=%d steps=%ld busy_ms=%.3f us_per_step=%.2f wbusy_ms=%.3f scan_ms=%.3f sleep_ms=%.3f\n", p->epoch, w, st, 1000*b, st ? 1e6*b/st : 0.0,
                1000*ep->worker_wbusy[w], 1000*ep->worker_scan[w], 1000*ep->worker_sleep[w]);
            ep->worker_steps[w] = 0; ep->worker_busy[w] = 0; ep->worker_wbusy[w] = 0; ep->worker_scan[w] = 0; ep->worker_sleep[w] = 0;
        }
    }
#endif
    p->profile.accum[PROF_MODEL] += eval_prof[PROF_MODEL] / p->vec->buffers;
    p->profile.accum[PROF_ENV] += eval_prof[PROF_ENV] / p->vec->buffers;
    p->profile.accum[PROF_COPY] += eval_prof[PROF_COPY] / p->vec->buffers;
}

static void env_close(VecEnv* vec) {
    if (PUF_BACKEND == PUF_GPU) {
        puf_close(vec->envs);
        cudaFree(vec->log_scratch);
        return;
    }
    if (vec->sched_on) {
        __atomic_store_n(&vec->shutdown, 1, __ATOMIC_SEQ_CST);
        for (int s = 0; s < vec->sched_slots; s++) pthread_join(vec->sched_threads[s], NULL);
        es_destroy(vec->sched);
    } else {
    pthread_mutex_lock(&vec->cohort_mutex);
    __atomic_store_n(&vec->shutdown, 1, __ATOMIC_SEQ_CST);
    pthread_cond_broadcast(&vec->cohort_cond);
    pthread_mutex_unlock(&vec->cohort_mutex);
    for (int i = 0; i < vec->buffers; i++) {
        pthread_join(vec->threads[i], NULL);
    }
#ifdef PUF_ENV_POOL
    ep_destroy(vec->env_pool);
    vec->env_pool = NULL;
#endif
    }
    pthread_cond_destroy(&vec->cohort_cond);
    pthread_mutex_destroy(&vec->cohort_mutex);
    free(vec->perf_completed);
    for (int i = 0; i < vec->size; i++) {
        puf_close(&vec->envs[i]);
    }
#ifdef MY_VEC_CLOSE
    my_vec_close(vec->envs);
#endif
    if (vec->env_mapping_bytes) {
        puf_env_array_free(vec->envs, vec->env_mapping_bytes);
        vec->envs = NULL;
        vec->env_mapping_bytes = 0;
    }
}

void vec_log(VecEnv* vec, Dict* out, int clear) {
    Log aggregate = {0};
    float* acc = (float*)&aggregate;
    env_log_sum(vec, &aggregate, clear);

    float n = aggregate.n;
    Dict env_out = {0};
    if (n > 0.0f) {
        for (int j = 0; j < LOG_NF; j++) {
            acc[j] /= n;
        }
        puf_log(&aggregate, &env_out);
    }
    dict_set(&env_out, "n", n);
    for (int i = 0; i < env_out.size; i++) {
        char key[256];
        snprintf(key, sizeof(key), "env/%s", env_out.items[i].key);
        dict_set(out, key, env_out.items[i].value);
    }
    dict_clear(&env_out);
}

static Prec slice_rows(Prec p, int off, int n) {
    int row = 1;
    for (int i = 1; i < PUF_MAX_DIMS && p.shape[i]; i++) {
        row *= (int)p.shape[i];
    }
    Prec out = p;
    out.data = p.data + (int64_t)off * row;
    out.shape[0] = n;
    return out;
}

static Float slice_rows(Float p, int off, int n) {
    int row = 1;
    for (int i = 1; i < PUF_MAX_DIMS && p.shape[i]; i++) {
        row *= (int)p.shape[i];
    }
    Float out = p;
    out.data = p.data + (int64_t)off * row;
    out.shape[0] = n;
    return out;
}

// Transpose (A, B, C) → (B, A, C). Sequential, coalesced on dest rows.
// Two types: actions are float32 (large discrete IDs); everything else is Prec.
__global__ void transpose_102(precision_t* dst, const precision_t* src,
        int A, int B, int C) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int total = A * B * C;
    if (idx >= total) {
        return;
    }
    int a = idx / (B * C);
    int rem = idx % (B * C);
    int b = rem / C;
    int c = rem % C;
    dst[b * A * C + a * C + c] = src[idx];
}

#if !defined(PRECISION_FLOAT)
__global__ void transpose_102(float* dst, const float* src, int A, int B, int C) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int total = A * B * C;
    if (idx >= total) {
        return;
    }
    int a = idx / (B * C);
    int rem = idx % (B * C);
    int b = rem / C;
    int c = rem % C;
    dst[b * A * C + a * C + c] = src[idx];
}
#endif

// Cosine decay base → min over t in [0, T). Double for t/T (float loses
// precision past 2^24). Caller passes epoch and total train epochs.
float cosine_annealing(float base, float min_v, long t, long T) {
    double u = (double)t / (double)T;
    return min_v + 0.5f * (base - min_v) * (1.0f + (float)cos(M_PI * u));
}

__global__ void clamp_precision_kernel(precision_t* dst, float lo, float hi, int n) {
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < n;
            idx += blockDim.x * gridDim.x) {
        float v = to_float(dst[idx]);
        dst[idx] = from_float(fminf(fmaxf(v, lo), hi));
    }
}

__global__ void transpose_obs_wide(precision_t* dst, const precision_t* src,
        int A, int B, int C) {
    long idx = (long)blockIdx.x * blockDim.x + threadIdx.x;
    long total = (long)A * B * C;
    if (idx >= total) return;
    long a = idx / ((long)B * C);
    long rem = idx % ((long)B * C);
    long b = rem / C;
    long c = rem % C;
    dst[b * A * C + a * C + c] = src[idx];
}

// 1-thread graph node. cudaEventElapsedTime does not timestamp in-graph events.
__global__ void puf_stamp(unsigned long long* dst) {
    unsigned long long t;
    asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t));
    *dst = t;
}

static precision_t* pipeline_raw_grads = NULL;

static void train_epoch_gpu(PuffeRL* pufferl, RolloutBuf src, int slot,
        cudaStream_t stream) {
    Hypers* hypers = &pufferl->hypers;
    RolloutBuf* rollouts = &pufferl->train_rollouts;
    unsigned long long* st = pufferl->profile.stamps + slot * NUM_TE;
    puf_stamp<<<1, 1, 0, stream>>>(st + TE_S);

    int T = src.observations.shape[0];
    int B = src.observations.shape[1];
    int obs_size = (int)src.observations.shape[2];
    int num_atns = (int)src.actions.shape[2];
    int mask_c = src.action_mask.shape[2];
    long obs_elements = (long)T * B * obs_size;
    if (obs_elements > 2147483391L) {
        transpose_obs_wide<<<(obs_elements + BLOCK_SIZE - 1) / BLOCK_SIZE, BLOCK_SIZE, 0, stream>>>(
            rollouts->observations.data, src.observations.data, T, B, obs_size);
    } else {
        transpose_102<<<grid_size(T * B * obs_size), BLOCK_SIZE, 0, stream>>>(
            rollouts->observations.data, src.observations.data, T, B, obs_size);
    }
    transpose_102<<<grid_size(T * B * num_atns), BLOCK_SIZE, 0, stream>>>(
        rollouts->actions.data, src.actions.data, T, B, num_atns);
    transpose_102<<<grid_size(T * B), BLOCK_SIZE, 0, stream>>>(
        rollouts->logprobs.data, src.logprobs.data, T, B, 1);
    transpose_102<<<grid_size(T * B), BLOCK_SIZE, 0, stream>>>(
        rollouts->rewards.data, src.rewards.data, T, B, 1);
    transpose_102<<<grid_size(T * B), BLOCK_SIZE, 0, stream>>>(
        rollouts->terminals.data, src.terminals.data, T, B, 1);
    transpose_102<<<grid_size(T * B), BLOCK_SIZE, 0, stream>>>(
        rollouts->values.data, src.values.data, T, B, 1);
    transpose_102<<<grid_size(T * B * mask_c), BLOCK_SIZE, 0, stream>>>(
        rollouts->action_mask.data, src.action_mask.data, T, B, mask_c);

    clamp_precision_kernel<<<grid_size(
        numel(rollouts->rewards.shape)), BLOCK_SIZE, 0, stream>>>(
        rollouts->rewards.data, -1.0f, 1.0f, numel(rollouts->rewards.shape));

    if (hypers->reset_every_horizon || src.initial_states.data == NULL) {
        cudaMemsetAsync(pufferl->train_state.data, 0,
            numel(pufferl->train_state.shape) * sizeof(precision_t), stream);
    } else {
        Prec slot_st = init_slot(src.initial_states, slot);
        cudaMemcpyAsync(pufferl->train_state.data, slot_st.data,
            numel(pufferl->train_state.shape) * sizeof(precision_t),
            cudaMemcpyDeviceToDevice, stream);
    }
    puf_stamp<<<1, 1, 0, stream>>>(st + TE_MID);

    int batch_size = hypers->total_agents * hypers->horizon;
    int mb_segs = hypers->minibatch_size / hypers->horizon;
    int total_minibatches = hypers->replay_ratio * batch_size / hypers->minibatch_size;
    int n_rows = (int)rollouts->observations.shape[0];
    int Nmb = (int)pufferl->train_buf.mb_advantages.shape[0];
    int Tmb = (int)pufferl->train_buf.mb_advantages.shape[1];
    constexpr int ADV_THREADS = 64;
    int adv_grid = (Nmb + ADV_THREADS - 1) / ADV_THREADS;
    Policy* primary = &pufferl->policies[0];
    for (int mb = 0; mb < total_minibatches; ++mb) {
        int dest_off = (mb * mb_segs) % n_rows;
        TrainGraph graph = pufferl->train_buf;
        graph.mb_obs = slice_rows(rollouts->observations, dest_off, Nmb);
        graph.mb_actions = slice_rows(rollouts->actions, dest_off, Nmb);
        graph.mb_logprobs = slice_rows(rollouts->logprobs, dest_off, Nmb);
        graph.mb_terminals = slice_rows(rollouts->terminals, dest_off, Nmb);
        graph.mb_rewards = slice_rows(rollouts->rewards, dest_off, Nmb);
        graph.mb_values = slice_rows(rollouts->values, dest_off, Nmb);
        graph.mb_action_mask = slice_rows(rollouts->action_mask, dest_off, Nmb);
        graph.mb_state = pufferl->train_state;
        DecoderWeights* dw_train = (DecoderWeights*)primary->weights.decoder;
        Prec p_logstd = {};
        if (dw_train->continuous) {
            p_logstd = dw_train->logstd;
        }
#ifdef PUF_PHASE_PROFILE
        auto* phase=pufferl->profile.phase_stamps+(slot*total_minibatches+mb)*5;
        puf_stamp<<<1,1,0,stream>>>(phase);
#endif
        Prec dec = arch_forward_train(&primary->arch, primary->weights,
            pufferl->train_activs, graph.mb_obs, graph.mb_state,
            graph.mb_terminals, dest_off, graph, p_logstd,
            pufferl->act_sizes, pufferl->ppo_bufs.grad_logits.data,
            pufferl->ppo_bufs.grad_values.data, stream);
#ifdef PUF_PHASE_PROFILE
        puf_stamp<<<1,1,0,stream>>>(phase+1);
#endif
        puff_advantage<<<adv_grid, ADV_THREADS, 0, stream>>>(
            graph.mb_gae_v.data, graph.mb_rewards.data,
            graph.mb_terminals.data,
            hypers->vtrace ? graph.mb_imp.data : NULL,
            graph.mb_advantages.data, graph.mb_gae_v.data,
            hypers->gamma, hypers->gae_lambda,
            hypers->vtrace_rho_clip, hypers->vtrace_c_clip, Nmb, Tmb);
        graph.mb_returns = graph.mb_gae_v;

        ppo_loss_fwd_bwd(dec, p_logstd, graph,
            pufferl->act_sizes, pufferl->losses,
            hypers->clip_coef, hypers->vf_clip_coef, hypers->vf_coef,
            pufferl->ppo_bufs.ent_coef,
            pufferl->ppo_bufs, pufferl->is_continuous, stream);

#ifdef PUF_PHASE_PROFILE
        puf_stamp<<<1,1,0,stream>>>(phase+2);
#endif
        Float grad_logits = pufferl->ppo_bufs.grad_logits;
        Float grad_logstd = pufferl->is_continuous
            ? pufferl->ppo_bufs.grad_logstd : Float();
        Float grad_values = pufferl->ppo_bufs.grad_values;
        arch_backward(&primary->arch, primary->weights, pufferl->train_activs,
            grad_logits, grad_logstd, grad_values, stream);

        if (pipeline_raw_grads && (mb == 0 || mb == total_minibatches - 1)) {
            long n = numel(pufferl->grad.shape);
            cudaMemcpyAsync(pipeline_raw_grads + (mb == 0 ? 0 : n), pufferl->grad.data,
                n * sizeof(precision_t), cudaMemcpyDeviceToDevice, stream);
        }
        if (pufferl->nccl_comm != NULL && hypers->world_size > 1) {
            ncclAllReduce(pufferl->grad.data, pufferl->grad.data,
                numel(pufferl->grad.shape), NCCL_PRECISION, ncclAvg,
                pufferl->nccl_comm, stream);
        }
#ifdef PUF_PHASE_PROFILE
        puf_stamp<<<1,1,0,stream>>>(phase+3);
#endif
        Float update_weights = pufferl->perf_frozen ? pufferl->perf_shadow_master : primary->master_weights;
        precision_t* cast_params = pufferl->perf_frozen ? pufferl->perf_shadow_param.data : primary->param.data;
        bool fused_cast = USE_BF16 && getenv("PUF_FUSED_WEIGHT_CAST") && atoi(getenv("PUF_FUSED_WEIGHT_CAST"));
        muon_step(&pufferl->muon, update_weights,
            pufferl->grad, hypers->max_grad_norm, stream, fused_cast ? cast_params : NULL);
        if (USE_BF16 && !fused_cast) {
            int n = numel(primary->param.shape);
            cast<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(
                pufferl->perf_frozen ? pufferl->perf_shadow_param.data : primary->param.data,
                update_weights.data, n);
        }
#ifdef PUF_PHASE_PROFILE
        puf_stamp<<<1,1,0,stream>>>(phase+4);
#endif
    }
    puf_stamp<<<1, 1, 0, stream>>>(st + TE_E);
}

void train_impl(PuffeRL* pufferl, RolloutBuf* src_arg) {
    Hypers* hypers = &pufferl->hypers;
    RolloutBuf src = src_arg ? *src_arg : pufferl->rollouts;
    cudaStream_t train_stream = pufferl->train_stream;

    int batch_size = hypers->total_agents * hypers->horizon;
    bool anneal_lr = hypers->anneal_lr;
    int current_epoch = pufferl->epoch;
    Muon* muon = &pufferl->muon;

    // Schedule over this rank's train epochs (same as outer loop), not global
    // total_timesteps/batch — multi-GPU would otherwise only traverse 1/W of the
    // cosine and never reach min_lr / min_ent.
    int total_epochs = hypers->total_timesteps / hypers->world_size / batch_size;
    if (anneal_lr) {
        float lr_min = hypers->min_lr_ratio * hypers->lr;
        float lr = cosine_annealing(hypers->lr, lr_min, current_epoch, total_epochs);
        cudaMemcpy(muon->lr, &lr, sizeof(float), cudaMemcpyHostToDevice);
    }

    // Annealed entropy coefficient — same cosine shape as lr. With PG signal
    // alive, the entropy bonus that kept early-training exploratory becomes
    // load-bearing dead weight late in training; cosine-decay frees the policy
    // to commit harder on what it has already learned.
    float current_ent_coef = hypers->ent_coef;
    if (hypers->anneal_ent_coef) {
        float ent_min = hypers->min_ent_coef_ratio * hypers->ent_coef;
        current_ent_coef = cosine_annealing(
            hypers->ent_coef, ent_min, current_epoch, total_epochs);
    }
    // Host write + H2D stay outside the graph; device ptr is what kernels read.
    cudaMemcpyAsync(pufferl->ppo_bufs.ent_coef, &current_ent_coef,
        sizeof(float), cudaMemcpyHostToDevice, train_stream);

    int slot = hypers->async ? pufferl->async_ready_slot : 0;
    int total_minibatches = hypers->replay_ratio * batch_size / hypers->minibatch_size;
    bool first = hypers->cudagraphs && pufferl->train_cudagraph[slot] == NULL;
    profile_begin("train_forward_backward", hypers->profile);
    if (first) {
        double t_cap = wall_clock();
        assert(cudaStreamBeginCapture(
            train_stream, cudaStreamCaptureModeThreadLocal)
            == cudaSuccess && "cudaStreamBeginCapture failed");
        train_epoch_gpu(pufferl, src, slot, train_stream);
        cudaGraph_t graph;
        cudaError_t capture_error = cudaStreamEndCapture(train_stream, &graph);
        if (capture_error != cudaSuccess) fprintf(stderr,"CAPTURE_ERROR %s\n",cudaGetErrorString(capture_error));
        assert(capture_error == cudaSuccess && "cudaStreamEndCapture failed");
        assert(cudaGraphInstantiate(
            &pufferl->train_cudagraph[slot], graph, 0)
            == cudaSuccess && "cudaGraphInstantiate failed");
        cudaGraphDestroy(graph);
        double dt = wall_clock() - t_cap;
        pufferl->start_time += dt;
        pufferl->last_log_time += dt;
    }
    if (hypers->cudagraphs) {
        cudaGraphLaunch(pufferl->train_cudagraph[slot], train_stream);
    } else {
        train_epoch_gpu(pufferl, src, slot, train_stream);
    }
    profile_end(hypers->profile);

    cudaStreamSynchronize(train_stream);

    if (total_minibatches > 0) {
        unsigned long long h[NUM_TE];
        cudaMemcpy(h, pufferl->profile.stamps + slot * NUM_TE,
            sizeof(h), cudaMemcpyDeviceToHost);
        pufferl->profile.accum[PROF_TRAIN_MISC] +=
            (float)(h[TE_MID] - h[TE_S]) * 1e-6f;
        pufferl->profile.accum[PROF_TRAIN_MODEL] +=
            (float)(h[TE_E] - h[TE_MID]) * 1e-6f;
    }
#ifdef PUF_PHASE_PROFILE
    if(total_minibatches>0) {
        auto* h=(unsigned long long*)malloc(total_minibatches*5*sizeof(unsigned long long));
        assert(cudaMemcpy(h,pufferl->profile.phase_stamps+slot*total_minibatches*5,total_minibatches*5*sizeof(unsigned long long),cudaMemcpyDeviceToHost)==cudaSuccess);
        double ms[4]={};for(int i=0;i<total_minibatches;i++)for(int j=0;j<4;j++)ms[j]+=(h[i*5+j+1]-h[i*5+j])*1e-6;
        fprintf(stderr,"TRAIN_PHASE epoch=%d forward_ms=%.6f loss_ms=%.6f backward_ms=%.6f optimizer_ms=%.6f\n",current_epoch,ms[0],ms[1],ms[2],ms[3]);free(h);
    }
#endif
    pufferl->epoch += 1;
}

#include "pipeline_bench.cuh"

// Load policy weights (flat fp32 checkpoint). Safe between rollouts —
// graphs hold the pointer, not a copy of the data.
// Checkpoint I/O (load/save weights).
void mkdir_p(const char* path) {
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char* p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            assert((mkdir(tmp, 0777) == 0 || errno == EEXIST)
                && "failed to create directory");
            *p = '/';
        }
    }
    assert((mkdir(tmp, 0777) == 0 || errno == EEXIST)
        && "failed to create directory");
}

void puf_find_latest_checkpoint(const char* dir,
        char* out, size_t out_size, time_t* best_time) {
    DIR* dp = opendir(dir);
    if (!dp) {
        return;
    }

    struct dirent* ent = NULL;
    while ((ent = readdir(dp))) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
            continue;
        }

        char path[4096];
        snprintf(path, sizeof(path), "%s/%s", dir, ent->d_name);

        struct stat st;
        if (stat(path, &st) != 0) {
            continue;
        }

        if (S_ISDIR(st.st_mode)) {
            puf_find_latest_checkpoint(path, out, out_size, best_time);
        } else if (S_ISREG(st.st_mode)) {
            size_t plen = strlen(path);
            if (plen < 4 || strcmp(path + plen - 4, ".bin") != 0) continue;
            if (st.st_ctime < *best_time) continue;
            *best_time = st.st_ctime;
            snprintf(out, out_size, "%s", path);
        }
    }

    closedir(dp);
}

const char* puf_checkpoint_path_key(Ini* ini, const char* key,
        char* out, size_t out_size) {
    const char* load_path = puf_ini_get_str(ini, "base", key);
    if (!load_path || strcmp(load_path, "None") == 0) {
        return NULL;
    }

    if (strcmp(load_path, "latest") != 0) {
        return load_path;
    }

    char root[2048];
    snprintf(root, sizeof(root), "%s/%s",
        puf_ini_get_str(ini, "base", "checkpoint_dir"),
        puf_ini_get_str(ini, "base", "env_name"));

    out[0] = 0;
    time_t best_time = 0;
    puf_find_latest_checkpoint(root, out, out_size, &best_time);
    assert(out[0] && "no .bin checkpoints found");
    return out;
}

void puf_save_weights(PuffeRL* p, const char* path) {
    Float mw = p->policies[0].master_weights;
    int64_t nbytes = numel(mw.shape) * sizeof(float);
    char* buf = (char*)malloc(nbytes);
    cudaMemcpy(buf, mw.data, nbytes, cudaMemcpyDeviceToHost);
    char tmp[4096];
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d", path, getpid());
    FILE* fp = fopen(tmp, "wb");
    assert(fp && "failed to open weights for writing");
    assert(fwrite(buf, 1, nbytes, fp) == (size_t)nbytes
        && "failed to write weights");
    fclose(fp);
    free(buf);
    assert(rename(tmp, path) == 0 && "failed to publish weights");
}

void puf_load_weights_into(Float dst, Prec params,
        cudaStream_t stream, const char* path) {
    int64_t nbytes = numel(dst.shape) * sizeof(float);
    FILE* fp = fopen(path, "rb");
    assert(fp && "failed to open weights for reading");
    char* buf = (char*)malloc(nbytes);
    size_t nread = fread(buf, 1, nbytes, fp);
    fclose(fp);
    assert((int64_t)nread == nbytes && "failed to read weights");
    cudaMemcpy(dst.data, buf, nbytes, cudaMemcpyHostToDevice);
    free(buf);
    if (USE_BF16) {
        int n = numel(params.shape);
        cast<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(params.data, dst.data, n);
    }
}

// Load weights into policies[i] (full index; 0 = trainable, i>0 = frozen).
void pufferl_load_policy(PuffeRL* pufferl, int i, const char* path) {
    assert(i >= 0 && i < pufferl->num_policies);
    Policy* pol = &pufferl->policies[i];
    puf_load_weights_into(pol->master_weights, pol->param,
        pufferl->default_stream, path);
    cudaDeviceSynchronize();
}

// fp32 master weights: alias param buffer in float mode; separate fp32 copy in bf16.
// cast_now: copy param→master now (primary after init). Frozen policies load later.
static void master_weights_setup(Float* mw, Prec* param,
        bool cast_now, cudaStream_t stream) {
    long n = numel(param->shape);
    if (USE_BF16) {
        *mw = (Float){.shape = {n}};
        cudaMalloc((void**)&mw->data, n * sizeof(float));
        if (cast_now) {
            cast<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(mw->data, param->data, n);
        }
    } else {
        *mw = (Float){.data = (float*)param->data, .shape = {n}};
    }
}

PuffeRL* create_pufferl(Ini* ini, TrainContext* ctx) {
    Hypers hypers = {
        .horizon = puf_ini_get(ini, "train", "horizon"),
        .total_agents = puf_ini_get(ini, "vec", "total_agents"),
        .num_buffers = puf_ini_get(ini, "vec", "num_buffers"),
        .hidden_size = puf_ini_get(ini, "policy", "hidden_size"),
        .num_layers = puf_ini_get(ini, "policy", "num_layers"),
        .lr = puf_ini_get(ini, "train", "learning_rate"),
        .min_lr_ratio = puf_ini_get(ini, "train", "min_lr_ratio"),
        .anneal_lr = puf_ini_get(ini, "train", "anneal_lr") != 0,
        .momentum = puf_ini_get(ini, "train", "momentum"),
        .minibatch_size = puf_ini_get(ini, "train", "minibatch_size"),
        .replay_ratio = puf_ini_get(ini, "train", "replay_ratio"),
        .total_timesteps = puf_ini_get(ini, "train", "total_timesteps"),
        .max_grad_norm = puf_ini_get(ini, "train", "max_grad_norm"),
        .clip_coef = puf_ini_get(ini, "train", "clip_coef"),
        .vf_clip_coef = puf_ini_get(ini, "train", "vf_clip_coef"),
        .vf_coef = puf_ini_get(ini, "train", "vf_coef"),
        .ent_coef = puf_ini_get(ini, "train", "ent_coef"),
        .min_ent_coef_ratio = puf_ini_get(ini, "train", "min_ent_coef_ratio"),
        .anneal_ent_coef = puf_ini_get(ini, "train", "anneal_ent_coef") != 0,
        .gamma = puf_ini_get(ini, "train", "gamma"),
        .gae_lambda = puf_ini_get(ini, "train", "gae_lambda"),
        .vtrace = puf_ini_get(ini, "train", "vtrace") != 0,
        .vtrace_rho_clip = puf_ini_get(ini, "train", "vtrace_rho_clip"),
        .vtrace_c_clip = puf_ini_get(ini, "train", "vtrace_c_clip"),
        .async = puf_ini_get(ini, "base", "async") != 0,
        .reset_every_horizon = puf_ini_get(ini, "base", "reset_every_horizon") != 0,
        .cudagraphs = puf_ini_get(ini, "base", "cudagraphs") >= 0,
        .profile = puf_ini_get(ini, "base", "profile") != 0,
        .rank = ctx->rank,
        .world_size = ctx->world_size,
        .gpu_id = ctx->gpu_id,
        .num_threads = puf_ini_get(ini, "vec", "num_threads"),
        .seed = puf_ini_get(ini, "base", "seed"),
    };
    Dict vec_kwargs = {0};
    dict_copy(&vec_kwargs, puf_ini_section(ini, "vec", 0));
    Dict* env_kwargs = puf_ini_section(ini, "env", 0);
    ncclUniqueId* nccl_id = ctx->nccl_id;

    PuffeRL* pufferl = (PuffeRL*)calloc(1, sizeof(PuffeRL));
    pufferl->hypers = hypers;
    snprintf(pufferl->env_name, sizeof(pufferl->env_name), "%s", PUFFER_ENV_NAME);

    cudaSetDevice(hypers.gpu_id);
    if(const char* wait=getenv("PUF_CUDA_WAIT")) {
        unsigned flags=0;assert(cudaGetDeviceFlags(&flags)==cudaSuccess);
        unsigned mode=strcmp(wait,"block")==0?cudaDeviceScheduleBlockingSync:cudaDeviceScheduleYield;
        assert(cudaSetDeviceFlags((flags & ~cudaDeviceScheduleMask)|mode)==cudaSuccess);
        fprintf(stderr,"CUDA_WAIT mode=%s original_flags=%u\n",wait,flags);
    }
    cublas_init_handle();

    if (hypers.world_size > 1) {
        ncclCommInitRank(&pufferl->nccl_comm, hypers.world_size, *nccl_id, hypers.rank);
        printf("Rank %d/%d: NCCL initialized\n", hypers.rank, hypers.world_size);
    }

    pufferl->seed = (ulong)hypers.seed + hypers.rank;

    // GPU tensors allocated into pufferl->env; vec aliases them.
    int total_agents = dict_get(&vec_kwargs, "total_agents");
    int num_buffers = dict_get(&vec_kwargs, "num_buffers");
    VecEnv* vec = (VecEnv*)calloc(1, sizeof(VecEnv));
    vec->total_agents = total_agents;
    vec->buffers = num_buffers;
    vec->agents_per_buf = total_agents / num_buffers;
    // Total policies including trainable policies[0]. Default 1 = train only.
    int num_policies = dict_get(&vec_kwargs, "num_policies");
    if (num_policies < 1) {
        num_policies = 1;
    }
    // GPU envs have no per-env tags / frozen layout — selfplay and match stay CPU-only.
    assert(!(PUF_BACKEND == PUF_GPU
            && (num_policies > 1 || puf_ini_get(ini, "selfplay", "enabled")))
        && "GPU env backend does not support selfplay or multi-policy (match)");

    // Discrete action layout. Continuous dims are size 1. Mask width is act_n.
    int num_action_heads = NUM_ATNS;
    int act_sizes[] = ACT_SIZES;
    int act_n = 0;
    int n_cont = 0;
    int n_disc = 0;
    for (int i = 0; i < num_action_heads; i++) {
        if (act_sizes[i] == 1) {
            n_cont++;
        } else {
            n_disc++;
        }
        act_n += act_sizes[i];
    }
    assert(!(n_cont > 0 && n_disc > 0)
        && "mixed continuous/discrete action spaces not supported");
    bool is_continuous = n_cont > 0;
    pufferl->is_continuous = is_continuous;
    vec->num_policies = num_policies;
    vec->policy_layout = (int*)calloc(1, (vec->num_policies + 1) * sizeof(int));
    vec->mask_size = act_n;

    // Device env IO (EnvBuf).
    pufferl->env = {
        .obs =         {.shape = {total_agents, OBS_SIZE}},
        .actions =     {.shape = {total_agents, NUM_ATNS}},
        .rewards =     {.shape = {total_agents}},
        .terminals =   {.shape = {total_agents}},
        .action_mask = {.shape = {total_agents, act_n}},
    };
    EnvBuf* env = &pufferl->env;
    size_t mask_bytes = total_agents * act_n * sizeof(unsigned char);
    cudaMalloc((void**)&env->obs.data, total_agents * OBS_SIZE * sizeof(obs_t));
    cudaMalloc((void**)&env->actions.data, total_agents * NUM_ATNS * sizeof(float));
    cudaMalloc((void**)&env->rewards.data, total_agents * sizeof(float));
    cudaMalloc((void**)&env->terminals.data, total_agents * sizeof(float));
    cudaMalloc((void**)&env->action_mask.data, mask_bytes);
    cudaMemset(env->obs.data, 0, total_agents * OBS_SIZE * sizeof(obs_t));
    cudaMemset(env->actions.data, 0, total_agents * NUM_ATNS * sizeof(float));
    cudaMemset(env->rewards.data, 0, total_agents * sizeof(float));
    cudaMemset(env->terminals.data, 0, total_agents * sizeof(float));
    cudaMemset(env->action_mask.data, 1, mask_bytes);

    env_setup(pufferl, vec, &vec_kwargs, env_kwargs);
    pufferl->vec = vec;

    cudaMalloc((void**)&pufferl->profile.stamps,
        2 * NUM_TE * sizeof(unsigned long long));
#ifdef PUF_PHASE_PROFILE
    int nphase=(int)(hypers.replay_ratio*hypers.total_agents*hypers.horizon/hypers.minibatch_size);
    assert(cudaMalloc(&pufferl->profile.phase_stamps,2*nphase*5*sizeof(unsigned long long))==cudaSuccess);
#endif
    if (PUF_BACKEND == PUF_GPU) {
        int H = hypers.horizon;
        pufferl->profile.rollout_ev = (cudaEvent_t*)calloc(
            1, EV_T * H * sizeof(cudaEvent_t));
        for (int i = 0; i < EV_T * H; i++) {
            assert(cudaEventCreate(&pufferl->profile.rollout_ev[i]) == cudaSuccess);
        }
    }
    nvmlInit();
    nvmlDeviceGetHandleByIndex(hypers.gpu_id, &pufferl->nvml_device);

    int input_size = OBS_SIZE;
    int hidden_size = hypers.hidden_size;
    int num_layers = hypers.num_layers;
    int decoder_output_size = is_continuous ? num_action_heads : act_n;
    int minibatch_segments = hypers.minibatch_size / hypers.horizon;
    int B_TT = minibatch_segments * hypers.horizon;
    int horizon = hypers.horizon;
    int agents_per_buf = total_agents / num_buffers;

    // Dedicated learner stream (always non-default; nonblocking when async).
    if (hypers.async) {
        assert(cudaStreamCreateWithFlags(
            &pufferl->train_stream, cudaStreamNonBlocking) == cudaSuccess);
    } else {
        assert(cudaStreamCreate(&pufferl->train_stream) == cudaSuccess);
    }

    cublas_init_stream(pufferl->train_stream);
    Allocator* acts = &pufferl->activ_alloc;
    Allocator* grads = &pufferl->grads_alloc;

    // All policies: policies[0] trainable, rest historical/frozen (rollout-only).
    int hist_hidden = dict_get(&vec_kwargs, "hist_policy_hidden_size");
    int hist_layers = dict_get(&vec_kwargs, "hist_policy_num_layers");
    pufferl->num_policies = vec->num_policies;
    assert(!(pufferl->num_policies > 1 && (hist_hidden <= 0 || hist_layers <= 0))
        && "num_policies > 1 requires hist_policy_hidden_size and hist_policy_num_layers > 0");
    pufferl->policies = (Policy*)calloc(1, pufferl->num_policies * sizeof(Policy));

    for (int b = 0; b < pufferl->num_policies; b++) {
        Policy* pol = &pufferl->policies[b];
        pol->frozen = (b > 0);
        int h = pol->frozen ? hist_hidden : hidden_size;
        int L = pol->frozen ? hist_layers : num_layers;
        int slice = vec->policy_layout[b + 1] - vec->policy_layout[b];
        assert(slice > 0 && "policy has no agents");

        pol->arch = build_arch(input_size, h, L,
            decoder_output_size, is_continuous, hypers.horizon);
        pol->weights = weights_create(&pol->arch, &pol->params_alloc);
        Allocator* aalloc = pol->frozen ? &pol->activ_alloc : acts;
        pol->buf_acts = (Activations*)calloc(
            1, num_buffers * sizeof(Activations));
        pol->buffer_states = (Prec*)calloc(1, num_buffers * sizeof(Prec));
        for (int i = 0; i < num_buffers; i++) {
            pol->buf_acts[i] = arch_reg_rollout(
                &pol->arch, pol->weights, aalloc, slice);
            pol->buffer_states[i] = {.shape = {L, slice, h}};
            alloc_register(aalloc, &pol->buffer_states[i]);
        }
    }

    // Train-only extras on policies[0] (trainable).
    Policy* primary = &pufferl->policies[0];
    if (hypers.async) {
        pufferl->actor_weights = weights_create(
            &primary->arch, &pufferl->weight_alloc);
    }
    pufferl->train_activs = arch_reg_train(
        &primary->arch, primary->weights, acts, grads, B_TT);

    // Async is Cleanba 2-slot only (lag 1). Sync uses a single slot.
    int async_slots = hypers.async ? 2 : 1;
    pufferl->async_num_slots = async_slots;
    int rollout_horizon = async_slots * horizon;
    register_rollout_buffers(&pufferl->rollouts,
        acts, rollout_horizon, total_agents, input_size, num_action_heads, act_n);
#ifdef PUF_REUSE_ROLLOUT
    assert(PUF_BACKEND==PUF_CPU);
    register_rollout_buffers(&pufferl->step_rollouts,acts,1,total_agents,input_size,num_action_heads,act_n);
#endif
    // Carry path: per-slot initial RNN states. reset_every_horizon zeros train_state.
    if (!hypers.reset_every_horizon) {
        pufferl->rollouts.initial_states = {
            .shape = {async_slots, num_layers, total_agents, hidden_size}};
        alloc_register(acts, &pufferl->rollouts.initial_states);
    }
    register_train_buffers(pufferl->train_buf, acts, minibatch_segments, horizon);
    register_rollout_buffers(&pufferl->train_rollouts,
        acts, total_agents, horizon, input_size, num_action_heads, act_n);
    register_ppo_buffers(pufferl->ppo_bufs, acts, minibatch_segments,
        hypers.horizon, decoder_output_size, is_continuous);
    pufferl->train_state = {.shape = {num_layers, total_agents, hidden_size}};
    alloc_register(acts, &pufferl->train_state);

    cudaMalloc((void**)&pufferl->rng_offset, (num_buffers + 1) * sizeof(long));
    cudaMemset(pufferl->rng_offset, 0, (num_buffers + 1) * sizeof(long));
    cudaMalloc((void**)&pufferl->act_sizes, num_action_heads * sizeof(int));
    cudaMalloc((void**)&pufferl->losses, NUM_LOSSES * sizeof(float));

    muon_init(&pufferl->muon, &primary->params_alloc, hypers.momentum, acts);

    // Allocate all policy param/activ pools, then train grads + shared acts.
    for (int b = 0; b < pufferl->num_policies; b++) {
        Policy* pol = &pufferl->policies[b];
        alloc_create(&pol->params_alloc);
        if (pol->frozen) {
            alloc_create(&pol->activ_alloc);
        }
        pol->param = {
            .data = (precision_t*)pol->params_alloc.mem,
            .shape = {pol->params_alloc.total_elems},
        };
    }
    if (hypers.async) {
        alloc_create(&pufferl->weight_alloc);
    }
    alloc_create(grads);
    alloc_create(acts);

    pufferl->grad = {.data = (precision_t*)grads->mem, .shape = {grads->total_elems}};
    muon_bind_batches(&pufferl->muon,pufferl->grad);
    if (hypers.async) {
        pufferl->actor_param = {
            .data = (precision_t*)pufferl->weight_alloc.mem,
            .shape = {pufferl->weight_alloc.total_elems},
        };
    }

    ulong init_seed = hypers.seed;
    weights_init(&primary->arch,
        primary->weights, &init_seed, pufferl->default_stream);
    // Primary: cast param→master now. Frozen: load later via pufferl_load_policy.
    for (int b = 0; b < pufferl->num_policies; b++) {
        Policy* pol = &pufferl->policies[b];
        master_weights_setup(&pol->master_weights, &pol->param,
            !pol->frozen, pufferl->default_stream);
    }
    if (hypers.async) {
        puf_copy(&pufferl->actor_param, &primary->param, pufferl->default_stream);
        cudaStreamSynchronize(pufferl->default_stream);
    }

    int benchmark_reference_agents = getenv("PUF_BENCH_REFERENCE_AGENTS") ? atoi(getenv("PUF_BENCH_REFERENCE_AGENTS")) : 0;
    // Per-buffer persistent RNG states
    pufferl->rng_states = (curandStatePhilox4_32_10_t**)calloc(
        1, num_buffers * sizeof(curandStatePhilox4_32_10_t*));
    for (int i = 0; i < num_buffers; i++) {
        cudaMalloc((void**)&pufferl->rng_states[i],
            agents_per_buf * sizeof(curandStatePhilox4_32_10_t));
        cudaMemset(pufferl->rng_states[i], 0,
            agents_per_buf * sizeof(curandStatePhilox4_32_10_t));
        rng_init<<<grid_size(agents_per_buf), BLOCK_SIZE>>>(
            pufferl->rng_states[i], pufferl->seed + (benchmark_reference_agents ? 0 : i), agents_per_buf,
            i * agents_per_buf, benchmark_reference_agents);
    }

    if (const char* proof = getenv("PUF_BENCH_RNG_PROOF")) {
        size_t bytes = agents_per_buf * sizeof(curandStatePhilox4_32_10_t);
        void* host = malloc(bytes); assert(host);
        FILE* file = fopen(proof, "wb"); assert(file);
        for (int i = 0; i < num_buffers; i++) {
            cudaError_t rc = cudaMemcpy(host, pufferl->rng_states[i], bytes, cudaMemcpyDeviceToHost);
            assert(rc == cudaSuccess); assert(fwrite(host, 1, bytes, file) == bytes);
        }
        assert(fclose(file) == 0); free(host);
    }

    // Post-create initialization
    cudaMemcpy(pufferl->act_sizes, act_sizes,
        num_action_heads*sizeof(int), cudaMemcpyHostToDevice);
    cudaMemset(pufferl->losses, 0, NUM_LOSSES * sizeof(float));
    cudaMemcpy(pufferl->muon.lr, &hypers.lr, sizeof(float), cudaMemcpyHostToDevice);
    cudaMemset(pufferl->muon.mb.data, 0, numel(pufferl->muon.mb.shape) * sizeof(float));

#ifdef PUFFER_NETHACK
    nethack_policy_init(ini);
#endif

    // CPU: per-step net graphs. GPU: full-horizon. Both captured on first use.
    if (hypers.cudagraphs && PUF_BACKEND != PUF_GPU) {
        int rollout_graph_slots = pufferl->async_num_slots;
        pufferl->rollout_graphs = (cudaGraphExec_t*)calloc(1,
            rollout_graph_slots*horizon*num_buffers*sizeof(cudaGraphExec_t));
    }
    if (const char* value = getenv("PUF_ACTOR_CACHE_MB")) {
        int requested_mib = atoi(value);
        assert(requested_mib >= 0);
        if (requested_mib) {
            assert(hypers.async);
            int limit = 0, max_window = 0;
            assert(cudaDeviceGetAttribute(&limit, cudaDevAttrMaxPersistingL2CacheSize,
                hypers.gpu_id) == cudaSuccess);
            assert(cudaDeviceGetAttribute(&max_window, cudaDevAttrMaxAccessPolicyWindowSize,
                hypers.gpu_id) == cudaSuccess);
            size_t reserve = (size_t)requested_mib * 1024 * 1024;
            assert(reserve <= (size_t)limit);
            size_t bytes = numel(pufferl->actor_param.shape) * sizeof(precision_t);
            assert(bytes <= (size_t)max_window);
            assert(cudaDeviceSetLimit(cudaLimitPersistingL2CacheSize, reserve) == cudaSuccess);
            size_t actual = 0;
            assert(cudaDeviceGetLimit(&actual, cudaLimitPersistingL2CacheSize) == cudaSuccess);
            pufferl->actor_cache.base_ptr = pufferl->actor_param.data;
            pufferl->actor_cache.num_bytes = bytes;
            pufferl->actor_cache.hitRatio = reserve < bytes ? (float)reserve / bytes : 1.0f;
            pufferl->actor_cache.hitProp = cudaAccessPropertyPersisting;
            pufferl->actor_cache.missProp = cudaAccessPropertyNormal;
            fprintf(stderr, "ACTOR_CACHE requested=%zu actual=%zu bytes=%zu ratio=%.9f\n",
                reserve, actual, bytes, pufferl->actor_cache.hitRatio);
        }
    }
    pufferl->streams = (cudaStream_t*)calloc(1, num_buffers * sizeof(cudaStream_t));
    int infer_high = 0, infer_low = 0;
    bool infer_priority = getenv("PUF_INFER_PRIORITY") && atoi(getenv("PUF_INFER_PRIORITY"));
    if (infer_priority)
        assert(cudaDeviceGetStreamPriorityRange(&infer_low, &infer_high) == cudaSuccess);
    for (int i = 0; i < num_buffers; i++) {
        if (hypers.async && infer_priority) {
            assert(cudaStreamCreateWithPriority(&pufferl->streams[i],
                cudaStreamNonBlocking, infer_high) == cudaSuccess);
            int actual = 0;
            assert(cudaStreamGetPriority(pufferl->streams[i], &actual) == cudaSuccess);
            assert(actual == infer_high);
            fprintf(stderr, "INFER_PRIORITY buffer=%d requested=%d actual=%d low=%d\n",
                i, infer_high, actual, infer_low);
        } else if (hypers.async) {
            assert(cudaStreamCreateWithFlags(
                &pufferl->streams[i], cudaStreamNonBlocking) == cudaSuccess);
        } else {
            assert(cudaStreamCreate(&pufferl->streams[i]) == cudaSuccess);
        }
        if (pufferl->actor_cache.num_bytes) {
            cudaStreamAttrValue attr = {};
            attr.accessPolicyWindow = pufferl->actor_cache;
            assert(cudaStreamSetAttribute(pufferl->streams[i],
                cudaStreamAttributeAccessPolicyWindow, &attr) == cudaSuccess);
        }
    }

    if (getenv("PUF_GREEN_SM")) { green_streams(pufferl->streams, num_buffers, atoi(getenv("PUF_GREEN_SM")), pufferl->actor_cache); if (getenv("PUF_GREEN_TRAIN")) green_train(pufferl); }
    if (PUF_BACKEND == PUF_GPU) cublas_init_stream(pufferl->streams[0]);
    env_start(pufferl);

    if (hypers.profile && !getenv("PUF_SIZE_CAPTURE")) {
        cudaDeviceSynchronize();
        cudaProfilerStart();
    }

    double now = wall_clock();
    pufferl->start_time = now;
    pufferl->last_log_time = now;
    pufferl->last_log_step = 0;

    dict_clear(&vec_kwargs);
    return pufferl;
}

// OS reclaims memory/CUDA context on exit. This is the intended design.
// All memory is allocated up front and static across training.
// Skip cudaDeviceSynchronize/ncclCommDestroy: captured NCCL graphs deadlock DP.
void close_pufferl(PuffeRL* p) {
    if (p->hypers.profile && !getenv("PUF_SKIP_PROF_STOP")) {
        cudaProfilerStop();
    }
    nvmlShutdown();
    env_close(p->vec);
}

// Dashboard
static int puf_dashboard_tty = 0;
static int puf_dashboard_last_rows = 0;
static int puf_dashboard_last_cols = 0;
static int puf_dashboard_frame = 0;

#define PUF_DASH_W 80
#define PUF_DASH_BASE_ROWS 12
#define PUF_DASH_MAX_USER_ROWS 15

// Colors no-op when not a TTY.
#define PUF_A  (puf_dashboard_tty ? "\033[96m" : "")
#define PUF_W  (puf_dashboard_tty ? "\033[97m" : "")
#define PUF_G  (puf_dashboard_tty ? "\033[90m" : "")
#define PUF_R  (puf_dashboard_tty ? "\033[0m" : "")

static void dash_eol(void) {
    if (puf_dashboard_tty) {
        printf("\033[K");
    }
    putchar('\n');
}

static void dash_end(void) {
    if (puf_dashboard_tty) {
        printf("\033[J\033[?2026l");
    }
    fflush(stdout);
}

// Right-align into w cols (truncate if long). Gray unit letters
static void dash_cell(const char* s, int w) {
    int n = (int)strlen(s);
    if (n > w) {
        n = w;
    }
    int numeric = 0;
    for (int i = 0; i < n; i++) {
        numeric |= (s[i] >= '0' && s[i] <= '9');
    }
    printf("%s%*s", PUF_W, w - n, "");
    for (int i = 0; i < n; i++) {
        int unit = numeric && strchr("%KMBTGdhms", s[i]);
        printf("%s%c", unit ? PUF_G : PUF_W, s[i]);
    }
    printf("%s", PUF_R);
}

static void dash_rule(const char* left, const char* right) {
    printf("%s%s", PUF_W, left);
    for (int i = 0; i < PUF_DASH_W - 2; i++) printf("─");
    printf("%s%s", right, PUF_R);
    dash_eol();
}

static void dash_blank(void) {
    printf("%s│%*s│%s", PUF_W, PUF_DASH_W - 2, "", PUF_R);
    dash_eol();
}

static void dash_abbrev(char* out, size_t n, double val) {
    const char* suf[] = {"", "K", "M", "B", "T"};
    int i = 0;
    while (val >= 1000.0 && i < 4) {
        val /= 1000.0;
        i++;
    }
    snprintf(out, n, "%.1f%s", val, suf[i]);
}

// <1s = ms; sub-hour keeps ms; longer → d/h/m/s.
static void dash_duration(char* out, size_t n, double sec) {
    if (sec < 0) {
        sec = 0;
    }
    long ms = (long)(sec * 1000.0 + 0.5);
    if (ms < 1000) {
        snprintf(out, n, "%ldms", ms);
    } else if (ms < 60000) {
        snprintf(out, n, "%lds %03ldms", ms / 1000, ms % 1000);
    } else if (ms < 3600000) {
        snprintf(out, n, "%ldm %02lds %03ldms",
            ms / 60000, (ms / 1000) % 60, ms % 1000);
    } else {
        long s = ms / 1000;
        snprintf(out, n, "%ldd %ldh %ldm %lds",
            s / 86400, (s / 3600) % 24, (s / 60) % 60, s % 60);
    }
}

// Missing keys keep last train values when merged into last_log.
static double dash_num(Dict* log, const char* key, double fallback) {
    DictItem* it = dict_find(log, key);
    return it ? it->value : fallback;
}

void puf_dashboard_print(Ini* ini, PuffeRL* p, Dict* log, int epoch) {
    puf_dashboard_tty = isatty(STDOUT_FILENO);
    int term_rows = 1000, term_cols = PUF_DASH_W;
    if (puf_dashboard_tty) {
        struct winsize ws;
        if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0) {
            if (ws.ws_row > 0) term_rows = ws.ws_row;
            if (ws.ws_col > 0) term_cols = ws.ws_col;
        }
    }

    const char* env_name = puf_ini_get_str(ini, "base", "env_name");
    double steps = dash_num(log, "agent_steps",
        (double)p->global_step * p->hypers.world_size);
    double sps = dash_num(log, "SPS", 0);
    long configured = puf_ini_get(ini, "train", "total_timesteps");
    long local_batch = (long)p->hypers.total_agents * p->hypers.horizon;
    long local_steps = configured / p->hypers.world_size;
    double target = (double)((local_steps / local_batch) * local_batch * p->hypers.world_size);
    double remain_sec = sps > 0 && target > steps ? (target - steps) / sps : 0;
    double rollout = dash_num(log, "perf/rollout", 0);
    double train_time = dash_num(log, "perf/train", 0);
    double perf_total = rollout + train_time;

    char params[32], steps_s[32], sps_s[32], uptime[64], remaining[64], epoch_s[32];
    dash_abbrev(params, sizeof(params), (double)numel(p->policies[0].master_weights.shape));
    dash_abbrev(steps_s, sizeof(steps_s), steps);
    dash_abbrev(sps_s, sizeof(sps_s), sps);
    double up = dash_num(log, "uptime", wall_clock() - p->start_time);
    dash_duration(uptime, sizeof(uptime), up);
    dash_duration(remaining, sizeof(remaining), remain_sec);
    snprintf(epoch_s, sizeof(epoch_s), "%d", epoch);

    if (puf_dashboard_tty) {
        printf("\033[?2026h");
        if (term_rows != puf_dashboard_last_rows || term_cols != puf_dashboard_last_cols) {
            printf("\033[H\033[J");
        } else {
            printf("\033[H");
        }
        puf_dashboard_last_rows = term_rows;
        puf_dashboard_last_cols = term_cols;
    }
    // Tiny terminal: one-line compact summary.
    if (puf_dashboard_tty && (term_cols < PUF_DASH_W || term_rows <= PUF_DASH_BASE_ROWS)) {
        char compact[512];
        snprintf(compact, sizeof(compact),
            "PufferLib 5.0  env=%s  steps=%s  SPS=%s  score=%.3f  epoch=%s  to_go=%s",
            env_name, steps_s, sps_s, dash_num(log, "env/score", 0), epoch_s, remaining);
        printf("%.*s", term_cols > 1 ? term_cols - 1 : term_cols, compact);
        if (term_rows > 1) {
            dash_eol();
        } else if (puf_dashboard_tty) {
            printf("\033[K");
        }
        dash_end();
        return;
    }

    char gpu[16], vram[32], ram[16];
    snprintf(gpu, sizeof(gpu), "%3.0f%%", dict_get(log, "util/gpu_percent"));
    snprintf(vram, sizeof(vram), "%.1f/%.0fG",
        dict_get(log, "util/vram_used_gb"),
        dict_get(log, "util/vram_total_gb"));
    snprintf(ram, sizeof(ram), "%.1fG", dict_get(log, "util/cpu_mem_gb"));

    int fish_span = 18;
    int fish_pos = (fish_span - 3) - (puf_dashboard_frame++ % (fish_span - 2));

    dash_rule("╭", "╮");
    printf("%s│%s %sPufferLib %s5.0%s%*s%s🐡%s%*s%sGPU%s:%s ",
        PUF_W, PUF_R, PUF_A, PUF_W, PUF_R, fish_pos, "", PUF_A, PUF_R,
        fish_span - 2 - fish_pos, "", PUF_A, PUF_G, PUF_R);
    dash_cell(gpu, 4);
    printf("   %sVRAM%s:%s", PUF_A, PUF_G, PUF_R);
    dash_cell(vram, 10);
    printf("    %sRAM%s:%s", PUF_A, PUF_G, PUF_R);
    dash_cell(ram, 6);
    printf("     %s│%s", PUF_W, PUF_R);
    dash_eol();
    dash_blank();

    // Stats | Perf | Losses — fixed widths sum to 80 with borders/spacing.
    struct {
        const char* a;
        const char* av;
        const char* b;
        const char* perf_key;  // null → use perf_sec
        double perf_sec;
        const char* c;
        const char* loss_key;
    } rows[] = {
        {"Env", env_name, "Evaluate", NULL, rollout, "Losses", "loss/total"},
        {"Params", params, "  Model", "perf/eval_model", 0, "policy", "loss/policy"},
        {"Steps", steps_s, "  Env", "perf/eval_env", 0, "value", "loss/value"},
        {"SPS", sps_s, "  Copy", "perf/eval_copy", 0, "entropy", "loss/entropy"},
        {"Epoch", epoch_s, "Train", NULL, train_time, "old_kl", "loss/old_kl"},
        {"Uptime", uptime, "  Model", "perf/train_model", 0, "kl", "loss/kl"},
        {"To go", remaining, "  Misc", "perf/train_misc", 0, "clipfrac", "loss/clipfrac"},
    };
    for (int i = 0; i < (int)(sizeof(rows) / sizeof(rows[0])); i++) {
        char bt[64], bp[16], cv[32];
        double sec = rows[i].perf_key
            ? dash_num(log, rows[i].perf_key, 0) : rows[i].perf_sec;
        dash_duration(bt, sizeof(bt), sec);
        snprintf(bp, sizeof(bp), "%d%%",
            perf_total > 0 ? (int)(100.0 * sec / perf_total) : 0);
        DictItem* lit = dict_find(log, rows[i].loss_key);
        if (lit) {
            snprintf(cv, sizeof(cv), "%.3f", lit->value);
        } else {
            cv[0] = 0;
        }
        printf("%s│%s %s%-9.9s%s ", PUF_W, PUF_R, PUF_A, rows[i].a, PUF_R);
        dash_cell(rows[i].av, 13);
        printf("    %s%-12.12s%s ", PUF_A, rows[i].b, PUF_R);
        dash_cell(bt, 6);
        putchar(' ');
        dash_cell(bp, 4);
        printf("    %s%-10.10s%s ", PUF_A, rows[i].c, PUF_R);
        dash_cell(cv, 7);
        printf("    %s│%s", PUF_W, PUF_R);
        dash_eol();
    }
    dash_blank();

    int user_rows = PUF_DASH_MAX_USER_ROWS;
    if (puf_dashboard_tty) {
        user_rows = term_rows - PUF_DASH_BASE_ROWS - 1;
        if (user_rows < 0) user_rows = 0;
        if (user_rows > PUF_DASH_MAX_USER_ROWS) user_rows = PUF_DASH_MAX_USER_ROWS;
    }

    char pending_key[128];
    double pending_val = 0;
    int pending = 0, n = 0, max_items = 2 * user_rows;
    for (int i = 0; i < log->size && n < max_items; i++) {
        const char* key = log->items[i].key;
        if (strncmp(key, "env/", 4) != 0 || strcmp(key, "env/n") == 0) continue;
        const char* sk = key + 4;
        if (!pending) {
            snprintf(pending_key, sizeof(pending_key), "%s", sk);
            pending_val = log->items[i].value;
            pending = 1;
        } else {
            char ls[32], rs[32];
            snprintf(ls, sizeof(ls), "%.3f", pending_val);
            snprintf(rs, sizeof(rs), "%.3f", log->items[i].value);
            printf("%s│%s %s%-25.25s%s %s%9.9s%s   %s%-25.25s%s %s%9.9s%s    %s│%s",
                PUF_W, PUF_R, PUF_A, pending_key, PUF_R, PUF_W, ls, PUF_R,
                PUF_A, sk, PUF_R, PUF_W, rs, PUF_R, PUF_W, PUF_R);
            dash_eol();
            pending = 0;
        }
        n++;
    }
    if (pending) {
        char ls[32];
        snprintf(ls, sizeof(ls), "%.3f", pending_val);
        printf("%s│%s %s%-25.25s%s %s%9.9s%s   %-25.25s %9.9s    %s│%s",
            PUF_W, PUF_R, PUF_A, pending_key,
            PUF_R, PUF_W, ls, PUF_R, "", "", PUF_W, PUF_R);
        dash_eol();
    }
    dash_rule("╰", "╯");
    dash_end();
}

void log_util(PuffeRL* p, Dict* out) {
    nvmlUtilization_t util;
    nvmlDeviceGetUtilizationRates(p->nvml_device, &util);
    dict_set(out, "util/gpu_percent", (double)util.gpu);

    size_t cuda_free;
    size_t cuda_total;
    cudaMemGetInfo(&cuda_free, &cuda_total);
    dict_set(out, "util/vram_used_gb",
        (double)(cuda_total - cuda_free) / (1024.0 * 1024.0 * 1024.0));
    dict_set(out, "util/vram_total_gb",
        (double)cuda_total / (1024.0 * 1024.0 * 1024.0));

    long rss_kb = 0;
    FILE* status = fopen("/proc/self/status", "r");
    if (status) {
        char line[256];
        while (fgets(line, sizeof(line), status)) {
            if (sscanf(line, "VmRSS: %ld", &rss_kb) == 1) {
                break;
            }
        }
        fclose(status);
    }
    dict_set(out, "util/cpu_mem_gb", (double)rss_kb / (1024.0 * 1024.0));
}

void trainer_eval_log(PuffeRL* p, Dict* out) {
    p->last_log_time = wall_clock();
    p->last_log_step = p->global_step;
    log_util(p, out);
    vec_log(p->vec, out, 0);
}

// One dict copy per train log (+ optional final snapshot). Capacity fixed at
// train start: ≤ train_epochs + 1 final append.
typedef struct {
    Dict* items;
    int size;
    int capacity;
} PufLogHistory;

static void puf_log_history_init(PufLogHistory* h, int capacity) {
    h->size = 0;
    h->capacity = capacity;
    h->items = (Dict*)calloc(capacity, sizeof(Dict));
}

static void puf_log_history_add(PufLogHistory* h, Dict* log) {
    assert(h->size < h->capacity);
    dict_copy(&h->items[h->size], log);
    h->size++;
}

// Bin-mean of history[key] over agent_steps into out[0..points-1]. Dense keys.
// points==1 → last value only. Last bin forced to final sample.
static void log_history_bin_mean(PufLogHistory* h, const char* key,
        int points, double* out) {
    assert(h->size > 0 && points >= 1);
    if (points == 1) {
        out[0] = dict_get(&h->items[h->size - 1], key);
        return;
    }
    double final_steps = dict_get(&h->items[h->size - 1], "agent_steps");
    int out_idx = 0;
    int bin_n = 0;
    double bin_sum = 0;
    double fallback = dict_get(&h->items[0], key);
    double next_bin = final_steps / (points - 1);
    for (int i = 0; i < h->size; i++) {
        Dict* log = &h->items[i];
        bin_sum += dict_get(log, key);
        bin_n++;
        double steps = dict_get(log, "agent_steps");
        if (steps < next_bin || out_idx >= points - 1) {
            continue;
        }
        fallback = bin_n ? bin_sum / bin_n : fallback;
        out[out_idx++] = fallback;
        bin_n = 0;
        bin_sum = 0;
        next_bin += final_steps / (points - 1);
    }
    out[points - 1] = dict_get(&h->items[h->size - 1], key);
    while (out_idx < points - 1) {
        out[out_idx++] = fallback;
    }
}

double rollout_start(PuffeRL* p, int slot) {
#ifdef PUFFER_NETHACK
    nethack_policy_on_rollout(p->global_step, p->hypers.total_timesteps);
#endif
    p->write_slot = slot;
    p->actor_param_version++;
    if (p->hypers.async) {
        Prec* param = &p->policies[0].param;
        int64_t n = numel(param->shape);
        cudaMemcpyAsync(p->actor_param.data, param->data,
            n * sizeof(precision_t), cudaMemcpyDeviceToDevice, p->default_stream);
        cudaStreamSynchronize(p->default_stream);
    }
    if (p->hypers.reset_every_horizon) {
        for (int b = 0; b < p->num_policies; b++) {
            for (int i = 0; i < p->hypers.num_buffers; i++) {
                Prec* st = &p->policies[b].buffer_states[i];
                cudaMemsetAsync(st->data, 0, numel(st->shape) * sizeof(precision_t),
                    p->default_stream);
            }
        }
        cudaStreamSynchronize(p->default_stream);
    }

    double t0 = wall_clock();
    rollout_start(p);
    return t0;
}
void rollouts(PuffeRL* p) {
    double t0 = rollout_start(p, 0);
    rollout_finish(p, t0);
    p->global_step += p->hypers.horizon * p->hypers.total_agents;
}

typedef struct {
    float score;
    float perf;
    float draw;
    int games;
} EvalResult;

#define TRAIN_RESULT_MAX_POINTS 64
typedef struct {
    float score;
    float cost;
    float steps;
    int points;
    float scores[TRAIN_RESULT_MAX_POINTS];
    float costs[TRAIN_RESULT_MAX_POINTS];
    float step_points[TRAIN_RESULT_MAX_POINTS];
} TrainResult;

#define EVAL_RENDER 0
#define EVAL_SCORE 1
#define EVAL_MATCH 2

#define SELFPLAY_MAX_HIST 8
#define SELFPLAY_MAX_LADDER 16
#define SELFPLAY_PATH_MAX 4096
// One historical opponent ↔ policies[policy_idx] (env tag == policy_idx).
typedef struct {
    int policy_idx;
    long opp_started_step;
} SelfplayHist;

typedef struct {
    int num_hist;
    int max_size;
    long opp_timeout_steps;
    unsigned int rng;
    char (*pool)[SELFPLAY_PATH_MAX];
    int pool_size;
    SelfplayHist hist[SELFPLAY_MAX_HIST];
} Selfplay;

void selfplay_add_checkpoint(Selfplay* sp, const char* path) {
    for (int i = 0; i < sp->pool_size; i++) {
        if (strcmp(sp->pool[i], path) == 0) return;
    }
    if (sp->pool_size == sp->max_size) {
        memmove(sp->pool, sp->pool + 1, (sp->max_size - 1) * sizeof(*sp->pool));
        sp->pool_size--;
    }
    snprintf(sp->pool[sp->pool_size++], sizeof(sp->pool[0]), "%s", path);
}

const char* selfplay_sample(Selfplay* sp) {
    int idx = (int)(rand_r(&sp->rng) % (unsigned int)sp->pool_size);
    return sp->pool[idx];
}

typedef struct {
    char section[64];
    char key[64];
} SweepParam;

extern char** environ;

typedef struct {
    int run;
    int random;
    int gp_obs;
    int pareto;
    int fd;
    pid_t pid;
    float* sample;
    TrainResult result;
} SweepJob;

void run_sweep(Ini* ini, const char* exe_path) {
    // Build SweepSpace + param map from [sweep.<section>.<key>] sections.
    const char* goal = puf_ini_get_str(ini, "sweep", "goal");
    assert((strcmp(goal, "maximize") == 0 || strcmp(goal, "minimize") == 0)
        && "sweep.goal must be maximize or minimize");
    int direction = strcmp(goal, "minimize") == 0 ? -1 : 1;

    SweepParam* params = (SweepParam*)calloc(ini->num_sections, sizeof(SweepParam));
    SweepSpace* space = (SweepSpace*)calloc(1, sizeof(SweepSpace));
    space->spaces = (Space*)calloc((size_t)ini->num_sections, sizeof(Space));
    space->cost_idx = -1;
    space->optimize_direction = direction;
    int n_params = 0;
    for (int i = 0; i < ini->num_sections; i++) {
        Dict* dict = &ini->sections[i];
        if (strncmp(dict->name, "sweep.", 6) != 0) {
            continue;
        }
        const char* path = dict->name + 6;
        const char* dot = strrchr(path, '.');
        assert(dot && dot != path && dot[1]
            && "expected section [sweep.<section>.<key>]");
        snprintf(params[n_params].section, sizeof(params[n_params].section),
            "%.*s", (int)(dot - path), path);
        snprintf(params[n_params].key, sizeof(params[n_params].key), "%s", dot + 1);

        const char* dist = dict_get_str(dict, "distribution");
        SpaceType type = SPACE_LINEAR;
        int is_integer = 0;
        if (strcmp(dist, "uniform") == 0) {
            type = SPACE_LINEAR;
        } else if (strcmp(dist, "int_uniform") == 0) {
            type = SPACE_LINEAR;
            is_integer = 1;
        } else if (strcmp(dist, "uniform_pow2") == 0) {
            type = SPACE_POW2;
            is_integer = 1;
        } else if (strcmp(dist, "log_normal") == 0) {
            type = SPACE_LOG;
        } else if (strcmp(dist, "logit_normal") == 0) {
            type = SPACE_LOGIT;
        } else {
            assert(0 && "invalid sweep distribution (use uniform/int_uniform/"
                "uniform_pow2/log_normal/logit_normal)");
        }

        float min_v = dict_get(dict, "min");
        float max_v = dict_get(dict, "max");
        const char* scale_s = dict_get_str(dict, "scale");
        float scale;
        if (strcmp(scale_s, "auto") == 0) {
            scale = 0.5f;
        } else if (strcmp(scale_s, "time") == 0) {
            assert(min_v > 0 && max_v > 0
                && "scale=time requires positive min/max");
            scale = 1.0f / (log2f(max_v) - log2f(min_v));
        } else {
            scale = dict_get(dict, "scale");
        }

        space->spaces[n_params] = (Space){
            .type = type, .min = min_v, .max = max_v, .scale = scale, .is_integer = is_integer};
        if (strcmp(dict->name, "sweep.train.total_timesteps") == 0) {
            space->cost_idx = n_params;
        }
        n_params++;
    }
    space->num = n_params;

    int max_runs = puf_ini_get(ini, "sweep", "max_runs");
    int downsample = puf_ini_get(ini, "sweep", "downsample");
    int prune_pareto = puf_ini_get(ini, "sweep", "prune_pareto");
    const char* metric_dist = puf_ini_get_str(ini, "sweep", "metric_distribution");
    assert((strcmp(metric_dist, "linear") == 0 || strcmp(metric_dist, "logit") == 0)
        && "sweep.metric_distribution must be linear or logit");
    int use_logit = strcmp(metric_dist, "logit") == 0;
    float max_cost = puf_ini_get(ini, "sweep", "max_suggestion_cost");
    float early_stop_quantile = puf_ini_get(ini, "sweep", "early_stop_quantile");
    assert(max_runs >= 1 && "sweep.max_runs must be >= 1");
    assert(downsample >= 1 && downsample <= TRAIN_RESULT_MAX_POINTS
        && "sweep.downsample must be in [1, TRAIN_RESULT_MAX_POINTS]");
    int success_cap = (int)fmaxf((float)(max_runs * downsample * 2), 8192.0f);

    // GPU packing: each trial is a full train (launch_train) that may itself
    // use train.gpus for NCCL DP. Concurrent trials = sweep_gpus / train_gpus
    // on disjoint blocks [0,W), [W,2W), ...  e.g. 8 GPUs, train.gpus=2 → 4 trials.
    int total_gpus = 0;
    assert(cudaGetDeviceCount(&total_gpus) == cudaSuccess && total_gpus >= 1);
    int train_gpus = puf_ini_get(ini, "train", "gpus");
    int sweep_gpus = puf_ini_get(ini, "sweep", "gpus");
    if (sweep_gpus == -1) {
        sweep_gpus = total_gpus;
    }
    assert(train_gpus >= 1 && (float)sweep_gpus == fminf(
        fmaxf((float)sweep_gpus, (float)train_gpus), (float)total_gpus));

    ProteinSweep* protein = protein_sweep_create((ProteinSweep){
        .space = space,
        .num_random_samples = 10,
        .suggestions_per_pareto = 256,
        .gp_training_iter = 50,
        .gp_learning_rate = 0.001f,
        .optimizer_reset_frequency = 50,
        .gp_max_obs = 750,
        .infer_batch_size = 4096,
        .use_success_prob = downsample == 1,
        .prune_pareto = prune_pareto,
        .use_logit = use_logit,
        .global_search_scale = 1.0f,
        .max_suggestion_cost = max_cost,
        .expansion_rate = 0.1f,
        .cost_random_suggestion = -0.8f,
        .early_stop_quantile = early_stop_quantile,
        .success_cap = success_cap,
        .failure_cap = 1024,
        .top_k = 5,
        .rng_seed = 73ULL,
    });

    int parallel = sweep_gpus / train_gpus;
    // Row 0 = staging for suggest; rows 1..parallel = per-slot copies for observe.
    float* samples = (float*)calloc((parallel + 1) * space->num, sizeof(float));
    SweepJob* jobs = (SweepJob*)calloc(parallel, sizeof(SweepJob));
    int failed_workers = 0;
    int next_run_id = 0;
    int completed = 0;
    int active = 0;
    // Free-list: slot i owns GPUs [i*train_gpus, (i+1)*train_gpus). Refill as
    // soon as any trial exits (waitpid -1), so finished GPUs are never idle
    // while more runs remain.
    while (completed < max_runs || active > 0) {
        for (int i = 0; i < parallel; i++) {
            if (jobs[i].pid || completed + active >= max_runs) {
                continue;
            }

            ProteinSweepInfo info = {0};
            if (!next_run_id) {
                for (int j = 0; j < space->num; j++) {
                    float val = puf_ini_get(ini, params[j].section, params[j].key);
                    float norm = space_normalize(&space->spaces[j], val);
                    if (!(isfinite(norm) && norm >= -1.0f && norm <= 1.0f)) {
                        fprintf(stderr,
                            "default sweep value outside its sweep range: %s.%s\n",
                            params[j].section, params[j].key);
                        exit(1);
                    }
                    samples[j] = norm;
                }
            } else {
                // Invalid jobs die and produce "fail" obs
                info = protein_sweep_suggest(protein, samples, NAN);
            }

            SweepJob job = {
                .run = next_run_id++,
                .random = info.is_random,
                .gp_obs = info.n_gp_obs,
                .pareto = info.n_pareto,
                .sample = samples + (size_t)(i + 1) * space->num,
            };
            memcpy(job.sample, samples, space->num * sizeof(float));

            for (int p = 0; p < space->num; p++) {
                float val = space_unnormalize(&space->spaces[p], samples[p]);
                char buf[64];
                snprintf(buf, sizeof(buf), "%.9g", val);
                char key[256];
                snprintf(key, sizeof(key), "%s.%s",
                    params[p].section, params[p].key);
                puf_ini_put(ini, key, buf);
            }
            char run_id[128];
            snprintf(run_id, sizeof(run_id), "sweep_%ld_%04d",
                (long)(1000.0 * wall_clock()), job.run);
            puf_ini_put(ini, "base.run_id", run_id);

            // Spawn train: result pipe + full ini as section.key=value argv.
            // Child may NCCL-fork again if train.gpus > 1.
            int pipefd[2];
            assert(pipe(pipefd) == 0);
            char buf[64];
            snprintf(buf, sizeof(buf), "%d", i * train_gpus);
            puf_ini_put(ini, "base.gpu_offset", buf);
            snprintf(buf, sizeof(buf), "%d", pipefd[1]);
            puf_ini_put(ini, "base.result_fd", buf);

            int nkeys = 0;
            for (int s = 0; s < ini->num_sections; s++) {
                nkeys += ini->sections[s].size;
            }
            char** argv = (char**)calloc(nkeys + 3, sizeof(char*));
            argv[0] = (char*)exe_path;
            argv[1] = (char*)"train";
            int argc = 2;
            char full_key[PUF_DICT_MAX_KEY * 2];
            char val[128];
            for (int s = 0; s < ini->num_sections; s++) {
                Dict* dict = &ini->sections[s];
                for (int k = 0; k < dict->size; k++) {
                    DictItem* item = &dict->items[k];
                    const char* src = item->str;
                    if (!src) {
                        snprintf(val, sizeof(val), "%.17g", item->value);
                        src = val;
                    }
                    snprintf(full_key, sizeof(full_key), "%s.%s",
                        dict->name, item->key);
                    size_t n = strlen(full_key) + strlen(src) + 4;
                    argv[argc] = (char*)malloc(n);
                    snprintf(argv[argc], n, "--%s=%s", full_key, src);
                    argc++;
                }
            }
            argv[argc] = NULL;

            posix_spawn_file_actions_t actions;
            posix_spawn_file_actions_init(&actions);
            posix_spawn_file_actions_addclose(&actions, pipefd[0]);
            posix_spawn_file_actions_addopen(
                &actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
            assert(posix_spawnp(&job.pid, exe_path, &actions, NULL, argv, environ) == 0
                && "posix_spawn train failed");
            posix_spawn_file_actions_destroy(&actions);
            for (int a = 2; a < argc; a++) {
                free(argv[a]);
            }
            free(argv);
            close(pipefd[1]);
            job.fd = pipefd[0];
            jobs[i] = job;
            active++;
        }
        if (!active) {
            break;
        }

        // Reap one finished worker and feed protein (curve points or a fail obs).
        int status = 0;
        pid_t done = waitpid(-1, &status, 0);
        assert(done > 0 && "sweep waitpid failed");
        SweepJob* job = NULL;
        for (int j = 0; j < parallel; j++) {
            if (jobs[j].pid == done) {
                job = &jobs[j];
                break;
            }
        }
        assert(job && "waitpid reaped unknown child");
        int nread = (int)read(job->fd, &job->result, sizeof(job->result));
        close(job->fd);
        job->pid = 0;
        active--;

        if (nread != (int)sizeof(job->result)
                || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
            fprintf(stderr, "sweep worker run=%d failed; marking sample bad\n",
                job->run);
            protein_sweep_observe(protein, job->sample, NAN, max_cost, 1);
            assert(++failed_workers <= 1000 && "too many failed sweep workers");
            continue;
        }
        // points[]: learning-curve downsample, or 1 final score (e.g. selfplay).
        for (int pi = 0; pi < job->result.points; pi++) {
            protein_sweep_observe(protein, job->sample,
                job->result.scores[pi], job->result.costs[pi], 0);
        }
        printf("sweep run=%d score=%.4f cost=%.2f steps=%.0f random=%d gp_obs=%d pareto=%d\n",
            job->run, job->result.score, job->result.cost, job->result.steps,
            job->random, job->gp_obs, job->pareto);
        completed++;
    }
}

// Sweep objective: bare names → env/<name>; keys with '/' used as-is.
static void sweep_metric_key(Ini* ini, char* buf, size_t n) {
    const char* metric = puf_ini_get_str(ini, "sweep", "metric");
    snprintf(buf, n, "%s%s", strchr(metric, '/') ? "" : "env/", metric);
}

// board!=NULL: merge env/* into train last_log (uptime + util/* stay frozen).
static EvalResult eval_loop(Ini* ini, PuffeRL* p, int mode, int verbose,
        int render, long eval_episodes, Dict* board, int epoch) {
    int match = mode == EVAL_MATCH;
    char metric_key[128];
    sweep_metric_key(ini, metric_key, sizeof(metric_key));
    EvalResult result = {0};
    if (!render) {
        Dict wipe = {0};
        vec_log(p->vec, &wipe, 1);
        dict_clear(&wipe);
    }
    int bench_blocks = getenv("PUF_ROLLOUT_BLOCKS") ? atoi(getenv("PUF_ROLLOUT_BLOCKS")) : 0;
    int bench_block = 0;
    if (bench_blocks) {assert(getenv("PUF_PERF_LOADED_PROOF"));puf_save_weights(p,getenv("PUF_PERF_LOADED_PROOF"));}
    double last_dash = 0;
    while (true) {
        if (render) {
            puf_render(p->vec->envs);
            if (WindowShouldClose()) {
                return result;
            }
        }
        double bench_start = wall_clock();
        rollouts(p);
        if (bench_blocks) {
            double seconds = wall_clock()-bench_start;
            long turns=0,max_turn=0;int mature=0;
            for(int i=0;i<p->vec->size;i++){long t=NH_ENV_TURN(&p->vec->envs[i]);turns+=t;if(t>max_turn)max_turn=t;mature+=t>=10000;}
            uint64_t digest = 1469598103934665603ULL;
            for(int i=0;i<p->vec->size;i++) {
                const unsigned char* obs=(const unsigned char*)p->vec->envs[i].agents[0].observations;
                for(int j=0;j<OBS_SIZE;j++){digest^=obs[j];digest*=1099511628211ULL;}
            }
            fprintf(stderr,"ROLLOUT_OBS block=%d hash=%016llx\n",bench_block,(unsigned long long)digest);
            fprintf(stderr,"ROLLOUT_BLOCK block=%d steps=%ld seconds=%.9f mean_turn=%.2f max_turn=%ld over10k=%d envs=%d\n",bench_block,p->global_step,seconds,(double)turns/p->vec->size,max_turn,mature,p->vec->size);
            if(++bench_block==bench_blocks)return result;
        }
        Dict el = {0};
        trainer_eval_log(p, &el);
        if (board) {
            for (int i = 0; i < el.size; i++) {
                const char* k = el.items[i].key;
                if (strncmp(k, "util/", 5) == 0) {
                    continue;
                }
                dict_set(board, k, el.items[i].value);
            }
        }
        Dict* show = board ? board : &el;
        double now = wall_clock();
        if (!render && verbose && now - last_dash >= 0.6) {
            puf_dashboard_print(ini, p, show, board ? epoch : 0);
            last_dash = now;
        }
        if (render) {
            dict_clear(&el);
            continue;
        }
        long n = dict_get(&el, "env/n");
        if (n < eval_episodes) {
            dict_clear(&el);
            continue;
        }
        if (verbose) {
            puf_dashboard_print(ini, p, show, board ? epoch : 0);
        }
        DictItem* m = dict_find(&el, metric_key);
        result.score = match ? dict_get(&el, "env/policy_0_score")
            : (m ? m->value : dict_get(&el, "env/score"));
        result.perf = dict_get(&el, "env/perf");
        if (match) {
            result.draw = dict_get(&el, "env/draw_rate");
        }
        result.games = (int)n;
        dict_clear(&el);
        return result;
    }
}

static PuffeRL* eval_make(Ini* ini, TrainContext* ctx, int mode, int render) {
    int match = mode == EVAL_MATCH;
    long eval_agents = puf_ini_get(ini, "base", "eval_agents");
    if (render) {
        // One env on screen. Some envs (drone num_drones, boids num_boids) do
        // not use env.num_agents; default.ini's 1 then under-sizes the buffer
        // and env_setup's offset==apb assert fires.
        Env probe = {0};
        puf_init(&probe, puf_ini_section(ini, "env", 0));
        int n = probe.num_agents;
        puf_close(&probe);
        assert(n > 0 && "render eval: env reported 0 agents");
        char nb[32];
        snprintf(nb, sizeof(nb), "%d", n);
        puf_ini_put(ini, "vec.total_agents", nb);
        puf_ini_put(ini, "vec.num_buffers", "1");
        puf_ini_put(ini, "vec.num_threads", "1");
        puf_ini_put(ini, "train.verb_eps", "1");
    } else if (eval_agents != -1) {
        char buf[64];
        snprintf(buf, sizeof(buf), "%ld", eval_agents);
        puf_ini_put(ini, "vec.total_agents", buf);
        puf_ini_put(ini, "train.verb_eps", "0");
    }
    if (match) {
        int h = puf_ini_get(ini, "policy", "hidden_size");
        int L = puf_ini_get(ini, "policy", "num_layers");
        char hb[32], lb[32];
        snprintf(hb, sizeof(hb), "%d", h);
        snprintf(lb, sizeof(lb), "%d", L);
        puf_ini_put(ini, "vec.num_policies", "2");
        puf_ini_put(ini, "vec.hist_policy_percent", "1");
        puf_ini_put(ini, "vec.hist_policy_hidden_size", hb);
        puf_ini_put(ini, "vec.hist_policy_num_layers", lb);
        puf_ini_put(ini, "selfplay.enabled", "0");
    }
    puf_ini_put(ini, "base.reset_every_horizon", "0");
    if (render) {
        puf_ini_put(ini, "train.horizon", "1");
    }
    PuffeRL* p = create_pufferl(ini, ctx);
    if (match) {
        char a_buf[4096], b_buf[4096];
        const char* a = puf_checkpoint_path_key(ini, "load_model_path", a_buf, sizeof(a_buf));
        const char* b = puf_checkpoint_path_key(ini,
            "load_enemy_model_path", b_buf, sizeof(b_buf));
        assert(a && b && "match requires load_model_path and load_enemy_model_path");
        pufferl_load_policy(p, 0, a);
        pufferl_load_policy(p, 1, b);
    } else {
        char buf[4096];
        const char* path = puf_checkpoint_path_key(ini, "load_model_path", buf, sizeof(buf));
        if (path) {
            pufferl_load_policy(p, 0, path);
        }
    }
    return p;
}

EvalResult run_eval(Ini* ini, TrainContext* ctx, int mode, int verbose,
        int render) {
    long n = puf_ini_get(ini, "base", "eval_episodes");
    assert((render || n > 0) && "eval requires positive base.eval_episodes");
    PuffeRL* p = eval_make(ini, ctx, mode, render);
    EvalResult r = eval_loop(ini, p, mode, verbose, render, n, NULL, 0);
    if (!render) {
        long nparams = 0;
        if (p && p->policies) {
            nparams = numel(p->policies[0].master_weights.shape);
        }
        printf("CUDA_EVAL env=%s score=%.6f perf=%.6f games=%d params=%ld\n",
            puf_ini_get_str(ini, "base", "env_name"),
            r.score, r.perf, r.games, nparams);
        fflush(stdout);
    }
    close_pufferl(p);
    return r;
}

TrainResult run_train(Ini* ini, TrainContext* ctx) {
    int use_selfplay = puf_ini_get(ini, "selfplay", "enabled");
    if (!use_selfplay) {
        puf_ini_put(ini, "vec.num_policies", "1");
        puf_ini_put(ini, "vec.hist_policy_percent", "0");
    } else {
        int npol = puf_ini_get(ini, "vec", "num_policies");
        assert(npol >= 2 && npol <= SELFPLAY_MAX_HIST + 1
            && "selfplay requires vec.num_policies in 2..SELFPLAY_MAX_HIST+1");
        assert(puf_ini_get(ini, "vec", "hist_policy_percent") > 0
            && "selfplay requires vec.hist_policy_percent > 0");
        // Pool opps are this run's checkpoints; hist arch must match policy.
        char hb[32], lb[32];
        snprintf(hb, sizeof(hb), "%d",
            (int)puf_ini_get(ini, "policy", "hidden_size"));
        snprintf(lb, sizeof(lb), "%d",
            (int)puf_ini_get(ini, "policy", "num_layers"));
        puf_ini_put(ini, "vec.hist_policy_hidden_size", hb);
        puf_ini_put(ini, "vec.hist_policy_num_layers", lb);
        double ladder[SELFPLAY_MAX_LADDER];
        assert((puf_ini_get(ini, "selfplay", "eval_bot_games") <= 0
            || puf_ini_get_list(ini, "selfplay", "eval_bots", ladder,
                SELFPLAY_MAX_LADDER) > 0)
            && "selfplay.eval_bot_games requires selfplay.eval_bots");
    }

    char run_id[64];
    snprintf(run_id, sizeof(run_id), "%s", puf_ini_get_str(ini, "base", "run_id"));

    char checkpoint_dir[2048];
    char log_dir[2048];
    snprintf(checkpoint_dir, sizeof(checkpoint_dir), "%s/%s/%s",
        puf_ini_get_str(ini, "base", "checkpoint_dir"),
        puf_ini_get_str(ini, "base", "env_name"), run_id);
    snprintf(log_dir, sizeof(log_dir), "%s/%s",
        puf_ini_get_str(ini, "base", "log_dir"),
        puf_ini_get_str(ini, "base", "env_name"));
    if (ctx->artifact_owner) {
        mkdir_p(checkpoint_dir);
        mkdir_p(log_dir);
    }

    PuffeRL* pufferl = create_pufferl(ini, ctx);
#ifdef PUF_PERF_LOAD
    const char* perf_weights = getenv("PUF_PERF_START_WEIGHTS");
    const char* perf_proof = getenv("PUF_PERF_LOADED_PROOF");
    assert(perf_proof && !use_selfplay && ctx->world_size == 1);
    if (perf_weights) pufferl_load_policy(pufferl, 0, perf_weights);
    puf_save_weights(pufferl, perf_proof);
    pufferl->perf_frozen = getenv("PUF_PERF_FREEZE") != NULL;
    if (pufferl->perf_frozen) {
        Policy* primary = &pufferl->policies[0];
        pufferl->perf_shadow_master = primary->master_weights;
        pufferl->perf_shadow_param = primary->param;
        size_t master_bytes = numel(primary->master_weights.shape) * sizeof(float);
        size_t param_bytes = numel(primary->param.shape) * sizeof(*primary->param.data);
        assert(cudaMalloc(&pufferl->perf_shadow_master.data, master_bytes) == cudaSuccess);
        assert(cudaMalloc(&pufferl->perf_shadow_param.data, param_bytes) == cudaSuccess);
        assert(cudaMemcpy(pufferl->perf_shadow_master.data, primary->master_weights.data, master_bytes, cudaMemcpyDeviceToDevice) == cudaSuccess);
        assert(cudaMemcpy(pufferl->perf_shadow_param.data, primary->param.data, param_bytes, cudaMemcpyDeviceToDevice) == cudaSuccess);
        fprintf(stderr, "PERF_FROZEN optimizer writes scratch weights; forward/backward and actor weights fixed\n");
    }

    fprintf(stderr, "PERF_LOADED_WEIGHTS %s saved %s before first rollout\n", perf_weights ? perf_weights : "random initialization", perf_proof);
#endif
    if (getenv("NH_PIPELINE_LOAD")) pipeline_benchmark(pufferl);
    Selfplay selfplay = {0};
    if (use_selfplay) {
        char initial_checkpoint[4096];
        snprintf(initial_checkpoint, sizeof(initial_checkpoint),
            "%s/%016ld.bin", checkpoint_dir, pufferl->global_step);
        puf_save_weights(pufferl, initial_checkpoint);
        selfplay.num_hist = pufferl->num_policies - 1;
        assert(selfplay.num_hist > 0 && selfplay.num_hist <= SELFPLAY_MAX_HIST
            && "selfplay requires num_policies in 2..SELFPLAY_MAX_HIST+1");
        selfplay.max_size = puf_ini_get(ini, "selfplay", "max_size");
        assert(selfplay.max_size > 0 && "selfplay.max_size must be positive");
        selfplay.pool = (char (*)[SELFPLAY_PATH_MAX])calloc(
            selfplay.max_size, sizeof(*selfplay.pool));
        selfplay.opp_timeout_steps = puf_ini_get(ini, "selfplay", "opp_timeout_steps");
        selfplay.rng = puf_ini_get(ini, "selfplay", "seed") + pufferl->hypers.rank;
        long current_step = pufferl->global_step * pufferl->hypers.world_size;

        selfplay_add_checkpoint(&selfplay, initial_checkpoint);
        for (int s = 0; s < selfplay.num_hist; s++) {
            SelfplayHist* hist = &selfplay.hist[s];
            hist->policy_idx = s + 1;
            pufferl_load_policy(pufferl, hist->policy_idx, selfplay_sample(&selfplay));
            hist->opp_started_step = current_step;
        }
    }

    long total_timesteps = puf_ini_get(ini, "train", "total_timesteps");
    long batch_size = puf_ini_get(ini, "vec", "total_agents") *
        puf_ini_get(ini, "train", "horizon");
    long local_timesteps = total_timesteps / ctx->world_size;
    long train_epochs = local_timesteps / batch_size;
    long checkpoint_interval = puf_ini_get(ini, "base", "checkpoint_interval");
    char target_key[128];
    sweep_metric_key(ini, target_key, sizeof(target_key));
    Dict last_log = {0};
    // At most one history entry per train epoch (+1 final snapshot for log dump).
    PufLogHistory log_history;
    puf_log_history_init(&log_history, (int)train_epochs + 1);
    TrainResult result = {0};
    char final_checkpoint[4096] = {0};

    for (long epoch = 0; epoch < train_epochs; epoch++) {
        if (getenv("PUF_SIZE_CAPTURE") && epoch==atoi(getenv("BENCH_CAPTURE_START"))) { cudaDeviceSynchronize(); cudaProfilerStart(); }
        if (getenv("PUF_SIZE_CAPTURE") && !getenv("PUF_CAPTURE_TO_EXIT") && epoch==atoi(getenv("BENCH_CAPTURE_END"))) { cudaDeviceSynchronize(); cudaProfilerStop(); }

#ifdef PUF_PERF_LOAD
        double perf_epoch_start = wall_clock();
        double perf_ppo_done=0;
#endif
        if (pufferl->hypers.async) {
            // Cleanba 2-slot: warmup fills slot 0; then collect into write
            // while training the other slot (exactly one epoch old).
            int prefetch_next = epoch + 1 < train_epochs;
            if (!pufferl->async_boot) {
                double t0 = rollout_start(pufferl, 0);
                rollout_finish(pufferl, t0);
                pufferl->async_ready_slot = 0;
                pufferl->async_write_slot = 1;
                pufferl->async_boot = true;
            }

            int ready_slot = pufferl->async_ready_slot;
            int write_slot = pufferl->async_write_slot;
            double t0 = 0.0;
            if (getenv("NH_PIPELINE_DUMP") && epoch == atoi(getenv("NH_PIPELINE_DUMP_EPOCH"))) {
                RolloutBuf captured = rollout_time_view(&pufferl->rollouts,
                    ready_slot * pufferl->hypers.horizon, pufferl->hypers.horizon);
                pipeline_dump(pufferl, captured, ready_slot, epoch);
                exit(0);
            }
            if (prefetch_next) {
                t0 = rollout_start(pufferl, write_slot);
            }

            pufferl->global_step += pufferl->hypers.horizon
                * pufferl->hypers.total_agents;
            RolloutBuf train_src = rollout_time_view(&pufferl->rollouts,
                ready_slot * pufferl->hypers.horizon, pufferl->hypers.horizon);
            train_impl(pufferl, &train_src);
            perf_ppo_done=wall_clock();

            if (prefetch_next) {
                rollout_finish(pufferl, t0);
                pufferl->async_ready_slot = 1 - ready_slot;
                pufferl->async_write_slot = 1 - write_slot;
            }
        } else {
            rollouts(pufferl);
            train_impl(pufferl, NULL);
        }

#ifdef PUF_PERF_LOAD
        double perf_epoch_seconds = wall_clock() - perf_epoch_start;
        long perf_turn_sum = 0, perf_turn_max = 0;
        int perf_over1k = 0, perf_over10k = 0, perf_depth8 = 0;
        for (int i = 0; i < pufferl->vec->size; i++) {
            Env* e = &pufferl->vec->envs[i];
            long t = NH_ENV_TURN(e);
            perf_turn_sum += t; if(t > perf_turn_max) perf_turn_max = t;
            perf_over1k += t >= 1000; perf_over10k += t >= 10000;
            perf_depth8 += NH_ENV_DEPTH(e) >= 8;
        }
        char age_marker[256];
        snprintf(age_marker, sizeof(age_marker), "game_age epoch=%ld mean=%.2f max=%ld over10k=%d envs=%d", epoch,
            (double)perf_turn_sum / pufferl->vec->size, perf_turn_max, perf_over10k, pufferl->vec->size);
        if (getenv("PUF_BATCH_REPLAY") && getenv("PUF_ACTION_REPLAY")) {
            uint64_t hash=1469598103934665603ULL;
            const unsigned char* bytes=(const unsigned char*)pufferl->vec->observations;
            size_t chunk=(size_t)128*OBS_SIZE*sizeof(obs_t);
            int apb=pufferl->hypers.total_agents/4;
            for(int b=0;b<4;b++) {
                const unsigned char* first=bytes+(size_t)b*apb*OBS_SIZE*sizeof(obs_t);
                for(int rep=1;rep<apb/128;rep++) assert(memcmp(first,first+rep*chunk,chunk)==0);
                for(size_t j=0;j<chunk;j++) { hash^=first[j];hash*=1099511628211ULL; }
            }
            fprintf(stderr,"BATCH_PROOF epoch=%ld obs=%016llx params=%ld copies=%d\n",epoch,(unsigned long long)hash,(long)numel(pufferl->policies[0].master_weights.shape),pufferl->hypers.total_agents/512);
        }
        if (getenv("PUF_LIVE_PROOF")) { /* FNV over every agent's observation after the epoch's rollout: scheduling-invariant under a frozen policy */
            uint64_t hash=1469598103934665603ULL; const unsigned char* bytes=(const unsigned char*)pufferl->vec->observations;
            size_t n=(size_t)pufferl->hypers.total_agents*OBS_SIZE*sizeof(obs_t); for(size_t j=0;j<n;j++){hash^=bytes[j];hash*=1099511628211ULL;}
            fprintf(stderr,"LIVE_PROOF epoch=%ld obs=%016llx\n",epoch,(unsigned long long)hash);
        }
        if(epoch==train_epochs-1 && getenv("PUF_STATE_PROOF")) {
            assert(cudaDeviceSynchronize()==cudaSuccess);
            auto save_state=[&](const char* name,void* ptr,size_t bytes) {
                void* host=malloc(bytes);assert(host);
                assert(cudaMemcpy(host,ptr,bytes,cudaMemcpyDeviceToHost)==cudaSuccess);
                char path[4096];snprintf(path,sizeof(path),"%s/%s.bin",getenv("PUF_STATE_PROOF"),name);
                FILE* f=fopen(path,"wb");assert(f);assert(fwrite(host,1,bytes,f)==bytes);fclose(f);free(host);
            };
            save_state("master",pufferl->policies[0].master_weights.data,numel(pufferl->policies[0].master_weights.shape)*sizeof(float));
            save_state("momentum",pufferl->muon.mb.data,numel(pufferl->muon.mb.shape)*sizeof(float));
            save_state("updates",pufferl->grad.data,numel(pufferl->grad.shape)*sizeof(precision_t));
            char proof_path[4096];snprintf(proof_path,sizeof(proof_path),"%s/rollout.hashes",getenv("PUF_STATE_PROOF"));
            FILE* proof=fopen(proof_path,"w");assert(proof);
            auto hash_bytes=[&](const char* name,void* ptr,size_t bytes,bool gpu) {
                const size_t block=4*1024*1024;
                unsigned char* host=(unsigned char*)malloc(block);assert(host);
                uint64_t h=1469598103934665603ULL;
                for(size_t off=0;off<bytes;off+=block) {
                    size_t n=bytes-off<block?bytes-off:block;
                    if(gpu) assert(cudaMemcpy(host,(unsigned char*)ptr+off,n,cudaMemcpyDeviceToHost)==cudaSuccess);
                    else memcpy(host,(unsigned char*)ptr+off,n);
                    for(size_t j=0;j<n;j++){h^=host[j];h*=1099511628211ULL;}
                }
                fprintf(proof,"%s %zu %016llx\n",name,bytes,(unsigned long long)h);free(host);
            };
#define HASH_ROLLOUT(field) hash_bytes(#field,pufferl->rollouts.field.data,numel(pufferl->rollouts.field.shape)*sizeof(*pufferl->rollouts.field.data),true)
            HASH_ROLLOUT(observations);HASH_ROLLOUT(actions);HASH_ROLLOUT(values);HASH_ROLLOUT(logprobs);
            HASH_ROLLOUT(rewards);HASH_ROLLOUT(terminals);HASH_ROLLOUT(action_mask);
            if(pufferl->rollouts.initial_states.data) {HASH_ROLLOUT(initial_states);}
#undef HASH_ROLLOUT
            hash_bytes("env_obs",pufferl->vec->observations,(size_t)pufferl->vec->total_agents*OBS_SIZE*sizeof(obs_t),false);
            for(int b=0;b<pufferl->vec->buffers;b++) {
                char name[64];snprintf(name,sizeof(name),"state%d",b);
                Prec* st=&pufferl->policies[0].buffer_states[b];
                hash_bytes(name,st->data,numel(st->shape)*sizeof(precision_t),true);
            }
            fclose(proof);
        }
        fprintf(stderr,"BENCH_CLOCK epoch=%ld time=%.9f\n",epoch,wall_clock());
        size_t memfree=0,memtotal=0;cudaMemGetInfo(&memfree,&memtotal);
        double last_rollout=0;
        for(int b=0;b<pufferl->vec->buffers;b++) last_rollout=fmax(last_rollout,pufferl->vec->perf_completed[b]);
        fprintf(stderr,"BATCH_PERF epoch=%ld seconds=%.9f rollout_tail=%.9f ppo_tail=%.9f used_mib=%.1f batch=%d mb=%d updates=%d\n",epoch,perf_epoch_seconds,
            fmax(0.,last_rollout-perf_ppo_done),fmax(0.,perf_ppo_done-last_rollout),
            (double)(memtotal-memfree)/(1024.*1024.),pufferl->hypers.total_agents*pufferl->hypers.horizon,pufferl->hypers.minibatch_size,
            (int)(pufferl->hypers.replay_ratio*pufferl->hypers.total_agents*pufferl->hypers.horizon/pufferl->hypers.minibatch_size));
        nvtxMarkA(age_marker);
        muon_grouped_report(&pufferl->muon, epoch, pufferl->grad.data);
#ifdef PUFFER_NETHACK
        nethack_ebf_report(epoch);
#endif
        fprintf(stderr,"PERF_EPOCH epoch=%ld steps=%ld seconds=%.9f mean_turn=%.2f max_turn=%ld over1k=%d over10k=%d depth8=%d envs=%d\n",
            epoch, pufferl->global_step, perf_epoch_seconds,
            (double)perf_turn_sum / pufferl->vec->size, perf_turn_max,
            perf_over1k, perf_over10k, perf_depth8, pufferl->vec->size);
#endif
        char saved_checkpoint[4096] = {0};
        if (epoch == train_epochs - 1 || (checkpoint_interval > 0
                && (epoch + 1) % checkpoint_interval == 0)) {
            snprintf(saved_checkpoint, sizeof(saved_checkpoint),
                "%s/%016ld.bin", checkpoint_dir, pufferl->global_step);
            if (ctx->artifact_owner || use_selfplay) {
                puf_save_weights(pufferl, saved_checkpoint);
            }
            if (ctx->artifact_owner) {
                snprintf(final_checkpoint, sizeof(final_checkpoint),
                    "%s", saved_checkpoint);
            }
        }
        if (use_selfplay && saved_checkpoint[0]) {
            selfplay_add_checkpoint(&selfplay, saved_checkpoint);
        }

        // Opponent swap mid-episode: treat as truncate + reset (not boundary wait).
        if (use_selfplay && selfplay.opp_timeout_steps > 0) {
            long step = pufferl->global_step * pufferl->hypers.world_size;
            for (int s = 0; s < selfplay.num_hist; s++) {
                SelfplayHist* hist = &selfplay.hist[s];
                if (step - hist->opp_started_step >= selfplay.opp_timeout_steps) {
                    pufferl_load_policy(pufferl, hist->policy_idx,
                        selfplay_sample(&selfplay));
                    hist->opp_started_step = step;
                }
            }
        }

        if (last_log.size && wall_clock()
                < pufferl->last_log_time + 0.6 && epoch < train_epochs - 1) {
            continue;
        }

        Dict new_log = {0};
        long global_step = pufferl->global_step;
        double now = wall_clock();
        double dt = now - pufferl->last_log_time;
        double sps = dt > 0 ? (double)(global_step -
            pufferl->last_log_step) / dt * pufferl->hypers.world_size : 0;
        pufferl->last_log_time = now;
        pufferl->last_log_step = global_step;

        dict_set(&new_log, "SPS", sps);
        dict_set(&new_log, "agent_steps", (double)global_step * pufferl->hypers.world_size);
        dict_set(&new_log, "uptime", now - pufferl->start_time);
        dict_set(&new_log, "epoch", (double)pufferl->epoch);

        vec_log(pufferl->vec, &new_log, 1);

        float losses_host[NUM_LOSSES];
        cudaMemcpy(losses_host, pufferl->losses, sizeof(losses_host),
            cudaMemcpyDeviceToHost);
        float inv_n = losses_host[LOSS_N] > 0 ? 1.0f / losses_host[LOSS_N] : 0.0f;
        for (int i = 0; i < LOSS_N; i++) {
            dict_set(&new_log, LOSS_NAMES[i], losses_host[i] * inv_n);
        }
        cudaMemset(pufferl->losses, 0, NUM_LOSSES * sizeof(float));

        log_util(pufferl, &new_log);

        float train_total = 0;
        for (int i = 0; i < NUM_PROF; i++) {
            float sec = pufferl->profile.accum[i] / 1000.0f;
            char key[256];
            snprintf(key, sizeof(key), "perf/%s", PROF_NAMES[i]);
            dict_set(&new_log, key, sec);
            if (i >= PROF_TRAIN_MISC) {
                train_total += sec;
            }
        }
        dict_set(&new_log, "perf/train", train_total);
        memset(pufferl->profile.accum, 0, sizeof(pufferl->profile.accum));

        if (use_selfplay) {
            dict_set(&new_log, "pool/size", selfplay.pool_size);
            dict_set(&new_log, "pool/num_hist", selfplay.num_hist);
            dict_set(&new_log, "pool/num_policies", pufferl->num_policies);
        }
        // n=0 logs omit env/*; keep last complete-episode snapshot.
        int episodes = dict_get(&new_log, "env/n") > 0;
        if (ctx->artifact_owner) {
            puf_dashboard_print(ini, pufferl, &new_log, (int)pufferl->epoch);
        }
        result.cost = dict_get(&new_log, "uptime");
        result.steps = dict_get(&new_log, "agent_steps");
        if (episodes || !last_log.size) {
            dict_clear(&last_log);
            dict_copy(&last_log, &new_log);
        } else {
            dict_set(&last_log, "uptime", result.cost);
            dict_set(&last_log, "agent_steps", result.steps);
        }
        // Wait until the objective appears; do not treat negative values as missing.
        if (episodes && dict_find(&new_log, target_key)) {
            puf_log_history_add(&log_history, &last_log);
        }
        dict_clear(&new_log);
    }

    unsetenv("PUF_ACTION_RECORD");
    unsetenv("PUF_ACTION_REPLAY");
    // TrainResult curve: bin-mean over log_history (same as artifact metrics).
    DictItem* target = dict_find(&last_log, target_key);
    result.score = target ? (float)target->value : 0;

    int points = use_selfplay ? 1 : puf_ini_get(ini, "sweep", "downsample");
    assert(points >= 1 && points <= TRAIN_RESULT_MAX_POINTS
        && "sweep.downsample must be in [1, TRAIN_RESULT_MAX_POINTS]");
    result.points = points;

    if (log_history.size == 0 || points == 1) {
        result.scores[0] = result.score;
        result.costs[0] = result.cost;
        result.step_points[0] = result.steps;
    } else {
        double tmp[TRAIN_RESULT_MAX_POINTS];
        log_history_bin_mean(&log_history, target_key, points, tmp);
        for (int p = 0; p < points; p++) {
            result.scores[p] = (float)tmp[p];
        }
        log_history_bin_mean(&log_history, "uptime", points, tmp);
        for (int p = 0; p < points; p++) {
            result.costs[p] = (float)tmp[p];
        }
        log_history_bin_mean(&log_history, "agent_steps", points, tmp);
        for (int p = 0; p < points; p++) {
            result.step_points[p] = (float)tmp[p];
        }
        result.scores[points - 1] = result.score;
        result.costs[points - 1] = result.cost;
        result.step_points[points - 1] = result.steps;
    }

    long bot_games = use_selfplay ? puf_ini_get(ini, "selfplay", "eval_bot_games") : 0;
    int max_opp = use_selfplay ? puf_ini_get(ini, "selfplay", "eval_pool_size") : 0;
    long pool_games = use_selfplay ? puf_ini_get(ini, "selfplay", "eval_games") : 0;
    int bot_ladder = use_selfplay && bot_games > 0 && final_checkpoint[0];
    int pool_eval = !bot_ladder && use_selfplay && max_opp > 0
        && pool_games > 0 && final_checkpoint[0];
    long eval_episodes = puf_ini_get(ini, "base", "eval_episodes");
    int eval_epoch = (int)pufferl->epoch;
    char eval_ckpt[4096] = {0};
    if (final_checkpoint[0]) {
        snprintf(eval_ckpt, sizeof(eval_ckpt), "%s", final_checkpoint);
    }
    // Close every rank before rank-0 eval. Eval on the live DP trainer leaves
    // child vec workers in BUF_RUNNING/BUF_WAITING while rank 0 waitpid()s
    // (and previously poisoned rank-0 CUDA graphs if children exited early).
    close_pufferl(pufferl);
    if (ctx->artifact_owner && !bot_ladder && !pool_eval && eval_episodes > 0
            && eval_ckpt[0]) {
        puf_ini_put(ini, "base.load_model_path", eval_ckpt);
        TrainContext eval_ctx = {
            .rank = 0,
            .world_size = 1,
            .gpu_id = ctx->gpu_id,
            .artifact_owner = 1,
            .nccl_id = NULL,
        };
        PuffeRL* ep = eval_make(ini, &eval_ctx, EVAL_SCORE, 0);
        EvalResult r = eval_loop(ini, ep, EVAL_SCORE, 1, 0, eval_episodes,
            &last_log, eval_epoch);
        result.score = result.scores[result.points - 1] = r.score;
        close_pufferl(ep);
    }

    char log_path[4096];
    snprintf(log_path, sizeof(log_path), "%s/%s.ini", log_dir, run_id);
    if (ctx->artifact_owner) {
        FILE* fp = fopen(log_path, "w");
        assert(fp && "failed to open log for writing");
        fprintf(fp, "# PufferLib log v1\n");
        puf_ini_write(fp, ini);
        fclose(fp);
    }

    // Final Protein point (points=1): bot ladder > pool match > train curve.
    if (bot_ladder && ctx->artifact_owner) {
        puf_ini_put(ini, "base.load_model_path", final_checkpoint);
        puf_ini_put(ini, "env.num_agents", "1");
        puf_ini_put(ini, "env.num_bots", "1");
        puf_ini_put(ini, "selfplay.enabled", "0");
        puf_ini_put(ini, "vec.num_policies", "1");
        puf_ini_put(ini, "vec.hist_policy_percent", "0");
        // [bot_eval] keys are [env] names (dr, not env.dr). Dotted keys break
        // sweep argv, which flattens as section.key and splits on the last dot.
        Dict* bot_eval = puf_ini_section(ini, "bot_eval", 1);
        for (int i = 0; i < bot_eval->size; i++) {
            DictItem* over = &bot_eval->items[i];
            char ek[PUF_DICT_MAX_KEY + 8];
            snprintf(ek, sizeof(ek), "env.%s", over->key);
            puf_ini_put(ini, ek, over->str);
        }
        // Fixed parallelism; ignore swept train total_agents. Each env plays
        // bot_games / ladder_envs games, so bots face a warmed-up kNN rather
        // than being re-measured cold once per env.
        char nbuf[32];
        long envs = puf_ini_get(ini, "selfplay", "eval_bot_envs");
        snprintf(nbuf, sizeof(nbuf), "%ld", envs);
        puf_ini_put(ini, "vec.total_agents", nbuf);
        long threads = puf_ini_get(ini, "selfplay", "eval_bot_threads");
        if (threads > 0) {
            snprintf(nbuf, sizeof(nbuf), "%ld", threads);
            puf_ini_put(ini, "vec.num_threads", nbuf);
        }
        double ladder[SELFPLAY_MAX_LADDER];
        int rungs = puf_ini_get_list(ini, "selfplay", "eval_bots", ladder,
            SELFPLAY_MAX_LADDER);
        // One PuffeRL for the whole ladder. close_pufferl frees nothing, so a
        // trainer per rung is a leak. Swap bot_policy and restart instead.
        PuffeRL* ep = eval_make(ini, ctx, EVAL_SCORE, 0);
        float sum = 0;
        for (int i = 0; i < rungs; i++) {
            if (PUF_BACKEND != PUF_GPU) {
                for (int e = 0; e < ep->vec->size; e++) {
                    puf_set_bot_policy(&ep->vec->envs[e], (int)ladder[i]);
                }
            }
            env_restart(ep);
            EvalResult r = eval_loop(ini, ep, EVAL_SCORE, 0, 0, bot_games, NULL, 0);
            sum += r.perf;
            printf("bot_eval policy=%d games=%d perf=%.4f\n",
                (int)ladder[i], r.games, r.perf);
        }
        close_pufferl(ep);
        result.score = result.scores[0] = sum / rungs;
        result.points = 1;
        result.costs[0] = result.cost;
        result.step_points[0] = result.steps;
        dict_set(&last_log, "selfplay/bot_ladder_perf", result.score);
        printf("bot_eval mean_perf=%.4f\n", result.score);
    } else if (pool_eval && ctx->artifact_owner) {
        puf_ini_put(ini, "base.load_model_path", final_checkpoint);
        TrainContext eval_ctx = {.world_size = 1, .artifact_owner = 1};
        int n_opp = 0;
        float sum = 0;
        for (int i = 0; i < selfplay.pool_size && n_opp < max_opp; i++) {
            if (strcmp(selfplay.pool[i], final_checkpoint) == 0) {
                continue;
            }
            puf_ini_put(ini, "base.load_enemy_model_path", selfplay.pool[i]);
            PuffeRL* ep = eval_make(ini, &eval_ctx, EVAL_MATCH, 0);
            EvalResult r = eval_loop(ini, ep, EVAL_MATCH, 0, 0, pool_games, NULL, 0);
            close_pufferl(ep);
            sum += r.score;
            n_opp++;
            printf("selfplay_eval vs %s games=%d score=%.4f draw=%.4f\n",
                selfplay.pool[i], r.games, r.score, r.draw);
        }
        if (n_opp) {
            result.score = result.scores[0] = sum / n_opp;
            result.points = 1;
            result.costs[0] = result.cost;
            result.step_points[0] = result.steps;
            dict_set(&last_log, "selfplay/pool_score", result.score);
            printf("selfplay_eval mean_score=%.4f n=%d\n", result.score, n_opp);
        }
    }

    if (ctx->artifact_owner) {
        assert(log_history.size == 0 || dict_find(&last_log, target_key));
        puf_log_history_add(&log_history, &last_log);
        FILE* fp = fopen(log_path, "a");
        assert(fp && "failed to open log for writing");
        fprintf(fp, "\n[metrics]\n");

        // Last snapshot keys (train + selfplay eval overlays).
        if (log_history.size > 0) {
            int metric_points = points;
            double* out = (double*)calloc(metric_points, sizeof(double));
            Dict* key_src = &log_history.items[log_history.size - 1];
            for (int k = 0; k < key_src->size; k++) {
                const char* key = key_src->items[k].key;
                if (strncmp(key, "loss/", 5) == 0) {
                    continue;
                }
                log_history_bin_mean(&log_history, key, metric_points, out);
                fprintf(fp, "%s = ", key);
                for (int i = 0; i < metric_points; i++) {
                    fprintf(fp, "%s%.17g", i ? "," : "", out[i]);
                }
                fputc('\n', fp);
            }
            free(out);
        }
        fclose(fp);
    }
    for (int i = 0; i < log_history.size; i++) {
        dict_clear(&log_history.items[i]);
    }
    free(log_history.items);
    free(selfplay.pool);
    return result;
}

// Fork DP workers before any CUDA/NCCL call (those start runtime threads;
// fork after that SIGSEGVs children and rank 0 hangs in ncclCommInitRank).
// Rank 0 generates the NCCL id after fork and pipes it. Sweep trials occupy
// contiguous GPU blocks; rank 0 owns the last GPU and writes TrainResult.
TrainResult launch_train(Ini* ini) {
    int mb = puf_ini_get(ini, "train", "minibatch_size");
    int horizon = puf_ini_get(ini, "train", "horizon");
    int agents = puf_ini_get(ini, "vec", "total_agents");
    int world_size = puf_ini_get(ini, "train", "gpus");
    int gpu_offset = puf_ini_get(ini, "base", "gpu_offset");
    assert(world_size >= 1 && "train.gpus must be >= 1");
    assert(horizon > 0 && mb % horizon == 0
        && "train.minibatch_size must be divisible by train.horizon");
    assert((long)mb <= (long)horizon * agents
        && "train.minibatch_size must be <= train.horizon * vec.total_agents");
    assert(agents % (mb / horizon) == 0
        && "vec.total_agents must be divisible by minibatch rows");
    assert(horizon % ADV_VEC_WIDTH == 0
        && "train.horizon must be a multiple of ADV_VEC_WIDTH (4 float / 8 bf16)");

    const char* run_id = puf_ini_get_str(ini, "base", "run_id");
    if (!run_id[0] || strcmp(run_id, "None") == 0) {
        char buf[64];
        snprintf(buf, sizeof(buf), "%ld", (long)(1000.0 * wall_clock()));
        puf_ini_put(ini, "base.run_id", buf);
    }

    int nccl_pipe[2] = {-1, -1};
    if (world_size > 1) {
        assert(pipe(nccl_pipe) == 0 && "pipe failed");
    }

    int n_workers = world_size - 1;
    pid_t* pids = (pid_t*)calloc(n_workers, sizeof(pid_t));
    for (int rank = world_size - 1; rank >= 1; rank--) {
        pid_t pid = fork();
        assert(pid >= 0 && "fork failed");
        if (pid == 0) {
            close(nccl_pipe[1]);
            ncclUniqueId nccl_id;
            assert(read(nccl_pipe[0], &nccl_id, sizeof(nccl_id)) == (ssize_t)sizeof(nccl_id)
                && "failed to read ncclUniqueId");
            assert(freopen("/dev/null", "w", stdout) == stdout);
            TrainContext child = {
                .rank = rank,
                .world_size = world_size,
                .gpu_id = gpu_offset + rank - 1,
                .artifact_owner = 0,
                .nccl_id = &nccl_id,
            };
            run_train(ini, &child);
            // Rank 0 may still be in post-train eval. Stay alive until it
            // closes the pipe; exiting earlier aborts NCCL and poisons rank 0
            // CUDA graphs (cudaGraphLaunch fails in pufferl_forward).
            char b;
            ssize_t n = read(nccl_pipe[0], &b, 1);
            assert(n >= 0);
            close(nccl_pipe[0]);
            puf_ini_free(ini);
            exit(0);
        }
        pids[rank - 1] = pid;
    }

    ncclUniqueId nccl_id;
    ncclUniqueId* nccl_ptr = NULL;
    if (world_size > 1) {
        close(nccl_pipe[0]);
        ncclGetUniqueId(&nccl_id);
        for (int i = 0; i < n_workers; i++) {
            assert(write(nccl_pipe[1], &nccl_id, sizeof(nccl_id)) == (ssize_t)sizeof(nccl_id)
                && "failed to write ncclUniqueId");
        }
        nccl_ptr = &nccl_id;
    }

    TrainContext host = {
        .rank = 0,
        .world_size = world_size,
        .gpu_id = gpu_offset + world_size - 1,
        .artifact_owner = 1,
        .nccl_id = nccl_ptr,
    };
    TrainResult result = run_train(ini, &host);
    if (world_size > 1) {
        close(nccl_pipe[1]);
    }
    for (int i = 0; i < n_workers; i++) {
        int status = 0;
        waitpid(pids[i], &status, 0);
        assert(WIFEXITED(status) && WEXITSTATUS(status) == 0
            && "train rank worker failed");
    }
    free(pids);

    // Sweep parent reads this over the pipe; CLI train ignores (result_fd=0).
    int result_fd = puf_ini_get(ini, "base", "result_fd");
    if (result_fd > 0) {
        assert(write(result_fd, &result, sizeof(result)) == sizeof(result));
        close(result_fd);
    }
    return result;
}

#ifdef PUFFERLIB_BUILD_MAIN
#ifdef PUF_SAMPLER_TEST
int puf_original_main(int argc, char** argv) {
#else
int main(int argc, char** argv) {
#endif
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);
    if (argc < 2) {
        fprintf(stderr,
            "usage: %s train|eval|match|sweep [latest|MODEL.bin] [--headless] [--section.key=value ...]\n",
            argv[0]);
        exit(1);
    }
    const char* mode = argv[1];
    // Train forks DP workers; CUDA before that fork SIGSEGVs the children.
    if (strcmp(mode, "train") != 0) {
        int total_gpus = 0;
        assert(cudaGetDeviceCount(&total_gpus) == cudaSuccess && total_gpus >= 1
            && "no CUDA devices available");
    }
    int argi = 2;
    const char* model = NULL;
    if (strcmp(mode, "eval") == 0 && argi < argc && argv[argi][0] &&
            argv[argi][0] != '-' && strchr(argv[argi], '=') == NULL) {
        model = argv[argi++];
    }
    int headless = 0;
    char* ini_argv[argc > 0 ? (size_t)argc : 1];
    int ini_argc = 0;
    for (int i = argi; i < argc; i++) {
        if (strcmp(argv[i], "--headless") == 0) {
            headless = 1;
            continue;
        }
        ini_argv[ini_argc++] = argv[i];
    }
    Ini ini = {0};
    puf_ini_load_env(&ini, PUFFER_ENV_NAME, ini_argc, ini_argv);
    if (model) {
        puf_ini_put(&ini, "base.load_model_path", model);
    }
    TrainContext ctx = {.world_size = 1, .artifact_owner = 1};
    int render = !headless;

    if (strcmp(mode, "train") == 0) {
        launch_train(&ini);
    } else if (strcmp(mode, "sweep") == 0) {
        run_sweep(&ini, argv[0]);
    } else if (strcmp(mode, "eval") == 0) {
        run_eval(&ini, &ctx, EVAL_SCORE, 1, render);
    } else if (strcmp(mode, "match") == 0) {
        run_eval(&ini, &ctx, EVAL_MATCH, 1, render);
    } else {
        assert(0 && "unknown mode (train|eval|match|sweep)");
    }

    puf_ini_free(&ini);
    return 0;
}
#endif

#ifdef PUF_SAMPLER_TEST
#include "sampler_test.cuh"

// Grid narrowing for the rollout forward's elementwise kernels (PUF_NARROW_BLOCKS caps the grid; 0 = unchanged; never in training).
static inline int nh_narrow_grid(int blocks, bool training) {
    static thread_local int cap = -1;
    if (cap < 0) cap = getenv("PUF_NARROW_BLOCKS") ? atoi(getenv("PUF_NARROW_BLOCKS")) : 0;
    return (!training && cap > 0 && blocks > cap) ? cap : blocks;
}

#ifndef NH_ENV_TURN
#ifdef PUFFER_NETHACK
#define NH_ENV_TURN(e) ((long)(e)->blstats[NLE_BL_TIME])
#define NH_ENV_DEPTH(e) ((long)(e)->blstats[NLE_BL_DEPTH])
#else
#define NH_ENV_TURN(e) 0L
#define NH_ENV_DEPTH(e) 0L
#endif
#endif

#endif
