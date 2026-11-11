// NH_ENT_PACK: training entity MLPs over packed rows. A sample whose entity inputs equal the previous row's shares that row's
// result (pooled outputs broadcast over the run, pooled grads summed over it); within a computed sample only filled slots run.
// Same math as the unfused entity MLPs + nh_ent_bwd_fused, different summation order. 1 = on, 2 = unfused path stays live, packed
// path runs into scratch and is compared (PACK_CHECK lines).
namespace nhpk {
constexpr int BMAX = 32768, NMAX = 55, SETS = 4;
}
__device__ int g_nhpk_same[nhpk::SETS][nhpk::BMAX], g_nhpk_nv[nhpk::SETS][nhpk::BMAX], g_nhpk_off[nhpk::SETS][nhpk::BMAX];
__device__ int g_nhpk_runend[nhpk::SETS][nhpk::BMAX], g_nhpk_rows[nhpk::SETS][nhpk::BMAX * nhpk::NMAX], g_nhpk_count[nhpk::SETS];
__device__ float g_nhpk_gsum[nhpk::SETS][nhpk::BMAX * 128]; /* per set: the sets' backwards may run on concurrent streams */
__device__ float g_nhpk_stats[nhpk::SETS][8][4]; /* [set][c_sum c_max amax dW2 dW1 db2 db1 dx][sum ref^2, sum diff^2, max |ref|, max |diff|] */
__device__ unsigned long long g_nhpk_rowstat[nhpk::SETS][2];
__constant__ int g_nhpk_l1 = 0; /* NH_ENT_PACK_L=1: one-layer entity encoder (pool h; second layer unused) */ /* packed rows, total rows */

static int nh_pack_mode() { static int m = getenv("NH_ENT_PACK") ? atoi(getenv("NH_ENT_PACK")) : 1; return m; }
static bool nh_pack_on() { return nh_pack_mode() == 1 || nh_pack_mode() == 3; } /* 3 = also fold the downstream backward */
static bool nh_pack_fold() { return nh_pack_mode() == 3; }

template<int N, int PAD>
__global__ void nhpk_mark_kernel(int set, const precision_t* __restrict__ x, const float* __restrict__ vid, int B,
        const unsigned* __restrict__ e1, int w1, const unsigned* __restrict__ e2, int w2) {
    int w = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x % 32;
    if (w >= B) return;
    int diff = w == 0;
    if (!diff) {
        const unsigned* cur = (const unsigned*)(x + (int64_t)w * N * 16), *prev = cur - N * 8;
        for (int i = lane; i < N * 8; i += 32) diff |= cur[i] != prev[i];
        for (int k = lane; k < N; k += 32) diff |= vid[(int64_t)w * N + k] != vid[(int64_t)(w - 1) * N + k];
        if (e1) for (int i = lane; i < w1; i += 32) diff |= e1[(int64_t)w * w1 + i] != e1[(int64_t)(w - 1) * w1 + i];
        if (e2) for (int i = lane; i < w2; i += 32) diff |= e2[(int64_t)w * w2 + i] != e2[(int64_t)(w - 1) * w2 + i];
        diff = __any_sync(0xffffffff, diff);
    }
    int nv = 0;
    for (int k = lane; k < N; k += 32) { float g = vid[(int64_t)w * N + k]; nv += PAD >= 0 ? (int)g != PAD : g >= 0.0f; }
    for (int o = 16; o; o >>= 1) nv += __shfl_xor_sync(0xffffffff, nv, o);
    if (lane == 0) { g_nhpk_same[set][w] = !diff; g_nhpk_nv[set][w] = diff ? nv : 0; }
}

/* one block: exclusive scan of filled counts -> row offsets, next computed sample -> run ends. Warps own 32-sample chunks, lanes own
   one sample per pass, so every load and store is coalesced: pass 1 reduces chunk sums / first computed sample, a block scan gives
   the chunk bases / next computed sample per chunk, pass 2 writes offsets (warp scan) and run ends (warp suffix-min). */
