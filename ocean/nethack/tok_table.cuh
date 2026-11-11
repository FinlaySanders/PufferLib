// NH_TOK_TABLE (training): monster/item token reps without the 48-wide token buffer or its GEMMs. rep = relu(T[row] + Wf f + b),
// T[row] = e_eff[g(row)] . Wr[:, :32] built each step (fp32). Backward: per-row fixed-point dT, then dE = dT Wr and
// dWr[:, :32] = dT^T e_eff over the row tables. Same function as lab_tok + GEMM, different rounding points.
// 2 = old path stays live, the table rep runs into scratch and is compared (TT_CHECK lines).
namespace nhtt {
constexpr int NM = NH_MON_ROWS, NI = NH_ITEM_ROWS, NR = NM + NI, F = 14, FP = F + 1, GB = 256, GBMAX = 512, CH = 32, NCH = (NR + CH - 1) / CH;
}
static_assert(nhtt::NM % nhtt::CH == 0 && NH_INV_HID == 16 && NH_LABK == 16, "tok table layout");
__device__ float g_nhtt_T[nhtt::NR * 16], g_nhtt_part[2][nhtt::GBMAX][16 * nhtt::FP], g_nhtt_part2[nhtt::NCH][16 * 32];
__device__ long long g_nhtt_dT[nhtt::NR * 16]; /* fixed point at 2^36 (per-row sums of small per-token grads) */
__device__ __forceinline__ void nhtt_dt_add(long long* a, float v) { atomicAdd((unsigned long long*)a, (unsigned long long)__float2ll_rn(v * 68719476736.0f)); }
__device__ unsigned long long g_nhtt_stat[2][2];
static const nh_obs_t* g_nhtt_obs = NULL;
static precision_t* g_nhtt_sc = NULL; static void* g_nhtt_dT_addr = NULL;
static int nh_tt_mode() { static int m = getenv("NH_TOK_TABLE") ? atoi(getenv("NH_TOK_TABLE")) : 1; return m; }
static void nh_tt_init(int B) { /* outside capture */
    static bool done = false; if (done || !nh_tt_mode()) return; done = true;
    assert(cudaGetSymbolAddress(&g_nhtt_dT_addr, g_nhtt_dT) == cudaSuccess);
    if (nh_tt_mode() == 2) assert(cudaMalloc(&g_nhtt_sc, (size_t)B * NH_LABK * 16 * sizeof(precision_t)) == cudaSuccess);
}

__device__ __forceinline__ int nhtt_glyph(int row, int mon) {
    return row <= 0 ? -1 : mon ? row - 1 : (row < 454 ? NH_OBJ_LO + row - 1 : NH_BODY_OFF + row - 454);
}
/* token k of sample b: table row and the 14 features of nh_lab_tok_kernel dims 32..45 (bf16-rounded) */
__device__ __forceinline__ int nhtt_token(const nh_obs_t* __restrict__ obs, int b, int k, int list_off, int mon,
        const unsigned char* __restrict__ haz, float* f) {
    const nh_obs_t* e = obs + (int64_t)b * NH_OBS_SIZE + list_off + k * NH_V3_MONF;
    int row = (int)nh_obs_float(e[0]) | ((int)nh_obs_float(e[1]) << 8), ok = row > 0;
    int dx = (int)nh_obs_float(e[2]); if (dx >= 128) dx -= 256;
    int dy = (int)nh_obs_float(e[3]); if (dy >= 128) dy -= 256;
    int f4 = (int)nh_obs_float(e[4]), f5 = (int)nh_obs_float(e[5]), f6 = (int)nh_obs_float(e[6]);
    int cheb = abs(dx) > abs(dy) ? abs(dx) : abs(dy), hb = mon && ok && haz ? (int)haz[(row - 1) % 381] : 0;
    f[0] = ok ? fmaxf(fminf((float)dx * (1.0f / 40.0f), 1.0f), -1.0f) : 0.0f;
    f[1] = ok ? fmaxf(fminf((float)dy * (1.0f / 11.0f), 1.0f), -1.0f) : 0.0f;
    f[2] = ok ? fminf((float)cheb, 15.0f) * (1.0f / 15.0f) : 0.0f;
    f[3] = ok ? (float)k * (1.0f / 15.0f) : 0.0f;
    f[4] = ok && (mon ? (f4 & 1) : (f5 & 1)) ? 1.0f : 0.0f;
    f[5] = ok && (mon ? (f4 & 8) : (f5 & 2)) ? 1.0f : 0.0f;
    f[6] = mon && ok && (f4 & 4) ? 1.0f : 0.0f;
    f[7] = mon && ok && cheb <= 1 ? 1.0f : 0.0f;
    f[8] = mon && ok ? fminf((float)f5 * 0.04f, 1.0f) : 0.0f;
    f[9] = mon && ok ? fminf((float)f6 * (1.0f / 24.0f), 1.0f) : 0.0f;
    for (int c = 0; c < 4; c++) f[10 + c] = (hb >> c) & 1 ? 1.0f : 0.0f;
    for (int c = 0; c < nhtt::F; c++) f[c] = to_float(from_float(f[c]));
    return min(row, mon ? nhtt::NM - 1 : nhtt::NI - 1);
}

