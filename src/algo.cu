#include <set>
#include <string>
#include <mutex>
#include <cublasLt.h>
#include "entity_fused.cuh"
thread_local cublasLtHandle_t g_nh_epilogue_handle = NULL;
// PufferNet model API + architecture
// Writing custom nets in 4.0+ requires a fair bit of code because you are
// responsible for defining your own activation and gradient buffers.
// You usually only ever need a custom Encoder.
typedef void (*init_weights_fn)(void* weights, ulong* seed, cudaStream_t stream);
typedef void (*reg_params_fn)(void* weights, Allocator* alloc);
typedef void (*reg_train_fn)(void* weights, void* buf, Allocator* acts, Allocator* grads, int B_TT);
typedef void (*reg_rollout_fn)(void* weights, void* buf, Allocator* alloc, int B);
typedef void* (*create_weights_fn)(void* self);
typedef Prec (*forward_fn)(void* weights, void* activations, Prec input, cudaStream_t stream);
typedef void (*encoder_backward_fn)(void* weights, void* activations,
    Prec grad, cudaStream_t stream);
typedef Prec (*decoder_backward_fn)(void* weights, void* activations,
    Float grad_logits, Float grad_logstd, Float grad_value, cudaStream_t stream);
typedef Prec (*network_forward_fn)(void* weights, Prec x,
    Prec state, void* activations, cudaStream_t stream);
typedef Prec (*network_forward_train_fn)(void* weights, Prec x,
    Prec state, Prec terminals, void* activations, int agent_off,
    cudaStream_t stream);
typedef Prec (*network_backward_fn)(void* weights,
    Prec grad, void* activations, cudaStream_t stream);

struct Encoder {
    forward_fn forward;
    encoder_backward_fn backward;
    init_weights_fn init_weights;
    reg_params_fn reg_params;
    reg_train_fn reg_train;
    reg_rollout_fn reg_rollout;
    create_weights_fn create_weights;
    int in_dim, out_dim;
    size_t activation_size;  // sizeof(EncoderActivations) or custom override
};

struct EncoderWeights {
    Prec weight;
    int in_dim, out_dim;
};

struct EncoderActivations {
    Prec out, saved_input, wgrad_scratch;
};

struct Decoder {
    forward_fn forward;
    decoder_backward_fn backward;
    init_weights_fn init_weights;
    reg_params_fn reg_params;
    reg_train_fn reg_train;
    reg_rollout_fn reg_rollout;
    create_weights_fn create_weights;
    int hidden_dim, output_dim;
    bool continuous;
    size_t activation_size;
};

struct DecoderWeights {
    Prec weight, logstd;
    int hidden_dim, output_dim;
    bool continuous;
};

struct DecoderActivations {
    Prec out, grad_out, saved_input, grad_input, wgrad_scratch, logstd_scratch;
};

struct Network {
    network_forward_fn forward;
    network_forward_train_fn forward_train;
    network_backward_fn backward;
    init_weights_fn init_weights;
    reg_params_fn reg_params;
    reg_train_fn reg_train;
    reg_rollout_fn reg_rollout;
    create_weights_fn create_weights;
    int hidden, num_layers, horizon;
};

// Side-stream dW (mm_tn) overlaps dX (mm_nn) on main during linear bwd.
thread_local cudaEvent_t g_main_ready = NULL;
thread_local cudaStream_t g_dw_stream = NULL;
thread_local cudaEvent_t g_dw_done = NULL;
constexpr int DW_STREAMS = 2;
thread_local cudaStream_t g_dw_streams[DW_STREAMS]; /* async wgrads round-robin over the streams (no head-of-line wait) */
thread_local int g_dw_rr = 0;

// Concurrent streams need separate scratch buffers.
struct CublasStream {
    cudaStream_t stream;
    cublasHandle_t handle;
    void* workspace;
};
constexpr int CUBLAS_MAX_STREAMS = 48; /* the partition recreates the learner streams in the complement: more live streams per thread */
thread_local CublasStream g_cublas_streams[CUBLAS_MAX_STREAMS];
thread_local int g_num_cublas_streams = 0;

// Initialize on the calling thread before capturing any GEMMs on this stream.
#include "tile_gemm.h"
void cublas_init_stream(cudaStream_t stream) {
    tiles::init(); /* split-K workspaces must exist before any graph capture */
    assert(g_num_cublas_streams < CUBLAS_MAX_STREAMS);
    const size_t ws_bytes = 4 * 1024 * 1024;
    CublasStream* cs = &g_cublas_streams[g_num_cublas_streams++];
    cs->stream = stream;
    cublasCreate(&cs->handle);
    assert(cudaMalloc(&cs->workspace, ws_bytes) == cudaSuccess);
    // Set the stream first: cublasSetStream resets the workspace.
    cublasSetStream(cs->handle, stream);
    cublasSetWorkspace(cs->handle, cs->workspace, ws_bytes);
    cublasSetMathMode(cs->handle, CUBLAS_DEFAULT_MATH);
}

static cublasHandle_t cublas_handle(cudaStream_t stream) {
    int i = 0;
    while (i < g_num_cublas_streams && g_cublas_streams[i].stream != stream) i++;
    assert(i < g_num_cublas_streams);
    return g_cublas_streams[i].handle;
}

void cublas_init_handle() {
    entity_fused_init();
    if (getenv("NH_FUSED_BR") && atoi(getenv("NH_FUSED_BR")) && !g_nh_epilogue_handle)
        assert(cublasLtCreate(&g_nh_epilogue_handle) == CUBLAS_STATUS_SUCCESS);
    // Evaluation creates another trainer on this thread with new streams.
    g_num_cublas_streams = 0;
    cublas_init_stream(0);
    cudaStreamCreateWithFlags(&g_dw_stream, cudaStreamNonBlocking);
    cublas_init_stream(g_dw_stream);
    g_dw_streams[0] = g_dw_stream; g_dw_rr = 0;
    for (int k = 1; k < DW_STREAMS; k++) {
        cudaStreamCreateWithFlags(&g_dw_streams[k], cudaStreamNonBlocking);
        cublas_init_stream(g_dw_streams[k]);
    }
    cudaEventCreateWithFlags(&g_dw_done, cudaEventDisableTiming);
    cudaEventCreateWithFlags(&g_main_ready, cudaEventDisableTiming);
}

// Dense row-major GEMM: C = alpha * op_a(A) @ op_b(B) + beta * C
#include <vector>
/* PUF_INFER_LT=id,tile,stages: inference GEMMs (K=64, N 192/208/80) on a low-smem cuBLASLt kernel with the same summation order (smem/stages_test.cu) */
thread_local cublasLtHandle_t g_infer_lt = NULL;
struct InferLtPlan { int M, N, K; cublasLtMatmulDesc_t desc; cublasLtMatrixLayout_t a, b, c; cublasLtMatmulAlgo_t algo; };
thread_local std::vector<InferLtPlan> g_infer_plans;
/* PUF_INFER_LT_CHECK=1: each low-smem GEMM is shadowed by cublasGemmEx into scratch and compared bit for bit (device printf on mismatch) */
__device__ unsigned long long g_ilt_bad, g_ilt_calls;
__global__ void ilt_cmp_kernel(const unsigned short* a, const unsigned short* b, int n, int M, int N) {
    int bad = 0; for (int i = blockIdx.x * blockDim.x + threadIdx.x; i < n; i += gridDim.x * blockDim.x) bad += a[i] != b[i];
    if (bad) { unsigned long long prev = atomicAdd(&g_ilt_bad, (unsigned long long)bad); if (prev == 0) printf("INFER_LT_CHECK MISMATCH M=%d N=%d\n", M, N); }
    if (blockIdx.x == 0 && threadIdx.x == 0) { unsigned long long c = atomicAdd(&g_ilt_calls, 1ULL) + 1; if ((c & (c - 1)) == 0 && c >= 1024) printf("INFER_LT_CHECK calls=%llu bad_elements=%llu\n", c, g_ilt_bad); }
}
thread_local void* g_ilt_scratch = NULL;
/* PUF_INFER_LT_BIG=id,tile,stages (default 21,15,12; 0 = off) */
static const char* infer_lt_big() { static const char* e = getenv("PUF_INFER_LT_BIG") ? getenv("PUF_INFER_LT_BIG") : "21,15,12"; return (e[0] == '0' && !e[1]) ? NULL : e; }
static void infer_lt_init() { if (getenv("PUF_INFER_LT") || infer_lt_big() || getenv("PUF_INFER_LT_ALL")) assert(cublasLtCreate(&g_infer_lt) == CUBLAS_STATUS_SUCCESS);
    if (getenv("PUF_INFER_LT_CHECK")) assert(cudaMalloc(&g_ilt_scratch, (size_t)512 * 1536 * 2) == cudaSuccess); }
static bool infer_lt_try(cublasOperation_t op_a, cublasOperation_t op_b, int M, int N, int K, void* A, void* B, void* C, cudaStream_t stream, float alpha, float beta) {
    if (!g_infer_lt || op_a != CUBLAS_OP_N || op_b != CUBLAS_OP_T || M > 512 || alpha != 1.0f || beta != 0.0f) return false;
    bool big = K == 512 && N == 1536 && M != 384; /* PUF_INFER_LT_BIG: the h512 MinGRU step; at 384 rows cublasGemmEx picks another summation order */
    static int lt_all = getenv("PUF_INFER_LT_ALL") ? atoi(getenv("PUF_INFER_LT_ALL")) : 0; /* every other inference GEMM on the Lt heuristic without split-K (rounding-level) */
    bool covered = big ? infer_lt_big() != NULL : (getenv("PUF_INFER_LT") && K == 64 && (N == 192 || N == 208 || N == 80));
    if (!covered && !(lt_all && K <= 512)) return false; /* the K=1536/1698 Muon grams stay on cublasGemmEx */
    bool all_path = !covered;
    InferLtPlan* p = NULL;
    for (InferLtPlan& q : g_infer_plans) if (q.M == M && q.N == N && q.K == K) { p = &q; break; }
    if (!p) {
        int id = 21, tile = CUBLASLT_MATMUL_TILE_32x32, stages = CUBLASLT_MATMUL_STAGES_64x1;
        if (!all_path) sscanf(big ? infer_lt_big() : getenv("PUF_INFER_LT"), "%d,%d,%d", &id, &tile, &stages);
        InferLtPlan q = {}; q.M = M; q.N = N; q.K = K;
        cublasOperation_t tr = CUBLAS_OP_T;
        assert(cublasLtMatmulDescCreate(&q.desc, CUBLAS_COMPUTE, CUDA_R_32F) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(q.desc, CUBLASLT_MATMUL_DESC_TRANSA, &tr, sizeof(tr)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&q.a, CUBLAS_PRECISION, K, N, K) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&q.b, CUBLAS_PRECISION, K, M, K) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&q.c, CUBLAS_PRECISION, N, M, N) == CUBLAS_STATUS_SUCCESS);
        if (all_path) { /* heuristic's first choice without split-K and without workspace */
            cublasLtMatmulPreference_t pref; cublasLtMatmulPreferenceCreate(&pref); size_t ws = 0; uint32_t rmask = CUBLASLT_REDUCTION_SCHEME_NONE;
            cublasLtMatmulPreferenceSetAttribute(pref, CUBLASLT_MATMUL_PREF_MAX_WORKSPACE_BYTES, &ws, sizeof ws); cublasLtMatmulPreferenceSetAttribute(pref, CUBLASLT_MATMUL_PREF_REDUCTION_SCHEME_MASK, &rmask, sizeof rmask);
            cublasLtMatmulHeuristicResult_t res; int cnt = 0;
            bool ok = cublasLtMatmulAlgoGetHeuristic(g_infer_lt, q.desc, q.a, q.b, q.c, q.c, pref, 1, &res, &cnt) == CUBLAS_STATUS_SUCCESS && cnt == 1;
            cublasLtMatmulPreferenceDestroy(pref);
            if (!ok) { cublasLtMatmulDescDestroy(q.desc); cublasLtMatrixLayoutDestroy(q.a); cublasLtMatrixLayoutDestroy(q.b); cublasLtMatrixLayoutDestroy(q.c); return false; }
            q.algo = res.algo; uint32_t hid = 0; size_t sz; cublasLtMatmulAlgoConfigGetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_ID, &hid, 4, &sz);
            fprintf(stderr, "INFER_LT_ALL M=%d N=%d K=%d id=%u\n", M, N, K, hid);
        } else {
        assert(cublasLtMatmulAlgoInit(g_infer_lt, CUBLAS_COMPUTE, CUDA_R_32F, CUBLAS_PRECISION, CUBLAS_PRECISION, CUBLAS_PRECISION, CUBLAS_PRECISION, id, &q.algo) == CUBLAS_STATUS_SUCCESS);
        uint32_t t = tile, st = stages, red = 0; int32_t sk = 1;
        assert(cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_TILE_ID, &t, sizeof(t)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_STAGES_ID, &st, sizeof(st)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_SPLITK_NUM, &sk, sizeof(sk)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_REDUCTION_SCHEME, &red, sizeof(red)) == CUBLAS_STATUS_SUCCESS);
        cublasLtMatmulHeuristicResult_t chk;
        assert(cublasLtMatmulAlgoCheck(g_infer_lt, q.desc, q.a, q.b, q.c, q.c, &q.algo, &chk) == CUBLAS_STATUS_SUCCESS && chk.workspaceSize == 0);
        fprintf(stderr, "INFER_LT M=%d N=%d K=%d id=%d tile=%d stages=%d\n", M, N, K, id, tile, stages);
        }
        g_infer_plans.push_back(q); p = &g_infer_plans.back();
    }
    assert(cublasLtMatmul(g_infer_lt, p->desc, &alpha, B, p->a, A, p->b, &beta, C, p->c, C, p->c, &p->algo, NULL, 0, stream) == CUBLAS_STATUS_SUCCESS);
    if (g_ilt_scratch && (long)M * N <= 512L * 1536) {
        cublasGemmEx(cublas_handle(stream), CUBLAS_OP_T, CUBLAS_OP_N, N, M, K, &alpha, B, CUBLAS_PRECISION, K, A, CUBLAS_PRECISION, K, &beta,
            g_ilt_scratch, CUBLAS_PRECISION, N, CUBLAS_COMPUTE, CUBLAS_GEMM_DEFAULT);
        ilt_cmp_kernel<<<64, 256, 0, stream>>>((const unsigned short*)C, (const unsigned short*)g_ilt_scratch, M * N, M, N);
    }
    return true;
}
/* PUF_TRAIN_LT_PINS="opa,opb,M,N,K:id,tile,stages,splitk,red,ws;..." routes those cublasGemmExDense shapes through cuBLASLt
   with the pinned algo (workspace <= the stream's 4 MB). Layouts mirror the cublasGemmEx call below. */
struct TrainLtPlan { int opa, opb, M, N, K; cublasLtMatmulDesc_t desc; cublasLtMatrixLayout_t a, b, c; cublasLtMatmulAlgo_t algo; size_t ws; bool ok; };
thread_local std::vector<TrainLtPlan> g_train_lt_plans; thread_local cublasLtHandle_t g_train_lt_handle = NULL;
static bool train_lt_generic(cublasOperation_t op_a, cublasOperation_t op_b, int M, int N, int K, void* A, void* B, void* C, cudaStream_t stream, float alpha, float beta) {
    static const char* pins = getenv("PUF_TRAIN_LT_PINS");
    if (!pins) return false;
    int oa = op_a == CUBLAS_OP_T, ob = op_b == CUBLAS_OP_T;
    TrainLtPlan* p = NULL;
    for (auto& q : g_train_lt_plans) if (q.opa == oa && q.opb == ob && q.M == M && q.N == N && q.K == K) { p = &q; break; }
    if (!p) {
        TrainLtPlan q = {}; q.opa = oa; q.opb = ob; q.M = M; q.N = N; q.K = K; q.ok = false;
        char key[64]; snprintf(key, sizeof key, "%d,%d,%d,%d,%d:", oa, ob, M, N, K); const char* s = strstr(pins, key);
        if (s) {
            if (!g_train_lt_handle) assert(cublasLtCreate(&g_train_lt_handle) == CUBLAS_STATUS_SUCCESS);
            cublasOperation_t ta = op_b, tb = op_a; int lda = oa ? M : K, ldb = ob ? K : N;
            assert(cublasLtMatmulDescCreate(&q.desc, CUBLAS_COMPUTE_32F, CUDA_R_32F) == CUBLAS_STATUS_SUCCESS);
            cublasLtMatmulDescSetAttribute(q.desc, CUBLASLT_MATMUL_DESC_TRANSA, &ta, sizeof ta); cublasLtMatmulDescSetAttribute(q.desc, CUBLASLT_MATMUL_DESC_TRANSB, &tb, sizeof tb);
            if (ob) assert(cublasLtMatrixLayoutCreate(&q.a, CUBLAS_PRECISION, K, N, ldb) == CUBLAS_STATUS_SUCCESS); else assert(cublasLtMatrixLayoutCreate(&q.a, CUBLAS_PRECISION, N, K, ldb) == CUBLAS_STATUS_SUCCESS);
            if (oa) assert(cublasLtMatrixLayoutCreate(&q.b, CUBLAS_PRECISION, M, K, lda) == CUBLAS_STATUS_SUCCESS); else assert(cublasLtMatrixLayoutCreate(&q.b, CUBLAS_PRECISION, K, M, lda) == CUBLAS_STATUS_SUCCESS);
            assert(cublasLtMatrixLayoutCreate(&q.c, CUBLAS_PRECISION, N, M, N) == CUBLAS_STATUS_SUCCESS);
            int id, tile, stages, splitk; unsigned red; size_t ws;
            if (sscanf(s + strlen(key), "%d,%d,%d,%d,%u,%zu", &id, &tile, &stages, &splitk, &red, &ws) == 6 &&
                cublasLtMatmulAlgoInit(g_train_lt_handle, CUBLAS_COMPUTE_32F, CUDA_R_32F, CUBLAS_PRECISION, CUBLAS_PRECISION, CUBLAS_PRECISION, CUBLAS_PRECISION, id, &q.algo) == CUBLAS_STATUS_SUCCESS) {
                uint32_t tl = tile, sg = stages, rd = red; int32_t sk = splitk;
                cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_TILE_ID, &tl, sizeof tl); cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_STAGES_ID, &sg, sizeof sg);
                cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_SPLITK_NUM, &sk, sizeof sk); cublasLtMatmulAlgoConfigSetAttribute(&q.algo, CUBLASLT_ALGO_CONFIG_REDUCTION_SCHEME, &rd, sizeof rd);
                cublasLtMatmulHeuristicResult_t chk;
                if (cublasLtMatmulAlgoCheck(g_train_lt_handle, q.desc, q.a, q.b, q.c, q.c, &q.algo, &chk) == CUBLAS_STATUS_SUCCESS && chk.workspaceSize <= (4UL << 20)) { q.ws = chk.workspaceSize; q.ok = true; }
            }
            fprintf(stderr, "TRAIN_LT opa=%d opb=%d M=%d N=%d K=%d %s\n", oa, ob, M, N, K, q.ok ? "pinned" : "REJECTED (cublasGemmEx)");
        }
        g_train_lt_plans.push_back(q); p = &g_train_lt_plans.back();
    }
    if (!p->ok) return false;
    void* workspace = NULL; for (int i = 0; i < g_num_cublas_streams; i++) if (g_cublas_streams[i].stream == stream) { workspace = g_cublas_streams[i].workspace; break; }
    if (p->ws && !workspace) return false;
    return cublasLtMatmul(g_train_lt_handle, p->desc, &alpha, B, p->a, A, p->b, &beta, C, p->c, C, p->c, &p->algo, p->ws ? workspace : NULL, p->ws ? (4UL << 20) : 0, stream) == CUBLAS_STATUS_SUCCESS;
}
static void cublasGemmExDense(cublasOperation_t op_a, cublasOperation_t op_b,
        int M, int N, int K, void* A, void* B, void* C,
        cudaStream_t stream, float alpha = 1.0f, float beta = 0.0f) {
    { static int glog = getenv("PUF_GEMM_LOG") ? atoi(getenv("PUF_GEMM_LOG")) : 0; if (glog == 3) fprintf(stderr, "GEMM_CALL infer=%d opa=%d opb=%d M=%d N=%d K=%d\n", g_infer_lt != NULL, (int)op_a, (int)op_b, M, N, K); }
    if (getenv("PUF_GEMM_LOG") && atoi(getenv("PUF_GEMM_LOG")) == 2) fprintf(stderr, "GEMM_CALL %d %d %d %d %d %g %g %d %d %d\n", (int)op_a, (int)op_b, M, N, K, alpha, beta,
        (int)((uintptr_t)A & 255), (int)((uintptr_t)B & 255), (int)((uintptr_t)C & 255));
    else if (getenv("PUF_GEMM_LOG")) { static std::mutex mu; static std::set<std::string> seen; char k[128]; snprintf(k, sizeof k, "%d %d %d %d %d %g %g", (int)op_a, (int)op_b, M, N, K, alpha, beta);
        std::lock_guard<std::mutex> g(mu); if (seen.insert(k).second) fprintf(stderr, "GEMM_SHAPE opa=%d opb=%d M=%d N=%d K=%d alpha=%g beta=%g\n", (int)op_a, (int)op_b, M, N, K, alpha, beta); }
    if(infer_lt_try(op_a,op_b,M,N,K,A,B,C,stream,alpha,beta))return;
    if (!(op_a == CUBLAS_OP_N && op_b == CUBLAS_OP_T && M <= 512)) { /* learner shapes on our tiles; inference GEMMs keep their pinned cuBLAS paths */
        tiles::Op t = {op_a == CUBLAS_OP_T, op_b == CUBLAS_OP_T, M, N, K, A, op_a == CUBLAS_OP_N ? K : M, B, op_b == CUBLAS_OP_N ? N : K, C, N, C, N, alpha, beta, NULL, false, 0};
        if (tiles::gemm(t, stream)) return; }
    if(train_lt_generic(op_a,op_b,M,N,K,A,B,C,stream,alpha,beta))return;
    int lda = (op_a == CUBLAS_OP_N) ? K : M;
    int ldb = (op_b == CUBLAS_OP_N) ? N : K;
    cublasGemmEx(cublas_handle(stream), op_b, op_a, N, M, K, &alpha,
        B, CUBLAS_PRECISION, ldb, A, CUBLAS_PRECISION, lda, &beta,
        C, CUBLAS_PRECISION, N, CUBLAS_COMPUTE, CUBLAS_GEMM_DEFAULT);
}


// out(...,N) = alpha * a(...,K) @ b(N,K)^T + beta * out: leading dims folded into M
void puf_mm(Prec* a, Prec* b, Prec* out, cudaStream_t stream,
        float alpha = 1.0f, float beta = 0.0f) {
    int M = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int K = a->shape[ndim(a->shape)-1];
    int N = b->shape[ndim(b->shape)-2];
    cublasGemmExDense(CUBLAS_OP_N, CUBLAS_OP_T, M, N, K,
        a->data, b->data, out->data, stream, alpha, beta);
}

// out(M,N) = alpha * a(...,M)^T @ b(...,N) + beta * out: leading dims folded into K
void puf_mm_tn(Prec* a, Prec* b, Prec* out, cudaStream_t stream,
        float alpha = 1.0f, float beta = 0.0f) {
    int M = a->shape[ndim(a->shape)-1];
    int K = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int N = b->shape[ndim(b->shape)-1];
    cublasGemmExDense(CUBLAS_OP_T, CUBLAS_OP_N, M, N, K,
        a->data, b->data, out->data, stream, alpha, beta);
}

// out(...,N) = alpha * a(...,K) @ b(K,N) + beta * out: leading dims folded into M
void puf_mm_nn(Prec* a, Prec* b, Prec* out, cudaStream_t stream,
        float alpha = 1.0f, float beta = 0.0f) {
    int M = batch_size(a->shape) * a->shape[ndim(a->shape)-2];
    int K = a->shape[ndim(a->shape)-1];
    int N = b->shape[ndim(b->shape)-1];
    cublasGemmExDense(CUBLAS_OP_N, CUBLAS_OP_N, M, N, K,
        a->data, b->data, out->data, stream, alpha, beta);
}

// Queue dW (mm_tn) on side stream once inputs are ready on main. Per-layer
// wgrad buffers are disjoint so multiple dWs can queue; puf_dw_join before muon.
/* SMs the learner's streams can use (the green partition under PUF_GREEN_TRAIN, else the device). Fixed-grid learner kernels size
   their grids from it (PUF_LEARNER_GRIDS, default 1) so a resident wave fills the learner's SMs instead of the device's. */