__global__ void __launch_bounds__(1024) nhpk_scan_kernel(int set, int B, int N, int stats) {
    __shared__ int csum[1024], cfirst[1024], wsum[32], wmin[32];
    int t = threadIdx.x, lane = t % 32, wid = t / 32, nchunk = (B + 31) / 32, np = (nchunk + 31) / 32; /* passes: 32 chunks each */
    int nv[32], sm[32];
    for (int p = 0; p < np; p++) { int c = p * 32 + wid, b = c * 32 + lane; int v = 0, sa = 1;
        if (c < nchunk && b < B) { v = g_nhpk_nv[set][b]; sa = g_nhpk_same[set][b]; }
        nv[p] = v; sm[p] = sa;
        int s = v, f = sa ? B : b;
        for (int o = 16; o; o >>= 1) { s += __shfl_xor_sync(0xffffffff, s, o); f = min(f, __shfl_xor_sync(0xffffffff, f, o)); }
        if (lane == 0 && c < nchunk) { csum[c] = s; cfirst[c] = f; } }
    __syncthreads();
    /* exclusive scan of chunk sums and exclusive suffix-min of chunk firsts over the (<= 1024) chunks: one thread per chunk */
    int s = t < nchunk ? csum[t] : 0, f = t < nchunk ? cfirst[t] : B, inc = s, mn = f;
    for (int o = 1; o < 32; o <<= 1) { int v = __shfl_up_sync(0xffffffff, inc, o); if (lane >= o) inc += v; }
    for (int o = 1; o < 32; o <<= 1) { int v = __shfl_down_sync(0xffffffff, mn, o); if (lane + o < 32) mn = min(mn, v); }
    if (lane == 31) wsum[wid] = inc;
    if (lane == 0) wmin[wid] = mn;
    __syncthreads();
    if (wid == 0) {
        int ws = wsum[lane], wm = wmin[lane];
        for (int o = 1; o < 32; o <<= 1) { int v = __shfl_up_sync(0xffffffff, ws, o); if (lane >= o) ws += v; }
        for (int o = 1; o < 32; o <<= 1) { int v = __shfl_down_sync(0xffffffff, wm, o); if (lane + o < 32) wm = min(wm, v); }
        wsum[lane] = ws; wmin[lane] = wm;
    }
    __syncthreads();
    int later = __shfl_down_sync(0xffffffff, mn, 1); if (lane == 31) later = B;
    later = min(later, wid + 1 < 32 ? wmin[wid + 1] : B);
    if (t < nchunk) { csum[t] = (wid ? wsum[wid - 1] : 0) + inc - s; cfirst[t] = later; } /* now: chunk base, next computed sample after the chunk */
    int total = wsum[31];
    __syncthreads();
    for (int p = 0; p < np; p++) { int c = p * 32 + wid, b = c * 32 + lane; if (c >= nchunk) break;
        int x = nv[p], e;
        for (int o = 1; o < 32; o <<= 1) { int v = __shfl_up_sync(0xffffffff, x, o); if (lane >= o) x += v; }
        e = x - nv[p];
        int nx = sm[p] ? B : b, nxt = __shfl_down_sync(0xffffffff, nx, 1); if (lane == 31) nxt = B; /* suffix-min over later lanes */
        int m = nxt; for (int o = 1; o < 32; o <<= 1) { int v = __shfl_down_sync(0xffffffff, m, o); if (lane + o < 32) m = min(m, v); }
        m = min(m, cfirst[c]);
        if (b < B) { g_nhpk_off[set][b] = csum[c] + e; if (!sm[p]) g_nhpk_runend[set][b] = m; } }
    if (t == 1023) { g_nhpk_count[set] = total; if (stats) { g_nhpk_rowstat[set][0] += total; g_nhpk_rowstat[set][1] += (unsigned long long)B * N; } }
}

/* NH_PK_SCAN2 (default on): the same offsets / run ends / count from 1024-sample blocks: pass a writes each block's nv sum and first computed
   sample, pass b adds the earlier blocks' sums and takes the next computed sample after the block from the later ones (integers: identical) */
__device__ int g_nhpk_aggs[nhpk::SETS][nhpk::BMAX / 1024], g_nhpk_aggf[nhpk::SETS][nhpk::BMAX / 1024];
__global__ void __launch_bounds__(1024) nhpk_scan_a_kernel(int set, int B) {
    __shared__ int ws[32], wf[32];
    int t = threadIdx.x, lane = t % 32, wid = t / 32, b = blockIdx.x * 1024 + t;
    int v = b < B ? g_nhpk_nv[set][b] : 0, f = b < B && !g_nhpk_same[set][b] ? b : B;
    for (int o = 16; o; o >>= 1) { v += __shfl_xor_sync(0xffffffff, v, o); f = min(f, __shfl_xor_sync(0xffffffff, f, o)); }
    if (lane == 0) { ws[wid] = v; wf[wid] = f; }
    __syncthreads();
    if (wid == 0) { v = ws[lane]; f = wf[lane];
        for (int o = 16; o; o >>= 1) { v += __shfl_xor_sync(0xffffffff, v, o); f = min(f, __shfl_xor_sync(0xffffffff, f, o)); }
        if (lane == 0) { g_nhpk_aggs[set][blockIdx.x] = v; g_nhpk_aggf[set][blockIdx.x] = f; } }
}
__global__ void __launch_bounds__(1024) nhpk_scan_b_kernel(int set, int B, int N, int stats) {
    __shared__ int wsum[32], wmin[32], base_s, next_s, total_s;
    int t = threadIdx.x, lane = t % 32, wid = t / 32, b = blockIdx.x * 1024 + t, nb = (B + 1023) / 1024;
    if (wid == 0) { /* earlier blocks' sums, later blocks' first computed sample, all blocks' total */
        int s = lane < nb && lane < (int)blockIdx.x ? g_nhpk_aggs[set][lane] : 0, tot = lane < nb ? g_nhpk_aggs[set][lane] : 0;
        int f = lane < nb && lane > (int)blockIdx.x ? g_nhpk_aggf[set][lane] : B;
        for (int o = 16; o; o >>= 1) { s += __shfl_xor_sync(0xffffffff, s, o); tot += __shfl_xor_sync(0xffffffff, tot, o); f = min(f, __shfl_xor_sync(0xffffffff, f, o)); }
        if (lane == 0) { base_s = s; next_s = f; total_s = tot; } }
    bool in = b < B; int v = in ? g_nhpk_nv[set][b] : 0; bool comp = in && !g_nhpk_same[set][b];
    int x = v; for (int o = 1; o < 32; o <<= 1) { int y = __shfl_up_sync(0xffffffff, x, o); if (lane >= o) x += y; }
    int nx = comp ? b : B, later = __shfl_down_sync(0xffffffff, nx, 1); if (lane == 31) later = B;
    int m = later; for (int o = 1; o < 32; o <<= 1) { int y = __shfl_down_sync(0xffffffff, m, o); if (lane + o < 32) m = min(m, y); }
    int wmn = nx; for (int o = 16; o; o >>= 1) wmn = min(wmn, __shfl_xor_sync(0xffffffff, wmn, o));
    if (lane == 31) wsum[wid] = x;
    if (lane == 0) wmin[wid] = wmn;
    __syncthreads();
    if (wid == 0) { int ws = wsum[lane], wm = wmin[lane];
        for (int o = 1; o < 32; o <<= 1) { int y = __shfl_up_sync(0xffffffff, ws, o); if (lane >= o) ws += y; }
        for (int o = 1; o < 32; o <<= 1) { int y = __shfl_down_sync(0xffffffff, wm, o); if (lane + o < 32) wm = min(wm, y); }
        wsum[lane] = ws; wmin[lane] = wm; }
    __syncthreads();
    int after = wid + 1 < 32 ? wmin[wid + 1] : B; /* first computed sample in later warps of this block */
    m = min(m, min(after, next_s));
    if (in) { g_nhpk_off[set][b] = base_s + (wid ? wsum[wid - 1] : 0) + x - v; if (comp) g_nhpk_runend[set][b] = m; }
    if (blockIdx.x == 0 && t == 0) { g_nhpk_count[set] = total_s; if (stats) { g_nhpk_rowstat[set][0] += total_s; g_nhpk_rowstat[set][1] += (unsigned long long)B * N; } }
}
/* warp per computed sample: its filled slots in slot order at its offset */
template<int N, int PAD>
__global__ void nhpk_rows_kernel(int set, const float* __restrict__ vid, int B) {
    int w = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x % 32;
    if (w >= B || g_nhpk_same[set][w]) return;
    int base = g_nhpk_off[set][w];
    for (int k0 = 0; k0 < N; k0 += 32) {
        int k = k0 + lane; bool ok = false;
        if (k < N) { float g = vid[(int64_t)w * N + k]; ok = PAD >= 0 ? (int)g != PAD : g >= 0.0f; }
        unsigned m = __ballot_sync(0xffffffff, ok);
        if (ok) g_nhpk_rows[set][base + __popc(m & ((1u << lane) - 1))] = w * N + k;
        base += __popc(m);
    }
}

