// pinfer.cuh — the NetHack policy forward as one kernel over G cooperating blocks (one micro-batch of up to PI_MB rows), the
// building block of the persistent inference kernel (PUF_PINFER). Same arithmetic as the graph forward (nethack.cu encoder,
// minGRU, pointer decoder, sample_logits_heads); GEMMs run on tensor cores with fp32 accumulation, so values differ from cuBLASLt
// at bf16 rounding level only. Every row is computed independently of the others in its micro-batch.
// PUF_PINFER_TEST=N: shadow mode — after every Nth slot forward, recompute the same rows here and compare every stage.
#include <mma.h>
#define PI_NW 8          /* warps per block */
#define PI_MB 32         /* rows per micro-batch (multiple of 16) */
#define PI_KCH_PROJ 16   /* K chunks of the 1698-wide projection */
#define PI_MAXL 4
#define PI_PART1 (2 * 16 * 4 * 256) /* floats: the loc K-split partials, then terr's */
static_assert(NH_OBS_SIZE % 2 == 0, "observation rows are copied in 2-byte units");

struct PiGemm { const precision_t* A; const precision_t* W; const precision_t* bias; precision_t* C; float* part;
    int lda, M, K, Kp, N, ldc, relu, kch; };

struct PiWeights {
    const precision_t *locc_w, *inv1_b, *inv1s_w, *msg_w, *spk_w, *role_w, *race_w, *gend_w, *algn_w, *e_eff, *inv_T, *invt_T;
    const unsigned char *locc_lut, *terrc_lut, *secband_lut, *haz_lut;
    const precision_t *loc_w, *loc_b, *loc2_w, *loc2_b, *terr1_w, *terr1_b, *terr2_w, *terr2_b, *bl_w, *bl_b;
    const precision_t *mv1_w, *mv1_b, *mv2_w, *mv2_b, *mr_w, *mr_b, *mm1_w, *mm1_b, *mm2_w, *mm2_b;
    const precision_t *ir_w, *ir_b, *im1_w, *im1_b, *im2_w, *im2_b, *spm1_w, *spm1_b, *spm2_w, *spm2_b, *proj_w, *proj_b;
    const precision_t *gru_w[PI_MAXL], *lin_w, *q_w, *k_w, *tau;
    const int* act_sizes; int L, H, mask;
};

struct PiBuf {
    float *glyph_idx, *crop, *inv_idx, *invt_idx, *msg_ids, *lm_gid, *li_gid, *sp_idx, *ide_idx;
    precision_t *x_local, *terr_tf, *sfeat, *inv_out, *bl_feats, *msg_out, *lm_tok, *li_tok, *spk_keys, *sp_in, *concat;
    precision_t *loc_h1, *loc_out, *terr_h, *glb_out, *bl_out, *mh1, *mvv, *mrp, *mh1m, *mvm, *irp, *mh1i, *mvi, *sph1, *spv, *enc_out;
    precision_t *comb[PI_MAXL], *gru_out, *tmp, *q, *kmat, *dec_out;
    unsigned char* obs; precision_t *mask, *st, *lp, *val; curandStatePhilox4_32_10_t* rng;
    int* agent; float *rew, *term, *part, *act; unsigned int* bar;
};

/* shadow-test inputs (the slot's device rows) and references (the slot forward's buffers) */
struct PiTest {
    const unsigned char* obs; const unsigned char* mask; const float *rew, *term;
    const precision_t* snap_st; const curandStatePhilox4_32_10_t* snap_rng; const int* idx; int n, R;
    const precision_t *ref_concat, *ref_enc, *ref_gru, *ref_dec, *ref_lp, *ref_val, *ref_state, *ref_comb[PI_MAXL]; const float* ref_act;
    int A, zero_state; unsigned int* stats; /* [quantity][2] max |diff|, max |ref| as float bits; then counters */
};
enum { PI_Q_CONCAT, PI_Q_ENC, PI_Q_GRU, PI_Q_DEC, PI_Q_STATE, PI_Q_LP, PI_Q_VAL, PI_Q_COMB0, PI_NQ = PI_Q_COMB0 + PI_MAXL };
#define PI_STAT_ROWS (2 * PI_NQ)
#define PI_STAT_ACTROWS (2 * PI_NQ + 1)
#define PI_STATS (2 * PI_NQ + 2)

__device__ __forceinline__ void pi_barrier(unsigned int* bar, int G) {
    __syncthreads();
    if (threadIdx.x == 0) {
        volatile unsigned int* gen = bar + 1; unsigned int g = *gen;
        __threadfence();
        if (atomicAdd(bar, 1) == (unsigned)G - 1) { bar[0] = 0; __threadfence(); atomicAdd((unsigned int*)gen, 1); }
        else while (*gen == g) __nanosleep(32);
        __threadfence();
    }
    __syncthreads();
}

__device__ unsigned long long g_pi_prof[64];
__device__ __forceinline__ unsigned long long pi_now() { unsigned long long t; asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t)); return t; }
struct PiProf { int on; unsigned long long t; __device__ __forceinline__ void mark(int k) { if (on) { unsigned long long n = pi_now(); atomicAdd(&g_pi_prof[k], n - t); t = n; } } };
#define PI_KC 96
/* the GEMM staging area and the per-row entity buffers are used in different phases: one union */
struct PiSmem { union { __align__(32) precision_t a[PI_NW][16 * PI_KC]; struct { __align__(32) precision_t ex[64 * 64]; __align__(32) precision_t eh[64 * 64]; __align__(32) precision_t ev[64 * 64]; }; };
    __align__(32) float o[PI_NW][256]; };
static_assert(sizeof(precision_t) * PI_NW * 16 * PI_KC >= 3 * 64 * 64 * sizeof(precision_t), "entity buffers fit the staging area");

__device__ __forceinline__ int pi_items(const PiGemm& g) { return ((g.M + 15) / 16) * ((g.N + 15) / 16) * g.kch; }

/* all items of a list of GEMMs, spread over the pipeline's warps; one item = 16x16 output tile x one K chunk. A is staged
   PI_KC columns at a time (all loads of a chunk in flight together), W fragments come straight from the packed copy. */
__device__ void pi_gemm_phase(const PiGemm* jobs, int nj, int rank, int G, PiSmem& sm) {
    using namespace nvcuda;
    int warp = threadIdx.x >> 5, lane = threadIdx.x & 31, gw = rank * PI_NW + warp, nw = G * PI_NW, total = 0;
    for (int j = 0; j < nj; j++) total += pi_items(jobs[j]);
    for (int it = gw; it < total; it += nw) {
        int j = 0, li = it;
        while (li >= pi_items(jobs[j])) { li -= pi_items(jobs[j]); j++; }
        const PiGemm& g = jobs[j];
        int ct = (g.N + 15) / 16, kc = li % g.kch, t2 = li / g.kch, r0 = (t2 / ct) * 16, c0 = (t2 % ct) * 16;
        int ksteps = g.Kp / 16, kper = (ksteps + g.kch - 1) / g.kch, k0 = kc * kper * 16, k1 = min(g.Kp, k0 + kper * 16);
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
        precision_t* as = sm.a[warp];
        for (int kb = k0; kb < k1; kb += PI_KC) {
            int kw = min(PI_KC, k1 - kb);
            if ((g.lda & 1) == 0) { /* pairs: 4-byte loads */
                for (int e = lane; e < 16 * kw / 2; e += 32) {
                    int i = e / (kw / 2), jj = (e % (kw / 2)) * 2, rr = r0 + i, kk = kb + jj;
                    unsigned int v = 0;
                    if (rr < g.M && kk + 1 < g.K) v = *(const unsigned int*)(g.A + (long)rr * g.lda + kk);
                    else if (rr < g.M && kk < g.K) v = *(const unsigned short*)(g.A + (long)rr * g.lda + kk);
                    *(unsigned int*)(as + i * PI_KC + jj) = v;
                }
            } else {
                for (int e = lane; e < 16 * kw; e += 32) {
                    int i = e / kw, jj = e % kw, rr = r0 + i, kk = kb + jj;
                    as[i * PI_KC + jj] = (rr < g.M && kk < g.K) ? g.A[(long)rr * g.lda + kk] : from_float(0.0f);
                }
            }
            __syncwarp();
            wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> fa[PI_KC / 16];
            wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> fb[PI_KC / 16];
            #pragma unroll
            for (int s = 0; s < PI_KC / 16; s++) if (s * 16 < kw) { wmma::load_matrix_sync(fb[s], g.W + (long)c0 * g.Kp + kb + s * 16, g.Kp); wmma::load_matrix_sync(fa[s], as + s * 16, PI_KC); }
            #pragma unroll
            for (int s = 0; s < PI_KC / 16; s++) if (s * 16 < kw) wmma::mma_sync(acc, fa[s], fb[s], acc);
            __syncwarp();
        }
        if (g.kch > 1) { wmma::store_matrix_sync(g.part + ((long)t2 * g.kch + kc) * 256, acc, 16, wmma::mem_row_major); continue; }
        float* o = sm.o[warp]; wmma::store_matrix_sync(o, acc, 16, wmma::mem_row_major); __syncwarp();
        for (int e = lane; e < 256; e += 32) {
            int rr = r0 + e / 16, cc = c0 + e % 16;
            if (rr >= g.M || cc >= g.N) continue;
            float v = o[e] + (g.bias ? to_float(g.bias[cc]) : 0.0f);
            if (g.relu) v = fmaxf(v, 0.0f);
            g.C[(long)rr * g.ldc + cc] = from_float(v);
        }
        __syncwarp();
    }
}
/* K-split GEMMs: partials summed in chunk order, then bias / relu */
__device__ void pi_gemm_reduce(const PiGemm& g, int rank, int G) {
    int ct = (g.N + 15) / 16; long total = (long)g.M * g.N;
    for (long i = (long)rank * blockDim.x + threadIdx.x; i < total; i += (long)G * blockDim.x) {
        int rr = (int)(i / g.N), cc = (int)(i % g.N), t2 = (rr / 16) * ct + cc / 16, e = (rr % 16) * 16 + cc % 16;
        float v = 0.0f;
        for (int kc = 0; kc < g.kch; kc++) v += g.part[((long)t2 * g.kch + kc) * 256 + e];
        v += g.bias ? to_float(g.bias[cc]) : 0.0f;
        if (g.relu) v = fmaxf(v, 0.0f);
        g.C[(long)rr * g.ldc + cc] = from_float(v);
    }
}
__device__ __forceinline__ PiGemm pi_job(const precision_t* A, int lda, int M, int K, const precision_t* W, int N,
        const precision_t* bias, int relu, precision_t* C, int ldc, int kch = 1, float* part = NULL) {
    PiGemm g; g.A = A; g.lda = lda; g.M = M; g.K = K; g.Kp = (K + 15) / 16 * 16; g.W = W; g.N = N; g.bias = bias; g.relu = relu;
    g.C = C; g.ldc = ldc; g.kch = kch; g.part = part; return g;
}

