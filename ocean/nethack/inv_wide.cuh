// NH_INV_FUSED (wide): the fused inventory encoder as short wide stages over segments. A segment is a run of samples with equal
// raw inventory bytes, cut every NHW_CHUNK samples so no stage walks a long run. Slot vectors, state features and pass-through
// outputs exist once per segment; the MLP and the sum/max pool run per segment with h/v only in shared memory; the backward
// recomputes h/v. Same rounding points as the unfused path (forward outputs bit-identical).
namespace nhw {
constexpr int CHUNK = 16, H = 64, IN = NH_INV_HID, R = 64, HL = H + 8, NE = 2 * H + NH_PASS_DIM + NH_INV * NH_INV_HID;
constexpr int PASSOFF = NH_MINV_OFF + 2 * NH_MV, NPART = H * IN + H * H + 2 * H + NH_INV_HID * NH_SFEAT, GB = 384, GBMAX = 1536;
}
static_assert(NH_MINV_OFF % 2 == 0 && NH_CONCAT % 2 == 0 && nhw::NE % 2 == 0, "bf162 broadcast alignment");
struct NhwMeta { unsigned int masks[6]; int accessory[NH_INV]; int owner[4]; };
__device__ int g_nhw_seg[nhpk::BMAX], g_nhw_segb[nhpk::BMAX + 1], g_nhw_nseg;
__device__ unsigned char g_nhw_nch[nhpk::BMAX]; /* per segment: 16-row tiles up to the last filled slot (the engine exports items first) */
__device__ float g_nhw_part[nhw::GBMAX * nhw::NPART];
static int nhw_gb() { static int g = getenv("NH_INV_GB") ? atoi(getenv("NH_INV_GB")) : nhw::GB; assert(g >= 1 && g <= nhw::GBMAX); return g; }
__device__ precision_t *g_nhw_X, *g_nhw_sf, *g_nhw_pool, *g_nhw_pass;
__device__ float *g_nhw_vid, *g_nhw_tg, *g_nhw_gs; __device__ int* g_nhw_arg; __device__ NhwMeta* g_nhw_meta;
static bool g_nhw_ready = false;

static void nh_inv_wide_init(int B) { /* outside capture */
    if (g_nhw_ready) return; g_nhw_ready = true;
    auto dev = [](const void* sym, size_t bytes) { void* p = NULL; assert(cudaMalloc(&p, bytes) == cudaSuccess); assert(cudaMemcpyToSymbol(sym, &p, sizeof p) == cudaSuccess); };
    dev((const void*)&g_nhw_X, (size_t)B * nhw::R * nhw::IN * 2); dev((const void*)&g_nhw_sf, (size_t)B * NH_INV * NH_SFEAT * 2);
    dev((const void*)&g_nhw_pool, (size_t)B * 2 * nhw::H * 2); dev((const void*)&g_nhw_pass, (size_t)B * NH_PASS_DIM * 2);
    dev((const void*)&g_nhw_vid, (size_t)B * NH_INV * 4); dev((const void*)&g_nhw_tg, (size_t)B * NH_INV * 4);
    dev((const void*)&g_nhw_gs, (size_t)B * nhw::NE * 4); dev((const void*)&g_nhw_arg, (size_t)B * nhw::H * 4);
    dev((const void*)&g_nhw_meta, (size_t)B * sizeof(NhwMeta));
}

/* one block: segment starts (raw inventory changed, or a chunk boundary) -> per-sample segment index, per-segment first sample */
__global__ void __launch_bounds__(1024) nhw_seg_kernel(int B) {
    __shared__ int wsum[32];
    int t = threadIdx.x, lane = t % 32, wid = t / 32, per = (B + 1023) / 1024, b0 = t * per, st[32], s = 0;
    for (int i = 0; i < per; i++) { int b = b0 + i; st[i] = b < B && (b % nhw::CHUNK == 0 || !g_nhif_same[b]); s += st[i]; }
    int inc = s;
    for (int o = 1; o < 32; o <<= 1) { int v = __shfl_up_sync(0xffffffff, inc, o); if (lane >= o) inc += v; }
    if (lane == 31) wsum[wid] = inc;
    __syncthreads();
    if (wid == 0) { int ws = wsum[lane]; for (int o = 1; o < 32; o <<= 1) { int v = __shfl_up_sync(0xffffffff, ws, o); if (lane >= o) ws += v; } wsum[lane] = ws; }
    __syncthreads();
    int c = (wid ? wsum[wid - 1] : 0) + inc - s;
    for (int i = 0; i < per; i++) { int b = b0 + i; if (b >= B) break; if (st[i]) { g_nhw_segb[c] = b; c++; } g_nhw_seg[b] = c - 1; }
    if (t == 1023) { g_nhw_nseg = wsum[31]; g_nhw_segb[wsum[31]] = B; }
}