/* packed rows in tiles of 32: h = relu(bf16(x W1^T) + b1), v = relu(bf16(h W2^T) + b2) */
__global__ void __launch_bounds__(128) nhpk_mlp_kernel(int set, const precision_t* __restrict__ xg, const precision_t* __restrict__ w1g,
        const precision_t* __restrict__ b1g, const precision_t* __restrict__ w2g, const precision_t* __restrict__ b2g,
        precision_t* __restrict__ h1g, precision_t* __restrict__ vg) {
    using namespace nvcuda;
    constexpr int R = 32, H = 64, IN = 16, HL = H + 8, XL = IN + 8, SL = H + 4;
    __shared__ __align__(128) precision_t w1[H * XL], w2[H * HL], x[R * XL], h[R * HL];
    __shared__ __align__(128) float st[R * SL];
    __shared__ int rows[R];
    int t = threadIdx.x, warp = t / 32;
    for (int i = t; i < H * IN / 8; i += 128) *(uint4*)(w1 + (i / 2) * XL + (i % 2) * 8) = ((const uint4*)w1g)[i];
    for (int i = t; i < H * H / 8; i += 128) *(uint4*)(w2 + (i / 8) * HL + (i % 8) * 8) = ((const uint4*)w2g)[i];
    float bias1 = to_float(b1g[t % H]), bias2 = to_float(b2g[t % H]);
    int cnt = g_nhpk_count[set], ntiles = (cnt + R - 1) / R;
    for (int tile = blockIdx.x; tile < ntiles; tile += gridDim.x) {
        __syncthreads();
        if (t < R) rows[t] = tile * R + t < cnt ? g_nhpk_rows[set][tile * R + t] : -1;
        __syncthreads();
        if (t < R * 2) { int rr = t / 2, row = rows[rr]; uint4 v = make_uint4(0, 0, 0, 0); if (row >= 0) v = *(const uint4*)(xg + (int64_t)row * IN + (t % 2) * 8); *(uint4*)(x + rr * XL + (t % 2) * 8) = v; }
        __syncthreads();
        for (int q = 0; q < 2; q++) {
            int f = warp * 2 + q, ti = f / 4, tj = f % 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
            wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
            wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> bm;
            wmma::load_matrix_sync(a, x + ti * 16 * XL, XL);
            wmma::load_matrix_sync(bm, w1 + tj * 16 * XL, XL);
            wmma::mma_sync(acc, a, bm, acc);
            wmma::store_matrix_sync(st + ti * 16 * SL + tj * 16, acc, SL, wmma::mem_row_major);
        }
        __syncthreads();
        for (int i = t; i < R * H; i += 128) {
            int rr = i / H, d = i % H; precision_t hb = from_float(fmaxf(to_float(from_float(st[rr * SL + d])) + bias1, 0.0f));
            h[rr * HL + d] = hb;
            if (rows[rr] >= 0) h1g[(int64_t)rows[rr] * H + d] = hb;
        }
        __syncthreads();
        if (g_nhpk_l1) { for (int i = t; i < R * H; i += 128) { int rr = i / H, d = i % H; if (rows[rr] >= 0) vg[(int64_t)rows[rr] * H + d] = h[rr * HL + d]; } continue; }
        for (int q = 0; q < 2; q++) {
            int f = warp * 2 + q, ti = f / 4, tj = f % 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> bm;
                wmma::load_matrix_sync(a, h + ti * 16 * HL + k * 16, HL);
                wmma::load_matrix_sync(bm, w2 + tj * 16 * HL + k * 16, HL);
                wmma::mma_sync(acc, a, bm, acc);
            }
            wmma::store_matrix_sync(st + ti * 16 * SL + tj * 16, acc, SL, wmma::mem_row_major);
        }
        __syncthreads();
        for (int i = t; i < R * H; i += 128) {
            int rr = i / H, d = i % H;
            if (rows[rr] >= 0) vg[(int64_t)rows[rr] * H + d] = from_float(fmaxf(to_float(from_float(st[rr * SL + d])) + bias2, 0.0f));
        }
    }
}