/* C[M x N] = act(A[M x K] W^T + b) for one row's entities, A and C in shared memory (rows padded to 16, A columns zero padded to
   16), W the packed copy; every warp of the block takes 16x16 tiles */
__device__ void pi_rowmm(const precision_t* A, int lda, int M, int Kp, const precision_t* Wp, int N, const precision_t* bias, int relu,
        precision_t* C, int ldc, PiSmem& sm) {
    using namespace nvcuda;
    int warp = threadIdx.x >> 5, lane = threadIdx.x & 31, mt = (M + 15) / 16, nt = (N + 15) / 16;
    for (int tile = warp; tile < mt * nt; tile += PI_NW) {
        int r0 = (tile / nt) * 16, c0 = (tile % nt) * 16;
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> acc; wmma::fill_fragment(acc, 0.0f);
        for (int k = 0; k < Kp; k += 16) {
            wmma::fragment<wmma::matrix_a, 16, 16, 16, precision_t, wmma::row_major> fa;
            wmma::fragment<wmma::matrix_b, 16, 16, 16, precision_t, wmma::col_major> fb;
            wmma::load_matrix_sync(fa, A + r0 * lda + k, lda); wmma::load_matrix_sync(fb, Wp + (long)c0 * Kp + k, Kp);
            wmma::mma_sync(acc, fa, fb, acc);
        }
        float* o = sm.o[warp]; wmma::store_matrix_sync(o, acc, 16, wmma::mem_row_major); __syncwarp();
        for (int e = lane; e < 256; e += 32) {
            int cc = c0 + e % 16; float v = o[e] + (bias && cc < N ? to_float(bias[cc]) : 0.0f);
            if (relu) v = fmaxf(v, 0.0f);
            C[(r0 + e / 16) * ldc + cc] = from_float(v);
        }
        __syncwarp();
    }
    __syncthreads();
}
/* stage rows [0, n) x K of a global row-major matrix into shared memory (ld = ldd), zero padding rows up to Mp and columns up to Kp */
__device__ __forceinline__ void pi_stage(precision_t* dst, int ldd, const precision_t* src, int lds, int n, int K, int Mp, int Kp) {
    for (int e = threadIdx.x; e < Mp * Kp; e += blockDim.x) { int i = e / Kp, k = e % Kp; dst[i * ldd + k] = (i < n && k < K) ? src[(long)i * lds + k] : from_float(0.0f); }
    __syncthreads();
}
/* one row's entity branches (inventory / monster / item / spell MLP + sum|max pool + gates) and its decoder keys, in shared memory:
   the same arithmetic as entity_fused / NH_MM_BR + nh_min_summax_kernel + nh_min_sgate_kernel + the k_w GEMM, bf16 between layers */