/* T[row, j] for both streams: monster rows [0, NM), item rows [NM, NR) */
__global__ void nhtt_table_kernel(const precision_t* __restrict__ E, const precision_t* __restrict__ wm, const precision_t* __restrict__ wi) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= nhtt::NR * 16) return;
    int r = i / 16, j = i % 16, mon = r < nhtt::NM, g = nhtt_glyph(mon ? r : r - nhtt::NM, mon);
    const precision_t* w = (mon ? wm : wi) + j * NH_LAB_IN;
    float acc = 0.0f;
    if (g >= 0) for (int d = 0; d < NH_EMBED_DIM; d++) acc += to_float(E[(int64_t)g * NH_EMBED_DIM + d]) * to_float(w[d]);
    g_nhtt_T[i] = acc;
}

/* thread per (sample, token, out): rep, glyph id, and (items) the underfoot flag where nh_min_sgate_kernel reads it */
__global__ void __launch_bounds__(256) nhtt_rep_kernel(const nh_obs_t* __restrict__ obs, const precision_t* __restrict__ w, const precision_t* __restrict__ bias,
        const unsigned char* __restrict__ haz, int list_off, int mon, precision_t* __restrict__ rp, float* __restrict__ gid, precision_t* __restrict__ tok, int B) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= B * NH_LABK * 16) return;
    int j = i % 16, bk = i / 16, k = bk % NH_LABK, b = bk / NH_LABK;
    float f[nhtt::F];
    int row = nhtt_token(obs, b, k, list_off, mon, haz, f);
    float acc = g_nhtt_T[(mon ? 0 : nhtt::NM * 16) + row * 16 + j];
    const precision_t* wj = w + j * NH_LAB_IN + NH_EMBED_DIM;
    for (int c = 0; c < nhtt::F; c++) acc += f[c] * to_float(wj[c]);
    rp[i] = from_float(fmaxf(0.0f, acc + to_float(bias[j]))); /* one rounding, as the fused bias+relu epilogue */
    if (j == 0 && gid) gid[bk] = (float)nhtt_glyph(row, mon);
    if (j == 1 && tok) tok[(int64_t)bk * NH_LAB_IN + 36] = from_float(f[4]);
}

/* NH_TT_FUSE: thread per token (features once, 16 outputs), then the stream gate (token-0 rep, items' underfoot sum) for the block's
   samples: same per-output arithmetic as nhtt_rep_kernel + nh_min_sgate_kernel */