/* warp per computed sample: sum / max / first argmax over its filled rows, broadcast over its run */
template<int N, int OFF>
__global__ void nhpk_pool_kernel(int set, const precision_t* __restrict__ vg, precision_t* __restrict__ C, float* __restrict__ amax, float eps, int B) {
    int w = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x % 32;
    if (w >= B || g_nhpk_same[set][w]) return;
    int nv = g_nhpk_nv[set][w], off = g_nhpk_off[set][w];
    float sm[2] = {0.0f, 0.0f}, mx[2] = {-1.0e30f, -1.0e30f}; int arg[2] = {-1, -1};
    for (int j = 0; j < nv; j++) {
        int row = g_nhpk_rows[set][off + j], k = row - w * N;
        float2 f = __bfloat1622float2(*(const __nv_bfloat162*)(vg + (int64_t)row * 64 + 2 * lane)); float vv[2] = {f.x, f.y};
        for (int q = 0; q < 2; q++) { sm[q] += vv[q]; if (vv[q] > mx[q]) { mx[q] = vv[q]; arg[q] = k; } }
    }
    __nv_bfloat162 cs = __floats2bfloat162_rn(sm[0] * eps, sm[1] * eps);
    __nv_bfloat162 cm = __floats2bfloat162_rn(arg[0] >= 0 ? mx[0] : 0.0f, arg[1] >= 0 ? mx[1] : 0.0f);
    float2 am = make_float2((float)arg[0], (float)arg[1]);
    for (int bb = w, e = g_nhpk_runend[set][w]; bb < e; bb++) {
        *(__nv_bfloat162*)(C + (int64_t)bb * NH_CONCAT + OFF + 2 * lane) = cs;
        *(__nv_bfloat162*)(C + (int64_t)bb * NH_CONCAT + OFF + 64 + 2 * lane) = cm;
        *(float2*)(amax + (int64_t)bb * 64 + 2 * lane) = am;
    }
}

/* pooled grads of a run, summed in row order: [0, 64) sum channel, [64, 128) max channel */
template<int OFF>
__global__ void nhpk_gsum_kernel(int set, const precision_t* __restrict__ gc) {
    int b = blockIdx.x, c = threadIdx.x;
    if (g_nhpk_same[set][b] || !g_nhpk_nv[set][b]) return;
    float s = 0.0f; int bb = b, e = g_nhpk_runend[set][b];
    const precision_t* gp = gc + OFF + c;
    for (; bb + 8 <= e; bb += 8) {
        float v[8];
        #pragma unroll
        for (int j = 0; j < 8; j++) v[j] = to_float(gp[(int64_t)(bb + j) * NH_CONCAT]);
        #pragma unroll
        for (int j = 0; j < 8; j++) s += v[j];
    }
    for (; bb < e; bb++) s += to_float(gp[(int64_t)bb * NH_CONCAT]);
    g_nhpk_gsum[set][(int64_t)b * 128 + c] = s;
}

