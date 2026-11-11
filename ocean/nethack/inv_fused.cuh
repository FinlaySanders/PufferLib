// NH_INV_FUSED: training inventory encoder in two kernels. Forward builds each slot vector from the raw obs bytes (glyph tables +
// state features), runs the 16->64->64 MLP on tensor cores and pools sum/max in the same block; only the slot vectors (decoder
// keys) and the concat slices leave the block. Backward recomputes everything and keeps per-slot grads on chip. Blocks own
// NHIF_S consecutive samples; samples whose raw inventory bytes equal the previous sample's share one computation (forward
// outputs copied, gradients summed before the shared backward). 1 = on, 2 = old path live + fused forward compared (INV_CHECK).
namespace nhif {
constexpr int S = 16, T = 256, R = 64, H = 64, IN = NH_INV_HID, HL = H + 8, XL = IN + 8, SL = H + 4;
constexpr int RAW = NH_INV * 2 + NH_INV * NH_ST_RAW + NH_INV * 2; /* glyphs | state | true glyphs, contiguous from NH_INV_OFF */
constexpr int NPART = H * IN + H * H + 2 * H + NH_INV_HID * NH_SFEAT, GMAX = nhpk::BMAX / S;
constexpr int PASSOFF = NH_MINV_OFF + 2 * NH_MV;
}
static_assert(NH_INVST_OFF == NH_INV_OFF + NH_INV * 2 && NH_INVTRUE_OFF == NH_INVST_OFF + NH_INV * NH_ST_RAW, "inventory obs layout");
__device__ int g_nhif_same[nhpk::BMAX];
__device__ float g_nhif_part[nhif::GMAX * nhif::NPART];
__device__ float g_nhif_stats[4][4];
static int nh_inv_fused_mode() { static int m = getenv("NH_INV_FUSED") ? atoi(getenv("NH_INV_FUSED")) : 1; return m; }

/* warp per sample: raw inventory bytes equal to the previous sample's */
__global__ void nhif_mark_kernel(const nh_obs_t* __restrict__ obs, int B) {
    int w = (blockIdx.x * blockDim.x + threadIdx.x) / 32, lane = threadIdx.x % 32;
    if (w >= B) return;
    int diff = w == 0;
    if (!diff) {
        const nh_obs_t* cur = obs + (int64_t)w * NH_OBS_SIZE + NH_INV_OFF, *prev = cur - NH_OBS_SIZE;
        for (int i = lane; i < nhif::RAW; i += 32) diff |= cur[i] != prev[i];
        diff = __any_sync(0xffffffff, diff);
    }
    if (lane == 0) g_nhif_same[w] = !diff;
}

struct NhifSmem {
    precision_t w1[nhif::H * nhif::XL], w2[nhif::H * nhif::HL], x[nhif::R * nhif::XL], h[nhif::R * nhif::HL];
    float st[nhif::R * nhif::SL];
    precision_t sf[NH_INV * NH_SFEAT];
    float vid[NH_INV], tgf[NH_INV], ws[NH_INV_HID * NH_SFEAT], b1s[NH_INV_HID];
    unsigned int masks[6]; int accessory[NH_INV], owner[4], amax[nhif::H];
};