static int g_learner_sms = 0;
static int puf_learner_sms() { if (!g_learner_sms) { int d, n; cudaGetDevice(&d); cudaDeviceGetAttribute(&n, cudaDevAttrMultiProcessorCount, d); g_learner_sms = n; } return g_learner_sms; }
static int puf_grid_sms() { static int on = getenv("PUF_LEARNER_GRIDS") ? atoi(getenv("PUF_LEARNER_GRIDS")) : 1; if (on) return puf_learner_sms(); int d, n; cudaGetDevice(&d); cudaDeviceGetAttribute(&n, cudaDevAttrMultiProcessorCount, d); return n; }
void puf_mm_tn_async_after(Prec* a, Prec* b, Prec* out, cudaStream_t main_stream) {
    cudaStream_t dw = g_dw_streams[g_dw_rr++ % DW_STREAMS];
    cudaEventRecord(g_main_ready, main_stream);
    cudaStreamWaitEvent(dw, g_main_ready, 0);
    puf_mm_tn(a, b, out, dw);
}

void puf_dw_join(cudaStream_t consumer) {
    for (int k = 0; k < DW_STREAMS; k++) {
        cudaEventRecord(g_dw_done, g_dw_streams[k]);
        cudaStreamWaitEvent(consumer, g_dw_done, 0);
    }
}

// Weight init (needs cast, grid_size, numel/ndim from pufferl substrate).
__global__ void uniform_scale_kernel(float* data, float bound, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        data[idx] = data[idx] * 2.0f * bound - bound;
    }
}

// Uniform(-1/sqrt(fan_in), 1/sqrt(fan_in))
void puf_kaiming_init(Prec* dst,
        float gain, ulong seed, cudaStream_t stream) {
    assert(ndim(dst->shape) == 2);
    long rows = dst->shape[0], cols = dst->shape[1];
    assert(rows > 0 && cols > 0);
    long n = rows * cols;
    float bound = gain / sqrtf((float)cols);
    float* buf;
    cudaMalloc(&buf, n * sizeof(float));
    curandGenerator_t gen;
    curandCreateGenerator(&gen, CURAND_RNG_PSEUDO_DEFAULT);
    curandSetPseudoRandomGeneratorSeed(gen, seed);
    curandGenerateUniform(gen, buf, n);
    curandDestroyGenerator(gen);
    uniform_scale_kernel<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(buf, bound, n);
    cast<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(dst->data, buf, n);
    cudaFree(buf);
}

__device__ __forceinline__ float sigmoid(float x) {
    float z = expf(-fabsf(x));
    return x >= 0.0f ? 1.0f / (1.0f + z) : z / (1.0f + z);
}

__device__ __forceinline__ float lerp(float a, float b, float w) {
    float diff = b - a;
    return (fabsf(w) < 0.5f) ? a + w * diff : b - diff * (1.0f - w);
}

// Rollout MinGRU step: h = (1-z)*h + z*h_tilde, highway out = s*h + (1-s)*x.
__global__ void mingru_gate(precision_t* out, precision_t* next_state,
        const precision_t* combined, const precision_t* state_in,
        const precision_t* x_in, int H, int B) {
    int N = B * H;
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < N; idx += gridDim.x * blockDim.x) {

        int b = idx / H;
        int h = idx % H;

        int combined_base = b * 3 * H;
        float hidden = to_float(combined[combined_base + h]);
        float gate = to_float(combined[combined_base + H + h]);
        float proj = to_float(combined[combined_base + 2*H + h]);
        float state = to_float(state_in[idx]);
        float x = to_float(x_in[idx]);

        float z = sigmoid(gate);
        float h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
        float h_out = lerp(state, h_tilde, z);
        next_state[idx] = from_float(h_out);

        float s = sigmoid(proj);
        out[idx] = from_float(s * h_out + (1.0f - s) * x);
    }
}

#include "gru_v5.cuh"
/* PUF_SCHED_AGENT: the forward reads/writes GRU state and RNG per agent (no gather/scatter) and writes its records straight into the rollout buffer */
struct AgentFwd { const int* idx; const float* term; const int* tt; precision_t* init; long init_stride; int horizon; long aoff; precision_t* full_state; long lstride;
    curandStatePhilox4_32_10_t* rng; float* rec_act; precision_t* rec_lp; precision_t* rec_val; int B, Hh, amaj, Ap; };
thread_local AgentFwd g_ag = {};
/* mingru_gate on the agents' state rows: row aidx[b] (zero for padded or terminal rows, snapshot at horizon starts), written back in place */
__global__ void mingru_gate_agent(precision_t* out, const precision_t* combined, const precision_t* x_in, int H, int B, AgentFwd ag, int layer) {
    int N = B * H;
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < N; idx += gridDim.x * blockDim.x) {
        int b = idx / H, h = idx % H, a = ag.idx[b], srow = a < 0 ? 0 : a;
        long si = (long)layer * ag.lstride + (long)srow * H + h;
        int combined_base = b * 3 * H;
        float hidden = to_float(combined[combined_base + h]);
        float gate = to_float(combined[combined_base + H + h]);
        float proj = to_float(combined[combined_base + 2*H + h]);
        precision_t sv = (a < 0 || ag.term[b] != 0.0f) ? from_float(0.0f) : ag.full_state[si];
        if (ag.init && a >= 0 && ag.tt[b] % ag.horizon == 0) ag.init[(long)(ag.tt[b] / ag.horizon) * ag.init_stride + layer * ag.aoff + (long)srow * H + h] = sv;
        float state = to_float(sv);
        float x = to_float(x_in[idx]);
        float z = sigmoid(gate);
        float h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
        float h_out = lerp(state, h_tilde, z);
        if (a >= 0) ag.full_state[si] = from_float(h_out);
        float s = sigmoid(proj);
        out[idx] = from_float(s * h_out + (1.0f - s) * x);
    }
}
/* mingru_gate_agent on bf16 pairs (two adjacent hidden units per thread, same per-element arithmetic) */
__global__ void mingru_gate_agent2(precision_t* out, const precision_t* combined, const precision_t* x_in, int H, int B, AgentFwd ag, int layer) {
    int H2 = H / 2, N = B * H2;
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < N; idx += gridDim.x * blockDim.x) {
        int b = idx / H2, h = 2 * (idx % H2), a = ag.idx[b], srow = a < 0 ? 0 : a;
        long si = (long)layer * ag.lstride + (long)srow * H + h;
        const precision_t* cb = combined + (long)b * 3 * H + h;
        __nv_bfloat162 hid2 = *(const __nv_bfloat162*)cb, gat2 = *(const __nv_bfloat162*)(cb + H), pro2 = *(const __nv_bfloat162*)(cb + 2 * H);
        __nv_bfloat162 x2 = *(const __nv_bfloat162*)(x_in + (long)b * H + h);
        bool zero = a < 0 || ag.term[b] != 0.0f;
        __nv_bfloat162 sv2 = zero ? __floats2bfloat162_rn(0.0f, 0.0f) : *(const __nv_bfloat162*)(ag.full_state + si);
        if (ag.init && a >= 0 && ag.tt[b] % ag.horizon == 0) *(__nv_bfloat162*)(ag.init + (long)(ag.tt[b] / ag.horizon) * ag.init_stride + layer * ag.aoff + (long)srow * H + h) = sv2;
        float ho[2], o[2];
        #pragma unroll
        for (int c = 0; c < 2; c++) {
            float hidden = c ? __high2float(hid2) : __low2float(hid2), gate = c ? __high2float(gat2) : __low2float(gat2), proj = c ? __high2float(pro2) : __low2float(pro2);
            float state = c ? __high2float(sv2) : __low2float(sv2), x = c ? __high2float(x2) : __low2float(x2);
            float z = sigmoid(gate);
            float h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
            ho[c] = lerp(state, h_tilde, z);
            float sg = sigmoid(proj);
            o[c] = sg * ho[c] + (1.0f - sg) * x;
        }
        if (a >= 0) *(__nv_bfloat162*)(ag.full_state + si) = __floats2bfloat162_rn(ho[0], ho[1]);
        *(__nv_bfloat162*)(out + (long)b * H + h) = __floats2bfloat162_rn(o[0], o[1]);
    }
}
/* NH_GRU_STACK=1: slot threads run the 4-layer minGRU inference stack as one exact kernel; packed weights refresh per actor version */
thread_local unsigned* g_gru_packed = NULL;
thread_local const precision_t* g_gru_w[8];
thread_local int g_gru_L = 0;
#include "gru512.cuh"
thread_local unsigned* g_g512_packed = NULL; thread_local const precision_t* g_g512_w[8]; thread_local int g_g512_L = 0;
thread_local int g_g512_H = 0;
static int puf_skip_scan() { static int v = getenv("PUF_SKIP_SCAN") ? atoi(getenv("PUF_SKIP_SCAN")) : 0; return v; } /* timing-only ceiling: scan row kernels not launched */
/* half-height (16-step) scan blocks run the learner's scans ~8% faster at h512 but crowd the rollout forward on a shared GPU; default them on only
   when the learner has its own SM partition (PUF_GREEN_TRAIN) */
static int scan_ty_default(int H) { return H >= 256 && getenv("PUF_GREEN_TRAIN") && atoi(getenv("PUF_GREEN_TRAIN")) ? 16 : 32; } /* h64: the denser blocks cost the rollout more DRAM than they save */
static void gru_stack_init(int Hh) { if (getenv("NH_GRU_STACK") && atoi(getenv("NH_GRU_STACK"))) assert(cudaMalloc((void**)&g_gru_packed, (size_t)8 * GRU5_NT8 * 32 * GRU5_KS * 2 * 4) == cudaSuccess);
    static int part = getenv("PUF_GREEN_SM") && atoi(getenv("PUF_GREEN_SM")) < 128 && (!getenv("PUF_GREEN_INFER") || atoi(getenv("PUF_GREEN_INFER"))); /* fused GRU: 256 blocks = 1.6 waves on an inference partition, cuBLAS+gate is faster there */
    if (Hh == 512 && (getenv("NH_GRU512") ? atoi(getenv("NH_GRU512")) : !part)) { g_g512_H = Hh; /* h1024 is exact too but costs the learner (+7% NC epoch): 512-wide CTAs stay off */ assert(cudaMalloc((void**)&g_g512_packed, (size_t)8 * g512_layer_words(Hh) * 4) == cudaSuccess); }
    if (getenv("NH_GRU512_DBG")) fprintf(stderr, "G512 init Hh=%d packed=%p\n", Hh, (void*)g_g512_packed); } /* NH_GRU512=0 disables, 8/16/32 pick the CTA width */

// Train scan buffers. Cache post-reset h inputs; recompute outputs in bwd.
struct PrefixScan {
    precision_t* combined_ptr = NULL;
    precision_t* state_ptr = NULL;
    precision_t* input_ptr = NULL;  // (B, T, H) pre-projection input (highway)
    precision_t* terminals_ptr = NULL;  // (B, T), reset before step t if terminal[t]
    int B = 0, T = 0, H = 0;
    Prec scan_h;  // (B, T, H), recurrent input to each step
    Prec out, next_state;
    Prec grad_combined, grad_state;
    Prec grad_input;
    int ckpt = 0;  // PUF_SCAN_CKPT: scan_h holds only each TILE chunk's first step; the row backward re-walks the chunk
    int c0 = 0, c1 = 0;  // always 0 now: kept because the forward row kernel compiles 1% faster reading its chunk range from the struct
};

// Train scan: match rollout's precision_t recurrent state between steps.
__global__ void mingru_scan_forward(PrefixScan scan) {
    int T_seq = scan.T, H = scan.H, B = scan.B;
    precision_t* __restrict__ out = scan.out.data;
    precision_t* __restrict__ next_state = scan.next_state.data;
    precision_t* __restrict__ scan_h = scan.scan_h.data;
    const precision_t* __restrict__ combined = scan.combined_ptr;
    const precision_t* __restrict__ state = scan.state_ptr;
    const precision_t* __restrict__ input = scan.input_ptr;
    const precision_t* __restrict__ terminals = scan.terminals_ptr;

    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B * H) {
        return;
    }

    int b = idx / H;
    int h = idx % H;

    int bH = b * H;
    int H3 = 3 * H;
    int H2 = 2 * H;
    int bHT = bH * T_seq;
    const int out_base = bHT + h;
    int cbase = 3 * bHT;

    // h_0
    float h_t = to_float(state[bH + h]);
    int h_base = b * T_seq * H + h;

    const precision_t* __restrict__ combined_h_base = &combined[cbase + h];
    const precision_t* __restrict__ combined_g_base = &combined[cbase + H + h];
    const precision_t* __restrict__ combined_p_base = &combined[cbase + H2 + h];

    int out_curr = out_base;
    int t_offset = 0;

    for (int t = 0; t < T_seq; t++) {
        // terminal[t] and observation[t] are emitted together after the prior step.
        if (terminals != NULL && to_float(terminals[b * T_seq + t]) != 0.0f) {
            h_t = 0.0f;
        }
        scan_h[h_base + t * H] = from_float(h_t);

        float hidden_val = to_float(__ldg(&combined_h_base[t_offset]));
        float gate_val = to_float(__ldg(&combined_g_base[t_offset]));
        float proj_val = to_float(__ldg(&combined_p_base[t_offset]));
        float x_val = to_float(__ldg(&input[out_base + t * H]));

        // h = (1-z)*h + z*h_tilde  (exact sigmoid; matches prior train log-space)
        float z = sigmoid(gate_val);
        float h_tilde = (hidden_val >= 0.0f) ? hidden_val + 0.5f : sigmoid(hidden_val);
        h_t = lerp(h_t, h_tilde, z);

        float proj_sigmoid = sigmoid(proj_val);
        out[out_curr] = from_float(proj_sigmoid * h_t + (1.0f - proj_sigmoid) * x_val);
        h_t = to_float(from_float(h_t));

        out_curr += H;
        t_offset += H3;
    }

    next_state[bH + h] = from_float(h_t);
}

// Linear reverse scan. Cache is bf16 h only; a,z,h_tilde recomputed from gates in f32.
__global__ void mingru_scan_backward(PrefixScan scan,
        const precision_t* __restrict__ grad_out,
        const precision_t* __restrict__ grad_next_state) {
    int T_seq = scan.T, H = scan.H, B = scan.B;
    precision_t* __restrict__ grad_combined = scan.grad_combined.data;
    precision_t* __restrict__ grad_state = scan.grad_state.data;
    precision_t* __restrict__ grad_input = scan.grad_input.data;
    const precision_t* __restrict__ combined = scan.combined_ptr;
    const precision_t* __restrict__ input = scan.input_ptr;
    const precision_t* __restrict__ terminals = scan.terminals_ptr;
    const precision_t* __restrict__ scan_h = scan.scan_h.data;

    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B * H) {
        return;
    }

    int b = idx / H;
    int h = idx % H;

    int bHT = b * H * T_seq;
    int cbase = 3 * bHT;
    int H3 = 3 * H;
    int H2 = 2 * H;
    const int state_idx = b * H + h;
    const int out_base = bHT + h;
    const int h_base = b * T_seq * H + h;

    const precision_t* __restrict__ combined_h_base = &combined[cbase + h];
    const precision_t* __restrict__ combined_g_base = &combined[cbase + H + h];
    const precision_t* __restrict__ combined_p_base = &combined[cbase + H2 + h];

    precision_t* __restrict__ grad_combined_h_base = &grad_combined[cbase + h];
    precision_t* __restrict__ grad_combined_g_base = &grad_combined[cbase + H + h];
    precision_t* __restrict__ grad_combined_p_base = &grad_combined[cbase + H2 + h];

    // dh flowing into h_t from the future (and grad_next at t=T).
    float dh = to_float(grad_next_state[state_idx]);

    for (int t = T_seq; t >= 1; --t) {
        int t0 = t - 1;  // 0-based step
        int t_offset = t0 * H3;
        int input_idx = out_base + t0 * H;

        float h_prev = to_float(__ldg(&scan_h[h_base + (t - 1) * H]));

        float hidden_val = to_float(__ldg(&combined_h_base[t_offset]));
        float gate_val = to_float(__ldg(&combined_g_base[t_offset]));
        float proj_val = to_float(__ldg(&combined_p_base[t_offset]));
        float x_val = to_float(__ldg(&input[input_idx]));
        float grad_out_val = to_float(__ldg(&grad_out[input_idx]));

        float z = sigmoid(gate_val);
        float h_tilde = (hidden_val >= 0.0f) ? hidden_val + 0.5f : sigmoid(hidden_val);
        float h_t = lerp(h_prev, h_tilde, z);
        float proj_sigmoid = sigmoid(proj_val);

        // highway: out = s*h + (1-s)*x
        float dh_from_out = grad_out_val * proj_sigmoid;
        float grad_proj = grad_out_val * (h_t - x_val) * proj_sigmoid * (1.0f - proj_sigmoid);
        grad_input[input_idx] = from_float(grad_out_val * (1.0f - proj_sigmoid));
        grad_combined_p_base[t_offset] = from_float(grad_proj);

        float dh_total = dh + dh_from_out;

        // h = (1-z)*h_prev + z*h_tilde
        float d_h_prev = dh_total * (1.0f - z);
        float d_h_tilde = dh_total * z;
        float d_z = dh_total * (h_tilde - h_prev);

        // z = sigmoid(gate)
        float d_gate = d_z * z * (1.0f - z);
        // h_tilde = hidden+0.5  or  sigmoid(hidden)
        float d_hidden = (hidden_val >= 0.0f)
            ? d_h_tilde
            : d_h_tilde * h_tilde * (1.0f - h_tilde);

        grad_combined_h_base[t_offset] = from_float(d_hidden);
        grad_combined_g_base[t_offset] = from_float(d_gate);

        // terminal before this step zeroed h_prev contribution into this step;
        // after bwd through the step, cut gradient flow into pre-reset state.
        dh = d_h_prev;
        if (terminals != NULL &&
                to_float(terminals[b * T_seq + t0]) != 0.0f) {
            dh = 0.0f;
        }
    }

    grad_state[state_idx] = from_float(dh);
}



// Coalesced T-tile load + sequential apply. 32 h-threads apply after the load.
// Use when T is long and seq occupancy B*H is not already huge.
#define MINGRU_TILE 32

template<int TILE, int TY = TILE>
__global__ void mingru_scan_forward_row(PrefixScan scan) {
    int T_seq = scan.T, H = scan.H;
    int hx = threadIdx.x, t_local = threadIdx.y;
    /* TY < TILE: 1D grid-stride over (sequence, 32-column) tiles */
    int nhb = (H + 31) / 32, ntile = TY == TILE ? 1 : scan.B * nhb;
    for (int tile = TY == TILE ? 0 : blockIdx.x; tile < ntile; tile += TY == TILE ? 1 : gridDim.x) {
    int h = (TY == TILE ? blockIdx.y : tile % nhb) * 32 + hx;
    int h_ok = h < H;
    int b = TY == TILE ? blockIdx.x : tile / nhb, H3 = 3 * H, bHT = b * H * T_seq, cbase = 3 * bHT;
    int c1 = scan.c1 ? scan.c1 : (T_seq + TILE - 1) / TILE;
    float h_t = h_ok ? to_float((scan.c0 ? scan.next_state.data : scan.state_ptr)[b * H + h]) : 0.0f;
    __shared__ float sm_z[TILE][32];
    __shared__ float sm_ht[TILE][32];
    __shared__ float sm_s[TILE][32];
    __shared__ float sm_x[TILE][32];
    __shared__ float sm_term[TILE][32];
    for (int c = scan.c0; c < c1; c++) {
        for (int tl = t_local; tl < TILE; tl += TY) {
        int t = c * TILE + tl;
        float z = 0.0f, h_tilde = 0.0f, s = 0.0f, x = 0.0f, term = 0.0f;
        if (t < T_seq && h_ok) {
            int off = t * H3 + h;
            const precision_t* cp = scan.combined_ptr + cbase + off;
            float hidden = to_float(cp[0]);
            float gate = to_float(cp[H]);
            float proj = to_float(cp[2 * H]);
            x = to_float(scan.input_ptr[bHT + t * H + h]);
            z = sigmoid(gate);
            h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
            s = sigmoid(proj);
            term = scan.terminals_ptr != NULL &&
                to_float(scan.terminals_ptr[b * T_seq + t]) != 0.0f;
        }
        sm_z[tl][hx] = z;
        sm_ht[tl][hx] = h_tilde;
        sm_s[tl][hx] = s;
        sm_x[tl][hx] = x;
        sm_term[tl][hx] = term;
        }
        __syncthreads();
        if (t_local == 0 && h_ok) {
            int nloc = min(TILE, T_seq - c * TILE);
            for (int i = 0; i < nloc; i++) {
                if (sm_term[i][hx] != 0.0f) {
                    h_t = 0.0f;
                }
                int tt = c * TILE + i;
                if (!scan.ckpt || i == 0) scan.scan_h.data[bHT + tt * H + h] = from_float(h_t);
                h_t = lerp(h_t, sm_ht[i][hx], sm_z[i][hx]);
                float sv = sm_s[i][hx];
                scan.out.data[bHT + tt * H + h] =
                    from_float(sv * h_t + (1.0f - sv) * sm_x[i][hx]);
                h_t = to_float(from_float(h_t));
            }
        }
        __syncthreads();
    }
    if (t_local == 0 && h_ok) {
        scan.next_state.data[b * H + h] = from_float(h_t);
    }
    }
}


template<int TILE, int TY = TILE>
__global__ void mingru_scan_backward_row(PrefixScan scan,
        const precision_t* __restrict__ grad_out,
        const precision_t* __restrict__ grad_next_state) {
    int T_seq = scan.T, H = scan.H;
    int hx = threadIdx.x, t_local = threadIdx.y;
    /* TY < TILE: 1D grid-stride over (sequence, 32-column) tiles */
    int nhb = (H + 31) / 32, ntile = TY == TILE ? 1 : scan.B * nhb;
    for (int tile = TY == TILE ? 0 : blockIdx.x; tile < ntile; tile += TY == TILE ? 1 : gridDim.x) {
    int h = (TY == TILE ? blockIdx.y : tile % nhb) * 32 + hx;
    int h_ok = h < H;
    int b = TY == TILE ? blockIdx.x : tile / nhb, H3 = 3 * H, bHT = b * H * T_seq, cbase = 3 * bHT;
    int c1 = (T_seq + TILE - 1) / TILE, c0 = 0;
    float dh = h_ok ? to_float(grad_next_state[b * H + h]) : 0.0f;
    __shared__ float sm_z[TILE][32];
    __shared__ float sm_ht[TILE][32];
    __shared__ float sm_s[TILE][32];
    __shared__ float sm_x[TILE][32];
    __shared__ float sm_hp[TILE][32];
    __shared__ float sm_go[TILE][32];
    __shared__ float sm_hid[TILE][32];
    __shared__ float sm_term[TILE][32];
    for (int c = c1 - 1; c >= c0; c--) {
        for (int tl = t_local; tl < TILE; tl += TY) {
        int t = c * TILE + tl;
        float z = 0.0f, h_tilde = 0.0f, s = 0.0f, x = 0.0f;
        float h_prev = 0.0f, gout = 0.0f, hidden = 0.0f, term = 0.0f;
        if (t < T_seq && h_ok) {
            int off = t * H3 + h;
            const precision_t* cp = scan.combined_ptr + cbase + off;
            hidden = to_float(cp[0]);
            float gate = to_float(cp[H]);
            float proj = to_float(cp[2 * H]);
            x = to_float(scan.input_ptr[bHT + t * H + h]);
            if (!scan.ckpt) h_prev = to_float(scan.scan_h.data[bHT + t * H + h]);
            gout = to_float(grad_out[bHT + t * H + h]);
            z = sigmoid(gate);
            h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden);
            s = sigmoid(proj);
            term = scan.terminals_ptr != NULL &&
                to_float(scan.terminals_ptr[b * T_seq + t]) != 0.0f;
        }
        sm_z[tl][hx] = z;
        sm_ht[tl][hx] = h_tilde;
        sm_s[tl][hx] = s;
        sm_x[tl][hx] = x;
        sm_hp[tl][hx] = h_prev;
        sm_go[tl][hx] = gout;
        sm_hid[tl][hx] = hidden;
        sm_term[tl][hx] = term;
        }
        __syncthreads();
        if (t_local == 0 && h_ok) {
            if (scan.ckpt) {
                float hh = to_float(scan.scan_h.data[bHT + (c * TILE) * H + h]);
                for (int i = 0; i < min(TILE, T_seq - c * TILE); i++) {
                    if (sm_term[i][hx] != 0.0f) hh = 0.0f;
                    sm_hp[i][hx] = hh;
                    hh = lerp(hh, sm_ht[i][hx], sm_z[i][hx]);
                    hh = to_float(from_float(hh));
                }
            }
            for (int i = min(TILE, T_seq - c * TILE) - 1; i >= 0; i--) {
                int tt = c * TILE + i;
                float z = sm_z[i][hx];
                float s = sm_s[i][hx];
                float gout = sm_go[i][hx];
                float h_tilde = sm_ht[i][hx];
                float h_prev = sm_hp[i][hx];
                float h_t = lerp(h_prev, h_tilde, z);
                float dh_total = dh + gout * s;
                float d_h_tilde = dh_total * z;
                precision_t* gc = scan.grad_combined.data + cbase + tt * H3 + h;
                scan.grad_input.data[bHT + tt * H + h] =
                    from_float(gout * (1.0f - s));
                gc[0] = from_float(
                    sm_hid[i][hx] >= 0.0f ? d_h_tilde
                    : d_h_tilde * h_tilde * (1.0f - h_tilde));
                gc[H] =
                    from_float(dh_total * (h_tilde - h_prev) * z * (1.0f - z));
                gc[2 * H] =
                    from_float(gout * (h_t - sm_x[i][hx]) * s * (1.0f - s));
                dh = sm_term[i][hx] != 0.0f ? 0.0f : dh_total * (1.0f - z);
            }
        }
        __syncthreads();
    }
    if (t_local == 0 && h_ok) {
        scan.grad_state.data[b * H + h] = from_float(dh);
    }
    }
}