/* nh_ent_bwd_fused_kernel over the packed rows; every row is filled, pooled grads come from g_nhpk_gsum */
__device__ __align__(256) float g_nhpk_part[nhpk::SETS][nhebf::GMAX * nhebf::NPART];
template<int N>
__global__ void __launch_bounds__(256) nhpk_bwd_kernel(int set,
        const precision_t* __restrict__ h1g, const precision_t* __restrict__ vg, const precision_t* __restrict__ xg,
        const precision_t* __restrict__ w1g, const precision_t* __restrict__ w2g, const float* __restrict__ amax, float eps,
        precision_t* __restrict__ dxg) {
    using namespace nvcuda; using namespace nhebf;
    extern __shared__ __align__(128) unsigned char smem[];
    precision_t* w2 = (precision_t*)smem;
    precision_t* w1 = w2 + H * HL;
    precision_t* h1 = w1 + H * XL;
    precision_t* dv = h1 + R * HL;
    precision_t* dh = dv + R * HL;
    precision_t* x = dh + R * HL;
    float* st = (float*)(x + R * XL);
    const int* rows = g_nhpk_rows[set];
    int t = threadIdx.x, warp = t / 32, r = t / 8, c = (t % 8) * 8;
    for (int i = t; i < H * H / 8; i += THREADS) *(uint4*)(w2 + (i / 8) * HL + (i % 8) * 8) = ((const uint4*)w2g)[i];
    for (int i = t; i < H * IN / 8; i += THREADS) *(uint4*)(w1 + (i / 2) * XL + (i % 2) * 8) = ((const uint4*)w1g)[i];
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc2[2], acc1;
    wmma::fill_fragment(acc2[0], 0.0f); wmma::fill_fragment(acc2[1], 0.0f); wmma::fill_fragment(acc1, 0.0f);
    float db2[8], db1[8];
    for (int j = 0; j < 8; j++) db2[j] = db1[j] = 0.0f;
    int cnt = g_nhpk_count[set], ntiles = (cnt + R - 1) / R;
    uint4 hn, vn, xn; float gsn[8], gmn[8], amn[8]; int kn;
    auto fetch = [&](int tile) {
        int p = tile * R + r;
        hn = vn = make_uint4(0, 0, 0, 0); kn = -1;
        for (int j = 0; j < 8; j++) gsn[j] = gmn[j] = amn[j] = 0.0f;
        if (tile < ntiles && p < cnt) {
            int row = rows[p], b = row / N; kn = row - b * N;
            hn = *(const uint4*)(h1g + (int64_t)row * H + c); vn = *(const uint4*)(vg + (int64_t)row * H + c);
            for (int j = 0; j < 8; j++) { gsn[j] = g_nhpk_gsum[set][(int64_t)b * 128 + c + j]; gmn[j] = g_nhpk_gsum[set][(int64_t)b * 128 + 64 + c + j]; amn[j] = amax[(int64_t)b * 64 + c + j]; }
        }
        xn = make_uint4(0, 0, 0, 0);
        if (t < R * IN / 8) { int xp = tile * R + t / 2; if (tile < ntiles && xp < cnt) xn = *(const uint4*)(xg + (int64_t)rows[xp] * IN + (t % 2) * 8); }
    };
    fetch(blockIdx.x);
    for (int tile = blockIdx.x; tile < ntiles; tile += gridDim.x) {
        uint4 hc = hn, vc = vn, xc = xn; int kc = kn; float gs[8], gm[8], am[8];
        for (int j = 0; j < 8; j++) { gs[j] = gsn[j]; gm[j] = gmn[j]; am[j] = amn[j]; }
        __syncthreads();
        if (t < R * IN / 8) *(uint4*)(x + (t / 2) * XL + (t % 2) * 8) = xc;
        *(uint4*)(h1 + r * HL + c) = hc;
        fetch(tile + gridDim.x);
        {
            const precision_t* vp = (const precision_t*)&vc; precision_t out[8];
            for (int j = 0; j < 8; j++) {
                float g = 0.0f;
                if (kc >= 0) { g = eps * gs[j]; if ((int)am[j] == kc) g += gm[j]; }
                g = to_float(from_float(g));
                g = to_float(vp[j]) > 0.0f ? g : 0.0f;
                out[j] = from_float(g); db2[j] += g;
            }
            *(uint4*)(dv + r * HL + c) = *(uint4*)out;
        }
        __syncthreads();
        if (!g_nhpk_l1)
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
        if (!g_nhpk_l1) {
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
        if (!g_nhpk_l1) {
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
                wmma::load_matrix_sync(a, (g_nhpk_l1 ? dv : dh) + k * 16 * HL + warp * 16, HL);
                wmma::load_matrix_sync(bm, x + k * 16 * XL, XL);
                wmma::mma_sync(acc1, a, bm, acc1);
            }
        } else if (warp < 4 + R / 16) {
            int rr = warp - 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, (g_nhpk_l1 ? dv : dh) + rr * 16 * HL + k * 16, HL);
                wmma::load_matrix_sync(bm, w1 + k * 16 * XL, XL);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(st + rr * 16 * DL, cf, DL, wmma::mem_row_major);
        }
        __syncthreads();
        if (t < R * IN / 8) {
            int xp = tile * R + t / 2;
            if (xp < cnt) {
                precision_t out[8]; const float* sp = st + (t / 2) * DL + (t % 2) * 8;
                for (int j = 0; j < 8; j++) out[j] = from_float(sp[j]);
                *(uint4*)(dxg + (int64_t)rows[xp] * IN + (t % 2) * 8) = *(uint4*)out;
            }
        }
    }
    if ((int)blockIdx.x >= ntiles) return; /* nhpk_reduce_kernel reads only blocks that had a tile */
    float* part = g_nhpk_part[set] + (size_t)blockIdx.x * NPART;
    for (int q = 0; q < 2; q++) { int tt = warp * 2 + q; wmma::store_matrix_sync(part + (tt / 4) * 16 * H + (tt % 4) * 16, acc2[q], H, wmma::mem_row_major); }
    if (warp < 4) wmma::store_matrix_sync(part + H * H + warp * 16 * IN, acc1, IN, wmma::mem_row_major);
    __syncthreads();
    for (int j = 0; j < 8; j++) st[r * SL + c + j] = db2[j];
    __syncthreads();
    if (t < H) { float s2 = 0.0f; for (int i = 0; i < R; i++) s2 += st[i * SL + t]; part[H * H + H * IN + t] = g_nhpk_l1 ? 0.0f : s2; if (g_nhpk_l1) part[H * H + H * IN + H + t] = s2; }
    __syncthreads();
    for (int j = 0; j < 8; j++) st[r * SL + c + j] = db1[j];
    __syncthreads();
    if (t < H && !g_nhpk_l1) { float s1 = 0.0f; for (int i = 0; i < R; i++) s1 += st[i * SL + t]; part[H * H + H * IN + H + t] = s1; }
}

__global__ void nhpk_reduce_kernel(int set, int G, precision_t* __restrict__ dw2, precision_t* __restrict__ dw1,
        precision_t* __restrict__ db2, precision_t* __restrict__ db1) {
    using namespace nhebf;
    int e = blockIdx.x * blockDim.x + threadIdx.x;
    if (e >= NPART) return;
    int ntiles = (g_nhpk_count[set] + R - 1) / R, g = min(G, ntiles);
    float s = 0.0f;
    for (int b = 0; b < g; b++) s += g_nhpk_part[set][(size_t)b * NPART + e];
    if (e < H * H) dw2[e] = from_float(s);
    else if (e < H * H + H * IN) dw1[e - H * H] = from_float(s);
    else if (e < H * H + H * IN + H) db2[e - H * H - H * IN] = from_float(s);
    else db1[e - H * H - H * IN - H] = from_float(s);
}