__global__ void __launch_bounds__(128) nhtt_rep2_kernel(const nh_obs_t* __restrict__ obs, const precision_t* __restrict__ w, const precision_t* __restrict__ bias,
        const unsigned char* __restrict__ haz, int list_off, int mon, precision_t* __restrict__ rp, float* __restrict__ gid, precision_t* __restrict__ tok,
        precision_t* __restrict__ concat, int gate_off, int underfoot, int B) {
    __shared__ float wf[16][nhtt::F], bs[16];
    __shared__ __align__(16) precision_t rps[8][NH_LABK][16];
    __shared__ unsigned char live[8][NH_LABK], uf[8][NH_LABK];
    int t = threadIdx.x, s = t / NH_LABK, k = t % NH_LABK, b = blockIdx.x * 8 + s;
    for (int e = t; e < 16 * nhtt::F; e += 128) wf[e / nhtt::F][e % nhtt::F] = to_float(w[(e / nhtt::F) * NH_LAB_IN + NH_EMBED_DIM + e % nhtt::F]);
    if (t < 16) bs[t] = to_float(bias[t]);
    __syncthreads();
    if (b < B) {
        float f[nhtt::F];
        int row = nhtt_token(obs, b, k, list_off, mon, haz, f);
        const float* T = g_nhtt_T + (mon ? 0 : nhtt::NM * 16) + row * 16;
        precision_t out[16];
        #pragma unroll
        for (int j = 0; j < 16; j++) {
            float acc = T[j];
            #pragma unroll
            for (int c = 0; c < nhtt::F; c++) acc += f[c] * wf[j][c];
            out[j] = from_float(fmaxf(0.0f, acc + bs[j]));
            rps[s][k][j] = out[j];
        }
        int64_t bk = (int64_t)b * NH_LABK + k;
        *(uint4*)(rp + bk * 16) = *(uint4*)out; *(uint4*)(rp + bk * 16 + 8) = *(uint4*)(out + 8);
        if (gid) gid[bk] = (float)nhtt_glyph(row, mon);
        if (tok) tok[bk * NH_LAB_IN + 36] = from_float(f[4]);
        live[s][k] = row > 0; uf[s][k] = to_float(from_float(f[4])) > 0.5f;
    }
    __syncthreads();
    if (b >= B) return;
    int dd = k; /* phase 2: thread per (sample, out dim) */
    precision_t* dst = concat + (int64_t)b * NH_CONCAT + gate_off;
    dst[dd] = from_float(live[s][0] ? to_float(rps[s][0][dd]) : 0.0f);
    if (underfoot) {
        float u = 0.0f;
        for (int kk = 0; kk < NH_LABK; kk++) { if (!live[s][kk]) continue; if (uf[s][kk]) u += to_float(rps[s][kk][dd]); }
        dst[NH_INV_HID + dd] = from_float(u);
    }
}
static int nh_tt_fuse() { static int m = getenv("NH_TT_FUSE") ? atoi(getenv("NH_TT_FUSE")) : 1; return m; }

/* fixed grid, contiguous sample chunks: d_pre = relu'(rp) drp; per-row dT (fixed point, flushed when a token's row changes
   between consecutive samples); dWf / db partials per block */
__global__ void __launch_bounds__(256) nhtt_bwd_kernel(const nh_obs_t* __restrict__ obs, const precision_t* __restrict__ rp,
        const precision_t* __restrict__ drp, const unsigned char* __restrict__ haz, int list_off, int mon, int B,
        const precision_t* __restrict__ gc, int gate_off, int underfoot) { /* gc != NULL: nh_min_sgate_bwd_kernel's adds folded in (same roundings) */
    __shared__ float red[8][16 * nhtt::FP];
    int t = threadIdx.x, k = t / 16, j = t % 16, warp = t / 32, lane = t % 32;
    int per = (B + (int)gridDim.x - 1) / (int)gridDim.x, b0 = blockIdx.x * per, b1 = min(B, b0 + per);
    long long* dT = g_nhtt_dT + (mon ? 0 : nhtt::NM * 16);
    float acc[nhtt::FP] = {}, run = 0.0f; int prow = -1;
    for (int b = b0; b < b1; b++) {
        float f[nhtt::F];
        int row = nhtt_token(obs, b, k, list_off, mon, haz, f);
        int64_t o = ((int64_t)b * NH_LABK + k) * 16 + j;
        float dv = to_float(drp[o]);
        if (gc && row > 0) {
            const precision_t* g = gc + (int64_t)b * NH_CONCAT + gate_off;
            if (k == 0) dv = to_float(from_float(dv + to_float(g[j])));
            if (underfoot && f[4] > 0.5f) dv = to_float(from_float(dv + to_float(g[NH_INV_HID + j])));
        }
        float d = row > 0 && to_float(rp[o]) > 0.0f ? dv : 0.0f;
        if (row != prow) { if (run != 0.0f) nhtt_dt_add(&dT[prow * 16 + j], run); run = 0.0f; prow = row; }
        if (d == 0.0f) continue;
        run += d;
        for (int c = 0; c < nhtt::F; c++) acc[c] += d * f[c];
        acc[nhtt::F] += d;
    }
    if (run != 0.0f) nhtt_dt_add(&dT[prow * 16 + j], run);
    for (int c = 0; c < nhtt::FP; c++) { acc[c] += __shfl_xor_sync(0xffffffff, acc[c], 16); if (lane < 16) red[warp][j * nhtt::FP + c] = acc[c]; }
    __syncthreads();
    float* part = g_nhtt_part[!mon][blockIdx.x];
    for (int e = t; e < 16 * nhtt::FP; e += 256) { float s = 0.0f; for (int w8 = 0; w8 < 8; w8++) s += red[w8][e]; part[e] = s; }
}