__global__ void sum_rows_to_precision_kernel(precision_t* __restrict__ dst,
        const float* __restrict__ src, int R, int C) {
    int col = blockIdx.x * blockDim.x + threadIdx.x;
    if (col >= C) {
        return;
    }
    float sum = 0.0f;
    for (int r = 0; r < R; r++) {
        sum += src[r * C + col];
    }
    dst[col] = from_float(sum);
}

__global__ void assemble_decoder_grad(
        precision_t* __restrict__ dst, const float* __restrict__ grad_logits,
        const float* __restrict__ grad_value, int B_TT, int od, int od_plus_1) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= B_TT * od_plus_1) {
        return;
    }
    int row = idx / od_plus_1, col = idx % od_plus_1;
    dst[idx] = from_float((col < od) ? grad_logits[row * od + col] : grad_value[row]);
}

Prec encoder_forward(void* w, void* activations, Prec input, cudaStream_t stream) {
    EncoderWeights* ew = (EncoderWeights*)w;
    EncoderActivations* a = (EncoderActivations*)activations;
    // Train acts register saved_input; rollout acts leave it null.
    if (a->saved_input.data) {
        puf_copy(&a->saved_input, &input, stream);
    }
    puf_mm(&input, &ew->weight, &a->out, stream);
    return a->out;
}

void encoder_backward(void* w, void* activations, Prec grad, cudaStream_t stream) {
    EncoderActivations* a = (EncoderActivations*)activations;
    // Last layer before join: nothing left on main to overlap, so sync dW.
    puf_mm_tn(&grad, &a->saved_input, &a->wgrad_scratch, stream);
}

void encoder_init_weights(void* w, ulong* seed, cudaStream_t stream) {
    EncoderWeights* ew = (EncoderWeights*)w;
    Prec wt = {
        .data = ew->weight.data,
        .shape = {ew->out_dim, ew->in_dim},
    };
    puf_kaiming_init(&wt, sqrtf(2.0f), (*seed)++, stream);
}

void encoder_reg_params(void* w, Allocator* alloc) {
    EncoderWeights* ew = (EncoderWeights*)w;
    ew->weight = {.shape = {ew->out_dim, ew->in_dim}};
    alloc_register(alloc, &ew->weight);
}

void encoder_reg_train(void* w, void* activations,
        Allocator* acts, Allocator* grads, int B_TT) {
    EncoderWeights* ew = (EncoderWeights*)w;
    EncoderActivations* a = (EncoderActivations*)activations;
    *a = (EncoderActivations){
        .out =              {.shape = {B_TT, ew->out_dim}},
        .saved_input =      {.shape = {B_TT, ew->in_dim}},
        .wgrad_scratch =    {.shape = {ew->out_dim, ew->in_dim}},
    };
    alloc_register(acts, &a->out);
    alloc_register(acts, &a->saved_input);
    alloc_register(grads, &a->wgrad_scratch);
}

void encoder_reg_rollout(void* w, void* activations, Allocator* alloc, int B) {
    EncoderWeights* ew = (EncoderWeights*)w;
    EncoderActivations* a = (EncoderActivations*)activations;
    a->out = {.shape = {B, ew->out_dim}};
    alloc_register(alloc, &a->out);
}

void* encoder_create_weights(void* self) {
    Encoder* e = (Encoder*)self;
    EncoderWeights* ew = (EncoderWeights*)calloc(1, sizeof(EncoderWeights));
    ew->in_dim = e->in_dim; ew->out_dim = e->out_dim;
    return ew;
}

thread_local const int* g_row_valid = NULL; thread_local int g_row_valid_rows = 0;
/* PUF_SCHED_BUCKETS: while a row-bucket forward is captured, rows = bucket and rows_ref = the slot's full rows (fused plans reuse the full plan's algorithm) */
thread_local int g_fwd_rows = 0, g_fwd_rows_ref = 0;
Prec decoder_forward(void* w, void* activations, Prec input, cudaStream_t stream) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    if (a->saved_input.data) {
        puf_copy(&a->saved_input, &input, stream);
    }
    puf_mm(&input, &dw->weight, &a->out, stream);
    return a->out;
}

void decoder_init_weights(void* w, ulong* seed, cudaStream_t stream) {
    DecoderWeights* dw = (DecoderWeights*)w;
    Prec wt = {
        .data = dw->weight.data,
        .shape = {dw->output_dim + 1, dw->hidden_dim},
    };
    puf_kaiming_init(&wt, 1.0f, (*seed)++, stream);
}

void decoder_reg_params(void* w, Allocator* alloc) {
    DecoderWeights* dw = (DecoderWeights*)w;
    dw->weight = {.shape = {dw->output_dim + 1, dw->hidden_dim}};
    alloc_register(alloc, &dw->weight);
    if (dw->continuous) {
        dw->logstd = {.shape = {1, dw->output_dim}};
        alloc_register(alloc,&dw->logstd);
    }
}

void decoder_reg_train(void* w, void* activations,
        Allocator* acts, Allocator* grads, int B_TT) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    int od1 = dw->output_dim + 1;
    *a = (DecoderActivations){
        .out =              {.shape = {B_TT, od1}},
        .grad_out =         {.shape = {B_TT, od1}},
        .saved_input =      {.shape = {B_TT, dw->hidden_dim}},
        .grad_input =       {.shape = {B_TT, dw->hidden_dim}},
        .wgrad_scratch =    {.shape = {od1, dw->hidden_dim}},
        .logstd_scratch =   {.shape = {1, dw->output_dim}},
    };
    alloc_register(acts, &a->out);
    alloc_register(acts, &a->saved_input);
    alloc_register(acts, &a->grad_out);
    alloc_register(acts, &a->grad_input);
    alloc_register(grads, &a->wgrad_scratch);
    if (dw->continuous) {
        alloc_register(grads, &a->logstd_scratch);
    }
}

void decoder_reg_rollout(void* w, void* activations, Allocator* alloc, int B) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    a->out = {.shape = {B, dw->output_dim + 1}};
    alloc_register(alloc, &a->out);
}

void* decoder_create_weights(void* self) {
    Decoder* d = (Decoder*)self;
    DecoderWeights* dw = (DecoderWeights*)calloc(1, sizeof(DecoderWeights));
    dw->hidden_dim = d->hidden_dim;
    dw->output_dim = d->output_dim;
    dw->continuous = d->continuous;
    return dw;
}

Prec decoder_backward(void* w, void* activations, Float grad_logits,
        Float grad_logstd, Float grad_value, cudaStream_t stream) {
    DecoderWeights* dw = (DecoderWeights*)w;
    DecoderActivations* a = (DecoderActivations*)activations;
    int B_TT = a->saved_input.shape[0];
    int od = dw->output_dim, od1 = od + 1;
    assemble_decoder_grad<<<grid_size(B_TT * od1), BLOCK_SIZE, 0, stream>>>(
        a->grad_out.data, grad_logits.data, grad_value.data, B_TT, od, od1);
    // dW // dX: weight grad on side stream, dX on main (needed for residual chain).
    puf_mm_tn_async_after(&a->grad_out, &a->saved_input, &a->wgrad_scratch, stream);
    if (dw->continuous && grad_logstd.data != NULL) {
        sum_rows_to_precision_kernel<<<grid_size(dw->output_dim), BLOCK_SIZE, 0, stream>>>(
            a->logstd_scratch.data, grad_logstd.data, B_TT, dw->output_dim);
    }
    puf_mm_nn(&a->grad_out, &dw->weight, &a->grad_input, stream);
    return a->grad_input;
}

struct MinGRUActivations {
    // Rollout
    Prec* combined;       // (B rollout, 3*T)[num_layers]
    Prec out;             // (B rollout, T)
    Prec next_state;      // (B rollout, T)
    // Training
    Prec* saved_inputs;   // (B, TT, T)[num_layers]
    PrefixScan* scan_bufs;           // [num_layers]
    Prec* combined_bufs;  // (B*TT, 3*T)[num_layers]
    Prec* wgrad_scratch;  // (3*T, T)[num_layers]
    Prec grad_input_buf;  // (B*TT, T)
    Prec grad_next_state; // (B, 1, T)
};

struct MinGRUWeights {
    int hidden, num_layers, horizon;
    Prec* weights;  // [num_layers]
};

Prec mingru_state_layer(Prec& state, int layer, int agent_off, int B) {
    long A = state.shape[1], H = state.shape[2];
    return {
        .data = state.data + ((long)layer * A + agent_off) * H,
        .shape = {B, H},
    };
}

void mingru_init_weights(void* w, ulong* seed, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    for (int i = 0; i < m->num_layers; i++) {
        Prec w2d = {
            .data = m->weights[i].data,
            .shape = {3 * m->hidden, m->hidden},
        };
        puf_kaiming_init(&w2d, 1.0f, (*seed)++, stream);
    }
}

void mingru_reg_params(void* w, Allocator* alloc) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    for (int i = 0; i < m->num_layers; i++) {
        m->weights[i] = {.shape = {3 * m->hidden, m->hidden}};
        alloc_register(alloc, &m->weights[i]);
    }
}

void mingru_reg_train(void* w, void* activations,
        Allocator* acts, Allocator* grads, int B_TT) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int H = m->hidden, TT = m->horizon, B = B_TT / TT;
    a->saved_inputs = (Prec*)calloc(m->num_layers, sizeof(Prec));
    a->scan_bufs = (PrefixScan*)calloc(m->num_layers, sizeof(PrefixScan));
    a->combined_bufs = (Prec*)calloc(m->num_layers, sizeof(Prec));
    a->wgrad_scratch = (Prec*)calloc(m->num_layers, sizeof(Prec));
    a->grad_input_buf = {.shape = {B_TT, H}};
    a->grad_next_state = {.shape = {B, 1, H}};
    alloc_register(acts, &a->grad_input_buf);
    alloc_register(acts, &a->grad_next_state);
    for (int i = 0; i < m->num_layers; i++) {
        a->scan_bufs[i] = {
            .B = B, .T = TT, .H = H,
            .scan_h =           {.shape = {B, TT, H}},
            .out =              {.shape = {B, TT, H}},
            .next_state =       {.shape = {B, 1, H}},
            .grad_combined =    {.shape = {B, TT, 3 * H}},
            .grad_state =       {.shape = {B, 1, H}},
            .grad_input =       {.shape = {B, TT, H}},
        };
        a->saved_inputs[i]  = {.shape = {B, TT, H}};
        a->combined_bufs[i] = {.shape = {B_TT, 3 * H}};
        a->wgrad_scratch[i] = {.shape = {3 * H, H}};
        alloc_register(acts, &a->saved_inputs[i]);
        alloc_register(acts, &a->combined_bufs[i]);
        alloc_register(acts, &a->scan_bufs[i].out);
        alloc_register(acts, &a->scan_bufs[i].next_state);
        alloc_register(acts, &a->scan_bufs[i].scan_h);
        alloc_register(acts, &a->scan_bufs[i].grad_combined);
        alloc_register(acts, &a->scan_bufs[i].grad_state);
        alloc_register(acts, &a->scan_bufs[i].grad_input);
        alloc_register(grads, &a->wgrad_scratch[i]);
    }
}

void mingru_reg_rollout(void* weights, void* activations,
        Allocator* alloc, int B_inf) {
    MinGRUWeights* w = (MinGRUWeights*)weights;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int H = w->hidden;
    a->combined = (Prec*)calloc(w->num_layers, sizeof(Prec));
    for (int i = 0; i < w->num_layers; i++) {
        a->combined[i] = {.shape = {B_inf, 3 * H}};
        alloc_register(alloc, &a->combined[i]);
    }
    a->out = {.shape = {B_inf, H}};
    a->next_state = {.shape = {B_inf, H}};
    alloc_register(alloc, &a->out);
    alloc_register(alloc, &a->next_state);
}

void* mingru_create_weights(void* self) {
    Network* n = (Network*)self;
    MinGRUWeights* mw = (MinGRUWeights*)calloc(1, sizeof(MinGRUWeights));
    mw->hidden = n->hidden;
    mw->num_layers = n->num_layers;
    mw->horizon = n->horizon;
    mw->weights = (Prec*)calloc(n->num_layers, sizeof(Prec));
    return mw;
}

Prec mingru_forward(void* w, Prec x, Prec state,
        void* activations, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int B = state.shape[1];
    int H = state.shape[2];
#if defined(PUF_MINGRU_NOCOPY) && !defined(PRECISION_FLOAT)
    if (g_gru_packed && H == GRU5_H && m->num_layers == 4 && B % GRU5_RB == 0) {
        for (int i = 0; i < 4; i++) g_gru_w[i] = m->weights[i].data;
        g_gru_L = 4;
        if (g_ag.idx) gru5_launch(x.data, g_gru_packed, g_ag.full_state, g_ag.lstride, a->out.data, B, 4, stream, g_ag.idx, g_ag.term, g_ag.tt, g_ag.init, g_ag.init_stride, g_ag.horizon, g_ag.aoff);
        else gru5_launch(x.data, g_gru_packed, state.data, (long)state.shape[1] * H, a->out.data, B, 4, stream);
        return a->out;
    }
#endif
    if (g_g512_packed && H == g_g512_H && B % G512_RB == 0 && m->num_layers <= 8) { /* NH_GRU512: fused GEMM + gate per layer (h512 or h1024), ping-pong through combined[0] */
        for (int i = 0; i < m->num_layers; i++) g_g512_w[i] = m->weights[i].data;
        g_g512_L = m->num_layers;
        const precision_t* xin = x.data; precision_t* bufs[2] = {a->combined[0].data, a->out.data};
        for (int l = 0; l < m->num_layers; l++) {
            precision_t* o = ((m->num_layers - 1 - l) & 1) ? bufs[0] : bufs[1]; /* the last layer lands in a->out */
            if (g_ag.idx) g512_launch(xin, g_g512_packed, g_ag.full_state, g_ag.lstride, o, B, l, stream, H, g_ag.idx, g_ag.term, g_ag.tt, g_ag.init, g_ag.init_stride, g_ag.horizon, g_ag.aoff);
            else g512_launch(xin, g_g512_packed, state.data, (long)state.shape[1] * H, o, B, l, stream, H);
            xin = o;
        }
        return a->out;
    }
    for (int i = 0; i < m->num_layers; i++) {
        Prec state_i = mingru_state_layer(state, i, 0, B);
        puf_mm(&x, &m->weights[i], &a->combined[i], stream);
#ifdef PUF_MINGRU_NOCOPY
        static int gate2 = getenv("NH_GATE2") ? atoi(getenv("NH_GATE2")) : 1;
        if (g_ag.idx && gate2 && sizeof(precision_t) == 2 && H % 2 == 0 && g_ag.lstride % 2 == 0 && g_ag.init_stride % 2 == 0 && g_ag.aoff % 2 == 0)
            mingru_gate_agent2<<<infer_grid(grid_size(B * H / 2)), BLOCK_SIZE, 0, stream>>>(a->out.data, a->combined[i].data, x.data, H, B, g_ag, i);
        else if (g_ag.idx) mingru_gate_agent<<<infer_grid(grid_size(B*H)), BLOCK_SIZE, 0, stream>>>(a->out.data, a->combined[i].data, x.data, H, B, g_ag, i);
        else mingru_gate<<<infer_grid(grid_size(B*H)), BLOCK_SIZE, 0, stream>>>(
            a->out.data, state_i.data, a->combined[i].data, state_i.data, x.data, H, B);
#else
        mingru_gate<<<infer_grid(grid_size(B*H)), BLOCK_SIZE, 0, stream>>>(
            a->out.data, a->next_state.data,
            a->combined[i].data, state_i.data, x.data, H, B);
        puf_copy(&state_i, &a->next_state, stream);
#endif
        x = a->out;
    }
    return x;
}

/* PUF_SEQ_GROUPS (default 2; 4 allowed; 1 = off): the minGRU training layers run the minibatch's sequences as groups on their own
   streams, so one group's scan (bandwidth work) overlaps another's GEMM (tensor work). GEMM rows and scan sequences are independent and the row-slice
   GEMMs keep the full GEMM's tile plan, so every element is computed as before; the weight-gradient GEMM still runs once. */
static int seq_groups() { static int g = getenv("PUF_SEQ_GROUPS") ? atoi(getenv("PUF_SEQ_GROUPS")) : 2; return g; }
static cudaStream_t g_grp_stream = NULL, g_grp_streams[4] = {}; static cudaEvent_t g_grp_ev;
static cudaStream_t grp_stream(int g, cudaStream_t main) { return g ? g_grp_streams[g] : main; }
void mingru_group_init(cudaStream_t main) {
    if (seq_groups() < 2 || g_grp_stream) return;
    int prio = 0; assert(cudaStreamGetPriority(main, &prio) == cudaSuccess);
    assert(seq_groups() == 2 || seq_groups() == 4);
    for (int g = 1; g < seq_groups(); g++) {
        if (g_train_stream_hook) g_grp_streams[g] = g_train_stream_hook(prio);
        else assert(cudaStreamCreateWithPriority(&g_grp_streams[g], cudaStreamNonBlocking, prio) == cudaSuccess);
        cublas_init_stream(g_grp_streams[g]);
    }
    g_grp_stream = g_grp_streams[1];
    assert(cudaEventCreateWithFlags(&g_grp_ev, cudaEventDisableTiming) == cudaSuccess);
    fprintf(stderr, "PUF_SEQ_GROUPS=%d: minGRU training layers as sequence groups on their own streams (priority %d)\n", seq_groups(), prio);
}
static void grp_fork(int G, cudaStream_t main) { cudaEventRecord(g_grp_ev, main); for (int g = 1; g < G; g++) cudaStreamWaitEvent(g_grp_streams[g], g_grp_ev, 0); }
static void grp_join(int G, cudaStream_t main) { for (int g = 1; g < G; g++) { cudaEventRecord(g_grp_ev, g_grp_streams[g]); cudaStreamWaitEvent(main, g_grp_ev, 0); } }
static PrefixScan scan_group(PrefixScan s, int b0, int nb) {
    long T = s.T, H = s.H; PrefixScan g = s; g.B = nb;
    g.combined_ptr += (long)b0 * T * 3 * H; g.state_ptr += (long)b0 * H; g.input_ptr += (long)b0 * T * H;
    if (g.terminals_ptr) g.terminals_ptr += (long)b0 * T;
    g.scan_h.data += (long)b0 * T * H; g.out.data += (long)b0 * T * H; g.next_state.data += (long)b0 * H;
    g.grad_combined.data += (long)b0 * T * 3 * H; g.grad_state.data += (long)b0 * H; g.grad_input.data += (long)b0 * T * H;
    g.scan_h.shape[0] = g.out.shape[0] = g.next_state.shape[0] = g.grad_combined.shape[0] = g.grad_state.shape[0] = g.grad_input.shape[0] = nb;
    return g;
}
static bool scan_row_path(const PrefixScan& scan) { return scan.ckpt || scan.T >= 256 && scan.B * scan.H <= 32768 || scan.T >= 128 && scan.H <= 32; }
static void mingru_scan_fwd_launch(PrefixScan& scan, bool row, cudaStream_t stream) {
    if (row) {
        int tile=getenv("PUF_SCAN_TILE")?atoi(getenv("PUF_SCAN_TILE")):32;
        dim3 grid(scan.B, (scan.H + 31) / 32);
#define NH_SCAN_LAUNCH(T) do { if (!puf_skip_scan()) mingru_scan_forward_row<T><<<grid, dim3(32,T), 0, stream>>>(scan); } while (0)
        static int sty_f = getenv("PUF_SCAN_TY") ? atoi(getenv("PUF_SCAN_TY")) : scan_ty_default(scan.H);
        if (puf_skip_scan()) {} else if (tile == 32 && sty_f == 16) mingru_scan_forward_row<32, 16><<<scan.B * ((scan.H + 31) / 32), dim3(32, 16), 0, stream>>>(scan);
        else if(tile==4) { NH_SCAN_LAUNCH(4); }
        else if(tile==8) { NH_SCAN_LAUNCH(8); }
        else if(tile==16) { NH_SCAN_LAUNCH(16); }
        else { NH_SCAN_LAUNCH(32); }
#undef NH_SCAN_LAUNCH
    } else {
        int block=BLOCK_SIZE;
        assert(!scan.ckpt && "PUF_SCAN_CKPT needs the row scan");
        mingru_scan_forward<<<(scan.B * scan.H + block - 1)/block, block, 0, stream>>>(scan);
    }
}
static void mingru_scan_bwd_launch(PrefixScan& scan, bool row, const precision_t* grad, const precision_t* gns, cudaStream_t stream) {
    if (row) {
        int tile=getenv("PUF_SCAN_TILE")?atoi(getenv("PUF_SCAN_TILE")):32;
        dim3 grid(scan.B, (scan.H + 31) / 32);
#define NH_SCAN_LAUNCH(T) do { if (!puf_skip_scan()) mingru_scan_backward_row<T><<<grid, dim3(32,T), 0, stream>>>(scan, grad, gns); } while (0)
        static int sty_b = getenv("PUF_SCAN_TY") ? atoi(getenv("PUF_SCAN_TY")) : scan_ty_default(scan.H);
        if (puf_skip_scan()) {} else if (tile == 32 && sty_b == 16) mingru_scan_backward_row<32, 16><<<scan.B * ((scan.H + 31) / 32), dim3(32, 16), 0, stream>>>(scan, grad, gns);
        else if(tile==4) { NH_SCAN_LAUNCH(4); }
        else if(tile==8) { NH_SCAN_LAUNCH(8); }
        else if(tile==16) { NH_SCAN_LAUNCH(16); }
        else { NH_SCAN_LAUNCH(32); }
#undef NH_SCAN_LAUNCH
    } else {
        int block=BLOCK_SIZE;
        assert(!scan.ckpt && "PUF_SCAN_CKPT needs the row scan");
        mingru_scan_backward<<<(scan.B * scan.H + block - 1)/block, block, 0, stream>>>(scan, grad, gns);
    }
}
Prec mingru_forward_train(void* w, Prec x, Prec state, Prec terminals,
        void* activations, int agent_off, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int B = (int)x.shape[0];
    int G = (seq_groups() >= 2 && g_grp_stream && B % seq_groups() == 0 && ndim(x.shape) == 3) ? seq_groups() : 1;
    if (G > 1) grp_fork(G, stream);
    for (int i = 0; i < m->num_layers; i++) {
#ifdef PUF_MINGRU_NOCOPY
        a->saved_inputs[i].data=x.data;
#else
        puf_copy(&a->saved_inputs[i], &x, stream);
#endif
        Prec state_i = mingru_state_layer(state, i, agent_off, B);
        PrefixScan& scan = a->scan_bufs[i];
        scan.combined_ptr = a->combined_bufs[i].data;
        scan.state_ptr = state_i.data;
        scan.input_ptr = a->saved_inputs[i].data;
        scan.terminals_ptr = terminals.data;
        static int scan_ckpt = getenv("PUF_SCAN_CKPT") ? atoi(getenv("PUF_SCAN_CKPT")) : 0;
        scan.ckpt = scan_ckpt;
        if (G > 1) {
            int nb = B / G; long T = scan.T, H = scan.H; bool row = scan_row_path(scan);
            for (int g = 0; g < G; g++) {
                cudaStream_t st = grp_stream(g, stream);
                Prec xg = x; xg.data = x.data + (long)g * nb * T * H; xg.shape[0] = nb;
                Prec cg = a->combined_bufs[i]; cg.data = cg.data + (long)g * nb * T * 3 * H; cg.shape[0] = nb * (int)T;
                tiles::plan_rows(B * (int)T); puf_mm(&xg, &m->weights[i], &cg, st); tiles::plan_rows(0);
                PrefixScan sg = scan_group(scan, g * nb, nb); mingru_scan_fwd_launch(sg, row, st);
            }
            x = scan.out;
            continue;
        }
        puf_mm(&x, &m->weights[i], &a->combined_bufs[i], stream);
        if (scan.ckpt || scan.T >= 256 && scan.B * scan.H <= 32768
                || scan.T >= 128 && scan.H <= 32) {
            int tile=getenv("PUF_SCAN_TILE")?atoi(getenv("PUF_SCAN_TILE")):32;
            dim3 grid(scan.B, (scan.H + 31) / 32);
#define NH_SCAN_LAUNCH(T) do { if (!puf_skip_scan()) mingru_scan_forward_row<T><<<grid, dim3(32,T), 0, stream>>>(scan); } while (0)
            static int sty_f = getenv("PUF_SCAN_TY") ? atoi(getenv("PUF_SCAN_TY")) : scan_ty_default(scan.H);
            if (puf_skip_scan()) {} else if (tile == 32 && sty_f == 16) mingru_scan_forward_row<32, 16><<<scan.B * ((scan.H + 31) / 32), dim3(32, 16), 0, stream>>>(scan);
            else if(tile==4) { NH_SCAN_LAUNCH(4); }
            else if(tile==8) { NH_SCAN_LAUNCH(8); }
            else if(tile==16) { NH_SCAN_LAUNCH(16); }
            else { NH_SCAN_LAUNCH(32); }
#undef NH_SCAN_LAUNCH
        } else {
            int block=BLOCK_SIZE;
            assert(!scan.ckpt && "PUF_SCAN_CKPT needs the row scan");
            mingru_scan_forward<<<(scan.B * scan.H + block - 1)/block, block, 0, stream>>>(scan);
        }
        x = scan.out;
    }
    if (G > 1) grp_join(G, stream);
    return x;
}