/* NH_SEG2 (default on): the same segment ids and starts from 1024-sample blocks, one sample per thread (coalesced): pass a counts each block's
   starts, pass b adds the earlier blocks' counts (integers: identical) */
__device__ int g_nhw_segagg[nhpk::BMAX / 1024];
__device__ __forceinline__ int nhw_seg_start(int b, int B) { return b < B && (b % nhw::CHUNK == 0 || !g_nhif_same[b]); }
__global__ void __launch_bounds__(1024) nhw_seg_a_kernel(int B) {
    __shared__ int ws[32];
    int t = threadIdx.x, lane = t % 32, wid = t / 32, v = nhw_seg_start(blockIdx.x * 1024 + t, B);
    for (int o = 16; o; o >>= 1) v += __shfl_xor_sync(0xffffffff, v, o);
    if (lane == 0) ws[wid] = v;
    __syncthreads();
    if (wid == 0) { v = ws[lane]; for (int o = 16; o; o >>= 1) v += __shfl_xor_sync(0xffffffff, v, o); if (lane == 0) g_nhw_segagg[blockIdx.x] = v; }
}
__global__ void __launch_bounds__(1024) nhw_seg_b_kernel(int B) {
    __shared__ int wsum[32], base_s, total_s;
    int t = threadIdx.x, lane = t % 32, wid = t / 32, b = blockIdx.x * 1024 + t, nb = (B + 1023) / 1024;
    if (wid == 0) { int s = lane < nb && lane < (int)blockIdx.x ? g_nhw_segagg[lane] : 0, tot = lane < nb ? g_nhw_segagg[lane] : 0;
        for (int o = 16; o; o >>= 1) { s += __shfl_xor_sync(0xffffffff, s, o); tot += __shfl_xor_sync(0xffffffff, tot, o); }
        if (lane == 0) { base_s = s; total_s = tot; } }
    int st = nhw_seg_start(b, B), x = st;
    for (int o = 1; o < 32; o <<= 1) { int y = __shfl_up_sync(0xffffffff, x, o); if (lane >= o) x += y; }
    if (lane == 31) wsum[wid] = x;
    __syncthreads();
    if (wid == 0) { int ws = wsum[lane]; for (int o = 1; o < 32; o <<= 1) { int y = __shfl_up_sync(0xffffffff, ws, o); if (lane >= o) ws += y; } wsum[lane] = ws; }
    __syncthreads();
    int c = base_s + (wid ? wsum[wid - 1] : 0) + x; /* inclusive count of starts up to b */
    if (b < B) { if (st) g_nhw_segb[c - 1] = b; g_nhw_seg[b] = c - 1; }
    if (blockIdx.x == 0 && t == 0) { g_nhw_nseg = total_s; g_nhw_segb[total_s] = B; }
}
/* block per segment: glyph ids, state features, slot vectors (padded to 64 rows), pass-through metadata and outputs */
template<int NOPASS>
__global__ void __launch_bounds__(128) nhw_slots_kernel(const nh_obs_t* __restrict__ obs, const precision_t* __restrict__ Tinv,
        const precision_t* __restrict__ Ttrue, const precision_t* __restrict__ ib1, const precision_t* __restrict__ wsg) {
    int sgi = blockIdx.x;
    if (sgi >= g_nhw_nseg) return;
    __shared__ precision_t sf[NH_INV * NH_SFEAT], xs[NH_INV * NH_INV_HID];
    __shared__ float vid[NH_INV], tgf[NH_INV], ws[NH_INV_HID * NH_SFEAT], b1s[NH_INV_HID];
    __shared__ unsigned int masks[6]; __shared__ int accessory[NH_INV], owner[4];
    int t = threadIdx.x, b = g_nhw_segb[sgi];
    for (int i = t; i < NH_INV_HID * NH_SFEAT; i += 128) ws[i] = to_float(wsg[i]);
    if (t < NH_INV_HID) b1s[t] = to_float(ib1[t]);
    const nh_obs_t* base = obs + (int64_t)b * NH_OBS_SIZE;
    if (t < NH_INV) {
        const nh_obs_t* g = base + NH_INV_OFF + 2 * t, *gt = base + NH_INVTRUE_OFF + 2 * t;
        int gi = (int)nh_obs_float(g[0]) | ((int)nh_obs_float(g[1]) << 8), gti = (int)nh_obs_float(gt[0]) | ((int)nh_obs_float(gt[1]) << 8);
        vid[t] = (float)max(0, min(gi, NH_GLYPH_VOCAB - 1)); tgf[t] = (float)max(0, min(gti, NH_GLYPH_VOCAB - 1));
        const nh_obs_t* src = base + NH_INVST_OFF + t * NH_ST_RAW;
        int st[NH_ST_RAW];
        for (int j = 0; j < NH_ST_RAW; j++) { int v = (int)nh_obs_float(src[j]); st[j] = v >= 128 ? v - 256 : v; }
        precision_t* f = sf + t * NH_SFEAT;
        for (int c = 0; c < 4; c++) f[c] = from_float(st[0] == c ? 1.0f : 0.0f);
        int spe_known = st[1] != -128;
        f[4] = from_float((float)spe_known);
        f[5] = from_float(spe_known ? fmaxf(fminf((float)st[1], 7.0f), -7.0f) * (1.0f / 7.0f) : 0.0f);
        f[6] = from_float(fminf(fmaxf((float)st[2], 0.0f), 30.0f) * (1.0f / 30.0f));
        f[7] = from_float((float)st[3] * (1.0f / 3.0f));
        f[8] = from_float((float)st[4] * (1.0f / 3.0f));
        for (int c = 0; c < 7; c++) f[9 + c] = from_float((float)((st[5] >> c) & 1));
        f[16] = from_float((float)st[6]);
        int ot = (int)nh_obs_float(g[0]) + ((int)nh_obs_float(g[1]) << 8) - NH_GLYPH_OBJ_OFF;
        int cat = (ot >= 0 && ot < NH_NUM_OBJECTS) ? nh_obj_armcat_dev[ot] : -1;
        for (int c = 0; c < 7; c++) f[17 + c] = from_float(cat == c ? 1.0f : 0.0f);
    }
    __syncthreads();
    precision_t* Xs = g_nhw_X + (int64_t)sgi * nhw::R * NH_INV_HID;
    for (int i = t; i < nhw::R * NH_INV_HID; i += 128) {
        int s = i / NH_INV_HID, k = i % NH_INV_HID;
        precision_t xv = from_float(0.0f);
        if (s < NH_INV) {
            int g = (int)vid[s], gt = (int)tgf[s];
            float v = to_float(Tinv[g * NH_INV_HID + k]) + b1s[k];
            if (gt != NH_GLYPH_VOCAB - 1) v += to_float(Ttrue[gt * NH_INV_HID + k]);
            for (int j = 0; j < NH_SFEAT; j++) v += ws[k * NH_SFEAT + j] * to_float(sf[s * NH_SFEAT + j]);
            xv = from_float(v > 0.0f ? v : 0.0f);
            xs[i] = xv;
        }
        Xs[i] = xv;
    }
    { unsigned int f0 = __ballot_sync(0xffffffffu, t < NH_INV && (int)vid[t] != NH_PAD_GLYPH); /* warps 0-1 cover the slots */
      __shared__ unsigned int fm[2]; if (t < 64 && t % 32 == 0) fm[t / 32] = f0;
      __syncthreads();
      if (t == 0) { int last = fm[1] ? 32 + 31 - __clz(fm[1]) : fm[0] ? 31 - __clz(fm[0]) : -1; g_nhw_nch[sgi] = (unsigned char)((last + 16) / 16); } }
    for (int i = t; i < NH_INV * NH_SFEAT; i += 128) g_nhw_sf[(int64_t)sgi * NH_INV * NH_SFEAT + i] = sf[i];
    if (t < NH_INV) { g_nhw_vid[(int64_t)sgi * NH_INV + t] = vid[t]; g_nhw_tg[(int64_t)sgi * NH_INV + t] = tgf[t]; }
    __syncthreads();
    nh_pass_metadata<false>(sf, vid, 0, masks, accessory, owner);
    NhwMeta* mt = g_nhw_meta + sgi;
    if (t < 6) mt->masks[t] = masks[t];
    if (t < NH_INV) mt->accessory[t] = accessory[t];
    if (t < 4) mt->owner[t] = owner[t];
    for (int dd = t; dd < NH_PASS_DIM; dd += 128) {
        precision_t out = from_float(0.0f);
#ifndef NH_NO_APANEL
        if (dd >= 80 + NH_PWORN_DIM) {
            int part = dd - 80 - NH_PWORN_DIM, which = part / (NH_INV_HID + NH_SFEAT), ee = part % (NH_INV_HID + NH_SFEAT), k = owner[which];
            if (!(NOPASS & 4) && k < NH_INV) out = ee < NH_INV_HID ? xs[k * NH_INV_HID + ee] : sf[k * NH_SFEAT + ee - NH_INV_HID];
        } else
#endif
        {
            int region = dd < 40 ? 0 : dd < 80 ? 1 : 2, j = region == 0 ? dd : region == 1 ? dd - 40 : dd - 80;
            if (!(NOPASS & (1 << region))) {
                unsigned long long sel = nh_pass_mask(masks, region); int count = __popcll(sel); float sum = 0.0f;
                precision_t value = from_float(0.0f);
                while (sel) {
                    int k = __ffsll((long long)sel) - 1; sel &= sel - 1;
                    if (region == 2) sum += to_float(xs[k * NH_INV_HID + j]);
                    else { float xv = j < NH_INV_HID ? to_float(xs[k * NH_INV_HID + j]) : to_float(sf[k * NH_SFEAT + j - NH_INV_HID]); value = from_float(to_float(value) + xv); }
                }
                out = region == 2 ? (count > 0 ? from_float(sum / (float)count) : from_float(0.0f)) : value;
            }
        }
        g_nhw_pass[(int64_t)sgi * NH_PASS_DIM + dd] = out;
    }
}