/* block per 32-row chunk of both tables: dE[g] += dT[row] Wr[:, :32]; dWr[:, :32] partial = dT^T e_eff */
__global__ void __launch_bounds__(512) nhtt_table_bwd_kernel(const precision_t* __restrict__ E, const precision_t* __restrict__ wm,
        const precision_t* __restrict__ wi, long long* __restrict__ dE) {
    __shared__ float dt[nhtt::CH][16], e[nhtt::CH][NH_EMBED_DIM];
    __shared__ int gs[nhtt::CH];
    int t = threadIdx.x, r0 = blockIdx.x * nhtt::CH, mon = r0 < nhtt::NM;
    const precision_t* w = mon ? wm : wi;
    for (int i = t; i < nhtt::CH * 16; i += 512) { int r = r0 + i / 16; dt[i / 16][i % 16] = r < nhtt::NR ? (float)((double)g_nhtt_dT[r * 16 + i % 16] * (1.0 / 68719476736.0)) : 0.0f; }
    if (t < nhtt::CH) { int r = r0 + t; gs[t] = r < nhtt::NR ? nhtt_glyph(mon ? r : r - nhtt::NM, mon) : -1; }
    __syncthreads();
    for (int i = t; i < nhtt::CH * NH_EMBED_DIM; i += 512) { int g = gs[i / NH_EMBED_DIM]; e[i / NH_EMBED_DIM][i % NH_EMBED_DIM] = g >= 0 ? to_float(E[(int64_t)g * NH_EMBED_DIM + i % NH_EMBED_DIM]) : 0.0f; }
    __syncthreads();
    for (int i = t; i < nhtt::CH * NH_EMBED_DIM; i += 512) {
        int r = i / NH_EMBED_DIM, d = i % NH_EMBED_DIM, g = gs[r];
        if (g < 0) continue;
        float s = 0.0f;
        for (int j = 0; j < 16; j++) s += dt[r][j] * to_float(w[j * NH_LAB_IN + d]);
        if (s != 0.0f) nh_fxp_atomic_add(&dE[(int64_t)g * NH_EMBED_DIM + d], s);
    }
    { int j = t / NH_EMBED_DIM, d = t % NH_EMBED_DIM; float s = 0.0f; for (int r = 0; r < nhtt::CH; r++) s += dt[r][j] * e[r][d]; g_nhtt_part2[blockIdx.x][t] = s; }
}

/* fixed-order sums: Wr grads [16 x 48] (embed cols from the table chunks, feature cols from the token blocks, pad cols 0) + bias */
__global__ void nhtt_reduce_kernel(int nblk, precision_t* __restrict__ dwm, precision_t* __restrict__ dbm, precision_t* __restrict__ dwi, precision_t* __restrict__ dbi) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= 2 * 16 * (NH_LAB_IN + 1)) return;
    int s = i / (16 * (NH_LAB_IN + 1)), e = i % (16 * (NH_LAB_IN + 1)), mon = s == 0;
    float acc = 0.0f;
    if (e < 16 * NH_LAB_IN) {
        int j = e / NH_LAB_IN, d = e % NH_LAB_IN;
        if (d < NH_EMBED_DIM) { int c0 = mon ? 0 : nhtt::NM / nhtt::CH, c1 = mon ? nhtt::NM / nhtt::CH : nhtt::NCH; for (int c = c0; c < c1; c++) acc += g_nhtt_part2[c][j * NH_EMBED_DIM + d]; }
        else if (d < NH_EMBED_DIM + nhtt::F) for (int q = 0; q < nblk; q++) acc += g_nhtt_part[s][q][j * nhtt::FP + d - NH_EMBED_DIM];
        (mon ? dwm : dwi)[e] = from_float(acc);
    } else {
        int j = e - 16 * NH_LAB_IN;
        for (int q = 0; q < nblk; q++) acc += g_nhtt_part[s][q][j * nhtt::FP + nhtt::F];
        (mon ? dbm : dbi)[j] = from_float(acc);
    }
}