__global__ void add_kernel(precision_t* __restrict__ dst,
        const precision_t* __restrict__ src, int n) {
    for (int idx = blockIdx.x * blockDim.x + threadIdx.x; idx < n;
            idx += blockDim.x * gridDim.x) {
        dst[idx] = from_float(to_float(dst[idx]) + to_float(src[idx]));
    }
}

Prec mingru_backward(void* w, Prec grad, void* activations, cudaStream_t stream) {
    MinGRUWeights* m = (MinGRUWeights*)w;
    MinGRUActivations* a = (MinGRUActivations*)activations;
    int G = (seq_groups() >= 2 && g_grp_stream && a->scan_bufs[0].B % seq_groups() == 0) ? seq_groups() : 1;
    if (G > 1) grp_fork(G, stream);
    for (int i = m->num_layers - 1; i >= 0; i--) {
        PrefixScan& scan = a->scan_bufs[i];
        if (G > 1) {
            int B = scan.B, nb = B / G; long T = scan.T, H = scan.H; bool row = scan_row_path(scan);
            for (int g = 0; g < G; g++) {
                cudaStream_t st = grp_stream(g, stream);
                PrefixScan sg = scan_group(scan, g * nb, nb);
                mingru_scan_bwd_launch(sg, row, grad.data + (long)g * nb * T * H, a->grad_next_state.data + (long)g * nb * H, st);
            }
            { cudaStream_t dw = g_dw_streams[g_dw_rr++ % DW_STREAMS];
              for (int g = 0; g < G; g++) { cudaEventRecord(g_main_ready, grp_stream(g, stream)); cudaStreamWaitEvent(dw, g_main_ready, 0); }
              puf_mm_tn(&scan.grad_combined, &a->saved_inputs[i], &a->wgrad_scratch[i], dw); }
            bool resid = getenv("PUF_RESIDUAL_GEMM") && atoi(getenv("PUF_RESIDUAL_GEMM"));
            for (int g = 0; g < G; g++) {
                cudaStream_t st = grp_stream(g, stream);
                Prec gc = scan.grad_combined; gc.data = gc.data + (long)g * nb * T * 3 * H; gc.shape[0] = nb;
                if (resid) {
                    Prec gi = scan.grad_input; gi.data = gi.data + (long)g * nb * T * H; gi.shape[0] = nb;
                    tiles::plan_rows(B * (int)T); puf_mm_nn(&gc, &m->weights[i], &gi, st, 1.0f, 1.0f); tiles::plan_rows(0);
                } else {
                    Prec gb = a->grad_input_buf; gb.data = gb.data + (long)g * nb * T * H; gb.shape[0] = nb * (int)T;
                    tiles::plan_rows(B * (int)T); puf_mm_nn(&gc, &m->weights[i], &gb, st); tiles::plan_rows(0);
                    int n = nb * (int)T * (int)H;
                    add_kernel<<<grid_size(n), BLOCK_SIZE, 0, st>>>(gb.data, scan.grad_input.data + (long)g * nb * T * H, n);
                }
            }
            grad = a->grad_input_buf;
            if (resid) grad.data = scan.grad_input.data;
            continue;
        }
        if (scan.ckpt || scan.T >= 256 && scan.B * scan.H <= 32768
                || scan.T >= 128 && scan.H <= 32) {
            int tile=getenv("PUF_SCAN_TILE")?atoi(getenv("PUF_SCAN_TILE")):32;
            dim3 grid(scan.B, (scan.H + 31) / 32);
#define NH_SCAN_LAUNCH(T) do { if (!puf_skip_scan()) mingru_scan_backward_row<T><<<grid, dim3(32,T), 0, stream>>>(scan, grad.data, a->grad_next_state.data); } while (0)
            static int sty_b = getenv("PUF_SCAN_TY") ? atoi(getenv("PUF_SCAN_TY")) : scan_ty_default(scan.H);
            if (puf_skip_scan()) {} else if (tile == 32 && sty_b == 16) mingru_scan_backward_row<32, 16><<<scan.B * ((scan.H + 31) / 32), dim3(32, 16), 0, stream>>>(scan, grad.data, a->grad_next_state.data);
            else if(tile==4) { NH_SCAN_LAUNCH(4); }
            else if(tile==8) { NH_SCAN_LAUNCH(8); }
            else if(tile==16) { NH_SCAN_LAUNCH(16); }
            else { NH_SCAN_LAUNCH(32); }
#undef NH_SCAN_LAUNCH
        } else {
            int block=BLOCK_SIZE;
            assert(!scan.ckpt && "PUF_SCAN_CKPT needs the row scan");
            mingru_scan_backward<<<(scan.B * scan.H + block - 1)/block, block, 0, stream>>>(scan, grad.data, a->grad_next_state.data);
        }
        // dW on side stream (per-layer scratch); dX on main continues the bwd chain.
        puf_mm_tn_async_after(&scan.grad_combined, &a->saved_inputs[i],
            &a->wgrad_scratch[i], stream);
        if (getenv("PUF_RESIDUAL_GEMM") && atoi(getenv("PUF_RESIDUAL_GEMM"))) {
            // The scan has already written this layer's residual gradient.
            puf_mm_nn(&scan.grad_combined, &m->weights[i], &scan.grad_input,
                stream, 1.0f, 1.0f);
            grad = a->grad_input_buf;
            grad.data = scan.grad_input.data;
        } else {
            puf_mm_nn(&scan.grad_combined, &m->weights[i], &a->grad_input_buf, stream);
            int n = numel(scan.grad_input.shape);
            add_kernel<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(
                a->grad_input_buf.data, scan.grad_input.data, n);
            grad = a->grad_input_buf;
        }
    }
    if (G > 1) grp_join(G, stream);
    return grad;
}

struct Arch {
    Encoder encoder;
    Decoder decoder;
    Network network;
};

struct Activations {
    void* encoder;
    void* decoder;
    void* network;
};

struct Weights {
    void* encoder;
    void* decoder;
    void* network;
};

Prec arch_forward(Arch* p, Weights& w, Activations& activations,
        Prec obs, Prec state, cudaStream_t stream) {
    Prec enc_out = p->encoder.forward(
        w.encoder, activations.encoder, obs, stream);
    Prec h = p->network.forward(
        w.network, enc_out, state, activations.network, stream);
    return p->decoder.forward(w.decoder, activations.decoder, h, stream);
}

void arch_backward(Arch* p, Weights& w,
        Activations& activations, Float grad_logits,
        Float grad_logstd, Float grad_value, cudaStream_t stream) {
    int B = grad_logits.shape[0], TT = grad_logits.shape[1];
    Prec grad_h = p->decoder.backward(w.decoder,
        activations.decoder, *puf_squeeze(&grad_logits, 0),
        grad_logstd, *puf_squeeze(&grad_value, 0), stream);
    grad_h = p->network.backward(w.network,
        *puf_unsqueeze(&grad_h, 0, B, TT), activations.network, stream);
    p->encoder.backward(w.encoder, activations.encoder, grad_h, stream);
    puf_dw_join(stream); // sycn dW GEMMs before muon reads weight grads.
}

Activations arch_reg_train(Arch* p, Weights& w,
        Allocator* acts, Allocator* grads, int B_TT) {
    Activations a;
    a.encoder = calloc(1, p->encoder.activation_size);
    a.decoder = calloc(1, p->decoder.activation_size);
    a.network = calloc(1, sizeof(MinGRUActivations));
    p->encoder.reg_train(w.encoder, a.encoder, acts, grads, B_TT);
    p->decoder.reg_train(w.decoder, a.decoder, acts, grads, B_TT);
    p->network.reg_train(w.network, a.network, acts, grads, B_TT);
    return a;
}

Activations arch_reg_rollout(Arch* p, Weights& w,
        Allocator* acts, int B_inf) {
    Activations a;
    a.encoder = calloc(1, p->encoder.activation_size);
    a.decoder = calloc(1, p->decoder.activation_size);
    a.network = calloc(1, sizeof(MinGRUActivations));
    p->encoder.reg_rollout(w.encoder, a.encoder, acts, B_inf);
    p->decoder.reg_rollout(w.decoder, a.decoder, acts, B_inf);
    p->network.reg_rollout(w.network, a.network, acts, B_inf);
    return a;
}

void weights_init(Arch* p, Weights& w,
        uint64_t* seed, cudaStream_t stream) {
    p->encoder.init_weights(w.encoder, seed, stream);
    p->decoder.init_weights(w.decoder, seed, stream);
    p->network.init_weights(w.network, seed, stream);
}

Weights weights_create(Arch* p, Allocator* params) {
    Weights w;
    w.encoder = p->encoder.create_weights(&p->encoder);
    w.decoder = p->decoder.create_weights(&p->decoder);
    w.network = p->network.create_weights(&p->network);
    p->encoder.reg_params(w.encoder, params);
    p->decoder.reg_params(w.decoder, params);
    p->network.reg_params(w.network, params);
    return w;
}

// Custom architectures for specific envs. Not yet
// happy with the API, but we can't narrow it yet
// because fast, general encoder arch is an
// unsolved research problem.
#include "ocean.cu"

// Build an Arch (ops + dims) for this env. Encoder/decoder algorithms are
// fixed at compile time; hidden_size/num_layers/horizon parameterize shape.
// Arch has no heap state so this returns by value; callers store it wherever.
Arch build_arch(int input_size, int hidden_size,
        int num_layers, int decoder_output_size, bool is_continuous, int horizon) {
    Encoder encoder = {
        .forward = encoder_forward,
        .backward = encoder_backward,
        .init_weights = encoder_init_weights,
        .reg_params = encoder_reg_params,
        .reg_train = encoder_reg_train,
        .reg_rollout = encoder_reg_rollout,
        .create_weights = encoder_create_weights,
        .in_dim = input_size, .out_dim = hidden_size,
        .activation_size = sizeof(EncoderActivations),
    };
    create_custom_encoder(&encoder);
    Decoder decoder = {
        .forward = decoder_forward,
        .backward = decoder_backward,
        .init_weights = decoder_init_weights,
        .reg_params = decoder_reg_params,
        .reg_train = decoder_reg_train,
        .reg_rollout = decoder_reg_rollout,
        .create_weights = decoder_create_weights,
        .hidden_dim = hidden_size,
        .output_dim = decoder_output_size,
        .continuous = is_continuous,
        .activation_size = sizeof(DecoderActivations),
    };
    create_custom_decoder(&decoder);
    Network network = {
        .forward = mingru_forward,
        .forward_train = mingru_forward_train,
        .backward = mingru_backward,
        .init_weights = mingru_init_weights,
        .reg_params = mingru_reg_params,
        .reg_train = mingru_reg_train,
        .reg_rollout = mingru_reg_rollout,
        .create_weights = mingru_create_weights,
        .hidden = hidden_size,
        .num_layers = num_layers,
        .horizon = horizon,
    };
    return Arch{
        .encoder = encoder, .decoder = decoder, .network = network,
    };
}

__global__ void muon_sum_sq_partials(float* __restrict__ partials,
        const precision_t* __restrict__ src, int n) {
    __shared__ float sdata[256];
    int tid = threadIdx.x;
    float sum = 0.0f;
    for (int i = blockIdx.x * blockDim.x + tid; i < n; i += blockDim.x * gridDim.x) {
        float v = to_float(src[i]);
        sum += v * v;
    }
    sdata[tid] = sum;
    block_reduce_sum(sdata, &partials[blockIdx.x], tid, blockDim.x, 1);
}

__global__ void muon_sum_sq_reduce(float* __restrict__ out,
        const float* __restrict__ partials, int num_blocks) {
    __shared__ float sdata[256];
    int tid = threadIdx.x;
    sdata[tid] = (tid < num_blocks) ? partials[tid] : 0.0f;
    block_reduce_sum(sdata, out, tid, blockDim.x, 1);
}

// Global grad clip by L2, then Nesterov into f32 momentum buffer.
__global__ void muon_clip_nesterov(float* __restrict__ mb,
        precision_t* __restrict__ gc, const float* __restrict__ sum_sq_ptr,
        float max_norm, float eps, float mu, int n) {
    float clip_coef = fminf(max_norm / (sqrtf(*sum_sq_ptr) + eps), 1.0f);
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        float g = to_float(gc[idx]) * clip_coef;
        float m = mu * mb[idx] + g;
        mb[idx] = m;
        gc[idx] = from_float(g + mu * m);
    }
}

// x *= 1 / max(sqrt(sum_sq), eps)  — NS input normalize
__global__ void muon_l2_normalize(precision_t* __restrict__ dst,
        const float* __restrict__ sum_sq_ptr, float eps, int n) {
    float inv_norm = 1.0f / fmaxf(sqrtf(*sum_sq_ptr), eps);
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        dst[idx] = from_float(to_float(dst[idx]) * inv_norm);
    }
}

// dst = scale * src  (write NS result + aspect scale into flat grad buffer)
__global__ void muon_store_update(precision_t* __restrict__ dst,
        const precision_t* __restrict__ src, float scale, int n) { /* 8 elements per thread, 16 B accesses; tail scalar */
    long i0 = ((long)blockIdx.x * blockDim.x + threadIdx.x) * 8;
    if (i0 + 8 <= n) {
        union { uint4 v; precision_t h[8]; } u; u.v = *(const uint4*)(src + i0);
        #pragma unroll
        for (int k = 0; k < 8; k++) u.h[k] = from_float(scale * to_float(u.h[k]));
        *(uint4*)(dst + i0) = u.v;
    } else for (long i = i0; i < n; i++) dst[i] = from_float(scale * to_float(src[i]));
}

// wb = wb * (1 - lr*wd) - lr * update  (update already scaled; one call for all params)


__global__ void muon_weight_update(float* __restrict__ wb,
        const precision_t* __restrict__ update,
        const float* __restrict__ lr_ptr, float wd, int n) {
    float lr = *lr_ptr;
    float wd_scale = 1.0f - lr * wd;
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        wb[idx] = wb[idx] * wd_scale - lr * to_float(update[idx]);
    }
}
/* muon_weight_update and the bf16 cast of the master weights in one pass (same per-element arithmetic) */
__global__ void muon_weight_update_cast(float* __restrict__ wb, precision_t* __restrict__ param,
        const precision_t* __restrict__ update,
        const float* __restrict__ lr_ptr, float wd, int n) {
    float lr = *lr_ptr;
    float wd_scale = 1.0f - lr * wd;
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        float w = wb[idx] * wd_scale - lr * to_float(update[idx]);
        wb[idx] = w;
        param[idx] = from_float(w);
    }
}

#ifdef PUF_MUON_BATCH_NORM
struct MuonNormDesc { long offset; int n, blocks; };
__global__ void muon_norm_batch_partials(float* partials, const precision_t* src, const MuonNormDesc* desc
    ) {
    int param=blockIdx.y,block=blockIdx.x;
    MuonNormDesc d=desc[param];
    if (block >= d.blocks) return;
    __shared__ float sdata[256];
    int tid=threadIdx.x;float sum=0.0f;
    for(int i=block*256+tid;i<d.n;i+=256*d.blocks) { float v=to_float(src[d.offset+i]);sum+=v*v; }
    sdata[tid]=sum;
    block_reduce_sum(sdata,&partials[param*256+block],tid,256,1);
}
__global__ void muon_norm_batch_reduce(float* out,const float* partials,const MuonNormDesc* desc) {
    __shared__ float sdata[256];int tid=threadIdx.x;
    sdata[tid]=tid<desc[blockIdx.x].blocks?partials[blockIdx.x*256+tid]:0.0f;
    block_reduce_sum(sdata,&out[blockIdx.x],tid,256,1);
}
__global__ void muon_norm_batch_apply(precision_t* dst,const float* norms,const MuonNormDesc* desc
    ) {
    int param=blockIdx.y,block=blockIdx.x;
    MuonNormDesc d=desc[param];if(block>=d.blocks)return;
    float inv_norm=1.0f/fmaxf(sqrtf(norms[param]),1e-7f);
    for(int i=block*256+threadIdx.x;i<d.n;i+=256*d.blocks)
        dst[d.offset+i]=from_float(to_float(dst[d.offset+i])*inv_norm);
}

#endif



/* Vectorised Muon prologue: 8 bf16 (and 4+4 fp32) per thread with the scalar kernels' per-element arithmetic (exact), and the
   256-partial reductions folded into the consumers (same block_reduce_sum over the same partials -> same value). PUF_MUON_PRO=1 also
   vectorises the two sum-of-squares passes (reduction order changes at rounding level). */
union MuonVec8 { uint4 v; precision_t h[8]; };
__global__ void muon_clip_nesterov8(float* __restrict__ mb, precision_t* __restrict__ gc, const float* __restrict__ partials, int nparts,
        float* __restrict__ sum_sq_out, float max_norm, float eps, float mu, int n) {
    __shared__ float sdata[256]; __shared__ float ssum;
    int tid = threadIdx.x;
    sdata[tid] = tid < nparts ? partials[tid] : 0.0f;
    block_reduce_sum(sdata, &ssum, tid, 256, 1);
    __syncthreads();
    if (blockIdx.x == 0 && tid == 0) *sum_sq_out = ssum;
    float clip_coef = fminf(max_norm / (sqrtf(ssum) + eps), 1.0f);
    long i0 = ((long)blockIdx.x * 256 + tid) * 8;
    if (i0 + 8 <= n) {
        MuonVec8 u; u.v = *(const uint4*)(gc + i0);
        float4 m0 = *(const float4*)(mb + i0), m1 = *(const float4*)(mb + i0 + 4);
        float mv[8] = {m0.x, m0.y, m0.z, m0.w, m1.x, m1.y, m1.z, m1.w};
        #pragma unroll
        for (int k = 0; k < 8; k++) { float g = to_float(u.h[k]) * clip_coef; float m = mu * mv[k] + g; mv[k] = m; u.h[k] = from_float(g + mu * m); }
        *(uint4*)(gc + i0) = u.v;
        *(float4*)(mb + i0) = make_float4(mv[0], mv[1], mv[2], mv[3]); *(float4*)(mb + i0 + 4) = make_float4(mv[4], mv[5], mv[6], mv[7]);
    } else for (long i = i0; i < n; i++) { float g = to_float(gc[i]) * clip_coef; float m = mu * mb[i] + g; mb[i] = m; gc[i] = from_float(g + mu * m); }
}
__global__ void muon_sum_sq_partials8(float* __restrict__ partials, const precision_t* __restrict__ src, int n) {
    __shared__ float sdata[256];
    int tid = threadIdx.x; float sum = 0.0f; long n8 = n & ~7L;
    for (long i = ((long)blockIdx.x * 256 + tid) * 8; i < n8; i += (long)256 * gridDim.x * 8) {
        MuonVec8 u; u.v = *(const uint4*)(src + i);
        #pragma unroll
        for (int k = 0; k < 8; k++) { float v = to_float(u.h[k]); sum += v * v; }
    }
    if (blockIdx.x == 0) for (long i = n8 + tid; i < n; i += 256) { float v = to_float(src[i]); sum += v * v; }
    sdata[tid] = sum;
    block_reduce_sum(sdata, &partials[blockIdx.x], tid, 256, 1);
}
/* PUF_MUON_FUSE_UPDATE (default 1): the scaled Newton-Schulz result goes straight into the master weights and the bf16 copy on the
   matrix's own lane (same per-element arithmetic as muon_store_update + muon_weight_update_cast, so exact); only 1D params keep a
   separate update pass. */