/* h = relu(bf16(x W1^T) + b1), v = relu(bf16(h W2^T) + b2) for one segment's 64 rows: 4 warps, weights read from global,
   per-warp scratch for the epilogues. Leaves h and v (bf16) in shared memory. */
template<int L>
__device__ void nhw_mlp(const precision_t* __restrict__ X, const precision_t* __restrict__ w1, const precision_t* __restrict__ b1,
        const precision_t* __restrict__ w2, const precision_t* __restrict__ b2, precision_t* h, precision_t* v, float* scr, int nch) {
    using namespace nvcuda; using namespace nhw;
    int warp = threadIdx.x / 32, lane = threadIdx.x % 32; float* sc = scr + warp * 256;
    for (int f = warp; f < 4 * nch; f += 4) { /* row tiles past the last filled slot are never read */
        int ti = f / 4, tj = f % 4;
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
        wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
        wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> bm;
        wmma::load_matrix_sync(a, X + ti * 16 * IN, IN); wmma::load_matrix_sync(bm, w1 + tj * 16 * IN, IN);
        wmma::mma_sync(acc, a, bm, acc);
        wmma::store_matrix_sync(sc, acc, 16, wmma::mem_row_major); __syncwarp();
        for (int e = lane; e < 256; e += 32) { int r = e / 16, c = e % 16, d = tj * 16 + c; h[(ti * 16 + r) * HL + d] = from_float(fmaxf(to_float(from_float(sc[e])) + to_float(b1[d]), 0.0f)); }
        __syncwarp();
    }
    __syncthreads();
    if (L == 1) return;
    for (int f = warp; f < 4 * nch; f += 4) {
        int ti = f / 4, tj = f % 4;
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
        for (int k = 0; k < H / 16; k++) {
            wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
            wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> bm;
            wmma::load_matrix_sync(a, h + ti * 16 * HL + k * 16, HL); wmma::load_matrix_sync(bm, w2 + tj * 16 * H + k * 16, H);
            wmma::mma_sync(acc, a, bm, acc);
        }
        wmma::store_matrix_sync(sc, acc, 16, wmma::mem_row_major); __syncwarp();
        for (int e = lane; e < 256; e += 32) { int r = e / 16, c = e % 16, d = tj * 16 + c; v[(ti * 16 + r) * HL + d] = from_float(fmaxf(to_float(from_float(sc[e])) + to_float(b2[d]), 0.0f)); }
        __syncwarp();
    }
    __syncthreads();
}