__device__ void pi_entities_row(const PiBuf& B, const PiWeights& W, int r, PiSmem& sm) {
    precision_t *X = sm.ex, *Hh = sm.eh, *V = sm.ev; precision_t* cat = B.concat + (long)r * NH_CONCAT;
    /* inventory: 55 x 16 -> 64 -> 64, pool eps 0.2 over slots whose glyph is not the pad glyph; decoder keys from the same rows */
    pi_stage(X, 16, B.inv_out + (long)r * NH_INV * NH_INV_HID, NH_INV_HID, NH_INV, NH_INV_HID, 64, 16);
    pi_rowmm(X, 16, 64, 16, W.k_w, NH_INV_HID, NULL, 0, V, 16, sm);
    for (int e = threadIdx.x; e < NH_INV * NH_INV_HID; e += blockDim.x) B.kmat[(long)r * NH_INV * NH_INV_HID + e] = V[e];
    __syncthreads();
    pi_rowmm(X, 16, 64, 16, W.mv1_w, NH_MV, W.mv1_b, 1, Hh, 64, sm);
    pi_rowmm(Hh, 64, 64, 64, W.mv2_w, NH_MV, W.mv2_b, 1, V, 64, sm);
    for (int d = threadIdx.x; d < NH_MV; d += blockDim.x) {
        float s = 0.0f, mx = -1e30f; int bm = -1;
        for (int k = 0; k < NH_INV; k++) { if ((int)B.inv_idx[(long)r * NH_INV + k] == NH_PAD_GLYPH) continue; float v = to_float(V[k * 64 + d]); s += v; if (v > mx) { mx = v; bm = k; } }
        cat[NH_MINV_OFF + d] = from_float(s * 0.2f); cat[NH_MINV_OFF + NH_MV + d] = from_float(bm >= 0 ? mx : 0.0f);
    }
    __syncthreads();
    /* monster (underfoot 0) and item (underfoot 1): 16 tokens x 48 -> rep 16 -> 64 -> 64, pool eps 0.25 over gid >= 0, gate */
    for (int br = 0; br < 2; br++) {
        const precision_t* tok = (br ? B.li_tok : B.lm_tok) + (long)r * NH_LABK * NH_LAB_IN; const float* gid = (br ? B.li_gid : B.lm_gid) + (long)r * NH_LABK;
        int off = br ? NH_MLI_OFF : NH_MLM_OFF;
        pi_stage(X, 48, tok, NH_LAB_IN, NH_LABK, NH_LAB_IN, 16, 48);
        precision_t* rp = sm.ex + 16 * 48; /* 16 x 16 after the token rows */
        pi_rowmm(X, 48, 16, 48, br ? W.ir_w : W.mr_w, NH_INV_HID, br ? W.ir_b : W.mr_b, 1, rp, 16, sm);
        pi_rowmm(rp, 16, 16, 16, br ? W.im1_w : W.mm1_w, NH_MV, br ? W.im1_b : W.mm1_b, 1, Hh, 64, sm);
        pi_rowmm(Hh, 64, 16, 64, br ? W.im2_w : W.mm2_w, NH_MV, br ? W.im2_b : W.mm2_b, 1, V, 64, sm);
        for (int d = threadIdx.x; d < NH_MV; d += blockDim.x) {
            float s = 0.0f, mx = -1e30f; int bm = -1;
            for (int k = 0; k < NH_LABK; k++) { if (gid[k] < 0.0f) continue; float v = to_float(V[k * 64 + d]); s += v; if (v > mx) { mx = v; bm = k; } }
            cat[off + d] = from_float(s * 0.25f); cat[off + NH_MV + d] = from_float(bm >= 0 ? mx : 0.0f);
        }
        for (int d = threadIdx.x; d < NH_INV_HID; d += blockDim.x) {
            cat[off + 2 * NH_MV + d] = from_float(gid[0] >= 0.0f ? to_float(rp[d]) : 0.0f);
            if (br) {
                float uf = 0.0f;
                for (int k = 0; k < NH_LABK; k++) { if (gid[k] < 0.0f) continue; if (to_float(tok[(long)k * NH_LAB_IN + 36]) > 0.5f) uf += to_float(rp[k * 16 + d]); }
                cat[off + 2 * NH_MV + NH_INV_HID + d] = from_float(uf);
            }
        }
        __syncthreads();
    }
    /* spell: 8 slots x 16 -> 64 -> 64, pool eps 0.25 over slots with a book */
    pi_stage(X, 16, B.spk_keys + (long)r * NH_SPELL_SLOTS * NH_SPKEY, NH_SPKEY, NH_SPELL_SLOTS, NH_SPKEY, 16, 16);
    pi_rowmm(X, 16, 16, 16, W.spm1_w, NH_SPM, W.spm1_b, 1, Hh, 64, sm);
    pi_rowmm(Hh, 64, 16, 64, W.spm2_w, NH_SPM, W.spm2_b, 1, V, 64, sm);
    for (int d = threadIdx.x; d < NH_SPM; d += blockDim.x) {
        float s = 0.0f, mx = -1e30f; int bm = -1;
        for (int k = 0; k < NH_SPELL_SLOTS; k++) { if (B.sp_idx[(long)r * NH_SPELL_SLOTS + k] < 0.0f) continue; float v = to_float(V[k * 64 + d]); s += v; if (v > mx) { mx = v; bm = k; } }
        cat[NH_SPELL_CONCAT_OFF + d] = from_float(s * 0.25f); cat[NH_SPELL_CONCAT_OFF + NH_MV + d] = from_float(bm >= 0 ? mx : 0.0f);
    }
    __syncthreads();
}
/* element-wise stages: same arithmetic as nh_min_summax_kernel / nh_min_sgate_kernel / nh_concat_kernel / mingru_gate */
__device__ __forceinline__ void pi_summax(precision_t* concat, const precision_t* v, const float* vid, float eps, int n, int padv, int off, int t) {
    int b = t / NH_MV, d = t % NH_MV; float sm = 0.0f, mx = -1e30f; int bm = -1;
    for (int k = 0; k < n; k++) {
        float id = vid[(int64_t)b * n + k];
        int bad = padv >= 0 ? ((int)id == padv) : (id < 0.0f);
        if (bad) continue;
        float vv = to_float(v[((int64_t)b * n + k) * NH_MV + d]);
        sm += vv; if (vv > mx) { mx = vv; bm = k; }
    }
    precision_t* dst = concat + (int64_t)b * NH_CONCAT + off;
    dst[d] = from_float(sm * eps); dst[NH_MV + d] = from_float(bm >= 0 ? mx : 0.0f);
}
__device__ __forceinline__ void pi_sgate(precision_t* concat, const precision_t* rp, const precision_t* tok, const float* gid, int underfoot, int off, int t) {
    int b = t / NH_INV_HID, d = t % NH_INV_HID;
    precision_t* dst = concat + (int64_t)b * NH_CONCAT + off;
    float g0 = gid[(int64_t)b * NH_LABK] >= 0.0f ? to_float(rp[((int64_t)b * NH_LABK) * NH_INV_HID + d]) : 0.0f;
    dst[d] = from_float(g0);
    if (underfoot) {
        float uf = 0.0f;
        for (int k = 0; k < NH_LABK; k++) {
            if (gid[(int64_t)b * NH_LABK + k] < 0.0f) continue;
            if (to_float(tok[((int64_t)b * NH_LABK + k) * NH_LAB_IN + 36]) > 0.5f) uf += to_float(rp[((int64_t)b * NH_LABK + k) * NH_INV_HID + d]);
        }
        dst[NH_INV_HID + d] = from_float(uf);
    }
}
/* concat columns [c_lo, c_hi) of row b from the branch outputs (nh_concat_kernel) */
__device__ __forceinline__ void pi_concat(const PiBuf& B, int b, int c) {
    precision_t val;
    if (c < NH_LOC_HID) val = B.loc_out[(int64_t)b * NH_LOC_HID + c];
    else if (c < NH_LOC_HID + NH_GLB_HID) val = B.glb_out[(int64_t)b * NH_GLB_HID + (c - NH_LOC_HID)];
    else if (c < NH_LOC_HID + NH_GLB_HID + NH_INVP_DIM + NH_BL_HID) val = B.bl_out[(int64_t)b * NH_BL_HID + (c - NH_LOC_HID - NH_GLB_HID - NH_INVP_DIM)];
    else if (c < NH_MSG_CONCAT_OFF) val = B.bl_feats[(int64_t)b * NH_BL_FEAT + (c - NH_LOC_HID - NH_GLB_HID - NH_INVP_DIM - NH_BL_HID)];
    else if (c < NH_SPELL_CONCAT_OFF) val = B.msg_out[(int64_t)b * NH_MSG_HID + (c - NH_MSG_CONCAT_OFF)];
    else return;
    B.concat[(int64_t)b * NH_CONCAT + c] = val;
}
__device__ __forceinline__ void pi_gate(precision_t* out, precision_t* state, const precision_t* comb, const precision_t* x, int H, int idx) {
    int b = idx / H, h = idx % H, base = b * 3 * H;
    float hidden = to_float(comb[base + h]), gate = to_float(comb[base + H + h]), proj = to_float(comb[base + 2 * H + h]);
    float st = to_float(state[idx]), xv = to_float(x[idx]);
    float z = sigmoid(gate), h_tilde = (hidden >= 0.0f) ? hidden + 0.5f : sigmoid(hidden), h_out = lerp(st, h_tilde, z);
    state[idx] = from_float(h_out);
    float s = sigmoid(proj);
    out[idx] = from_float(s * h_out + (1.0f - s) * xv);
}
/* decoder output row b, column c (nh_ptr_rownorm_kernel + nh_ptr3_cos_kernel + nh_dec_assemble_kernel, rounding points kept) */
__device__ __forceinline__ float pi_dec_elem(const PiBuf& B, const PiWeights& W, int b, int c) {
    if (c < NH_ACTIONS) return to_float(B.tmp[(int64_t)b * NH_DEC_PAD + c]);
    if (c < NH_ACTIONS + NH_SLOT_OD) {
        int hi = c - NH_ACTIONS, h = hi / NH_INV, i = hi % NH_INV;
        const precision_t* qb = B.q + ((int64_t)b * NH_QHEADS + h) * NH_INV_HID;
        float acc = 0.0f;
        for (int k = 0; k < NH_INV_HID; k++) { float v = to_float(qb[k]); acc += v * v; }
        float qn = to_float(from_float(sqrtf(acc) + 1e-6f));
        const precision_t* ki = B.kmat + ((int64_t)b * NH_INV + i) * NH_INV_HID;
        float dot = 0.0f;
        for (int k = 0; k < NH_INV_HID; k++) dot += to_float(qb[k]) * to_float(ki[k]);
        return to_float(from_float(expf(to_float(W.tau[h])) * dot / qn));
    }
    if (c < NH_SPELL_BASE) return to_float(B.tmp[(int64_t)b * NH_DEC_PAD + NH_ACTIONS + (c - NH_ACTIONS - NH_SLOT_OD)]);
    if (c < NH_SPELL_BASE + NH_SPELL_SLOTS) {
        int s = c - NH_SPELL_BASE;
        const precision_t* qs = B.q + ((int64_t)b * NH_QHEADS + NH_HEADS) * NH_INV_HID;
        const precision_t* ks = B.spk_keys + ((int64_t)b * NH_SPELL_SLOTS + s) * NH_SPKEY;
        float dot = 0.0f;
        for (int k = 0; k < NH_SPKEY; k++) dot += to_float(qs[k]) * to_float(ks[k]);
        return dot * 0.25f;
    }
    return to_float(B.tmp[(int64_t)b * NH_DEC_PAD + NH_DEC_LIN - 1]);
}
/* sample_logits_heads for row r by one warp (lane = head) */
__device__ void pi_sample_row(const PiBuf& B, const PiWeights& W, int r, float* uni, float* head_lp, int* chosen) {
    int h = threadIdx.x & 31, od1 = NH_DEC_OD + 1;
    if (h == 0) { curandStatePhilox4_32_10_t s = B.rng[r]; for (int j = 0; j < NUM_ATNS; j++) uni[j] = curand_uniform(&s); B.rng[r] = s; }
    __syncwarp();
    const precision_t* mrow = B.mask + (long)r * W.mask;
    if (h < NUM_ATNS) {
        int off = 0;
        for (int j = 0; j < h; j++) off += W.act_sizes[j];
        int A = W.act_sizes[h], base = r * od1;
        float cache[PPO_MAX_HEAD_A];
        float lse = ppo_discrete_logsumexp(B.dec_out, base, off, A, B.mask, r * W.mask, cache);
        float inv_K = 0.0f;
        float eps = h == 0 ? nethack_verb_eps_load(mrow + off, A, &inv_K) : 0.0f;
        float cumsum = 0.0f; int sampled = A - 1;
        for (int a = 0; a < A; a++) {
            if (eps > 0.0f) cumsum += nethack_verb_eps_mix(expf(cache[a] - lse), mrow[off + a], eps, inv_K);
            else cumsum += expf(cache[a] - lse);
            if (uni[h] < cumsum) { sampled = a; break; }
        }
        if (sampled == A - 1) for (int a = A - 1; a >= 0; a--) if (to_float(mrow[off + a]) != 0.0f) { sampled = a; break; }
        chosen[h] = sampled; B.act[r * NUM_ATNS + h] = (float)sampled;
        head_lp[h] = eps > 0.0f ? logf((1.0f - eps) * expf(cache[sampled] - lse) + eps * inv_K) : cache[sampled] - lse;
    }
    __syncwarp();
    if (h == 0) {
        float total = 0.0f;
        for (int j = 0; j < NUM_ATNS; j++) if (nethack_head_used(chosen[0], j)) total += head_lp[j];
        B.lp[r] = from_float(total); B.val[r] = B.dec_out[r * od1 + od1 - 1];
    }
    __syncwarp();
}