struct MuonRange { long offset; int n, blocks; };
__global__ void muon_store_update_w(float* __restrict__ wb, precision_t* __restrict__ param, const precision_t* __restrict__ src, float scale,
        const float* __restrict__ lr_ptr, float wd, int n, int vec) {
    float lr = *lr_ptr; float wd_scale = 1.0f - lr * wd;
    long i0 = ((long)blockIdx.x * blockDim.x + threadIdx.x) * 8;
    if (vec && i0 + 8 <= n) {
        MuonVec8 u; u.v = *(const uint4*)(src + i0);
        float4 a = *(const float4*)(wb + i0), b = *(const float4*)(wb + i0 + 4);
        float wv[8] = {a.x, a.y, a.z, a.w, b.x, b.y, b.z, b.w};
        MuonVec8 o;
        #pragma unroll
        for (int k = 0; k < 8; k++) { precision_t up = from_float(scale * to_float(u.h[k])); float w = wv[k] * wd_scale - lr * to_float(up); wv[k] = w; o.h[k] = from_float(w); }
        *(float4*)(wb + i0) = make_float4(wv[0], wv[1], wv[2], wv[3]); *(float4*)(wb + i0 + 4) = make_float4(wv[4], wv[5], wv[6], wv[7]);
        if (param) *(uint4*)(param + i0) = o.v;
    } else for (long i = i0; i < n && i < i0 + 8; i++) {
        precision_t up = from_float(scale * to_float(src[i])); float w = wb[i] * wd_scale - lr * to_float(up);
        wb[i] = w; if (param) param[i] = from_float(w);
    }
}
__global__ void muon_clip_nesterov_ranges(float* __restrict__ mb, precision_t* __restrict__ gc, const float* __restrict__ partials, int nparts,
        float* __restrict__ sum_sq_out, float max_norm, float eps, float mu, const MuonRange* __restrict__ desc) {
    __shared__ float sdata[256]; __shared__ float ssum;
    int tid = threadIdx.x;
    MuonRange d = desc[blockIdx.y];
    if ((int)blockIdx.x >= d.blocks) return;
    sdata[tid] = tid < nparts ? partials[tid] : 0.0f;
    block_reduce_sum(sdata, &ssum, tid, 256, 1);
    __syncthreads();
    if (sum_sq_out && blockIdx.x == 0 && blockIdx.y == 0 && tid == 0) *sum_sq_out = ssum;
    float clip_coef = fminf(max_norm / (sqrtf(ssum) + eps), 1.0f);
    float* m = mb + d.offset; precision_t* g = gc + d.offset; int n = d.n;
    int vec = ((d.offset & 7) == 0) && ((((uintptr_t)m) & 15) == 0) && ((((uintptr_t)g) & 15) == 0);
    long i0 = ((long)blockIdx.x * 256 + tid) * 8;
    if (vec && i0 + 8 <= n) {
        MuonVec8 u; u.v = *(const uint4*)(g + i0);
        float4 m0 = *(const float4*)(m + i0), m1 = *(const float4*)(m + i0 + 4);
        float mv[8] = {m0.x, m0.y, m0.z, m0.w, m1.x, m1.y, m1.z, m1.w};
        #pragma unroll
        for (int k = 0; k < 8; k++) { float gg = to_float(u.h[k]) * clip_coef; float mm = mu * mv[k] + gg; mv[k] = mm; u.h[k] = from_float(gg + mu * mm); }
        *(uint4*)(g + i0) = u.v;
        *(float4*)(m + i0) = make_float4(mv[0], mv[1], mv[2], mv[3]); *(float4*)(m + i0 + 4) = make_float4(mv[4], mv[5], mv[6], mv[7]);
    } else for (long i = i0; i < n && i < i0 + 8; i++) { float gg = to_float(g[i]) * clip_coef; float mm = mu * m[i] + gg; m[i] = mm; g[i] = from_float(gg + mu * mm); }
}
__global__ void muon_weight_update_ranges(float* __restrict__ wb, precision_t* __restrict__ param, const precision_t* __restrict__ update,
        const float* __restrict__ lr_ptr, float wd, const MuonRange* __restrict__ desc) {
    MuonRange d = desc[blockIdx.y]; if ((int)blockIdx.x >= d.blocks) return;
    float lr = *lr_ptr; float wd_scale = 1.0f - lr * wd;
    for (int i = blockIdx.x * blockDim.x + threadIdx.x; i < d.n; i += blockDim.x * d.blocks) {
        long j = d.offset + i;
        float w = wb[j] * wd_scale - lr * to_float(update[j]);
        wb[j] = w; if (param) param[j] = from_float(w);
    }
}
#ifdef PUF_MUON_BATCH_NORM
__global__ void muon_norm_batch_partials8(float* partials, const precision_t* src, const MuonNormDesc* desc) {
    int param = blockIdx.y, block = blockIdx.x; MuonNormDesc d = desc[param];
    if (block >= d.blocks) return;
    __shared__ float sdata[256];
    int tid = threadIdx.x; float sum = 0.0f; int n8 = d.n & ~7; const precision_t* p = src + d.offset;
    for (int i = (block * 256 + tid) * 8; i < n8; i += 256 * d.blocks * 8) {
        MuonVec8 u; u.v = *(const uint4*)(p + i);
        #pragma unroll
        for (int k = 0; k < 8; k++) { float v = to_float(u.h[k]); sum += v * v; }
    }
    if (block == 0) for (int i = n8 + tid; i < d.n; i += 256) { float v = to_float(p[i]); sum += v * v; }
    sdata[tid] = sum;
    block_reduce_sum(sdata, &partials[param * 256 + block], tid, 256, 1);
}
__global__ void muon_norm_batch_apply8(precision_t* dst, const float* partials, float* norms, const MuonNormDesc* desc) {
    int param = blockIdx.y, block = blockIdx.x; MuonNormDesc d = desc[param];
    __shared__ float sdata[256]; __shared__ float snorm;
    int tid = threadIdx.x;
    sdata[tid] = tid < d.blocks ? partials[param * 256 + tid] : 0.0f;
    block_reduce_sum(sdata, &snorm, tid, 256, 1);
    __syncthreads();
    if (block >= d.blocks) return;
    if (block == 0 && tid == 0) norms[param] = snorm;
    float inv_norm = 1.0f / fmaxf(sqrtf(snorm), 1e-7f);
    precision_t* p = dst + d.offset; int n8 = d.n & ~7;
    for (int i = (block * 256 + tid) * 8; i < n8; i += 256 * d.blocks * 8) {
        MuonVec8 u; u.v = *(const uint4*)(p + i);
        #pragma unroll
        for (int k = 0; k < 8; k++) u.h[k] = from_float(to_float(u.h[k]) * inv_norm);
        *(uint4*)(p + i) = u.v;
    }
    for (int i = n8 + block * 256 + tid; i < d.n; i += 256 * d.blocks) p[i] = from_float(to_float(p[i]) * inv_norm);
}
#endif

#ifdef PUF_MUON_OUTPLACE
#include <cublasLt.h>
#include <vector>
struct OutplacePlan { int M,N,K; cublasLtMatmulDesc_t desc; cublasLtMatrixLayout_t a,b,c; cublasLtMatmulAlgo_t algo; };
thread_local cublasLtHandle_t outplace_handle=nullptr;
thread_local std::vector<OutplacePlan> outplace_plans;
/* the 512x512x512 out-of-place plan on cuBLASLt algo 6, tile 18, 15 stages, no split-K or workspace */
static bool lt_pinned_algo(cublasLtHandle_t h, cublasLtMatmulDesc_t d, cublasLtMatrixLayout_t a, cublasLtMatrixLayout_t b,
        cublasLtMatrixLayout_t c, cublasLtMatmulAlgo_t* algo) {
    if (cublasLtMatmulAlgoInit(h, CUBLAS_COMPUTE_32F, CUDA_R_32F, CUDA_R_16BF, CUDA_R_16BF, CUDA_R_16BF, CUDA_R_16BF, 6, algo) != CUBLAS_STATUS_SUCCESS) return false;
    uint32_t tl = 18, sg = 15; int32_t sk = 1; uint32_t rd = 0;
    cublasLtMatmulAlgoConfigSetAttribute(algo, CUBLASLT_ALGO_CONFIG_TILE_ID, &tl, sizeof tl); cublasLtMatmulAlgoConfigSetAttribute(algo, CUBLASLT_ALGO_CONFIG_STAGES_ID, &sg, sizeof sg);
    cublasLtMatmulAlgoConfigSetAttribute(algo, CUBLASLT_ALGO_CONFIG_SPLITK_NUM, &sk, sizeof sk); cublasLtMatmulAlgoConfigSetAttribute(algo, CUBLASLT_ALGO_CONFIG_REDUCTION_SCHEME, &rd, sizeof rd);
    cublasLtMatmulHeuristicResult_t chk; if (cublasLtMatmulAlgoCheck(h, d, a, b, c, c, algo, &chk) != CUBLAS_STATUS_SUCCESS || chk.workspaceSize > 0) { fprintf(stderr, "PUF_LT_ALGO 512,512,512: config rejected\n"); return false; }
    fprintf(stderr, "PUF_LT_ALGO 512,512,512: id6 tile18 stages15 splitk1 red0 ws0\n"); return true;
}
static OutplacePlan& outplace_plan(int M,int N,int K) {
    for(auto& p:outplace_plans)if(p.M==M&&p.N==N&&p.K==K)return p;
    if(!outplace_handle)assert(cublasLtCreate(&outplace_handle)==CUBLAS_STATUS_SUCCESS);
    OutplacePlan p={};p.M=M;p.N=N;p.K=K;
    assert(cublasLtMatmulDescCreate(&p.desc,CUBLAS_COMPUTE_32F,CUDA_R_32F)==CUBLAS_STATUS_SUCCESS);
    assert(cublasLtMatrixLayoutCreate(&p.a,CUDA_R_16BF,N,K,N)==CUBLAS_STATUS_SUCCESS);
    assert(cublasLtMatrixLayoutCreate(&p.b,CUDA_R_16BF,K,M,K)==CUBLAS_STATUS_SUCCESS);
    assert(cublasLtMatrixLayoutCreate(&p.c,CUDA_R_16BF,N,M,N)==CUBLAS_STATUS_SUCCESS);
    cublasLtMatmulPreference_t pref;cublasLtMatmulPreferenceCreate(&pref);
    size_t workspace=0;uint32_t reductions=CUBLASLT_REDUCTION_SCHEME_NONE;
    cublasLtMatmulPreferenceSetAttribute(pref,CUBLASLT_MATMUL_PREF_MAX_WORKSPACE_BYTES,&workspace,sizeof(workspace));
    cublasLtMatmulPreferenceSetAttribute(pref,CUBLASLT_MATMUL_PREF_REDUCTION_SCHEME_MASK,&reductions,sizeof(reductions));
    cublasLtMatmulHeuristicResult_t results[4]; int count = 0;
    assert(cublasLtMatmulAlgoGetHeuristic(outplace_handle,p.desc,p.a,p.b,p.c,p.c,pref,4,results,&count)==CUBLAS_STATUS_SUCCESS && count>0);
    int rank = count > 1 ? 1 : 0; /* the heuristic's second choice */
    assert(results[rank].state == CUBLAS_STATUS_SUCCESS);
    p.algo = results[rank].algo;
    if (M == 512 && N == 512 && K == 512) { cublasLtMatmulAlgo_t pinned; if (lt_pinned_algo(outplace_handle, p.desc, p.a, p.b, p.c, &pinned)) p.algo = pinned; }
    cublasLtMatmulPreferenceDestroy(pref);outplace_plans.push_back(p);return outplace_plans.back();
}
static void outplace_mm(Prec* A,Prec* B,Prec* C,Prec* D,cudaStream_t stream,float alpha,float beta) {
    int M=A->shape[0],K=A->shape[1],N=B->shape[1];
    tiles::Op top = {0, 0, M, N, K, A->data, K, B->data, N, C->data, N, D->data, N, alpha, beta, NULL, false, 0};
    if (tiles::gemm(top, stream)) return;
    auto& p=outplace_plan(M,N,K);
    void* workspace=nullptr;
    for(int i=0;i<g_num_cublas_streams;i++)if(g_cublas_streams[i].stream==stream){workspace=g_cublas_streams[i].workspace;break;}
    assert(workspace);
    assert(cublasLtMatmul(outplace_handle,p.desc,&alpha,B->data,p.a,A->data,p.b,&beta,C->data,p.c,D->data,p.c,&p.algo,workspace,4UL<<20,stream)==CUBLAS_STATUS_SUCCESS);
}
#endif

constexpr double ns_coeffs[5][3] = {
    {4.0848, -6.8946, 2.9270},
    {3.9505, -6.3029, 2.6377},
    {3.7418, -5.5913, 2.3037},
    {2.8769, -3.1427, 1.2046},
    {2.8366, -3.0525, 1.2012},
};
#ifdef PUF_MUON_OUTPLACE
__global__ void muon_diag_add(precision_t* __restrict__ q, const precision_t* __restrict__ b, float a, int M) {
    long n = (long)M * M;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x)
        q[i] = from_float(to_float(b[i]) + (i / M == i % M ? a : 0.0f));
}
static void sym_mm(Prec* A, Prec* B, Prec* C, Prec* D, cudaStream_t s, float alpha, float beta) {
    int M = A->shape[0], K = A->shape[1], N = B->shape[1];
    tiles::Op op = {0, 0, M, N, K, A->data, K, B->data, N, C->data, N, D->data, N, alpha, beta, NULL, false, 0, 1};
    if (!tiles::gemm(op, s)) outplace_mm(A, B, C, D, s, alpha, beta);
}
/* Newton-Schulz in the M x M Gram space: X_k = X_0 Q_k (tall) or Q_k X_0, A_k = Q_k A_0 Q_k. Every factor is a polynomial in A_0,
   so every product is a symmetric triangle. bf16 rounding in A grows ~16x per step, so X and its Gram are rebuilt at the restart
   steps (2 and 4 match X-space accuracy on real gradients; a single restart at 3 diverged). Returns X_5's buffer. */
static bool gram_restart(int rs, int k) { for (; rs > 0; rs /= 10) if (rs % 10 == k) return true; return false; } /* rs digits = restart steps */
static precision_t* muon_gram_ns(Prec& x, Prec& x_buf, Prec& gram, Prec& gram_buf, Prec& gt, Prec& gq, bool tall, int rs, cudaStream_t s) {
    Prec X0 = x, Xr = x_buf; Prec *A = &gram, *B = &gram_buf, *T = &gt, *Q = &gq; bool qid = true; int M = (int)gram.shape[0];
    if (tall) puf_mm_tn(&X0, &X0, A, s); else puf_mm(&X0, &X0, A, s);
    for (int k = 0; k < 5; k++) {
        float a = (float)ns_coeffs[k][0], b = (float)ns_coeffs[k][1], c = (float)ns_coeffs[k][2];
        if (gram_restart(rs, k)) {
            if (tall) outplace_mm(&X0, Q, &X0, &Xr, s, 1.0f, 0.0f); else outplace_mm(Q, &X0, &X0, &Xr, s, 1.0f, 0.0f);
            if (tall) puf_mm_tn(&Xr, &Xr, A, s); else puf_mm(&Xr, &Xr, A, s);
            std::swap(X0, Xr); qid = true;
        }
        outplace_mm(A, A, A, B, s, c, b);
        if (k < 4 && !gram_restart(rs, k + 1)) { sym_mm(B, A, A, T, s, 1.0f, a); sym_mm(T, B, T, A, s, 1.0f, a); }
        if (qid) { muon_diag_add<<<(int)min(((long)M * M + 255) / 256, 1024L), 256, 0, s>>>(Q->data, B->data, a, M); qid = false; }
        else { sym_mm(B, Q, Q, T, s, 1.0f, a); std::swap(Q, T); }
    }
    if (tall) outplace_mm(&X0, Q, &X0, &Xr, s, 1.0f, 0.0f); else outplace_mm(Q, &X0, &X0, &Xr, s, 1.0f, 0.0f);
    return Xr.data;
}
#endif

// Muon optimizer. Our benchmarks show this is a major
// upgrade over Adam (weight decay not needed in RL).
#include <algorithm>
#include <vector>

#include <mma.h>
#include <type_traits>
__device__ __constant__ float muon_fused_coeffs[5][3] = {
    {4.0848f,-6.8946f,2.9270f}, {3.9505f,-6.3029f,2.6377f},
    {3.7418f,-5.5913f,2.3037f}, {2.8769f,-3.1427f,1.2046f},
    {2.8366f,-3.0525f,1.2012f}
};
/* PUF_MUON_GROUPED: Newton-Schulz for every matrix at once. Each matrix is held wide (M = min(R, C) rows, padded to 16) in
   ping-pong buffers; one launch per stage (gram, polynomial, update) covers all matrices, 32x32 output tiles, one warp per
   16x16 fragment over the full K (no split-K, no atomics: deterministic). Same coefficients and bf16 rounding points as the
   per-matrix cuBLAS path; only the fp32 summation order differs. */
struct MuonGDesc { long goff, xo, go; int R, C, PM, PN; };
/* grouped buffers (xa/xb/gg/qq, private to this path) hold each padded matrix as contiguous 16x16 row-major tiles, so every wmma fragment
   is 4 full 128-B lines instead of 16 scattered sectors; ld = 16 for all fragment loads */
__device__ __forceinline__ long mg_tiled(int r, int c, int ldt) { return ((long)(r >> 4) * (ldt >> 4) + (c >> 4)) * 256 + (r & 15) * 16 + (c & 15); }
__global__ void muon_g_load(const __nv_bfloat16* __restrict__ grads, __nv_bfloat16* __restrict__ xa, const MuonGDesc* __restrict__ desc) {
    MuonGDesc d = desc[blockIdx.y]; int M = min(d.R, d.C), N = max(d.R, d.C); long n = (long)d.PM * d.PN;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        int r = (int)(i / d.PN), c = (int)(i % d.PN);
        __nv_bfloat16 v = __float2bfloat16(0.0f);
        if (r < M && c < N) v = grads[d.goff + (d.R > d.C ? (long)c * d.C + r : (long)r * d.C + c)];
        xa[d.xo + mg_tiled(r, c, d.PN)] = v;
    }
}
#define MUON_G_KCH 256
template<int OP>
__global__ void muon_g_gemm(const MuonGDesc* __restrict__ desc, const int4* __restrict__ tiles,
        __nv_bfloat16* xa, __nv_bfloat16* xb, __nv_bfloat16* gg, __nv_bfloat16* qq, int step, float* part, const int* poff, int tri) {
    using namespace nvcuda;
    __shared__ float scratch[4][256];
    int4 t = tiles[blockIdx.x]; MuonGDesc d = desc[t.x];
    int warp = threadIdx.x >> 5, lane = threadIdx.x & 31, PM = d.PM, PN = d.PN;
    int row = t.y + (warp >> 1) * 16, col = t.z + (warp & 1) * 16;
    if (row >= PM || col >= (OP == 2 ? PN : PM)) return;
    const __nv_bfloat16* src = ((step & 1) ? xb : xa) + d.xo;
    __nv_bfloat16* dst = ((step & 1) ? xa : xb) + d.xo;
    __nv_bfloat16* G = gg + d.go; __nv_bfloat16* Q = qq + d.go;
    wmma::fragment<wmma::accumulator,16,16,16,float> acc; wmma::fill_fragment(acc, 0.0f);
    if (OP == 0) { /* t.w = K chunk; the 32x32 fp32 partial goes to part + poff[blockIdx.x] */
        int k0 = t.w * MUON_G_KCH, k1 = min(PN, k0 + MUON_G_KCH);
        for (int k = k0; k < k1; k += 16) {
            wmma::fragment<wmma::matrix_a,16,16,16,__nv_bfloat16,wmma::row_major> a;
            wmma::fragment<wmma::matrix_b,16,16,16,__nv_bfloat16,wmma::col_major> b;
            wmma::load_matrix_sync(a, src + mg_tiled(row, k, PN), 16); wmma::load_matrix_sync(b, src + mg_tiled(col, k, PN), 16);
            wmma::mma_sync(acc, a, b, acc);
        }
    } else {
        const __nv_bfloat16* A = OP == 1 ? G : Q;
        for (int k = 0; k < PM; k += 16) {
            wmma::fragment<wmma::matrix_a,16,16,16,__nv_bfloat16,wmma::row_major> a;
            wmma::fragment<wmma::matrix_b,16,16,16,__nv_bfloat16,wmma::row_major> b;
            wmma::load_matrix_sync(a, A + mg_tiled(row, k, PM), 16);
            if (OP == 1) wmma::load_matrix_sync(b, G + mg_tiled(k, col, PM), 16); else wmma::load_matrix_sync(b, src + mg_tiled(k, col, PN), 16);
            wmma::mma_sync(acc, a, b, acc);
        }
    }
    if (OP == 0) { wmma::store_matrix_sync(part + poff[blockIdx.x] + (warp >> 1) * 16 * 32 + (warp & 1) * 16, acc, 32, wmma::mem_row_major); return; }
    float* out = scratch[warp]; wmma::store_matrix_sync(out, acc, 16, wmma::mem_row_major); __syncwarp();
    for (int j = lane; j < 256; j += 32) {
        int r = row + j / 16, c = col + j % 16; float v = out[j];
        if (OP == 1) { __nv_bfloat16 q = __float2bfloat16(muon_fused_coeffs[step][2] * v + muon_fused_coeffs[step][1] * __bfloat162float(G[mg_tiled(r, c, PM)]));
            Q[mg_tiled(r, c, PM)] = q; if (tri && t.z != t.y) Q[mg_tiled(c, r, PM)] = q; }
        else dst[mg_tiled(r, c, PN)] = __float2bfloat16(v + muon_fused_coeffs[step][0] * __bfloat162float(src[mg_tiled(r, c, PN)]));
    }
}
__global__ void muon_g_reduce(const MuonGDesc* __restrict__ desc, const int4* __restrict__ tiles, const int* __restrict__ roff,
        const float* __restrict__ part, __nv_bfloat16* gg, int tri) { /* t.w = chunks; partials summed in chunk order; tri: mirror off-diagonal tiles */
    int4 t = tiles[blockIdx.x]; MuonGDesc d = desc[t.x]; const float* p = part + roff[blockIdx.x];
    for (int j = threadIdx.x; j < 1024; j += blockDim.x) {
        int r = t.y + j / 32, c = t.z + j % 32;
        if (r >= d.PM || c >= d.PM) continue;
        float s = 0.0f; for (int ch = 0; ch < t.w; ch++) s += p[ch * 1024 + j];
        __nv_bfloat16 g = __float2bfloat16(s); gg[d.go + mg_tiled(r, c, d.PM)] = g; if (tri && t.z != t.y) gg[d.go + mg_tiled(c, r, d.PM)] = g;
    }
}
__global__ void muon_g_store(__nv_bfloat16* __restrict__ out, const __nv_bfloat16* __restrict__ y, const MuonGDesc* __restrict__ desc) {
    MuonGDesc d = desc[blockIdx.y]; long n = (long)d.R * d.C; float scale = sqrtf(fmaxf(1.0f, (float)d.R / (float)d.C));
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        int r = (int)(i / d.C), c = (int)(i % d.C);
        out[d.goff + i] = __float2bfloat16(scale * __bfloat162float(y[d.xo + (d.R > d.C ? mg_tiled(c, r, d.PN) : mg_tiled(r, c, d.PN))]));
    }
}
__global__ void muon_g_store_w(float* __restrict__ wb, precision_t* __restrict__ param, const __nv_bfloat16* __restrict__ y, const MuonGDesc* __restrict__ desc,
        const float* __restrict__ lr_ptr, float wd) {
    MuonGDesc d = desc[blockIdx.y]; long n = (long)d.R * d.C; float scale = sqrtf(fmaxf(1.0f, (float)d.R / (float)d.C));
    float lr = *lr_ptr; float wd_scale = 1.0f - lr * wd;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        int r = (int)(i / d.C), c = (int)(i % d.C);
        precision_t up = __float2bfloat16(scale * __bfloat162float(y[d.xo + (d.R > d.C ? mg_tiled(c, r, d.PN) : mg_tiled(r, c, d.PN))]));
        long j = d.goff + i; float w = wb[j] * wd_scale - lr * to_float(up);
        wb[j] = w; if (param) param[j] = from_float(w);
    }
}
__global__ void muon_g_compare(const __nv_bfloat16* __restrict__ ref, const __nv_bfloat16* __restrict__ got, const MuonGDesc* __restrict__ desc,
        unsigned int* stats, int count) {
    MuonGDesc d = desc[blockIdx.y]; long n = (long)d.R * d.C; float md = 0.0f, mr = 0.0f;
    for (long i = (long)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (long)gridDim.x * blockDim.x) {
        float r = __bfloat162float(ref[d.goff + i]), g = __bfloat162float(got[d.goff + i]);
        md = fmaxf(md, fabsf(r - g)); mr = fmaxf(mr, fabsf(r));
    }
    atomicMax(&stats[blockIdx.y], __float_as_uint(md)); atomicMax(&stats[count + blockIdx.y], __float_as_uint(mr));
}
struct Muon {
    int g_mode = 0, g_count = 0, g_ntiles[4] = {0, 0, 0, 0}; /* PUF_MUON_GROUPED: 1 = grouped NS, 2 = shadow check against the per-matrix path */
    int g_tri = 0; /* PUF_MUON_G_TRI: gram and poly tiles on the upper triangle only, mirrored on store (exact: same products, same order) */
    MuonGDesc* g_desc = NULL; int4* g_tiles[4] = {NULL, NULL, NULL, NULL}; int *g_poff = NULL, *g_roff = NULL; float* g_part = NULL;
    __nv_bfloat16 *g_xa = NULL, *g_xb = NULL, *g_g = NULL, *g_q = NULL, *g_shadow = NULL, *g_in = NULL; unsigned int* g_stats = NULL; long g_total = 0;
    std::vector<unsigned char> g_selected; std::vector<int> g_R, g_C;
    bool profile_matrices;
    precision_t* cast_param = NULL; /* bf16 copy of the master weights written by the fused update when set */
    int fuse_update = 0; MuonRange* rest_desc = NULL; int rest_count = 0, rest_blocks = 0; /* PUF_MUON_FUSE_UPDATE: 1D params updated by range */
    int lane_pro = 0; bool lp_built = false; /* PUF_MUON_LANE_PRO: clip/nesterov + per-matrix norm of each lane's matrices run on that lane */
    MuonRange* lp_clip[8] = {}; int lp_clip_n[8] = {}, lp_clip_blocks[8] = {};
    void* lp_norm[8] = {}; int lp_norm_n[8] = {}; float* lp_part[8] = {}; float* lp_norms[8] = {};
    std::vector<int> order, assigned_lane;
    std::vector<long> offsets;
    std::vector<cudaEvent_t> matrix_start, matrix_end;
#ifdef PUF_MUON_PARALLEL
    int lanes;
    cudaStream_t lane_stream[8];
    cudaEvent_t lane_start, lane_end[8], lp_done[8];
    Prec lane_gram[8], lane_gram_buf[8], lane_x[8], lane_gt[8], lane_gq[8];
#endif
#ifdef PUF_MUON_BATCH_NORM
    MuonNormDesc* norm_desc;
    float *batch_partials,*batch_norms;
    int norm_count;
#endif
    double momentum;
    // Scalars / scratch: raw device ptrs. Tensors: allocator.
    float* lr;
    float* grad_norm;
    float* ns_norm;
    float* norm_partials;  // 256
    Float mb;              // flat momentum buffer (param-sized)
    Prec gram, gram_buf, x_buf, gt, gq;
    int gram_rs = 0; /* PUF_MUON_GRAM: Gram-space Newton-Schulz restarted from X at the listed steps (default 24), 0 = X-space */
    Allocator* param_alloc;
};