/* block per segment: MLP + sum/max pool (filled slots in order, first max wins) */
template<int L>
__global__ void __launch_bounds__(128) nhw_mlp_pool_kernel(const precision_t* __restrict__ w1, const precision_t* __restrict__ b1,
        const precision_t* __restrict__ w2, const precision_t* __restrict__ b2) {
    using namespace nhw;
    int sgi = blockIdx.x;
    if (sgi >= g_nhw_nseg) return;
    __shared__ __align__(32) precision_t h[R * HL], v[R * HL];
    __shared__ __align__(32) float scr[4 * 256];
    __shared__ float vid[NH_INV];
    int t = threadIdx.x;
    if (t < NH_INV) vid[t] = g_nhw_vid[(int64_t)sgi * NH_INV + t];
    nhw_mlp<L>(g_nhw_X + (int64_t)sgi * R * IN, w1, b1, w2, b2, h, v, scr, g_nhw_nch[sgi]);
    const precision_t* pv = L == 1 ? h : v;
    if (t < H) {
        float sm = 0.0f, mx = -1.0e30f; int arg = -1;
        for (int s = 0; s < NH_INV; s++) {
            if ((int)vid[s] == NH_PAD_GLYPH) continue;
            float x = to_float(pv[s * HL + t]); sm += x;
            if (x > mx) { mx = x; arg = s; }
        }
        g_nhw_pool[(int64_t)sgi * 2 * H + t] = from_float(sm * 0.2f);
        g_nhw_pool[(int64_t)sgi * 2 * H + H + t] = from_float(arg >= 0 ? mx : 0.0f);
        g_nhw_arg[(int64_t)sgi * H + t] = arg;
    }
}

/* thread per (sample, 2 output elements): keys, pooled slices, pass-through from the sample's segment (concat rows are only 4-byte aligned);
   ne = 2H + PASS leaves the keys to the pointer decoder, which reads them per segment (g_nhw_keys_seg) */