/* the forward of rows [0, n) of the micro-batch held in B (inputs: B.obs, B.mask, B.st, B.rng; outputs: B.act, B.lp, B.val,
   B.st updated). Rows are owned round-robin by the G blocks for the per-row stages. */
__device__ void pi_forward(const PiWeights& W, const PiBuf& B, int n, int rank, int G, PiSmem& sm, PiProf& pf) {
    int L = W.L, H = W.H;
    /* front + entity branches (per row, rows round-robin over the blocks) */
    for (int r = rank; r < n; r += G) {
        nh_front_row(B.glyph_idx, B.crop, B.x_local, W.locc_w, W.locc_lut, B.terr_tf, W.terrc_lut, W.secband_lut,
            B.inv_idx, B.invt_idx, B.sfeat, B.inv_out, W.inv_T, W.inv1_b, W.inv1s_w, W.invt_T, B.bl_feats,
            B.msg_ids, B.msg_out, W.msg_w, B.lm_tok, B.lm_gid, B.li_tok, B.li_gid, W.e_eff, W.haz_lut,
            B.spk_keys, B.sp_in, B.sp_idx, W.spk_w, B.concat, B.ide_idx, W.role_w, W.race_w, W.gend_w, W.algn_w,
            NH_FRONT_NOPASS, NH_MINV_OFF + 2 * NH_MV, (const nh_obs_t*)(B.obs + (long)r * NH_OBS_SIZE), r);
        __syncthreads();
        pi_entities_row(B, W, r, sm);
    }
    pi_barrier(B.bar, G); pf.mark(2);
    { PiGemm j[3] = {
        pi_job(B.x_local, NH_LOC_IN, n, NH_LOC_IN, W.loc_w, NH_LOC_H1, W.loc_b, 1, B.loc_h1, NH_LOC_H1, 4, B.part),
        pi_job(B.terr_tf, NH_TERRF, n, NH_TERRF, W.terr1_w, NH_TERR_H1, W.terr1_b, 1, B.terr_h, NH_TERR_H1, 4, B.part + PI_PART1),
        pi_job(B.bl_feats, NH_BL_FEAT, n, NH_BL_FEAT, W.bl_w, NH_BL_HID, W.bl_b, 1, B.bl_out, NH_BL_HID) };
      pi_gemm_phase(j, 3, rank, G, sm);
      pi_barrier(B.bar, G); pf.mark(11);
      pi_gemm_reduce(j[0], rank, G); pi_gemm_reduce(j[1], rank, G); }
    pi_barrier(B.bar, G); pf.mark(3);
    { PiGemm j[2] = {
        pi_job(B.loc_h1, NH_LOC_H1, n, NH_LOC_H1, W.loc2_w, NH_LOC_HID, W.loc2_b, 1, B.loc_out, NH_LOC_HID, 2, B.part),
        pi_job(B.terr_h, NH_TERR_H1, n, NH_TERR_H1, W.terr2_w, NH_GLB_HID, W.terr2_b, 1, B.glb_out, NH_GLB_HID, 2, B.part + PI_PART1) };
      pi_gemm_phase(j, 2, rank, G, sm);
      pi_barrier(B.bar, G); pf.mark(12);
      pi_gemm_reduce(j[0], rank, G); pi_gemm_reduce(j[1], rank, G); }
    pi_barrier(B.bar, G); pf.mark(4);
    { int tid = rank * blockDim.x + threadIdx.x, nt = G * blockDim.x, w = NH_SPELL_CONCAT_OFF;
      for (int t = tid; t < n * w; t += nt) pi_concat(B, t / w, t % w); }
    pi_barrier(B.bar, G); pf.mark(5);
    PiGemm proj = pi_job(B.concat, NH_CONCAT, n, NH_CONCAT, W.proj_w, H, W.proj_b, 1, B.enc_out, H, 12, B.part);
    pi_gemm_phase(&proj, 1, rank, G, sm);
    pi_barrier(B.bar, G); pf.mark(6);
    pi_gemm_reduce(proj, rank, G);
    pi_barrier(B.bar, G); pf.mark(7);
    const precision_t* x = B.enc_out;
    for (int l = 0; l < L; l++) {
        PiGemm g = pi_job(x, H, n, H, W.gru_w[l], 3 * H, NULL, 0, B.comb[l], 3 * H);
        pi_gemm_phase(&g, 1, rank, G, sm);
        pi_barrier(B.bar, G); pf.mark(8);
        for (int t = rank * blockDim.x + threadIdx.x; t < n * H; t += G * blockDim.x)
            pi_gate(B.gru_out, B.st + (long)l * PI_MB * H, B.comb[l], x, H, t);
        pi_barrier(B.bar, G); pf.mark(9);
        x = B.gru_out;
    }
    { PiGemm j[2] = {
        pi_job(B.gru_out, H, n, H, W.lin_w, NH_DEC_PAD, NULL, 0, B.tmp, NH_DEC_PAD),
        pi_job(B.gru_out, H, n, H, W.q_w, NH_QDIM, NULL, 0, B.q, NH_QDIM) };
      pi_gemm_phase(j, 2, rank, G, sm); }
    pi_barrier(B.bar, G); pf.mark(10);
    /* per row: assemble the logits row, then sample it (rows owned by this block) */
    __shared__ float s_uni[PI_NW][NUM_ATNS], s_lp[PI_NW][NUM_ATNS]; __shared__ int s_ch[PI_NW][NUM_ATNS];
    int od1 = NH_DEC_OD + 1;
    for (int r = rank; r < n; r += G)
        for (int c = threadIdx.x; c < od1; c += blockDim.x) B.dec_out[(long)r * od1 + c] = from_float(pi_dec_elem(B, W, r, c));
    __syncthreads();
    int warp = threadIdx.x >> 5, k = 0;
    for (int r = rank; r < n; r += G, k++) if (k % PI_NW == warp) pi_sample_row(B, W, r, s_uni[warp], s_lp[warp], s_ch[warp]);
    __syncthreads();
}

/* shadow test: rows of one slot forward, in micro-batches; compares every stage with the slot forward's results */
__device__ __forceinline__ void pi_stat(unsigned int* stats, int q, float d, float ref) {
    atomicMax(&stats[2 * q], __float_as_uint(fabsf(d))); atomicMax(&stats[2 * q + 1], __float_as_uint(fabsf(ref)));
}
__global__ void __launch_bounds__(PI_NW * 32) pinfer_test_kernel(PiWeights W, PiBuf B, PiTest T) {
    __shared__ PiSmem sm;
    int rank = blockIdx.x, G = gridDim.x, L = W.L, H = W.H, od1 = NH_DEC_OD + 1;
    for (int r0 = 0; r0 < T.n; r0 += PI_MB) {
        int n = min(PI_MB, T.n - r0);
        for (int r = rank; r < n; r += G) {
            int gr = r0 + r;
            const unsigned short* src = (const unsigned short*)(T.obs + (long)gr * NH_OBS_SIZE); unsigned short* dst = (unsigned short*)(B.obs + (long)r * NH_OBS_SIZE);
            for (int i = threadIdx.x; i < NH_OBS_SIZE / 2; i += blockDim.x) dst[i] = src[i];
            for (int i = threadIdx.x; i < W.mask; i += blockDim.x) B.mask[(long)r * W.mask + i] = from_float((float)T.mask[(long)gr * W.mask + i]);
            float term = T.term[gr];
            for (int i = threadIdx.x; i < L * H; i += blockDim.x) {
                int l = i / H, h = i % H;
                precision_t v = T.snap_st[((long)l * T.R + gr) * H + h];
                if (term != 0.0f || T.zero_state) v = from_float(0.0f);
                B.st[((long)l * PI_MB + r) * H + h] = v;
            }
            if (threadIdx.x == 0) B.rng[r] = T.snap_rng[gr];
        }
        pi_barrier(B.bar, G);
        PiProf pf = {0, 0}; pi_forward(W, B, n, rank, G, sm, pf);
        /* compare the rows this block owns */
        for (int r = rank; r < n; r += G) {
            int gr = r0 + r, a = T.idx[gr];
            for (int c = threadIdx.x; c < NH_CONCAT; c += blockDim.x) { float x = to_float(B.concat[(long)r * NH_CONCAT + c]), y = to_float(T.ref_concat[(long)gr * NH_CONCAT + c]); pi_stat(T.stats, PI_Q_CONCAT, x - y, y); }
            for (int c = threadIdx.x; c < H; c += blockDim.x) {
                float x = to_float(B.enc_out[(long)r * H + c]), y = to_float(T.ref_enc[(long)gr * H + c]); pi_stat(T.stats, PI_Q_ENC, x - y, y);
                x = to_float(B.gru_out[(long)r * H + c]); y = to_float(T.ref_gru[(long)gr * H + c]); pi_stat(T.stats, PI_Q_GRU, x - y, y);
            }
            for (int c = threadIdx.x; c < od1; c += blockDim.x) { float x = to_float(B.dec_out[(long)r * od1 + c]), y = to_float(T.ref_dec[(long)gr * od1 + c]); pi_stat(T.stats, PI_Q_DEC, x - y, y); }
            for (int l = 0; l < L; l++) for (int c = threadIdx.x; c < 3 * H; c += blockDim.x) {
                float x = to_float(B.comb[l][(long)r * 3 * H + c]), y = to_float(T.ref_comb[l][(long)gr * 3 * H + c]); pi_stat(T.stats, PI_Q_COMB0 + l, x - y, y); }
            for (int i = threadIdx.x; i < L * H; i += blockDim.x) {
                int l = i / H, h = i % H;
                float x = to_float(B.st[((long)l * PI_MB + r) * H + h]), y = to_float(T.ref_state[((long)l * T.A + a) * H + h]); pi_stat(T.stats, PI_Q_STATE, x - y, y);
            }
            if (threadIdx.x == 0) {
                float x = to_float(B.lp[r]), y = to_float(T.ref_lp[gr]); pi_stat(T.stats, PI_Q_LP, x - y, y);
                x = to_float(B.val[r]); y = to_float(T.ref_val[gr]); pi_stat(T.stats, PI_Q_VAL, x - y, y);
                int same = 1; for (int j = 0; j < NUM_ATNS; j++) same &= B.act[r * NUM_ATNS + j] == T.ref_act[(long)gr * NUM_ATNS + j];
                atomicAdd(&T.stats[PI_STAT_ROWS], 1u); if (!same) atomicAdd(&T.stats[PI_STAT_ACTROWS], 1u);
            }
        }
        pi_barrier(B.bar, G);
    }
}

