// nethack.cu: the NetHack policy's encoder and decoder, in the style of ocean/minimal/minimal.cu. Included by src/ocean.cu.
//
// One glyph embedding feeds every view of the observation: a 9x9 egocentric crop (class table, two layers), terrain
// counts and landmarks (two layers), blstats features (one layer), a trigram bag over the message, identity tables,
// and four entity sets (inventory, nearby monsters, nearby items, spells) whose slot reps go through a 16 -> 64 -> 64
// MLP and pool by sum and max. The concat (1698) projects to the trunk width.
//
// forward:  weight tables -> per-row features -> dense MLPs -> one warp per entity owner -> projection
// backward: the mirror image. Weight grads accumulate in registers over a fixed grid and partials reduce in fixed
//           order; embedding-indexed grads go through 2^24 fixed point, so every run is bit-deterministic.
// Training rows whose entity bytes equal the previous row's form a run (cut every 16 rows): the run's first row
// computes, the others copy its outputs, and the backward sums the run's gradients once.
#include <vector>
#include <mutex>
#include "tile_gemm.h"
#ifndef PUF_BYTE_OBS
#error "nethack.cu reads byte observations (-DPUF_BYTE_OBS)"
#endif

// ---- observation layout (written by ocean/nethack/netlib.h) and model widths ----

static constexpr int NH_MAPW = 79, NH_MAPH = 21, NH_MGRID = NH_MAPW * NH_MAPH;
// MAX_GLYPH + 1 (NetHack 3.6.6) + the env's unidentified-appearance tokens (5977..6165), engrave-test tags (6166..6168)
// and the named-type tag (6169)
static constexpr int NH_APP_BASE = NETHACK_APP_BASE, NH_GLYPH_VOCAB = NETHACK_APP_BASE + NETHACK_APP_N + 4;
static constexpr int NH_PAD_GLYPH = 5976; // NO_GLYPH: empty slots, off-map cells
static constexpr int NH_BODY_OFF = 1144, NH_OBJ_LO = 1906;
static constexpr int NH_ACTIONS = NETHACK_NUM_ACTIONS, NH_OCLASSES = 18, NH_SPELL_SLOTS = 8, NH_INV = 55;
static constexpr int NH_BL_RAW = 27, NH_ST_RAW = 8, NH_MSG_LEN = 128, NH_V3K = NETHACK_V3_K;
static constexpr int NH_BL_HP = 10, NH_BL_ENE = 14, NH_BL_HUNGER = 21, NH_BL_DNUM = 23, NH_BL_CONDITION = 25;
static constexpr int NH_EXTRA_SHOP = 2 + NH_OCLASSES;                                   // extra ints: shop pair
static constexpr int NH_EX_ROLEOH = 2 + NH_OCLASSES + 2 + 1 + 4 * NH_SPELL_SLOTS + 2;   // role, race, gender one-hots
static constexpr int NH_EX_INTRINS = NH_EX_ROLEOH + 20;                                 // intrinsic bits
static constexpr int NH_BL_OFF = NETHACK_OFF_BLSTATS, NH_INV_OFF = NETHACK_OFF_INV, NH_INVST_OFF = NETHACK_OFF_INVST;
static constexpr int NH_INVTRUE_OFF = NETHACK_OFF_INVTRUE, NH_MSG_OFF = NETHACK_OFF_MSG;
static constexpr int NH_TOKM_OFF = NETHACK_OFF_TOKM, NH_TOKI_OFF = NETHACK_OFF_TOKI, NH_OBS_SIZE = NETHACK_OBS_SIZE;
static_assert(NH_INV_OFF == 3738 && NH_MSG_OFF == 4398 && NH_TOKI_OFF == 4654 && NH_OBS_SIZE == 4782 && NH_V3K == 16, "obs layout");
static_assert(NETHACK_INV_SLOTS == NH_INV && PH_INV_STATE_FIELDS == NH_ST_RAW && NETHACK_MSG_LEN == NH_MSG_LEN, "obs layout");

static constexpr int NH_EMBED_DIM = 32;
static constexpr int NH_CROP = 9, NH_CHALF = 4, NH_CGRID = NH_CROP * NH_CROP;
static constexpr int NH_LOCC_DIM = 8, NH_LOCC_CLASSES = 9;        // wall floor door hazard mon item stone other offmap
static constexpr int NH_LOC_IN = NH_CGRID * NH_LOCC_DIM, NH_LOC_H1 = 256, NH_LOC_HID = 256;
static constexpr int NH_TERRF = 12 * 4 + 8 * 4 * 17, NH_TERR_H1 = 256, NH_GLB_HID = 128; // landmarks, sector/band counts
static constexpr int NH_F_HUNGER = 25, NH_F_COND = NH_F_HUNGER + 7, NH_F_PREV = NH_F_COND + 13; // blstats features
static constexpr int NH_F_INV = NH_F_PREV + ((NH_ACTIONS + 1) & ~1), // prev-action one-hot padded to even
                      NH_F_FRAC = NH_F_INV + NH_OCLASSES, NH_F_DNUM = NH_F_FRAC + 2;
static constexpr int NH_F_ENGR = NH_F_DNUM + 8, NH_F_SHOP = NH_F_ENGR + 2, NH_F_SPELL = NH_F_SHOP + 2;
static constexpr int NH_F_WEIGHT = NH_F_SPELL + 1, NH_F_ROLE = NH_F_WEIGHT + 2, NH_F_INTRINS = NH_F_ROLE + 20;
static constexpr int NH_BL_FEAT = NH_F_INTRINS + 32, NH_BL_HID = 64; // 32 known-property bits
static constexpr int NH_INV_HID = 16, NH_INV_FLAT = NH_INV * NH_INV_HID; // slot rep width = the decoder's key width
static constexpr int NH_SFEAT = 24, NH_MV = 64, NH_LAB_IN = 48;         // slot state features, MLP width, token rep inputs
static constexpr int NH_MSG_VOCAB = 1024, NH_MSG_LOG2V = 10, NH_MSG_HID = 256;
static constexpr int NH_SPKEY = NH_INV_HID, NH_SPIN = NH_EMBED_DIM + 4, NH_SPM = 64;
static constexpr int NH_IDE_ROLE = 16, NH_IDE_RACE = 8, NH_IDE_GEND = 8, NH_IDE_ALGN = 8;
static constexpr int NH_IDE_DIM = NH_IDE_ROLE + NH_IDE_RACE + NH_IDE_GEND + NH_IDE_ALGN;
// concat: local | terrain | blstats hidden | blstats features | message | spells (sum, max, 4 doorstep) | identity |
// inventory (sum, max, pass-through panel 256) | monsters (sum, max, token-0) | items (sum, max, token-0, underfoot)
static constexpr int NH_MSG_CONCAT_OFF = NH_LOC_HID + NH_GLB_HID + NH_BL_HID + NH_BL_FEAT;
static constexpr int NH_SPELL_CONCAT_OFF = NH_MSG_CONCAT_OFF + NH_MSG_HID;
static constexpr int NH_IDE_CONCAT_OFF = NH_SPELL_CONCAT_OFF + 2 * NH_SPM + 4;
static constexpr int NH_MINV_OFF = NH_IDE_CONCAT_OFF + NH_IDE_DIM;
static constexpr int NH_MLM_OFF = NH_MINV_OFF + 2 * NH_MV + 256;
static constexpr int NH_MLI_OFF = NH_MLM_OFF + 2 * NH_MV + NH_INV_HID;
static constexpr int NH_CONCAT = NH_MLI_OFF + 2 * NH_MV + 2 * NH_INV_HID;
static_assert(NH_MSG_CONCAT_OFF == 612 && NH_MINV_OFF == 1040 && NH_MLI_OFF == 1568 && NH_CONCAT == 1728, "concat layout");

// ---- lookup tables ----

// E_eff = E + K[kind(g)] + S[sub(g)]: kind and sub (one row per monster species across its forms) from display.h
// kind: the glyph's block in NetHack 3.6.6's glyph layout (display.h), then the env's appended tokens (10 appearance classes, tags)
__host__ __device__ constexpr int nh_glyph_kind(int g) {
    constexpr int b[24] = {381, 762, 763, 1144, 1525, 1906, 2359, 2446, 2509, 2541, 5589, 5595, 5976, 5977, 5981, 5985, 5989, 5996,
                           6024, 6033, 6058, 6099, 6139, 6166};
    int k = 0;
    while (k < 24 && g >= b[k]) k++;
    return k;
}
// sub: one row per monster species across its forms (normal, pet, detected, body, ridden, statue, swallowing), per explosion and
// zap type, per object, map feature and warning, and per appended token
__host__ __device__ constexpr int nh_glyph_sub(int g) {
    constexpr int b[14] = {0, 381, 762, 763, 1144, 1525, 1906, 2359, 2446, 2509, 2541, 5589, 5595, 5976};
    int k = nh_glyph_kind(g), o = g - (k < 14 ? b[k] : 5977);
    switch (k) {
    case 0: case 1: case 3: case 4: case 5: case 12: return o;
    case 2: return 381;
    case 6: return 382 + o;
    case 7: return 835 + o;
    case 8: return 922 + o / 9;
    case 9: return 929 + o / 4;
    case 10: return o / 8;
    case 11: return 937 + o;
    case 13: return 943;
    default: return 944 + o;
    }
}
static constexpr int NH_NKIND = 25, NH_NSUB = 1137;
static_assert(nh_glyph_kind(NH_GLYPH_VOCAB - 1) == NH_NKIND - 1 && nh_glyph_sub(NH_GLYPH_VOCAB - 1) == NH_NSUB - 1 && nh_glyph_kind(NH_PAD_GLYPH) == 13, "embedding factors");
// the glyphs of each kind and of each sub, ascending: the backward's row sums for K and S
__device__ int nh_kind_csr_off[NH_NKIND + 1], nh_sub_csr_off[NH_NSUB + 1];
__device__ short nh_kind_csr_glyph[NH_GLYPH_VOCAB], nh_sub_csr_glyph[NH_GLYPH_VOCAB];
static void nh_glyph_csr_init(void) {
    static int ko[NH_NKIND + 1], so[NH_NSUB + 1], kc[NH_NKIND], sc[NH_NSUB];
    static short kg[NH_GLYPH_VOCAB], sg[NH_GLYPH_VOCAB];
    for (int g = 0; g < NH_GLYPH_VOCAB; g++) { ko[nh_glyph_kind(g) + 1]++; so[nh_glyph_sub(g) + 1]++; }
    for (int r = 0; r < NH_NKIND; r++) ko[r + 1] += ko[r];
    for (int r = 0; r < NH_NSUB; r++) so[r + 1] += so[r];
    for (int g = 0; g < NH_GLYPH_VOCAB; g++) {
        int k = nh_glyph_kind(g), u = nh_glyph_sub(g);
        kg[ko[k] + kc[k]++] = (short)g; sg[so[u] + sc[u]++] = (short)g;
    }
    cudaMemcpyToSymbol(nh_kind_csr_off, ko, sizeof ko); cudaMemcpyToSymbol(nh_kind_csr_glyph, kg, sizeof kg);
    cudaMemcpyToSymbol(nh_sub_csr_off, so, sizeof so); cudaMemcpyToSymbol(nh_sub_csr_glyph, sg, sizeof sg);
}
// armor category per otyp (ARM_SUIT 0 .. ARM_SHIRT 6, -1 not armor), from the engine at start
static __device__ signed char nh_obj_armcat_dev[NH_NUM_OBJECTS];
// the otyp a glyph stands for: an object glyph's own, an unidentified-appearance token the otyp of its appearance slot
// (shuffles stay inside a class or armour group), else -1
__host__ __device__ __forceinline__ int nh_model_otyp(int g) {
    if (g >= NH_GLYPH_OBJ_OFF && g < NH_GLYPH_OBJ_OFF + NH_NUM_OBJECTS) return g - NH_GLYPH_OBJ_OFF;
    const int lo[10] = {78, 125, 136, 143, 150, 178, 272, 298, 340, 383}, cnt[10] = {4, 4, 4, 7, 28, 9, 25, 41, 40, 27};
    int a = g - NH_APP_BASE;
    for (int k = 0; k < 10 && a >= 0; a -= cnt[k++])
        if (a < cnt[k]) return lo[k] + a;
    return -1;
}

// Per-blstat normalization: log1p fields get log1p(max(v,0))*scale, the rest
// v*scale. Hunger (21) and condition (25) are expanded, not scaled.
__constant__ float NH_BL_SCALE[NH_BL_RAW] = {
    1.f/79, 1.f/21, // x, y
    1.f/25, 1.f/125, 1.f/25, 1.f/25, 1.f/25, 1.f/25, 1.f/25,  // str25 str125 dex con int wis cha
    0.1f, // score (log)
    1.f/200, 1.f/200, 1.f/50, // hp, hpmax, depth
    0.1f, // gold (log)
    1.f/100, 1.f/100, 1.f/10, 1.f/10, 1.f/30, // ene, enemax, ac, hd, xp level
    0.1f, 0.1f, // exp points, time (log)
    0.f, // hunger (expanded)
    1.f/4, 0.f, 1.f/50, // cap, dnum (one-hot), dlevel
    0.f, // condition (expanded)
    1.f, // align
};
__constant__ int NH_BL_ISLOG[NH_BL_RAW] = {
    0,0,0,0,0,0,0,0,0, 1, 0,0,0, 1, 0,0,0,0,0, 1,1, 0, 0,0,0, 0, 0,
};

// (dx, dy) -> sector * 4 + band, dx in [-78, 78], dy in [-20, 20]; glyph -> local class and terrain class; species -> hazard bits
static unsigned char* nh_secband_lut_dev = NULL;
__global__ void nh_secband_init_kernel(unsigned char* lut) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= 157 * 41) return;
    int dy = idx / 157 - 20, dx = idx % 157 - 78;
    int ady = dy < 0 ? -dy : dy, adx = dx < 0 ? -dx : dx;
    int cheb = adx > ady ? adx : ady;
    float a = atan2f((float)dy, (float)dx) + 3.14159265358979f;
    int sct = ((int)(a / 0.78539816339745f)) & 7;
    int band = cheb < 3 ? 0 : cheb < 7 ? 1 : cheb < 15 ? 2 : 3;
    lut[idx] = (unsigned char)(sct * 4 + band);
}
static unsigned char* nh_locc_lut_dev = NULL;  // glyph -> 9-class local id
static unsigned char* nh_terrc_lut_dev = NULL; // glyph -> 17-class terrain id
static void nh_v5_luts_init(void) {
    if (nh_locc_lut_dev) return;
    nh_glyph_csr_init();
    unsigned char* loc = (unsigned char*)malloc(NH_GLYPH_VOCAB);
    unsigned char* ter = (unsigned char*)malloc(NH_GLYPH_VOCAB);
    for (int g = 0; g < NH_GLYPH_VOCAB; g++) {
        int ci = (g >= 2359 && g < 2359 + 96) ? g - 2359 : -1;
        unsigned char lc = 7; // other
        if ((ci >= 1 && ci <= 11) || ci == 17 || ci == 18) lc = 0;      // wall/bars/tree
        else if (ci >= 19 && ci <= 22) lc = 1;                          // floor/corridor
        else if (ci >= 12 && ci <= 16) lc = 2;                          // door
        else if (ci == 32 || ci == 34 || ci == 41
                 || (ci >= 42 && ci <= 64)) lc = 3;                     // hazard terrain
        else if (g >= 0 && g < 1144) lc = 4;                            // monster
        else if ((g >= 1906 && g < 2359) || (g >= 1144 && g < 1525)) lc = 5; // item
        else if (ci == 0) lc = 6;                                       // unexplored
        if (g == NH_PAD_GLYPH) lc = 8;                                  // off-map
        loc[g] = lc;
        unsigned char tc = 255; // not counted
        if (ci == 23 || ci == 25) tc = 0;                               // upstairs
        else if (ci == 24 || ci == 26) tc = 1;                          // downstairs
        else if (ci == 27) tc = 2;                                      // altar
        else if (ci == 31) tc = 3;                                      // fountain
        else if (ci == 30) tc = 4;                                      // sink
        else if (ci == 29) tc = 5;                                      // throne
        else if (ci >= 12 && ci <= 14) tc = 6;                          // open door
        else if (ci == 15 || ci == 16) tc = 7;                          // closed door
        else if (ci >= 42 && ci <= 64) tc = 8;                          // trap
        else if (ci == 28) tc = 9;                                      // grave
        else if (ci >= 1 && ci <= 11) tc = 10;                          // wall
        else if (ci == 17 || ci == 18) tc = 11;                         // bars/tree
        else if (ci == 0) tc = 12;                                      // stone
        else if (ci >= 19 && ci <= 22) tc = 13;                         // floor
        else if ((g >= 1906 && g < 2359) || (g >= 1144 && g < 1525)) tc = 14; // item
        else if (g >= 0 && g < 1144) tc = (g % 381 == 267) ? 16 : 15;   // shk / monster
        ter[g] = tc;
    }
    cudaMalloc(&nh_locc_lut_dev, NH_GLYPH_VOCAB);
    cudaMalloc(&nh_terrc_lut_dev, NH_GLYPH_VOCAB);
    cudaMalloc(&nh_secband_lut_dev, 157 * 41);
    nh_secband_init_kernel<<<grid_size(157 * 41), BLOCK_SIZE>>>(nh_secband_lut_dev);
    cudaMemcpy(nh_locc_lut_dev, loc, NH_GLYPH_VOCAB, cudaMemcpyHostToDevice);
    cudaMemcpy(nh_terrc_lut_dev, ter, NH_GLYPH_VOCAB, cudaMemcpyHostToDevice);
    free(loc); free(ter);
}
static unsigned char* nh_haz_lut_dev = NULL; // species -> hazard bits; also fills the armour categories
static void nh_haz_lut_init(void) {
    if (nh_haz_lut_dev) return;
    unsigned char haz[NETHACK_NUMMONS];
    for (int sp = 0; sp < NETHACK_NUMMONS; sp++) { int h; ph_mon_info(sp, NULL, NULL, &h); haz[sp] = (unsigned char)h; }
    cudaMalloc(&nh_haz_lut_dev, NETHACK_NUMMONS);
    cudaMemcpy(nh_haz_lut_dev, haz, NETHACK_NUMMONS, cudaMemcpyHostToDevice);
    signed char cat[NH_NUM_OBJECTS];
    for (int ot = 0; ot < NH_NUM_OBJECTS; ot++) cat[ot] = (signed char)ph_obj_armor_category(ot);
    cudaMemcpyToSymbol(nh_obj_armcat_dev, cat, sizeof cat);
}

// message trigrams: lowercased chars hashed into NH_MSG_VOCAB buckets
__device__ __forceinline__ int nh_msg_lc(int c) {
    return (c >= 'A' && c <= 'Z') ? c + 32 : c; // lowercase; keep spaces/punct
}
__device__ __forceinline__ int nh_msg_hash(int c0, int c1, int c2) {
    unsigned key = ((unsigned)c0 << 16) | ((unsigned)c1 << 8) | (unsigned)c2;
    return (int)((key * 2654435761u) >> (32 - NH_MSG_LOG2V)); // top log2V bits
}


// ---- GEMM + bias + relu: a cuBLASLt epilogue plan per shape (the tile GEMM above 512 rows), else GEMM then bias-relu ----

__global__ void nh_bias_relu_kernel(
    precision_t* __restrict__ data, const precision_t* __restrict__ bias, int total, int dim) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx >= total) return;
    data[idx] = from_float(fmaxf(0.0f, to_float(data[idx]) + to_float(bias[idx % dim])));
}

struct NhEpiloguePlan {
    int M, N, K;
    cublasLtMatmulDesc_t desc;
    cublasLtMatrixLayout_t weights, input, output;
    cublasLtMatmulAlgo_t algo;
    bool available;
};
thread_local std::vector<NhEpiloguePlan> nh_epilogue_plans;
thread_local bool nh_fused_br_active = false;
thread_local int nh_thread_no_splitk = 0; /* set on inference (slot) threads: every fused plan they create forbids split-K, whatever its M */
static int nh_fused_br_mode = getenv("NH_FUSED_BR") ? atoi(getenv("NH_FUSED_BR")) : 0;