static bool g_nhw_keys_seg = false;
__global__ void nhw_bcast_kernel(precision_t* __restrict__ keys, precision_t* __restrict__ C, int B, int ne) {
    int NV = ne / 2;
    int64_t e = (int64_t)blockIdx.x * blockDim.x + threadIdx.x;
    if (e >= (int64_t)B * NV) return;
    int b = (int)(e / NV), i = (int)(e % NV) * 2, s = g_nhw_seg[b];
    if (i < 2 * nhw::H) *(__nv_bfloat162*)(C + (int64_t)b * NH_CONCAT + NH_MINV_OFF + i) = *(const __nv_bfloat162*)(g_nhw_pool + (int64_t)s * 2 * nhw::H + i);
    else if (i < 2 * nhw::H + NH_PASS_DIM) { int j = i - 2 * nhw::H; *(__nv_bfloat162*)(C + (int64_t)b * NH_CONCAT + nhw::PASSOFF + j) = *(const __nv_bfloat162*)(g_nhw_pass + (int64_t)s * NH_PASS_DIM + j); }
    else { int j = i - 2 * nhw::H - NH_PASS_DIM; *(__nv_bfloat162*)(keys + (int64_t)b * NH_INV * NH_INV_HID + j) = *(const __nv_bfloat162*)(g_nhw_X + (int64_t)s * nhw::R * NH_INV_HID + j); }
}

/* grid-stride over (segment, element) of the live segments: grads summed over the segment's samples (sample order) */
__global__ void nhw_gsum_kernel(const precision_t* __restrict__ gc, const precision_t* __restrict__ keygrad) {
    int64_t n = (int64_t)g_nhw_nseg * nhw::NE;
    for (int64_t e = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; e < n; e += (int64_t)gridDim.x * blockDim.x) {
        int s = (int)(e / nhw::NE), i = (int)(e % nhw::NE), b0 = g_nhw_segb[s], b1 = g_nhw_segb[s + 1];
        float acc = 0.0f;
        if (i < 2 * nhw::H) for (int b = b0; b < b1; b++) acc += to_float(gc[(int64_t)b * NH_CONCAT + NH_MINV_OFF + i]);
        else if (i < 2 * nhw::H + NH_PASS_DIM) { int j = i - 2 * nhw::H; for (int b = b0; b < b1; b++) acc += to_float(gc[(int64_t)b * NH_CONCAT + nhw::PASSOFF + j]); }
        else if (keygrad) { int j = i - 2 * nhw::H - NH_PASS_DIM; for (int b = b0; b < b1; b++) acc += to_float(keygrad[(int64_t)b * NH_INV * NH_INV_HID + j]); }
        g_nhw_gs[e] = acc;
    }
}

/* fixed grid over segments: recompute h/v, MLP backward on tensor cores, slot grads (MLP + keys + pass-through), slot relu,
   table atomics; weight grads accumulate per block, written once for the fixed-order reduce */
