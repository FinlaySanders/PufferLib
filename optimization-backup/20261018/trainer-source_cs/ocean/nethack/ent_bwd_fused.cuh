// NH_ENT_BWD_FUSED: the entity-MLP backward of one stream (inventory / monster / item / spell) in one pass over the saved h1 and v:
// pool routing + relu masks, dW2 = dv^T h1, dh1 = dv W2, dW1 = dh1^T x, dx = dh1 W1 and both bias grads. dv and dh1 live only in
// shared memory. Rounding points match the unfused chain (dv, dh1, dx and the grads are bf16 of fp32 sums); the summation order
// differs, so results are rounding-level close, and deterministic: fixed tiling, per-block fp32 partials, fixed-order reduce.
#include <mma.h>

namespace nhebf {
constexpr int R = 32, H = 64, IN = 16, THREADS = 256, GMAX = 512;
constexpr int HL = H + 8, XL = IN + 8, SL = H + 4, DL = IN + 4; /* padded shared-memory rows: no bank conflicts in the wmma tiles */
constexpr int NPART = H * H + H * IN + 2 * H;
constexpr int SMEM = (H * HL + H * XL + R * HL * 3 + R * XL) * 2 + R * SL * 4;
}
__device__ __align__(256) float g_nh_ebf_part[nhebf::GMAX * nhebf::NPART];
__device__ __align__(256) precision_t g_nh_ebf_scratch[4096 * 55 * 16 + 8192]; /* NH_ENT_BWD_CHECK outputs: dx | dW2 dW1 db2 db1 */
__device__ float g_nh_ebf_stats[4][5][4]; /* NH_ENT_BWD_CHECK: [stream][dW2 dW1 db2 db1 dx][sum ref^2, sum diff^2, max |ref|, max |diff|] */