/* slot inputs of sample b into shared memory: glyph ids, state features (as nh_inv_sfeat_kernel), slot vectors (as nh_inv_gather) */
__device__ void nhif_slots(NhifSmem& m, const nh_obs_t* __restrict__ obs, int b, const precision_t* __restrict__ Tinv,
        const precision_t* __restrict__ Ttrue) {
    int t = threadIdx.x;
    const nh_obs_t* base = obs + (int64_t)b * NH_OBS_SIZE;
    if (t < NH_INV) {
        const nh_obs_t* g = base + NH_INV_OFF + 2 * t, *gt = base + NH_INVTRUE_OFF + 2 * t;
        int gi = (int)nh_obs_float(g[0]) | ((int)nh_obs_float(g[1]) << 8);
        int gti = (int)nh_obs_float(gt[0]) | ((int)nh_obs_float(gt[1]) << 8);
        m.vid[t] = (float)max(0, min(gi, NH_GLYPH_VOCAB - 1)); m.tgf[t] = (float)max(0, min(gti, NH_GLYPH_VOCAB - 1));
        const nh_obs_t* src = base + NH_INVST_OFF + t * NH_ST_RAW;
        int st[NH_ST_RAW];
        for (int j = 0; j < NH_ST_RAW; j++) { int v = (int)nh_obs_float(src[j]); st[j] = v >= 128 ? v - 256 : v; }
        precision_t* f = m.sf + t * NH_SFEAT;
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
    for (int i = t; i < nhif::R * NH_INV_HID; i += nhif::T) {
        int s = i / NH_INV_HID, k = i % NH_INV_HID;
        precision_t xv = from_float(0.0f);
        if (s < NH_INV) {
            int g = (int)m.vid[s], gt = (int)m.tgf[s];
            float v = to_float(Tinv[g * NH_INV_HID + k]) + m.b1s[k];
            if (gt != NH_GLYPH_VOCAB - 1) v += to_float(Ttrue[gt * NH_INV_HID + k]);
            for (int j = 0; j < NH_SFEAT; j++) v += m.ws[k * NH_SFEAT + j] * to_float(m.sf[s * NH_SFEAT + j]);
            xv = from_float(v > 0.0f ? v : 0.0f);
        }
        m.x[s * nhif::XL + k] = xv;
    }
    __syncthreads();
}

/* h = relu(bf16(x W1^T) + b1) into m.h, then v = relu(bf16(h W2^T) + b2) as floats in m.st */
__device__ void nhif_mlp(NhifSmem& m, const precision_t* __restrict__ b1g, const precision_t* __restrict__ b2g) {
    using namespace nvcuda; using namespace nhif;
    int t = threadIdx.x, warp = t / 32;
    for (int f = warp; f < (R / 16) * (H / 16); f += T / 32) {
        int ti = f / (H / 16), tj = f % (H / 16);
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
        wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
        wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> bm;
        wmma::load_matrix_sync(a, m.x + ti * 16 * XL, XL); wmma::load_matrix_sync(bm, m.w1 + tj * 16 * XL, XL);
        wmma::mma_sync(acc, a, bm, acc);
        wmma::store_matrix_sync(m.st + ti * 16 * SL + tj * 16, acc, SL, wmma::mem_row_major);
    }
    __syncthreads();
    for (int i = t; i < R * H; i += T) { int r = i / H, d = i % H; m.h[r * HL + d] = from_float(fmaxf(to_float(from_float(m.st[r * SL + d])) + to_float(b1g[d]), 0.0f)); }
    __syncthreads();
    for (int f = warp; f < (R / 16) * (H / 16); f += T / 32) {
        int ti = f / (H / 16), tj = f % (H / 16);
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
        for (int k = 0; k < H / 16; k++) {
            wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
            wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> bm;
            wmma::load_matrix_sync(a, m.h + ti * 16 * HL + k * 16, HL); wmma::load_matrix_sync(bm, m.w2 + tj * 16 * HL + k * 16, HL);
            wmma::mma_sync(acc, a, bm, acc);
        }
        wmma::store_matrix_sync(m.st + ti * 16 * SL + tj * 16, acc, SL, wmma::mem_row_major);
    }
    __syncthreads();
    for (int i = t; i < R * H; i += T) { int r = i / H, d = i % H; m.st[r * SL + d] = to_float(from_float(fmaxf(to_float(from_float(m.st[r * SL + d])) + to_float(b2g[d]), 0.0f))); }
    __syncthreads();
}

__device__ void nhif_load_weights(NhifSmem& m, const precision_t* w1g, const precision_t* w2g, const precision_t* wsg, const precision_t* b1g) {
    using namespace nhif;
    int t = threadIdx.x;
    for (int i = t; i < H * IN / 8; i += T) *(uint4*)(m.w1 + (i / 2) * XL + (i % 2) * 8) = ((const uint4*)w1g)[i];
    for (int i = t; i < H * H / 8; i += T) *(uint4*)(m.w2 + (i / 8) * HL + (i % 8) * 8) = ((const uint4*)w2g)[i];
    for (int i = t; i < NH_INV_HID * NH_SFEAT; i += T) m.ws[i] = to_float(wsg[i]);
    if (t < NH_INV_HID) m.b1s[t] = to_float(b1g[t]);
}

template<int NOPASS>
__global__ void __launch_bounds__(nhif::T) nhif_fwd_kernel(const nh_obs_t* __restrict__ obs, const precision_t* __restrict__ Tinv,
        const precision_t* __restrict__ Ttrue, const precision_t* __restrict__ ib1, const precision_t* __restrict__ wsg,
        const precision_t* __restrict__ w1g, const precision_t* __restrict__ b1g, const precision_t* __restrict__ w2g,
        const precision_t* __restrict__ b2g, precision_t* __restrict__ keys, precision_t* __restrict__ C, int B) {
    using namespace nhif;
    extern __shared__ __align__(128) unsigned char smem_raw[];
    NhifSmem& m = *(NhifSmem*)smem_raw;
    int t = threadIdx.x, b0 = blockIdx.x * S, b1 = min(b0 + S, B);
    nhif_load_weights(m, w1g, w2g, wsg, ib1);
    __syncthreads();
    for (int b = b0; b < b1;) {
        int e = b + 1;
        while (e < b1 && g_nhif_same[e]) e++;
        nhif_slots(m, obs, b, Tinv, Ttrue);
        nh_pass_metadata<false>(m.sf, m.vid, 0, m.masks, m.accessory, m.owner);
        nhif_mlp(m, b1g, b2g);
        /* pooled sum (x0.2) / max over filled slots, slot order, first max wins; pass-through as nh_pass_fast_kernel */
        float pool = 0.0f; int d = t % H;
        if (t < H) {
            float sm = 0.0f, mx = -1.0e30f; int arg = -1;
            for (int s = 0; s < NH_INV; s++) {
                if ((int)m.vid[s] == NH_PAD_GLYPH) continue;
                float v = m.st[s * SL + d]; sm += v;
                if (v > mx) { mx = v; arg = s; }
            }
            m.amax[d] = arg; pool = sm * 0.2f;
            m.st[NH_INV * SL + d] = arg >= 0 ? mx : 0.0f; /* row 55.. are padding rows: scratch for the max */
        }
        __syncthreads();
        for (int bb = b; bb < e; bb++) {
            precision_t* cb = C + (int64_t)bb * NH_CONCAT;
            if (t < H) { cb[NH_MINV_OFF + d] = from_float(pool); cb[NH_MINV_OFF + H + d] = from_float(m.st[NH_INV * SL + d]); }
            for (int i = t; i < NH_INV * NH_INV_HID; i += T) keys[(int64_t)bb * NH_INV * NH_INV_HID + i] = m.x[(i / NH_INV_HID) * XL + i % NH_INV_HID];
        }
        for (int dd = t; dd < NH_PASS_DIM; dd += T) {
            precision_t out = from_float(0.0f);
#ifndef NH_NO_APANEL
            if (dd >= 80 + NH_PWORN_DIM) {
                int part = dd - 80 - NH_PWORN_DIM, which = part / (NH_INV_HID + NH_SFEAT), ee = part % (NH_INV_HID + NH_SFEAT), k = m.owner[which];
                if (!(NOPASS & 4) && k < NH_INV) out = ee < NH_INV_HID ? m.x[k * XL + ee] : m.sf[k * NH_SFEAT + ee - NH_INV_HID];
            } else
#endif
            {
                int region = dd < 40 ? 0 : dd < 80 ? 1 : 2, j = region == 0 ? dd : region == 1 ? dd - 40 : dd - 80;
                if (!(NOPASS & (1 << region))) {
                    unsigned long long sel = nh_pass_mask(m.masks, region); int count = __popcll(sel); float sum = 0.0f;
                    precision_t value = from_float(0.0f);
                    while (sel) {
                        int k = __ffsll((long long)sel) - 1; sel &= sel - 1;
                        if (region == 2) sum += to_float(m.x[k * XL + j]);
                        else { float xv = j < NH_INV_HID ? to_float(m.x[k * XL + j]) : to_float(m.sf[k * NH_SFEAT + j - NH_INV_HID]); value = from_float(to_float(value) + xv); }
                    }
                    out = region == 2 ? (count > 0 ? from_float(sum / (float)count) : from_float(0.0f)) : value;
                }
            }
            for (int bb = b; bb < e; bb++) C[(int64_t)bb * NH_CONCAT + PASSOFF + dd] = out;
        }
        __syncthreads();
        b = e;
    }
}

struct NhifBwdSmem {
    NhifSmem f;
    precision_t dv[nhif::R * nhif::HL], dh[nhif::R * nhif::HL];
    float gpool[2 * nhif::H], gpass[NH_PASS_DIM], gkey[NH_INV * NH_INV_HID], dx[NH_INV * NH_INV_HID];
};

/* segment-summed grads -> MLP backward on tensor cores -> slot grads (MLP + decoder keys + pass-through) -> relu mask ->
   per-block weight/bias partials, fixed-point table atomics. Nothing per-slot is written to global memory. */
template<int NOPASS>
__global__ void __launch_bounds__(nhif::T) nhif_bwd_kernel(const nh_obs_t* __restrict__ obs, const precision_t* __restrict__ Tinv,
        const precision_t* __restrict__ Ttrue, const precision_t* __restrict__ ib1, const precision_t* __restrict__ wsg,
        const precision_t* __restrict__ w1g, const precision_t* __restrict__ b1g, const precision_t* __restrict__ w2g,
        const precision_t* __restrict__ b2g, const precision_t* __restrict__ gc, const precision_t* __restrict__ keygrad,
        long long* __restrict__ dTinv, long long* __restrict__ dTtrue, long long* __restrict__ bacc_inv, int B) {
    using namespace nvcuda; using namespace nhif;
    extern __shared__ __align__(128) unsigned char smem_raw[];
    NhifBwdSmem& m = *(NhifBwdSmem*)smem_raw;
    NhifSmem& f = m.f;
    int t = threadIdx.x, warp = t / 32, b0 = blockIdx.x * S, b1 = min(b0 + S, B);
    nhif_load_weights(f, w1g, w2g, wsg, ib1);
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc2[2], acc1;
    wmma::fill_fragment(acc2[0], 0.0f); wmma::fill_fragment(acc2[1], 0.0f); wmma::fill_fragment(acc1, 0.0f);
    float db1a = 0.0f, db2a = 0.0f, dws[2] = {0.0f, 0.0f}, dbi = 0.0f;
    __syncthreads();
    for (int b = b0; b < b1;) {
        int e = b + 1;
        while (e < b1 && g_nhif_same[e]) e++;
        for (int i = t; i < 2 * H + NH_PASS_DIM + NH_INV * NH_INV_HID; i += T) { /* grads summed over the segment, sample order */
            float s = 0.0f;
            if (i < 2 * H) { for (int bb = b; bb < e; bb++) s += to_float(gc[(int64_t)bb * NH_CONCAT + NH_MINV_OFF + i]); m.gpool[i] = s; }
            else if (i < 2 * H + NH_PASS_DIM) { int j = i - 2 * H; for (int bb = b; bb < e; bb++) s += to_float(gc[(int64_t)bb * NH_CONCAT + PASSOFF + j]); m.gpass[j] = s; }
            else { int j = i - 2 * H - NH_PASS_DIM; if (keygrad) for (int bb = b; bb < e; bb++) s += to_float(keygrad[(int64_t)bb * NH_INV * NH_INV_HID + j]); m.gkey[j] = s; }
        }
        nhif_slots(f, obs, b, Tinv, Ttrue);
        nh_pass_metadata<true>(f.sf, f.vid, 0, f.masks, f.accessory, f.owner);
        nhif_mlp(f, b1g, b2g);
        if (t < H) { /* argmax as the forward: filled slots in order, first max */
            float mx = -1.0e30f; int arg = -1;
            for (int s = 0; s < NH_INV; s++) { if ((int)f.vid[s] == NH_PAD_GLYPH) continue; float v = f.st[s * SL + t]; if (v > mx) { mx = v; arg = s; } }
            f.amax[t] = arg;
        }
        __syncthreads();
        for (int i = t; i < R * H; i += T) { /* dv = relu'(v) (0.2 g_sum + [argmax] g_max), rounded as nh_ent_bwd_fused */
            int r = i / H, d = i % H; float g = 0.0f;
            if (r < NH_INV && (int)f.vid[r] != NH_PAD_GLYPH) { g = 0.2f * m.gpool[d]; if (f.amax[d] == r) g += m.gpool[H + d]; }
            g = to_float(from_float(g)); g = f.st[r * SL + d] > 0.0f ? g : 0.0f;
            m.dv[r * HL + d] = from_float(g);
        }
        __syncthreads();
        if (t < H) { float s = 0.0f; for (int r = 0; r < R; r++) s += to_float(m.dv[r * HL + t]); db2a += s; }
        for (int q = 0; q < 2; q++) { /* dW2 += dv^T h */
            int tt = warp * 2 + q, ti = tt / 4, tj = tt % 4;
            for (int k = 0; k < R / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::col_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, m.dv + k * 16 * HL + ti * 16, HL); wmma::load_matrix_sync(bm, f.h + k * 16 * HL + tj * 16, HL);
                wmma::mma_sync(acc2[q], a, bm, acc2[q]);
            }
        }
        for (int fr = warp; fr < (R / 16) * (H / 16); fr += T / 32) { /* dh = dv W2 */
            int ti = fr / (H / 16), tj = fr % (H / 16);
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, m.dv + ti * 16 * HL + k * 16, HL); wmma::load_matrix_sync(bm, f.w2 + k * 16 * HL + tj * 16, HL);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(f.st + ti * 16 * SL + tj * 16, cf, SL, wmma::mem_row_major);
        }
        __syncthreads();
        for (int i = t; i < R * H; i += T) { int r = i / H, d = i % H; float g = to_float(f.h[r * HL + d]) > 0.0f ? to_float(from_float(f.st[r * SL + d])) : 0.0f; m.dh[r * HL + d] = from_float(g); }
        __syncthreads();
        if (t < H) { float s = 0.0f; for (int r = 0; r < R; r++) s += to_float(m.dh[r * HL + t]); db1a += s; }
        if (warp < 4) { /* dW1 += dh^T x */
            for (int k = 0; k < R / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::col_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, m.dh + k * 16 * HL + warp * 16, HL); wmma::load_matrix_sync(bm, f.x + k * 16 * XL, XL);
                wmma::mma_sync(acc1, a, bm, acc1);
            }
        } else { /* dx_mlp = dh W1 into st[:, 0:16] */
            int ti = warp - 4;
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> cf; wmma::fill_fragment(cf, 0.0f);
            for (int k = 0; k < H / 16; k++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> a;
                wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::row_major> bm;
                wmma::load_matrix_sync(a, m.dh + ti * 16 * HL + k * 16, HL); wmma::load_matrix_sync(bm, f.w1 + k * 16 * XL, XL);
                wmma::mma_sync(cf, a, bm, cf);
            }
            wmma::store_matrix_sync(f.st + ti * 16 * SL, cf, SL, wmma::mem_row_major);
        }
        __syncthreads();
        unsigned long long wield = nh_pass_mask(f.masks, 0), quiver = nh_pass_mask(f.masks, 1), worn = nh_pass_mask(f.masks, 2);
        int count = __popcll(worn);
        for (int i = t; i < NH_INV * NH_INV_HID; i += T) { /* slot grads: MLP + decoder keys + pass-through, then the slot relu */
            int s = i / NH_INV_HID, k = i % NH_INV_HID;
            float g = f.st[s * SL + k] + m.gkey[i];
            if ((int)f.vid[s] != NH_PAD_GLYPH) {
                unsigned long long bit = 1ULL << s;
                if (!(NOPASS & 1) && (wield & bit)) g += m.gpass[k];
                if (!(NOPASS & 2) && (quiver & bit)) g += m.gpass[40 + k];
                if (!(NOPASS & 4) && (worn & bit) && count > 0) g += m.gpass[80 + k] / (float)count;
#ifndef NH_NO_APANEL
                if (!(NOPASS & 4) && f.accessory[s] >= 0) g += m.gpass[80 + NH_PWORN_DIM + f.accessory[s] * (NH_INV_HID + NH_SFEAT) + k];
#endif
            }
            g = to_float(f.x[s * XL + k]) > 0.0f ? g : 0.0f;
            m.dx[i] = g;
            if (g != 0.0f) {
                nh_fxp_atomic_add(&dTinv[(int64_t)(int)f.vid[s] * NH_INV_HID + k], g);
                int gt = (int)f.tgf[s];
                if (gt != NH_GLYPH_VOCAB - 1) nh_fxp_atomic_add(&dTtrue[(int64_t)gt * NH_INV_HID + k], g);
            }
        }
        __syncthreads();
        for (int q = 0; q < 2; q++) { /* dWs[k][j] += sum_s dx[s][k] sfeat[s][j]; inventory bias */
            int o = q * T + t;
            if (o < NH_INV_HID * NH_SFEAT) { int k = o / NH_SFEAT, j = o % NH_SFEAT; float s = 0.0f; for (int r = 0; r < NH_INV; r++) s += m.dx[r * NH_INV_HID + k] * to_float(f.sf[r * NH_SFEAT + j]); dws[q] += s; }
        }
        if (t < NH_INV_HID) { float s = 0.0f; for (int r = 0; r < NH_INV; r++) s += m.dx[r * NH_INV_HID + t]; dbi += s; }
        __syncthreads();
        b = e;
    }
    float* part = g_nhif_part + (size_t)blockIdx.x * NPART; /* [dW1 64x16 | dW2 64x64 | db1 | db2 | dWs 16x24] */
    if (warp < 4) wmma::store_matrix_sync(part + warp * 16 * IN, acc1, IN, wmma::mem_row_major);
    for (int q = 0; q < 2; q++) { int tt = warp * 2 + q; wmma::store_matrix_sync(part + H * IN + (tt / 4) * 16 * H + (tt % 4) * 16, acc2[q], H, wmma::mem_row_major); }
    if (t < H) { part[H * IN + H * H + t] = db1a; part[H * IN + H * H + H + t] = db2a; }
    for (int q = 0; q < 2; q++) { int o = q * T + t; if (o < NH_INV_HID * NH_SFEAT) part[H * IN + H * H + 2 * H + o] = dws[q]; }
    if (t < NH_INV_HID && dbi != 0.0f) nh_fxp_atomic_add(&bacc_inv[t], dbi);
}