template<int NOPASS, int L>
__global__ void __launch_bounds__(128) nhw_bwd_kernel(const precision_t* __restrict__ w1, const precision_t* __restrict__ b1,
        const precision_t* __restrict__ w2, const precision_t* __restrict__ b2, long long* __restrict__ dTinv, long long* __restrict__ dTtrue,
        long long* __restrict__ bacc_inv) {
    using namespace nvcuda; using namespace nhw;
    __shared__ __align__(32) precision_t h[R * HL], v[R * HL];
    __shared__ __align__(32) float scr[4 * 256];
    __shared__ float dx[NH_INV * NH_INV_HID], vid[NH_INV];
    __shared__ int arg[H];
    int t = threadIdx.x, warp = t / 32, lane = t % 32; float* sc = scr + warp * 256;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc2[4], acc1;
    for (int q = 0; q < 4; q++) wmma::fill_fragment(acc2[q], 0.0f);
    wmma::fill_fragment(acc1, 0.0f);
    float db1a = 0.0f, db2a = 0.0f, dws[3] = {0.0f, 0.0f, 0.0f}, dbi = 0.0f;
    int nseg = g_nhw_nseg;
    for (int sgi = blockIdx.x; sgi < nseg; sgi += gridDim.x) {
        const precision_t* X = g_nhw_X + (int64_t)sgi * R * IN; const float* gs = g_nhw_gs + (int64_t)sgi * NE;
        if (t < NH_INV) vid[t] = g_nhw_vid[(int64_t)sgi * NH_INV + t];
        if (t < H) arg[t] = g_nhw_arg[(int64_t)sgi * H + t];
        const int nch = g_nhw_nch[sgi], nr = 16 * nch; /* rows past nr carry exactly zero gradient: skipped tiles add nothing */
        nhw_mlp<L>(X, w1, b1, w2, b2, h, v, scr, nch);
if (L == 1) {
        for (int i = t; i < R * H; i += 128) { /* one layer: dh in place of h = relu'(h) (0.2 g_sum + [argmax] g_max) */
            int r = i / H, d = i % H; float g = 0.0f;
            if (r < NH_INV && (int)vid[r] != NH_PAD_GLYPH) { g = 0.2f * gs[d]; if (arg[d] == r) g += gs[H + d]; }
            g = to_float(from_float(g)); g = to_float(h[r * HL + d]) > 0.0f ? g : 0.0f;
            h[r * HL + d] = from_float(g);
        }
        __syncthreads();
} else {
        for (int i = t; i < nr * H; i += 128) { /* dv in place of v: relu'(v) (0.2 g_sum + [argmax] g_max), rounded as nh_ent_bwd_fused */
            int r = i / H, d = i % H; float g = 0.0f;
            if (r < NH_INV && (int)vid[r] != NH_PAD_GLYPH) { g = 0.2f * gs[d]; if (arg[d] == r) g += gs[H + d]; }
            g = to_float(from_float(g)); g = to_float(v[r * HL + d]) > 0.0f ? g : 0.0f;
            v[r * HL + d] = from_float(g);
        }
        __syncthreads();
        if (t < H) { float s = 0.0f; for (int r = 0; r < nr; r++) s += to_float(v[r * HL + t]); db2a += s; }
        for (int q = 0; q < 4; q++) { /* dW2 += dv^T h: warp owns output row tile `warp`, col tiles 0..3 */
            for (int k = 0; k < nch; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::col_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, v + k * 16 * HL + warp * 16, HL); wmma::load_matrix_sync(bm, h + k * 16 * HL + q * 16, HL);
                wmma::mma_sync(acc2[q], a, bm, acc2[q]);
            }
        }
        __syncthreads();
        precision_t dhr[4][8]; /* dh = relu'(h) (dv W2): computed into registers first, h is still being read */
        for (int f = warp, n = 0; f < 4 * nch; f += 4, n++) {
            int ti = f / 4, tj = f % 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, v + ti * 16 * HL + k * 16, HL); wmma::load_matrix_sync(bm, w2 + k * 16 * H + tj * 16, H);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(sc, cf, 16, wmma::mem_row_major); __syncwarp();
            for (int e = lane, j = 0; e < 256; e += 32, j++) { int r = ti * 16 + e / 16, d = tj * 16 + e % 16; dhr[n][j] = from_float(to_float(h[r * HL + d]) > 0.0f ? to_float(from_float(sc[e])) : 0.0f); }
            __syncwarp();
        }
        __syncthreads();
        for (int f = warp, n = 0; f < 4 * nch; f += 4, n++) { int ti = f / 4, tj = f % 4; for (int e = lane, j = 0; e < 256; e += 32, j++) h[(ti * 16 + e / 16) * HL + tj * 16 + e % 16] = dhr[n][j]; }
        __syncthreads(); /* h now holds dh */
}
        if (t < H) { float s = 0.0f; for (int r = 0; r < (L == 1 ? R : nr); r++) s += to_float(h[r * HL + t]); db1a += s; }
        for (int k = 0; k < (L == 1 ? R / 16 : nch); k++) { /* dW1 += dh^T x: warp owns output row tile `warp` */
            wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::col_major> a;
            wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
            wmma::load_matrix_sync(a, h + k * 16 * HL + warp * 16, HL); wmma::load_matrix_sync(bm, X + k * 16 * IN, IN);
            wmma::mma_sync(acc1, a, bm, acc1);
        }
        if (L == 2 && warp >= nch) { for (int e = lane; e < 256; e += 32) { int r = warp * 16 + e / 16; if (r < NH_INV) dx[r * NH_INV_HID + e % 16] = 0.0f; } }
        else { /* dx_mlp = dh W1: warp owns row tile `warp` */
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, h + warp * 16 * HL + k * 16, HL); wmma::load_matrix_sync(bm, w1 + k * 16 * IN, IN);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(sc, cf, 16, wmma::mem_row_major); __syncwarp();
            for (int e = lane; e < 256; e += 32) { int r = warp * 16 + e / 16; if (r < NH_INV) dx[r * NH_INV_HID + e % 16] = sc[e]; }
        }
        __syncthreads();
        const NhwMeta* mt = g_nhw_meta + sgi;
        unsigned long long wield = nh_pass_mask(mt->masks, 0), quiver = nh_pass_mask(mt->masks, 1), worn = nh_pass_mask(mt->masks, 2);
        int count = __popcll(worn);
        const float* gpass = gs + 2 * H; const float* gkey = gs + 2 * H + NH_PASS_DIM;
        const float* tgs = g_nhw_tg + (int64_t)sgi * NH_INV;
        for (int i = t; i < NH_INV * NH_INV_HID; i += 128) {
            int s = i / NH_INV_HID, k = i % NH_INV_HID;
            float g = dx[i] + gkey[i];
            if ((int)vid[s] != NH_PAD_GLYPH) {
                unsigned long long bit = 1ULL << s;
                if (!(NOPASS & 1) && (wield & bit)) g += gpass[k];
                if (!(NOPASS & 2) && (quiver & bit)) g += gpass[40 + k];
                if (!(NOPASS & 4) && (worn & bit) && count > 0) g += gpass[80 + k] / (float)count;
#ifndef NH_NO_APANEL
                int ac = mt->accessory[s];
                if (!(NOPASS & 4) && ac >= 0) g += gpass[80 + NH_PWORN_DIM + ac * (NH_INV_HID + NH_SFEAT) + k];
#endif
            }
            g = to_float(X[i]) > 0.0f ? g : 0.0f;
            dx[i] = g;
            if (g != 0.0f) {
                nh_fxp_atomic_add(&dTinv[(int64_t)(int)vid[s] * NH_INV_HID + k], g);
                int gt = (int)tgs[s];
                if (gt != NH_GLYPH_VOCAB - 1) nh_fxp_atomic_add(&dTtrue[(int64_t)gt * NH_INV_HID + k], g);
            }
        }
        __syncthreads();
        const precision_t* sf = g_nhw_sf + (int64_t)sgi * NH_INV * NH_SFEAT;
        for (int q = 0; q < 3; q++) {
            int o = q * 128 + t;
            if (o < NH_INV_HID * NH_SFEAT) { int k = o / NH_SFEAT, j = o % NH_SFEAT; float s = 0.0f; for (int r = 0; r < NH_INV; r++) s += dx[r * NH_INV_HID + k] * to_float(sf[r * NH_SFEAT + j]); dws[q] += s; }
        }
        if (t < NH_INV_HID) { float s = 0.0f; for (int r = 0; r < NH_INV; r++) s += dx[r * NH_INV_HID + t]; dbi += s; }
        __syncthreads();
    }
    float* part = g_nhw_part + (size_t)blockIdx.x * NPART; /* [dW1 64x16 | dW2 64x64 | db1 | db2 | dWs 16x24] */
    wmma::store_matrix_sync(part + warp * 16 * IN, acc1, IN, wmma::mem_row_major);
    for (int q = 0; q < 4; q++) wmma::store_matrix_sync(part + H * IN + warp * 16 * H + q * 16, acc2[q], H, wmma::mem_row_major);
    if (t < H) { part[H * IN + H * H + t] = db1a; part[H * IN + H * H + H + t] = db2a; }
    for (int q = 0; q < 3; q++) { int o = q * 128 + t; if (o < NH_INV_HID * NH_SFEAT) part[H * IN + H * H + 2 * H + o] = dws[q]; }
    if (t < NH_INV_HID && dbi != 0.0f) nh_fxp_atomic_add(&bacc_inv[t], dbi);
}