void muon_grouped_report(Muon* m, long epoch, const precision_t* grads) {
    if (m->g_mode != 2) return;
    assert(cudaDeviceSynchronize() == cudaSuccess);
    if (getenv("PUF_MUON_GDUMP") && atol(getenv("PUF_MUON_GDUMP")) == epoch) { /* last optimizer step of this epoch: normalized input, reference and grouped outputs */
        const char* dir = getenv("PUF_MUON_GDUMP_DIR"); std::vector<__nv_bfloat16> h(m->g_total); char path[1024];
        const void* src[3] = {m->g_in, grads, m->g_shadow}; const char* nm[3] = {"input", "reference", "grouped"};
        for (int k = 0; k < 3; k++) { cudaMemcpy(h.data(), src[k], m->g_total * 2, cudaMemcpyDeviceToHost); snprintf(path, sizeof path, "%s/%s.bf16", dir, nm[k]);
            FILE* f = fopen(path, "wb"); fwrite(h.data(), 2, m->g_total, f); fclose(f); }
        std::vector<MuonGDesc> ds(m->g_count); cudaMemcpy(ds.data(), m->g_desc, ds.size() * sizeof(MuonGDesc), cudaMemcpyDeviceToHost);
        snprintf(path, sizeof path, "%s/matrices.txt", dir); FILE* f = fopen(path, "w");
        for (auto& d : ds) fprintf(f, "%ld %d %d\n", d.goff, d.R, d.C); fclose(f);
        fprintf(stderr, "MUON_GDUMP epoch=%ld dir=%s\n", epoch, dir);
    }
    std::vector<unsigned int> s(2 * m->g_count); cudaMemcpy(s.data(), m->g_stats, s.size() * sizeof(unsigned int), cudaMemcpyDeviceToHost);
    cudaMemset(m->g_stats, 0, s.size() * sizeof(unsigned int));
    float worst = 0, wd = 0, wr = 0; int wi = 0; std::vector<float> rel(m->g_count);
    for (int k = 0; k < m->g_count; k++) { float d, r; memcpy(&d, &s[k], 4); memcpy(&r, &s[m->g_count + k], 4); rel[k] = r > 0 ? d / r : 0;
        if (rel[k] > worst) { worst = rel[k]; wi = k; wd = d; wr = r; }
        if (epoch % 50 == 0) fprintf(stderr, "MUON_GCHECK_MAT epoch=%ld mat=%d R=%d C=%d max_abs_diff=%.3e max_abs_ref=%.3e rel=%.3e\n", epoch, k, m->g_R[k], m->g_C[k], d, r, rel[k]); }
    std::vector<float> sr = rel; std::sort(sr.begin(), sr.end());
    fprintf(stderr, "MUON_GCHECK epoch=%ld worst_rel=%.3e (mat %d %dx%d diff %.3e ref %.3e) median_rel=%.3e\n", epoch, worst, wi, m->g_R[wi], m->g_C[wi], wd, wr, sr[sr.size() / 2]);
}
#if defined(PUF_MUON_PARALLEL) && defined(PUF_MUON_BATCH_NORM)
static void muon_lp_build(Muon* m);
#endif
void muon_init(Muon* m, Allocator* param_alloc, double momentum, Allocator* alloc) {
    new (m) Muon();
    m->momentum = momentum;
#ifdef PUF_MUON_BATCH_NORM
    MuonNormDesc* host=(MuonNormDesc*)calloc(param_alloc->num_regs,sizeof(MuonNormDesc));
    long norm_offset=0;int norm_count=0;
    for(int i=0;i<param_alloc->num_regs;i++) {
        auto& e=param_alloc->regs[i];long n=numel(e.shape);
        if(ndim(e.shape)>=2)host[norm_count++]={norm_offset,(int)n,min((int)grid_size(n),256)};
        norm_offset+=n;
    }
    m->norm_count=norm_count;
    assert(cudaMalloc(&m->norm_desc,norm_count*sizeof(MuonNormDesc))==cudaSuccess);
    assert(cudaMalloc(&m->batch_partials,norm_count*256*sizeof(float))==cudaSuccess);
    assert(cudaMalloc(&m->batch_norms,norm_count*sizeof(float))==cudaSuccess);
    assert(cudaMemcpy(m->norm_desc,host,norm_count*sizeof(MuonNormDesc),cudaMemcpyHostToDevice)==cudaSuccess);
    free(host);
#endif
    if (const char* option = getenv("PUF_MUON_GROUPED")) {
        m->g_mode = atoi(option); m->g_tri = getenv("PUF_MUON_G_TRI") ? atoi(getenv("PUF_MUON_G_TRI")) : 1;
        if (m->g_mode) {
            std::vector<MuonGDesc> ds; std::vector<int4> tl[4]; std::vector<int> poff, roff; long off = 0, xo = 0, go = 0, pe = 0;
            m->g_selected.assign(param_alloc->num_regs, 0);
            long cublas_m = getenv("PUF_MUON_CUBLAS_M") ? atol(getenv("PUF_MUON_CUBLAS_M")) : 0; /* matrices this wide go to the per-matrix cuBLAS path */
            for (int i = 0; i < param_alloc->num_regs; i++) {
                AllocEntry& e = param_alloc->regs[i]; long n = numel(e.shape);
                if (ndim(e.shape) >= 2 && cublas_m && std::min(e.shape[0], n / e.shape[0]) >= cublas_m) {
                    fprintf(stderr, "MUON_CUBLAS id=%d R=%ld C=%ld\n", i, e.shape[0], n / e.shape[0]);
                } else if (ndim(e.shape) >= 2) {
                    int R = e.shape[0], C = n / R, PM = (std::min(R, C) + 15) / 16 * 16, PN = (std::max(R, C) + 15) / 16 * 16, k = ds.size();
                    ds.push_back({off, xo, go, R, C, PM, PN}); m->g_R.push_back(R); m->g_C.push_back(C);
                    if (getenv("PUF_GEMM_LOG")) fprintf(stderr, "MUON_GROUPED_SHAPE id=%d R=%d C=%d\n", i, R, C);
                    int nch = (PN + MUON_G_KCH - 1) / MUON_G_KCH;
                    for (int r = 0; r < PM; r += 32) {
                        for (int c = m->g_tri ? r : 0; c < PM; c += 32) {
                            tl[3].push_back(make_int4(k, r, c, nch)); roff.push_back((int)pe);
                            for (int ch = 0; ch < nch; ch++) { tl[0].push_back(make_int4(k, r, c, ch)); poff.push_back((int)pe); pe += 1024; }
                            tl[1].push_back(make_int4(k, r, c, 0));
                        }
                        for (int c = 0; c < PN; c += 32) tl[2].push_back(make_int4(k, r, c, 0));
                    }
                    xo += (long)PM * PN; go += (long)PM * PM; m->g_selected[i] = 1;
                }
                off += n;
            }
            m->g_count = ds.size();
            assert(cudaMalloc(&m->g_desc, ds.size() * sizeof(MuonGDesc)) == cudaSuccess);
            assert(cudaMemcpy(m->g_desc, ds.data(), ds.size() * sizeof(MuonGDesc), cudaMemcpyHostToDevice) == cudaSuccess);
            assert(cudaMalloc(&m->g_part, pe * sizeof(float)) == cudaSuccess); cudaMemset(m->g_part, 0, pe * sizeof(float));
            assert(cudaMalloc(&m->g_poff, poff.size() * sizeof(int)) == cudaSuccess); cudaMemcpy(m->g_poff, poff.data(), poff.size() * sizeof(int), cudaMemcpyHostToDevice);
            assert(cudaMalloc(&m->g_roff, roff.size() * sizeof(int)) == cudaSuccess); cudaMemcpy(m->g_roff, roff.data(), roff.size() * sizeof(int), cudaMemcpyHostToDevice);
            for (int k = 0; k < 4; k++) { m->g_ntiles[k] = tl[k].size(); assert(cudaMalloc(&m->g_tiles[k], tl[k].size() * sizeof(int4)) == cudaSuccess);
                assert(cudaMemcpy(m->g_tiles[k], tl[k].data(), tl[k].size() * sizeof(int4), cudaMemcpyHostToDevice) == cudaSuccess); }
            assert(cudaMalloc(&m->g_xa, xo * sizeof(__nv_bfloat16)) == cudaSuccess); assert(cudaMalloc(&m->g_xb, xo * sizeof(__nv_bfloat16)) == cudaSuccess);
            assert(cudaMalloc(&m->g_g, go * sizeof(__nv_bfloat16)) == cudaSuccess); assert(cudaMalloc(&m->g_q, go * sizeof(__nv_bfloat16)) == cudaSuccess);
            if (m->g_mode == 2) {
                assert(cudaMalloc(&m->g_shadow, param_alloc->total_elems * sizeof(__nv_bfloat16)) == cudaSuccess);
                assert(cudaMalloc(&m->g_in, param_alloc->total_elems * sizeof(__nv_bfloat16)) == cudaSuccess); m->g_total = param_alloc->total_elems;
                assert(cudaMalloc(&m->g_stats, 2 * m->g_count * sizeof(unsigned int)) == cudaSuccess); cudaMemset(m->g_stats, 0, 2 * m->g_count * sizeof(unsigned int));
            }
            fprintf(stderr, "MUON_GROUPED mode=%d matrices=%d tiles gram=%d (chunks of %d) reduce=%d poly=%d update=%d\n", m->g_mode, m->g_count, m->g_ntiles[0], MUON_G_KCH, m->g_ntiles[3], m->g_ntiles[1], m->g_ntiles[2]);
        }
    }
    m->fuse_update = (getenv("PUF_MUON_FUSE_UPDATE") ? atoi(getenv("PUF_MUON_FUSE_UPDATE")) : 1) && m->g_mode != 2 && !getenv("PUF_MUON_G_SKIP");
    if (m->fuse_update) {
        std::vector<MuonRange> rr; long off = 0;
        for (int i = 0; i < param_alloc->num_regs; i++) {
            long n = numel(param_alloc->regs[i].shape);
            if (ndim(param_alloc->regs[i].shape) < 2) { int b = min((int)grid_size(n), 64); rr.push_back({off, (int)n, b}); m->rest_blocks = max(m->rest_blocks, b); }
            off += n;
        }
        m->rest_count = rr.size();
        if (m->rest_count) { assert(cudaMalloc(&m->rest_desc, rr.size() * sizeof(MuonRange)) == cudaSuccess);
            assert(cudaMemcpy(m->rest_desc, rr.data(), rr.size() * sizeof(MuonRange), cudaMemcpyHostToDevice) == cudaSuccess); }
        fprintf(stderr, "MUON_FUSE_UPDATE on: %d 1D ranges\n", m->rest_count);
    }
    m->lane_pro = (getenv("PUF_MUON_LANE_PRO") ? atoi(getenv("PUF_MUON_LANE_PRO")) : 1) && m->g_mode != 2;
    m->param_alloc = param_alloc;
    cudaMalloc((void**)&m->lr, sizeof(float));
    cudaMalloc((void**)&m->grad_norm, sizeof(float));
    cudaMalloc((void**)&m->ns_norm, sizeof(float));
    cudaMalloc((void**)&m->norm_partials, 256 * sizeof(float));
    m->mb = {.shape = {param_alloc->total_elems}};
    alloc_register(alloc, &m->mb);
    long max_M = 0, max_N = 0;
    for (int _i = 0; _i < param_alloc->num_regs; _i++) {
        AllocEntry& e = param_alloc->regs[_i];
        if (ndim(e.shape) >= 2) {
            long R = e.shape[0], C = numel(e.shape) / R;
            max_M = max(max_M, min(R, C));
            max_N = max(max_N, max(R, C));
#ifdef PUF_MUON_OUTPLACE
            int M=min(R,C);outplace_plan(M,M,M);
            outplace_plan(R,C,M);
#endif
        }
    }
    m->gram =     {.shape = {max_M, max_M}};
    m->gram_buf = {.shape = {max_M, max_M}};
    m->x_buf =    {.shape = {max_M, max_N}};
    alloc_register(alloc, &m->gram);
    alloc_register(alloc, &m->gram_buf);
    alloc_register(alloc, &m->x_buf);
    m->gram_rs = getenv("PUF_MUON_GRAM") ? atoi(getenv("PUF_MUON_GRAM")) : 24;
    if (m->gram_rs) { m->gt = {.shape = {max_M, max_M}}; m->gq = {.shape = {max_M, max_M}}; alloc_register(alloc, &m->gt); alloc_register(alloc, &m->gq); }
#ifdef PUF_MUON_PARALLEL
#ifndef PUF_MUON_BATCH_NORM
#error "Parallel Muon requires batched matrix normalization"
#endif
    const char* lanes = getenv("PUF_MUON_LANES");
    m->lanes = lanes ? atoi(lanes) : 1;
    assert(m->lanes >= 1 && m->lanes <= 8);
    if (m->lanes > 1) {
        cudaEventCreateWithFlags(&m->lane_start, cudaEventDisableTiming);
    }
    for (int lane = 1; lane < m->lanes; lane++) {
        cudaStreamCreateWithFlags(&m->lane_stream[lane], cudaStreamNonBlocking);
        cublas_init_stream(m->lane_stream[lane]);
        assert(cublasSetWorkspace(cublas_handle(m->lane_stream[lane]), NULL, 0) == CUBLAS_STATUS_SUCCESS); /* lanes run concurrently: no split-K partials/reduces */
        cudaEventCreateWithFlags(&m->lane_end[lane], cudaEventDisableTiming);
        m->lane_gram[lane] = {.shape = {max_M, max_M}};
        m->lane_gram_buf[lane] = {.shape = {max_M, max_M}};
        m->lane_x[lane] = {.shape = {max_M, max_N}};
        alloc_register(alloc, &m->lane_gram[lane]);
        alloc_register(alloc, &m->lane_gram_buf[lane]);
        alloc_register(alloc, &m->lane_x[lane]);
        if (m->gram_rs) { m->lane_gt[lane] = {.shape = {max_M, max_M}}; m->lane_gq[lane] = {.shape = {max_M, max_M}}; alloc_register(alloc, &m->lane_gt[lane]); alloc_register(alloc, &m->lane_gq[lane]); }
    }
#endif
    m->profile_matrices = getenv("PUF_MUON_PROFILE") != NULL;
    int nr=param_alloc->num_regs;
    m->order.resize(nr); m->assigned_lane.resize(nr,-1); m->offsets.resize(nr);
    long offset=0; int nm=0;
    for(int i=0;i<nr;i++) {
        AllocEntry& e=param_alloc->regs[i];
        m->order[i]=i; m->offsets[i]=offset; offset+=numel(e.shape);
        if(ndim(e.shape)>=2) m->assigned_lane[i]=nm++ % m->lanes;
    }
    if (m->g_mode == 1 && m->lanes > 1 && getenv("PUF_MUON_CUBLAS_M")) { /* lane 0 carries the grouped kernel: per-matrix cuBLAS work goes to lanes 1.. */
        int k = 0;
        for (int i = 0; i < nr; i++) if (m->assigned_lane[i] >= 0 && !m->g_selected[i]) m->assigned_lane[i] = 1 + k++ % (m->lanes - 1);
    }
    if(getenv("PUF_MUON_LIST")) for(int i=0;i<nr;i++) { AllocEntry& e=param_alloc->regs[i];
        fprintf(stderr,"MUON_LIST id=%d ndim=%d R=%ld C=%ld\n",i,ndim(e.shape),e.shape[0],numel(e.shape)/e.shape[0]); }
    if (const char* path=getenv("PUF_MUON_COST_FILE")) {
        FILE* f=fopen(path,"r"); assert(f);
        std::vector<double> costs(nr,0.0); int i,R,C; double ms;
        while(fscanf(f,"%d %d %d %lf",&i,&R,&C,&ms)==4) {
            assert(i>=0 && i<nr);
            AllocEntry& e=param_alloc->regs[i];
            assert(e.shape[0]==R && numel(e.shape)/R==C && ms>0);
            costs[i]=ms;
        }
        fclose(f);
        for(i=0;i<nr;i++) if(m->assigned_lane[i]>=0) assert(costs[i]>0);
        std::stable_sort(m->order.begin(),m->order.end(),[&](int a,int b){return costs[a]>costs[b];});
        double load[8]={};
        for(int i:m->order) if(m->assigned_lane[i]>=0) {
            int lane=0;
            for(int j=1;j<m->lanes;j++) if(load[j]<load[lane]) lane=j;
            m->assigned_lane[i]=lane; load[lane]+=costs[i];
        }
        for(i=0;i<m->lanes;i++) fprintf(stderr,"MUON_PLAN lane=%d estimated_ms=%.6f\n",i,load[i]);
        if(getenv("PUF_MUON_KEEP_ORDER")) for(int i=0;i<nr;i++) m->order[i]=i;
    }
    if(m->profile_matrices) {
        m->matrix_start.resize(nr);m->matrix_end.resize(nr);
        for(int i=0;i<nr;i++) if(m->assigned_lane[i]>=0) {
            assert(cudaEventCreate(&m->matrix_start[i])==cudaSuccess);
            assert(cudaEventCreate(&m->matrix_end[i])==cudaSuccess);
        }
    }
#if defined(PUF_MUON_PARALLEL) && defined(PUF_MUON_BATCH_NORM)
    if (m->lane_pro && m->lanes > 1) muon_lp_build(m); /* outside graph capture */
#endif
}
static void muon_profile_report(Muon* m,int trial) {
    if(!m->profile_matrices)return;
    for(int i=0;i<m->param_alloc->num_regs;i++) if(m->assigned_lane[i]>=0) {
        float ms=0;assert(cudaEventElapsedTime(&ms,m->matrix_start[i],m->matrix_end[i])==cudaSuccess);
        AllocEntry& e=m->param_alloc->regs[i];
        fprintf(stderr,"MUON_MATRIX trial=%d id=%d R=%ld C=%ld lane=%d milliseconds=%.9f\n",
            trial,i,e.shape[0],numel(e.shape)/e.shape[0],m->assigned_lane[i],ms);
    }
}