__global__ void nhif_reduce_kernel(int G, precision_t* __restrict__ dw1, precision_t* __restrict__ dw2, precision_t* __restrict__ db1,
        precision_t* __restrict__ db2, precision_t* __restrict__ dws) {
    using namespace nhif;
    int e = blockIdx.x * blockDim.x + threadIdx.x;
    if (e >= NPART) return;
    float s = 0.0f;
    for (int g = 0; g < G; g++) s += g_nhif_part[(size_t)g * NPART + e];
    if (e < H * IN) dw1[e] = from_float(s);
    else if (e < H * IN + H * H) dw2[e - H * IN] = from_float(s);
    else if (e < H * IN + H * H + H) db1[e - H * IN - H * H] = from_float(s);
    else if (e < H * IN + H * H + 2 * H) db2[e - H * IN - H * H - H] = from_float(s);
    else dws[e - H * IN - H * H - 2 * H] = from_float(s);
}

__global__ void nhif_compare_kernel(const precision_t* __restrict__ ref, const precision_t* __restrict__ got, int64_t rows, int width, int64_t stride, int which) {
    float s2 = 0.0f, d2 = 0.0f, mr = 0.0f, md = 0.0f;
    for (int64_t i = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; i < rows * width; i += (int64_t)gridDim.x * blockDim.x) {
        int64_t o = (i / width) * stride + i % width; float a = to_float(ref[o]), b = to_float(got[o]);
        s2 += a * a; d2 += (a - b) * (a - b); mr = fmaxf(mr, fabsf(a)); md = fmaxf(md, fabsf(a - b));
    }
    float* p = g_nhif_stats[which];
    atomicAdd(p, s2); atomicAdd(p + 1, d2); atomicMax((int*)(p + 2), __float_as_int(mr)); atomicMax((int*)(p + 3), __float_as_int(md));
}