/* NH_ENT_PACK=1 downstream of the entity MLP: a run's per-row grads folded onto its computed sample (repeats zeroed), then weight
   grads and input grads over computed samples only. Valid because the mark also compared every input these layers read. */
template<int N, int W>
__global__ void nhpk_fold_kernel(int set, precision_t* __restrict__ g) {
    int b = blockIdx.x;
    if (g_nhpk_same[set][b]) return;
    int e = g_nhpk_runend[set][b];
    if (e == b + 1) return;
    for (int i = threadIdx.x; i < N * W; i += blockDim.x) {
        const precision_t* gp = g + i;
        float s = 0.0f; int bb = b;
        for (; bb + 8 <= e; bb += 8) { /* loads issued together, summed in row order */
            float v[8];
            #pragma unroll
            for (int j = 0; j < 8; j++) v[j] = to_float(gp[(int64_t)(bb + j) * N * W]);
            #pragma unroll
            for (int j = 0; j < 8; j++) s += v[j];
        }
        for (; bb < e; bb++) s += to_float(gp[(int64_t)bb * N * W]);
        g[(int64_t)b * N * W + i] = from_float(s);
        for (bb = b + 1; bb < e; bb++) g[(int64_t)bb * N * W + i] = from_float(0.0f);
    }
}
/* dW[o][i] = sum over computed samples' rows of g[r][o] * in[r][i]; per-block partials, fixed-order reduce */
__device__ float g_nhpk_wpart[512 * 16 * 48];
template<int N, int O, int I>
__global__ void __launch_bounds__(256) nhpk_wgrad_kernel(int set, const precision_t* __restrict__ g, const precision_t* __restrict__ in, int B) {
    __shared__ float sg[N * O], si[N * I];
    constexpr int Q = (O * I + 255) / 256;
    float acc[Q];
    for (int q = 0; q < Q; q++) acc[q] = 0.0f;
    int t = threadIdx.x;
    for (int b = blockIdx.x; b < B; b += gridDim.x) {
        if (g_nhpk_same[set][b]) continue;
        __syncthreads();
        for (int i = t; i < N * O; i += 256) sg[i] = to_float(g[(int64_t)b * N * O + i]);
        for (int i = t; i < N * I; i += 256) si[i] = to_float(in[(int64_t)b * N * I + i]);
        __syncthreads();
        for (int q = 0; q < Q; q++) {
            int e = q * 256 + t;
            if (e >= O * I) break;
            int o = e / I, ii = e % I; float sum = 0.0f;
            for (int k = 0; k < N; k++) sum += sg[k * O + o] * si[k * I + ii];
            acc[q] += sum;
        }
    }
    for (int q = 0; q < Q; q++) { int e = q * 256 + t; if (e < O * I) g_nhpk_wpart[(size_t)blockIdx.x * O * I + e] = acc[q]; }
}
__global__ void nhpk_wreduce_kernel(int G, int OI, precision_t* __restrict__ dw) {
    int e = blockIdx.x * blockDim.x + threadIdx.x;
    if (e >= OI) return;
    float s = 0.0f;
    for (int b = 0; b < G; b++) s += g_nhpk_wpart[(size_t)b * OI + e];
    dw[e] = from_float(s);
}
template<int N, int O, int I>
static void nh_pack_wgrad(int set, const precision_t* g, const precision_t* in, precision_t* dw, int B, cudaStream_t stream) {
    constexpr int G = 256;
    static_assert(O * I <= 16 * 48, "nhpk weight-grad partials");
    nhpk_wgrad_kernel<N, O, I><<<G, 256, 0, stream>>>(set, g, in, B);
    nhpk_wreduce_kernel<<<(O * I + 255) / 256, 256, 0, stream>>>(G, O * I, dw);
}
/* token input grads dtok = drp W over computed samples; repeats get zero (the shared-embed scatter skips zeros) */
template<int N, int O, int I>
__global__ void nhpk_dtok_kernel(int set, const precision_t* __restrict__ drp, const precision_t* __restrict__ w, precision_t* __restrict__ dtok, int B) {
    int64_t e = (int64_t)blockIdx.x * blockDim.x + threadIdx.x;
    if (e >= (int64_t)B * N * I) return;
    int b = (int)(e / (N * I)), rest = (int)(e % (N * I)), k = rest / I, i = rest % I;
    float s = 0.0f;
    if (!g_nhpk_same[set][b]) for (int o = 0; o < O; o++) s += to_float(drp[((int64_t)b * N + k) * O + o]) * to_float(w[o * I + i]);
    dtok[e] = from_float(s);
}