/* weights packed for the tensor-core GEMMs: (N padded to 16) x (K padded to 16), zero filled */
__global__ void pi_pack_kernel(precision_t* dst, const precision_t* src, int N, int K, int Np, int Kp) {
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < (long)Np * Kp; i += (long)gridDim.x * blockDim.x) {
        int r = (int)(i / Kp), c = (int)(i % Kp);
        dst[i] = (r < N && c < K) ? src[(long)r * K + c] : from_float(0.0f);
    }
}
__global__ void pi_snapshot_kernel(precision_t* snap_st, curandStatePhilox4_32_10_t* snap_rng, Prec full, const curandStatePhilox4_32_10_t* rng,
        const int* idx, int n, int R) {
    int L = full.shape[0], A = full.shape[1], H = full.shape[2];
    for (long i = blockIdx.x * (long)blockDim.x + threadIdx.x; i < (long)L * n * H; i += (long)gridDim.x * blockDim.x) {
        int h = i % H, r = (i / H) % n, l = i / ((long)n * H), a = idx[r];
        snap_st[((long)l * R + r) * H + h] = full.data[((long)l * A + (a < 0 ? 0 : a)) * H + h];
        if (i < n) snap_rng[i] = rng[idx[i] < 0 ? 0 : idx[i]];
    }
}

/* persistent mode: per-game mailboxes in mapped host memory, records written exactly as sched_pre/sched_post do */
struct PiRun {
    volatile int *req_seq, *req_tt, *resp_seq, *stop; int* served; int* batch;
    const int4* ring; int4* cring; int qmask, qstride, poll_ns; unsigned int *heads, *ctails; /* per pipeline: ready queue (workers -> GPU), finished queue (GPU -> collector) */
    const unsigned char* slots; long slot_stride; unsigned char* image; int row, obsp; /* PUF_PINFER_DELTA */
    const unsigned char *obs, *mask; const float *rew, *term; float* actions;
    precision_t* state; curandStatePhilox4_32_10_t* rng; StepRecord dst; precision_t* init; int Op, Mp, Ap, horizon, A, P, G, L, H;
};
#ifndef PI_MINBLOCKS
#define PI_MINBLOCKS 2 /* register cap so training kernels can share the SMs this kernel holds */
#endif
__global__ void __launch_bounds__(PI_NW * 32, PI_MINBLOCKS) pinfer_persist_kernel(PiWeights W, const PiBuf* bufs, PiRun run) {
    __shared__ PiSmem sm; __shared__ int s_n, s_quit, s_k; __shared__ float s_rew, s_term;
    int G = run.G, P = run.P, pipe = blockIdx.x / G, rank = blockIdx.x % G, L = run.L, H = run.H, A = run.A;
    PiBuf B = bufs[pipe];
    PiProf pf = {rank == 0 && threadIdx.x == 0, pi_now()};
    volatile int* bat = run.batch + pipe * (1 + 3 * PI_MB);
    int na = (A - pipe + P - 1) / P; long quota = (long)na * run.horizon, served = 0;
    for (;;) {
        if (rank == 0) {
            unsigned int head = run.heads[pipe];
            const int4* ring = run.ring + (long)pipe * (run.qmask + 1) * run.qstride;
            for (;;) {
                int ready = 0; int4 e = make_int4(0, 0, 0, 0);
                if (threadIdx.x < PI_MB) { e = __ldcv(&ring[(long)((head + threadIdx.x) & run.qmask) * run.qstride]); ready = (unsigned int)e.w == head + threadIdx.x + 1; }
                unsigned int m = __ballot_sync(0xffffffffu, ready);
                if (threadIdx.x == 0) s_n = __ffs(~m) - 1 < 0 ? 32 : __ffs(~m) - 1; /* ready prefix */
                __syncthreads();
                int n = min(s_n, PI_MB);
                if (n > 0) {
                    if (threadIdx.x < n) { bat[1 + threadIdx.x] = e.x; bat[1 + PI_MB + threadIdx.x] = e.z; bat[1 + 2 * PI_MB + threadIdx.x] = e.y; }
                    if (threadIdx.x == 0) { bat[0] = n; run.heads[pipe] = head + n; }
                    served += n; break;
                }
                if (threadIdx.x == 0) s_quit = served >= quota || *run.stop;
                __syncthreads();
                if (s_quit) { if (threadIdx.x == 0) bat[0] = -1; break; }
                __nanosleep(run.poll_ns);
            }
        }
        pi_barrier(B.bar, G);
        pf.mark(0);
        int n = bat[0];
        if (n < 0) return;
        if (pf.on) atomicAdd(&g_pi_prof[62], 1ULL), atomicAdd(&g_pi_prof[63], (unsigned long long)n);
        /* pre (sched_pre_kernel + the step-record copies), rows owned round-robin; the front of row r runs on the same block */
        for (int r = rank; r < n; r += G) {
            int a = bat[1 + r], tt = bat[1 + 2 * PI_MB + r]; long row = (long)tt * A + a;
            if (threadIdx.x == 0) { s_rew = ((const volatile float*)run.rew)[a]; s_term = ((const volatile float*)run.term)[a];
                if (run.slots) s_k = __ldcv((const int*)(run.slots + (long)a * run.slot_stride) + 1); }
            __syncthreads();
            if (run.slots) { /* delta record of agent a (header, then 36-byte entries) -> the agent's device image -> B.obs / record / mask */
              const unsigned char* rec0 = run.slots + (long)a * run.slot_stride; unsigned char* img = run.image + (long)a * run.row;
              int k = s_k;
              for (int i = threadIdx.x; i < k * 8; i += blockDim.x) {
                  const unsigned char* ent = rec0 + 8 + 36 * (i >> 3); int b = __ldcv((const int*)ent);
                  ((unsigned int*)(img + 32 * b))[i & 7] = __ldcv((const unsigned int*)(ent + 4) + (i & 7));
              }
              __syncthreads();
              unsigned short* dst = (unsigned short*)(B.obs + (long)r * NH_OBS_SIZE); unsigned short* rec = (unsigned short*)(run.dst.obs + row * run.Op);
              for (int i = threadIdx.x; i < NH_OBS_SIZE / 2; i += blockDim.x) { unsigned short v = ((const unsigned short*)img)[i]; dst[i] = v; rec[i] = v; }
              for (int i = threadIdx.x; i < W.mask; i += blockDim.x) { precision_t pv = from_float((float)img[run.obsp + i]); B.mask[(long)r * W.mask + i] = pv; run.dst.mask[row * run.Mp + i] = pv; }
            } else { /* host row -> device copy + rollout record, 16-byte uncached loads over the aligned span */
              const unsigned char* src = run.obs + (long)a * NH_OBS_SIZE; uintptr_t s0 = (uintptr_t)src & ~(uintptr_t)15; int nv = (int)(((uintptr_t)src + NH_OBS_SIZE + 15 - s0) / 16);
              unsigned char* dst = B.obs + (long)r * NH_OBS_SIZE; unsigned char* rec = (unsigned char*)(run.dst.obs + row * run.Op);
              for (int i = threadIdx.x; i < nv; i += blockDim.x) {
                  uint4 v = __ldcv((const uint4*)(s0 + 16 * (uintptr_t)i)); const unsigned char* vb = (const unsigned char*)&v;
                  long o = (long)(s0 + 16 * (uintptr_t)i) - (long)(uintptr_t)src;
                  for (int j = 0; j < 16; j++) if (o + j >= 0 && o + j < NH_OBS_SIZE) { dst[o + j] = vb[j]; rec[o + j] = vb[j]; }
              }
              const unsigned char* m = run.mask + (long)a * W.mask; uintptr_t m0 = (uintptr_t)m & ~(uintptr_t)15; int mv = (int)(((uintptr_t)m + W.mask + 15 - m0) / 16);
              for (int i = threadIdx.x; i < mv; i += blockDim.x) {
                  uint4 v = __ldcv((const uint4*)(m0 + 16 * (uintptr_t)i)); const unsigned char* vb = (const unsigned char*)&v;
                  long o = (long)(m0 + 16 * (uintptr_t)i) - (long)(uintptr_t)m;
                  for (int j = 0; j < 16; j++) if (o + j >= 0 && o + j < W.mask) { precision_t pv = from_float((float)vb[j]); B.mask[(long)r * W.mask + o + j] = pv; run.dst.mask[row * run.Mp + o + j] = pv; }
              } }
            float term = s_term;
            if (threadIdx.x == 0) { run.dst.rew[row] = from_float(s_rew); run.dst.term[row] = from_float(term); B.rng[r] = run.rng[a]; }
            for (int i = threadIdx.x; i < L * H; i += blockDim.x) {
                int l = i / H, h = i % H;
                precision_t v = run.state[((long)l * A + a) * H + h];
                if (term != 0.0f) v = from_float(0.0f);
                B.st[((long)l * PI_MB + r) * H + h] = v;
                if (run.init && tt % run.horizon == 0) run.init[(long)(tt / run.horizon) * L * A * H + ((long)l * A + a) * H + h] = v;
            }
            __syncthreads();
        }
        pf.mark(1);
        pi_forward(W, B, n, rank, G, sm, pf);
        pf.mark(40);
        /* post (sched_post_kernel), then the actions and the response flag to the host */
        for (int r = rank; r < n; r += G) {
            int a = bat[1 + r], sq = bat[1 + PI_MB + r], tt = bat[1 + 2 * PI_MB + r]; long row = (long)tt * A + a;
            for (int i = threadIdx.x; i < L * H; i += blockDim.x) { int l = i / H, h = i % H; run.state[((long)l * A + a) * H + h] = B.st[((long)l * PI_MB + r) * H + h]; }
            if (threadIdx.x < NUM_ATNS) { float v = B.act[r * NUM_ATNS + threadIdx.x]; run.dst.actions[row * run.Ap + threadIdx.x] = v; ((volatile float*)run.actions)[(long)a * NUM_ATNS + threadIdx.x] = v; }
            if (threadIdx.x == 0) { run.rng[a] = B.rng[r]; run.dst.lp[row] = B.lp[r]; run.dst.val[row] = B.val[r]; }
        }
        __threadfence_system();
        __syncthreads();
        { int own = 0; for (int r = rank; r < n; r += G) own++;
          __shared__ unsigned int s_pos;
          if (threadIdx.x == 0 && own) s_pos = atomicAdd(&run.ctails[pipe], (unsigned int)own);
          __syncthreads();
          int4* cr = run.cring + (long)pipe * (run.qmask + 1) * run.qstride;
          if (threadIdx.x < own) { int r = rank + G * threadIdx.x; unsigned int pos = s_pos + threadIdx.x;
              volatile int* q = (volatile int*)&cr[(long)(pos & run.qmask) * run.qstride]; q[0] = bat[1 + r]; __threadfence_system(); q[3] = (int)(pos + 1); } }
        pf.mark(41);
        pi_barrier(B.bar, G);
        pf.mark(42);
    }
}