#if defined(PUF_MUON_PARALLEL) && defined(PUF_MUON_BATCH_NORM)
static void muon_lp_build(Muon* m) {
    int nr = m->param_alloc->num_regs; std::vector<MuonRange> cr[8]; std::vector<MuonNormDesc> nd[8];
    for (int i = 0; i < nr; i++) {
        AllocEntry& e = m->param_alloc->regs[i]; long n = numel(e.shape), off = m->offsets[i];
        int lane = 0;
        if (ndim(e.shape) >= 2 && !(m->g_mode == 1 && m->g_selected[i])) lane = m->assigned_lane[i];
        cr[lane].push_back({off, (int)n, (int)((n + 2047) / 2048)});
        if (ndim(e.shape) >= 2) nd[lane].push_back({off, (int)n, min((int)grid_size(n), 256)});
    }
    for (int l = 0; l < m->lanes; l++) {
        m->lp_clip_n[l] = cr[l].size(); m->lp_norm_n[l] = nd[l].size();
        for (auto& r : cr[l]) m->lp_clip_blocks[l] = max(m->lp_clip_blocks[l], r.blocks);
        if (cr[l].size()) { assert(cudaMalloc(&m->lp_clip[l], cr[l].size() * sizeof(MuonRange)) == cudaSuccess);
            assert(cudaMemcpy(m->lp_clip[l], cr[l].data(), cr[l].size() * sizeof(MuonRange), cudaMemcpyHostToDevice) == cudaSuccess); }
        if (nd[l].size()) { assert(cudaMalloc(&m->lp_norm[l], nd[l].size() * sizeof(MuonNormDesc)) == cudaSuccess);
            assert(cudaMemcpy(m->lp_norm[l], nd[l].data(), nd[l].size() * sizeof(MuonNormDesc), cudaMemcpyHostToDevice) == cudaSuccess);
            assert(cudaMalloc(&m->lp_part[l], nd[l].size() * 256 * sizeof(float)) == cudaSuccess);
            assert(cudaMalloc(&m->lp_norms[l], nd[l].size() * sizeof(float)) == cudaSuccess); }
        fprintf(stderr, "MUON_LANE_PRO lane=%d ranges=%d matrices=%d max_blocks=%d\n", l, m->lp_clip_n[l], m->lp_norm_n[l], m->lp_clip_blocks[l]);
    }
    for (int l = 1; l < m->lanes; l++) assert(cudaEventCreateWithFlags(&m->lp_done[l], cudaEventDisableTiming) == cudaSuccess);
    m->lp_built = true;
}
static void muon_lp_prologue(Muon* m, int l, precision_t* grads, int sum_blocks, float max_grad_norm, cudaStream_t st) {
    if (m->lp_clip_n[l]) muon_clip_nesterov_ranges<<<dim3(m->lp_clip_blocks[l], m->lp_clip_n[l]), 256, 0, st>>>(m->mb.data, grads, m->norm_partials, sum_blocks,
        l == 0 ? m->grad_norm : NULL, max_grad_norm, 1e-6f, (float)m->momentum, m->lp_clip[l]);
    if (m->lp_norm_n[l]) {
        muon_norm_batch_partials8<<<dim3(256, m->lp_norm_n[l]), 256, 0, st>>>(m->lp_part[l], grads, (const MuonNormDesc*)m->lp_norm[l]);
        muon_norm_batch_apply8<<<dim3(256, m->lp_norm_n[l]), 256, 0, st>>>(grads, m->lp_part[l], m->lp_norms[l], (const MuonNormDesc*)m->lp_norm[l]);
    }
}
#endif
void muon_step(Muon* m, Float weights, Prec grads,
        float max_grad_norm, cudaStream_t stream = 0) {
    int n_grad = (int)numel(grads.shape);
    int sum_blocks = min((int)grid_size(n_grad), 256);
    static int pro = getenv("PUF_MUON_PRO") ? atoi(getenv("PUF_MUON_PRO")) : 1; /* 0: scalar sum-of-squares passes (the pre-10-28 reduction order) */
    bool al = ((((uintptr_t)grads.data) | ((uintptr_t)m->mb.data)) & 15) == 0;
    bool lp = false;
#if defined(PUF_MUON_PARALLEL) && defined(PUF_MUON_BATCH_NORM)
    lp = m->lane_pro && pro && al && m->lanes > 1;
    if (lp) {
        muon_sum_sq_partials8<<<sum_blocks, 256, 0, stream>>>(m->norm_partials, grads.data, n_grad);
        cudaEventRecord(m->lane_start, stream);
        static int stag = getenv("PUF_MUON_LANE_STAGGER") ? atoi(getenv("PUF_MUON_LANE_STAGGER")) : 1; /* prologues one lane after another: each lane's NS overlaps the next lane's memory pass */
        for (int lane = 1; lane < m->lanes; lane++) {
            cudaStreamWaitEvent(m->lane_stream[lane], m->lane_start, 0);
            if (stag && lane > 1) cudaStreamWaitEvent(m->lane_stream[lane], m->lp_done[lane - 1], 0);
            muon_lp_prologue(m, lane, grads.data, sum_blocks, max_grad_norm, m->lane_stream[lane]);
            if (stag) cudaEventRecord(m->lp_done[lane], m->lane_stream[lane]);
        }
        if (stag && m->lanes > 1) cudaStreamWaitEvent(stream, m->lp_done[m->lanes - 1], 0);
        muon_lp_prologue(m, 0, grads.data, sum_blocks, max_grad_norm, stream);
    } else {
#endif
    if (pro && al) muon_sum_sq_partials8<<<sum_blocks, 256, 0, stream>>>(m->norm_partials, grads.data, n_grad);
    else muon_sum_sq_partials<<<sum_blocks, 256, 0, stream>>>(m->norm_partials, grads.data, n_grad);
    if (al) muon_clip_nesterov8<<<(n_grad / 8 + 255) / 256, 256, 0, stream>>>(m->mb.data, grads.data, m->norm_partials, sum_blocks, m->grad_norm,
        max_grad_norm, 1e-6f, (float)m->momentum, n_grad);
    else {
        muon_sum_sq_reduce<<<1, 256, 0, stream>>>(m->grad_norm, m->norm_partials, sum_blocks);
        muon_clip_nesterov<<<grid_size(n_grad), BLOCK_SIZE, 0, stream>>>(m->mb.data, grads.data, m->grad_norm, max_grad_norm, 1e-6f, (float)m->momentum, n_grad);
    }

#ifdef PUF_MUON_BATCH_NORM
    if (pro && al) muon_norm_batch_partials8<<<dim3(256,m->norm_count),256,0,stream>>>(m->batch_partials,grads.data,m->norm_desc);
    else muon_norm_batch_partials<<<dim3(256,m->norm_count),256,0,stream>>>(m->batch_partials,grads.data,m->norm_desc);
    if (al) muon_norm_batch_apply8<<<dim3(256,m->norm_count),256,0,stream>>>(grads.data,m->batch_partials,m->batch_norms,m->norm_desc);
    else {
        muon_norm_batch_reduce<<<m->norm_count,256,0,stream>>>(m->batch_norms,m->batch_partials,m->norm_desc);
        muon_norm_batch_apply<<<dim3(256,m->norm_count),256,0,stream>>>(grads.data,m->batch_norms,m->norm_desc);
    }
#endif
#if defined(PUF_MUON_PARALLEL) && defined(PUF_MUON_BATCH_NORM)
    }
#endif
    if (m->g_mode) { muon_g_load<<<dim3(64, m->g_count), 256, 0, stream>>>(grads.data, m->g_xa, m->g_desc); }
    if (m->g_mode == 2) cudaMemcpyAsync(m->g_in, grads.data, m->g_total * sizeof(__nv_bfloat16), cudaMemcpyDeviceToDevice, stream);
#ifdef PUF_MUON_PARALLEL
    cudaStream_t main_stream = stream;
    if (m->lanes > 1 && !lp) {
        // Every matrix must see the globally clipped and normalized gradients.
        cudaEventRecord(m->lane_start, main_stream);
        for (int lane = 1; lane < m->lanes; lane++) {
            cudaStreamWaitEvent(m->lane_stream[lane], m->lane_start, 0);
        }
    }
#endif
    static int g_skip = getenv("PUF_MUON_G_SKIP") != NULL; /* timing-only ceiling: grouped GEMMs not run */
    if (m->g_mode && !g_skip) {
        for (int i = 0; i < 5; i++) {
            muon_g_gemm<0><<<m->g_ntiles[0], 128, 0, stream>>>(m->g_desc, m->g_tiles[0], m->g_xa, m->g_xb, m->g_g, m->g_q, i, m->g_part, m->g_poff, m->g_tri);
            muon_g_reduce<<<m->g_ntiles[3], 256, 0, stream>>>(m->g_desc, m->g_tiles[3], m->g_roff, m->g_part, m->g_g, m->g_tri);
            muon_g_gemm<1><<<m->g_ntiles[1], 128, 0, stream>>>(m->g_desc, m->g_tiles[1], m->g_xa, m->g_xb, m->g_g, m->g_q, i, NULL, NULL, m->g_tri);
            muon_g_gemm<2><<<m->g_ntiles[2], 128, 0, stream>>>(m->g_desc, m->g_tiles[2], m->g_xa, m->g_xb, m->g_g, m->g_q, i, NULL, NULL, m->g_tri);
        }
        if (m->fuse_update) muon_g_store_w<<<dim3(64, m->g_count), 256, 0, stream>>>(weights.data, m->cast_param, m->g_xb, m->g_desc, m->lr, 0.0f);
        else
        muon_g_store<<<dim3(64, m->g_count), 256, 0, stream>>>(m->g_mode == 2 ? m->g_shadow : grads.data, m->g_xb, m->g_desc);
    }
    // Per-param NS into workspace; write scaled update back into flat grads.
    // 1D params already hold their update in-place (scale 1).
    for (int _i : m->order) {
        AllocEntry& e = m->param_alloc->regs[_i];
        precision_t* gc_ptr = grads.data + m->offsets[_i];
        long ne = numel(e.shape);
        if (ndim(e.shape) < 2) continue;

        if(m->g_mode == 1 && m->g_selected[_i]) continue;

        long R = e.shape[0], C = ne / R;
        long M = min(R, C);
        bool tall = R > C;
        Prec x = {.data = gc_ptr, .shape = {R, C}};
        Prec x_buf = {.data = m->x_buf.data, .shape = {R, C}};
        Prec gram = {.data = m->gram.data, .shape = {M, M}};
        Prec gram_buf = {.data = m->gram_buf.data, .shape = {M, M}};
        Prec gt = {.data = m->gt.data, .shape = {M, M}}, gq = {.data = m->gq.data, .shape = {M, M}};
#ifdef PUF_MUON_PARALLEL
        int lane = m->assigned_lane[_i];
        stream = lane ? m->lane_stream[lane] : main_stream;
        if (lane) {
            x_buf.data = m->lane_x[lane].data;
            gram.data = m->lane_gram[lane].data;
            gram_buf.data = m->lane_gram_buf[lane].data;
            gt.data = m->lane_gt[lane].data; gq.data = m->lane_gq[lane].data;
        }
#endif

#ifndef PUF_MUON_BATCH_NORM
        int nblk = min((int)grid_size(ne), 256);
        muon_sum_sq_partials<<<nblk, 256, 0, stream>>>(
            m->norm_partials, x.data, (int)ne);
        muon_sum_sq_reduce<<<1, 256, 0, stream>>>(
            m->ns_norm, m->norm_partials, nblk);
        muon_l2_normalize<<<grid_size(ne), BLOCK_SIZE, 0, stream>>>(
            x.data, m->ns_norm, 1e-7f, (int)ne);

#endif

        if(m->profile_matrices) cudaEventRecordWithFlags(m->matrix_start[_i],stream,cudaEventRecordExternal);
        // 5 steps land in x_buf. 4 = you break it.
        precision_t* ns_out = x_buf.data;
#ifdef PUF_MUON_OUTPLACE
        if (m->gram_rs > 0 && max(R, C) >= 2 * M) ns_out = muon_gram_ns(x, x_buf, gram, gram_buf, gt, gq, tall, m->gram_rs, stream);
        else
#endif
        for (int i = 0; i < 5; ++i) {
            Prec& src = (i % 2 == 0) ? x : x_buf;
            Prec& dst = (i % 2 == 0) ? x_buf : x;
            if (tall) {
                puf_mm_tn(&src, &src, &gram, stream);
            } else {
                puf_mm(&src, &src, &gram, stream);
            }
#ifdef PUF_MUON_OUTPLACE
            outplace_mm(&gram,&gram,&gram,&gram_buf,stream,(float)ns_coeffs[i][2],(float)ns_coeffs[i][1]);
            if(tall)outplace_mm(&src,&gram_buf,&src,&dst,stream,1.0f,(float)ns_coeffs[i][0]);
            else outplace_mm(&gram_buf,&src,&src,&dst,stream,1.0f,(float)ns_coeffs[i][0]);
#else
            puf_copy(&gram_buf, &gram, stream);
            puf_mm_nn(&gram, &gram, &gram_buf, stream,
                (float)ns_coeffs[i][2], (float)ns_coeffs[i][1]);
            puf_copy(&dst, &src, stream);
            if (tall) {
                puf_mm_nn(&src, &gram_buf, &dst,
                    stream, 1.0f, (float)ns_coeffs[i][0]);
            } else {
                puf_mm_nn(&gram_buf, &src, &dst,
                    stream, 1.0f, (float)ns_coeffs[i][0]);
            }
#endif
        }
        float scale = sqrtf(fmaxf(1.0f, (float)R / (float)C));
        if (m->fuse_update) {
            float* wp = weights.data + m->offsets[_i]; precision_t* pp = m->cast_param ? m->cast_param + m->offsets[_i] : NULL;
            int vec = ((((uintptr_t)wp) & 15) == 0) && (!pp || (((uintptr_t)pp) & 15) == 0) && ((((uintptr_t)ns_out) & 15) == 0);
            muon_store_update_w<<<grid_size((ne + 7) / 8), BLOCK_SIZE, 0, stream>>>(wp, pp, ns_out, scale, m->lr, 0.0f, (int)ne, vec);
        } else
        muon_store_update<<<grid_size((ne + 7) / 8), BLOCK_SIZE, 0, stream>>>(
            gc_ptr, ns_out, scale, (int)ne);
        if(m->profile_matrices) cudaEventRecordWithFlags(m->matrix_end[_i],stream,cudaEventRecordExternal);
    }
#ifdef PUF_MUON_PARALLEL
    // The flat weight update and next forward pass require every matrix update.
    for (int lane = 1; lane < m->lanes; lane++) {
        cudaEventRecord(m->lane_end[lane], m->lane_stream[lane]);
        cudaStreamWaitEvent(main_stream, m->lane_end[lane], 0);
    }
    stream = main_stream;
#endif
    if (m->g_mode == 2) muon_g_compare<<<dim3(32, m->g_count), 256, 0, stream>>>(grads.data, m->g_shadow, m->g_desc, m->g_stats, m->g_count);
    if (m->fuse_update) {
        if (m->rest_count) muon_weight_update_ranges<<<dim3(m->rest_blocks, m->rest_count), 256, 0, stream>>>(weights.data, m->cast_param, grads.data, m->lr, 0.0f, m->rest_desc);
    } else
    if (m->cast_param)
        muon_weight_update_cast<<<grid_size(n_grad), BLOCK_SIZE, 0, stream>>>(
            weights.data, m->cast_param, grads.data, m->lr, 0.0f, n_grad);
    else
        muon_weight_update<<<grid_size(n_grad), BLOCK_SIZE, 0, stream>>>(
            weights.data, grads.data, m->lr, 0.0f, n_grad);
}

// Train layout is (B, T). Views are sliced each mb; scratch is allocated.
struct TrainGraph {
    Prec mb_state;       // view into train_state (L, A, H); read with agent_off
    Prec mb_obs;         // view (B, T, input_size)
    Float mb_actions;    // view (B, T, num_atns)
    Prec mb_logprobs;    // view (B, T)
    Prec mb_terminals;   // view (B, T)
    Prec mb_rewards;     // view (B, T)
    Prec mb_advantages;  // scratch
    Prec mb_values;      // view: frozen rollout V (vf-clip)
    Prec mb_returns;     // view: aliases mb_gae_v after GAE (V+A)
    Prec mb_action_mask; // view (B, T, mask_size)
    Prec mb_imp;         // scratch
    Prec mb_gae_v;       // scratch: live V in, overwritten with returns
};

void register_train_buffers(TrainGraph& bufs, Allocator* alloc, int B, int T) {
    bufs = (TrainGraph){
        .mb_advantages =    {.shape = {B, T}},
        .mb_imp =           {.shape = {B, T}},
        .mb_gae_v =         {.shape = {B, T}},
    };
    alloc_register(alloc, &bufs.mb_advantages);
    alloc_register(alloc, &bufs.mb_imp);
    alloc_register(alloc, &bufs.mb_gae_v);
}

// TODO: test whether these finite/clamp guards improve continuous-control stability
// or just hide bad logits/actions.
__device__ __forceinline__ float finite_or_clamp(float x, float lo, float hi) {
    if (isnan(x)) {
        return 0.0f;
    }
    if (isinf(x)) {
        return x > 0.0f ? hi : lo;
    }
    return fminf(hi, fmaxf(lo, x));
}

__device__ __forceinline__ float safe_continuous_mean(const precision_t* logits, int idx) {
    return finite_or_clamp(to_float(logits[idx]), -1.0e6f, 1.0e6f);
}

__device__ __forceinline__ float safe_continuous_logstd(const precision_t* logstd, int idx) {
    return finite_or_clamp(to_float(logstd[idx]), -20.0f, 2.0f);
}

enum LossIdx {
    LOSS_PG = 0, LOSS_VF = 1, LOSS_ENT = 2, LOSS_TOTAL = 3,
    LOSS_OLD_APPROX_KL = 4, LOSS_APPROX_KL = 5, LOSS_CLIPFRAC = 6,
    LOSS_IMP = 7,
    LOSS_N = 8, NUM_LOSSES = 9,
};

constexpr int PPO_THREADS = 256;

// Per-env from ENV_HEADER (ocean/<env>/<env>.h).
#ifndef NUM_ATNS
#error "ENV_HEADER must #define NUM_ATNS (number of action heads)"
#endif
#ifndef ACT_SIZES
#error "ENV_HEADER must #define ACT_SIZES { ... } (classes per head)"
#endif
// Exact max head width for this env build — discrete logit cache size.
constexpr int ppo_max_head_classes() {
    constexpr int s[] = ACT_SIZES;
    int m = 0;
    for (int i = 0; i < NUM_ATNS; i++) {
        if (s[i] > m) {
            m = s[i];
        }
    }
    return m > 0 ? m : 1;
}
constexpr int PPO_MAX_HEAD_A = ppo_max_head_classes();

// Fused loss function. PPO clipped loss + value + entropy
// buffers + args are quite complex. We do the entire
// forward + backwards pass for the full loss function in one kernel
struct PPOGraphArgs {
    precision_t* imp;
    const float* actions;
    const precision_t* old_logprobs;
    const precision_t* advantages;
    const precision_t* values;
    const precision_t* returns;
};

/* PUF_DEC_GRAD_FUSE=1: the warp loss writes the decoder's assembled bf16 gradient (logits | value) directly, so the fp32 gradient never
   round-trips through memory and assemble_decoder_grad is skipped (same fp32 values, same rounding) */
precision_t* g_dec_grad_fused = NULL; bool g_dec_grad_fused_on = false;
static bool puf_dec_grad_fuse() { static int m = getenv("PUF_DEC_GRAD_FUSE") ? atoi(getenv("PUF_DEC_GRAD_FUSE")) : 0; return m; }
struct PPOKernelArgs {
    float* grad_logits;
    float* grad_logstd; // For continuous actions
    float* grad_values_pred;
    const precision_t* logits;
    const precision_t* logstd; // Continuous only
    const precision_t* values_pred;
    const int* act_sizes;
    const precision_t* action_mask; // (N, T, A_total); always present
    int num_atns;
    float clip_coef, vf_clip_coef, vf_coef;
    const float* ent_coef;  // device ptr — host by-value bakes into CUDA graphs
    int T_seq, A_total, N;
    bool is_continuous;
    precision_t* grad_out = NULL;  // PUF_DEC_GRAD_FUSE target, (N*T, A_total + 1)
};

struct PPOBufs {
    Float grad_logits, grad_values, grad_logstd;
    Float ppo_partials;
    float* ent_coef;     // device scalar (graphs cannot bake host by-value)
};

void register_ppo_buffers(PPOBufs& bufs, Allocator* alloc, int N, int T, int A_total, bool is_continuous) {
    long total = (long)N * T;
    int ppo_grid = ((int)total + PPO_THREADS - 1) / PPO_THREADS;
    bufs = (PPOBufs){
        .grad_logits = {.shape = {N, T, A_total}},
        .grad_values = {.shape = {N, T, 1}},
        .grad_logstd = {.shape = {N, T, A_total}},
        .ppo_partials = {.shape = {ppo_grid * LOSS_N}},
        .ent_coef = NULL,
    };
    alloc_register(alloc, &bufs.grad_logits);
    alloc_register(alloc, &bufs.grad_values);
    if (is_continuous) {
        alloc_register(alloc, &bufs.grad_logstd);
    }
    alloc_register(alloc, &bufs.ppo_partials);
    cudaMalloc((void**)&bufs.ent_coef, sizeof(float));
}

// Discrete only. mask is always present (env mask or synthetic all-ones).
__device__ __forceinline__ float load_logit_masked(
        const precision_t* __restrict__ logits, int logits_base,
        int logits_offset, int a,
        const precision_t* __restrict__ mask, int mask_base) {
    float l = to_float(logits[logits_base + logits_offset + a]);
    float m = to_float(mask[mask_base + logits_offset + a]);
    if (m == 0.0f) {
        l = -1e4f;
    }
    return l;
}

// Shared by sample_logits + ppo_loss. Fills cache[0..A) (sized PPO_MAX_HEAD_A).
__device__ __forceinline__ float ppo_discrete_logsumexp(
        const precision_t* __restrict__ logits, int logits_base,
        int logits_offset, int A,
        const precision_t* __restrict__ mask, int mask_base,
        float* __restrict__ cache) {
    float max_logit = -INFINITY;
    float sum = 0.0f;
    for (int a = 0; a < A; ++a) {
        float l = load_logit_masked(
            logits, logits_base, logits_offset, a, mask, mask_base);
        cache[a] = l;
        if (l > max_logit) {
            sum *= __expf(max_logit - l);
            max_logit = l;
        }
        sum += __expf(l - max_logit);
    }
    return max_logit + __logf(sum);
}

__device__ __forceinline__ void ppo_continuous_head(
        float mean, float log_std, float action,
        float* out_logp, float* out_entropy) {
    constexpr float HALF_LOG_2PI = 0.9189385332046727f;
    constexpr float HALF_1_PLUS_LOG_2PI = 1.4189385332046727f;
    float std = __expf(log_std);
    float normalized = (action - mean) / std;
    *out_logp = -0.5f * normalized * normalized - HALF_LOG_2PI - log_std;
    *out_entropy = HALF_1_PLUS_LOG_2PI + log_std;
}

// After decoder GEMM, before GAE. One logit walk: live V, ρ, logp=logit-lse.
// logp is written into grad_logits (overwritten with grads after GAE).
__global__ void cache_imp_and_v(
        Prec dec_out,
        const float* __restrict__ actions,
        const precision_t* __restrict__ old_logprobs,
        const precision_t* __restrict__ action_mask,
        Prec logstd,
        const int* __restrict__ act_sizes,
        precision_t* __restrict__ imp_out,
        precision_t* __restrict__ value_out,
        float* __restrict__ logps,
        float* __restrict__ new_lp_out) {
    int NT = (int)dec_out.shape[0] * (int)dec_out.shape[1];
    int fused_cols = (int)dec_out.shape[2];
    int A_total = fused_cols - 1;
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= NT) {
        return;
    }
    int logits_base = idx * fused_cols;
    int at_base = idx * A_total;
    precision_t* logits = dec_out.data;
    value_out[idx] = logits[logits_base + A_total];

    float new_lp = 0.0f;
    if (logstd.data) {
        for (int h = 0; h < NUM_ATNS; ++h) {
            float lp, ent;
            ppo_continuous_head(
                safe_continuous_mean(logits, logits_base + h),
                safe_continuous_logstd(logstd.data, h),
                actions[idx * NUM_ATNS + h], &lp, &ent);
            new_lp += lp;
        }
    } else {
#ifdef PUFFER_NETHACK
        int verb = (int)actions[idx * NUM_ATNS];
#endif
        int logits_offset = 0;
        for (int h = 0; h < NUM_ATNS; ++h) {
            int A = act_sizes[h];
#if defined(PUFFER_NETHACK) && defined(PUF_SKIP_UNUSED_LOGPS)
            if(!nethack_head_used(verb,h)) { logits_offset+=A;continue; }
#endif
            float cache[PPO_MAX_HEAD_A];
            float lse = ppo_discrete_logsumexp(
                logits, logits_base, logits_offset, A,
                action_mask, at_base, cache);
            for (int a = 0; a < A; ++a) {
                logps[at_base + logits_offset + a] = cache[a] - lse;
            }
#ifdef PUFFER_NETHACK
            int used = nethack_head_used(verb, h);
            if (used) {
                int act = (int)actions[idx * NUM_ATNS + h];
                if (h == 0) {
                    float mix = 1.0f;
                    new_lp += nethack_verb_train_logp(
                        action_mask + at_base + logits_offset, A,
                        cache[act] - lse, &mix);
                } else {
                    new_lp += cache[act] - lse;
                }
            }
#else
            new_lp += cache[(int)actions[idx * NUM_ATNS + h]] - lse;
#endif
            logits_offset += A;
        }
    }
    new_lp_out[idx] = new_lp;
    imp_out[idx] = from_float(__expf(new_lp - to_float(old_logprobs[idx])));
}


#if defined(PUFFER_NETHACK) && defined(PUF_SKIP_UNUSED_LOGPS) && defined(PUF_PPO_ZERO)
#define PUF_LOSS_WARP_OK 1
/* PUF_LOSS_WARP: warp per sample, lane per head. Each head runs the same arithmetic as cache_imp_and_v; head sums are taken in head
   order (identical outputs). Only each used head's log-sum-exp is kept (g_ppo_lse); ppo_loss_compute_warp rebuilds the logps. */
constexpr int PPO_PS_MAX = 32768;
__device__ float g_ppo_lse[PPO_PS_MAX * NUM_ATNS];
__global__ void __launch_bounds__(256) cache_imp_and_v_warp(Prec dec_out, const float* __restrict__ actions,
        const precision_t* __restrict__ old_logprobs, const precision_t* __restrict__ action_mask,
        precision_t* __restrict__ imp_out, precision_t* __restrict__ value_out, float* __restrict__ new_lp_out) {
    constexpr int sizes[] = ACT_SIZES;
    int NT = (int)dec_out.shape[0] * (int)dec_out.shape[1], fused_cols = (int)dec_out.shape[2], A_total = fused_cols - 1;
    int idx = (blockIdx.x * blockDim.x + threadIdx.x) / 32, h = threadIdx.x % 32;
    if (idx >= NT) return;
    int logits_base = idx * fused_cols, at_base = idx * A_total, verb = (int)actions[idx * NUM_ATNS];
    const precision_t* logits = dec_out.data;
    const precision_t* sl = logits + logits_base; const precision_t* sm = action_mask + at_base;
    float lp = 0.0f; int used = 0;
    if (h < NUM_ATNS) {
        int off = 0;
        for (int j = 0; j < h; j++) off += sizes[j];
        int A = sizes[h];
        used = nethack_head_used(verb, h);
        if (used) { /* ppo_discrete_logsumexp's loop (same values, same order); the loss rebuilds logp = logit - lse from dec_out */
            float max_logit = -INFINITY, sum = 0.0f;
            for (int a = 0; a < A; ++a) {
                float l = to_float(sl[off + a]); if (to_float(sm[off + a]) == 0.0f) l = -1e4f;
                if (l > max_logit) { sum *= __expf(max_logit - l); max_logit = l; }
                sum += __expf(l - max_logit);
            }
            float lse = max_logit + __logf(sum);
            g_ppo_lse[(size_t)idx * NUM_ATNS + h] = lse;
            int act = (int)actions[idx * NUM_ATNS + h];
            float l = to_float(sl[off + act]); if (to_float(sm[off + act]) == 0.0f) l = -1e4f;
            float la = l - lse;
            if (h == 0) { float mix = 1.0f; lp = nethack_verb_train_logp(action_mask + at_base + off, A, la, &mix); }
            else lp = la;
        }
    }
    float new_lp = 0.0f;
    for (int j = 0; j < NUM_ATNS; j++) {
        float v = __shfl_sync(0xffffffff, lp, j); int u = __shfl_sync(0xffffffff, used, j);
        if (u) new_lp += v;
    }
    if (h == 0) {
        value_out[idx] = logits[logits_base + A_total];
        new_lp_out[idx] = new_lp;
        imp_out[idx] = from_float(__expf(new_lp - to_float(old_logprobs[idx])));
    }
}
static bool puf_loss_warp() { static int m = getenv("PUF_LOSS_WARP") ? atoi(getenv("PUF_LOSS_WARP")) : 1; return m; }
#else
static bool puf_loss_warp() { return false; }
#endif

Prec arch_forward_train(Arch* p, Weights& w,
        Activations& activations, Prec x,
        Prec state, Prec terminals, int agent_off,
        TrainGraph& g, Prec logstd, int* act_sizes,
        float* logps, float* new_lp, cudaStream_t stream) {
    int B = x.shape[0], TT = x.shape[1];
    Prec h = p->encoder.forward(w.encoder,
        activations.encoder, *puf_squeeze(&x, 0), stream);
    h = p->network.forward_train(w.network, *puf_unsqueeze(&h, 0, B, TT),
        state, terminals, activations.network, agent_off, stream);
    Prec dec_out = p->decoder.forward(
        w.decoder, activations.decoder, *puf_squeeze(&h, 0), stream);
    Prec dec = *puf_unsqueeze(&dec_out, 0, B, TT);
#ifdef PUF_LOSS_WARP_OK
    if (puf_loss_warp() && !logstd.data) { assert(B * TT <= PPO_PS_MAX); cache_imp_and_v_warp<<<(B * TT * 32 + 255) / 256, 256, 0, stream>>>(
        dec, g.mb_actions.data, g.mb_logprobs.data, g.mb_action_mask.data, g.mb_imp.data, g.mb_gae_v.data, new_lp); }
    else
#endif
    cache_imp_and_v<<<grid_size(B * TT), BLOCK_SIZE, 0, stream>>>(
        dec, g.mb_actions.data, g.mb_logprobs.data, g.mb_action_mask.data,
        logstd, act_sizes, g.mb_imp.data, g.mb_gae_v.data, logps, new_lp);
    return dec;
}