__global__ void nhpk_compare_kernel(const precision_t* __restrict__ ref, const precision_t* __restrict__ got, int64_t rows, int width, int64_t stride,
        int set, int which) {
    float s2 = 0.0f, d2 = 0.0f, mr = 0.0f, md = 0.0f;
    for (int64_t i = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; i < rows * width; i += (int64_t)gridDim.x * blockDim.x) {
        int64_t o = (i / width) * stride + i % width;
        float a = to_float(ref[o]), b = to_float(got[o]);
        s2 += a * a; d2 += (a - b) * (a - b); mr = fmaxf(mr, fabsf(a)); md = fmaxf(md, fabsf(a - b));
    }
    float* p = g_nhpk_stats[set][which];
    atomicAdd(p, s2); atomicAdd(p + 1, d2); atomicMax((int*)(p + 2), __float_as_int(mr)); atomicMax((int*)(p + 3), __float_as_int(md));
}
__global__ void nhpk_amax_compare_kernel(const float* __restrict__ ref, const float* __restrict__ got, int64_t n, int set) {
    float bad = 0.0f;
    for (int64_t i = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (int64_t)gridDim.x * blockDim.x) bad += ref[i] != got[i];
    atomicAdd(&g_nhpk_stats[set][2][1], bad); atomicAdd(&g_nhpk_stats[set][2][0], (float)0);
}

/* dx of a computed row carries its whole run: compare against the fused dx summed over the run (repeats must be zero) */
template<int N>
__global__ void nhpk_dx_compare_kernel(int set, const precision_t* __restrict__ ref, const precision_t* __restrict__ got, int B) {
    float s2 = 0.0f, d2 = 0.0f, mr = 0.0f, md = 0.0f;
    for (int64_t e = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; e < (int64_t)B * N * 16; e += (int64_t)gridDim.x * blockDim.x) {
        int b = (int)(e / (N * 16)), rest = (int)(e % (N * 16));
        float a = 0.0f;
        if (!g_nhpk_same[set][b]) for (int bb = b, end = g_nhpk_runend[set][b]; bb < end; bb++) a += to_float(ref[(int64_t)bb * N * 16 + rest]);
        float g = to_float(got[e]);
        s2 += a * a; d2 += (a - g) * (a - g); mr = fmaxf(mr, fabsf(a)); md = fmaxf(md, fabsf(a - g));
    }
    float* p = g_nhpk_stats[set][7];
    atomicAdd(p, s2); atomicAdd(p + 1, d2); atomicMax((int*)(p + 2), __float_as_int(mr)); atomicMax((int*)(p + 3), __float_as_int(md));
}
static precision_t *g_nhpk_sc_c = NULL, *g_nhpk_sc_w = NULL; static float* g_nhpk_sc_amax = NULL;
static void nh_pack_init(int B) { /* outside capture */
    static bool l1_done = false;
    if (!l1_done) { l1_done = true; int l1 = getenv("NH_ENT_PACK_L") && atoi(getenv("NH_ENT_PACK_L")) == 1; cudaMemcpyToSymbol(g_nhpk_l1, &l1, sizeof l1); if (l1) fprintf(stderr, "NH_ENT_PACK_L 1 (one-layer entity encoders)\n"); }
    if (nh_pack_mode() != 2 || g_nhpk_sc_c) return;
    assert(cudaMalloc(&g_nhpk_sc_c, (size_t)nhpk::BMAX * NH_CONCAT * sizeof(precision_t)) == cudaSuccess);
    assert(cudaMalloc(&g_nhpk_sc_amax, (size_t)nhpk::BMAX * 64 * sizeof(float)) == cudaSuccess);
    assert(cudaMalloc(&g_nhpk_sc_w, (size_t)(nhpk::BMAX * nhpk::NMAX * 16 + 8192) * sizeof(precision_t)) == cudaSuccess);
}

/* forward: mark + scan + packed MLP. Mode 2: the packed result goes to scratch copies and is compared after the fused kernel ran */
template<int N, int PAD, int OFF>
static void nh_pack_forward(int set, const precision_t* x, const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        const float* vid, precision_t* C, float* amax, precision_t* h1, precision_t* v, float eps, int B, cudaStream_t stream,
        const void* e1 = NULL, int w1b = 0, const void* e2 = NULL, int w2b = 0) {
    assert(B <= nhpk::BMAX && N <= nhpk::NMAX && w1b % 4 == 0 && w2b % 4 == 0);
    if (!nh_pack_fold()) e1 = e2 = NULL;
    nhpk_mark_kernel<N, PAD><<<(B * 32 + 255) / 256, 256, 0, stream>>>(set, x, vid, B, (const unsigned*)e1, w1b / 4, (const unsigned*)e2, w2b / 4);
    static int scan2 = getenv("NH_PK_SCAN2") ? atoi(getenv("NH_PK_SCAN2")) : 1;
    if (scan2 && B <= nhpk::BMAX) { int nb = (B + 1023) / 1024; nhpk_scan_a_kernel<<<nb, 1024, 0, stream>>>(set, B); nhpk_scan_b_kernel<<<nb, 1024, 0, stream>>>(set, B, N, getenv("NH_ENT_PACK_STATS") != NULL); }
    else nhpk_scan_kernel<<<1, 1024, 0, stream>>>(set, B, N, getenv("NH_ENT_PACK_STATS") != NULL);
    nhpk_rows_kernel<N, PAD><<<(B * 32 + 255) / 256, 256, 0, stream>>>(set, vid, B);
    static int gcap = 0;
    if (!gcap) { int dev, sms, per; cudaGetDevice(&dev); cudaDeviceGetAttribute(&sms, cudaDevAttrMultiProcessorCount, dev);
        assert(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&per, nhpk_mlp_kernel, 128, 0) == cudaSuccess); gcap = per * sms; }
    nhpk_mlp_kernel<<<gcap, 128, 0, stream>>>(set, x, w1, b1, w2, b2, h1, v);
    bool check = nh_pack_mode() == 2;
    if (check) assert(g_nhpk_sc_c && "nh_pack_init before capture");
    nhpk_pool_kernel<N, OFF><<<(B * 32 + 255) / 256, 256, 0, stream>>>(set, v, check ? g_nhpk_sc_c : C, check ? g_nhpk_sc_amax : amax, eps, B);
}
static void nh_pack_forward_check(int set, int OFF, const precision_t* C, const float* amax, int B, cudaStream_t stream) {
    nhpk_compare_kernel<<<128, 256, 0, stream>>>(C + OFF, g_nhpk_sc_c + OFF, B, 64, NH_CONCAT, set, 0);
    nhpk_compare_kernel<<<128, 256, 0, stream>>>(C + OFF + 64, g_nhpk_sc_c + OFF + 64, B, 64, NH_CONCAT, set, 1);
    nhpk_amax_compare_kernel<<<64, 256, 0, stream>>>(amax, g_nhpk_sc_amax, (int64_t)B * 64, set);
}