struct Pinfer {
    int on, test_every, G, P; long tests; PiWeights W; PiBuf B; Allocator alloc; Activations acts;
    std::vector<PiBuf> bufs; PiBuf* d_bufs; PiRun run; cudaStream_t stream; int *h_req_seq, *h_req_tt, *h_resp_seq, *h_stop, *pseq, *last_resp;
    void* tab_acts; Weights* w;
    std::vector<precision_t*> packed; std::vector<std::pair<const Prec*, precision_t*>> pack_list; long packed_version;
    precision_t* snap_st[8]; curandStatePhilox4_32_10_t* snap_rng[8]; unsigned int* stats; /* snapshots per slot: slots run concurrently */
};
static Pinfer g_pi = {};

static precision_t* pi_packed(const Prec& w) {
    int N = (int)w.shape[0], K = (int)(numel((int64_t*)w.shape) / w.shape[0]), Np = (N + 15) / 16 * 16, Kp = (K + 15) / 16 * 16;
    precision_t* d; assert(cudaMalloc(&d, (size_t)Np * Kp * sizeof(precision_t)) == cudaSuccess);
    g_pi.pack_list.push_back({&w, d}); return d;
}
static void pi_pack_all(cudaStream_t stream) {
    for (auto& e : g_pi.pack_list) {
        const Prec& w = *e.first; int N = (int)w.shape[0], K = (int)(numel((int64_t*)w.shape) / w.shape[0]);
        pi_pack_kernel<<<64, 256, 0, stream>>>(e.second, w.data, N, K, (N + 15) / 16 * 16, (K + 15) / 16 * 16);
    }
}
/* pinfer buffers, weight views (packed copies of the weights w) and tables (from the encoder activations tab) */
static PiBuf pi_make_buf(PuffeRL* p, Weights* w, void** enc_acts) {
    Policy* pol = &p->policies[0];
    Allocator* alloc = (Allocator*)calloc(1, sizeof(Allocator)); NethackEncoderActivations* saved = nh_enc_last;
    Activations acts = arch_reg_rollout(&pol->arch, pol->weights, alloc, PI_MB);
    nh_enc_last = saved;
    alloc_create(alloc);
    if (enc_acts) *enc_acts = acts.encoder;
    NethackEncoderActivations* ea = (NethackEncoderActivations*)acts.encoder; MinGRUActivations* ga = (MinGRUActivations*)acts.network;
    NethackDecoderActivations* da = (NethackDecoderActivations*)acts.decoder;
    PiBuf B = {};
    B.glyph_idx = ea->glyph_idx.data; B.crop = ea->crop_glyph.data; B.inv_idx = ea->inv_idx.data; B.invt_idx = ea->invt_idx.data;
    B.msg_ids = ea->msg_ids.data; B.lm_gid = ea->lm_gid.data; B.li_gid = ea->li_gid.data; B.sp_idx = ea->spell_idx.data; B.ide_idx = ea->ide_idx.data;
    B.x_local = ea->x_local.data; B.terr_tf = ea->terr_tf.data; B.sfeat = ea->inv_sfeat.data; B.inv_out = ea->inv_out.data;
    B.bl_feats = ea->bl_feats.data; B.msg_out = ea->msg_out.data; B.lm_tok = ea->lm_tok.data; B.li_tok = ea->li_tok.data;
    B.spk_keys = ea->spk_keys.data; B.sp_in = ea->spk_in.data; B.concat = ea->concat.data;
    B.loc_h1 = ea->loc_h1.data; B.loc_out = ea->loc_out.data; B.terr_h = ea->terr_h.data; B.glb_out = ea->glb_out.data; B.bl_out = ea->bl_out.data;
    B.mh1 = ea->mh1.data; B.mvv = ea->mvv.data; B.mrp = ea->mrp.data; B.mh1m = ea->mh1m.data; B.mvm = ea->mvm.data;
    B.irp = ea->irp.data; B.mh1i = ea->mh1i.data; B.mvi = ea->mvi.data; B.sph1 = ea->sph1.data; B.spv = ea->spv.data; B.enc_out = ea->out.data;
    MinGRUWeights* gw = (MinGRUWeights*)w->network; int L = gw->num_layers, H = gw->hidden; assert(L <= PI_MAXL);
    for (int l = 0; l < L; l++) B.comb[l] = ga->combined[l].data;
    B.gru_out = ga->out.data; B.tmp = da->tmp.data; B.q = da->q.data; B.kmat = da->kmat.data; B.dec_out = da->out.data;
    int mask = p->vec->mask_size;
    assert(cudaMalloc(&B.obs, (size_t)PI_MB * NH_OBS_SIZE) == cudaSuccess);
    assert(cudaMalloc(&B.mask, (size_t)PI_MB * mask * sizeof(precision_t)) == cudaSuccess);
    assert(cudaMalloc(&B.st, (size_t)L * PI_MB * H * sizeof(precision_t)) == cudaSuccess);
    assert(cudaMalloc(&B.lp, PI_MB * sizeof(precision_t)) == cudaSuccess); assert(cudaMalloc(&B.val, PI_MB * sizeof(precision_t)) == cudaSuccess);
    assert(cudaMalloc(&B.rng, PI_MB * sizeof(curandStatePhilox4_32_10_t)) == cudaSuccess);
    assert(cudaMalloc(&B.agent, PI_MB * sizeof(int)) == cudaSuccess); assert(cudaMalloc(&B.rew, PI_MB * 4) == cudaSuccess); assert(cudaMalloc(&B.term, PI_MB * 4) == cudaSuccess);
    assert(cudaMalloc(&B.part, (size_t)2 * PI_PART1 * sizeof(float)) == cudaSuccess);
    assert(cudaMalloc(&B.act, (size_t)PI_MB * NUM_ATNS * sizeof(float)) == cudaSuccess);
    assert(cudaMalloc(&B.bar, 64 * sizeof(unsigned int)) == cudaSuccess); cudaMemset(B.bar, 0, 64 * sizeof(unsigned int));
    return B;
}
static void pinfer_setup(PuffeRL* p, Weights* w, void* tab_acts) {
    Pinfer& P = g_pi; P.w = w;
    P.test_every = getenv("PUF_PINFER_TEST") ? atoi(getenv("PUF_PINFER_TEST")) : 0;
    P.G = getenv("PUF_PINFER_G") ? atoi(getenv("PUF_PINFER_G")) : 8;
    P.P = getenv("PUF_PINFER_P") ? atoi(getenv("PUF_PINFER_P")) : 4;
    int npipe = getenv("PUF_PINFER") && atoi(getenv("PUF_PINFER")) ? P.P : 1;
    void* own_tab = NULL;
    for (int i = 0; i < npipe; i++) P.bufs.push_back(pi_make_buf(p, w, i == 0 ? &own_tab : NULL));
    P.B = P.bufs[0];
    MinGRUWeights* gw = (MinGRUWeights*)w->network; int L = gw->num_layers, H = gw->hidden; int mask = p->vec->mask_size;
    if (!tab_acts) tab_acts = own_tab;
    P.tab_acts = tab_acts;
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w->encoder; NethackDecoderWeights* dw = (NethackDecoderWeights*)w->decoder;
    NethackEncoderActivations* ta = (NethackEncoderActivations*)tab_acts;
    PiWeights& W = P.W;
    W.locc_w = ew->locc_w.data; W.inv1_b = ew->inv1_b.data; W.inv1s_w = ew->inv1s_w.data; W.msg_w = ew->msg_w.data; W.spk_w = ew->spk_w.data;
    W.role_w = ew->ide_role_w.data; W.race_w = ew->ide_race_w.data; W.gend_w = ew->ide_gend_w.data; W.algn_w = ew->ide_algn_w.data;
    W.e_eff = ta->e_eff.data; W.inv_T = ta->inv_T.data; W.invt_T = ta->invt_T.data;
    W.locc_lut = nh_locc_lut_dev; W.terrc_lut = nh_terrc_lut_dev; W.secband_lut = nh_secband_lut_dev; W.haz_lut = nh_haz_lut_dev;
    W.loc_w = pi_packed(ew->loc_w); W.loc_b = ew->loc_b.data; W.loc2_w = pi_packed(ew->loc2_w); W.loc2_b = ew->loc2_b.data;
    W.terr1_w = pi_packed(ew->terr1_w); W.terr1_b = ew->terr1_b.data; W.terr2_w = pi_packed(ew->terr2_w); W.terr2_b = ew->terr2_b.data;
    W.bl_w = pi_packed(ew->bl_w); W.bl_b = ew->bl_b.data;
    W.mv1_w = pi_packed(ew->mv1_w); W.mv1_b = ew->mv1_b.data; W.mv2_w = pi_packed(ew->mv2_w); W.mv2_b = ew->mv2_b.data;
    W.mr_w = pi_packed(ew->mr_w); W.mr_b = ew->mr_b.data; W.mm1_w = pi_packed(ew->mm1_w); W.mm1_b = ew->mm1_b.data; W.mm2_w = pi_packed(ew->mm2_w); W.mm2_b = ew->mm2_b.data;
    W.ir_w = pi_packed(ew->ir_w); W.ir_b = ew->ir_b.data; W.im1_w = pi_packed(ew->im1_w); W.im1_b = ew->im1_b.data; W.im2_w = pi_packed(ew->im2_w); W.im2_b = ew->im2_b.data;
    W.spm1_w = pi_packed(ew->spm1_w); W.spm1_b = ew->spm1_b.data; W.spm2_w = pi_packed(ew->spm2_w); W.spm2_b = ew->spm2_b.data;
    W.proj_w = pi_packed(ew->proj_w); W.proj_b = ew->proj_b.data;
    for (int l = 0; l < L; l++) W.gru_w[l] = pi_packed(gw->weights[l]);
    W.lin_w = pi_packed(dw->lin_w); W.q_w = pi_packed(dw->q_w); W.k_w = pi_packed(dw->k_w); W.tau = dw->tau.data;
    W.act_sizes = p->act_sizes; W.L = L; W.H = H; W.mask = mask;
    int R = p->vec->agents_per_buf;
    for (int s = 0; s < p->vec->sched_slots && s < 8; s++) {
        assert(cudaMalloc(&P.snap_st[s], (size_t)L * R * H * sizeof(precision_t)) == cudaSuccess);
        assert(cudaMalloc(&P.snap_rng[s], (size_t)R * sizeof(curandStatePhilox4_32_10_t)) == cudaSuccess);
    }
    assert(cudaMalloc(&P.stats, PI_STATS * sizeof(unsigned int)) == cudaSuccess); cudaMemset(P.stats, 0, PI_STATS * sizeof(unsigned int));
    P.packed_version = -1; P.on = 1;
    fprintf(stderr, "PINFER setup: G=%d MB=%d L=%d H=%d mask=%d test_every=%d packed=%zu\n", P.G, PI_MB, L, H, mask, P.test_every, P.pack_list.size());
}
/* ---- persistent mode (PUF_PINFER=1): workers post to per-game mailboxes, a collector thread returns finished games ---- */
template <typename T> static T* pi_host_mapped(size_t n, T** dev) {
    T* h; assert(cudaHostAlloc((void**)&h, n * sizeof(T), cudaHostAllocMapped | cudaHostAllocPortable) == cudaSuccess);
    memset((void*)h, 0, n * sizeof(T)); assert(cudaHostGetDevicePointer((void**)dev, h, 0) == cudaSuccess); return h;
}
static unsigned char *g_pi_shadow, *g_pi_hslots; static long g_pi_slot_stride; static int g_pi_row, g_pi_obsp, g_pi_nblk;
static void pi_delta_encode(VecEnv* vec, int a) { /* changed 32-byte blocks of [obs | mask] against the host shadow, written to the agent's slot */
    unsigned char cur[8192] __attribute__((aligned(64))); int row = g_pi_row, obsp = g_pi_obsp; long mask = vec->mask_size;
    memset(cur + NH_OBS_SIZE, 0, obsp - NH_OBS_SIZE); memcpy(cur, vec->observations + (size_t)a * OBS_SIZE, NH_OBS_SIZE);
    memset(cur + obsp + mask, 0, row - obsp - mask); memcpy(cur + obsp, vec->action_mask + (size_t)a * mask, mask);
    unsigned char* prev = g_pi_shadow + (size_t)a * row; unsigned char* slot = g_pi_hslots + (size_t)a * g_pi_slot_stride; unsigned char* e = slot + 8; int k = 0;
    for (int b = 0; b < g_pi_nblk; b++) {
        const unsigned long long* c = (const unsigned long long*)(cur + 32 * b); unsigned long long* q = (unsigned long long*)(prev + 32 * b);
        if ((c[0] ^ q[0]) | (c[1] ^ q[1]) | (c[2] ^ q[2]) | (c[3] ^ q[3])) { *(unsigned int*)e = (unsigned int)b; memcpy(e + 4, c, 32); q[0] = c[0]; q[1] = c[1]; q[2] = c[2]; q[3] = c[3]; e += 36; k++; }
    }
    ((int*)slot)[0] = a; ((int*)slot)[1] = k;
}
static int4 *g_pi_hring, *g_pi_hcring; static unsigned int* g_pi_htails; static unsigned int* g_pi_hcheads; static int g_pi_qmask, g_pi_qstride;
static void pi_push(void* ctx, int a, double now) {
    PuffeRL* p = (PuffeRL*)ctx; VecEnv* vec = p->vec; (void)now;
    if (g_pi_hslots) pi_delta_encode(vec, a);
    if (g_pi_hring) {
        int pipe = a % g_pi.P; unsigned int pos = __atomic_fetch_add(&g_pi_htails[pipe * 16], 1u, __ATOMIC_ACQ_REL);
        volatile int* e = (volatile int*)&g_pi_hring[((long)pipe * (g_pi_qmask + 1) + (pos & g_pi_qmask)) * g_pi_qstride];
        e[0] = a; e[1] = vec->sched_write_slot * p->hypers.horizon + vec->sched->agent[a].t; e[2] = ++g_pi.pseq[a];
        __atomic_store_n((int*)&e[3], (int)(pos + 1), __ATOMIC_RELEASE);
        return;
    }
    g_pi.h_req_tt[a] = vec->sched_write_slot * p->hypers.horizon + vec->sched->agent[a].t;
    __atomic_store_n(&g_pi.h_req_seq[a], ++g_pi.pseq[a], __ATOMIC_RELEASE);
}
static void* pi_collector_main(void* arg) {
    PuffeRL* p = (PuffeRL*)arg; VecEnv* vec = p->vec; EnvSched* es = vec->sched; int A = p->hypers.total_agents;
    { int cpu = getenv("PUF_PINFER_CPU") ? atoi(getenv("PUF_PINFER_CPU")) : 1; if (cpu >= 0) ep_pin_cpu(cpu); }
    int ids[256];
    for (;;) {
        if (__atomic_load_n(&vec->shutdown, __ATOMIC_ACQUIRE)) return NULL;
        if (!__atomic_load_n(&es->running, __ATOMIC_ACQUIRE)) { struct timespec ts = {0, 20000}; nanosleep(&ts, NULL); continue; }
        int k = 0;
        if (g_pi_hcring) for (int pipe = 0; pipe < g_pi.P; pipe++) {
            int4* cr = g_pi_hcring + (long)pipe * (g_pi_qmask + 1) * g_pi_qstride;
            for (;;) {
                unsigned int h = g_pi_hcheads[pipe]; volatile int* e = (volatile int*)&cr[(long)(h & g_pi_qmask) * g_pi_qstride];
                if ((unsigned int)__atomic_load_n((int*)&e[3], __ATOMIC_ACQUIRE) != h + 1) break;
                ids[k++] = e[0]; g_pi_hcheads[pipe] = h + 1;
                if (k == 256) { es_actions_back(es, ids, k); k = 0; }
            }
        }
        else for (int a = 0; a < A; a++) {
            int r = __atomic_load_n(&g_pi.h_resp_seq[a], __ATOMIC_ACQUIRE);
            if (r != g_pi.last_resp[a]) { g_pi.last_resp[a] = r; ids[k++] = a; if (k == 256) { es_actions_back(es, ids, k); k = 0; } }
        }
        if (k) es_actions_back(es, ids, k); else for (int i = 0; i < 8; i++) _mm_pause();
    }
}
static void pinfer_persist_setup(PuffeRL* p) {
    Pinfer& P = g_pi; VecEnv* vec = p->vec; int A = p->hypers.total_agents;
    const char* ml = getenv("CUDA_MODULE_LOADING");
    if (!ml || strcmp(ml, "EAGER")) { fprintf(stderr, "PUF_PINFER needs CUDA_MODULE_LOADING=EAGER (lazy loading stalls every new kernel while the persistent kernel runs)\n"); exit(1); }
    PiRun& r = P.run; int *d;
    P.h_req_seq = pi_host_mapped<int>(A, &d); r.req_seq = d; P.h_req_tt = pi_host_mapped<int>(A, &d); r.req_tt = d;
    P.h_resp_seq = pi_host_mapped<int>(A, &d); r.resp_seq = d; P.h_stop = pi_host_mapped<int>(1, &d); r.stop = d;
    P.pseq = (int*)calloc(A, sizeof(int)); P.last_resp = (int*)calloc(A, sizeof(int));
    assert(cudaMalloc(&r.served, A * sizeof(int)) == cudaSuccess); cudaMemset(r.served, 0, A * sizeof(int));
    assert(cudaMalloc(&r.batch, P.P * (1 + 3 * PI_MB) * sizeof(int)) == cudaSuccess); cudaMemset(r.batch, 0, P.P * (1 + 3 * PI_MB) * sizeof(int));
    assert(cudaMalloc(&P.d_bufs, P.bufs.size() * sizeof(PiBuf)) == cudaSuccess);
    cudaMemcpy(P.d_bufs, P.bufs.data(), P.bufs.size() * sizeof(PiBuf), cudaMemcpyHostToDevice);
    assert(cudaHostGetDevicePointer((void**)&r.obs, vec->observations, 0) == cudaSuccess);
    assert(cudaHostGetDevicePointer((void**)&r.mask, vec->action_mask, 0) == cudaSuccess);
    assert(cudaHostGetDevicePointer((void**)&r.rew, vec->rewards, 0) == cudaSuccess);
    assert(cudaHostGetDevicePointer((void**)&r.term, vec->terminals, 0) == cudaSuccess);
    assert(cudaHostGetDevicePointer((void**)&r.actions, vec->actions, 0) == cudaSuccess);
    r.state = p->sched_state.data; r.rng = p->sched_rng;
    RolloutBuf& ro = p->rollouts;
    r.dst = {ro.observations.data, ro.action_mask.data, ro.logprobs.data, ro.values.data, ro.rewards.data, ro.terminals.data, ro.actions.data};
    r.Op = ro.observations.shape[2]; r.Mp = ro.action_mask.shape[2]; r.Ap = ro.actions.shape[2]; r.init = ro.initial_states.data;
    r.horizon = p->hypers.horizon; r.A = A; r.P = P.P; r.G = P.G; r.L = P.W.L; r.H = P.W.H;
    r.slots = NULL; r.image = NULL;
    { int na = (A + P.P - 1) / P.P, cap = 1; while (cap < 2 * na) cap <<= 1; g_pi_qmask = cap - 1; r.qmask = cap - 1;
      g_pi_qstride = r.qstride = getenv("PUF_PINFER_QSTRIDE") ? atoi(getenv("PUF_PINFER_QSTRIDE")) : 1;
      r.poll_ns = getenv("PUF_PINFER_POLL_NS") ? atoi(getenv("PUF_PINFER_POLL_NS")) : 200;
      int4 *dr, *dc; g_pi_hring = pi_host_mapped<int4>((size_t)P.P * cap * g_pi_qstride, &dr); g_pi_hcring = pi_host_mapped<int4>((size_t)P.P * cap * g_pi_qstride, &dc); r.ring = dr; r.cring = dc;
      g_pi_htails = (unsigned int*)aligned_alloc(64, P.P * 64); memset(g_pi_htails, 0, P.P * 64);
      g_pi_hcheads = (unsigned int*)calloc(P.P, sizeof(unsigned int));
      assert(cudaMalloc(&r.heads, P.P * sizeof(unsigned int)) == cudaSuccess); cudaMemset(r.heads, 0, P.P * sizeof(unsigned int));
      assert(cudaMalloc(&r.ctails, P.P * sizeof(unsigned int)) == cudaSuccess); cudaMemset(r.ctails, 0, P.P * sizeof(unsigned int));
      fprintf(stderr, "PINFER queues: %d per pipeline\n", cap); }
    if (getenv("PUF_PINFER_DELTA") && atoi(getenv("PUF_PINFER_DELTA"))) {
        g_pi_obsp = (NH_OBS_SIZE + 31) / 32 * 32; g_pi_row = g_pi_obsp + ((int)vec->mask_size + 31) / 32 * 32; g_pi_nblk = g_pi_row / 32;
        assert(g_pi_row <= 8192);
        g_pi_slot_stride = ((8 + 36L * g_pi_nblk) + 63) / 64 * 64;
        g_pi_shadow = (unsigned char*)aligned_alloc(64, (size_t)A * g_pi_row); memset(g_pi_shadow, 0, (size_t)A * g_pi_row);
        unsigned char* ds; g_pi_hslots = pi_host_mapped<unsigned char>((size_t)A * g_pi_slot_stride, &ds); r.slots = ds; r.slot_stride = g_pi_slot_stride;
        assert(cudaMalloc(&r.image, (size_t)A * g_pi_row) == cudaSuccess); cudaMemset(r.image, 0, (size_t)A * g_pi_row);
        r.row = g_pi_row; r.obsp = g_pi_obsp;
        fprintf(stderr, "PINFER delta slots: row %d bytes (%d blocks), slot stride %ld\n", g_pi_row, g_pi_nblk, g_pi_slot_stride);
    }
    int lo, hi; cudaDeviceGetStreamPriorityRange(&lo, &hi); assert(cudaStreamCreateWithPriority(&P.stream, cudaStreamNonBlocking, hi) == cudaSuccess);
    vec->sched->push_hook = pi_push;
    pthread_t th; pthread_create(&th, NULL, pi_collector_main, p);
    fprintf(stderr, "PINFER persistent: pipelines=%d x %d blocks, micro-batch %d rows, Op=%d Mp=%d Ap=%d init=%p\n", P.P, P.G, PI_MB, r.Op, r.Mp, r.Ap, (void*)r.init);
}
static void pinfer_segment_begin(PuffeRL* p) {
    Pinfer& P = g_pi;
    if (P.packed_version != p->actor_param_version) { pi_pack_all(P.stream); P.packed_version = p->actor_param_version; }
    nethack_encoder_refresh_tables(P.w->encoder, P.tab_acts, P.stream);
    PiWeights W = P.W; W.locc_lut = nh_locc_lut_dev; W.terrc_lut = nh_terrc_lut_dev; W.secband_lut = nh_secband_lut_dev; W.haz_lut = nh_haz_lut_dev;
    *P.h_stop = 0;
    pinfer_persist_kernel<<<P.P * P.G, PI_NW * 32, 0, P.stream>>>(W, P.d_bufs, P.run);
    cudaError_t e = cudaGetLastError(); if (e != cudaSuccess) { fprintf(stderr, "PINFER launch failed: %s\n", cudaGetErrorString(e)); exit(1); }
}
static void pinfer_segment_end(PuffeRL* p) {
    (void)p; cudaError_t e = cudaStreamSynchronize(g_pi.stream);
    if (e != cudaSuccess) { fprintf(stderr, "PINFER kernel failed: %s\n", cudaGetErrorString(e)); exit(1); }
}
static void pinfer_report(long fwd) {
    unsigned int s[PI_STATS]; cudaMemcpy(s, g_pi.stats, sizeof s, cudaMemcpyDeviceToHost); cudaMemset(g_pi.stats, 0, sizeof s);
    const char* nm[PI_NQ] = {"concat", "enc", "gru", "dec", "state", "logprob", "value", "comb0", "comb1", "comb2", "comb3"};
    char line[2048]; int o = snprintf(line, sizeof line, "PINFER_TEST fwd=%ld rows=%u action_rows_differ=%u", fwd, s[PI_STAT_ROWS], s[PI_STAT_ACTROWS]);
    for (int q = 0; q < PI_NQ; q++) { float d, r; memcpy(&d, &s[2 * q], 4); memcpy(&r, &s[2 * q + 1], 4); o += snprintf(line + o, sizeof line - o, " %s=%.2e/%.2e", nm[q], d, r); }
    fprintf(stderr, "%s\n", line);
}