static bool nh_fused_br(Prec* input, Prec* weights, Prec* output, Prec bias, cudaStream_t stream) {
    if (!nh_fused_br_active) return false;
    int M = batch_size(input->shape) * input->shape[ndim(input->shape)-2];
    int K = input->shape[ndim(input->shape)-1];
    int N = weights->shape[ndim(weights->shape)-2];
    if (M > 512) { tiles::Op t = {0, 1, M, N, K, input->data, K, weights->data, K, NULL, N, output->data, N, 1.f, 0.f, bias.data, true, 0}; if (tiles::gemm(t, stream)) return true; }
    static std::mutex plan_mu; std::lock_guard<std::mutex> plan_lock(plan_mu);
    NhEpiloguePlan* p = NULL;
    for (NhEpiloguePlan& plan : nh_epilogue_plans)
        if (plan.M == M && plan.N == N && plan.K == K) { p = &plan; break; }
    if (!p && g_fwd_rows && g_fwd_rows_ref && M % g_fwd_rows == 0 && M / g_fwd_rows * g_fwd_rows_ref != M) {
        /* bucket forward: the full-size plan's algorithm (same kernel, same split-K) keeps every row bit-identical */
        int Mref = M / g_fwd_rows * g_fwd_rows_ref, saved = g_fwd_rows; g_fwd_rows = 0;
        NhEpiloguePlan* ref = NULL;
        for (NhEpiloguePlan& plan : nh_epilogue_plans) if (plan.M == Mref && plan.N == N && plan.K == K) { ref = &plan; break; }
        g_fwd_rows = saved;
        NhEpiloguePlan plan = {};
        plan.M=M; plan.N=N; plan.K=K;
        cublasOperation_t trans = CUBLAS_OP_T; cublasLtEpilogue_t epilogue = CUBLASLT_EPILOGUE_RELU_BIAS;
        assert(cublasLtMatmulDescCreate(&plan.desc, CUBLAS_COMPUTE, CUDA_R_32F) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_TRANSA, &trans, sizeof(trans)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_EPILOGUE, &epilogue, sizeof(epilogue)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_BIAS_DATA_TYPE, &CUBLAS_PRECISION, sizeof(CUBLAS_PRECISION)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_BIAS_POINTER, &bias.data, sizeof(bias.data)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&plan.weights,CUBLAS_PRECISION,K,N,K) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&plan.input,CUBLAS_PRECISION,K,M,K) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&plan.output,CUBLAS_PRECISION,N,M,N) == CUBLAS_STATUS_SUCCESS);
        assert(ref && "bucket fused plan: the full-size plan must exist (capture the full forward first)");
        plan.available = ref->available;
        if (plan.available) {
            cublasLtMatmulHeuristicResult_t chk; plan.algo = ref->algo;
            plan.available = cublasLtMatmulAlgoCheck(g_nh_epilogue_handle, plan.desc, plan.weights, plan.input, plan.output, plan.output, &plan.algo, &chk) == CUBLAS_STATUS_SUCCESS;
            assert(plan.available && "bucket fused plan: the full-size algorithm does not apply");
            if (N == 512 && K == 1698 && M <= 256) { /* the projection's small buckets on another tile of the pinned algorithm (same split-K and order: smem/stages_h512) */
                cublasLtMatmulAlgo_t algo = plan.algo; uint32_t t = 15, st = 12;
                cublasLtMatmulAlgoConfigSetAttribute(&algo, CUBLASLT_ALGO_CONFIG_TILE_ID, &t, sizeof(t));
                cublasLtMatmulAlgoConfigSetAttribute(&algo, CUBLASLT_ALGO_CONFIG_STAGES_ID, &st, sizeof(st));
                if (cublasLtMatmulAlgoCheck(g_nh_epilogue_handle, plan.desc, plan.weights, plan.input, plan.output, plan.output, &algo, &chk) == CUBLAS_STATUS_SUCCESS && chk.workspaceSize <= (4UL << 20)) {
                    plan.algo = algo; fprintf(stderr, "NH_FBR_EXACT M=%d tile=%u stages=%u\n", M, t, st);
                } else fprintf(stderr, "NH_FBR_EXACT M=%d rejected\n", M);
            }
        }
        fprintf(stderr,"NH_FUSED_PLAN M=%d N=%d K=%d available=%d pinned_from=%d\n",M,N,K,plan.available,Mref);
        nh_epilogue_plans.push_back(plan);
        p = &nh_epilogue_plans.back();
    }
    if (!p) {
        NhEpiloguePlan plan = {};
        plan.M=M; plan.N=N; plan.K=K;
        assert(g_nh_epilogue_handle);
        assert(cublasLtMatmulDescCreate(&plan.desc, CUBLAS_COMPUTE, CUDA_R_32F) == CUBLAS_STATUS_SUCCESS);
        cublasOperation_t trans = CUBLAS_OP_T;
        cublasLtEpilogue_t epilogue = CUBLASLT_EPILOGUE_RELU_BIAS;
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_TRANSA, &trans, sizeof(trans)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_EPILOGUE, &epilogue, sizeof(epilogue)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_BIAS_DATA_TYPE, &CUBLAS_PRECISION, sizeof(CUBLAS_PRECISION)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatmulDescSetAttribute(plan.desc, CUBLASLT_MATMUL_DESC_BIAS_POINTER, &bias.data, sizeof(bias.data)) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&plan.weights,CUBLAS_PRECISION,K,N,K) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&plan.input,CUBLAS_PRECISION,K,M,K) == CUBLAS_STATUS_SUCCESS);
        assert(cublasLtMatrixLayoutCreate(&plan.output,CUBLAS_PRECISION,N,M,N) == CUBLAS_STATUS_SUCCESS);
        cublasLtMatmulPreference_t pref;
        assert(cublasLtMatmulPreferenceCreate(&pref) == CUBLAS_STATUS_SUCCESS);
        size_t workspace = 4UL << 20;
        if (M <= 1024 || nh_thread_no_splitk) { /* inference plans never split K: the scheduler's batch size depends on timing, and a split-K
                                                  plan for one size sums in another order than the plan for the next, so same-seed runs diverge */
            workspace = 0; uint32_t red = CUBLASLT_REDUCTION_SCHEME_NONE;
            assert(cublasLtMatmulPreferenceSetAttribute(pref,CUBLASLT_MATMUL_PREF_REDUCTION_SCHEME_MASK,&red,sizeof(red)) == CUBLAS_STATUS_SUCCESS);
        }
        assert(cublasLtMatmulPreferenceSetAttribute(pref,CUBLASLT_MATMUL_PREF_MAX_WORKSPACE_BYTES,&workspace,sizeof(workspace)) == CUBLAS_STATUS_SUCCESS);
        cublasLtMatmulHeuristicResult_t result;
        int count=0;
        assert(cublasLtMatmulAlgoGetHeuristic(g_nh_epilogue_handle,plan.desc,plan.weights,plan.input,
            plan.output,plan.output,pref,1,&result,&count) == CUBLAS_STATUS_SUCCESS);
        plan.available = count > 0 && result.state == CUBLAS_STATUS_SUCCESS;
        if (plan.available) plan.algo=result.algo;
        static const char* inf_cfg = getenv("NH_FUSED_INF_LT"); /* id,tile,stages: inference-sized plans on a small-smem config, no split-K */
        if (inf_cfg && M <= 1024) {
            int id = 21, tile = CUBLASLT_MATMUL_TILE_32x32, stages = CUBLASLT_MATMUL_STAGES_64x1;
            sscanf(inf_cfg, "%d,%d,%d", &id, &tile, &stages);
            cublasLtMatmulAlgo_t algo;
            assert(cublasLtMatmulAlgoInit(g_nh_epilogue_handle, CUBLAS_COMPUTE, CUDA_R_32F, CUBLAS_PRECISION, CUBLAS_PRECISION, CUBLAS_PRECISION, CUBLAS_PRECISION, id, &algo) == CUBLAS_STATUS_SUCCESS);
            uint32_t t = tile, st = stages, red = 0; int32_t sk = 1;
            cublasLtMatmulAlgoConfigSetAttribute(&algo, CUBLASLT_ALGO_CONFIG_TILE_ID, &t, sizeof(t));
            cublasLtMatmulAlgoConfigSetAttribute(&algo, CUBLASLT_ALGO_CONFIG_STAGES_ID, &st, sizeof(st));
            cublasLtMatmulAlgoConfigSetAttribute(&algo, CUBLASLT_ALGO_CONFIG_SPLITK_NUM, &sk, sizeof(sk));
            cublasLtMatmulAlgoConfigSetAttribute(&algo, CUBLASLT_ALGO_CONFIG_REDUCTION_SCHEME, &red, sizeof(red));
            cublasLtMatmulHeuristicResult_t chk;
            if (cublasLtMatmulAlgoCheck(g_nh_epilogue_handle, plan.desc, plan.weights, plan.input, plan.output, plan.output, &algo, &chk) == CUBLAS_STATUS_SUCCESS && chk.workspaceSize == 0) {
                plan.algo = algo; plan.available = true;
                fprintf(stderr, "NH_FUSED_INF_LT M=%d N=%d K=%d id=%d tile=%d stages=%d\n", M, N, K, id, tile, stages);
            } else fprintf(stderr, "NH_FUSED_INF_LT M=%d N=%d K=%d config rejected, keeping heuristic\n", M, N, K);
        }
        cublasLtMatmulPreferenceDestroy(pref);
        fprintf(stderr,"NH_FUSED_PLAN M=%d N=%d K=%d available=%d\n",M,N,K,plan.available);
        nh_epilogue_plans.push_back(plan);
        p = &nh_epilogue_plans.back();
    }
    if (!p->available) return false;
    assert(cublasLtMatmulDescSetAttribute(p->desc,CUBLASLT_MATMUL_DESC_BIAS_POINTER,&bias.data,sizeof(bias.data)) == CUBLAS_STATUS_SUCCESS);
    void* workspace = NULL;
    for (int i=0;i<g_num_cublas_streams;i++)
        if (g_cublas_streams[i].stream==stream) { workspace=g_cublas_streams[i].workspace; break; }
    assert(workspace);
    float alpha=1.0f,beta=0.0f;
    assert(cublasLtMatmul(g_nh_epilogue_handle,p->desc,&alpha,weights->data,p->weights,
        input->data,p->input,&beta,output->data,p->output,output->data,p->output,
        &p->algo,workspace,4UL<<20,stream) == CUBLAS_STATUS_SUCCESS);
    return true;
}

// GEMM + bias + relu (16 launches per forward)
#define NH_MM_BR(A, W, O, BIAS) do { \
    if (!nh_fused_br((A), (W), (O), (BIAS), stream)) { \
        puf_mm((A), (W), (O), stream); \
        int64_t nn_ = numel((O)->shape); int dd_ = (int)(O)->shape[ndim((O)->shape) - 1]; \
        nh_bias_relu_kernel<<<grid_size(nn_), BLOCK_SIZE, 0, stream>>>((O)->data, (BIAS).data, (int)nn_, dd_); \
    } } while (0)

// ---- weights: 46 parameters, the checkpoint layout ----