template<int N, int PAD, int OFF>
__global__ void __launch_bounds__(256) nh_ent_bwd_fused_kernel(
        const precision_t* __restrict__ h1g, const precision_t* __restrict__ vg, const precision_t* __restrict__ xg,
        const precision_t* __restrict__ w1g, const precision_t* __restrict__ w2g,
        const precision_t* __restrict__ gc, const float* __restrict__ amax, const float* __restrict__ vid, float eps,
        int64_t M, precision_t* __restrict__ dxg) {
    using namespace nvcuda; using namespace nhebf;
    extern __shared__ __align__(128) unsigned char smem[];
    precision_t* w2 = (precision_t*)smem;
    precision_t* w1 = w2 + H * HL;
    precision_t* h1 = w1 + H * XL;
    precision_t* dv = h1 + R * HL;
    precision_t* dh = dv + R * HL;
    precision_t* x = dh + R * HL;
    float* st = (float*)(x + R * XL);
    /* elementwise ownership: thread t holds row r = t / 8, features c..c+7 */
    int t = threadIdx.x, warp = t / 32, r = t / 8, c = (t % 8) * 8;
    for (int i = t; i < H * H / 8; i += THREADS) *(uint4*)(w2 + (i / 8) * HL + (i % 8) * 8) = ((const uint4*)w2g)[i];
    for (int i = t; i < H * IN / 8; i += THREADS) *(uint4*)(w1 + (i / 2) * XL + (i % 2) * 8) = ((const uint4*)w1g)[i];
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc2[2], acc1;
    wmma::fill_fragment(acc2[0], 0.0f); wmma::fill_fragment(acc2[1], 0.0f); wmma::fill_fragment(acc1, 0.0f);
    float db2[8], db1[8];
    for (int j = 0; j < 8; j++) db2[j] = db1[j] = 0.0f;
    int ntiles = (int)((M + R - 1) / R), Mi = (int)M;
    uint4 hn, vn, xn, gsn, gmn; float4 a0n, a1n; float idn; int kn;
    auto fetch = [&](int tile) { /* the next tile's rows and their pooling inputs, into registers */
        int row = tile * R + r;
        hn = vn = gsn = gmn = make_uint4(0, 0, 0, 0); a0n = a1n = make_float4(0, 0, 0, 0); idn = 0.0f; kn = -1;
        if (tile < ntiles && row < Mi) {
            hn = *(const uint4*)(h1g + (int64_t)row * H + c); vn = *(const uint4*)(vg + (int64_t)row * H + c);
            int b = row / N; kn = row - b * N; idn = vid[row];
            const unsigned* gp = (const unsigned*)(gc + (int64_t)b * NH_CONCAT + OFF + c);
            gsn = make_uint4(gp[0], gp[1], gp[2], gp[3]); gmn = make_uint4(gp[32], gp[33], gp[34], gp[35]);
            a0n = *(const float4*)(amax + (int64_t)b * 64 + c); a1n = *(const float4*)(amax + (int64_t)b * 64 + c + 4);
        }
        xn = make_uint4(0, 0, 0, 0);
        if (t < R * IN / 8) { int xr = tile * R + t / 2; if (tile < ntiles && xr < Mi) xn = *(const uint4*)(xg + (int64_t)xr * IN + (t % 2) * 8); }
    };
    fetch(blockIdx.x);
    for (int tile = blockIdx.x; tile < ntiles; tile += gridDim.x) {
        uint4 hc = hn, vc = vn, xc = xn, gsc = gsn, gmc = gmn; float4 a0 = a0n, a1 = a1n; float id = idn; int kc = kn;
        __syncthreads();
        if (t < R * IN / 8) *(uint4*)(x + (t / 2) * XL + (t % 2) * 8) = xc;
        *(uint4*)(h1 + r * HL + c) = hc;
        fetch(tile + gridDim.x);
        {
            const precision_t* vp = (const precision_t*)&vc; precision_t out[8];
            const __nv_bfloat162* gs = (const __nv_bfloat162*)&gsc; const __nv_bfloat162* gm = (const __nv_bfloat162*)&gmc;
            float am[8] = {a0.x, a0.y, a0.z, a0.w, a1.x, a1.y, a1.z, a1.w};
            int bad = kc < 0 || (PAD >= 0 ? ((int)id == PAD) : (id < 0.0f));
            for (int j2 = 0; j2 < 4; j2++) {
                float2 sv = __bfloat1622float2(gs[j2]), mv = __bfloat1622float2(gm[j2]);
                float sx[2] = {sv.x, sv.y}, mx[2] = {mv.x, mv.y};
                for (int q = 0; q < 2; q++) {
                    int j = 2 * j2 + q;
                    float g = 0.0f;
                    if (!bad) { g = eps * sx[q]; if ((int)am[j] == kc) g += mx[q]; }
                    g = to_float(from_float(g));
                    g = to_float(vp[j]) > 0.0f ? g : 0.0f;
                    out[j] = from_float(g); db2[j] += g;
                }
            }
            *(uint4*)(dv + r * HL + c) = *(uint4*)out;
        }
        __syncthreads();
        for (int q = 0; q < 2; q++) {
            int tt = warp * 2 + q, ti = tt / 4, tj = tt % 4;
            for (int k = 0; k < R / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::col_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, dv + k * 16 * HL + ti * 16, HL);
                wmma::load_matrix_sync(bm, h1 + k * 16 * HL + tj * 16, HL);
                wmma::mma_sync(acc2[q], a, bm, acc2[q]);
            }
        }
        {
            int rr = warp / 4, jj = warp % 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, dv + rr * 16 * HL + k * 16, HL);
                wmma::load_matrix_sync(bm, w2 + k * 16 * HL + jj * 16, HL);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(st + rr * 16 * SL + jj * 16, cf, SL, wmma::mem_row_major);
        }
        __syncthreads();
        {
            const precision_t* hp = (const precision_t*)&hc; precision_t out[8];
            float4 s0 = *(const float4*)(st + r * SL + c), s1 = *(const float4*)(st + r * SL + c + 4);
            float sv[8] = {s0.x, s0.y, s0.z, s0.w, s1.x, s1.y, s1.z, s1.w};
            for (int j = 0; j < 8; j++) { float g = to_float(hp[j]) > 0.0f ? to_float(from_float(sv[j])) : 0.0f; out[j] = from_float(g); db1[j] += g; }
            *(uint4*)(dh + r * HL + c) = *(uint4*)out;
        }
        __syncthreads();
        if (warp < 4) {
            for (int k = 0; k < R / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::col_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, dh + k * 16 * HL + warp * 16, HL);
                wmma::load_matrix_sync(bm, x + k * 16 * XL, XL);
                wmma::mma_sync(acc1, a, bm, acc1);
            }
        } else if (warp < 4 + R / 16) {
            int rr = warp - 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, dh + rr * 16 * HL + k * 16, HL);
                wmma::load_matrix_sync(bm, w1 + k * 16 * XL, XL);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(st + rr * 16 * DL, cf, DL, wmma::mem_row_major);
        }
        __syncthreads();
        if (t < R * IN / 8) {
            int xr = tile * R + t / 2;
            if (xr < Mi) {
                precision_t out[8]; const float* sp = st + (t / 2) * DL + (t % 2) * 8;
                for (int j = 0; j < 8; j++) out[j] = from_float(sp[j]);
                *(uint4*)(dxg + (int64_t)xr * IN + (t % 2) * 8) = *(uint4*)out;
            }
        }
    }
    float* part = g_nh_ebf_part + (size_t)blockIdx.x * NPART;
    for (int q = 0; q < 2; q++) { int tt = warp * 2 + q; wmma::store_matrix_sync(part + (tt / 4) * 16 * H + (tt % 4) * 16, acc2[q], H, wmma::mem_row_major); }
    if (warp < 4) wmma::store_matrix_sync(part + H * H + warp * 16 * IN, acc1, IN, wmma::mem_row_major);
    __syncthreads();
    for (int j = 0; j < 8; j++) st[r * SL + c + j] = db2[j];
    __syncthreads();
    if (t < H) { float s2 = 0.0f; for (int i = 0; i < R; i++) s2 += st[i * SL + t]; part[H * H + H * IN + t] = s2; }
    __syncthreads();
    for (int j = 0; j < 8; j++) st[r * SL + c + j] = db1[j];
    __syncthreads();
    if (t < H) { float s1 = 0.0f; for (int i = 0; i < R; i++) s1 += st[i * SL + t]; part[H * H + H * IN + H + t] = s1; }
}