__global__ void nhtt_compare_kernel(const precision_t* __restrict__ ref, const precision_t* __restrict__ got, int64_t n, int set) {
    unsigned long long bad = 0, big = 0;
    for (int64_t i = (int64_t)blockIdx.x * blockDim.x + threadIdx.x; i < n; i += (int64_t)gridDim.x * blockDim.x) {
        float a = to_float(ref[i]), b = to_float(got[i]);
        bad += a != b; big += fabsf(a - b) > 0.02f * fmaxf(fabsf(a), 1.0f);
    }
    if (bad) atomicAdd(&g_nhtt_stat[set][0], bad);
    if (big) atomicAdd(&g_nhtt_stat[set][1], big);
}

/* both row tables, once per training forward before the branches fork */
static void nh_tt_table(const precision_t* E, const precision_t* wm, const precision_t* wi, cudaStream_t stream) {
    nhtt_table_kernel<<<(nhtt::NR * 16 + 255) / 256, 256, 0, stream>>>(E, wm, wi);
}
/* forward for one stream: rep into rp (mode 1) or into scratch + compare against the old path's rp (mode 2) */
static void nh_tt_forward(const nh_obs_t* obs, const precision_t* E, const precision_t* wm, const precision_t* wi, const precision_t* w,
        const precision_t* bias, const unsigned char* haz, int list_off, int mon, precision_t* rp, float* gid, precision_t* tok, int B, cudaStream_t stream,
        precision_t* concat = NULL, int gate_off = 0, int underfoot = 0) {
    g_nhtt_obs = obs;
    int n = B * NH_LABK * 16;
    if (nh_tt_mode() == 2) {
        nhtt_rep_kernel<<<(n + 255) / 256, 256, 0, stream>>>(obs, w, bias, haz, list_off, mon, g_nhtt_sc, NULL, NULL, B);
        nhtt_compare_kernel<<<128, 256, 0, stream>>>(rp, g_nhtt_sc, n, !mon);
    } else if (concat) nhtt_rep2_kernel<<<(B + 7) / 8, 128, 0, stream>>>(obs, w, bias, haz, list_off, mon, rp, gid, tok, concat, gate_off, underfoot, B);
    else nhtt_rep_kernel<<<(n + 255) / 256, 256, 0, stream>>>(obs, w, bias, haz, list_off, mon, rp, gid, tok, B);
}
static void nh_tt_zero(cudaStream_t stream) {
    assert(g_nhtt_dT_addr && "nh_tt_init before capture");
    cudaMemsetAsync(g_nhtt_dT_addr, 0, sizeof g_nhtt_dT, stream);
}
static int nh_tt_gb() { static int g = 0;
    if (!g) { if (!(getenv("PUF_LEARNER_GRIDS") ? atoi(getenv("PUF_LEARNER_GRIDS")) : 1)) g = nhtt::GB;
        else { int per = 0; assert(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&per, nhtt_bwd_kernel, 256, 0) == cudaSuccess);
            g = per * puf_grid_sms(); if (g > nhtt::GBMAX) g = nhtt::GBMAX; } }
    return g; }
static void nh_tt_backward(const precision_t* rp, const precision_t* drp, const unsigned char* haz, int list_off, int mon, int B, cudaStream_t stream,
        const precision_t* gc = NULL, int gate_off = 0, int underfoot = 0) {
    nhtt_bwd_kernel<<<nh_tt_gb(), 256, 0, stream>>>(g_nhtt_obs, rp, drp, haz, list_off, mon, B, gc, gate_off, underfoot);
}
static void nh_tt_finish(const precision_t* E, const precision_t* wm, const precision_t* wi, long long* dE,
        precision_t* dwm, precision_t* dbm, precision_t* dwi, precision_t* dbi, cudaStream_t stream) {
    nhtt_table_bwd_kernel<<<nhtt::NCH, 512, 0, stream>>>(E, wm, wi, dE);
    nhtt_reduce_kernel<<<(2 * 16 * (NH_LAB_IN + 1) + 255) / 256, 256, 0, stream>>>(nh_tt_gb(), dwm, dbm, dwi, dbi);
}
void nethack_pf_report(long epoch);
void nethack_tt_report(long epoch) {
    nethack_pf_report(epoch);
    if (nh_tt_mode() != 2) return;
    unsigned long long st[2][2], z[2][2] = {};
    cudaDeviceSynchronize(); cudaMemcpyFromSymbol(st, g_nhtt_stat, sizeof st); cudaMemcpyToSymbol(g_nhtt_stat, z, sizeof z);
    fprintf(stderr, "TT_CHECK epoch=%ld rep diffs mon %llu (big %llu) item %llu (big %llu)\n", epoch, st[0][0], st[0][1], st[1][0], st[1][1]);
}