static precision_t *g_nhif_keys_sc = NULL, *g_nhif_c_sc = NULL;
static void nh_inv_fused_init(int B) { /* outside capture */
    static bool done = false; if (!nh_inv_fused_mode() || done) return; done = true;
    cudaFuncSetAttribute(nhif_fwd_kernel<0>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)sizeof(NhifSmem));
    cudaFuncSetAttribute(nhif_fwd_kernel<7>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)sizeof(NhifSmem));
    cudaFuncSetAttribute(nhif_bwd_kernel<0>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)sizeof(NhifBwdSmem));
    cudaFuncSetAttribute(nhif_bwd_kernel<7>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)sizeof(NhifBwdSmem));
    if (nh_inv_fused_mode() == 2) {
        assert(cudaMalloc(&g_nhif_keys_sc, (size_t)B * NH_INV * NH_INV_HID * sizeof(precision_t)) == cudaSuccess);
        assert(cudaMalloc(&g_nhif_c_sc, (size_t)B * NH_CONCAT * sizeof(precision_t)) == cudaSuccess);
    }
    fprintf(stderr, "NH_INV_FUSED mode=%d smem fwd=%zu bwd=%zu\n", nh_inv_fused_mode(), sizeof(NhifSmem), sizeof(NhifBwdSmem));
}
template<int NOPASS>
static void nh_inv_fused_forward(const nh_obs_t* obs, const precision_t* Tinv, const precision_t* Ttrue, const precision_t* ib1,
        const precision_t* ws, const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        precision_t* keys, precision_t* C, int B, cudaStream_t stream) {
    assert(B <= nhpk::BMAX);
    nhif_mark_kernel<<<(B * 32 + 255) / 256, 256, 0, stream>>>(obs, B);
    bool check = nh_inv_fused_mode() == 2;
    nhif_fwd_kernel<NOPASS><<<(B + nhif::S - 1) / nhif::S, nhif::T, sizeof(NhifSmem), stream>>>(obs, Tinv, Ttrue, ib1, ws, w1, b1, w2, b2,
        check ? g_nhif_keys_sc : keys, check ? g_nhif_c_sc : C, B);
    if (check) {
        nhif_compare_kernel<<<256, 256, 0, stream>>>(keys, g_nhif_keys_sc, (int64_t)B * NH_INV, NH_INV_HID, NH_INV_HID, 0);
        nhif_compare_kernel<<<128, 256, 0, stream>>>(C + NH_MINV_OFF, g_nhif_c_sc + NH_MINV_OFF, B, 2 * NH_MV, NH_CONCAT, 1);
        nhif_compare_kernel<<<128, 256, 0, stream>>>(C + nhif::PASSOFF, g_nhif_c_sc + nhif::PASSOFF, B, NH_PASS_DIM, NH_CONCAT, 2);
    }
}
template<int NOPASS>
static void nh_inv_fused_backward(const nh_obs_t* obs, const precision_t* Tinv, const precision_t* Ttrue, const precision_t* ib1,
        const precision_t* ws, const precision_t* w1, const precision_t* b1, const precision_t* w2, const precision_t* b2,
        const precision_t* gc, const precision_t* keygrad, long long* dTinv, long long* dTtrue, long long* bacc_inv,
        precision_t* dw1, precision_t* dw2, precision_t* db1, precision_t* db2, precision_t* dws, int B, cudaStream_t stream) {
    int G = (B + nhif::S - 1) / nhif::S;
    nhif_bwd_kernel<NOPASS><<<G, nhif::T, sizeof(NhifBwdSmem), stream>>>(obs, Tinv, Ttrue, ib1, ws, w1, b1, w2, b2, gc, keygrad, dTinv, dTtrue, bacc_inv, B);
    nhif_reduce_kernel<<<(nhif::NPART + 255) / 256, 256, 0, stream>>>(G, dw1, dw2, db1, db2, dws);
}
void nethack_inv_report(long epoch) {
    if (nh_inv_fused_mode() != 2) return;
    float st[4][4], z[4][4] = {}; cudaDeviceSynchronize(); cudaMemcpyFromSymbol(st, g_nhif_stats, sizeof st); cudaMemcpyToSymbol(g_nhif_stats, z, sizeof z);
    const char* nm[3] = {"keys", "pool", "pass"};
    char line[512]; int o = snprintf(line, sizeof line, "INV_CHECK epoch=%ld rel_l2 / max_diff/max_ref:", epoch);
    for (int i = 0; i < 3; i++) o += snprintf(line + o, sizeof line - o, " %s %.2e/%.2e", nm[i], sqrtf(st[i][1] / fmaxf(st[i][0], 1e-30f)), st[i][3] / fmaxf(st[i][2], 1e-30f));
    fprintf(stderr, "%s\n", line);
}