__global__ void nh_ent_bwd_reduce_kernel(int G, precision_t* __restrict__ dw2, precision_t* __restrict__ dw1,
        precision_t* __restrict__ db2, precision_t* __restrict__ db1) {
    using namespace nhebf;
    int e = blockIdx.x * blockDim.x + threadIdx.x;
    if (e >= NPART) return;
    float s = 0.0f;
    for (int b = 0; b < G; b++) s += g_nh_ebf_part[(size_t)b * NPART + e];
    if (e < H * H) dw2[e] = from_float(s);
    else if (e < H * H + H * IN) dw1[e - H * H] = from_float(s);
    else if (e < H * H + H * IN + H) db2[e - H * H - H * IN] = from_float(s);
    else db1[e - H * H - H * IN - H] = from_float(s);
}

__global__ void nh_ent_bwd_compare_kernel(const precision_t* __restrict__ ref, const precision_t* __restrict__ got, int64_t n, int stream, int which) {
    float s2 = 0.0f, d2 = 0.0f, mr = 0.0f, md = 0.0f;
    for (int64_t i = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (int64_t)gridDim.x * blockDim.x) {
        float a = to_float(ref[i]), b = to_float(got[i]);
        s2 += a * a; d2 += (a - b) * (a - b); mr = fmaxf(mr, fabsf(a)); md = fmaxf(md, fabsf(a - b));
    }
    float* o = g_nh_ebf_stats[stream][which];
    atomicAdd(o, s2); atomicAdd(o + 1, d2);
    atomicMax((int*)(o + 2), __float_as_int(mr)); atomicMax((int*)(o + 3), __float_as_int(md));
}

/* one entity stream; the grads and dx may be the real outputs or NH_ENT_BWD_CHECK scratch */
template<int N, int PAD, int OFF>
static void nh_ent_bwd_fused(const precision_t* h1, const precision_t* v, const precision_t* x, const precision_t* w1, const precision_t* w2,
        const precision_t* gc, const float* amax, const float* vid, float eps, int B,
        precision_t* dx, precision_t* dw1, precision_t* dw2, precision_t* db1, precision_t* db2, cudaStream_t stream) {
    using namespace nhebf;
    static_assert(SMEM <= 48 * 1024, "entity backward tile exceeds default shared memory");
    int64_t M = (int64_t)B * N, ntiles = (M + R - 1) / R;
    static int gcap = 0; /* one resident wave: the grid-stride loop then has no tail wave */
    if (!gcap) { int dev, sms, per; cudaGetDevice(&dev); cudaDeviceGetAttribute(&sms, cudaDevAttrMultiProcessorCount, dev);
        assert(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&per, nh_ent_bwd_fused_kernel<N, PAD, OFF>, THREADS, SMEM) == cudaSuccess);
        gcap = per * sms < GMAX ? per * sms : GMAX; }
    int G = (int)(ntiles < gcap ? ntiles : gcap);
    nh_ent_bwd_fused_kernel<N, PAD, OFF><<<G, THREADS, SMEM, stream>>>(h1, v, x, w1, w2, gc, amax, vid, eps, M, dx);
    nh_ent_bwd_reduce_kernel<<<(NPART + 255) / 256, 256, 0, stream>>>(G, dw2, dw1, db2, db1);
}