__global__ void __launch_bounds__(256) nhw_reduce_kernel(int G, precision_t* __restrict__ dw1, precision_t* __restrict__ dw2, precision_t* __restrict__ db1,
        precision_t* __restrict__ db2, precision_t* __restrict__ dws) {
    using namespace nhw;
    __shared__ float part[32][9];
    int el = threadIdx.x / 8, sub = threadIdx.x % 8, e = blockIdx.x * 32 + el;
    float s = 0.0f;
    if (e < NPART) for (int g = sub; g < G; g += 8) s += g_nhw_part[(size_t)g * NPART + e];
    part[el][sub] = s;
    __syncthreads();
    if (sub || e >= NPART) return;
    float t = 0.0f; for (int k = 0; k < 8; k++) t += part[el][k];
    if (e < H * IN) dw1[e] = from_float(t);
    else if (e < H * IN + H * H) dw2[e - H * IN] = from_float(t);
    else if (e < H * IN + H * H + H) db1[e - H * IN - H * H] = from_float(t);
    else if (e < H * IN + H * H + 2 * H) db2[e - H * IN - H * H - H] = from_float(t);
    else dws[e - H * IN - H * H - 2 * H] = from_float(t);
}

template<int NOPASS, int L = 2>
static void nh_inv_wide_forward(const nh_obs_t* obs, const precision_t* Tinv, const precision_t* Ttrue, const precision_t* ib1,
        const precision_t* ws, const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        precision_t* keys, precision_t* C, int B, cudaStream_t stream, bool keys_seg) {
    assert(B <= nhpk::BMAX && g_nhw_ready && "nh_inv_wide_init before capture");
    nhif_mark_kernel<<<(B * 32 + 255) / 256, 256, 0, stream>>>(obs, B);
    static int seg2 = getenv("NH_SEG2") ? atoi(getenv("NH_SEG2")) : 1;
    if (seg2) { int nb = (B + 1023) / 1024; nhw_seg_a_kernel<<<nb, 1024, 0, stream>>>(B); nhw_seg_b_kernel<<<nb, 1024, 0, stream>>>(B); }
    else nhw_seg_kernel<<<1, 1024, 0, stream>>>(B);
    nhw_slots_kernel<NOPASS><<<B, 128, 0, stream>>>(obs, Tinv, Ttrue, ib1, ws);
    nhw_mlp_pool_kernel<L><<<B, 128, 0, stream>>>(w1, b1, w2, b2);
    bool check = nh_inv_fused_mode() == 2;
    g_nhw_keys_seg = keys_seg && !check;
    int ne = g_nhw_keys_seg ? 2 * nhw::H + NH_PASS_DIM : nhw::NE;
    nhw_bcast_kernel<<<(int)(((int64_t)B * (ne / 2) + 255) / 256), 256, 0, stream>>>(check ? g_nhif_keys_sc : keys, check ? g_nhif_c_sc : C, B, ne);
    if (check) {
        nhif_compare_kernel<<<256, 256, 0, stream>>>(keys, g_nhif_keys_sc, (int64_t)B * NH_INV, NH_INV_HID, NH_INV_HID, 0);
        nhif_compare_kernel<<<128, 256, 0, stream>>>(C + NH_MINV_OFF, g_nhif_c_sc + NH_MINV_OFF, B, 2 * NH_MV, NH_CONCAT, 1);
        nhif_compare_kernel<<<128, 256, 0, stream>>>(C + nhw::PASSOFF, g_nhif_c_sc + nhw::PASSOFF, B, NH_PASS_DIM, NH_CONCAT, 2);
    }
}
template<int NOPASS, int L = 2>
static void nh_inv_wide_backward(const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        const precision_t* gc, const precision_t* keygrad, long long* dTinv, long long* dTtrue, long long* bacc_inv,
        precision_t* dw1, precision_t* dw2, precision_t* db1, precision_t* db2, precision_t* dws, int B, cudaStream_t stream) {
    nhw_gsum_kernel<<<1024, 256, 0, stream>>>(gc, keygrad);
    static int gb = 0;
    if (!gb) { if (getenv("NH_INV_GB") || !(getenv("PUF_LEARNER_GRIDS") ? atoi(getenv("PUF_LEARNER_GRIDS")) : 1)) gb = nhw_gb();
        else { int per = 0; assert(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&per, nhw_bwd_kernel<NOPASS, L>, 128, 0) == cudaSuccess);
            gb = per * puf_grid_sms(); if (gb > nhw::GBMAX) gb = nhw::GBMAX; } }
    nhw_bwd_kernel<NOPASS, L><<<gb, 128, 0, stream>>>(w1, b1, w2, b2, dTinv, dTtrue, bacc_inv);
    nhw_reduce_kernel<<<(nhw::NPART + 31) / 32, 256, 0, stream>>>(gb, dw1, dw2, db1, db2, dws);
}

