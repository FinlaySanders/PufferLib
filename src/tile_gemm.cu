// CUTLASS 2.x (sm80 mainloop) tile GEMMs behind tile_gemm.h. Compiled once to tile_gemm.o (needs --expt-relaxed-constexpr and the CUTLASS
// include dir); the trainer links the object so its own build never sees CUTLASS.
#include "tile_gemm.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>
#include "cutlass/cutlass.h"
#include "cutlass/gemm/device/gemm.h"
#include "cutlass/epilogue/thread/linear_combination.h"
#include "cutlass/epilogue/thread/linear_combination_relu.h"
namespace tiles {
using bf = cutlass::bfloat16_t;
using RM = cutlass::layout::RowMajor; using CM = cutlass::layout::ColumnMajor;
/* tiles: 0 = 128x128x32 s3, 1 = 128x64x32 s4, 2 = 64x128x32 s4, 3 = 64x64x32 s6 (all 48 KB smem, 2 CTAs per SM) */
static const int TM[4] = {128, 128, 64, 64}, TN[4] = {128, 64, 128, 64};
template <int T> struct Shape;
template <> struct Shape<0> { using TB = cutlass::gemm::GemmShape<128, 128, 32>; using W = cutlass::gemm::GemmShape<64, 64, 32>; static const int S = 3; };
template <> struct Shape<1> { using TB = cutlass::gemm::GemmShape<128, 64, 32>; using W = cutlass::gemm::GemmShape<64, 32, 32>; static const int S = 4; };
template <> struct Shape<2> { using TB = cutlass::gemm::GemmShape<64, 128, 32>; using W = cutlass::gemm::GemmShape<32, 64, 32>; static const int S = 4; };
template <> struct Shape<3> { using TB = cutlass::gemm::GemmShape<64, 64, 32>; using W = cutlass::gemm::GemmShape<32, 32, 32>; static const int S = 6; };
template <bool RELU, int EV> struct Epi { using Op = cutlass::epilogue::thread::LinearCombination<bf, EV, float, float>; };
template <int EV> struct Epi<true, EV> { using Op = cutlass::epilogue::thread::LinearCombinationRelu<bf, EV, float, float>; };
template <typename LA, typename LB, int T, bool SK, int AL, bool RELU, int SW>
using G = cutlass::gemm::device::Gemm<bf, LA, bf, LB, bf, RM, float, cutlass::arch::OpClassTensorOp, cutlass::arch::Sm80,
    typename Shape<T>::TB, typename Shape<T>::W, cutlass::gemm::GemmShape<16, 8, 16>, typename Epi<RELU, AL>::Op,
    cutlass::gemm::threadblock::GemmIdentityThreadblockSwizzle<SW>, Shape<T>::S, AL, AL, SK>;

template <typename LA, typename LB, int T, bool SK>
using G32 = cutlass::gemm::device::Gemm<bf, LA, bf, LB, float, RM, float, cutlass::arch::OpClassTensorOp, cutlass::arch::Sm80,
    typename Shape<T>::TB, typename Shape<T>::W, cutlass::gemm::GemmShape<16, 8, 16>, cutlass::epilogue::thread::LinearCombination<float, 4, float, float>,
    cutlass::gemm::threadblock::GemmIdentityThreadblockSwizzle<1>, Shape<T>::S, 8, 8, SK>;
/* upper-triangle tile schedule for symmetric outputs: linear block b -> tile (j, m) with j <= m; the lower triangle is mirrored afterwards */
struct TriSwizzle {
    CUTLASS_HOST_DEVICE TriSwizzle() {}
    CUTLASS_HOST_DEVICE static cutlass::gemm::GemmCoord get_tiled_shape(cutlass::gemm::GemmCoord p, cutlass::gemm::GemmCoord t, int k) {
        return cutlass::gemm::GemmCoord((p.m() + t.m() - 1) / t.m(), (p.n() + t.n() - 1) / t.n(), k); }
    CUTLASS_HOST_DEVICE static dim3 get_grid_shape(cutlass::gemm::GemmCoord ts) { int t = ts.m() > ts.n() ? ts.m() : ts.n(); return dim3(t * (t + 1) / 2, 1, ts.k()); }
    CUTLASS_HOST_DEVICE static int get_log_tile(cutlass::gemm::GemmCoord) { return 0; }
    CUTLASS_DEVICE static cutlass::gemm::GemmCoord get_tile_offset(int) {
        int b = cutlass::gemm::threadblock::RematerializeBlockIdxX(), m = (int)((sqrtf(8.f * b + 1.f) - 1.f) * 0.5f);
        while (m * (m + 1) / 2 > b) m--;
        while ((m + 1) * (m + 2) / 2 <= b) m++;
        return cutlass::gemm::GemmCoord(b - m * (m + 1) / 2, m, cutlass::gemm::threadblock::RematerializeBlockIdxZ()); }
    CUTLASS_DEVICE static cutlass::gemm::GemmCoord get_tile_offset(cutlass::gemm::GemmCoord) { return get_tile_offset(0); }
};
template <typename LA, typename LB, int T, bool SK>
using GT = cutlass::gemm::device::Gemm<bf, LA, bf, LB, bf, RM, float, cutlass::arch::OpClassTensorOp, cutlass::arch::Sm80,
    typename Shape<T>::TB, typename Shape<T>::W, cutlass::gemm::GemmShape<16, 8, 16>, cutlass::epilogue::thread::LinearCombination<bf, 8, float, float>,
    TriSwizzle, Shape<T>::S, 8, 8, SK>;
__global__ void mirror_lower(bf* d, int n, int ld) { /* lower tile (by, bx) <- transpose of upper tile (bx, by): 64x64 per 256-thread block, 16 B global
    accesses on both sides, smem rows padded to 33 words so the stores and the transposed reads stay (nearly) conflict-free */
    __shared__ __align__(16) bf t[64][66];
    int bx = blockIdx.x, by = blockIdx.y; if (bx > by) return;
    int r0 = bx * 64, c0 = by * 64;
    for (int k = threadIdx.x; k < 512; k += 256) { int rr = k >> 3, cc = (k & 7) * 8, r = r0 + rr, c = c0 + cc;
        if (r >= n) continue;
        if (c + 8 <= n) { uint4 v = *(const uint4*)(d + (size_t)r * ld + c); unsigned* w = (unsigned*)&t[rr][cc]; unsigned* vw = (unsigned*)&v;
            w[0] = vw[0]; w[1] = vw[1]; w[2] = vw[2]; w[3] = vw[3]; }
        else for (int e = 0; e < 8; e++) if (c + e < n) t[rr][cc + e] = d[(size_t)r * ld + c + e]; }
    __syncthreads();
    for (int k = threadIdx.x; k < 512; k += 256) { int ii = k >> 3, jj = (k & 7) * 8, i = c0 + ii, j = r0 + jj; /* lower (i, j) <- upper (j, i) */
        if (i >= n || j >= i) continue;
        __align__(16) bf v[8];
        #pragma unroll
        for (int e = 0; e < 8; e++) v[e] = t[jj + e][ii];
        if (j + 7 < i && j + 8 <= n) *(uint4*)(d + (size_t)i * ld + j) = *(const uint4*)v;
        else for (int e = 0; e < 8; e++) if (j + e < i && j + e < n) d[(size_t)i * ld + j + e] = v[e]; }
}
static int g_sym = -1;
void set_sym(int on) { g_sym = on; }
static bool sym_on() { if (g_sym < 0) { g_sym = getenv("PUF_TILE_SYM") ? atoi(getenv("PUF_TILE_SYM")) : 1; if (g_sym > 0) fprintf(stderr, "TILE_SYM on: symmetric products on upper-triangle tiles\n"); } return g_sym > 0; }
struct Ws { cudaStream_t s; void* p; };
static std::vector<Ws> g_ws; static std::mutex g_mu; static const size_t WS_BYTES = 256 << 10; static const int POOL = 48;
static char* g_pool = NULL; static int g_pool_used = 0;
void init() { /* one split-K semaphore workspace per stream, carved from a pool allocated before any graph capture (learner GEMMs are captured) */
    std::lock_guard<std::mutex> g(g_mu);
    if (!g_pool) { void* p = NULL; if (cudaMalloc(&p, WS_BYTES * POOL) == cudaSuccess) { cudaMemset(p, 0, WS_BYTES * POOL); g_pool = (char*)p; } }
}
static void* workspace(cudaStream_t s) {
    std::lock_guard<std::mutex> g(g_mu);
    for (auto& w : g_ws) if (w.s == s) return w.p;
    if (g_pool && g_pool_used < POOL) { void* p = g_pool + (size_t)g_pool_used++ * WS_BYTES; g_ws.push_back({s, p}); return p; }
    cudaStreamCaptureStatus st = cudaStreamCaptureStatusNone; cudaStreamIsCapturing(s, &st);
    if (st != cudaStreamCaptureStatusNone) return NULL; /* no cudaMalloc inside a capture: caller falls back this once */
    void* p = NULL; if (cudaMalloc(&p, WS_BYTES) != cudaSuccess) return NULL;
    g_ws.push_back({s, p}); return p;
}
bool enabled() { static int e = getenv("PUF_TILES") ? atoi(getenv("PUF_TILES")) : 1; return e != 0; }

struct GKey { int M, N, K, splits, lda, ldb, ldc, ldd; cudaStream_t s; bool operator==(const GKey& o) const { return M == o.M && N == o.N && K == o.K && splits == o.splits && lda == o.lda && ldb == o.ldb && ldc == o.ldc && ldd == o.ldd && s == o.s; } };
template <typename Gm> static bool launch(const Op& op, int splits, cudaStream_t stream) {
    const bf* C = (const bf*)(op.bias ? op.bias : op.C); int ldc = op.bias ? 0 : op.ldc; float beta = op.bias ? 1.f : op.beta;
    if (!op.bias && op.beta == 0.f) { C = (const bf*)op.D; ldc = op.ldd; }
    typename Gm::Arguments args({op.M, op.N, op.K}, {(const bf*)op.A, op.lda}, {(const bf*)op.B, op.ldb}, {C, ldc}, {(bf*)op.D, op.ldd},
        {op.alpha, beta}, splits);
    static std::mutex mu; static std::vector<std::pair<GKey, Gm*>> cache; /* one initialised operator per shape and stream: update + run per call, no workspace memset */
    GKey key = {op.M, op.N, op.K, splits, op.lda, op.ldb, ldc, op.ldd, stream};
    Gm* g = NULL; { std::lock_guard<std::mutex> lk(mu); for (auto& e : cache) if (e.first == key) { g = e.second; break; } }
    if (!g) {
        Gm* ng = new Gm;
        if (ng->can_implement(args) != cutlass::Status::kSuccess) { delete ng; return false; }
        void* ws = NULL;
        if (Gm::get_workspace_size(args)) { if (Gm::get_workspace_size(args) > WS_BYTES) { delete ng; return false; } ws = workspace(stream); if (!ws) { delete ng; return false; } }
        if (ng->initialize(args, ws, stream) != cutlass::Status::kSuccess) { delete ng; return false; } /* zeroes the semaphores once; the kernel resets them */
        std::lock_guard<std::mutex> lk(mu); cache.push_back({key, ng}); g = ng;
    } else {
        void* ws = Gm::get_workspace_size(args) ? workspace(stream) : NULL;
        if (g->update(args, ws) != cutlass::Status::kSuccess) return false;
    }
    return g->run(stream) == cutlass::Status::kSuccess;
}
template <typename Gm> static bool launch32(const Op& op, int splits, cudaStream_t stream) {
    Gm g; const float* C = op.beta == 0.f ? (const float*)op.D : (const float*)op.C; int ldc = op.beta == 0.f ? op.ldd : op.ldc;
    typename Gm::Arguments args({op.M, op.N, op.K}, {(const bf*)op.A, op.lda}, {(const bf*)op.B, op.ldb}, {C, ldc}, {(float*)op.D, op.ldd}, {op.alpha, op.beta}, splits);
    if (g.can_implement(args) != cutlass::Status::kSuccess) return false;
    void* ws = NULL;
    if (Gm::get_workspace_size(args)) { if (Gm::get_workspace_size(args) > WS_BYTES) return false; ws = workspace(stream); if (!ws) return false; }
    return g(args, ws, stream) == cutlass::Status::kSuccess;
}
template <typename LA, typename LB> static bool run_tri(int tile, int splits, const Op& op, cudaStream_t s) {
    bool sk = splits > 1, ok;
    switch (tile) {
        case 0: ok = sk ? launch<GT<LA, LB, 0, true>>(op, splits, s) : launch<GT<LA, LB, 0, false>>(op, 1, s); break;
        case 1: ok = sk ? launch<GT<LA, LB, 1, true>>(op, splits, s) : launch<GT<LA, LB, 1, false>>(op, 1, s); break;
        case 2: ok = sk ? launch<GT<LA, LB, 2, true>>(op, splits, s) : launch<GT<LA, LB, 2, false>>(op, 1, s); break;
        default: ok = sk ? launch<GT<LA, LB, 3, true>>(op, splits, s) : launch<GT<LA, LB, 3, false>>(op, 1, s);
    }
    if (ok) mirror_lower<<<dim3((op.N + 63) / 64, (op.M + 63) / 64), 256, 0, s>>>((bf*)op.D, op.M, op.ldd);
    return ok;
}
template <typename LA, typename LB> static bool run_tile32(int tile, int splits, const Op& op, cudaStream_t s) {
    bool sk = splits > 1;
    switch (tile) {
        case 0: return sk ? launch32<G32<LA, LB, 0, true>>(op, splits, s) : launch32<G32<LA, LB, 0, false>>(op, 1, s);
        case 1: return sk ? launch32<G32<LA, LB, 1, true>>(op, splits, s) : launch32<G32<LA, LB, 1, false>>(op, 1, s);
        case 2: return sk ? launch32<G32<LA, LB, 2, true>>(op, splits, s) : launch32<G32<LA, LB, 2, false>>(op, 1, s);
        default: return sk ? launch32<G32<LA, LB, 3, true>>(op, splits, s) : launch32<G32<LA, LB, 3, false>>(op, 1, s);
    }
}
template <typename LA, typename LB, int AL, bool RELU, int SW> static bool run_tile(int tile, int splits, const Op& op, cudaStream_t s) {
    bool sk = splits > 1;
    switch (tile) {
        case 0: return sk ? launch<G<LA, LB, 0, true, AL, RELU, SW>>(op, splits, s) : launch<G<LA, LB, 0, false, AL, RELU, SW>>(op, 1, s);
        case 1: return sk ? launch<G<LA, LB, 1, true, AL, RELU, SW>>(op, splits, s) : launch<G<LA, LB, 1, false, AL, RELU, SW>>(op, 1, s);
        case 2: return sk ? launch<G<LA, LB, 2, true, AL, RELU, SW>>(op, splits, s) : launch<G<LA, LB, 2, false, AL, RELU, SW>>(op, 1, s);
        default: return sk ? launch<G<LA, LB, 3, true, AL, RELU, SW>>(op, splits, s) : launch<G<LA, LB, 3, false, AL, RELU, SW>>(op, 1, s);
    }
}
/* relu only without split-K (its shapes have K <= 1698) and swizzle 1; swizzle 8 only for tile 1 aligned (the h512 dX shape) */
template <typename LA, typename LB> static bool run_layout(int tile, int splits, int al, bool relu, int sw, const Op& op, cudaStream_t s) {
    if (relu) return al == 8 ? run_tile<LA, LB, 8, true, 1>(tile, 1, op, s) : run_tile<LA, LB, 2, true, 1>(tile, 1, op, s);
    if (sw == 8 && al == 8 && tile == 1) return run_tile<LA, LB, 8, false, 8>(tile, splits, op, s);
    return al == 8 ? run_tile<LA, LB, 8, false, 1>(tile, splits, op, s) : run_tile<LA, LB, 2, false, 1>(tile, splits, op, s);
}

struct Pick { int tile, splits, sw; };
struct Known { int opa, opb, M, N, K; Pick p; };
/* measured picks (experiments/gemm-gate-20261026, gate.txt/gate3.txt); everything else goes through the heuristic */
static const Known kKnown[] = {
    {1, 0, 1024, 1024, 3072, {2, 1, 1}}, {1, 0, 3072, 1024, 4096, {1, 1, 1}}, {0, 1, 4096, 3072, 1024, {0, 1, 1}}, {0, 0, 4096, 1024, 3072, {0, 1, 1}},
    {1, 0, 1536, 512, 32768, {1, 8, 1}}, {0, 1, 32768, 1536, 512, {0, 1, 1}}, {0, 0, 32768, 512, 1536, {1, 1, 8}}, {1, 0, 512, 512, 1536, {3, 2, 1}},
    {1, 0, 1024, 1698, 4096, {1, 4, 1}}, {0, 1, 1024, 1024, 1698, {0, 2, 1}}, {0, 0, 4096, 1698, 1024, {0, 2, 1}}, {1, 0, 512, 1698, 32768, {1, 8, 1}},
    {0, 1, 4096, 1024, 1698, {0, 1, 1}}, {0, 0, 3072, 1024, 1024, {2, 1, 1}}};
static Pick heuristic(int M, int N, int K) {
    /* fill whole waves of 256 CTA slots (2 per SM x 128); larger tiles preferred; serial split-K costs a little per extra slice */
    static const double teff[4] = {1.0, 0.93, 0.93, 0.85}; Pick best = {3, 1, 1}; double bs = -1;
    for (int t = 0; t < 4; t++) for (int sp = 1; sp <= 8; sp *= 2) {
        if (sp > 1 && K / sp < 256) break;
        long n = (long)((M + TM[t] - 1) / TM[t]) * ((N + TN[t] - 1) / TN[t]) * sp; long waves = (n + 255) / 256;
        double eff = (double)n / (waves * 256), s = eff * teff[t] * (1 - 0.04 * (sp - 1));
        if (n < 128) s *= (double)n / 128; /* under one wave even a perfect fit leaves SMs idle */
        if (s > bs) { bs = s; best = {t, sp, 1}; }
    }
    return best;
}
struct Plan { int opa, opb, M, N, K, al; bool relu; Pick p; };
static std::vector<Plan> g_plans;
static Pick pinned(int opa, int opb, int M, int N, int K, bool* ok) {
    *ok = false; const char* e = getenv("PUF_TILE_PICK"); if (!e) return {};
    char key[64]; snprintf(key, sizeof key, "%d,%d,%d,%d,%d:", opa, opb, M, N, K); const char* s = strstr(e, key);
    if (!s) return {}; Pick p = {0, 1, 1}; if (sscanf(s + strlen(key), "%d,%d", &p.tile, &p.splits) >= 1) *ok = true; return p;
}
static const Plan& plan(const Op& op) {
    std::lock_guard<std::mutex> g(g_mu);
    int al = (op.lda % 8 || op.ldb % 8 || (!op.cf32 && (op.ldd % 8 || (op.ldc % 8 && op.beta != 0.f))) || (op.bias && op.N % 8)) ? 2 : 8;
    for (auto& p : g_plans) if (p.opa == op.opa && p.opb == op.opb && p.M == op.M && p.N == op.N && p.K == op.K && p.relu == op.relu && p.al == al) return p;
    Plan p = {op.opa, op.opb, op.M, op.N, op.K, al, op.relu, heuristic(op.M, op.N, op.K)}; const char* src = "heuristic";
    for (auto& k : kKnown) if (k.opa == op.opa && k.opb == op.opb && k.M == op.M && k.N == op.N && k.K == op.K) { p.p = k.p; src = "table"; }
    bool ok; Pick pin = pinned(op.opa, op.opb, op.M, op.N, op.K, &ok); if (ok) { p.p = pin; src = "pinned"; }
    if (op.relu) p.p.splits = 1;
    if (getenv("PUF_TILE_LOG")) fprintf(stderr, "TILE_PLAN opa=%d opb=%d M=%d N=%d K=%d align=%d relu=%d -> %dx%d splits=%d swizzle=%d (%s)\n",
        op.opa, op.opb, op.M, op.N, op.K, al, (int)op.relu, TM[p.p.tile], TN[p.p.tile], p.p.splits, p.p.sw, src);
    g_plans.push_back(p); return g_plans.back();
}
static thread_local int g_plan_rows = 0;
void plan_rows(int m) { g_plan_rows = m; }
bool gemm(const Op& op, cudaStream_t stream) {
    if (!enabled() || op.M <= 0 || op.N <= 0 || op.K <= 0) return false;
    if (op.lda % 2 || op.ldb % 2 || op.K % 2 || (!op.cf32 && (op.ldd % 2 || (op.beta != 0.f && op.ldc % 2)))) return false;
    if (2.0 * op.M * op.N * op.K < 256e6) return false; /* tiny GEMMs: launch-bound either way, cuBLAS keeps them */
    { long nt = (long)((op.M + 63) / 64) * ((op.N + 63) / 64); if (nt < 16 && op.K > 8192) return false; } /* skinny outputs with a huge K: cuBLAS's parallel split-K wins (16x36xK=262144 took 792 us on 8 serial slices) */
    if (op.opb == 1 && op.ldb % 8) return false; /* K misaligned on both operands (the 1698-wide K shapes): 4-byte loads lose 7-37% to cuBLAS */
    if (((uintptr_t)op.A | (uintptr_t)op.B | (uintptr_t)op.D | (uintptr_t)op.C | (uintptr_t)op.bias) & 15) return false;
    Op q = op; if (g_plan_rows > 0) q.M = g_plan_rows;
    const Plan& p = plan(q); int t = p.p.tile, sp = p.p.splits, sw = p.p.sw;
    static int maxk = getenv("PUF_TILE_MAXK") ? atoi(getenv("PUF_TILE_MAXK")) : 0; /* cap on K per CTA (short CTAs let forwards in sooner); 0 = off */
    if (maxk && !op.relu) while (sp < 32 && op.K / sp > maxk && op.K / (sp * 2) >= 256) sp *= 2;
    if (sym_on() && (op.A == op.B || op.sym) && op.M == op.N && !op.relu && !op.cf32) { /* triangle schedule: square 64x64 tiles, split-K to fill ~2 CTAs per SM */
        if (op.M >= 1024 && op.K >= 512) { t = 0; sp = 2; } /* 128x128 k2 beat 64x64 by 0.8% on the nethack.ini bench (symsweep.txt) */
        else { t = 3; long nt = (op.M + 63) / 64, tri = nt * (nt + 1) / 2; sp = 1;
            while (sp < 8 && tri * sp < 128 && op.K / (sp * 2) >= 256) sp *= 2; } /* one CTA per SM is enough: total work, not latency, is what the learner pays */
        static const char* sc = getenv("PUF_TILE_SYM_CFG"); int st_, ss_; if (sc && sscanf(sc, "%d,%d", &st_, &ss_) == 2 && (st_ == 0 || st_ == 3)) { t = st_; sp = ss_; } }
    bool ok;
    bool sym = sym_on() && op.M == op.N && !op.relu && !op.cf32 && p.al == 8 && (op.sym ? op.opa == 0 && op.opb == 0 && op.K == op.M :
        op.A == op.B && op.lda == op.ldb && (op.beta == 0.f || (op.C == op.A && op.ldc == op.lda)) &&
        ((op.opa == 1 && op.opb == 0) || (op.opa == 0 && op.opb == 0 && op.K == op.M))); /* X^T X, G.G (+ beta G) with G symmetric, or a declared symmetric product */
    if (op.cf32) { if (op.opa != 1 || op.opb != 0 || p.al != 8 || op.relu || op.ldd % 4 || (op.beta != 0.f && op.ldc % 4)) return false; ok = run_tile32<CM, RM>(t, sp, op, stream); }
    else if (sym && op.opa == 1) ok = run_tri<CM, RM>(t, sp, op, stream);
    else if (sym) ok = run_tri<RM, RM>(t, sp, op, stream);
    else if (op.opa == 1 && op.opb == 0) ok = run_layout<CM, RM>(t, sp, p.al, op.relu, sw, op, stream);
    else if (op.opa == 0 && op.opb == 1) ok = run_layout<RM, CM>(t, sp, p.al, op.relu, sw, op, stream);
    else if (op.opa == 0 && op.opb == 0) ok = run_layout<RM, RM>(t, sp, p.al, op.relu, sw, op, stream);
    else return false;
    if (!ok && getenv("PUF_TILE_LOG")) fprintf(stderr, "TILE_FALLBACK opa=%d opb=%d M=%d N=%d K=%d\n", op.opa, op.opb, op.M, op.N, op.K);
    return ok;
}
}