static int nh_ebf_mode() { static int m = getenv("NH_ENT_BWD_FUSED") ? atoi(getenv("NH_ENT_BWD_FUSED")) : 0; return m; }
static precision_t* g_nh_ebf_sc = NULL;
static void nh_ebf_init() { /* outside any capture: the check's scratch address; the check needs every weight grad on the main stream */
    if (nh_ebf_mode() != 2 || g_nh_ebf_sc) return;
    assert(cudaGetSymbolAddress((void**)&g_nh_ebf_sc, g_nh_ebf_scratch) == cudaSuccess);
    assert(getenv("NH_GRAD_PIPELINE") && atoi(getenv("NH_GRAD_PIPELINE")) == 0 && "NH_ENT_BWD_FUSED=2 compares in stream order: set NH_GRAD_PIPELINE=0");
}
/* mode 2 (check): the unfused chain already wrote the real grads; recompute fused into scratch and accumulate the differences */
template<int N, int PAD, int OFF>
static void nh_ent_bwd_check(int which, const precision_t* h1, const precision_t* v, const precision_t* x, const precision_t* w1, const precision_t* w2,
        const precision_t* gc, const float* amax, const float* vid, float eps, int B,
        const precision_t* dx, const precision_t* dw1, const precision_t* dw2, const precision_t* db1, const precision_t* db2, cudaStream_t stream) {
    using namespace nhebf;
    precision_t* sc = g_nh_ebf_sc; assert(sc && "nh_ebf_init before capture");
    int64_t M = (int64_t)B * N; assert(M * IN <= 4096 * 55 * 16);
    precision_t *sdx = sc, *sw2 = sc + 4096 * 55 * 16, *sw1 = sw2 + H * H, *sb2 = sw1 + H * IN, *sb1 = sb2 + H;
    nh_ent_bwd_fused<N, PAD, OFF>(h1, v, x, w1, w2, gc, amax, vid, eps, B, sdx, sw1, sw2, sb1, sb2, stream);
    nh_ent_bwd_compare_kernel<<<64, 256, 0, stream>>>(dw2, sw2, H * H, which, 0);
    nh_ent_bwd_compare_kernel<<<16, 256, 0, stream>>>(dw1, sw1, H * IN, which, 1);
    nh_ent_bwd_compare_kernel<<<1, 64, 0, stream>>>(db2, sb2, H, which, 2);
    nh_ent_bwd_compare_kernel<<<1, 64, 0, stream>>>(db1, sb1, H, which, 3);
    nh_ent_bwd_compare_kernel<<<256, 256, 0, stream>>>(dx, sdx, M * IN, which, 4);
}
__device__ unsigned long long g_nhf_prof[32]; /* NH_FRONT_PROF stage cycles (nethack.cu nh_front_row) */
void nethack_ebf_report(long epoch) {
    if (getenv("NH_FRONT_PROF")) {
        unsigned long long pr[32], z[32] = {0};
        cudaMemcpyFromSymbol(pr, g_nhf_prof, sizeof pr); cudaMemcpyToSymbol(g_nhf_prof, z, sizeof z);
        static const char* nm[13] = {"decode", "inv", "bl", "msgids", "labtok", "spkey", "door+ide", "idrows+crop", "terrain", "msgpool", "invgather", "locgather", "pass"};
        unsigned long long tot = 0; for (int k = 0; k < 13; k++) tot += pr[k];
        char line[1024]; int o = snprintf(line, sizeof line, "NH_FRONT_PROF epoch=%ld total_cyc=%llu:", (long)epoch, tot);
        for (int k = 0; k < 13; k++) o += snprintf(line + o, sizeof line - o, " %s=%.1f%%", nm[k], tot ? 100.0 * pr[k] / tot : 0.0);
        fprintf(stderr, "%s\n", line);
    }

    if (nh_ebf_mode() != 2) return;
    float st[4][5][4]; cudaDeviceSynchronize(); cudaMemcpyFromSymbol(st, g_nh_ebf_stats, sizeof st);
    float z[4][5][4] = {}; cudaMemcpyToSymbol(g_nh_ebf_stats, z, sizeof z);
    const char* sn[4] = {"inv", "mon", "item", "spell"}; const char* tn[5] = {"dW2", "dW1", "db2", "db1", "dx"};
    char line[2048], mag[32]; int o = snprintf(line, sizeof line, "ENT_BWD_CHECK epoch=%ld rel_l2 / max_diff/max_ref:", epoch);
    for (int s = 0; s < 4; s++) for (int t = 0; t < 5; t++) if (st[s][t][0] > 0)
        o += snprintf(line + o, sizeof line - o, " %s.%s %.2e/%.2e%s", sn[s], tn[t], sqrtf(st[s][t][1] / st[s][t][0]), st[s][t][3] / fmaxf(st[s][t][2], 1e-30f),
            t == 2 || t == 3 ? (snprintf(mag, sizeof mag, "(|ref|max %.1e)", st[s][t][2]), mag) : "");
    fprintf(stderr, "%s\n", line);
}