void nethack_tt_report(long epoch);
void nethack_nhw_report(long epoch) { nethack_tt_report(epoch); }

/* NH_INV_FUSED=3: one-layer slot encoder (pooled h feeds the concat; mv2 unused, its grads are zero) */
static void nh_inv_wide_forward_sel(const nh_obs_t* obs, const precision_t* Tinv, const precision_t* Ttrue, const precision_t* ib1,
        const precision_t* ws, const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        precision_t* keys, precision_t* C, int B, cudaStream_t stream, bool keys_seg = false) {
    if (nh_inv_fused_mode() == 3) nh_inv_wide_forward<NH_INV_NOPASS, 1>(obs, Tinv, Ttrue, ib1, ws, w1, b1, w2, b2, keys, C, B, stream, keys_seg);
    else nh_inv_wide_forward<NH_INV_NOPASS, 2>(obs, Tinv, Ttrue, ib1, ws, w1, b1, w2, b2, keys, C, B, stream, keys_seg);
}
static void nh_inv_wide_backward_sel(const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        const precision_t* gc, const precision_t* keygrad, long long* dTinv, long long* dTtrue, long long* bacc_inv,
        precision_t* dw1, precision_t* dw2, precision_t* db1, precision_t* db2, precision_t* dws, int B, cudaStream_t stream) {
    if (nh_inv_fused_mode() == 3) nh_inv_wide_backward<NH_INV_NOPASS, 1>(w1, b1, w2, b2, gc, keygrad, dTinv, dTtrue, bacc_inv, dw1, dw2, db1, db2, dws, B, stream);
    else nh_inv_wide_backward<NH_INV_NOPASS, 2>(w1, b1, w2, b2, gc, keygrad, dTinv, dTtrue, bacc_inv, dw1, dw2, db1, db2, dws, B, stream);
}