#if defined(PUF_PPO_ZERO) && defined(PUFFER_NETHACK)
__global__ void nethack_zero_unused(float* logps,const float* actions,int A_total,int NT) {
    long i=(long)blockIdx.x*blockDim.x+threadIdx.x;if(i>=(long)NT*A_total)return;
    int sample=i/A_total,c=i%A_total;
    constexpr int widths[]=ACT_SIZES;
    int h=0,off=0;
    #pragma unroll
    for(int j=0;j<NUM_ATNS;j++) { if(c>=off)h=j;off+=widths[j]; }
    if(!nethack_head_used((int)actions[sample*NUM_ATNS],h))logps[i]=0.0f;
}
#endif
__global__ void ppo_loss_compute(
        float* __restrict__ ppo_partials,
        PPOKernelArgs a, PPOGraphArgs g) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    int tid = threadIdx.x;
    int total_elements = a.N * a.T_seq;
    float inv_NT = 1.0f / float(total_elements);

    __shared__ float block_losses[LOSS_N][PPO_THREADS];
    for (int c = 0; c < LOSS_N; c++) {
        block_losses[c][tid] = 0.0f;
    }

    if (idx < total_elements) {
        int nt = idx;
        int logits_base = nt * (a.A_total + 1);
        int at_base = nt * a.A_total;  // logits-grad + mask base (A_total cols)

        float adv_for_pg = to_float(g.advantages[nt]);
        float val = to_float(g.values[nt]);
        float ret = to_float(g.returns[nt]);
        float val_pred = to_float(a.values_pred[logits_base]);
        float ent_coef = *a.ent_coef;
        float d_entropy_term = inv_NT * (-ent_coef);
        float logratio = a.grad_values_pred[nt] - to_float(g.old_logprobs[nt]);
        float ratio = __expf(logratio);

        // Value loss + gradient: 0.5 * max((v-r)^2, (v_clip-r)^2).
        // When clipped term wins, v_clip is constant in val_pred → grad 0.
        float v_error = val_pred - val;
        float v_clipped = val + fmaxf(-a.vf_clip_coef, fminf(a.vf_clip_coef, v_error));
        float v_loss_unclipped = (val_pred - ret) * (val_pred - ret);
        float v_loss_clipped = (v_clipped - ret) * (v_clipped - ret);
        float v_loss = 0.5f * fmaxf(v_loss_unclipped, v_loss_clipped);
        float d_val_pred = (v_loss_clipped > v_loss_unclipped) ? 0.0f : (val_pred - ret);
        a.grad_values_pred[nt] = inv_NT * a.vf_coef * d_val_pred;
        float clip_lo = 1.0f - a.clip_coef;
        float clip_hi = 1.0f + a.clip_coef;
        float ratio_clipped = fmaxf(clip_lo, fminf(clip_hi, ratio));
        float wa = -adv_for_pg;
        float pg_loss1 = wa * ratio;
        float pg_loss2 = wa * ratio_clipped;
        float pg_loss = fmaxf(pg_loss1, pg_loss2);
        float d_ratio = wa * inv_NT;
        if (pg_loss2 > pg_loss1 && (ratio <= clip_lo || ratio >= clip_hi)) {
            d_ratio = 0.0f;
        }
        float d_new_logp = d_ratio * ratio;
        float total_entropy = 0.0f;

        if (a.is_continuous) {
            for (int h = 0; h < a.num_atns; ++h) {
                float mean = safe_continuous_mean(a.logits, logits_base + h);
                float c_logstd = safe_continuous_logstd(a.logstd, h);
                float c_action = finite_or_clamp(
                    g.actions[nt * a.num_atns + h], -1.0e6f, 1.0e6f);
                float lp, ent;
                ppo_continuous_head(mean, c_logstd, c_action, &lp, &ent);
                total_entropy += ent;
                float std = __expf(c_logstd);
                float var = std * std;
                float diff = c_action - mean;
                a.grad_logits[at_base + h] = d_new_logp * diff / var;
                a.grad_logstd[nt * a.num_atns + h] =
                    d_new_logp * (diff * diff / var - 1.0f) + d_entropy_term;
            }
        } else {
#ifdef PUFFER_NETHACK
            int verb = (int)g.actions[nt * a.num_atns];
            float verb_mix_scale = 1.0f;
#endif
            int logits_offset = 0;
            for (int h = 0; h < a.num_atns; ++h) {
                int A = a.act_sizes[h];
#ifdef PUFFER_NETHACK
                if (!nethack_head_used(verb, h)) {
#ifndef PUF_PPO_ZERO
                    for (int j = 0; j < A; ++j) {
                        a.grad_logits[at_base + logits_offset + j] = 0.0f;
                    }
#endif
                    logits_offset += A;
                    continue;
                }
#endif
                int act = (int)g.actions[nt * a.num_atns + h];
                float ent = 0.0f;
                for (int j = 0; j < A; ++j) {
                    float logp = a.grad_logits[at_base + logits_offset + j];
                    ent -= __expf(logp) * logp;
                }
                total_entropy += ent;
#ifdef PUFFER_NETHACK
                float d_logp = d_new_logp;
                if (h == 0) {
                    nethack_verb_train_logp(
                        a.action_mask + at_base + logits_offset, A,
                        a.grad_logits[at_base + act],
                        &verb_mix_scale);
                    d_logp *= verb_mix_scale;
                }
#else
                float d_logp = d_new_logp;
#endif
                for (int j = 0; j < A; ++j) {
                    float logp = a.grad_logits[at_base + logits_offset + j];
                    float p = __expf(logp);
                    a.grad_logits[at_base + logits_offset + j] =
                        ((j == act ? 1.0f : 0.0f) - p) * d_logp
                        + d_entropy_term * p * (-ent - logp);
                }
                logits_offset += A;
            }
        }

        float thread_loss = (pg_loss + a.vf_coef * v_loss
            - ent_coef * total_entropy) * inv_NT;

        block_losses[LOSS_PG][tid] = pg_loss * inv_NT;
        block_losses[LOSS_VF][tid] = v_loss * inv_NT;
        block_losses[LOSS_ENT][tid] = total_entropy * inv_NT;
        block_losses[LOSS_TOTAL][tid] = thread_loss;
        block_losses[LOSS_OLD_APPROX_KL][tid] = (-logratio) * inv_NT;
        block_losses[LOSS_APPROX_KL][tid] = ((ratio - 1.0f) - logratio) * inv_NT;
        block_losses[LOSS_CLIPFRAC][tid] =
            (fabsf(ratio - 1.0f) > a.clip_coef ? 1.0f : 0.0f) * inv_NT;
        block_losses[LOSS_IMP][tid] = ratio * inv_NT;
    }

    block_reduce_sum(&block_losses[0][0], &ppo_partials[blockIdx.x * LOSS_N],
        tid, PPO_THREADS, LOSS_N);
}


#ifdef PUF_LOSS_WARP_OK
/* PUF_LOSS_WARP: ppo_loss_compute with a warp per sample, lane per head (same per-head arithmetic, entropy summed in head order);
   the per-sample loss terms go to g_ppo_ps and ppo_loss_partials reduces them in ppo_loss_compute's block layout */
__device__ float g_ppo_ps[PPO_PS_MAX * LOSS_N];
__global__ void __launch_bounds__(256) ppo_loss_compute_warp(PPOKernelArgs a, PPOGraphArgs g) {
    int nt = (blockIdx.x * blockDim.x + threadIdx.x) / 32, h = threadIdx.x % 32;
    int total_elements = a.N * a.T_seq;
    if (nt >= total_elements) return;
    float inv_NT = 1.0f / float(total_elements);
    constexpr int sizes[] = ACT_SIZES;
    constexpr int AT1 = []() { int s2[] = ACT_SIZES, a = 0; for (int j = 0; j < NUM_ATNS; j++) a += s2[j]; return a; }() + 1;
    __shared__ float sg[8][AT1];  /* the row's gradient, written out coalesced (grad_out with PUF_DEC_GRAD_FUSE, else grad_logits) */
    int wv = threadIdx.x / 32;
    int logits_base = nt * (a.A_total + 1), at_base = nt * a.A_total;
    float adv_for_pg = to_float(g.advantages[nt]);
    float val = to_float(g.values[nt]);
    float ret = to_float(g.returns[nt]);
    float val_pred = to_float(a.values_pred[logits_base]);
    float ent_coef = *a.ent_coef;
    float d_entropy_term = inv_NT * (-ent_coef);
    float logratio = a.grad_values_pred[nt] - to_float(g.old_logprobs[nt]);
    __syncwarp();
    float ratio = __expf(logratio);
    float v_error = val_pred - val;
    float v_clipped = val + fmaxf(-a.vf_clip_coef, fminf(a.vf_clip_coef, v_error));
    float v_loss_unclipped = (val_pred - ret) * (val_pred - ret);
    float v_loss_clipped = (v_clipped - ret) * (v_clipped - ret);
    float v_loss = 0.5f * fmaxf(v_loss_unclipped, v_loss_clipped);
    float d_val_pred = (v_loss_clipped > v_loss_unclipped) ? 0.0f : (val_pred - ret);
    if (h == 0) { float gvp = inv_NT * a.vf_coef * d_val_pred; a.grad_values_pred[nt] = gvp; if (a.grad_out) sg[wv][a.A_total] = gvp; }
    float clip_lo = 1.0f - a.clip_coef;
    float clip_hi = 1.0f + a.clip_coef;
    float ratio_clipped = fmaxf(clip_lo, fminf(clip_hi, ratio));
    float wa = -adv_for_pg;
    float pg_loss1 = wa * ratio;
    float pg_loss2 = wa * ratio_clipped;
    float pg_loss = fmaxf(pg_loss1, pg_loss2);
    float d_ratio = wa * inv_NT;
    if (pg_loss2 > pg_loss1 && (ratio <= clip_lo || ratio >= clip_hi)) d_ratio = 0.0f;
    float d_new_logp = d_ratio * ratio;
    float ent = 0.0f; int used = 0;
    if (h < a.num_atns) {
        int off = 0;
        for (int j = 0; j < h; j++) off += sizes[j];
        int A = sizes[h];
        int verb = (int)g.actions[nt * a.num_atns];
        used = nethack_head_used(verb, h);
        float* r = sg[wv] + off;
        if (used) {
            int act = (int)g.actions[nt * a.num_atns + h];
            float lse = g_ppo_lse[(size_t)nt * NUM_ATNS + h];
            const precision_t* lr = a.logits + logits_base + off; const precision_t* mr = a.action_mask + at_base + off;
            for (int j = 0; j < A; ++j) {
                float l = to_float(lr[j]); if (to_float(mr[j]) == 0.0f) l = -1e4f;
                float logp = l - lse; r[j] = logp; ent -= __expf(logp) * logp;
            }
            float d_logp = d_new_logp;
            if (h == 0) {
                float verb_mix_scale = 1.0f;
                nethack_verb_train_logp(a.action_mask + at_base + off, A, r[act], &verb_mix_scale);
                d_logp *= verb_mix_scale;
            }
            for (int j = 0; j < A; ++j) {
                float logp = r[j];
                float p = __expf(logp);
                r[j] = ((j == act ? 1.0f : 0.0f) - p) * d_logp + d_entropy_term * p * (-ent - logp);
            }
        } else for (int j = 0; j < A; ++j) r[j] = 0.0f;
    }
    __syncwarp();
    if (a.grad_out) for (int c = h; c <= a.A_total; c += 32) a.grad_out[logits_base + c] = from_float(sg[wv][c]);
    else for (int c = h; c < a.A_total; c += 32) a.grad_logits[at_base + c] = sg[wv][c];
    float total_entropy = 0.0f;
    for (int j = 0; j < NUM_ATNS; j++) {
        float v = __shfl_sync(0xffffffff, ent, j); int u = __shfl_sync(0xffffffff, used, j);
        if (u) total_entropy += v;
    }
    if (h == 0) {
        float thread_loss = (pg_loss + a.vf_coef * v_loss - ent_coef * total_entropy) * inv_NT;
        float* o = g_ppo_ps + (size_t)nt * LOSS_N;
        o[LOSS_PG] = pg_loss * inv_NT;
        o[LOSS_VF] = v_loss * inv_NT;
        o[LOSS_ENT] = total_entropy * inv_NT;
        o[LOSS_TOTAL] = thread_loss;
        o[LOSS_OLD_APPROX_KL] = (-logratio) * inv_NT;
        o[LOSS_APPROX_KL] = ((ratio - 1.0f) - logratio) * inv_NT;
        o[LOSS_CLIPFRAC] = (fabsf(ratio - 1.0f) > a.clip_coef ? 1.0f : 0.0f) * inv_NT;
        o[LOSS_IMP] = ratio * inv_NT;
    }
}
__global__ void ppo_loss_partials(float* __restrict__ ppo_partials, int total_elements) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x, tid = threadIdx.x;
    __shared__ float block_losses[LOSS_N][PPO_THREADS];
    for (int c = 0; c < LOSS_N; c++) block_losses[c][tid] = idx < total_elements ? g_ppo_ps[(size_t)idx * LOSS_N + c] : 0.0f;
    block_reduce_sum(&block_losses[0][0], &ppo_partials[blockIdx.x * LOSS_N], tid, PPO_THREADS, LOSS_N);
}
#endif

// Deterministic reduction of per-block PPO loss partials + count increment
__global__ void ppo_loss_reduce(
        float* __restrict__ losses_acc,
        const float* __restrict__ partials,
        int num_blocks) {
    int tid = threadIdx.x;
    float sum = 0.0f;
    for (int b = 0; b < num_blocks; b++) {
        sum += partials[b * LOSS_N + tid];
    }
    losses_acc[tid] += sum;
    if (tid == 0) {
        losses_acc[LOSS_N] += 1.0f;
    }
}

void ppo_loss_fwd_bwd(
        Prec& dec_out,    // (N, T, fused_cols) - fused logits+value from decoder
        Prec& logstd,     // continuous logstd or empty
        TrainGraph& graph,
        int* act_sizes, float* losses_acc,
        float clip_coef, float vf_clip_coef, float vf_coef, const float* ent_coef,
        PPOBufs& bufs, bool is_continuous,
        cudaStream_t stream) {
    int N = dec_out.shape[0], T = dec_out.shape[1], fused_cols = dec_out.shape[2];
    int A_total = fused_cols - 1;  // last column is value
    int total = N * T;
    int ppo_grid = (total + PPO_THREADS - 1) / PPO_THREADS;

    PPOGraphArgs graph_args = {
        .imp = graph.mb_imp.data,
        .actions = graph.mb_actions.data,
        .old_logprobs = graph.mb_logprobs.data,
        .advantages = graph.mb_advantages.data,
        .values = graph.mb_values.data,
        .returns = graph.mb_returns.data,
    };

    PPOKernelArgs args = {
        .grad_logits = bufs.grad_logits.data,
        .grad_logstd = is_continuous ? bufs.grad_logstd.data : NULL,
        .grad_values_pred = bufs.grad_values.data,
        .logits = dec_out.data,
        .logstd = is_continuous ? logstd.data : NULL,
        .values_pred = dec_out.data + A_total,
        .act_sizes = act_sizes,
        .action_mask = graph.mb_action_mask.data,
        .num_atns = NUM_ATNS,
        .clip_coef = clip_coef, .vf_clip_coef = vf_clip_coef,
        .vf_coef = vf_coef,
        .ent_coef = ent_coef,
        .T_seq = T, .A_total = A_total, .N = N,
        .is_continuous = is_continuous,
    };
#ifdef PUF_LOSS_WARP_OK
    if (puf_loss_warp() && !is_continuous) {
        assert(total <= PPO_PS_MAX);
        if (puf_dec_grad_fuse() && g_dec_grad_fused) { args.grad_out = g_dec_grad_fused; g_dec_grad_fused_on = true; }
        ppo_loss_compute_warp<<<(total * 32 + 255) / 256, 256, 0, stream>>>(args, graph_args);
        ppo_loss_partials<<<ppo_grid, PPO_THREADS, 0, stream>>>(bufs.ppo_partials.data, total);
    } else {
#endif
#if defined(PUF_PPO_ZERO) && defined(PUFFER_NETHACK)
    nethack_zero_unused<<<grid_size((long)N*T*A_total),BLOCK_SIZE,0,stream>>>(args.grad_logits,graph_args.actions,A_total,N*T);
#endif
    ppo_loss_compute<<<ppo_grid, PPO_THREADS, 0, stream>>>(
            bufs.ppo_partials.data, args, graph_args);
#ifdef PUF_LOSS_WARP_OK
    }
#endif
    ppo_loss_reduce<<<1, LOSS_N, 0, stream>>>(
        losses_acc, bufs.ppo_partials.data, ppo_grid);
}

// Puffer advantage (GAE + V-trace ρ/c clips). One thread per row.
// 16B segment I/O (H % ADV_VEC_WIDTH == 0). Bench: tests/bench_puff_advantage.cu
constexpr int ADV_VEC_WIDTH = 16 / (int)sizeof(precision_t);

// Wide load/store of one ADV_VEC_WIDTH segment into float regs.
__device__ __forceinline__ void adv_ld(const precision_t* p, float* o) {
    if constexpr (sizeof(precision_t) == sizeof(float)) {
        float4 v = *(const float4*)p;
        o[0] = v.x; o[1] = v.y; o[2] = v.z; o[3] = v.w;
    } else {
        uint4 u = *(const uint4*)p;
        auto* b = (const __nv_bfloat16*)&u;
        #pragma unroll
        for (int i = 0; i < 8; i++) o[i] = __bfloat162float(b[i]);
    }
}
__device__ __forceinline__ void adv_st(precision_t* p, const float* o) {
    if constexpr (sizeof(precision_t) == sizeof(float)) {
        *(float4*)p = make_float4(o[0], o[1], o[2], o[3]);
    } else {
        __nv_bfloat16 b[8];
        #pragma unroll
        for (int i = 0; i < 8; i++) b[i] = __float2bfloat16(o[i]);
        *(uint4*)p = *(const uint4*)b;
    }
}

// GAE / full truncated IS (V-trace ρ/c): ρ̄ on δ, c̄ on λ product.

// Same R_{t+1},D_{t+1} indexing as classic puffer_advantage.
__global__ void puff_advantage(const precision_t* values,
        const precision_t* rewards, const precision_t* dones,
        const precision_t* importance, precision_t* advantages,
        precision_t* returns,
        float gamma, float lambda, float rho_clip, float c_clip,
        int num_steps, int horizon) {
    int row = blockIdx.x * blockDim.x + threadIdx.x;
    if (row >= num_steps) return;
    int off = row * horizon;
    float lastlam = 0.f;
    float next_v = to_float(values[off + horizon - 1]);
    float next_d = to_float(dones[off + horizon - 1]);
    float next_r = to_float(rewards[off + horizon - 1]);

    for (int seg = horizon / ADV_VEC_WIDTH - 1; seg >= 0; seg--) {
        int base = off + seg * ADV_VEC_WIDTH;
        float v[ADV_VEC_WIDTH], r[ADV_VEC_WIDTH], d[ADV_VEC_WIDTH], imp[ADV_VEC_WIDTH];
        float adv[ADV_VEC_WIDTH] = {};
        float ret[ADV_VEC_WIDTH];
        adv_ld(values + base, v);
        adv_ld(rewards + base, r);
        adv_ld(dones + base, d);
        if (importance) {
            adv_ld(importance + base, imp);
        } else {
            #pragma unroll
            for (int i = 0; i < ADV_VEC_WIDTH; i++) {
                imp[i] = 1.f;
            }
        }
        // Last index H-1 left 0. First seg starts at width-2.
        int i0 = (seg + 1 == horizon / ADV_VEC_WIDTH) ? ADV_VEC_WIDTH - 2 : ADV_VEC_WIDTH - 1;
        #pragma unroll
        for (int i = i0; i >= 0; i--) {
            float nnt = 1.f - next_d;
            float rho_t = fminf(imp[i], rho_clip);
            float c_t = fminf(imp[i], c_clip);
            float delta = rho_t * (next_r + gamma * next_v * nnt - v[i]);
            lastlam = delta + gamma * lambda * c_t * lastlam * nnt;
            adv[i] = lastlam;
            next_v = v[i]; next_d = d[i]; next_r = r[i];
        }
        #pragma unroll
        for (int i = 0; i < ADV_VEC_WIDTH; i++) {
            ret[i] = v[i] + adv[i];
        }
        adv_st(advantages + base, adv);
        adv_st(returns + base, ret);
    }
}

/* puff_advantage with a warp per row and C = horizon/32 steps per lane. Each lane composes its steps' affine maps
   (L_t = delta_t + a_t L_{t+1}), a suffix scan over lanes gives each lane its incoming L, then the lane reruns its steps with the
   original per-step formula. Same recurrence; the incoming values come from composed maps (rounding-level). All loads precede
   the writes (returns may alias values). */
template<int C>
__global__ void __launch_bounds__(256) puff_advantage_warp(const precision_t* values, const precision_t* rewards, const precision_t* dones,
        const precision_t* importance, precision_t* advantages, precision_t* returns,
        float gamma, float lambda, float rho_clip, float c_clip, int num_steps, int horizon) {
    int row = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x % 32;
    if (row >= num_steps) return;
    int base = row * horizon + lane * C;
    float v[C], r[C], d[C], imp[C];
    #pragma unroll
    for (int s0 = 0; s0 < C; s0 += ADV_VEC_WIDTH) {
        adv_ld(values + base + s0, v + s0); adv_ld(rewards + base + s0, r + s0); adv_ld(dones + base + s0, d + s0);
        if (importance) adv_ld(importance + base + s0, imp + s0);
        else {
            #pragma unroll
            for (int i = 0; i < ADV_VEC_WIDTH; i++) imp[s0 + i] = 1.f;
        }
    }
    float nv = __shfl_down_sync(0xffffffff, v[0], 1), nr = __shfl_down_sync(0xffffffff, r[0], 1), nd = __shfl_down_sync(0xffffffff, d[0], 1);
    __syncwarp();
    float a[C], dl[C];
    #pragma unroll
    for (int i = C - 1; i >= 0; i--) {
        float next_v = i == C - 1 ? nv : v[i + 1], next_r = i == C - 1 ? nr : r[i + 1], next_d = i == C - 1 ? nd : d[i + 1];
        bool last = lane == 31 && i == C - 1;
        float nnt = 1.f - next_d, rho_t = fminf(imp[i], rho_clip), c_t = fminf(imp[i], c_clip);
        dl[i] = last ? 0.f : rho_t * (next_r + gamma * next_v * nnt - v[i]);
        a[i] = last ? 0.f : gamma * lambda * c_t * nnt;
    }
    float A = 1.f, Bc = 0.f;
    #pragma unroll
    for (int i = C - 1; i >= 0; i--) { Bc = dl[i] + a[i] * Bc; A = a[i] * A; }
    for (int o = 1; o < 32; o <<= 1) { /* suffix composition: G_j = F_j o G_{j+o} */
        float A2 = __shfl_down_sync(0xffffffff, A, o), B2 = __shfl_down_sync(0xffffffff, Bc, o);
        if (lane + o < 32) { Bc = A * B2 + Bc; A = A * A2; }
    }
    float lin = __shfl_down_sync(0xffffffff, Bc, 1);
    float lastlam = lane == 31 ? 0.f : lin, adv[C], ret[C];
    #pragma unroll
    for (int i = C - 1; i >= 0; i--) {
        float next_v = i == C - 1 ? nv : v[i + 1], next_r = i == C - 1 ? nr : r[i + 1], next_d = i == C - 1 ? nd : d[i + 1];
        if (lane == 31 && i == C - 1) { adv[i] = 0.f; continue; }
        float nnt = 1.f - next_d, rho_t = fminf(imp[i], rho_clip), c_t = fminf(imp[i], c_clip);
        float delta = rho_t * (next_r + gamma * next_v * nnt - v[i]);
        lastlam = delta + gamma * lambda * c_t * lastlam * nnt;
        adv[i] = lastlam;
    }
    #pragma unroll
    for (int i = 0; i < C; i++) ret[i] = v[i] + adv[i];
    #pragma unroll
    for (int s0 = 0; s0 < C; s0 += ADV_VEC_WIDTH) { adv_st(advantages + base + s0, adv + s0); adv_st(returns + base + s0, ret + s0); }
}