struct NethackEncoderWeights {
    Prec embed_w, ekind_w, esub_w, loc_w, loc_b;
    Prec loc2_w, loc2_b; // (NH_LOC_HID, NH_LOC_H1), (NH_LOC_HID)
    Prec terr1_w, terr1_b, terr2_w, terr2_b; // terrain MLP 592->256->128
    Prec locc_w; // (NH_LOCC_CLASSES, NH_LOCC_DIM) local class table
    Prec inv1_w, inv1_b, inv1s_w, invt_w;
    Prec bl_w, bl_b, proj_w, proj_b;
    Prec msg_w; // trigram embedding table (NH_MSG_VOCAB, NH_MSG_HID)
    Prec spk_w; // spell slot-rep projection (NH_SPKEY, NH_SPIN)
    Prec spm1_w, spm1_b, spm2_w, spm2_b; // spell per-slot MLP 16->64->64
    Prec ide_role_w, ide_race_w, ide_gend_w, ide_algn_w; // identity tables
    Prec mv1_w, mv1_b, mv2_w, mv2_b;     // inventory MLP 16->64->64
    Prec mr_w, mr_b;                     // monster rep 48->16
    Prec mm1_w, mm1_b, mm2_w, mm2_b;     // monster MLP 16->64->64
    Prec ir_w, ir_b;                     // item rep 48->16
    Prec im1_w, im1_b, im2_w, im2_b;     // item MLP 16->64->64
    int obs_size, hidden;
};
static NethackEncoderWeights* nethack_encoder_create(int obs_size, int hidden) {
    nh_v5_luts_init();
    nh_haz_lut_init();
    if (obs_size != NH_OBS_SIZE) {
        fprintf(stderr, "nethack encoder: obs size %d != expected %d (env obs layout out of sync with nethack.cu?)\n", obs_size, NH_OBS_SIZE);
        exit(1);
    }
    NethackEncoderWeights* ew = (NethackEncoderWeights*)calloc(1, sizeof(NethackEncoderWeights));
    ew->obs_size = obs_size; ew->hidden = hidden;
    return ew;
}
static void* nethack_encoder_create_weights(void* self) {
    Encoder* e = (Encoder*)self;
    return nethack_encoder_create(e->in_dim, e->out_dim);
}
static void nethack_encoder_init_weights(void* w, uint64_t* seed, cudaStream_t stream) {
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w;
    puf_normal_init(&ew->embed_w, 1.0f, (*seed)++, stream);
    // zero factors: E_eff == E_res at init, function-identical to the
    // unfactorized baseline; sharing grows in only where gradients ask
    cudaMemsetAsync(ew->ekind_w.data, 0, numel(ew->ekind_w.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->esub_w.data, 0, numel(ew->esub_w.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->loc_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->loc_b.data, 0, numel(ew->loc_b.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->loc2_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->loc2_b.data, 0, numel(ew->loc2_b.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->terr1_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->terr1_b.data, 0, numel(ew->terr1_b.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->terr2_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->terr2_b.data, 0, numel(ew->terr2_b.shape) * sizeof(precision_t), stream);
    puf_normal_init(&ew->locc_w, 1.0f, (*seed)++, stream); // class table = embedding idiom
    puf_kaiming_init(&ew->inv1_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->inv1_b.data, 0, numel(ew->inv1_b.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->inv1s_w, 1.0f, (*seed)++, stream);
    // zero: discovered-type channel starts as an exact no-op (ekind_w idiom)
    cudaMemsetAsync(ew->invt_w.data, 0, numel(ew->invt_w.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->bl_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->bl_b.data, 0, numel(ew->bl_b.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->proj_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->proj_b.data, 0, numel(ew->proj_b.shape) * sizeof(precision_t), stream);
    puf_normal_init(&ew->msg_w, 1.0f, (*seed)++, stream); // trigram embedding
    puf_kaiming_init(&ew->spk_w, 1.0f, (*seed)++, stream); // spell slot-rep projection
    puf_kaiming_init(&ew->spm1_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->spm1_b.data, 0, numel(ew->spm1_b.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->spm2_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->spm2_b.data, 0, numel(ew->spm2_b.shape) * sizeof(precision_t), stream);
    // zero: the identity channel starts as an exact no-op (ekind_w idiom)
    cudaMemsetAsync(ew->ide_role_w.data, 0, numel(ew->ide_role_w.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->ide_race_w.data, 0, numel(ew->ide_race_w.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->ide_gend_w.data, 0, numel(ew->ide_gend_w.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->ide_algn_w.data, 0, numel(ew->ide_algn_w.shape) * sizeof(precision_t), stream);
    puf_kaiming_init(&ew->mv1_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->mv2_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->mr_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->mm1_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->mm2_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->ir_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->im1_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&ew->im2_w, 1.0f, (*seed)++, stream);
    cudaMemsetAsync(ew->mv1_b.data, 0, numel(ew->mv1_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->mv2_b.data, 0, numel(ew->mv2_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->mr_b.data, 0, numel(ew->mr_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->mm1_b.data, 0, numel(ew->mm1_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->mm2_b.data, 0, numel(ew->mm2_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->ir_b.data, 0, numel(ew->ir_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->im1_b.data, 0, numel(ew->im1_b.shape) * sizeof(precision_t), stream);
    cudaMemsetAsync(ew->im2_b.data, 0, numel(ew->im2_b.shape) * sizeof(precision_t), stream);
}

// Param and grad registration orders must match pairwise (muon walks both flat).
static void nethack_encoder_reg_params(void* w, Allocator* alloc) {
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w;
    ew->embed_w = {.shape = {NH_GLYPH_VOCAB, NH_EMBED_DIM}};
    ew->ekind_w = {.shape = {NH_NKIND, NH_EMBED_DIM}}; // 14x32=448, mult of 8
    ew->esub_w = {.shape = {NH_NSUB, NH_EMBED_DIM}}; // 944x32=30208, mult of 8
    ew->loc_w = {.shape = {NH_LOC_H1, NH_LOC_IN}};
    ew->loc_b = {.shape = {NH_LOC_H1}};
    ew->loc2_w = {.shape = {NH_LOC_HID, NH_LOC_H1}};
    ew->loc2_b = {.shape = {NH_LOC_HID}};
    ew->terr1_w = {.shape = {NH_TERR_H1, NH_TERRF}}; // 256x592=151552, mult of 8
    ew->terr1_b = {.shape = {NH_TERR_H1}};
    ew->terr2_w = {.shape = {NH_GLB_HID, NH_TERR_H1}}; // 128x256, mult of 8
    ew->terr2_b = {.shape = {NH_GLB_HID}};
    ew->locc_w = {.shape = {NH_LOCC_CLASSES, NH_LOCC_DIM}}; // 9x8=72, mult of 8
    ew->inv1_w = {.shape = {NH_INV_HID, NH_EMBED_DIM}};
    ew->inv1_b = {.shape = {NH_INV_HID}};
    ew->inv1s_w = {.shape = {NH_INV_HID, NH_SFEAT}};
    ew->invt_w = {.shape = {NH_INV_HID, NH_EMBED_DIM}}; // 16x32=512, mult of 8
    // 64x16=1024, mult of 8;
    ew->bl_w = {.shape = {NH_BL_HID, NH_BL_FEAT}};
    ew->bl_b = {.shape = {NH_BL_HID}};
    ew->proj_w = {.shape = {ew->hidden, NH_CONCAT}};
    ew->proj_b = {.shape = {ew->hidden}};
    ew->msg_w = {.shape = {NH_MSG_VOCAB, NH_MSG_HID}}; // 4096x32=131072, mult of 8
    ew->spk_w = {.shape = {NH_SPKEY, NH_SPIN}}; // 16x36=576, mult of 8
    ew->spm1_w = {.shape = {NH_SPM, NH_SPKEY}}; // 64x16, mult of 8
    ew->spm1_b = {.shape = {NH_SPM}};
    ew->spm2_w = {.shape = {NH_SPM, NH_SPM}};
    ew->spm2_b = {.shape = {NH_SPM}};
    ew->ide_role_w = {.shape = {13, NH_IDE_ROLE}}; // 208, mult of 8
    ew->ide_race_w = {.shape = {5, NH_IDE_RACE}}; // 40
    ew->ide_gend_w = {.shape = {2, NH_IDE_GEND}}; // 16
    ew->ide_algn_w = {.shape = {3, NH_IDE_ALGN}}; // 24
    // 3072, mult of 8;
    // 384;
    alloc_register(alloc,&ew->embed_w);
    alloc_register(alloc,&ew->ekind_w); alloc_register(alloc,&ew->esub_w);
    alloc_register(alloc,&ew->loc_w);   alloc_register(alloc,&ew->loc_b);
    alloc_register(alloc,&ew->loc2_w);  alloc_register(alloc,&ew->loc2_b);
    alloc_register(alloc,&ew->terr1_w); alloc_register(alloc,&ew->terr1_b);
    alloc_register(alloc,&ew->terr2_w); alloc_register(alloc,&ew->terr2_b);
    alloc_register(alloc,&ew->locc_w);
    alloc_register(alloc,&ew->inv1_w);  alloc_register(alloc,&ew->inv1_b);
    alloc_register(alloc,&ew->inv1s_w); alloc_register(alloc,&ew->invt_w);
    alloc_register(alloc,&ew->bl_w);    alloc_register(alloc,&ew->bl_b);
    alloc_register(alloc,&ew->proj_w);  alloc_register(alloc,&ew->proj_b);
    alloc_register(alloc,&ew->msg_w);
    alloc_register(alloc,&ew->spk_w);
    alloc_register(alloc,&ew->spm1_w);  alloc_register(alloc,&ew->spm1_b);
    alloc_register(alloc,&ew->spm2_w);  alloc_register(alloc,&ew->spm2_b);
    alloc_register(alloc,&ew->ide_role_w); alloc_register(alloc,&ew->ide_race_w);
    alloc_register(alloc,&ew->ide_gend_w); alloc_register(alloc,&ew->ide_algn_w);
    ew->mv1_w = {.shape = {NH_MV, NH_INV_HID}}; ew->mv1_b = {.shape = {NH_MV}};
    ew->mv2_w = {.shape = {NH_MV, NH_MV}};      ew->mv2_b = {.shape = {NH_MV}};
    ew->mr_w = {.shape = {NH_INV_HID, NH_LAB_IN}}; ew->mr_b = {.shape = {NH_INV_HID}};
    ew->mm1_w = {.shape = {NH_MV, NH_INV_HID}}; ew->mm1_b = {.shape = {NH_MV}};
    ew->mm2_w = {.shape = {NH_MV, NH_MV}};      ew->mm2_b = {.shape = {NH_MV}};
    ew->ir_w = {.shape = {NH_INV_HID, NH_LAB_IN}}; ew->ir_b = {.shape = {NH_INV_HID}};
    ew->im1_w = {.shape = {NH_MV, NH_INV_HID}}; ew->im1_b = {.shape = {NH_MV}};
    ew->im2_w = {.shape = {NH_MV, NH_MV}};      ew->im2_b = {.shape = {NH_MV}};
    alloc_register(alloc,&ew->mv1_w); alloc_register(alloc,&ew->mv1_b);
    alloc_register(alloc,&ew->mv2_w); alloc_register(alloc,&ew->mv2_b);
    alloc_register(alloc,&ew->mr_w);  alloc_register(alloc,&ew->mr_b);
    alloc_register(alloc,&ew->mm1_w); alloc_register(alloc,&ew->mm1_b);
    alloc_register(alloc,&ew->mm2_w); alloc_register(alloc,&ew->mm2_b);
    alloc_register(alloc,&ew->ir_w);  alloc_register(alloc,&ew->ir_b);
    alloc_register(alloc,&ew->im1_w); alloc_register(alloc,&ew->im1_b);
    alloc_register(alloc,&ew->im2_w); alloc_register(alloc,&ew->im2_b);
}

// ---- the encoder ----

namespace nhe {
constexpr int RUN = 16;                    // longest run
constexpr int CHUNKS = 512;                // row chunks of the bias-grad column sums
constexpr int NMON = 384, NITEM = 1024;    // token table rows (items: objects 1..453, bodies 454..834, appearances 835..1023)
constexpr int T_INV = 0, T_TRUE = NH_GLYPH_VOCAB, T_MON = 2 * NH_GLYPH_VOCAB, T_ITEM = T_MON + NMON, T_ROWS = T_ITEM + NITEM;
constexpr int SPELL_OFF = NH_BL_OFF + 4 * (NH_BL_RAW + NH_EXTRA_SHOP + 3); // 8 x (id, level, fail, retention) int32
constexpr int LOC = 0, GLB = LOC + NH_LOC_HID, BLO = GLB + NH_GLB_HID, BLF = BLO + NH_BL_HID; // concat [0, 612)
constexpr int PASS = NH_MINV_OFF + 2 * NH_MV;      // inventory pass-through panel
}
static_assert(nhe::BLF == 448 && nhe::BLF + NH_BL_FEAT == NH_MSG_CONCAT_OFF && nhe::PASS == 1168, "concat layout");
static_assert(offsetof(NethackEncoderWeights, obs_size) == 46 * sizeof(Prec), "46 parameters");

// the decoder reads inv_out (its keys: the inventory slot reps) and spk_keys, the trunk reads out
struct NethackEncoderActivations {
    bool training;
    Prec concat, out, inv_out, spk_keys;
    const unsigned char* obs;       // the forward's input, read again by the backward
    Prec e_eff; Float T;            // weight-only tables
    Prec x_local, loc_h1, loc_out, terr_tf, terr_h, glb_out, bl_feats, bl_out;
    Int ide_idx;
    Float part[4];                  // training: per set weight-grad partials per block
    Int same, arg;                  // training, bytes per set and row: same entity bytes as the previous row (in a run); pooled first-max slots
    NethackEncoderWeights g;        // gradients, same layout as the weights
    Prec gc, g_loc, g_loc1, g_glb, g_terr1, g_bl, dx_local, msg_C, msg_G;
    Float colpart;                                 // bias-grad column sums per row chunk
    Long dT, dE, dW_tab, dlocc;
    Int cls;                        // training: crop classes, bytes (B x 81)
};
// encoder <-> pointer decoder: the decoder registers right after its encoder and keeps that encoder's activations;
// the training decoder's key grads flow back into the inventory and spell slot reps
static NethackEncoderActivations* nh_enc_last = NULL;
static Prec* nh_ptr_keygrad = NULL;   // (B, NH_INV_FLAT)
static Prec* nh_ptr_spkeygrad = NULL; // (B, 8 * NH_SPKEY)
static Int* nh_ptr_keyflag = NULL;    // bytes per row: bit 0 inventory key grads written, bit 1 spell key grads (else zero)

// ---- small helpers ----

__device__ __forceinline__ int nh_u16(const unsigned char* p) { return p[0] | (p[1] << 8); }
__device__ __forceinline__ int nh_i32(const unsigned char* p) {
    return (int)((unsigned)p[0] | ((unsigned)p[1] << 8) | ((unsigned)p[2] << 16) | ((unsigned)p[3] << 24));
}
__device__ __forceinline__ float nh_r(float v) { return to_float(from_float(v)); }
__device__ __forceinline__ float nh_fx(long v) { return __ll2float_rn(v) * (1.0f / 16777216.0f); }
__device__ __forceinline__ void nh_fx_add(long* p, float v) { if (v != 0.0f) atomicAdd((unsigned long long*)p, (unsigned long long)__float2ll_rn(v * 16777216.0f)); }
__device__ __forceinline__ int nh_tok_glyph(int row, bool mon) {
    return row <= 0 ? -1 : mon ? row - 1 : row < 454 ? NH_OBJ_LO + row - 1 : row < 835 ? NH_BODY_OFF + row - 454 : NH_APP_BASE + row - 835;
}
// block-wide sum, fixed order (blockDim 256)
__device__ __forceinline__ float nh_block_sum(float v) {
    __shared__ float s[256];
    s[threadIdx.x] = v;
    __syncthreads();
    for (int k = 128; k > 0; k >>= 1) { if (threadIdx.x < k) s[threadIdx.x] += s[threadIdx.x + k]; __syncthreads(); }
    float t = s[0];
    __syncthreads();
    return t;
}

// ---- weight tables ----

__global__ void nh_eff_kernel(precision_t* e, const precision_t* E, const precision_t* K, const precision_t* S) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= NH_GLYPH_VOCAB * NH_EMBED_DIM) return;
    int g = i / NH_EMBED_DIM, d = i % NH_EMBED_DIM;
    e[i] = from_float(to_float(E[i]) + to_float(K[nh_glyph_kind(g) * NH_EMBED_DIM + d]) + to_float(S[nh_glyph_sub(g) * NH_EMBED_DIM + d]));
}
// glyph of table row r and the weight matrix whose first 32 columns read the embedding
__device__ __forceinline__ int nh_table_glyph(int r, const NethackEncoderWeights& w, const precision_t** W, int* ld) {
    *ld = NH_EMBED_DIM;
    if (r < nhe::T_TRUE) { *W = w.inv1_w.data; return r; }
    if (r < nhe::T_MON) { *W = w.invt_w.data; return r - nhe::T_TRUE; }
    *ld = NH_LAB_IN;
    if (r < nhe::T_ITEM) { *W = w.mr_w.data; return nh_tok_glyph(r - nhe::T_MON, true); }
    *W = w.ir_w.data; return nh_tok_glyph(r - nhe::T_ITEM, false);
}
// T[r, k] = e_eff[glyph(r)] . W[k, :32]: the embedding part of the inventory, true-glyph, monster and item rep layers
__global__ void nh_table_kernel(float* T, const precision_t* e, NethackEncoderWeights w) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= nhe::T_ROWS * 16) return;
    int r = i / 16, k = i % 16, ld; const precision_t* W;
    int g = nh_table_glyph(r, w, &W, &ld);
    float acc = 0.0f;
    if (g >= 0) for (int d = 0; d < NH_EMBED_DIM; d++) acc += to_float(e[g * NH_EMBED_DIM + d]) * to_float(W[k * ld + d]);
    T[i] = acc;
}
// the rep of an empty inventory slot (no item, no true glyph, zero state bytes: BUC 0 and known set), as the decode computes it
__global__ void nh_empty_kernel(float* x, const float* T, NethackEncoderWeights w) {
    int k = threadIdx.x;
    float pre = T[(nhe::T_INV + NH_PAD_GLYPH) * 16 + k] + to_float(w.inv1_b.data[k]);
    pre += to_float(w.inv1s_w.data[k * NH_SFEAT]); pre += to_float(w.inv1s_w.data[k * NH_SFEAT + 4]);
    x[k] = nh_r(fmaxf(pre, 0.0f));
}
static void nh_tables(void* w, void* acts, cudaStream_t stream) {
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w; NethackEncoderActivations* a = (NethackEncoderActivations*)acts;
    nh_eff_kernel<<<grid_size(NH_GLYPH_VOCAB * NH_EMBED_DIM), BLOCK_SIZE, 0, stream>>>(a->e_eff.data, ew->embed_w.data, ew->ekind_w.data, ew->esub_w.data);
    nh_table_kernel<<<grid_size(nhe::T_ROWS * 16), BLOCK_SIZE, 0, stream>>>(a->T.data, a->e_eff.data, *ew);
    nh_empty_kernel<<<1, 16, 0, stream>>>(a->T.data + nhe::T_ROWS * 16, a->T.data, *ew);
}
// the scheduler refreshes a rollout buffer's tables once per weight version (nh_tables_external)
static bool nh_cache_tables_enabled = getenv("PUF_CACHE_TABLES") && atoi(getenv("PUF_CACHE_TABLES"));
thread_local bool nh_refresh_tables = true, nh_tables_external = false;
void nethack_encoder_refresh_tables(void* w, void* acts, cudaStream_t stream) { nh_tables(w, acts, stream); }

// ---- per-row features ----

__device__ __forceinline__ void nh_hero(const unsigned char* ob, int* hx, int* hy) {
    *hx = min(max(nh_i32(ob + NH_BL_OFF), 0), NH_MAPW - 1);
    *hy = min(max(nh_i32(ob + NH_BL_OFF + 4), 0), NH_MAPH - 1);
}
// class of crop cell p (9x9 around the hero): off-map 8, the hero cell 7, else the local class LUT
__device__ __forceinline__ int nh_crop_class(const unsigned char* ob, int hx, int hy, int p, const unsigned char* lut) {
    if (p == NH_CGRID / 2) return 7;
    int r = hy - NH_CHALF + p / NH_CROP, c = hx - NH_CHALF + p % NH_CROP;
    if (r < 0 || r >= NH_MAPH || c < 0 || c >= NH_MAPW) return lut[NH_PAD_GLYPH];
    return lut[min(nh_u16(ob + 2 * (r * NH_MAPW + c)), NH_GLYPH_VOCAB - 1)];
}
// blstats feature j, clamped to [-1, 1]
__device__ float nh_bl_feat(const unsigned char* bl, const unsigned char* ex, int j) {
    float f;
    if (j < NH_F_HUNGER) { // 25 scaled scalars: blstats without hunger (21) and condition (25)
        int i = j + (j >= 21) + (j >= 24), v = nh_i32(bl + 4 * i);
        f = NH_BL_ISLOG[i] ? log1pf(fmaxf((float)v, 0.0f)) * NH_BL_SCALE[i] : (float)v * NH_BL_SCALE[i];
    } else if (j < NH_F_COND) f = j - NH_F_HUNGER == max(0, min(nh_i32(bl + 4 * NH_BL_HUNGER), 6));
    else if (j < NH_F_PREV) f = (float)(((unsigned)nh_i32(bl + 4 * NH_BL_CONDITION) >> (j - NH_F_COND)) & 1u);
    else if (j < NH_F_INV) f = j - NH_F_PREV == nh_i32(ex + 4);
    else if (j < NH_F_FRAC) f = (float)nh_i32(ex + 4 * (2 + j - NH_F_INV)) * 0.125f;
    else if (j < NH_F_DNUM) { // hp and energy fractions
        int base = j == NH_F_FRAC ? NH_BL_HP : NH_BL_ENE, mx = nh_i32(bl + 4 * (base + 1));
        f = fminf(fmaxf((float)nh_i32(bl + 4 * base) / (float)(mx > 1 ? mx : 1), 0.0f), 1.0f);
    } else if (j < NH_F_ENGR) f = j - NH_F_DNUM == max(0, min(nh_i32(bl + 4 * NH_BL_DNUM), 7));
    else if (j < NH_F_SHOP) f = nh_i32(ex) >= (j == NH_F_ENGR ? 1 : 2);
    else if (j < NH_F_SPELL) { int v = nh_i32(ex + 4 * (NH_EXTRA_SHOP + j - NH_F_SHOP)); f = j == NH_F_SHOP ? (float)v : (float)v * 0.01f; }
    else if (j < NH_F_WEIGHT) f = (float)nh_i32(ex + 4 * (NH_EXTRA_SHOP + 2)) * 0.125f;
    else if (j < NH_F_ROLE) { // encumbrance softsign, capacity
        int v = nh_i32(ex + 4 * (NH_EXTRA_SHOP + 3 + 4 * NH_SPELL_SLOTS + j - NH_F_WEIGHT));
        float d = (float)v * 0.01f - 1.0f;
        f = j == NH_F_WEIGHT ? d / (1.0f + fabsf(d)) : (float)v * 0.001f;
    } else if (j < NH_F_INTRINS) f = 0.0f; // identity goes through the identity tables
    else f = (float)(((unsigned)nh_i32(ex + 4 * NH_EX_INTRINS) >> (j - NH_F_INTRINS)) & 1u);
    return fminf(fmaxf(f, -1.0f), 1.0f);
}
// trigram ids of the message, -1 from the first missing trigram on; returns the trigram count
__device__ int nh_msg_ids(const unsigned char* ob, int* ids) {
    __shared__ int n;
    const unsigned char* m = ob + NH_MSG_OFF;
    if (threadIdx.x == 0) n = NH_MSG_LEN;
    __syncthreads();
    for (int i = threadIdx.x; i < NH_MSG_LEN; i += blockDim.x) {
        bool ok = i < NH_MSG_LEN - 2 && m[i] && m[i + 1] && m[i + 2];
        ids[i] = ok ? nh_msg_hash(nh_msg_lc(m[i]), nh_msg_lc(m[i + 1]), nh_msg_lc(m[i + 2])) : -1;
        if (!ok) atomicMin(&n, i);
    }
    __syncthreads();
    int count = n;
    __syncthreads();
    return count;
}
// one block per row: crop classes, terrain counts, blstats, message bag, spell doorstep and identity
__global__ void __launch_bounds__(256) nh_rows_kernel(const unsigned char* obs, NethackEncoderWeights w,
        const unsigned char* locc_lut, const unsigned char* terrc_lut, const unsigned char* secband_lut,
        precision_t* x_local, precision_t* terr_tf, precision_t* bl_feats, precision_t* concat, int* ide_idx, unsigned char* cls) {
    __shared__ int cnt[8 * 4 * 17], ids[NH_MSG_LEN], ide[4];
    __shared__ unsigned int lmkey[12];
    int b = blockIdx.x, t = threadIdx.x, hx, hy;
    const unsigned char* ob = obs + (int64_t)b * NH_OBS_SIZE;
    const unsigned char* bl = ob + NH_BL_OFF, *ex = bl + 4 * NH_BL_RAW;
    precision_t* cat = concat + (int64_t)b * NH_CONCAT;
    nh_hero(ob, &hx, &hy);
    for (int i = t; i < NH_CGRID * NH_LOCC_DIM; i += blockDim.x)
        x_local[(int64_t)b * NH_LOC_IN + i] = w.locc_w.data[nh_crop_class(ob, hx, hy, i / NH_LOCC_DIM, locc_lut) * NH_LOCC_DIM + i % NH_LOCC_DIM];
    if (cls) for (int p = t; p < NH_CGRID; p += blockDim.x) cls[(int64_t)b * NH_CGRID + p] = nh_crop_class(ob, hx, hy, p, locc_lut);
    // terrain: per (sector, band, class) counts and the nearest cell of each landmark class
    for (int i = t; i < 8 * 4 * 17; i += blockDim.x) cnt[i] = 0;
    if (t < 12) lmkey[t] = 0xFFFFFFFFu;
    __syncthreads();
    for (int cell = t; cell < NH_MGRID; cell += blockDim.x) {
        int tc = cell == hy * NH_MAPW + hx ? 13 : terrc_lut[min(nh_u16(ob + 2 * cell), NH_GLYPH_VOCAB - 1)];
        if (tc == 255) continue;
        int dy = cell / NH_MAPW - hy, dx = cell % NH_MAPW - hx;
        if (tc < 12) atomicMin(&lmkey[tc], ((unsigned)max(abs(dx), abs(dy)) << 11) | (unsigned)cell);
        atomicAdd(&cnt[secband_lut[(dy + 20) * 157 + dx + 78] * 17 + tc], 1);
    }
    int n = nh_msg_ids(ob, ids); // syncs
    precision_t* tf = terr_tf + (int64_t)b * NH_TERRF;
    if (t < 12) {
        unsigned key = lmkey[t]; float f[4] = {0.0f, 0.0f, 0.0f, 0.0f};
        if (key != 0xFFFFFFFFu) {
            int cell = key & 2047, cheb = key >> 11;
            f[0] = 1.0f;
            f[1] = (float)(cell % NH_MAPW - hx) * (1.0f / 78.0f);
            f[2] = (float)(cell / NH_MAPW - hy) * (1.0f / 20.0f);
            f[3] = (float)min(cheb, 30) * (1.0f / 30.0f);
        }
        for (int j = 0; j < 4; j++) tf[4 * t + j] = from_float(f[j]);
    }
    float inv_log = 1.0f / logf(1660.0f);
    for (int i = t; i < 8 * 4 * 17; i += blockDim.x) tf[48 + i] = from_float(log1pf((float)cnt[i]) * inv_log);
    // message bag: sum of trigram rows / sqrt(count + 1), no relu
    for (int d = t; d < NH_MSG_HID; d += blockDim.x) {
        float acc = 0.0f;
        for (int i = 0; i < n; i++) acc += to_float(w.msg_w.data[(int64_t)ids[i] * NH_MSG_HID + d]);
        cat[NH_MSG_CONCAT_OFF + d] = from_float(acc * rsqrtf((float)n + 1.0f));
    }
    for (int j = t; j < NH_BL_FEAT; j += blockDim.x) {
        precision_t f = from_float(nh_bl_feat(bl, ex, j));
        bl_feats[(int64_t)b * NH_BL_FEAT + j] = f;
        cat[nhe::BLF + j] = f;
    }
    if (t == 0) { // spell doorstep [min fail, max level, count, min retention] and identity indices
        int mf = 100, ml = 0, ns = 0, mr = 20000;
        for (int s = 0; s < NH_SPELL_SLOTS; s++) {
            const unsigned char* q = ob + nhe::SPELL_OFF + 16 * s;
            if (nh_i32(q) <= 0) continue;
            ns++; ml = max(ml, nh_i32(q + 4)); mf = min(mf, nh_i32(q + 8)); mr = min(mr, nh_i32(q + 12));
        }
        float v[4] = {(float)mf * 0.01f, (float)ml * (1.0f / 7.0f), (float)min(ns, 8) * 0.125f, (float)mr * 0.00005f};
        for (int j = 0; j < 4; j++) cat[NH_SPELL_CONCAT_OFF + 2 * NH_SPM + j] = from_float(fminf(fmaxf(v[j], 0.0f), 1.0f));
        ide[0] = ide[1] = ide[2] = 0;
        for (int i = 0; i < 13; i++) if (nh_i32(ex + 4 * (NH_EX_ROLEOH + i))) ide[0] = i;
        for (int i = 0; i < 5; i++) if (nh_i32(ex + 4 * (NH_EX_ROLEOH + 13 + i))) ide[1] = i;
        for (int i = 0; i < 2; i++) if (nh_i32(ex + 4 * (NH_EX_ROLEOH + 18 + i))) ide[2] = i;
        ide[3] = min(max(1 - nh_i32(bl + 4 * 26), 0), 2);
        for (int j = 0; j < 4; j++) ide_idx[b * 4 + j] = ide[j];
    }
    __syncthreads();
    if (t < NH_IDE_DIM) {
        const precision_t* tab[4] = {w.ide_role_w.data, w.ide_race_w.data, w.ide_gend_w.data, w.ide_algn_w.data};
        const int width[4] = {NH_IDE_ROLE, NH_IDE_RACE, NH_IDE_GEND, NH_IDE_ALGN};
        int k = 0, d = t;
        while (d >= width[k]) d -= width[k++];
        cat[NH_IDE_CONCAT_OFF + t] = tab[k][ide[k] * width[k] + d];
    }
}
__global__ void nh_concat_kernel(precision_t* concat, const precision_t* loc, const precision_t* glb, const precision_t* blo, int B) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= B * nhe::BLF) return;
    int b = i / nhe::BLF, c = i % nhe::BLF;
    concat[(int64_t)b * NH_CONCAT + c] = c < nhe::GLB ? loc[(int64_t)b * NH_LOC_HID + c]
        : c < nhe::BLO ? glb[(int64_t)b * NH_GLB_HID + c - nhe::GLB] : blo[(int64_t)b * NH_BL_HID + c - nhe::BLO];
}

// ---- entity sets ----
// A set's slots form 16-slot tiles: the inventory's 55 slots 4 tiles, the 16 monster or item tokens 1, the 8 spells 1
// (rows 0-7). One warp per owner row (a run's first row in training, every row in rollout) holds a tile's slot reps and
// its 16 -> 64 -> 64 MLP in mma.sync fragments and pools v over the valid slots; the forward writes every row of the
// run. The backward recomputes each tile from the observation and runs the MLP and rep backward per tile with the
// run's summed grads. MLP weight grads accumulate in rounds: each warp of a block stages a tile, then warp w adds the
// staged tiles to rows 16 w .. 16 w + 15 of dW1, dW2 and the biases.

namespace nhe { constexpr int NW = 4, GB = 256, FB = 1024; } // warps per block, most backward blocks per set, forward blocks per set
__host__ __device__ __forceinline__ int nh_gb(int B) { return nhe::GB; } // backward blocks per set
__host__ __device__ constexpr float nh_eps(int s) { return s == 0 ? 0.2f : 0.25f; } // sum-pool scale
__host__ __device__ constexpr int nh_pool_off(int s) { return s == 0 ? NH_MINV_OFF : s == 1 ? NH_MLM_OFF : s == 2 ? NH_MLI_OFF : NH_SPELL_CONCAT_OFF; }
__host__ __device__ constexpr int nh_nr(int s) { return s == 0 ? NH_SFEAT : s < 3 ? 14 : NH_SPIN; }       // rep input features
__host__ __device__ constexpr int nh_np(int s) { return 5248 + 16 * nh_nr(s) + (s < 3 ? 16 : 0); }        // partial floats
__host__ __device__ constexpr int nh_ent_off(int s) { return s == 0 ? NH_INV_OFF : s == 1 ? NH_TOKM_OFF : s == 2 ? NH_TOKI_OFF : nhe::SPELL_OFF; }
__host__ __device__ constexpr int nh_ent_len(int s) { return s == 0 ? NH_INVTRUE_OFF + 2 * NH_INV - NH_INV_OFF : 128; }
static_assert(NH_INVST_OFF == NH_INV_OFF + 2 * NH_INV && NH_INVTRUE_OFF == NH_INVST_OFF + NH_ST_RAW * NH_INV, "inventory bytes are contiguous");
static_assert(NH_MINV_OFF % 2 == 0 && NH_MLM_OFF % 2 == 0 && NH_MLI_OFF % 2 == 0 && NH_SPELL_CONCAT_OFF % 2 == 0 && NH_CONCAT % 2 == 0, "pair stores");
static_assert(sizeof(precision_t) == 2, "bf16 tiles");


// ---- warp tiles: mma.sync m16n8k16 (bf16 in, fp32 accumulate). A 16 x 16 operand is 4 packed pairs per lane: rows
// r = lane / 4 and r + 8, columns c = 2 (lane % 4) + {0, 1} and c + 8 + {0, 1}; a 16 x 8 accumulator is 4 floats per
// lane: (r, c), (r, c + 1), (r + 8, c), (r + 8, c + 1) ----
__device__ __forceinline__ unsigned nh_pk(float a, float b) { __nv_bfloat162 p = __floats2bfloat162_rn(a, b); return *(unsigned*)&p; }
__device__ __forceinline__ float nh_lo(unsigned u) { return __uint_as_float(u << 16); }
__device__ __forceinline__ float nh_hi(unsigned u) { return __uint_as_float(u & 0xFFFF0000u); }
__device__ __forceinline__ void nh_mma(float d[4], const unsigned a[4], unsigned b0, unsigned b1) {
    asm volatile("mma.sync.aligned.m16n8k16.row.col.f32.bf16.bf16.f32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};\n"
        : "+f"(d[0]), "+f"(d[1]), "+f"(d[2]), "+f"(d[3]) : "r"(a[0]), "r"(a[1]), "r"(a[2]), "r"(a[3]), "r"(b0), "r"(b1));
}
__device__ __forceinline__ unsigned nh_trans(unsigned v) { unsigned d; asm("movmatrix.sync.aligned.m8n8.trans.b16 %0, %1;" : "=r"(d) : "r"(v)); return d; }
// store an A operand's 16 x 16 tile (rows i, columns j) transposed into M[j0 + j][i] (row-major, ld 16)
__device__ __forceinline__ void nh_st_t(precision_t* M, int j0, const unsigned A[4]) {
    int l = threadIdx.x % 32;
    #pragma unroll
    for (int q = 0; q < 4; q++) *(unsigned*)&M[(j0 + 8 * (q >> 1) + l / 4) * 16 + 8 * (q & 1) + 2 * (l % 4)] = nh_trans(A[q]);
}
// the pair M[i][j], M[i][j + 1] of a row-major bf16 matrix
__device__ __forceinline__ unsigned nh_ld2(const precision_t* M, int ld, int i, int j) { return *(const unsigned*)(M + i * ld + j); }
// the A operand of rows i0 .. i0 + 15, columns j0 .. j0 + 15 of a row-major matrix
__device__ __forceinline__ void nh_lda(unsigned A[4], const precision_t* M, int ld, int i0, int j0) {
    int r = threadIdx.x % 32 / 4, c = 2 * (threadIdx.x % 4);
    A[0] = nh_ld2(M, ld, i0 + r, j0 + c); A[1] = nh_ld2(M, ld, i0 + r + 8, j0 + c);
    A[2] = nh_ld2(M, ld, i0 + r, j0 + c + 8); A[3] = nh_ld2(M, ld, i0 + r + 8, j0 + c + 8);
}
// accumulator tiles 2 kt, 2 kt + 1 as the A operand of the next product
template<int KT> __device__ __forceinline__ void nh_to_a(unsigned A[KT][4], const float C[2 * KT][4]) {
    #pragma unroll
    for (int kt = 0; kt < KT; kt++) {
        A[kt][0] = nh_pk(C[2 * kt][0], C[2 * kt][1]); A[kt][1] = nh_pk(C[2 * kt][2], C[2 * kt][3]);
        A[kt][2] = nh_pk(C[2 * kt + 1][0], C[2 * kt + 1][1]); A[kt][3] = nh_pk(C[2 * kt + 1][2], C[2 * kt + 1][3]);
    }
}
// A operand from per-row values: xa row r, xb row r + 8, each at columns c, c + 1, c + 8, c + 9
__device__ __forceinline__ void nh_rows_a(unsigned A[4], const float xa[4], const float xb[4]) {
    A[0] = nh_pk(xa[0], xa[1]); A[1] = nh_pk(xb[0], xb[1]); A[2] = nh_pk(xa[2], xa[3]); A[3] = nh_pk(xb[2], xb[3]);
}
// element q (columns c, c + 1, c + 8, c + 9) of row r (h = 0) or r + 8 (h = 1) of an A operand
__device__ __forceinline__ float nh_a_at(const unsigned A[4], int h, int q) {
    unsigned u = A[h + 2 * (q >> 1)];
    return q & 1 ? nh_hi(u) : nh_lo(u);
}

struct NhMlp { const precision_t *w1, *b1, *w2, *b2; };
__device__ __forceinline__ NhMlp nh_mlp_w(const NethackEncoderWeights& w, int s) {
    return s == 0 ? NhMlp{w.mv1_w.data, w.mv1_b.data, w.mv2_w.data, w.mv2_b.data} : s == 1 ? NhMlp{w.mm1_w.data, w.mm1_b.data, w.mm2_w.data, w.mm2_b.data}
         : s == 2 ? NhMlp{w.im1_w.data, w.im1_b.data, w.im2_w.data, w.im2_b.data} : NhMlp{w.spm1_w.data, w.spm1_b.data, w.spm2_w.data, w.spm2_b.data};
}
// a set's MLP in shared memory, rows padded so the fragment loads are free of bank conflicts
namespace nhe { constexpr int L1 = 24, L2 = 72; } // row strides of W1 (64 x 16) and W2 (64 x 64)
struct NhW { __align__(16) precision_t w1[64 * nhe::L1], w2[64 * nhe::L2], b1[64], b2[64]; };
__device__ void nh_load_w(NhW& W, const NethackEncoderWeights& w, int s) { // the whole block
    NhMlp m = nh_mlp_w(w, s);
    for (int i = threadIdx.x; i < 64 * 16 / 8; i += blockDim.x) *(uint4*)&W.w1[i / 2 * nhe::L1 + i % 2 * 8] = ((const uint4*)m.w1)[i];
    for (int i = threadIdx.x; i < 64 * 64 / 8; i += blockDim.x) *(uint4*)&W.w2[i / 8 * nhe::L2 + i % 8 * 8] = ((const uint4*)m.w2)[i];
    for (int i = threadIdx.x; i < 64; i += blockDim.x) { W.b1[i] = m.b1[i]; W.b2[i] = m.b2[i]; }
    __syncthreads();
}
// a set's MLP read in place (row strides 16, 64) or from shared memory (L1, L2)
struct NhWv { const precision_t *w1, *w2, *b1, *b2; int l1, l2; };
__device__ __forceinline__ NhWv nh_wv(const NhW& W) { return {W.w1, W.w2, W.b1, W.b2, nhe::L1, nhe::L2}; }
__device__ __forceinline__ NhWv nh_wv(const NethackEncoderWeights& w, int s) { NhMlp m = nh_mlp_w(w, s); return {m.w1, m.w2, m.b1, m.b2, 16, 64}; }
// the B operand of C = A M for row-major M in shared memory (row stride ld): rows k0 .. k0 + 15, columns n0 .. n0 + 7
__device__ __forceinline__ void nh_ldb_t(unsigned& b0, unsigned& b1, const precision_t* M, int ld, int k0, int n0) {
    unsigned addr = (unsigned)__cvta_generic_to_shared(M + (k0 + threadIdx.x % 16) * ld + n0);
    asm volatile("ldmatrix.sync.aligned.m8n8.x2.trans.shared.b16 {%0, %1}, [%2];" : "=r"(b0), "=r"(b1) : "r"(addr));
}
// h = relu(r(x W1^T) + b1) as the A operand (the rounding of today's training)
__device__ __forceinline__ void nh_fwd1(const NhWv& m, const unsigned x[4], unsigned h[4][4]) {
    int n = threadIdx.x % 32 / 4, c = 2 * (threadIdx.x % 4);
    #pragma unroll
    for (int kt = 0; kt < 4; kt++) {
        float t[2][4] = {};
        #pragma unroll
        for (int u = 0; u < 2; u++) {
            int row = 16 * kt + 8 * u + n;
            nh_mma(t[u], x, nh_ld2(m.w1, m.l1, row, c), nh_ld2(m.w1, m.l1, row, c + 8));
            for (int i = 0; i < 4; i++) t[u][i] = nh_r(fmaxf(nh_r(t[u][i]) + to_float(m.b1[16 * kt + 8 * u + c + i % 2]), 0.0f));
        }
        h[kt][0] = nh_pk(t[0][0], t[0][1]); h[kt][1] = nh_pk(t[0][2], t[0][3]); h[kt][2] = nh_pk(t[1][0], t[1][1]); h[kt][3] = nh_pk(t[1][2], t[1][3]);
    }
}
// tile nt of v = relu(r(h W2^T) + b2)
__device__ __forceinline__ void nh_fwd2(const NhWv& m, const unsigned h[4][4], int nt, float v[4]) {
    int n = threadIdx.x % 32 / 4, c = 2 * (threadIdx.x % 4);
    v[0] = v[1] = v[2] = v[3] = 0.0f;
    #pragma unroll
    for (int kt = 0; kt < 4; kt++) nh_mma(v, h[kt], nh_ld2(m.w2, m.l2, 8 * nt + n, 16 * kt + c), nh_ld2(m.w2, m.l2, 8 * nt + n, 16 * kt + c + 8));
    for (int i = 0; i < 4; i++) v[i] = nh_r(fmaxf(nh_r(v[i]) + to_float(m.b2[8 * nt + c + i % 2]), 0.0f));
}
// sum and max pool of v over valid slots; a lane holds columns 8 nt + c + u. Ties keep the lower slot (the first max).
struct NhPool { float sum[8][2], mx[8][2]; int arg[8][2]; };
__device__ __forceinline__ void nh_pool_init(NhPool& p) {
    for (int nt = 0; nt < 8; nt++) for (int u = 0; u < 2; u++) { p.sum[nt][u] = 0.0f; p.mx[nt][u] = -1.0f; p.arg[nt][u] = 1 << 30; }
}
// the tile's v (rows slot, slot + 8; valid va, vb) into the pool
__device__ __forceinline__ void nh_pool_tile(NhPool& p, const NhWv& m, const unsigned x[4], int slot, bool va, bool vb) {
    unsigned h[4][4];
    nh_fwd1(m, x, h);
    #pragma unroll
    for (int nt = 0; nt < 8; nt++) {
        float v[4];
        nh_fwd2(m, h, nt, v);
        for (int u = 0; u < 2; u++) {
            if (va) { p.sum[nt][u] += v[u]; if (v[u] > p.mx[nt][u]) { p.mx[nt][u] = v[u]; p.arg[nt][u] = slot; } }
            if (vb) { p.sum[nt][u] += v[2 + u]; if (v[2 + u] > p.mx[nt][u]) { p.mx[nt][u] = v[2 + u]; p.arg[nt][u] = slot + 8; } }
        }
    }
}
// combine the 8 lanes holding the same columns (a symmetric butterfly: every lane ends with the same values)
__device__ __forceinline__ void nh_pool_reduce(NhPool& p) {
    #pragma unroll
    for (int o = 4; o < 32; o <<= 1) for (int nt = 0; nt < 8; nt++) for (int u = 0; u < 2; u++) {
        p.sum[nt][u] += __shfl_xor_sync(0xffffffffu, p.sum[nt][u], o);
        float m = __shfl_xor_sync(0xffffffffu, p.mx[nt][u], o); int g = __shfl_xor_sync(0xffffffffu, p.arg[nt][u], o);
        if (m > p.mx[nt][u] || (m == p.mx[nt][u] && g < p.arg[nt][u])) { p.mx[nt][u] = m; p.arg[nt][u] = g; }
    }
}
// lane l's pooled pair: columns 2 l, 2 l + 1 (tile nt = l / 4 of its own columns); max -1 when no slot is valid
__device__ __forceinline__ void nh_pool_pair(const NhPool& p, float* sum, float* mx, int* arg) {
    int l = threadIdx.x % 32;
    #pragma unroll
    for (int nt = 0; nt < 8; nt++) if (nt == l / 4) for (int u = 0; u < 2; u++) { sum[u] = p.sum[nt][u]; mx[u] = p.mx[nt][u]; arg[u] = p.arg[nt][u]; }
}

// ---- slot decode ----

// inventory slot s: state features (bf16-rounded), glyph and true glyph
__device__ void nh_inv_slot(const unsigned char* ob, int s, float f[NH_SFEAT], int* g, int* gt) {
    int raw = nh_u16(ob + NH_INV_OFF + 2 * s), st[NH_ST_RAW];
    *g = min(raw, NH_GLYPH_VOCAB - 1); *gt = min(nh_u16(ob + NH_INVTRUE_OFF + 2 * s), NH_GLYPH_VOCAB - 1);
    for (int j = 0; j < NH_ST_RAW; j++) st[j] = (signed char)ob[NH_INVST_OFF + NH_ST_RAW * s + j];
    for (int k = 0; k < 4; k++) f[k] = st[0] == k;                // BUC
    bool known = st[1] != -128;
    f[4] = known;
    f[5] = known ? fmaxf(fminf((float)st[1], 7.0f), -7.0f) * (1.0f / 7.0f) : 0.0f;
    f[6] = fminf(fmaxf((float)st[2], 0.0f), 30.0f) * (1.0f / 30.0f);
    f[7] = (float)st[3] * (1.0f / 3.0f);                          // erosion
    f[8] = (float)st[4] * (1.0f / 3.0f);
    for (int k = 0; k < 7; k++) f[9 + k] = (st[5] >> k) & 1;      // worn, wielded, swap, quivered, poisoned, greased, fixed
    f[16] = (float)st[6];                                          // type known
    int ot = nh_model_otyp(*g), cat = ot >= 0 ? nh_obj_armcat_dev[ot] : -1;
    for (int k = 0; k < 7; k++) f[17 + k] = cat == k;              // armor category
    for (int j = 0; j < NH_SFEAT; j++) f[j] = nh_r(f[j]);
}
// x[s][k] = relu(T_inv[g] + b + T_true[gt] + Ws sf) at columns c, c + 1, c + 8, c + 9
__device__ void nh_inv_x(const float* T, const NethackEncoderWeights& w, int g, int gt, const float f[NH_SFEAT], float x[4]) {
    int c = 2 * (threadIdx.x % 4);
    #pragma unroll
    for (int q = 0; q < 4; q++) {
        int k = c + (q & 1) + 8 * (q >> 1);
        float pre = T[(nhe::T_INV + g) * 16 + k] + to_float(w.inv1_b.data[k]);
        if (gt != NH_PAD_GLYPH) pre += T[(nhe::T_TRUE + gt) * 16 + k];
        for (int j = 0; j < NH_SFEAT; j++) pre += to_float(w.inv1s_w.data[k * NH_SFEAT + j]) * f[j];
        x[q] = nh_r(fmaxf(pre, 0.0f));
    }
}
// per-slot bits of the inventory: valid, worn, wielded, quivered, and worn amulets, rings, eyewear
struct NhInvMeta { unsigned long long valid, worn, wield, quiver, cat[3]; };
__device__ NhInvMeta nh_inv_meta(const unsigned char* ob) {
    NhInvMeta m;
    unsigned long long* out[7] = {&m.valid, &m.worn, &m.wield, &m.quiver, &m.cat[0], &m.cat[1], &m.cat[2]};
    bool bit[2][7] = {};
    for (int h = 0; h < 2; h++) {
        int s = threadIdx.x % 32 + 32 * h;
        if (s >= NH_INV) continue;
        int raw = min(nh_u16(ob + NH_INV_OFF + 2 * s), NH_GLYPH_VOCAB - 1), fl = ob[NH_INVST_OFF + NH_ST_RAW * s + 5], ot = nh_model_otyp(raw);
        bool v = raw != NH_PAD_GLYPH, worn = v && (fl & 1);
        bit[h][0] = v; bit[h][1] = worn; bit[h][2] = v && (fl & 2); bit[h][3] = v && (fl & 8);
        bit[h][4] = worn && ot >= 178 && ot <= 188; bit[h][5] = worn && ot >= 150 && ot <= 177; bit[h][6] = worn && ot >= 207 && ot <= 209;
    }
    for (int i = 0; i < 7; i++) *out[i] = __ballot_sync(0xffffffffu, bit[0][i]) | ((unsigned long long)__ballot_sync(0xffffffffu, bit[1][i]) << 32);
    return m;
}
// accessory panel block of slot s: 0 amulet, 1-2 worn rings in slot order, 3 eyewear, -1 none
__device__ __forceinline__ int nh_inv_acc(const NhInvMeta& m, int s) {
    unsigned long long below = (1ull << s) - 1;
    if (m.cat[0] >> s & 1) return __popcll(m.cat[0] & below) < 1 ? 0 : -1;
    if (m.cat[1] >> s & 1) { int n = __popcll(m.cat[1] & below); return n < 2 ? 1 + n : -1; }
    if (m.cat[2] >> s & 1) return __popcll(m.cat[2] & below) < 1 ? 3 : -1;
    return -1;
}
// the slot shown in accessory block a, -1 none
__device__ __forceinline__ int nh_inv_accslot(const NhInvMeta& m, int a) {
    unsigned long long q = a == 0 ? m.cat[0] : a == 3 ? m.cat[2] : a == 1 ? m.cat[1] : m.cat[1] & (m.cat[1] - 1);
    return q ? __ffsll(q) - 1 : -1;
}
// panel value dd in [0, 256): wield [x16 | sf24], quiver [x16 | sf24], worn mean x16, 4 accessory blocks [x16 | sf24]
// (X: slot reps, sf: slot state features)
__device__ float nh_inv_panel(const float* sf, const precision_t* X, const NhInvMeta& m, int dd) {
    if (dd >= 96) {
        int a = (dd - 96) / 40, e = (dd - 96) % 40, s = nh_inv_accslot(m, a);
        if (s < 0) return 0.0f;
        return e < 16 ? to_float(X[s * 16 + e]) : sf[s * NH_SFEAT + e - 16];
    }
    if (dd >= 80) {
        float sum = 0.0f;
        for (unsigned long long q = m.worn; q; q &= q - 1) sum += to_float(X[(__ffsll(q) - 1) * 16 + dd - 80]);
        return m.worn ? nh_r(sum / (float)__popcll(m.worn)) : 0.0f;
    }
    int e = dd % 40; float acc = 0.0f;
    for (unsigned long long q = dd < 40 ? m.wield : m.quiver; q; q &= q - 1) {
        int s = __ffsll(q) - 1;
        acc = nh_r(acc + (e < 16 ? to_float(X[s * 16 + e]) : sf[s * NH_SFEAT + e - 16]));
    }
    return acc;
}
// token k of set s (1 monsters, 2 items): features (bf16-rounded, 0 when empty) and table row; returns valid
__device__ bool nh_tok_slot(const unsigned char* ob, int s, int k, const unsigned char* haz, float f[14], int* trow) {
    const unsigned char* e = ob + (s == 1 ? NH_TOKM_OFF : NH_TOKI_OFF) + 8 * k;
    int row = nh_u16(e), dx = (signed char)e[2], dy = (signed char)e[3], cheb = max(abs(dx), abs(dy));
    for (int j = 0; j < 14; j++) f[j] = 0.0f;
    *trow = min(row, s == 1 ? nhe::NMON - 1 : nhe::NITEM - 1);
    if (row <= 0) return false;
    f[0] = fmaxf(fminf((float)dx * (1.0f / 40.0f), 1.0f), -1.0f);
    f[1] = fmaxf(fminf((float)dy * (1.0f / 11.0f), 1.0f), -1.0f);
    f[2] = fminf((float)cheb, 15.0f) * (1.0f / 15.0f);
    f[3] = (float)k * (1.0f / 15.0f);
    if (s == 1) {
        int hb = haz[(row - 1) % 381];
        f[4] = e[4] & 1; f[5] = (e[4] & 8) != 0; f[6] = (e[4] & 4) != 0; f[7] = cheb <= 1;
        f[8] = fminf((float)e[5] * 0.04f, 1.0f); f[9] = fminf((float)e[6] * (1.0f / 24.0f), 1.0f);
        for (int j = 0; j < 4; j++) f[10 + j] = (hb >> j) & 1;
    } else { f[4] = e[5] & 1; f[5] = (e[5] & 2) != 0; } // underfoot, corpse
    for (int j = 0; j < 14; j++) f[j] = nh_r(f[j]);
    return true;
}
// token rep relu(T[row] + W[:, 32:46] f + b) at columns c, c + 1, c + 8, c + 9
__device__ void nh_tok_x(const float* T, const NethackEncoderWeights& w, int s, int trow, const float f[14], float x[4]) {
    const precision_t* W = s == 1 ? w.mr_w.data : w.ir_w.data, *bias = s == 1 ? w.mr_b.data : w.ir_b.data;
    int c = 2 * (threadIdx.x % 4), base = s == 1 ? nhe::T_MON : nhe::T_ITEM;
    #pragma unroll
    for (int q = 0; q < 4; q++) {
        int j = c + (q & 1) + 8 * (q >> 1);
        float acc = T[(base + trow) * 16 + j];
        for (int k = 0; k < 14; k++) acc += f[k] * to_float(W[j * NH_LAB_IN + 32 + k]);
        x[q] = nh_r(fmaxf(acc + to_float(bias[j]), 0.0f));
    }
}
// spell slot k: book glyph (-1 when empty) and the key's 36 inputs [e_eff[g] | known, level, fail, retention]; returns valid
__device__ bool nh_spell_slot(const unsigned char* ob, int k, int* g, float sc[4]) {
    const unsigned char* q = ob + nhe::SPELL_OFF + 16 * k;
    int id = nh_u16(q), lev = nh_u16(q + 4), fail = nh_u16(q + 8), know = q[12] | (q[13] << 8) | (q[14] << 16);
    *g = id > 0 ? min(id + NH_GLYPH_OBJ_OFF, NH_GLYPH_VOCAB - 1) : -1;
    sc[0] = id > 0; sc[1] = fminf((float)lev * 0.142857f, 1.0f); sc[2] = fminf((float)fail * 0.01f, 1.0f); sc[3] = fminf((float)know * 0.00005f, 1.0f);
    return id > 0;
}
__device__ __forceinline__ float nh_spell_in(const precision_t* e_eff, int g, const float sc[4], int i) {
    return i < 32 ? (g >= 0 ? to_float(e_eff[g * NH_EMBED_DIM + i]) : 0.0f) : sc[i - 32];
}
// key relu(spk_w in), no bias, at columns c, c + 1, c + 8, c + 9
__device__ void nh_spell_x(const precision_t* e_eff, const precision_t* spk_w, int g, const float sc[4], float x[4]) {
    int c = 2 * (threadIdx.x % 4);
    #pragma unroll
    for (int q = 0; q < 4; q++) {
        int k = c + (q & 1) + 8 * (q >> 1); float acc = 0.0f;
        for (int i = 0; i < NH_SPIN; i++) acc += to_float(spk_w[k * NH_SPIN + i]) * nh_spell_in(e_eff, g, sc, i);
        x[q] = nh_r(fmaxf(acc, 0.0f));
    }
}

// the lane's two slots of tile t (rows r, r + 8): reps as the A operand, validity, table row or glyph; with fs, the
// slots' rep input features go to fs [16][nr] (0 for slots without features), shared by the 4 lanes of each slot
struct NhSlots { int g[2], gt[2]; bool v[2], uf[2]; };
// keys (inventory, spells; may be NULL): the row's slot reps from the forward, read instead of recomputed; ft (may be
// NULL): the features transposed, [40][16] bf16, and for spells a second [40][16] with the bf16 remainders
__device__ void nh_tile_x(const unsigned char* ob, int s, int t, const float* T, const precision_t* e_eff, const NethackEncoderWeights& w,
        const unsigned char* haz, const precision_t* keys, unsigned A[4], NhSlots& d, float* fs, precision_t* ft = NULL) {
    int lane = threadIdx.x % 32, r = lane / 4, c = 2 * (lane % 4), nr = nh_nr(s);
    float x[2][4];
    #pragma unroll
    for (int h = 0; h < 2; h++) {
        int k = 16 * t + r + 8 * h;
        float f[NH_SPIN];
        #pragma unroll
        for (int i = 0; i < NH_SPIN; i++) f[i] = 0.0f;
        for (int q = 0; q < 4; q++) x[h][q] = 0.0f;
        d.v[h] = d.uf[h] = false; d.g[h] = d.gt[h] = -1;
        bool feat = false;
        if (s == 0) {
            if (k < NH_INV) {
                nh_inv_slot(ob, k, f, &d.g[h], &d.gt[h]);
                const unsigned char* st = ob + NH_INVST_OFF + NH_ST_RAW * k;
                bool empty = d.g[h] == NH_PAD_GLYPH && d.gt[h] == NH_PAD_GLYPH && !(st[0] | st[1] | st[2] | st[3] | st[4] | st[5] | st[6] | st[7]);
                if (keys) for (int q = 0; q < 4; q++) x[h][q] = to_float(keys[k * 16 + c + (q & 1) + 8 * (q >> 1)]);
                else if (empty) for (int q = 0; q < 4; q++) x[h][q] = T[nhe::T_ROWS * 16 + c + (q & 1) + 8 * (q >> 1)];
                else nh_inv_x(T, w, d.g[h], d.gt[h], f, x[h]);
                d.v[h] = d.g[h] != NH_PAD_GLYPH; feat = true;
            }
        } else if (s < 3) {
            d.v[h] = feat = nh_tok_slot(ob, s, k, haz, f, &d.g[h]);
            d.uf[h] = d.v[h] && f[4] > 0.5f;
            nh_tok_x(T, w, s, d.g[h], f, x[h]);
        } else if (h == 0) {
            float sc[4];
            d.v[h] = feat = nh_spell_slot(ob, k, &d.g[h], sc);
            if (keys) for (int q = 0; q < 4; q++) x[h][q] = to_float(keys[k * 16 + c + (q & 1) + 8 * (q >> 1)]);
            else nh_spell_x(e_eff, w.spk_w.data, d.g[h], sc, x[h]);
            #pragma unroll
            for (int i = 0; i < NH_SPIN; i++) f[i] = nh_spell_in(e_eff, d.g[h], sc, i);
        }
        if (fs) {
            #pragma unroll
            for (int i = 0; i < NH_SPIN; i++) if (i % 4 == lane % 4 && i < nr) fs[(r + 8 * h) * nr + i] = feat ? f[i] : 0.0f;
        }
        if (ft) {
            #pragma unroll
            for (int i = 0; i < 40; i++) if (i % 4 == lane % 4) {
                float v = feat && i < nr && i < NH_SPIN ? f[i < NH_SPIN ? i : 0] : 0.0f;
                precision_t hi = from_float(v);
                ft[i * 16 + r + 8 * h] = hi;
                if (s == 3) ft[640 + i * 16 + r + 8 * h] = from_float(v - to_float(hi));
            }
        }
    }
    nh_rows_a(A, x[0], x[1]);
}

struct NhArgs {
    const unsigned char* obs; const float* T; const precision_t* e_eff; NethackEncoderWeights w; const unsigned char* haz;
    int B; bool training;
    precision_t *concat, *inv_keys, *spell_keys;                // forward outputs
    const precision_t *gc, *inv_kgrad, *spell_kgrad;           // backward inputs
    const unsigned char* keyflag;                              // which rows' key grads the decoder wrote
    long *dT, *dE; float* part[4];                              // backward outputs
    unsigned char *same, *arg;     // training, per set and row: the row continues a run; per set and owner row, pooled first-max slots
};

// the run length of row b in set s if it starts a run (any row in rollout), else 0
__device__ __forceinline__ int nh_runlen(const NhArgs& a, int s, int b) {
    if (b >= a.B) return 0;
    if (!a.same) return 1;
    const unsigned char* same = a.same + (int64_t)s * a.B;
    if (same[b]) return 0;
    int e = b + 1;
    while (e < a.B && e % nhe::RUN && same[e]) e++;
    return e - b;
}
struct NhInvFwd { __align__(16) precision_t X[64 * 16]; float sf[64 * NH_SFEAT]; }; // a warp's slot reps and state features
__device__ void nh_fwd_inv(const NhArgs& a, int b, int e, NhInvFwd& f, const NhWv& W) {
    int lane = threadIdx.x % 32, r = lane / 4, c = 2 * (lane % 4);
    const unsigned char* ob = a.obs + (int64_t)b * NH_OBS_SIZE;
    NhPool p; nh_pool_init(p);
    for (int t = 0; t < 4; t++) {
        NhSlots d; unsigned A[4];
        nh_tile_x(ob, 0, t, a.T, a.e_eff, a.w, a.haz, NULL, A, d, f.sf + 16 * t * NH_SFEAT);
        for (int hh = 0; hh < 2; hh++) {
            int k = 16 * t + r + 8 * hh;
            if (k < NH_INV) for (int q = 0; q < 4; q += 2) *(unsigned*)&f.X[k * 16 + c + 4 * q] = A[hh + q];
        }
        if (__any_sync(0xffffffffu, d.v[0] || d.v[1])) nh_pool_tile(p, W, A, 16 * t + r, d.v[0], d.v[1]);
    }
    __syncwarp();
    NhInvMeta mt = nh_inv_meta(ob);
    float pv[8];
    for (int i = 0; i < 8; i++) pv[i] = nh_inv_panel(f.sf, f.X, mt, 2 * lane + 64 * (i / 2) + i % 2);
    nh_pool_reduce(p);
    float ps[2], pm[2]; int pa[2];
    nh_pool_pair(p, ps, pm, pa);
    unsigned sp = nh_pk(ps[0] * nh_eps(0), ps[1] * nh_eps(0)), mp = nh_pk(fmaxf(pm[0], 0.0f), fmaxf(pm[1], 0.0f));
    for (int row = b; row < e; row++) {
        uint4* kd = (uint4*)(a.inv_keys + (int64_t)row * NH_INV * 16);
        for (int i = lane; i < NH_INV * 2; i += 32) kd[i] = ((const uint4*)f.X)[i];
        unsigned* cd = (unsigned*)(a.concat + (int64_t)row * NH_CONCAT);
        for (int i = 0; i < 4; i++) cd[nhe::PASS / 2 + lane + 32 * i] = nh_pk(pv[2 * i], pv[2 * i + 1]);
        cd[NH_MINV_OFF / 2 + lane] = sp; cd[NH_MINV_OFF / 2 + 32 + lane] = mp;
    }
    if (a.arg) ((unsigned short*)(a.arg + (int64_t)b * 64))[lane] = (unsigned short)(min(pa[0], 255) | min(pa[1], 255) << 8);
    __syncwarp();
}
// rollout: inventory owner b on the whole block, a tile per warp (the latency of one owner is the kernel's)
struct NhInvBlk { __align__(16) precision_t X[64 * 16]; float sf[64 * NH_SFEAT], sum[4][64], mx[4][64]; int arg[4][64]; };
__device__ void nh_fwd_inv_block(const NhArgs& a, int b, int e, NhInvBlk& f, const NhWv& W) {
    int t = threadIdx.x / 32, lane = threadIdx.x % 32, r = lane / 4, c = 2 * (lane % 4);
    const unsigned char* ob = a.obs + (int64_t)b * NH_OBS_SIZE;
    NhPool p; nh_pool_init(p);
    NhSlots d; unsigned A[4];
    nh_tile_x(ob, 0, t, a.T, a.e_eff, a.w, a.haz, NULL, A, d, f.sf + 16 * t * NH_SFEAT);
    for (int hh = 0; hh < 2; hh++) {
        int k = 16 * t + r + 8 * hh;
        if (k < NH_INV) for (int q = 0; q < 4; q += 2) *(unsigned*)&f.X[k * 16 + c + 4 * q] = A[hh + q];
    }
    if (__any_sync(0xffffffffu, d.v[0] || d.v[1])) nh_pool_tile(p, W, A, 16 * t + r, d.v[0], d.v[1]);
    nh_pool_reduce(p);
    float ps[2], pm[2]; int pa[2];
    nh_pool_pair(p, ps, pm, pa);
    for (int u = 0; u < 2; u++) { f.sum[t][2 * lane + u] = ps[u]; f.mx[t][2 * lane + u] = pm[u]; f.arg[t][2 * lane + u] = pa[u]; }
    __syncthreads();
    NhInvMeta mt = nh_inv_meta(ob);
    int tid = threadIdx.x;
    float pv[2] = {nh_inv_panel(f.sf, f.X, mt, 2 * tid), nh_inv_panel(f.sf, f.X, mt, 2 * tid + 1)};
    float sum = 0.0f, mx = -1.0f; int arg = 1 << 30;
    if (tid < 64) for (int k = 0; k < 4; k++) { sum += f.sum[k][tid]; if (f.mx[k][tid] > mx) { mx = f.mx[k][tid]; arg = f.arg[k][tid]; } }
    for (int row = b; row < e; row++) {
        uint4* kd = (uint4*)(a.inv_keys + (int64_t)row * NH_INV * 16);
        if (tid < NH_INV * 2) kd[tid] = ((const uint4*)f.X)[tid];
        ((unsigned*)(a.concat + (int64_t)row * NH_CONCAT + nhe::PASS))[tid] = nh_pk(pv[0], pv[1]);
    }
    if (tid < 64) for (int row = b; row < e; row++) {
        a.concat[(int64_t)row * NH_CONCAT + NH_MINV_OFF + tid] = from_float(sum * nh_eps(0));
        a.concat[(int64_t)row * NH_CONCAT + NH_MINV_OFF + 64 + tid] = from_float(fmaxf(mx, 0.0f));
    }
    __syncthreads();
}
// monster, item or spell owner b (run b .. e - 1) on one warp: pools, token-0 and underfoot reps, spell keys
__device__ void nh_fwd_owner(const NhArgs& a, int s, int b, int e, const NhWv& W) {
    int lane = threadIdx.x % 32, r = lane / 4, c = 2 * (lane % 4);
    const unsigned char* ob = a.obs + (int64_t)b * NH_OBS_SIZE;
    NhPool p; nh_pool_init(p);
    NhSlots d; unsigned A[4];
    nh_tile_x(ob, s, 0, a.T, a.e_eff, a.w, a.haz, NULL, A, d, NULL);
    if (__any_sync(0xffffffffu, d.v[0] || d.v[1])) nh_pool_tile(p, W, A, r, d.v[0], d.v[1]);
    if (s < 3) { // token-0 rep (lanes 0-3 hold slot 0) and, for items, the sum of underfoot reps
        float u[4];
        for (int q = 0; q < 4; q++) {
            u[q] = (d.uf[0] ? nh_a_at(A, 0, q) : 0.0f) + (d.uf[1] ? nh_a_at(A, 1, q) : 0.0f);
            for (int o = 4; o < 32; o <<= 1) u[q] += __shfl_xor_sync(0xffffffffu, u[q], o);
        }
        if (lane < 4) for (int row = b; row < e; row++) {
            unsigned* td = (unsigned*)(a.concat + (int64_t)row * NH_CONCAT + nh_pool_off(s) + 128);
            td[c / 2] = d.v[0] ? A[0] : 0u; td[c / 2 + 4] = d.v[0] ? A[2] : 0u;
            if (s == 2) { td[8 + c / 2] = nh_pk(u[0], u[1]); td[12 + c / 2] = nh_pk(u[2], u[3]); }
        }
    } else for (int row = b; row < e; row++) { // spell keys: slot r
        unsigned* kd = (unsigned*)(a.spell_keys + (int64_t)row * 128 + r * 16);
        kd[c / 2] = A[0]; kd[c / 2 + 4] = A[2];
    }
    nh_pool_reduce(p);
    float ps[2], pm[2]; int pa[2];
    nh_pool_pair(p, ps, pm, pa);
    unsigned sp = nh_pk(ps[0] * nh_eps(s), ps[1] * nh_eps(s)), mp = nh_pk(fmaxf(pm[0], 0.0f), fmaxf(pm[1], 0.0f));
    for (int row = b; row < e; row++) {
        unsigned* pd = (unsigned*)(a.concat + (int64_t)row * NH_CONCAT + nh_pool_off(s));
        pd[lane] = sp; pd[32 + lane] = mp;
    }
    if (a.arg) ((unsigned short*)(a.arg + ((int64_t)s * a.B + b) * 64))[lane] = (unsigned short)(min(pa[0], 255) | min(pa[1], 255) << 8);
}
// forward: block per item, grid-stride (inventory: one row, a tile per warp; other sets: 4 rows, a row per warp)
// the owners of chunk b0 (rows b0 .. b0 + n - 1) in set s, by the whole block: bit i set when row b0 + i starts a run
// (every row in rollout). Warp w compares rows b0 + w + 1, + 5, .. with the rows before them, all loads in flight
// together; the run flags go to a.same for the backward.
__device__ unsigned nh_chunk_owners(const NhArgs& a, int s, int b0, int n, unsigned* sh) {
    if (!a.same) return (1u << n) - 1;
    int warp = threadIdx.x / 32, lane = threadIdx.x % 32;
    unsigned diff = 0;
    for (int i = warp + 1; i < n; i += 4) {
        const unsigned short* x = (const unsigned short*)(a.obs + (int64_t)(b0 + i) * NH_OBS_SIZE + nh_ent_off(s));
        const unsigned short* y = (const unsigned short*)((const unsigned char*)x - NH_OBS_SIZE);
        bool d = false;
        for (int j = lane; j < nh_ent_len(s) / 2; j += 32) d |= x[j] != y[j];
        diff |= (unsigned)d << i;
    }
    diff = __reduce_or_sync(0xffffffffu, diff);
    __syncthreads();
    if (threadIdx.x == 0) *sh = 1;
    __syncthreads();
    if (lane == 0 && diff) atomicOr(sh, diff);
    __syncthreads();
    unsigned owners = *sh & ((1u << n) - 1);
    if (threadIdx.x < n) a.same[(int64_t)s * a.B + b0 + threadIdx.x] = !(owners >> threadIdx.x & 1);
    return owners;
}
// the end of the run that starts at bit i of a chunk's owners
__device__ __forceinline__ int nh_chunk_end(unsigned owners, int i, int n) {
    unsigned later = owners & ~((2u << i) - 1);
    return later ? __ffs(later) - 1 : n;
}
// forward: block (set blockIdx.x % 4) per chunk in turn (training: a RUN-row chunk; rollout, where every row is an
// owner: one inventory row, or 4 other rows): an inventory owner takes the 4 warps (a tile each), other owners go
// round-robin to the warps
template<bool ROLLOUT> __global__ void __launch_bounds__(128) nh_set_fwd_kernel(NhArgs a) {
    __shared__ union { NhInvFwd w[4]; NhInvBlk b; } f;
    __shared__ unsigned sh;
    int s = blockIdx.x % 4, warp = threadIdx.x / 32, cr = ROLLOUT ? 4 : nhe::RUN;
    NhWv W = nh_wv(a.w, s);
    if constexpr (ROLLOUT) if (s == 0) { for (int b = blockIdx.x / 4; b < a.B; b += gridDim.x / 4) nh_fwd_inv_block(a, b, b + 1, f.b, W); return; }
    if (!ROLLOUT && s == 0) { // a contiguous range of B / blocks rows: its owners round-robin over the warps
        int nb = gridDim.x / 4, rows = (a.B + nb - 1) / nb, lo = blockIdx.x / 4 * rows, hi = min(a.B, lo + rows), k = 0;
        for (int b0 = lo / nhe::RUN * nhe::RUN; b0 < hi; b0 += nhe::RUN) {
            int n = min(nhe::RUN, a.B - b0);
            unsigned owners = nh_chunk_owners(a, 0, b0, n, &sh);
            for (unsigned q = owners; q; q &= q - 1) {
                int i = __ffs(q) - 1;
                if (b0 + i < lo || b0 + i >= hi) continue;
                if (k++ % 4 == warp) nh_fwd_inv(a, b0 + i, b0 + nh_chunk_end(owners, i, n), f.w[warp], W);
            }
        }
        return;
    }
    for (int b0 = blockIdx.x / 4 * cr; b0 < a.B; b0 += gridDim.x / 4 * cr) {
        int n = min(cr, a.B - b0);
        unsigned owners = nh_chunk_owners(a, s, b0, n, &sh);
        for (unsigned q = owners, k = 0; q; q &= q - 1, k++) {
            if (k % 4 != warp) continue;
            int i = __ffs(q) - 1;
            nh_fwd_owner(a, s, b0 + i, b0 + nh_chunk_end(owners, i, n), W);
        }
    }
}

// ---- backward ----

struct NhStage { precision_t dv[64 * 16], h[64 * 16], dh[64 * 16], x[16 * 16]; }; // a tile's MLP terms, [column][slot]
struct NhScratch { float gx[16 * 16]; precision_t ft[2 * 40 * 16]; int g[16], gt[16]; }; // per-tile rep backward, in the stage
struct NhOwner { float G[160], gp[256]; unsigned char arg[64]; }; // run-summed pooled (+ token) and panel grads, first-max slots
static_assert(sizeof(NhScratch) <= sizeof(NhStage), "scratch lives in the stage");

// backward of tile t of the current owner (rows b .. e): MLP backward (valid tiles), rep grads, table scatters and rep
// weight grads; stages the tile's MLP terms and returns true when the tile has a valid slot
__device__ bool nh_tile_bwd(const NhArgs& a, int s, int t, int b, int e, const NhOwner& O, const NhInvMeta& mt,
        const float* gp, const NhW& W, NhStage& st, float racc[5][4], float rb[4]) {
    int lane = threadIdx.x % 32, r = lane / 4, c = 2 * (lane % 4);
    const unsigned char* ob = a.obs + (int64_t)b * NH_OBS_SIZE;
    NhSlots d;
    unsigned X[1][4];
    NhScratch& sc = *(NhScratch*)&st;
    const precision_t* keys = s == 0 ? a.inv_keys + (int64_t)b * NH_INV * 16 : s == 3 ? a.spell_keys + (int64_t)b * 128 : NULL;
    float kg[2][4] = {}; // run-summed key grads (inventory, spells)
    const precision_t* kgr = s == 0 ? a.inv_kgrad : s == 3 ? a.spell_kgrad : NULL;
    if (kgr) for (int row = b; row < e; row++) { // a row's loads all in flight together; rows the decoder flagged zero skipped
        if (a.keyflag && !(a.keyflag[row] & (s == 0 ? 1 : 2))) continue;
        #pragma unroll
        for (int hh = 0; hh < 2; hh++) {
            int k0 = 16 * t + r + 8 * hh, ld = s == 0 ? NH_INV * 16 : 128;
            if (k0 >= (s == 0 ? NH_INV : 8)) continue;
            #pragma unroll
            for (int q = 0; q < 4; q += 2) { unsigned u = nh_ld2(kgr, ld, row, k0 * 16 + c + 4 * q); kg[hh][q] += nh_lo(u); kg[hh][q + 1] += nh_hi(u); }
        }
    }
    if (s == 0) { // an inventory tile without items carries only key grads: nothing to do when they are zero
        bool live = false;
        for (int hh = 0; hh < 2; hh++) {
            int k0 = 16 * t + r + 8 * hh;
            live |= k0 < NH_INV && min(nh_u16(ob + NH_INV_OFF + 2 * k0), NH_GLYPH_VOCAB - 1) != NH_PAD_GLYPH;
            for (int q = 0; q < 4; q++) live |= kg[hh][q] != 0.0f;
        }
        if (!__any_sync(0xffffffffu, live)) return false;
    }
    nh_tile_x(ob, s, t, a.T, a.e_eff, a.w, a.haz, keys, X[0], d, NULL, sc.ft);
    bool any = __any_sync(0xffffffffu, d.v[0] || d.v[1]);
    float dx[2][4] = {}; unsigned dv[4][4], h[4][4], dh[4][4];
    if (any) {
        NhWv m = nh_wv(W);
        nh_fwd1(m, X[0], h);
        #pragma unroll
        for (int kt = 0; kt < 4; kt++) { // dv = relu'(v) (eps g_sum + [first max] g_max), tiles 2 kt, 2 kt + 1
            float v[2][4];
            #pragma unroll
            for (int u = 0; u < 2; u++) {
                nh_fwd2(m, h, 2 * kt + u, v[u]);
                int col = 16 * kt + 8 * u + c;
                float2 gs = *(const float2*)&O.G[col], gm = *(const float2*)&O.G[64 + col];
                unsigned ar = *(const unsigned short*)&O.arg[col];
                for (int i = 0; i < 4; i++) {
                    int hh = i / 2, slot = 16 * t + r + 8 * hh;
                    float g = 0.0f;
                    if (d.v[hh] && v[u][i] > 0.0f) g = nh_eps(s) * (i % 2 ? gs.y : gs.x) + ((ar >> 8 * (i % 2) & 255) == slot ? (i % 2 ? gm.y : gm.x) : 0.0f);
                    v[u][i] = nh_r(g);
                }
            }
            nh_to_a<1>(&dv[kt], v);
        }
        #pragma unroll
        for (int kt = 0; kt < 4; kt++) { // dh = relu'(h) r(dv W2), tiles 2 kt, 2 kt + 1
            float g[2][4] = {};
            #pragma unroll
            for (int u = 0; u < 2; u++) {
                for (int k2 = 0; k2 < 4; k2++) { unsigned b0, b1; nh_ldb_t(b0, b1, W.w2, nhe::L2, 16 * k2, 16 * kt + 8 * u); nh_mma(g[u], dv[k2], b0, b1); }
                for (int i = 0; i < 4; i++) g[u][i] = nh_a_at(h[kt], i / 2, 2 * u + i % 2) > 0.0f ? nh_r(g[u][i]) : 0.0f;
            }
            nh_to_a<1>(&dh[kt], g);
        }
        float t2[2][4] = {};
        for (int nt = 0; nt < 2; nt++) for (int k2 = 0; k2 < 4; k2++) { unsigned b0, b1; nh_ldb_t(b0, b1, W.w1, nhe::L1, 16 * k2, 8 * nt); nh_mma(t2[nt], dh[k2], b0, b1); }
        for (int q = 0; q < 4; q++) { dx[0][q] = t2[q >> 1][q & 1]; dx[1][q] = t2[q >> 1][2 + (q & 1)]; }
    }
    // slot grads: MLP + keys / panel (inventory), token-0 / underfoot (tokens), CAST pointer (spells); then the rep relu
    unsigned nz = 0; // slots with a nonzero grad
    float gx[2][4];
    for (int hh = 0; hh < 2; hh++) {
        int k0 = 16 * t + r + 8 * hh;
        float g[4];
        for (int q = 0; q < 4; q++) g[q] = 0.0f;
        if (s == 0 && k0 < NH_INV) {
            for (int q = 0; q < 4; q++) g[q] = dx[hh][q] + kg[hh][q];
            int acc = d.v[hh] ? nh_inv_acc(mt, k0) : -1;
            for (int q = 0; q < 4; q++) {
                int k = c + (q & 1) + 8 * (q >> 1);
                if (mt.wield >> k0 & 1) g[q] += gp[k];
                if (mt.quiver >> k0 & 1) g[q] += gp[40 + k];
                if (mt.worn >> k0 & 1) g[q] += gp[80 + k] / (float)__popcll(mt.worn);
                if (acc >= 0) g[q] += gp[96 + 40 * acc + k];
            }
        } else if (s > 0 && s < 3 && d.v[hh]) {
            for (int q = 0; q < 4; q++) {
                int k = c + (q & 1) + 8 * (q >> 1);
                g[q] = dx[hh][q];
                if (k0 == 0) g[q] += O.G[128 + k];
                if (s == 2 && d.uf[hh]) g[q] += O.G[144 + k];
            }
        } else if (s == 3 && hh == 0) {
            for (int q = 0; q < 4; q++) g[q] = dx[hh][q] + kg[hh][q];
        }
        int sl = r + 8 * hh;
        bool z = true;
        for (int q = 0; q < 4; q++) { g[q] = nh_a_at(X[0], hh, q) > 0.0f ? g[q] : 0.0f; z &= g[q] == 0.0f; sc.gx[sl * 16 + c + (q & 1) + 8 * (q >> 1)] = g[q]; gx[hh][q] = g[q]; }
        unsigned m = __ballot_sync(0xffffffffu, !z);
        for (int q = 0; q < 8; q++) if (m >> 4 * q & 15) nz |= 1u << (q + 8 * hh);
        if (lane % 4 == 0) { sc.g[sl] = d.v[hh] ? d.g[hh] : -1; sc.gt[sl] = s == 0 && k0 < NH_INV ? d.gt[hh] : -1; }
    }
    __syncwarp();
    // table scatters (2^24 fixed point) and rep weight grads (registers, entries lane + 32 i of 16 x nr), nonzero slots only
    int nr = nh_nr(s);
    if (s < 3) {
        float pad = 0.0f;
        for (unsigned q = nz; q; q &= q - 1) {
            int sl = __ffs(q) - 1;
            if (lane >= 16) continue;
            float g = sc.gx[sl * 16 + lane];
            if (s > 0) nh_fx_add(&a.dT[((s == 1 ? nhe::T_MON : nhe::T_ITEM) + sc.g[sl]) * 16 + lane], g);
            else {
                if (sc.gt[sl] != NH_PAD_GLYPH) nh_fx_add(&a.dT[(nhe::T_TRUE + sc.gt[sl]) * 16 + lane], g);
                if (sc.g[sl] >= 0) nh_fx_add(&a.dT[(nhe::T_INV + sc.g[sl]) * 16 + lane], g); else pad += g;
            }
        }
        if (s == 0 && lane < 16) nh_fx_add(&a.dT[(nhe::T_INV + NH_PAD_GLYPH) * 16 + lane], pad);
    } else for (unsigned q = nz; q; q &= q - 1) { // embedding grad of the book glyph
        int sl = __ffs(q) - 1;
        if (sc.g[sl] < 0) continue;
        float g = 0.0f;
        for (int kk = 0; kk < 16; kk++) g += sc.gx[sl * 16 + kk] * to_float(a.w.spk_w.data[kk * NH_SPIN + lane]);
        nh_fx_add(&a.dE[sc.g[sl] * NH_EMBED_DIM + lane], g);
    }
    if (nz) { // rep weight grads on tensor cores: dWr += gx^T F, gx as bf16 high and low parts (spells' F too)
        unsigned gh[4], gl[4], ah[4], al[4];
        float lo[2][4];
        for (int hh = 0; hh < 2; hh++) for (int q = 0; q < 4; q++) lo[hh][q] = gx[hh][q] - nh_r(gx[hh][q]);
        nh_rows_a(ah, gx[0], gx[1]); nh_rows_a(al, lo[0], lo[1]);
        const int order[4] = {0, 2, 1, 3};
        for (int q = 0; q < 4; q++) { gh[q] = nh_trans(ah[order[q]]); gl[q] = nh_trans(al[order[q]]); }
        const unsigned ONE = nh_pk(1.0f, 1.0f);
        #pragma unroll
        for (int nt = 0; nt < 5; nt++) {
            if (8 * nt >= nr) break;
            unsigned b0 = nh_ld2(sc.ft, 16, 8 * nt + r, c), b1 = nh_ld2(sc.ft, 16, 8 * nt + r, c + 8);
            nh_mma(racc[nt], gh, b0, b1); nh_mma(racc[nt], gl, b0, b1);
            if (s == 3) nh_mma(racc[nt], gh, nh_ld2(sc.ft + 640, 16, 8 * nt + r, c), nh_ld2(sc.ft + 640, 16, 8 * nt + r, c + 8));
        }
        nh_mma(rb, gh, ONE, ONE); nh_mma(rb, gl, ONE, ONE);
    }
    __syncwarp();
    if (!any) return false;
    for (int kt = 0; kt < 4; kt++) { nh_st_t(st.dv, 16 * kt, dv[kt]); nh_st_t(st.h, 16 * kt, h[kt]); nh_st_t(st.dh, 16 * kt, dh[kt]); } // the tile's MLP terms, transposed
    nh_st_t(st.x, 0, X[0]);
    return true;
}

// the run-summed grads of owner b (run b .. e - 1) and its first-max slots; threads i0, i0 + n, .. of the n sharing O
// (warp-wide; inventory: G = the pooled grads, gp = the panel grads; tokens: G[128 ..] the token-0 and underfoot grads)
__device__ void nh_owner_grads(const NhArgs& a, int s, int b, int e, NhOwner& O, float* gp) {
    int lane = threadIdx.x % 32, off = nh_pool_off(s), np = s == 0 ? 192 : s == 1 ? 72 : s == 2 ? 80 : 64; // column pairs
    float g[6][2] = {};
    for (int row = b; row < e; row++) { // a row's loads all in flight together
        const precision_t* gr = a.gc + (int64_t)row * NH_CONCAT;
        #pragma unroll
        for (int j = 0; j < 6; j++) {
            int k = 2 * (lane + 32 * j);
            if (k >= 2 * np) continue;
            unsigned u = *(const unsigned*)(gr + (s == 0 && k >= 128 ? nhe::PASS + k - 128 : off + k));
            g[j][0] += nh_lo(u); g[j][1] += nh_hi(u);
        }
    }
    #pragma unroll
    for (int j = 0; j < 6; j++) {
        int k = 2 * (lane + 32 * j);
        if (k >= 2 * np) continue;
        float* d = s == 0 && k >= 128 ? gp + k - 128 : O.G + k;
        d[0] = g[j][0]; d[1] = g[j][1];
    }
    if (s == 1) for (int k = 144 + lane; k < 160; k += 32) O.G[k] = 0.0f;
    if (lane < 16) ((unsigned*)O.arg)[lane] = ((const unsigned*)(a.arg + ((int64_t)s * a.B + b) * 64))[lane];
}
// backward: block (set blockIdx.x % 4, GB per set) over a contiguous row range; its owners (from the run lengths) go
// round-robin to the warps. Each round every warp stages its next tile with a valid slot, then warp w adds the staged
// tiles to rows 16 w .. of dW1, dW2 and the biases. Per-block partials [w1 | b1 | w2 | b2 | wr | br]
__global__ void __launch_bounds__(128) nh_set_bwd_kernel(NhArgs a) {
    __shared__ __align__(16) NhStage st[nhe::NW];
    __shared__ NhOwner own[nhe::NW];
    __shared__ int list[128], nlist, staged[nhe::NW];
    __shared__ NhW W;
    int s = blockIdx.x % 4, blk = blockIdx.x / 4, warp = threadIdx.x / 32, lane = threadIdx.x % 32, r = lane / 4, c = 2 * (lane % 4);
    nh_load_w(W, a.w, s);
    int rows = (a.B + nh_gb(a.B) - 1) / nh_gb(a.B), lo = blk * rows, hi = min(a.B, lo + rows);
    { // the owner rows of the range, in order (rows <= 128)
        int b = lo + threadIdx.x, len = b < hi ? nh_runlen(a, s, b) : 0;
        unsigned m = __ballot_sync(0xffffffffu, len > 0);
        __shared__ int wcount[nhe::NW];
        if (lane == 0) wcount[warp] = __popc(m);
        __syncthreads();
        int base = 0;
        for (int w = 0; w < warp; w++) base += wcount[w];
        if (len) list[base + __popc(m & ((1u << lane) - 1))] = b | len << 24;
        if (threadIdx.x == 0) nlist = wcount[0] + wcount[1] + wcount[2] + wcount[3];
        __syncthreads();
    }
    const unsigned ONE = nh_pk(1.0f, 1.0f);
    int nt_s = s == 0 ? 4 : 1, t = nt_s, oi = warp - nhe::NW, ob = 0, oe = 0;
    float gw2[8][4] = {}, gw1[2][4] = {}, gb2[4] = {}, gb1[4] = {}, racc[5][4] = {}, rb[4] = {};
    NhInvMeta mt = {};
    NhOwner& O = own[warp];
    while (true) {
        bool stg = false;
        while (!stg) {
            if (t == nt_s) { // the next owner of this warp: its run-summed grads and first-max slots
                oi += nhe::NW;
                if (oi >= nlist) break;
                ob = list[oi] & 0xFFFFFF; oe = ob + (list[oi] >> 24); t = 0;
                nh_owner_grads(a, s, ob, oe, O, O.gp);
                if (s == 0) mt = nh_inv_meta(a.obs + (int64_t)ob * NH_OBS_SIZE);
                __syncwarp();
            }
            stg = nh_tile_bwd(a, s, t, ob, oe, O, mt, O.gp, W, st[warp], racc, rb);
            t++;
        }
        if (lane == 0) staged[warp] = stg;
        bool more = __syncthreads_or(stg);
        if (!more) break;
        for (int j = 0; j < nhe::NW; j++) if (staged[j]) { // rows 16 warp .. of dW2, dW1, b2, b1 over the staged tiles
            const NhStage& q = st[j];
            unsigned A[4];
            nh_lda(A, q.dv, 16, 16 * warp, 0);
            for (int nt = 0; nt < 8; nt++) nh_mma(gw2[nt], A, nh_ld2(q.h, 16, 8 * nt + r, c), nh_ld2(q.h, 16, 8 * nt + r, c + 8));
            nh_mma(gb2, A, ONE, ONE);
            nh_lda(A, q.dh, 16, 16 * warp, 0);
            for (int nt = 0; nt < 2; nt++) nh_mma(gw1[nt], A, nh_ld2(q.x, 16, 8 * nt + r, c), nh_ld2(q.x, 16, 8 * nt + r, c + 8));
            nh_mma(gb1, A, ONE, ONE);
        }
        __syncthreads();
    }
    float* pp = a.part[s] + (int64_t)blk * nh_np(s);
    for (int hh = 0; hh < 2; hh++) {
        int row = 16 * warp + r + 8 * hh;
        for (int nt = 0; nt < 8; nt++) for (int u = 0; u < 2; u++) pp[1088 + row * 64 + 8 * nt + c + u] = gw2[nt][2 * hh + u];
        for (int nt = 0; nt < 2; nt++) for (int u = 0; u < 2; u++) pp[row * 16 + 8 * nt + c + u] = gw1[nt][2 * hh + u];
        if (lane % 4 == 0) { pp[5184 + row] = gb2[2 * hh]; pp[1024 + row] = gb1[2 * hh]; }
    }
    // rep weight grads: the warps' registers summed in warp order
    float* red = (float*)st;
    int nr = nh_nr(s);
    for (int nt = 0; nt < 5; nt++) for (int i = 0; i < 4; i++) {
        int k = r + 8 * (i / 2), j = 8 * nt + c + i % 2;
        if (j < nr) red[warp * 640 + k * nr + j] = racc[nt][i];
    }
    if (lane % 4 == 0) { red[warp * 640 + 16 * nr + r] = rb[0]; red[warp * 640 + 16 * nr + r + 8] = rb[2]; }
    __syncthreads();
    for (int i = threadIdx.x; i < 16 * nr + (s < 3 ? 16 : 0); i += blockDim.x) {
        float v = 0.0f;
        for (int w = 0; w < nhe::NW; w++) v += red[w * 640 + i];
        pp[5248 + i] = v;
    }
}
// ---- backward helpers ----

// sums each set's G partials in block order and writes its grads: [w1 64x16 | b1 | w2 64x64 | b2 | wr 16 x nr | br 16]
struct NhSetOut { precision_t *w1, *b1, *w2, *b2, *wr, *br; int ldr, colr, nr, np; const float* part; };
struct NhSetOuts { NhSetOut s[4]; };
__global__ void nh_set_reduce_kernel(NhSetOuts os, int gb) {
    const NhSetOut& o = os.s[blockIdx.y];
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= o.np) return;
    float t = 0.0f;
    for (int g = 0; g < gb; g++) t += o.part[(int64_t)g * o.np + i];
    precision_t v = from_float(t);
    if (i < 1024) o.w1[i] = v;
    else if ((i -= 1024) < 64) o.b1[i] = v;
    else if ((i -= 64) < 4096) o.w2[i] = v;
    else if ((i -= 4096) < 64) o.b2[i] = v;
    else if ((i -= 64) < 16 * o.nr) o.wr[(i / o.nr) * o.ldr + o.colr + i % o.nr] = v;
    else o.br[i - 16 * o.nr] = v;
}
// grads of the table weights: dW[k, d] = sum over rows of dT[r, k] e_eff[glyph(r), d]. Block per 32-row chunk of a
// table, thread per (k, d), summed across chunks in fixed point (acc: 4 tables x 16 x 32)
namespace nhe { constexpr int TCHUNK = 32; }
__device__ __forceinline__ int nh_chunk(int c, int* lo, int* hi) { // chunk c -> table and its row range
    const int b[5] = {nhe::T_INV, nhe::T_TRUE, nhe::T_MON, nhe::T_ITEM, nhe::T_ROWS};
    for (int tb = 0; tb < 4; tb++) {
        int n = (b[tb + 1] - b[tb] + nhe::TCHUNK - 1) / nhe::TCHUNK;
        if (c < n) { *lo = b[tb] + c * nhe::TCHUNK; *hi = min(b[tb + 1], *lo + nhe::TCHUNK); return tb; }
        c -= n;
    }
    return -1;
}
__global__ void __launch_bounds__(512) nh_table_wgrad_kernel(long* acc, NethackEncoderWeights w, const long* dT, const precision_t* e) {
    int lo, hi, tb = nh_chunk(blockIdx.x, &lo, &hi), k = threadIdx.x / 32, d = threadIdx.x % 32;
    float sum = 0.0f;
    for (int r = lo; r < hi; r++) {
        int ld; const precision_t* W; int gl = nh_table_glyph(r, w, &W, &ld);
        if (gl >= 0) sum += nh_fx(dT[r * 16 + k]) * to_float(e[gl * NH_EMBED_DIM + d]);
    }
    nh_fx_add(&acc[tb * 512 + threadIdx.x], sum);
}
__global__ void nh_table_out_kernel(NethackEncoderWeights g, const long* acc) {
    int tb = blockIdx.x, kd = threadIdx.x;
    precision_t* out[4] = {g.inv1_w.data, g.invt_w.data, g.mr_w.data, g.ir_w.data};
    out[tb][kd / 32 * (tb < 2 ? NH_EMBED_DIM : NH_LAB_IN) + kd % 32] = from_float(nh_fx(acc[tb * 512 + kd]));
}
// dL/d e_eff = embed_w grad: the four tables' dT W plus the spell keys' scatter
__global__ void nh_embed_grad_kernel(precision_t* dE_out, NethackEncoderWeights w, const long* dT, const long* dE) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= NH_GLYPH_VOCAB * NH_EMBED_DIM) return;
    int g = i / NH_EMBED_DIM, d = i % NH_EMBED_DIM;
    int mon = g < 381 ? nhe::T_MON + g + 1 : -1;
    int item = g >= NH_OBJ_LO && g < NH_OBJ_LO + 453 ? nhe::T_ITEM + g - NH_OBJ_LO + 1
             : g >= NH_BODY_OFF && g < NH_BODY_OFF + 381 ? nhe::T_ITEM + 454 + g - NH_BODY_OFF
             : g >= NH_APP_BASE && g < NH_APP_BASE + NETHACK_APP_N ? nhe::T_ITEM + 835 + g - NH_APP_BASE : -1;
    float v = nh_fx(dE[i]);
    for (int k = 0; k < 16; k++) {
        v += nh_fx(dT[(nhe::T_INV + g) * 16 + k]) * to_float(w.inv1_w.data[k * NH_EMBED_DIM + d]);
        v += nh_fx(dT[(nhe::T_TRUE + g) * 16 + k]) * to_float(w.invt_w.data[k * NH_EMBED_DIM + d]);
        if (mon >= 0) v += nh_fx(dT[mon * 16 + k]) * to_float(w.mr_w.data[k * NH_LAB_IN + d]);
        if (item >= 0) v += nh_fx(dT[item * 16 + k]) * to_float(w.ir_w.data[k * NH_LAB_IN + d]);
    }
    dE_out[i] = from_float(v);
}
// e_eff = E + K[kind] + S[sub]: the kind and sub grads are row sums of the embedding grad over each class.
// Kind rows are long (up to 3048 glyphs): block per (kind, d). Sub rows hold 14 glyphs: thread per (sub, d).
__global__ void nh_kind_grad_kernel(precision_t* dK, const precision_t* dE) {
    int r = blockIdx.x / NH_EMBED_DIM, d = blockIdx.x % NH_EMBED_DIM;
    float acc = 0.0f;
    for (int j = nh_kind_csr_off[r] + threadIdx.x; j < nh_kind_csr_off[r + 1]; j += blockDim.x) acc += to_float(dE[nh_kind_csr_glyph[j] * NH_EMBED_DIM + d]);
    acc = nh_block_sum(acc);
    if (threadIdx.x == 0) dK[r * NH_EMBED_DIM + d] = from_float(acc);
}
__global__ void nh_sub_grad_kernel(precision_t* dS, const precision_t* dE) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= NH_NSUB * NH_EMBED_DIM) return;
    int r = i / NH_EMBED_DIM, d = i % NH_EMBED_DIM;
    float acc = 0.0f;
    for (int j = nh_sub_csr_off[r]; j < nh_sub_csr_off[r + 1]; j++) acc += to_float(dE[nh_sub_csr_glyph[j] * NH_EMBED_DIM + d]);
    dS[i] = from_float(acc);
}
// dst = src where out > 0 else 0 (src row stride ld, may equal dst), with per-block column sums for the bias grad.
// A thread owns 8 columns; a block of 256 threads covers 256 / (n / 8) rows per step over its share of the rows.
__global__ void __launch_bounds__(256) nh_relu_bwd_kernel(precision_t* dst, const precision_t* src, int ld, const precision_t* out, float* part, int B, int n) {
    __shared__ float s[256 * 8];
    int t = threadIdx.x, tpr = n / 8, rpi = 256 / tpr, c = 8 * (t % tpr), rows = (B + gridDim.x - 1) / gridDim.x;
    int r0 = blockIdx.x * rows, r1 = min(B, r0 + rows);
    float acc[8] = {};
    if (t < rpi * tpr) for (int r = r0 + t / tpr; r < r1; r += rpi) {
        uint4 o = *(const uint4*)(out + (int64_t)r * n + c), d;
        const unsigned* sp = (const unsigned*)(src + (int64_t)r * ld + c);
        const precision_t* op = (const precision_t*)&o; precision_t* dp = (precision_t*)&d;
        #pragma unroll
        for (int k = 0; k < 4; k++) {
            unsigned v = sp[k]; const precision_t* sv = (const precision_t*)&v;
            #pragma unroll
            for (int u = 0; u < 2; u++) {
                float g = to_float(op[2 * k + u]) > 0.0f ? to_float(sv[u]) : 0.0f;
                dp[2 * k + u] = from_float(g); acc[2 * k + u] += g;
            }
        }
        *(uint4*)(dst + (int64_t)r * n + c) = d;
    }
    #pragma unroll
    for (int k = 0; k < 8; k++) s[t * 8 + k] = acc[k];
    __syncthreads();
    if (t < tpr) for (int k = 0; k < 8; k++) {
        float v = 0.0f;
        for (int j = 0; j < rpi; j++) v += s[(j * tpr + t) * 8 + k];
        part[(int64_t)blockIdx.x * n + c + k] = v;
    }
}
__global__ void nh_colsum_kernel(precision_t* bgrad, const float* part, int n) {
    int c = blockIdx.x * blockDim.x + threadIdx.x;
    if (c >= n) return;
    float t = 0.0f;
    for (int k = 0; k < nhe::CHUNKS; k++) t += part[k * n + c];
    bgrad[c] = from_float(t);
}
static void nh_relu_bwd(float* part, precision_t* dst, const precision_t* src, int ld, const precision_t* out, int n, Prec bgrad, int B, cudaStream_t stream) {
    assert(n % 8 == 0 && n <= 2048 && ld % 2 == 0);
    nh_relu_bwd_kernel<<<nhe::CHUNKS, 256, 0, stream>>>(dst, src, ld, out, part, B, n);
    nh_colsum_kernel<<<grid_size(n), BLOCK_SIZE, 0, stream>>>(bgrad.data, part, n);
}
// local class table grad: dlocc[c, d] = sum over crop cells of class c of dx_local[b, 8p + d]. Block per 32 rows; thread
// t owns d = t % 8 and cells t / 8 + 32 k; the block's 72 sums are added in fixed point (acc), then rounded once
__global__ void __launch_bounds__(256) nh_locc_bwd_kernel(long* acc, const precision_t* dx, const unsigned char* classes, int B) {
    __shared__ float s[256][9];
    int t = threadIdx.x, d = t % NH_LOCC_DIM;
    float sum[NH_LOCC_CLASSES] = {};
    for (int b = blockIdx.x * 32; b < min(B, blockIdx.x * 32 + 32); b++) {
        for (int p = t / NH_LOCC_DIM; p < NH_CGRID; p += 256 / NH_LOCC_DIM) {
            float g = to_float(dx[(int64_t)b * NH_LOC_IN + p * NH_LOCC_DIM + d]);
            int cls = classes[(int64_t)b * NH_CGRID + p];
            #pragma unroll
            for (int c = 0; c < NH_LOCC_CLASSES; c++) sum[c] += c == cls ? g : 0.0f;
        }
    }
    for (int c = 0; c < NH_LOCC_CLASSES; c++) s[t][c] = sum[c];
    __syncthreads();
    if (t < NH_LOCC_CLASSES * NH_LOCC_DIM) {
        int c = t / NH_LOCC_DIM, dd = t % NH_LOCC_DIM; float v = 0.0f;
        for (int u = dd; u < 256; u += NH_LOCC_DIM) v += s[u][c];
        nh_fx_add(&acc[t], v);
    }
}
__global__ void nh_locc_out_kernel(precision_t* out, const long* acc) {
    if (threadIdx.x < 72) out[threadIdx.x] = from_float(nh_fx(acc[threadIdx.x]));
}
// message grad as a GEMM: C[b, v] = trigram counts, G[b] = message grad / sqrt(count + 1); msg_w grad = C^T G
__global__ void __launch_bounds__(256) nh_msg_bwd_kernel(precision_t* C, precision_t* G, const unsigned char* obs, const precision_t* gc, int B) {
    __shared__ int ids[NH_MSG_LEN], cnt[NH_MSG_VOCAB];
    int b = blockIdx.x;
    for (int i = threadIdx.x; i < NH_MSG_VOCAB; i += blockDim.x) cnt[i] = 0;
    int n = nh_msg_ids(obs + (int64_t)b * NH_OBS_SIZE, ids);
    for (int i = threadIdx.x; i < n; i += blockDim.x) atomicAdd(&cnt[ids[i]], 1);
    __syncthreads();
    for (int i = threadIdx.x; i < NH_MSG_VOCAB; i += blockDim.x) C[(int64_t)b * NH_MSG_VOCAB + i] = from_float((float)cnt[i]);
    for (int d = threadIdx.x; d < NH_MSG_HID; d += blockDim.x)
        G[(int64_t)b * NH_MSG_HID + d] = from_float(to_float(gc[(int64_t)b * NH_CONCAT + NH_MSG_CONCAT_OFF + d]) * rsqrtf((float)n + 1.0f));
}
// identity table grads: block per (table, row, d), summing the rows that picked it
__global__ void nh_ide_bwd_kernel(NethackEncoderWeights g, const int* idx, const precision_t* gc, int B) {
    const int rows[4] = {13, 5, 2, 3}, width[4] = {NH_IDE_ROLE, NH_IDE_RACE, NH_IDE_GEND, NH_IDE_ALGN};
    precision_t* out[4] = {g.ide_role_w.data, g.ide_race_w.data, g.ide_gend_w.data, g.ide_algn_w.data};
    int i = blockIdx.x, tb = 0, col = NH_IDE_CONCAT_OFF;
    while (i >= rows[tb] * width[tb]) { i -= rows[tb] * width[tb]; col += width[tb]; tb++; }
    int j = i / width[tb], d = i % width[tb];
    float acc = 0.0f;
    for (int b = threadIdx.x; b < B; b += blockDim.x) if (idx[b * 4 + tb] == j) acc += to_float(gc[(int64_t)b * NH_CONCAT + col + d]);
    acc = nh_block_sum(acc);
    if (threadIdx.x == 0) out[tb][i] = from_float(acc);
}

// ---- encoder interface ----

// Side streams per thread, made by the trainer before capture: the entity sets run on the first beside the dense
// branches, and in the backward the second takes the terrain, blstats, message and identity grads. Without them
// (a bench capture) everything runs on the main stream.
struct NhFork { cudaStream_t side[2]; cudaEvent_t fork, join[2]; };
static thread_local NhFork nh_fk = {};
void nethack_streams_init() {
    if (nh_fk.side[0]) return;
    for (int i = 0; i < 2; i++) {
        assert(cudaStreamCreateWithFlags(&nh_fk.side[i], cudaStreamNonBlocking) == cudaSuccess);
        assert(cudaEventCreateWithFlags(&nh_fk.join[i], cudaEventDisableTiming) == cudaSuccess);
    }
    cublas_init_stream(nh_fk.side[1]); // the dense backward GEMMs
    assert(cudaEventCreateWithFlags(&nh_fk.fork, cudaEventDisableTiming) == cudaSuccess);
}
// side stream i starts after the main stream's work so far
static cudaStream_t nh_fork(cudaStream_t main, int i) {
    if (!nh_fk.side[0]) return main;
    assert(cudaEventRecord(nh_fk.fork, main) == cudaSuccess && cudaStreamWaitEvent(nh_fk.side[i], nh_fk.fork, 0) == cudaSuccess);
    return nh_fk.side[i];
}
static void nh_join(cudaStream_t side, int i, cudaStream_t main) {
    if (side == main) return;
    assert(cudaEventRecord(nh_fk.join[i], side) == cudaSuccess && cudaStreamWaitEvent(main, nh_fk.join[i], 0) == cudaSuccess);
}

// grid cap for the rollout's elementwise kernels (PUF_NARROW_BLOCKS), never in training
static inline int nh_narrow_grid(int blocks, bool training) {
    static thread_local int cap = -1;
    if (cap < 0) cap = getenv("PUF_NARROW_BLOCKS") ? atoi(getenv("PUF_NARROW_BLOCKS")) : 0;
    return !training && cap > 0 && blocks > cap ? cap : blocks;
}

static NhArgs nh_args(NethackEncoderWeights* ew, NethackEncoderActivations* a, const unsigned char* obs, int B) {
    NhArgs sa = {obs, a->T.data, a->e_eff.data, *ew, nh_haz_lut_dev, B, a->training};
    sa.concat = a->concat.data; sa.inv_keys = a->inv_out.data; sa.spell_keys = a->spk_keys.data;
    sa.gc = a->gc.data; sa.inv_kgrad = nh_ptr_keygrad ? nh_ptr_keygrad->data : NULL; sa.spell_kgrad = nh_ptr_spkeygrad ? nh_ptr_spkeygrad->data : NULL;
    sa.keyflag = nh_ptr_keyflag ? (const unsigned char*)nh_ptr_keyflag->data : NULL;
    sa.dT = a->dT.data; sa.dE = a->dE.data;
    sa.same = a->training ? (unsigned char*)a->same.data : NULL; sa.arg = a->training ? (unsigned char*)a->arg.data : NULL;
    for (int k = 0; k < 4; k++) sa.part[k] = a->part[k].data;
    return sa;
}

static Prec nh_forward(void* w, void* acts, Prec input, cudaStream_t stream) {
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w;
    NethackEncoderActivations* a = (NethackEncoderActivations*)acts;
    int B = input.shape[0];
    const unsigned char* obs = (const unsigned char*)input.data;
    nh_fused_br_active = (nh_fused_br_mode & (a->training ? 2 : 1)) != 0;
    // entity sets on the side stream: weight tables, then one warp per owner row and set
    cudaStream_t side = nh_fork(stream, 0);
    if (a->training || !nh_tables_external) nh_tables(ew, a, side);
    NhArgs sa = nh_args(ew, a, obs, B);
    // per-row features (and the training runs) on the main stream, then the sets beside the dense branches
    nh_rows_kernel<<<B, 256, 0, stream>>>(obs, *ew, nh_locc_lut_dev, nh_terrc_lut_dev, nh_secband_lut_dev,
        a->x_local.data, a->terr_tf.data, a->bl_feats.data, a->concat.data, a->ide_idx.data, a->training ? (unsigned char*)a->cls.data : NULL);
    if (a->training) nh_set_fwd_kernel<false><<<4 * (B < nhe::FB ? B : nhe::FB), 128, 0, side>>>(sa);
    else nh_set_fwd_kernel<true><<<4 * (B < nhe::FB ? B : nhe::FB), 128, 0, side>>>(sa);
    NH_MM_BR(&a->x_local, &ew->loc_w, &a->loc_h1, ew->loc_b);
    NH_MM_BR(&a->loc_h1, &ew->loc2_w, &a->loc_out, ew->loc2_b);
    NH_MM_BR(&a->terr_tf, &ew->terr1_w, &a->terr_h, ew->terr1_b);
    NH_MM_BR(&a->terr_h, &ew->terr2_w, &a->glb_out, ew->terr2_b);
    NH_MM_BR(&a->bl_feats, &ew->bl_w, &a->bl_out, ew->bl_b);
    nh_concat_kernel<<<grid_size(B * nhe::BLF), BLOCK_SIZE, 0, stream>>>(a->concat.data, a->loc_out.data, a->glb_out.data, a->bl_out.data, B);
    nh_join(side, 0, stream);
    NH_MM_BR(&a->concat, &ew->proj_w, &a->out, ew->proj_b);
    a->obs = obs;
    return a->out;
}

static void nh_backward(void* w, void* acts, Prec grad, cudaStream_t stream) {
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w;
    NethackEncoderActivations* a = (NethackEncoderActivations*)acts;
    NethackEncoderWeights& g = a->g;
    int B = grad.shape[0], H = ew->hidden;
    const unsigned char* obs = a->obs;
    // projection
    nh_relu_bwd(a->colpart.data, grad.data, grad.data, H, a->out.data, H, g.proj_b, B, stream);
    puf_mm_tn(&grad, &a->concat, &g.proj_w, stream);
    puf_mm_nn(&grad, &ew->proj_w, &a->gc, stream);
    // entity sets and the embedding tables on the side stream
    cudaStream_t side = nh_fork(stream, 0);
    NhArgs sa = nh_args(ew, a, obs, B);
    cudaMemsetAsync(a->dT.data, 0, numel(a->dT.shape) * sizeof(long), side);
    cudaMemsetAsync(a->dE.data, 0, numel(a->dE.shape) * sizeof(long), side);
    cudaMemsetAsync(a->dW_tab.data, 0, numel(a->dW_tab.shape) * sizeof(long), side);
    cudaMemsetAsync(g.mr_w.data, 0, numel(g.mr_w.shape) * sizeof(precision_t), side);
    cudaMemsetAsync(g.ir_w.data, 0, numel(g.ir_w.shape) * sizeof(precision_t), side);
    assert((B + nh_gb(B) - 1) / nh_gb(B) <= 128);
    nh_set_bwd_kernel<<<4 * nh_gb(B), nhe::NW * 32, 0, side>>>(sa);
    NhSetOuts out = {{
        {g.mv1_w.data, g.mv1_b.data, g.mv2_w.data, g.mv2_b.data, g.inv1s_w.data, g.inv1_b.data, NH_SFEAT, 0, NH_SFEAT, nh_np(0), a->part[0].data},
        {g.mm1_w.data, g.mm1_b.data, g.mm2_w.data, g.mm2_b.data, g.mr_w.data, g.mr_b.data, NH_LAB_IN, 32, 14, nh_np(1), a->part[1].data},
        {g.im1_w.data, g.im1_b.data, g.im2_w.data, g.im2_b.data, g.ir_w.data, g.ir_b.data, NH_LAB_IN, 32, 14, nh_np(2), a->part[2].data},
        {g.spm1_w.data, g.spm1_b.data, g.spm2_w.data, g.spm2_b.data, g.spk_w.data, NULL, NH_SPIN, 0, NH_SPIN, nh_np(3), a->part[3].data}}};
    nh_set_reduce_kernel<<<dim3(grid_size(nh_np(3)), 4), BLOCK_SIZE, 0, side>>>(out, nh_gb(B));
    int nchunk = 2 * ((NH_GLYPH_VOCAB + nhe::TCHUNK - 1) / nhe::TCHUNK) + (nhe::NMON + nhe::TCHUNK - 1) / nhe::TCHUNK + (nhe::NITEM + nhe::TCHUNK - 1) / nhe::TCHUNK;
    nh_table_wgrad_kernel<<<nchunk, 512, 0, side>>>(a->dW_tab.data, *ew, a->dT.data, a->e_eff.data);
    nh_table_out_kernel<<<4, 512, 0, side>>>(g, a->dW_tab.data);
    nh_embed_grad_kernel<<<grid_size(NH_GLYPH_VOCAB * NH_EMBED_DIM), BLOCK_SIZE, 0, side>>>(g.embed_w.data, *ew, a->dT.data, a->dE.data);
    nh_kind_grad_kernel<<<NH_NKIND * NH_EMBED_DIM, 256, 0, side>>>(g.ekind_w.data, g.embed_w.data);
    nh_sub_grad_kernel<<<grid_size(NH_NSUB * NH_EMBED_DIM), BLOCK_SIZE, 0, side>>>(g.esub_w.data, g.embed_w.data);
    // terrain and blstats MLPs (their inputs are fixed features), the message and identity tables: the second side stream
    cudaStream_t s2 = nh_fork(stream, 1);
    float* p2 = a->colpart.data + nhe::CHUNKS * (H > 256 ? H : 256);
    nh_relu_bwd(p2, a->g_glb.data, a->gc.data + nhe::GLB, NH_CONCAT, a->glb_out.data, NH_GLB_HID, g.terr2_b, B, s2);
    puf_mm_tn(&a->g_glb, &a->terr_h, &g.terr2_w, s2);
    puf_mm_nn(&a->g_glb, &ew->terr2_w, &a->g_terr1, s2);
    nh_relu_bwd(p2, a->g_terr1.data, a->g_terr1.data, NH_TERR_H1, a->terr_h.data, NH_TERR_H1, g.terr1_b, B, s2);
    puf_mm_tn(&a->g_terr1, &a->terr_tf, &g.terr1_w, s2);
    nh_relu_bwd(p2, a->g_bl.data, a->gc.data + nhe::BLO, NH_CONCAT, a->bl_out.data, NH_BL_HID, g.bl_b, B, s2);
    puf_mm_tn(&a->g_bl, &a->bl_feats, &g.bl_w, s2);
    nh_msg_bwd_kernel<<<B, 256, 0, s2>>>(a->msg_C.data, a->msg_G.data, obs, a->gc.data, B);
    puf_mm_tn(&a->msg_C, &a->msg_G, &g.msg_w, s2);
    nh_ide_bwd_kernel<<<13 * NH_IDE_ROLE + 5 * NH_IDE_RACE + 2 * NH_IDE_GEND + 3 * NH_IDE_ALGN, 256, 0, s2>>>(g, a->ide_idx.data, a->gc.data, B);
    // the local crop on the main stream: two layers, then the class table
    nh_relu_bwd(a->colpart.data, a->g_loc.data, a->gc.data + nhe::LOC, NH_CONCAT, a->loc_out.data, NH_LOC_HID, g.loc2_b, B, stream);
    puf_mm_tn(&a->g_loc, &a->loc_h1, &g.loc2_w, stream);
    puf_mm_nn(&a->g_loc, &ew->loc2_w, &a->g_loc1, stream);
    nh_relu_bwd(a->colpart.data, a->g_loc1.data, a->g_loc1.data, NH_LOC_H1, a->loc_h1.data, NH_LOC_H1, g.loc_b, B, stream);
    puf_mm_tn(&a->g_loc1, &a->x_local, &g.loc_w, stream);
    puf_mm_nn(&a->g_loc1, &ew->loc_w, &a->dx_local, stream);
    cudaMemsetAsync(a->dlocc.data, 0, 72 * sizeof(long), stream);
    nh_locc_bwd_kernel<<<(B + 31) / 32, 256, 0, stream>>>(a->dlocc.data, a->dx_local.data, (unsigned char*)a->cls.data, B);
    nh_locc_out_kernel<<<1, 128, 0, stream>>>(g.locc_w.data, a->dlocc.data);
    nh_join(side, 0, stream);
    nh_join(s2, 1, stream);
}

// activations used by both phases
static void nh_reg_common(NethackEncoderWeights* ew, NethackEncoderActivations* a, Allocator* al, int B) {
    a->concat = {.shape = {B, NH_CONCAT}}; a->out = {.shape = {B, ew->hidden}};
    a->inv_out = {.shape = {B, NH_INV * 16}}; a->spk_keys = {.shape = {B, 8 * 16}};
    a->e_eff = {.shape = {NH_GLYPH_VOCAB, NH_EMBED_DIM}}; a->T = {.shape = {nhe::T_ROWS + 1, 16}}; // + the empty inventory slot
    a->x_local = {.shape = {B, NH_LOC_IN}}; a->loc_h1 = {.shape = {B, NH_LOC_H1}}; a->loc_out = {.shape = {B, NH_LOC_HID}};
    a->terr_tf = {.shape = {B, NH_TERRF}}; a->terr_h = {.shape = {B, NH_TERR_H1}}; a->glb_out = {.shape = {B, NH_GLB_HID}};
    a->bl_feats = {.shape = {B, NH_BL_FEAT}}; a->bl_out = {.shape = {B, NH_BL_HID}};
    a->ide_idx = {.shape = {B, 4}};
    Prec* p[] = {&a->concat, &a->out, &a->inv_out, &a->spk_keys, &a->e_eff, &a->x_local, &a->loc_h1, &a->loc_out,
                 &a->terr_tf, &a->terr_h, &a->glb_out, &a->bl_feats, &a->bl_out};
    for (Prec* t : p) alloc_register(al, t);
    alloc_register(al, &a->T);
    alloc_register(al, &a->ide_idx);
}
static void nh_reg_train(void* w, void* acts, Allocator* al, Allocator* grads, int B) {
    NethackEncoderWeights* ew = (NethackEncoderWeights*)w;
    NethackEncoderActivations* a = (NethackEncoderActivations*)acts;
    *a = {}; a->training = true;
    nh_reg_common(ew, a, al, B);
    a->gc = {.shape = {B, NH_CONCAT}};
    a->g_loc = {.shape = {B, NH_LOC_HID}}; a->g_loc1 = {.shape = {B, NH_LOC_H1}}; a->dx_local = {.shape = {B, NH_LOC_IN}};
    a->g_glb = {.shape = {B, NH_GLB_HID}}; a->g_terr1 = {.shape = {B, NH_TERR_H1}}; a->g_bl = {.shape = {B, NH_BL_HID}};
    a->msg_C = {.shape = {B, NH_MSG_VOCAB}}; a->msg_G = {.shape = {B, NH_MSG_HID}};
    a->colpart = {.shape = {2 * nhe::CHUNKS, ew->hidden > 256 ? ew->hidden : 256}}; // one per stream
    a->dT = {.shape = {nhe::T_ROWS, 16}}; a->dE = {.shape = {NH_GLYPH_VOCAB, NH_EMBED_DIM}}; a->dW_tab = {.shape = {4, 512}};
    a->dlocc = {.shape = {72}}; a->cls = {.shape = {(B * NH_CGRID + 3) / 4}};
    alloc_register(al, &a->dlocc); alloc_register(al, &a->cls);
    Prec* p[] = {&a->gc, &a->g_loc, &a->g_loc1, &a->dx_local, &a->g_glb, &a->g_terr1, &a->g_bl, &a->msg_C, &a->msg_G};
    for (Prec* t : p) alloc_register(al, t);
    alloc_register(al, &a->colpart);
    a->same = {.shape = {B}}; a->arg = {.shape = {B, 64}}; // bytes: one per row and set; 64 per row and set
    alloc_register(al, &a->same); alloc_register(al, &a->arg);
    for (int k = 0; k < 4; k++) { a->part[k] = {.shape = {nhe::GB, nh_np(k)}}; alloc_register(al, &a->part[k]); }
    alloc_register(al, &a->dT); alloc_register(al, &a->dE); alloc_register(al, &a->dW_tab);
    Prec* pw = (Prec*)ew, *pg = (Prec*)&a->g; // the 46 grads mirror the 46 parameters
    for (int i = 0; i < 46; i++) { memcpy(pg[i].shape, pw[i].shape, sizeof(pw[i].shape)); alloc_register(grads, &pg[i]); }
    a->g.obs_size = ew->obs_size; a->g.hidden = ew->hidden;
    nh_enc_last = a;
}
static void nh_reg_rollout(void* w, void* acts, Allocator* al, int B) {
    NethackEncoderActivations* a = (NethackEncoderActivations*)acts;
    *a = {};
    nh_reg_common((NethackEncoderWeights*)w, a, al, B);
    nh_enc_last = a;
}
static void create_nethack_encoder(Encoder* enc) {
    // the set kernels hold weights and tiles in shared memory: carve it out in full
    assert(cudaFuncSetAttribute(nh_set_fwd_kernel<false>, cudaFuncAttributePreferredSharedMemoryCarveout, cudaSharedmemCarveoutMaxShared) == cudaSuccess);
    assert(cudaFuncSetAttribute(nh_set_fwd_kernel<true>, cudaFuncAttributePreferredSharedMemoryCarveout, cudaSharedmemCarveoutMaxShared) == cudaSuccess);
    assert(cudaFuncSetAttribute(nh_set_bwd_kernel, cudaFuncAttributePreferredSharedMemoryCarveout, cudaSharedmemCarveoutMaxShared) == cudaSuccess);
    *enc = Encoder{
        .forward = nh_forward,
        .backward = nh_backward,
        .init_weights = nethack_encoder_init_weights,
        .reg_params = nethack_encoder_reg_params,
        .reg_train = nh_reg_train,
        .reg_rollout = nh_reg_rollout,
        .create_weights = nethack_encoder_create_weights,
        .in_dim = enc->in_dim, .out_dim = enc->out_dim,
        .activation_size = sizeof(NethackEncoderActivations),
    };
}

#include <mma.h>
// ---- decoder: verb, direction and value logits, and pointer heads over the inventory and spell keys ----
// Output row (NH_DEC_OD + 1): [31 verbs | 13 heads x 55 slots | 6 x 8 directions | 8 spells | value]. Every policy head scores an
// option by exp(ltau) (q / |q|) . k: the query's length is divided out, the key's is free. Verbs and directions: q = x (the
// decoder input), keys the lin_w rows, tau[NH_HEADS + 1] and tau[NH_HEADS + 2]. Inventory head h: q_h = W_q x, k_i = W_k s_i (s_i
// the slot's rep: the encoder's keys), tau[h]. CAST: q_cast = W_q x, the spell keys, tau[NH_HEADS]. The value row is linear.
// lin_w and q_w are adjacent parameters, so [lin | q] rows come from one GEMM. One warp per sample does the rest.

static constexpr int NH_DIRS = 8, NH_DIRHEADS = 6; // move|run|kick|throw|zap|apply
static constexpr int NH_HEADS = NETHACK_SLOT_HEADS; // wear|eat|quaff|throw|zap|takeoff|puton|remove|wield|apply|read|drop|target
static constexpr int NH_SLOT_OD = NH_HEADS * NH_INV;
static constexpr int NH_SPELL_BASE = NH_ACTIONS + NH_SLOT_OD + NH_DIRHEADS * NH_DIRS;
static constexpr int NH_DEC_OD = NH_SPELL_BASE + NH_SPELL_SLOTS, NH_OD1 = NH_DEC_OD + 1; // logits | value
static constexpr int NH_DEC_LIN = NH_ACTIONS + NH_DIRHEADS * NH_DIRS + 1, NH_DEC_PAD = (NH_DEC_LIN + 7) / 8 * 8; // lin rows (+ pad)
static constexpr int NH_QHEADS = NH_HEADS + 1, NH_QDIM = NH_QHEADS * NH_INV_HID; // the 12 pointer heads + CAST
static constexpr int NH_LQ = NH_DEC_PAD + NH_QDIM; // a row of [lin | q]
static constexpr int NH_TAU_PAD = 16; // log temperatures, first NH_HEADS live (checkpoint tensors are multiples of 8)
static_assert(NH_DEC_PAD % 16 == 0 && NH_LQ % 16 == 0 && NH_INV_HID == 16 && NH_SPKEY == 16, "16-wide rows");
namespace nhd { constexpr int WPB = 4, G = 1024; } // samples (warps) per block; backward blocks

struct NethackDecoderWeights {
    Prec weight_unused, logstd; // header mirrors DecoderWeights: the trainer reads .continuous / .logstd through it
    int hidden_dim, output_dim;
    bool continuous;
    Prec lin_w, q_w, k_w, tau;  // (NH_DEC_PAD, hidden), (NH_QDIM, hidden), (16, 16), (NH_TAU_PAD,)
};
static_assert(offsetof(NethackDecoderWeights, logstd) == offsetof(DecoderWeights, logstd) && offsetof(NethackDecoderWeights, continuous) == offsetof(DecoderWeights, continuous), "DecoderWeights header");
struct NethackDecoderActivations {
    NethackEncoderActivations* enc; // the keys: enc->inv_out, enc->spk_keys
    bool training;
    Prec x;                         // training: the input, kept for the backward
    Prec out, lq, qn, xn, slot_logits; // logits | value; [lin | q] rows; query norms (training); |x|; slot logits (rollout sampler)
    Prec grad_out, dlq, grad_input, keygrad, spdk;
    Int keyflag;                    // bytes: which rows of keygrad (bit 0) and spdk (bit 1) hold grads
    Long tau_acc;                   // 2^24 fixed point, re-zeroed by the reduce
    Float cb;                       // per sample: (sum over verb and direction logits of g z) / |x|^2, the dx correction
    Prec lin_wgrad, q_wgrad, k_wgrad, tau_grad;
};

#include "../../src/nh_dec_src.h"
static thread_local int g_dec_fold = 0; static thread_local NhDecSrc g_dec_src = {};
extern "C" void nh_dec_fold(int on) { g_dec_fold = on; }
extern "C" NhDecSrc nh_dec_src_take() { NhDecSrc r = g_dec_src; g_dec_src = {}; return r; }

struct NhdSmem { __nv_bfloat16 S[64 * 16], K[64 * 16], Q[16 * 16]; float sc[16 * 16]; };
struct NhdSmemB { __nv_bfloat16 Gm[16 * 64], TV[16 * 16]; };
// the sample's 55 slot reps into S (rows 55 .. 63 zero) and its 13 queries into Q (rows 13 .. 15 zero)
__device__ __forceinline__ void nhd_load(NhdSmem& m, const precision_t* keys, const precision_t* lq, int b, int lane) {
    const uint4* src = (const uint4*)(keys + (int64_t)b * NH_INV_FLAT); uint4* dst = (uint4*)m.S;
    for (int v = lane; v < 64 * 16 / 8; v += 32) dst[v] = v < NH_INV_FLAT / 8 ? src[v] : make_uint4(0, 0, 0, 0);
    const uint4* qs = (const uint4*)(lq + (int64_t)b * NH_LQ + NH_DEC_PAD); uint4* qd = (uint4*)m.Q;
    if (lane < 32) qd[lane] = lane < NH_QDIM / 8 ? qs[lane] : make_uint4(0, 0, 0, 0);
}
// kk = bf16(S W^T) into K
__device__ __forceinline__ void nhd_kk(NhdSmem& m, const nvcuda::wmma::fragment<nvcuda::wmma::matrix_b, 16, 16, 16, __nv_bfloat16, nvcuda::wmma::col_major>& wb, int lane) {
    using namespace nvcuda;
    for (int r = 0; r < 4; r++) {
        wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> a; wmma::load_matrix_sync(a, m.S + r * 256, 16);
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> c; wmma::fill_fragment(c, 0.0f); wmma::mma_sync(c, a, wb, c);
        wmma::store_matrix_sync(m.sc, c, 16, wmma::mem_row_major); __syncwarp();
        for (int e = lane; e < 256; e += 32) m.K[r * 256 + e] = __float2bfloat16(m.sc[e]);
        __syncwarp();
    }
}
// forward, warp per sample: the full output row (out) or, for the rollout sampler, the slot logits alone
__global__ void __launch_bounds__(128) nh_dec_fwd_kernel(precision_t* __restrict__ out, precision_t* __restrict__ slots,
        precision_t* __restrict__ qn, const precision_t* __restrict__ lq, const precision_t* __restrict__ keys,
        const precision_t* __restrict__ spk, const precision_t* __restrict__ W, const precision_t* __restrict__ tau,
        const precision_t* __restrict__ xn, int B) {
    using namespace nvcuda;
    __shared__ __align__(32) NhdSmem sm[nhd::WPB]; __shared__ __align__(32) __nv_bfloat16 Ws[256];
    __shared__ __align__(16) __nv_bfloat16 Ls[nhd::WPB][NH_OD1 + 1];
    int w = threadIdx.x / 32, lane = threadIdx.x % 32, b = blockIdx.x * nhd::WPB + w;
    for (int e = threadIdx.x; e < 256; e += blockDim.x) Ws[e] = W[e];
    __syncthreads();
    if (b >= B) return;
    NhdSmem& m = sm[w];
    __nv_bfloat16* L = Ls[w];
    nhd_load(m, keys, lq, b, lane);
    __syncwarp();
    float nv = 0.0f, tvh = 0.0f;
    if (lane < NH_QHEADS) {
        float acc = 0.0f;
        for (int k = 0; k < 16; k++) { float v = __bfloat162float(m.Q[lane * 16 + k]); acc += v * v; }
        precision_t n = from_float(sqrtf(acc) + 1e-6f); nv = to_float(n);
        if (qn) qn[(int64_t)b * NH_QHEADS + lane] = n;
        if (lane < NH_HEADS) tvh = expf(to_float(tau[lane]));
    }
    wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::col_major> wb; wmma::load_matrix_sync(wb, Ws, 16);
    nhd_kk(m, wb, lane);
    wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::col_major> qb; wmma::load_matrix_sync(qb, m.Q, 16);
    for (int r = 0; r < 4; r++) { // slot logits, in output order
        wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> a; wmma::load_matrix_sync(a, m.K + r * 256, 16);
        wmma::fragment<wmma::accumulator, 16, 16, 16, float> c; wmma::fill_fragment(c, 0.0f); wmma::mma_sync(c, a, qb, c);
        wmma::store_matrix_sync(m.sc, c, 16, wmma::mem_row_major); __syncwarp();
        for (int e0 = 0; e0 < 16 * NH_HEADS; e0 += 32) { // whole-warp trips: the shuffles need every lane (16 x 13 is not a multiple of 32)
            int e = e0 + lane, ok = e < 16 * NH_HEADS, i = r * 16 + e / NH_HEADS, h = ok ? e % NH_HEADS : 0;
            float th = __shfl_sync(0xffffffffu, tvh, h), nh = __shfl_sync(0xffffffffu, nv, h);
            if (ok && i < NH_INV) L[NH_ACTIONS + h * NH_INV + i] = from_float(th * m.sc[(e / NH_HEADS) * 16 + h] / nh);
        }
        __syncwarp();
    }
    if (slots) { // element copies: NH_ACTIONS and NH_SLOT_OD are odd, so neither side is 4-byte aligned
        for (int e = lane; e < NH_SLOT_OD; e += 32) slots[(int64_t)b * NH_SLOT_OD + e] = L[NH_ACTIONS + e];
        return;
    }
    const precision_t* lin = lq + (int64_t)b * NH_LQ;
    float xb = to_float(xn[b]), tv = expf(to_float(tau[NH_HEADS + 1])), td = expf(to_float(tau[NH_HEADS + 2]));
    for (int c = lane; c < NH_ACTIONS; c += 32) L[c] = from_float(tv * to_float(lin[c]) / xb);
    for (int c = lane; c < NH_DIRHEADS * NH_DIRS; c += 32) L[NH_ACTIONS + NH_SLOT_OD + c] = from_float(td * to_float(lin[NH_ACTIONS + c]) / xb);
    float nc = __shfl_sync(0xffffffffu, nv, NH_HEADS); // |q_cast|
    if (lane < NH_SPELL_SLOTS) { // CAST: exp(tau) q_cast . key_s / |q_cast|
        const precision_t* ks = spk + ((int64_t)b * NH_SPELL_SLOTS + lane) * NH_SPKEY;
        float dot = 0.0f;
        for (int k = 0; k < NH_SPKEY; k++) dot += __bfloat162float(m.Q[NH_HEADS * 16 + k]) * to_float(ks[k]);
        L[NH_SPELL_BASE + lane] = from_float(expf(to_float(tau[NH_HEADS])) * dot / nc);
    }
    if (lane == 0) L[NH_DEC_OD] = lin[NH_DEC_LIN - 1];
    __syncwarp();
    for (int c = lane; c < NH_OD1; c += 32) out[(int64_t)b * NH_OD1 + c] = L[c];
}
__device__ float g_nhd_part[nhd::G][256];
// backward, warp per sample over a fixed grid: d[lin | q] (lin rows, pointer queries, CAST query), slot key grads,
// spell key grads, dtau (fixed point) and the block's dW_k partial. Most samples use no pointer head (and fewer CAST):
// their key grads are zero and stay unwritten, keyflag says which rows hold them.
__global__ void __launch_bounds__(128) nh_dec_bwd_kernel(precision_t* __restrict__ dlq, long* __restrict__ tau_acc,
        precision_t* __restrict__ keygrad, precision_t* __restrict__ spdk, unsigned char* __restrict__ keyflag, const precision_t* __restrict__ g,
        const precision_t* __restrict__ out, const precision_t* __restrict__ lq, const precision_t* __restrict__ qn,
        const precision_t* __restrict__ keys, const precision_t* __restrict__ spk, const precision_t* __restrict__ W,
        const precision_t* __restrict__ tau, const precision_t* __restrict__ xn, float* __restrict__ cb, int B) {
    using namespace nvcuda;
    __shared__ __align__(32) NhdSmem sm[nhd::WPB]; __shared__ __align__(32) NhdSmemB smb[nhd::WPB];
    int w = threadIdx.x / 32, lane = threadIdx.x % 32;
    NhdSmem& m = sm[w]; NhdSmemB& mb = smb[w]; __nv_bfloat16* Om = m.K;
    __nv_bfloat16* Ws = (__nv_bfloat16*)m.sc; // W staged once through the warp's scratch, then in registers
    for (int e = lane; e < 256; e += 32) Ws[e] = W[e];
    __syncwarp();
    wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::col_major> wcol; wmma::load_matrix_sync(wcol, Ws, 16);
    wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::row_major> wrow; wmma::load_matrix_sync(wrow, Ws, 16);
    float tvh = lane < NH_HEADS ? expf(to_float(tau[lane])) : 0.0f;
    const float tvd[3] = {expf(to_float(tau[NH_HEADS + 1])), expf(to_float(tau[NH_HEADS + 2])), expf(to_float(tau[NH_HEADS]))}; // verbs, directions, CAST
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> dwacc; wmma::fill_fragment(dwacc, 0.0f);
    __syncwarp();
    for (int b = blockIdx.x * nhd::WPB + w; b < B; b += gridDim.x * nhd::WPB) {
        const precision_t* gr = g + (int64_t)b * NH_OD1;
        precision_t* d = dlq + (int64_t)b * NH_LQ;
        // lin rows: z_r = T w_r.x / |x|, so dlq_r = g_r T / |x| (the GEMMs give dW and the first dx term), dtau = sum g z, and
        // the dx correction -(sum g z) x / |x|^2 is applied after the dx GEMM; the value row is linear, pad rows zero
        const precision_t* orw = out + (int64_t)b * NH_OD1;
        float xb = to_float(xn[b]), gzv = 0.0f, gzd = 0.0f;
        for (int c = lane; c < NH_DEC_PAD; c += 32) {
            if (c < NH_DEC_LIN - 1) {
                int col = c < NH_ACTIONS ? c : NH_ACTIONS + NH_SLOT_OD + c - NH_ACTIONS;
                float gc = to_float(gr[col]), gz = gc * to_float(orw[col]);
                if (c < NH_ACTIONS) gzv += gz; else gzd += gz;
                d[c] = from_float(gc * tvd[c < NH_ACTIONS ? 0 : 1] / xb);
            } else d[c] = c == NH_DEC_LIN - 1 ? gr[NH_DEC_OD] : from_float(0.0f);
        }
        for (int o = 16; o; o >>= 1) { gzv += __shfl_xor_sync(0xffffffffu, gzv, o); gzd += __shfl_xor_sync(0xffffffffu, gzd, o); }
        if (lane == 0) { nh_fx_add(&tau_acc[NH_HEADS + 1], gzv); nh_fx_add(&tau_acc[NH_HEADS + 2], gzd); cb[b] = (gzv + gzd) / (xb * xb); }
        constexpr int NJ = (NH_SLOT_OD + 31) / 32;
        __nv_bfloat16 gv[NJ];
        unsigned nz = 0;
        #pragma unroll
        for (int j = 0; j < NJ; j++) { int e = lane + 32 * j; if (e < NH_SLOT_OD) { gv[j] = gr[NH_ACTIONS + e]; nz |= __bfloat16_as_ushort(gv[j]) & 0x7fff; } }
        float gs = lane < NH_SPELL_SLOTS ? to_float(gr[NH_SPELL_BASE + lane]) : 0.0f;
        bool ptr = __any_sync(0xffffffffu, nz != 0), cast = __any_sync(0xffffffffu, gs != 0.0f);
        if (lane == 0) keyflag[b] = ptr | cast << 1;
        if (lane < NH_SPKEY) { // CAST, z_s = T q.k_s / n (n = |q_cast|): dq = (T sum_s g_s k_s - q (sum_s g_s z_s) / n) / n, dk_s = T g_s q / n
            float qk = to_float(lq[(int64_t)b * NH_LQ + NH_DEC_PAD + NH_HEADS * 16 + lane]), dqk = 0.0f, gzs = 0.0f;
            float nc = to_float(qn[(int64_t)b * NH_QHEADS + NH_HEADS]);
            for (int sl = 0; sl < NH_SPELL_SLOTS; sl++) {
                float gsl = __shfl_sync(0x0000ffffu, gs, sl);
                if (!cast) continue;
                dqk += tvd[2] * gsl * to_float(spk[((int64_t)b * NH_SPELL_SLOTS + sl) * NH_SPKEY + lane]);
                gzs += gsl * to_float(orw[NH_SPELL_BASE + sl]);
                spdk[((int64_t)b * NH_SPELL_SLOTS + sl) * NH_SPKEY + lane] = from_float(tvd[2] * gsl * qk / nc);
            }
            d[NH_DEC_PAD + NH_HEADS * 16 + lane] = from_float((dqk - qk * gzs / nc) / nc);
            if (lane == 0 && gzs != 0.0f) nh_fx_add(&tau_acc[NH_HEADS], gzs);
        }
        if (!ptr) { // no pointer head used: every slot grad is +-0, so the pointer queries' grads are +0
            for (int e = lane; e < NH_HEADS * 16 / 8; e += 32) ((uint4*)(d + NH_DEC_PAD))[e] = make_uint4(0, 0, 0, 0);
            continue;
        }
        nhd_load(m, keys, lq, b, lane);
        { // slot grads and logits by head, rows padded to 64
            __nv_bfloat16 ov[NJ];
            #pragma unroll
            for (int j = 0; j < NJ; j++) { int e = lane + 32 * j; if (e < NH_SLOT_OD) ov[j] = out[(int64_t)b * NH_OD1 + NH_ACTIONS + e]; }
            #pragma unroll
            for (int j = 0; j < NJ; j++) { int e = lane + 32 * j; if (e < NH_SLOT_OD) { int h = e / NH_INV, i = e % NH_INV; mb.Gm[h * 64 + i] = gv[j]; Om[h * 64 + i] = ov[j]; } }
            for (int e = lane; e < 16 * 64; e += 32) { int h = e / 64, i = e % 64; if (h >= NH_HEADS || i >= NH_INV) { mb.Gm[e] = __float2bfloat16(0.0f); Om[e] = __float2bfloat16(0.0f); } }
        }
        float nv = lane < NH_HEADS ? to_float(qn[(int64_t)b * NH_QHEADS + lane]) : 1.0f;
        __syncwarp();
        if (lane < NH_HEADS) { // dtau_h = tau_h sum_i g_hi logit_hi / tau_h, slots in order
            float dt = 0.0f;
            uint4 o4[7], g4[7];
            #pragma unroll
            for (int j = 0; j < 7; j++) { o4[j] = ((const uint4*)(Om + lane * 64))[j]; g4[j] = ((const uint4*)(mb.Gm + lane * 64))[j]; }
            const __nv_bfloat16* orow = (const __nv_bfloat16*)o4; const __nv_bfloat16* grow = (const __nv_bfloat16*)g4;
            #pragma unroll
            for (int i = 0; i < NH_INV; i++) dt += __bfloat162float(grow[i]) * (__bfloat162float(orow[i]) / tvh);
            nh_fx_add(&tau_acc[lane], dt * tvh);
        }
        nhd_kk(m, wcol, lane);
        { // dv = G kk (16 heads x 16, K = 64 slots)
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> c; wmma::fill_fragment(c, 0.0f);
            for (int kc = 0; kc < 4; kc++) {
                wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> a; wmma::load_matrix_sync(a, mb.Gm + kc * 16, 64);
                wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::row_major> bb; wmma::load_matrix_sync(bb, m.K + kc * 256, 16);
                wmma::mma_sync(c, a, bb, c);
            }
            wmma::store_matrix_sync(m.sc, c, 16, wmma::mem_row_major); __syncwarp();
        }
        if (lane < NH_HEADS) { // dq_h = (dv - vhat (vhat . dv)) / |q_h| with dv scaled by tau; tau vhat for the key grads
            float vd = 0.0f, vh[16], dv[16];
            #pragma unroll
            for (int k = 0; k < 16; k++) { vh[k] = __bfloat162float(m.Q[lane * 16 + k]) / nv; dv[k] = tvh * m.sc[lane * 16 + k]; }
            #pragma unroll
            for (int k = 0; k < 16; k++) vd += vh[k] * dv[k];
            __align__(16) __nv_bfloat16 dqv[16], tvv[16];
            #pragma unroll
            for (int k = 0; k < 16; k++) { dqv[k] = from_float((dv[k] - vh[k] * vd) / nv); tvv[k] = __float2bfloat16(tvh * vh[k]); }
            ((uint4*)(mb.TV + lane * 16))[0] = ((uint4*)tvv)[0]; ((uint4*)(mb.TV + lane * 16))[1] = ((uint4*)tvv)[1];
            uint4* dst = (uint4*)(d + NH_DEC_PAD + lane * 16); dst[0] = ((uint4*)dqv)[0]; dst[1] = ((uint4*)dqv)[1];
        } else if (lane < 16) for (int k = 0; k < 16; k++) mb.TV[lane * 16 + k] = __float2bfloat16(0.0f);
        __syncwarp();
        // dk = bf16(G^T TV) into K; key grads = bf16(dk W); dW += dk^T S
        wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::row_major> tvb; wmma::load_matrix_sync(tvb, mb.TV, 16);
        for (int r = 0; r < 4; r++) {
            wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::col_major> a; wmma::load_matrix_sync(a, mb.Gm + r * 16, 64);
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> c; wmma::fill_fragment(c, 0.0f); wmma::mma_sync(c, a, tvb, c);
            wmma::store_matrix_sync(m.sc, c, 16, wmma::mem_row_major); __syncwarp();
            for (int e = lane; e < 256; e += 32) m.K[r * 256 + e] = __float2bfloat16(m.sc[e]);
            __syncwarp();
        }
        for (int r = 0; r < 4; r++) {
            wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::row_major> a; wmma::load_matrix_sync(a, m.K + r * 256, 16);
            wmma::fragment<wmma::accumulator, 16, 16, 16, float> c; wmma::fill_fragment(c, 0.0f); wmma::mma_sync(c, a, wrow, c);
            wmma::store_matrix_sync(m.sc, c, 16, wmma::mem_row_major); __syncwarp();
            for (int e = lane; e < 256; e += 32) { int i = r * 16 + e / 16; if (i < NH_INV) keygrad[(int64_t)b * NH_INV_FLAT + i * 16 + e % 16] = from_float(m.sc[e]); }
            __syncwarp();
            wmma::fragment<wmma::matrix_a, 16, 16, 16, __nv_bfloat16, wmma::col_major> at; wmma::load_matrix_sync(at, m.K + r * 256, 16);
            wmma::fragment<wmma::matrix_b, 16, 16, 16, __nv_bfloat16, wmma::row_major> sb; wmma::load_matrix_sync(sb, m.S + r * 256, 16);
            wmma::mma_sync(dwacc, at, sb, dwacc);
        }
        __syncwarp();
    }
    __syncthreads();
    wmma::store_matrix_sync((float*)sm[w].S, dwacc, 16, wmma::mem_row_major);
    __syncthreads();
    for (int e = threadIdx.x; e < 256; e += blockDim.x) { float a = 0.0f; for (int k = 0; k < nhd::WPB; k++) a += ((const float*)sm[k].S)[e]; g_nhd_part[blockIdx.x][e] = a; }
}
// blocks 0 .. 7: dW_k (32 entries each, the G partials in fixed order); block 8: dtau, re-zeroing its accumulators
// |x| + 1e-6 per row of the decoder input (bf16, as the query norms), warp per row
__global__ void nh_dec_xnorm_kernel(precision_t* __restrict__ xn, const precision_t* __restrict__ x, int B, int H) {
    int row = blockIdx.x * (blockDim.x / 32) + threadIdx.x / 32, lane = threadIdx.x % 32;
    if (row >= B) return;
    float ss = 0.0f;
    for (int k = lane; k < H; k += 32) { float v = to_float(x[(int64_t)row * H + k]); ss += v * v; }
    for (int o = 16; o; o >>= 1) ss += __shfl_xor_sync(0xffffffffu, ss, o);
    if (lane == 0) xn[row] = from_float(sqrtf(ss) + 1e-6f);
}
// dx -= cb x: the verb and direction heads' |x| term
__global__ void nh_dec_xfix_kernel(precision_t* __restrict__ dx, const precision_t* __restrict__ x, const float* __restrict__ cb, int B, int H) {
    int64_t i = (int64_t)blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= (int64_t)B * H) return;
    float c = cb[i / H];
    if (c != 0.0f) dx[i] = from_float(to_float(dx[i]) - c * to_float(x[i]));
}
__global__ void __launch_bounds__(256) nh_dec_reduce_kernel(precision_t* __restrict__ dW, precision_t* __restrict__ dtau, long* __restrict__ tau_acc) {
    __shared__ float part[32][9];
    if (blockIdx.x == 8) {
        if (threadIdx.x < NH_TAU_PAD) { dtau[threadIdx.x] = from_float(nh_fx(tau_acc[threadIdx.x])); tau_acc[threadIdx.x] = 0; }
        return;
    }
    int el = threadIdx.x / 8, sub = threadIdx.x % 8, e = blockIdx.x * 32 + el; float a = 0.0f;
    for (int b = sub; b < nhd::G; b += 8) a += g_nhd_part[b][e];
    part[el][sub] = a;
    __syncthreads();
    if (sub) return;
    float t = 0.0f; for (int k = 0; k < 8; k++) t += part[el][k];
    dW[e] = from_float(t);
}

// the trainer's grad assembly (algo.cu), unless the loss writes grad_out itself (PUF_DEC_GRAD_FUSE)
extern precision_t* g_dec_grad_fused; extern bool g_dec_grad_fused_on;
// [lin_w; q_w] as one (NH_LQ, hidden) matrix (and its grads): adjacent registrations
static Prec nh_dec_cat(Prec a, Prec b) {
    assert(b.data == a.data + numel(a.shape));
    return {.data = a.data, .shape = {NH_LQ, a.shape[1]}};
}
static Prec nethack_decoder_forward(void* w, void* activations, Prec input, cudaStream_t stream) {
    NethackDecoderWeights* dw = (NethackDecoderWeights*)w;
    NethackDecoderActivations* a = (NethackDecoderActivations*)activations;
    int B = input.shape[0];
    NethackEncoderActivations* ea = a->enc;
    Prec Wlq = nh_dec_cat(dw->lin_w, dw->q_w);
    puf_mm(&input, &Wlq, &a->lq, stream);
    nh_dec_xnorm_kernel<<<(B + 7) / 8, 256, 0, stream>>>(a->xn.data, input.data, B, dw->hidden_dim);
    if (a->training) { a->x = input; g_dec_grad_fused = a->grad_out.data; }
    else if (g_dec_fold) { // the sampler assembles the row: [lin | q] rows as its tmp (stride NH_LQ) and its queries (stride NH_LQ / 16 heads)
        nh_dec_fwd_kernel<<<(B + nhd::WPB - 1) / nhd::WPB, 32 * nhd::WPB, 0, stream>>>(NULL, a->slot_logits.data, NULL, a->lq.data, ea->inv_out.data, ea->spk_keys.data, dw->k_w.data, dw->tau.data, a->xn.data, B);
        g_dec_src = {a->lq.data, a->slot_logits.data, a->lq.data, ea->spk_keys.data, NH_ACTIONS, NH_SLOT_OD, NH_SPELL_BASE, NH_SPELL_SLOTS, NH_LQ, NH_DEC_LIN,
                     NH_LQ / 16, (NH_DEC_PAD + NH_HEADS * 16) / 16, NH_INV_HID, NH_SPKEY, NH_OD1, dw->tau.data, a->xn.data, NH_HEADS};
        return a->out;
    }
    nh_dec_fwd_kernel<<<(B + nhd::WPB - 1) / nhd::WPB, 32 * nhd::WPB, 0, stream>>>(a->out.data, NULL, a->training ? a->qn.data : NULL, a->lq.data,
        ea->inv_out.data, ea->spk_keys.data, dw->k_w.data, dw->tau.data, a->xn.data, B);
    return a->out;
}
static Prec nethack_decoder_backward(void* w, void* activations, Float grad_logits, Float grad_logstd, Float grad_value, cudaStream_t stream) {
    (void)grad_logstd;
    NethackDecoderWeights* dw = (NethackDecoderWeights*)w;
    NethackDecoderActivations* a = (NethackDecoderActivations*)activations;
    int B = a->x.shape[0];
    NethackEncoderActivations* ea = a->enc;
    if (!(g_dec_grad_fused_on && g_dec_grad_fused == a->grad_out.data))
        assemble_decoder_grad<<<grid_size(B * NH_OD1), BLOCK_SIZE, 0, stream>>>(a->grad_out.data, grad_logits.data, grad_value.data, B, NH_DEC_OD, NH_OD1);
    nh_dec_bwd_kernel<<<nhd::G, 32 * nhd::WPB, 0, stream>>>(a->dlq.data, a->tau_acc.data, a->keygrad.data, a->spdk.data, (unsigned char*)a->keyflag.data, a->grad_out.data, a->out.data,
        a->lq.data, a->qn.data, ea->inv_out.data, ea->spk_keys.data, dw->k_w.data, dw->tau.data, a->xn.data, a->cb.data, B);
    nh_dec_reduce_kernel<<<9, 256, 0, stream>>>(a->k_wgrad.data, a->tau_grad.data, a->tau_acc.data);
    Prec dWlq = nh_dec_cat(a->lin_wgrad, a->q_wgrad), Wlq = nh_dec_cat(dw->lin_w, dw->q_w);
    puf_mm_tn(&a->dlq, &a->x, &dWlq, stream);
    puf_mm_nn(&a->dlq, &Wlq, &a->grad_input, stream);
    nh_dec_xfix_kernel<<<grid_size(B * dw->hidden_dim), BLOCK_SIZE, 0, stream>>>(a->grad_input.data, a->x.data, a->cb.data, B, dw->hidden_dim);
    return a->grad_input;
}

__global__ void nh_fill_kernel(precision_t* p, float v, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) p[i] = from_float(v);
}
static void nethack_decoder_init_weights(void* w, uint64_t* seed, cudaStream_t stream) {
    NethackDecoderWeights* dw = (NethackDecoderWeights*)w;
    puf_kaiming_init(&dw->lin_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&dw->q_w, 1.0f, (*seed)++, stream);
    puf_kaiming_init(&dw->k_w, 1.0f, (*seed)++, stream);
    nh_fill_kernel<<<1, 32, 0, stream>>>(dw->tau.data, logf(10.0f), NH_TAU_PAD);
}
static void nethack_decoder_reg_params(void* w, Allocator* alloc) {
    NethackDecoderWeights* dw = (NethackDecoderWeights*)w;
    dw->lin_w = {.shape = {NH_DEC_PAD, dw->hidden_dim}};
    dw->q_w = {.shape = {NH_QDIM, dw->hidden_dim}};
    dw->k_w = {.shape = {NH_INV_HID, NH_INV_HID}};
    dw->tau = {.shape = {NH_TAU_PAD}};
    alloc_register(alloc, &dw->lin_w); alloc_register(alloc, &dw->q_w);
    alloc_register(alloc, &dw->k_w); alloc_register(alloc, &dw->tau);
}
static void nethack_decoder_reg_train(void* w, void* activations, Allocator* acts, Allocator* grads, int B) {
    NethackDecoderWeights* dw = (NethackDecoderWeights*)w;
    NethackDecoderActivations* a = (NethackDecoderActivations*)activations;
    *a = {}; a->training = true;
    a->out = {.shape = {B, NH_OD1}}; a->lq = {.shape = {B, NH_LQ}}; a->qn = {.shape = {B, NH_QHEADS}}; a->xn = {.shape = {B}}; a->cb = {.shape = {B}};
    a->grad_out = {.shape = {B, NH_OD1}}; a->dlq = {.shape = {B, NH_LQ}}; a->grad_input = {.shape = {B, dw->hidden_dim}};
    a->keygrad = {.shape = {B, NH_INV_FLAT}}; a->spdk = {.shape = {B, NH_SPELL_SLOTS * NH_SPKEY}}; a->tau_acc = {.shape = {NH_TAU_PAD}};
    a->lin_wgrad = {.shape = {NH_DEC_PAD, dw->hidden_dim}}; a->q_wgrad = {.shape = {NH_QDIM, dw->hidden_dim}};
    a->k_wgrad = {.shape = {NH_INV_HID, NH_INV_HID}}; a->tau_grad = {.shape = {NH_TAU_PAD}};
    Prec* p[] = {&a->out, &a->lq, &a->qn, &a->xn, &a->grad_out, &a->dlq, &a->grad_input, &a->keygrad, &a->spdk};
    for (Prec* t : p) alloc_register(acts, t);
    alloc_register(acts, &a->cb);
    a->keyflag = {.shape = {(B + 3) / 4}};
    alloc_register(acts, &a->keyflag); alloc_register(acts, &a->tau_acc);
    alloc_register(grads, &a->lin_wgrad); alloc_register(grads, &a->q_wgrad);
    alloc_register(grads, &a->k_wgrad); alloc_register(grads, &a->tau_grad);
    a->enc = nh_enc_last;
    nh_ptr_keygrad = &a->keygrad;
    nh_ptr_spkeygrad = &a->spdk;
    nh_ptr_keyflag = &a->keyflag;
}
static void nethack_decoder_reg_rollout(void* w, void* activations, Allocator* alloc, int B) {
    (void)w;
    NethackDecoderActivations* a = (NethackDecoderActivations*)activations;
    a->enc = nh_enc_last;
    a->out = {.shape = {B, NH_OD1}}; a->lq = {.shape = {B, NH_LQ}}; a->xn = {.shape = {B}}; a->slot_logits = {.shape = {B, NH_SLOT_OD}};
    alloc_register(alloc, &a->out); alloc_register(alloc, &a->lq); alloc_register(alloc, &a->xn); alloc_register(alloc, &a->slot_logits);
}
static void* nethack_decoder_create_weights(void* self) {
    Decoder* d = (Decoder*)self;
    if (d->output_dim != NH_DEC_OD) { fprintf(stderr, "nethack decoder: output_dim %d != expected %d\n", d->output_dim, NH_DEC_OD); exit(1); }
    NethackDecoderWeights* dw = (NethackDecoderWeights*)calloc(1, sizeof(NethackDecoderWeights));
    dw->hidden_dim = d->hidden_dim; dw->output_dim = d->output_dim; dw->continuous = false;
    return dw;
}
static void create_nethack_decoder(Decoder* dec) {
    *dec = Decoder{
        .forward = nethack_decoder_forward,
        .backward = nethack_decoder_backward,
        .init_weights = nethack_decoder_init_weights,
        .reg_params = nethack_decoder_reg_params,
        .reg_train = nethack_decoder_reg_train,
        .reg_rollout = nethack_decoder_reg_rollout,
        .create_weights = nethack_decoder_create_weights,
        .hidden_dim = dec->hidden_dim, .output_dim = dec->output_dim,
        .continuous = dec->continuous,
        .activation_size = (int)sizeof(NethackDecoderActivations),
    };
}

// Action distribution: a verb's log-prob counts only the argument heads it uses (env_head_consume_map), and verb exploration
// (train.verb_eps) mixes a uniform pick among the legal verbs into the verb head, annealed to zero over the run's end
__device__ const signed char* d_hc_dev = NULL;
__device__ int d_hc_stride = 0;
__device__ float* d_veps_dev = NULL;
static float* g_veps_dev = NULL;
static float g_veps_base = 0;
static float g_veps_start = 0.4f;
static float g_veps_end = 1.0f;

void nethack_policy_init(Ini* ini) {
    int nv = 0, na = 0;
    const signed char* host = env_head_consume_map(&nv, &na);
    if (host && nv > 0 && na > 0) {
        signed char* dev = NULL;
        assert(cudaMalloc(&dev, (size_t)nv * na) == cudaSuccess);
        assert(cudaMemcpy(dev, host, (size_t)nv * na,
            cudaMemcpyHostToDevice) == cudaSuccess);
        cudaMemcpyToSymbol(d_hc_dev, &dev, sizeof(dev));
        cudaMemcpyToSymbol(d_hc_stride, &na, sizeof(na));
    }
    g_veps_base = puf_ini_get(ini, "train", "verb_eps");
    g_veps_start = puf_ini_get(ini, "train", "verb_eps_anneal_start");
    g_veps_end = puf_ini_get(ini, "train", "verb_eps_anneal_end");
    if (g_veps_base > 0.0f) {
        cudaMalloc(&g_veps_dev, sizeof(float));
        cudaMemcpy(g_veps_dev, &g_veps_base, sizeof(float),
            cudaMemcpyHostToDevice);
        cudaMemcpyToSymbol(d_veps_dev, &g_veps_dev, sizeof(g_veps_dev));
    }
}

void nethack_policy_on_rollout(long step, long total) {
    if (g_veps_base <= 0.0f || !g_veps_dev) {
        return;
    }
    float a = g_veps_start;
    float ae = g_veps_end;
    if (a > 0.99f) {
        a = 0.99f;
    }
    if (a < 0.0f) {
        a = 0.0f;
    }
    if (ae > 1.0f || ae <= 0.0f) {
        ae = 1.0f;
    }
    if (ae < a + 0.01f) {
        ae = a + 0.01f;
    }
    double frac = total > 0 ? (double)step / (double)total : 0.0;
    float eps = frac < a ? g_veps_base
        : frac >= ae ? 0.0f
        : g_veps_base * (float)((ae - frac) / (ae - a));
    cudaMemcpy(g_veps_dev, &eps, sizeof(float), cudaMemcpyHostToDevice);
}

__device__ int nethack_head_used(int verb, int h) {
    if (h == 0 || !d_hc_dev) {
        return 1;
    }
    return (int)d_hc_dev[verb * d_hc_stride + h];
}

__device__ float nethack_verb_eps_load(const precision_t* mask_row,
        int A, float* inv_K) {
    *inv_K = 0.0f;
    if (!d_veps_dev) {
        return 0.0f;
    }
    float eps = *d_veps_dev;
    if (eps <= 0.0f) {
        return 0.0f;
    }
    int K = 0;
    for (int a = 0; a < A; a++) {
        if (to_float(mask_row[a]) != 0.0f) {
            K++;
        }
    }
    if (K == 0) {
        K = A;
    }
    *inv_K = 1.0f / (float)K;
    return eps;
}

__device__ float nethack_verb_eps_mix(float prob, precision_t mask,
        float eps, float inv_K) {
    float legal = to_float(mask) != 0.0f ? 1.0f : 0.0f;
    return (1.0f - eps) * prob + eps * legal * inv_K;
}

__device__ float nethack_verb_train_logp(const precision_t* mask_row,
        int A, float lp, float* scale) {
    if (!d_veps_dev) {
        return lp;
    }
    float eps = *d_veps_dev;
    if (eps <= 0.0f) {
        return lp;
    }
    int K = 0;
    for (int j = 0; j < A; ++j) {
        if (to_float(mask_row[j]) != 0.0f) {
            K++;
        }
    }
    if (K == 0) {
        K = A;
    }
    float p_act = __expf(lp);
    float p_mix = (1.0f - eps) * p_act + eps / (float)K;
    *scale = (1.0f - eps) * p_act / p_mix;
    return __logf(p_mix);
}