/* backward over packed rows; dx is zeroed first (unpacked rows get no gradient). Mode 2 writes to scratch and compares to the fused outputs */
template<int N, int PAD, int OFF>
static void nh_pack_backward(int set, const precision_t* h1, const precision_t* v, const precision_t* x, const precision_t* w1, const precision_t* w2,
        const precision_t* gc, const float* amax, const float* vid, float eps, int B,
        precision_t* dx, precision_t* dw1, precision_t* dw2, precision_t* db1, precision_t* db2, cudaStream_t stream) {
    using namespace nhebf;
    static int gcap = 0;
    if (!gcap) { int sms = puf_grid_sms(), per;
        assert(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&per, nhpk_bwd_kernel<N>, THREADS, SMEM) == cudaSuccess);
        gcap = per * sms < GMAX ? per * sms : GMAX; }
    bool check = nh_pack_mode() == 2;
    precision_t *odx = dx, *ow1 = dw1, *ow2 = dw2, *ob1 = db1, *ob2 = db2;
    if (check) { odx = g_nhpk_sc_w; ow2 = odx + (size_t)nhpk::BMAX * nhpk::NMAX * 16; ow1 = ow2 + H * H; ob2 = ow1 + H * IN; ob1 = ob2 + H; }
    nhpk_gsum_kernel<OFF><<<B, 128, 0, stream>>>(set, gc);
    cudaMemsetAsync(odx, 0, (size_t)B * N * IN * sizeof(precision_t), stream);
    nhpk_bwd_kernel<N><<<gcap, THREADS, SMEM, stream>>>(set, h1, v, x, w1, w2, amax, eps, odx);
    nhpk_reduce_kernel<<<(NPART + 255) / 256, 256, 0, stream>>>(set, gcap, ow2, ow1, ob2, ob1);
    if (check) {
        nhpk_compare_kernel<<<64, 256, 0, stream>>>(dw2, ow2, 1, H * H, H * H, set, 3);
        nhpk_compare_kernel<<<16, 256, 0, stream>>>(dw1, ow1, 1, H * IN, H * IN, set, 4);
        nhpk_compare_kernel<<<1, 64, 0, stream>>>(db2, ob2, 1, H, H, set, 5);
        nhpk_compare_kernel<<<1, 64, 0, stream>>>(db1, ob1, 1, H, H, set, 6);
        nhpk_dx_compare_kernel<N><<<256, 256, 0, stream>>>(set, dx, odx, B);
    }
}

void nethack_pack_report(long epoch) {
    if (getenv("NH_ENT_PACK_STATS")) {
        unsigned long long rs[nhpk::SETS][2], z[nhpk::SETS][2] = {};
        cudaDeviceSynchronize(); cudaMemcpyFromSymbol(rs, g_nhpk_rowstat, sizeof rs); cudaMemcpyToSymbol(g_nhpk_rowstat, z, sizeof z);
        fprintf(stderr, "PACK_ROWS epoch=%ld computed/total inv %.3f mon %.3f item %.3f spell %.3f\n", epoch,
            rs[0][1] ? (double)rs[0][0] / rs[0][1] : 0.0, rs[1][1] ? (double)rs[1][0] / rs[1][1] : 0.0,
            rs[2][1] ? (double)rs[2][0] / rs[2][1] : 0.0, rs[3][1] ? (double)rs[3][0] / rs[3][1] : 0.0);
    }
    if (nh_pack_mode() != 2) return;
    float st[nhpk::SETS][8][4]; cudaDeviceSynchronize(); cudaMemcpyFromSymbol(st, g_nhpk_stats, sizeof st);
    float z[nhpk::SETS][8][4] = {}; cudaMemcpyToSymbol(g_nhpk_stats, z, sizeof z);
    const char* sn[4] = {"inv", "mon", "item", "spell"}; const char* tn[8] = {"c_sum", "c_max", "amax", "dW2", "dW1", "db2", "db1", "dx"};
    char line[4096]; int o = snprintf(line, sizeof line, "PACK_CHECK epoch=%ld rel_l2 / max_diff/max_ref (amax: mismatches):", epoch);
    for (int s = 0; s < 4; s++) for (int t = 0; t < 8; t++) {
        if (t == 2) o += snprintf(line + o, sizeof line - o, " %s.amax %.0f", sn[s], st[s][t][1]);
        else if (st[s][t][0] > 0) o += snprintf(line + o, sizeof line - o, " %s.%s %.2e/%.2e", sn[s], tn[t], sqrtf(st[s][t][1] / st[s][t][0]), st[s][t][3] / fmaxf(st[s][t][2], 1e-30f));
    }
    fprintf(stderr, "%s\n", line);
}
